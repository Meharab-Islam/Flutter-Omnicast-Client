import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';
import '../core/omnicast_error.dart';
import '../models/interaction_models.dart';
import '../models/room_models.dart';
import '../models/seat_models.dart';
import '../models/signaling_message.dart';
import '../utils/omnicast_logger.dart';
import 'ws_connect.dart';

/// Top-level function for offloading heavy JSON parsing to a background Dart Isolate.
SignalingMessage? _parseJsonPayload(String raw) =>
    SignalingMessage.tryDeserialize(raw);

/// Manages WebSocket signaling connection, JSON framing, keep-alive heartbeats,
/// and incoming/outgoing event routing for the OmniCast SFU engine with Isolate parsing.
class SignalingClient {
  WebSocketChannel? _channel;
  StreamSubscription? _channelSubscription;
  Timer? _heartbeatTimer;
  Timer? _livenessTimer;

  /// Opens the socket; replaced in tests with a fake channel.
  final WebSocketChannel Function(Uri uri) _channelFactory;

  /// Every inbound message is processed one after the other, in arrival order: a large frame is parsed on a
  /// background isolate, and without this chain a small message that arrived later (an ICE candidate after a 20 KB
  /// offer) overtook it and reached the WebRTC layer before the offer it belongs to.
  Future<void> _inboundTail = Future<void>.value();

  /// Monotonic clock for the liveness check (immune to wall-clock changes).
  final Stopwatch _clock = Stopwatch()..start();
  Duration _lastInboundAt = Duration.zero;

  /// How long the server tolerates silence (`ping_timeout_ms` of its `pong`); null until the first pong.
  Duration? _serverPingTimeout;

  bool _isDisposed = false;
  ClientConnectionState _connectionState = ClientConnectionState.disconnected;

  // Configuration
  String? _wsUrl;
  String? _token;
  Duration heartbeatInterval;

  // Stream Controllers
  final _stateController = StreamController<ClientConnectionState>.broadcast();
  final _reconnectedController = StreamController<void>.broadcast();
  final _messageController = StreamController<SignalingMessage>.broadcast();
  final _offerController = StreamController<SignalingMessage>.broadcast();
  final _answerController = StreamController<SignalingMessage>.broadcast();
  final _iceController = StreamController<SignalingMessage>.broadcast();
  final _roomInfoController = StreamController<SignalingMessage>.broadcast();
  final _viewerUpdateController =
      StreamController<SignalingMessage>.broadcast();
  final _chatController = StreamController<ChatMessage>.broadcast();
  final _giftController = StreamController<GiftEvent>.broadcast();
  final _seatRequestController = StreamController<SeatRequest>.broadcast();
  final _seatInviteController = StreamController<CoHostInvite>.broadcast();
  final _seatAcceptController = StreamController<SignalingMessage>.broadcast();
  final _seatRejectController = StreamController<SignalingMessage>.broadcast();
  final _seatLeaveController = StreamController<SignalingMessage>.broadcast();
  final _mediaStateController = StreamController<SignalingMessage>.broadcast();
  final _roomCreatedController = StreamController<RoomModel>.broadcast();
  final _roomClosedController = StreamController<String>.broadcast();
  final _errorController = StreamController<OmniCastError>.broadcast();
  final _roomListController = StreamController<List<RoomModel>>.broadcast();
  final _sessionResumedController = StreamController<void>.broadcast();
  final _giftRejectedController = StreamController<GiftRejection>.broadcast();

  // Session resumption (see docs/SESSION_RESUME.md): the server hands out a single-use token on every connection; after
  // a network change the new WebSocket presents it so the server re-attaches the SAME PeerConnection.
  String? _resumeToken;
  int _resumeTtlSec = 0;
  bool _resumeOnNextConnect = false;
  bool _resumeAttempted = false;
  Completer<bool>? _resumeOutcome;

  // Reconnection state
  bool autoReconnect;
  Timer? _reconnectTimer;
  int _reconnectAttempts = 0;

  /// Used only to find out *why* a WebSocket handshake was refused (see [_classifyConnectionError]).
  final http.Client? _probeClient;

  /// Spreads reconnects of many clients (a node restart drops them all at once) so they do not arrive together.
  final math.Random _random = math.Random();

  /// Floor for the next reconnect delay, set when the server answered `Retry-After`.
  Duration _retryAfterFloor = Duration.zero;

  SignalingClient({
    this.heartbeatInterval = const Duration(seconds: 15),
    this.autoReconnect = true,
    http.Client? probeClient,
    @visibleForTesting WebSocketChannel Function(Uri uri)? channelFactory,
  }) : _probeClient = probeClient,
       _channelFactory = channelFactory ?? _defaultChannelFactory(heartbeatInterval);

  static WebSocketChannel Function(Uri) _defaultChannelFactory(
    Duration heartbeat,
  ) => (uri) => connectWebSocket(
    uri,
    pingInterval: heartbeat > Duration.zero ? heartbeat : null,
  );

  /// How long the connection may stay completely silent before it is declared dead and re-established: twice the
  /// heartbeat interval, or the server's own `ping_timeout_ms` when that is longer. Zero when heartbeats are off.
  Duration get livenessTimeout {
    if (heartbeatInterval <= Duration.zero) return Duration.zero;
    final twice = heartbeatInterval * 2;
    final server = _serverPingTimeout;
    return server != null && server > twice ? server : twice;
  }

  // Getters
  ClientConnectionState get connectionState => _connectionState;
  bool get isConnected => _connectionState == ClientConnectionState.connected;
  String? get wsUrl => _wsUrl;
  String? get token => _token;

  /// The single-use token the server last issued for resuming this session (null until `session_info` arrived or
  /// after it was used). Treat it like a credential: never log it.
  String? get resumeToken => _resumeToken;

  /// How long the server keeps a dropped session waiting for a reconnect (`ttl_sec` of `session_info`); zero when
  /// the server did not offer resumption. Reconnects slower than this fall back to a normal rejoin.
  Duration get resumeWindow => Duration(seconds: _resumeTtlSec);

  /// True while the current connection is a reconnect that presented a resume token and the server has not yet
  /// confirmed (`session_resumed`) or refused (`session_resume_failed`) it. During this window the SDK must not start
  /// its own ICE restart: the server sends the restart offer, and two offers would collide (SDP glare).
  bool get isResuming => _resumeOutcome != null && !_resumeOutcome!.isCompleted;

  /// Whether the current connection presented a resume token (see [waitForResume]).
  bool get resumeAttempted => _resumeAttempted;

  // Streams
  Stream<ClientConnectionState> get onConnectionStateChanged =>
      _stateController.stream;
  Stream<void> get onReconnected => _reconnectedController.stream;
  Stream<SignalingMessage> get onMessage => _messageController.stream;
  Stream<SignalingMessage> get onOffer => _offerController.stream;
  Stream<SignalingMessage> get onAnswer => _answerController.stream;
  Stream<SignalingMessage> get onIceCandidate => _iceController.stream;
  Stream<SignalingMessage> get onRoomInfoSync => _roomInfoController.stream;
  Stream<SignalingMessage> get onViewerUpdate => _viewerUpdateController.stream;
  Stream<ChatMessage> get onChat => _chatController.stream;
  Stream<GiftEvent> get onGift => _giftController.stream;
  Stream<SeatRequest> get onSeatRequest => _seatRequestController.stream;
  Stream<CoHostInvite> get onSeatInvite => _seatInviteController.stream;
  Stream<SignalingMessage> get onSeatAccept => _seatAcceptController.stream;
  Stream<SignalingMessage> get onSeatReject => _seatRejectController.stream;
  Stream<SignalingMessage> get onSeatLeave => _seatLeaveController.stream;
  Stream<SignalingMessage> get onSeatKick => _messageController.stream.where(
    (m) =>
        m.event == SignalingEvents.seatKick ||
        m.event == 'seat_demote' ||
        m.event == 'seat_kick',
  );
  Stream<SignalingMessage> get onMediaStateChanged =>
      _mediaStateController.stream;
  Stream<RoomModel> get onRoomCreated => _roomCreatedController.stream;
  Stream<String> get onRoomClosed => _roomClosedController.stream;

  /// Refusals and failures reported by the server (quota reached, not allowed, room full, rate limited, ...) and
  /// connection failures such as rejected or expired tokens.
  Stream<OmniCastError> get onError => _errorController.stream;

  /// Room lists delivered by the server in answer to [requestRoomList].
  Stream<List<RoomModel>> get onRoomList => _roomListController.stream;

  /// Fires when the server re-attached a reconnected WebSocket to the existing PeerConnection (no new join needed).
  Stream<void> get onSessionResumed => _sessionResumedController.stream;

  /// Gifts the server refused (see [GiftRejection]). The same refusal is also delivered on [onError].
  Stream<GiftRejection> get onGiftRejected => _giftRejectedController.stream;

  /// Called before (re)connecting when the current token has expired or was rejected. Return a fresh token, or null
  /// to keep the old one. Set by the SDK when a `tokenProvider` is configured.
  Future<String?> Function()? tokenRefresher;

  /// Asks the server for the live rooms of the connected project (WebSocket `get_rooms`). Unlike the unauthenticated
  /// REST listing this is always scoped to the project of the token.
  Future<List<RoomModel>> requestRoomList({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (!isConnected) return const [];
    final reply = _roomListController.stream.first.timeout(
      timeout,
      onTimeout: () => const [],
    );
    send(const SignalingMessage(event: 'get_rooms', roomId: '', userId: ''));
    return reply;
  }

  /// Connects to the OmniCast WebSocket signaling server.
  Future<void> connect({required String wsUrl, String? token}) async {
    if (_isDisposed) {
      throw StateError('Cannot connect a disposed SignalingClient');
    }

    _wsUrl = wsUrl;
    _token = token;
    _reconnectAttempts = 0;
    _resumeToken =
        null; // a deliberate new connect() never resumes an older session
    _resumeOnNextConnect = false;

    await _establishConnection();
  }

  Future<void> _establishConnection() async {
    _updateState(ClientConnectionState.connecting);

    try {
      var uri = Uri.parse(_wsUrl!);
      final queryParams = Map<String, String>.from(uri.queryParameters);

      if (_token != null && _token!.isNotEmpty) {
        queryParams['token'] = _token!;

        // Automatically extract userId, roomId, and role from JWT claims for SFU handshake
        try {
          final parts = _token!.split('.');
          if (parts.length >= 2) {
            final normalized = base64Url.normalize(parts[1]);
            final payloadJson = utf8.decode(base64Url.decode(normalized));
            final payload = jsonDecode(payloadJson) as Map<String, dynamic>;
            final uId =
                payload['userId'] ?? payload['user_id'] ?? payload['sub'];
            final rId = payload['roomId'] ?? payload['room_id'];
            final role = payload['role'];
            if (uId != null && !queryParams.containsKey('userId')) {
              queryParams['userId'] = uId.toString();
              queryParams['user_id'] = uId.toString();
            }
            if (rId != null && !queryParams.containsKey('roomId')) {
              queryParams['roomId'] = rId.toString();
              queryParams['room_id'] = rId.toString();
            }
            if (role != null && !queryParams.containsKey('role')) {
              queryParams['role'] = role.toString();
            }
          }
        } catch (_) {}

        uri = uri.replace(queryParameters: queryParams);
      }

      // Only an automatic reconnect may resume; the token stays stored until the connection succeeded, because a
      // failed handshake never reached the server and the token is still valid for the next attempt.
      final resumeToken = _resumeOnNextConnect ? _resumeToken : null;
      if (resumeToken != null) {
        uri = uri.replace(
          queryParameters: {...uri.queryParameters, 'resume': resumeToken},
        );
      }

      OmniCastLogger.log(
        '[SignalingClient] Connecting to WebSocket: ${uri.replace(queryParameters: {...uri.queryParameters, if (uri.queryParameters.containsKey('token')) 'token': '***', if (uri.queryParameters.containsKey('resume')) 'resume': '***'})}',
      );

      await _cleanupActiveConnection();

      final channel = _channelFactory(uri);
      await channel.ready.timeout(const Duration(seconds: 8));
      _channel = channel;

      _channelSubscription = channel.stream.listen(
        _onDataReceived,
        onError: _onError,
        onDone: _onDone,
        cancelOnError: false,
      );

      // The server took (and consumed) the token as soon as the socket was accepted.
      _resumeAttempted = resumeToken != null;
      _resumeToken = null;
      _resumeOnNextConnect = false;
      _resumeOutcome = _resumeAttempted ? Completer<bool>() : null;

      _updateState(ClientConnectionState.connected);
      _startHeartbeat();
      _startLivenessWatch();
      OmniCastLogger.log(
        '[SignalingClient] WebSocket successfully connected'
        '${_resumeAttempted ? ' (resuming the previous session)' : ''}.',
      );
    } catch (e) {
      OmniCastLogger.error(
        '[SignalingClient] Connection error: ${_redact(e.toString())}',
      );
      _updateState(ClientConnectionState.disconnected);
      final err = await _classifyConnectionError(e);
      _errorController.add(err);
      throw OmniCastException(err);
    }
  }

  /// Turns a failed WebSocket handshake into a typed error.
  ///
  /// dart:io reports a refused upgrade only as "was not upgraded to websocket" without the HTTP status, so the
  /// server is asked once more with a plain upgrade request to read the status: 401 = missing/invalid/expired token,
  /// 403 = suspended project, 503 = draining. (Browsers hide the status entirely; there the error stays
  /// `connectionFailed`.)
  Future<OmniCastError> _classifyConnectionError(Object e) async {
    final text = _redact(e.toString());
    int? status = int.tryParse(
      RegExp(r'status code:\s*(\d{3})').firstMatch(text)?.group(1) ?? '',
    );
    _HandshakeProbe? probe;
    // A 503 is probed too: its body tells "node is full, retry soon" (node_full) apart from "draining for maintenance".
    if ((status == null && text.contains('was not upgraded') ||
            status == 503) &&
        _wsUrl != null) {
      probe = await _probeHandshake();
      status ??= probe?.status;
    }
    if (status == 401 || status == 403 || status == 503) {
      return OmniCastError.fromHttp(
        status!,
        body: 'WebSocket handshake rejected (HTTP $status)',
        json: probe?.json,
        retryAfter: probe?.retryAfter,
      );
    }
    return OmniCastError(
      code: OmniCastErrorCode.connectionFailed,
      message: 'WebSocket connection failed: $text',
      statusCode: status,
    );
  }

  /// Removes session tokens from text that ends up in logs or error messages.
  static String _redact(String text) => text.replaceAllMapped(
    RegExp(r'(token|resume)=[^&#\s\x27"]+'),
    (m) => '${m[1]}=***',
  );

  @visibleForTesting
  static String redactForTest(String text) => _redact(text);

  Future<_HandshakeProbe?> _probeHandshake() async {
    final client = _probeClient ?? http.Client();
    try {
      var uri = Uri.parse(_wsUrl!);
      final query = Map<String, String>.from(uri.queryParameters);
      if (_token != null && _token!.isNotEmpty) query['token'] = _token!;
      uri = uri.replace(
        scheme: uri.scheme == 'wss' ? 'https' : 'http',
        queryParameters: query,
      );
      final res = await client
          .get(
            uri,
            headers: const {
              'Connection': 'Upgrade',
              'Upgrade': 'websocket',
              'Sec-WebSocket-Version': '13',
              'Sec-WebSocket-Key': 'dGhlIHNhbXBsZSBub25jZQ==',
            },
          )
          .timeout(const Duration(seconds: 3));
      Map<String, dynamic>? json;
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {}
      final seconds = int.tryParse(res.headers['retry-after'] ?? '');
      return _HandshakeProbe(
        res.statusCode,
        json,
        seconds == null || seconds < 0
            ? null
            : Duration(seconds: math.min(seconds, 60)),
      );
    } catch (_) {
      return null;
    } finally {
      if (_probeClient == null) client.close();
    }
  }

  /// Reads the `exp` claim of a JWT (seconds since epoch) without verifying it.
  static DateTime? tokenExpiry(String? token) {
    if (token == null) return null;
    try {
      final parts = token.split('.');
      if (parts.length < 2) return null;
      final payload =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
              )
              as Map<String, dynamic>;
      final exp = payload['exp'];
      if (exp is num)
        return DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000);
    } catch (_) {}
    return null;
  }

  /// Entry point of every frame from the socket: queues it behind the frames that arrived before it.
  Future<void> _onDataReceived(dynamic rawData) {
    _lastInboundAt = _clock.elapsed; // any frame proves the connection is alive, even one that fails to parse
    if (rawData is! String) return Future<void>.value();
    final done = _inboundTail.then((_) => _processInbound(rawData));
    _inboundTail = done.catchError((Object e, StackTrace st) {
      OmniCastLogger.error('[SignalingClient] Inbound message error: $e');
    });
    return _inboundTail;
  }

  Future<void> _processInbound(String rawData) async {
    SignalingMessage? msg;
    // Performance optimization: offload large JSON payloads (>8KB) to background isolate
    if (rawData.length > 8192) {
      msg = await compute(_parseJsonPayload, rawData);
    } else {
      msg = SignalingMessage.tryDeserialize(rawData);
    }

    if (msg == null) {
      OmniCastLogger.error('[SignalingClient] Failed to deserialize message');
      return;
    }

    // Emit to generic stream
    _messageController.add(msg);

    // Route based on event type
    switch (msg.event) {
      case SignalingEvents.offer:
      case SignalingEvents.sdpOffer:
        _offerController.add(msg);
        break;

      case SignalingEvents.answer:
      case SignalingEvents.sdpAnswer:
        _answerController.add(msg);
        break;

      case SignalingEvents.ice:
      case SignalingEvents.candidate:
        _iceController.add(msg);
        break;

      case SignalingEvents.roomInfoSync:
        _roomInfoController.add(msg);
        break;

      case SignalingEvents.viewerUpdate:
        _viewerUpdateController.add(msg);
        break;

      case SignalingEvents.chat:
        if (msg.payload is Map<String, dynamic>) {
          final chat = ChatMessage.fromJson(
            msg.payload as Map<String, dynamic>,
          );
          // The server stamps the real sender on the envelope; the payload is written by the sender and can lie.
          _chatController.add(
            msg.userId.isEmpty || msg.userId == chat.senderId
                ? chat
                : ChatMessage(
                    id: chat.id,
                    senderId: msg.userId,
                    senderName: chat.senderName,
                    senderAvatar: chat.senderAvatar,
                    text: chat.text,
                    senderLevel: chat.senderLevel,
                    timestamp: chat.timestamp,
                  ),
          );
        } else if (msg.payload is String) {
          _chatController.add(
            ChatMessage(
              id: DateTime.now().millisecondsSinceEpoch.toString(),
              senderId: msg.userId,
              senderName: msg.userId,
              text: msg.payload as String,
              timestamp: DateTime.now(),
            ),
          );
        }
        break;

      case SignalingEvents.gift:
      case SignalingEvents.giftProcessed:
        if (msg.payload is Map<String, dynamic>) {
          _giftController.add(
            GiftEvent.fromJson(msg.payload as Map<String, dynamic>),
          );
        }
        break;

      case SignalingEvents.seatRequest:
        if (msg.payload is Map<String, dynamic>) {
          _seatRequestController.add(
            SeatRequest.fromJson(msg.payload as Map<String, dynamic>),
          );
        } else {
          _seatRequestController.add(
            SeatRequest(
              requesterId: msg.userId,
              requesterName: msg.userId,
              requestedAt: DateTime.now(),
            ),
          );
        }
        break;

      case SignalingEvents.seatInvite:
        if (msg.payload is Map<String, dynamic>) {
          _seatInviteController.add(
            CoHostInvite.fromJson(msg.payload as Map<String, dynamic>),
          );
        }
        break;

      case SignalingEvents.seatAccept:
        _seatAcceptController.add(msg);
        break;

      case SignalingEvents.seatReject:
        _seatRejectController.add(msg);
        break;

      case SignalingEvents.seatLeave:
        _seatLeaveController.add(msg);
        break;

      case SignalingEvents.mediaStateChanged:
      case SignalingEvents.trackMuted:
        _mediaStateController.add(msg);
        break;

      case SignalingEvents.roomCreated:
        if (msg.payload is Map<String, dynamic>) {
          _roomCreatedController.add(
            RoomModel.fromJson(msg.payload as Map<String, dynamic>),
          );
        }
        break;

      case SignalingEvents.roomClosed:
      case 'room_ended':
      case 'end_room':
      case 'host_left':
      case 'room_terminated':
        final closedRoomId = msg.roomId.isNotEmpty
            ? msg.roomId
            : (msg.payload is Map<String, dynamic>
                  ? (msg.payload['room_id'] as String? ??
                        msg.payload['roomId'] as String? ??
                        '')
                  : (msg.payload is String ? msg.payload as String : ''));
        if (closedRoomId.isNotEmpty) {
          _roomClosedController.add(closedRoomId);
        }
        break;

      case 'session_info':
        final info = msg.payload;
        if (info is Map &&
            info['resume_token'] is String &&
            (info['resume_token'] as String).isNotEmpty) {
          _resumeToken = info['resume_token'] as String;
          _resumeTtlSec = (info['ttl_sec'] as num?)?.toInt() ?? 0;
        }
        break;

      case 'session_resumed':
        _completeResume(true);
        _sessionResumedController.add(null);
        break;

      case 'session_resume_failed':
        OmniCastLogger.log(
          '[SignalingClient] Server could not resume the session: ${msg.payload}',
        );
        _completeResume(false);
        break;

      case 'gift_rejected':
        final rejection = GiftRejection.fromJson(
          msg.payload is Map
              ? Map<String, dynamic>.from(msg.payload as Map)
              : const <String, dynamic>{},
          roomId: msg.roomId,
        );
        OmniCastLogger.error('[SignalingClient] Gift rejected: $rejection');
        _giftRejectedController.add(rejection);
        final giftErr = OmniCastError.fromSignaling(msg);
        if (giftErr != null) _errorController.add(giftErr);
        break;

      case 'error':
        final err = OmniCastError.fromSignaling(msg);
        if (err != null) {
          OmniCastLogger.error('[SignalingClient] Server error: $err');
          _errorController.add(err);
        }
        break;

      case 'room_list':
        final raw = msg.payload;
        if (raw is List) {
          _roomListController.add(
            raw
                .whereType<Map>()
                .map((e) => RoomModel.fromJson(Map<String, dynamic>.from(e)))
                .toList(),
          );
        } else {
          _roomListController.add(const []);
        }
        break;

      case SignalingEvents.ping:
        // Automatically reply with pong
        send(
          SignalingMessage(
            event: SignalingEvents.pong,
            roomId: msg.roomId,
            userId: msg.userId,
            payload: {'timestamp': DateTime.now().millisecondsSinceEpoch},
          ),
        );
        break;

      case SignalingEvents.pong:
        // Keep-alive acknowledgement; it also tells how long the server tolerates silence.
        final pong = msg.payload;
        final timeoutMs = pong is Map ? pong['ping_timeout_ms'] : null;
        if (timeoutMs is num && timeoutMs > 0) {
          _serverPingTimeout = Duration(milliseconds: timeoutMs.toInt());
        }
        break;

      default:
        OmniCastLogger.log('[SignalingClient] Event received: ${msg.event}');
        break;
    }
  }

  /// Injects a raw JSON or message payload directly (useful for tests and synthetic messages).
  @visibleForTesting
  Future<void> handleRawMessage(dynamic rawData) async {
    await _onDataReceived(rawData);
    // Broadcast listeners are called from microtasks: let them run before the caller continues. (A timer-based wait
    // would never finish inside a fake-async widget test.)
    for (var i = 0; i < 3; i++) {
      await Future<void>.microtask(() {});
    }
  }

  void _scheduleReconnect({bool immediate = false}) {
    if (_isDisposed || !autoReconnect || _wsUrl == null) return;
    if (_reconnectTimer != null && _reconnectTimer!.isActive) return;

    _reconnectAttempts++;
    // 1, 2, 3, 5, 8, 12, then 15 s. A short first retry recovers a network blip at once; the growing tail keeps a
    // long outage (or a restarting server with thousands of clients) from being hammered every few seconds.
    const backoffSeconds = [1, 2, 3, 5, 8, 12, 15];
    final delaySeconds =
        backoffSeconds[(_reconnectAttempts - 1).clamp(0, backoffSeconds.length - 1)];
    // +-20% jitter, and never sooner than the server's Retry-After.
    final jittered = Duration(
      milliseconds: (delaySeconds * 1000 * (0.8 + _random.nextDouble() * 0.4))
          .round(),
    );
    final delay = immediate
        ? Duration.zero
        : (jittered < _retryAfterFloor ? _retryAfterFloor : jittered);
    _retryAfterFloor = Duration.zero;

    OmniCastLogger.log(
      '[SignalingClient] Network lost -> Scheduling auto-reconnect attempt #$_reconnectAttempts in ${delay.inSeconds}s',
    );

    _reconnectTimer = Timer(delay, () async {
      if (_isDisposed || isConnected || _wsUrl == null) return;
      try {
        OmniCastLogger.log('[SignalingClient] Reconnecting WebSocket...');
        final exp = tokenExpiry(_token);
        if (tokenRefresher != null &&
            exp != null &&
            DateTime.now().isAfter(exp.subtract(const Duration(minutes: 1)))) {
          final fresh = await tokenRefresher!();
          if (fresh != null && fresh.isNotEmpty) _token = fresh;
        }
        await _establishConnection();
        _reconnectAttempts = 0;
        _reconnectedController.add(null);
        OmniCastLogger.log(
          '[SignalingClient] WebSocket successfully reconnected!',
        );
      } catch (e) {
        if (e is OmniCastException && e.error.retryAfter != null)
          _retryAfterFloor = e.error.retryAfter!;
        final unauthorized =
            e is OmniCastException &&
            (e.code == OmniCastErrorCode.unauthorized ||
                e.code == OmniCastErrorCode.tenantSuspended);
        if (unauthorized && tokenRefresher != null && _reconnectAttempts <= 1) {
          // The token may have been revoked or expired: try once with a fresh one.
          try {
            final fresh = await tokenRefresher!();
            if (fresh != null && fresh.isNotEmpty && fresh != _token) {
              _token = fresh;
              _scheduleReconnect();
              return;
            }
          } catch (_) {}
        }
        if (unauthorized) {
          OmniCastLogger.error(
            '[SignalingClient] Reconnect stopped: the server rejected the token ($e)',
          );
          return; // retrying with the same rejected token can never succeed
        }
        OmniCastLogger.error(
          '[SignalingClient] Auto-reconnect retry failed ($e), retrying...',
        );
        _scheduleReconnect();
      }
    });
  }

  void _onError(dynamic error) {
    OmniCastLogger.error(
      '[SignalingClient] Stream error: ${_redact(error.toString())}',
    );
    _connectionLost();
  }

  void _onDone() {
    OmniCastLogger.log('[SignalingClient] Connection closed');
    _connectionLost();
  }

  /// The socket died without us asking for it: reconnect, and offer the server the chance to resume the session.
  void _connectionLost({bool immediate = false}) {
    _completeResume(
      false,
    ); // a resume that was still pending can no longer happen on this socket
    _resumeOnNextConnect = _resumeToken != null && !_isDisposed;
    _updateState(ClientConnectionState.disconnected);
    _scheduleReconnect(immediate: immediate);
  }

  /// Tells the client that the device's network changed (Wi-Fi to cellular, airplane mode off, VPN switched). The old
  /// socket is often half-open and would only be noticed after the liveness timeout: it is dropped now and a new one
  /// is opened at once, offering the server the chance to resume the session. Call it from the app's connectivity
  /// listener (for example `connectivity_plus`); it does nothing before the first `connect`, or after `disconnect`.
  void notifyNetworkChanged() {
    if (_isDisposed || !autoReconnect || _wsUrl == null) return;
    if (_connectionState == ClientConnectionState.connecting) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    if (isConnected) {
      OmniCastLogger.log(
        '[SignalingClient] Network changed: replacing the current socket.',
      );
      unawaited(_cleanupActiveConnection());
      _connectionLost(immediate: true);
    } else {
      _scheduleReconnect(immediate: true);
    }
  }

  void _startLivenessWatch() {
    _livenessTimer?.cancel();
    _livenessTimer = null;
    _lastInboundAt = _clock.elapsed;
    final timeout = livenessTimeout;
    if (timeout <= Duration.zero) return;
    var check = timeout ~/ 4;
    if (check < const Duration(milliseconds: 20)) {
      check = const Duration(milliseconds: 20);
    }
    if (check > const Duration(seconds: 2)) check = const Duration(seconds: 2);
    _livenessTimer = Timer.periodic(check, (_) {
      if (!isConnected) return;
      final silent = _clock.elapsed - _lastInboundAt;
      if (silent < livenessTimeout) return;
      OmniCastLogger.warn(
        '[SignalingClient] Nothing received for ${silent.inMilliseconds} ms: the connection is dead, reconnecting.',
      );
      unawaited(_cleanupActiveConnection());
      _connectionLost();
    });
  }

  void _completeResume(bool resumed) {
    final outcome = _resumeOutcome;
    if (outcome != null && !outcome.isCompleted) outcome.complete(resumed);
  }

  /// Completes with true when the server resumed the session on this (re)connection, and with false when it refused,
  /// did not answer within [timeout], or no resume was attempted. After `false` the caller must do a normal rejoin.
  Future<bool> waitForResume({Duration timeout = const Duration(seconds: 4)}) {
    final outcome = _resumeOutcome;
    if (outcome == null) return Future.value(false);
    return outcome.future.timeout(
      timeout,
      onTimeout: () {
        _completeResume(false);
        return false;
      },
    );
  }

  void _updateState(ClientConnectionState state) {
    if (_connectionState == state) return;
    _connectionState = state;
    _stateController.add(state);
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    if (heartbeatInterval <= Duration.zero) return;

    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (isConnected) {
        send(
          SignalingMessage(
            event: SignalingEvents.ping,
            roomId: '',
            userId: '',
            payload: {'timestamp': DateTime.now().millisecondsSinceEpoch},
          ),
        );
      }
    });
  }

  /// Sends a strongly-typed signaling message over the WebSocket channel.
  bool send(SignalingMessage message) {
    if (_channel == null || !isConnected) {
      OmniCastLogger.log(
        '[SignalingClient] Cannot send, client is not connected.',
      );
      return false;
    }

    try {
      final jsonPayload = message.serialize();
      _channel!.sink.add(jsonPayload);
      return true;
    } catch (e) {
      OmniCastLogger.error('[SignalingClient] Send error: $e');
      return false;
    }
  }

  Future<void> _cleanupActiveConnection() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _livenessTimer?.cancel();
    _livenessTimer = null;

    // Detach first, close afterwards: closing a dead socket can take a long time and must not block a reconnect.
    final subscription = _channelSubscription;
    final channel = _channel;
    _channelSubscription = null;
    _channel = null;

    await subscription?.cancel();
    if (channel != null) {
      try {
        await channel.sink.close().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
  }

  /// Closes the socket as a network loss would (no `leave`, auto-reconnect and resume stay armed). Tests only.
  @visibleForTesting
  Future<void> debugDropConnection() async => _channel?.sink.close(1000);

  /// Disconnects the signaling client without destroying stream controllers.
  Future<void> disconnect() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempts = 0;
    _resumeToken =
        null; // a deliberate disconnect ends the session: nothing to resume
    _resumeOnNextConnect = false;
    _completeResume(false);
    await _cleanupActiveConnection();
    _updateState(ClientConnectionState.disconnected);
  }

  /// Permanently disposes the signaling client and closes all broadcast streams.
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    await disconnect();

    await _stateController.close();
    await _reconnectedController.close();
    await _messageController.close();
    await _offerController.close();
    await _answerController.close();
    await _iceController.close();
    await _roomInfoController.close();
    await _viewerUpdateController.close();
    await _chatController.close();
    await _giftController.close();
    await _seatRequestController.close();
    await _seatInviteController.close();
    await _seatAcceptController.close();
    await _seatRejectController.close();
    await _seatLeaveController.close();
    await _mediaStateController.close();
    await _roomCreatedController.close();
    await _roomClosedController.close();
    await _errorController.close();
    await _roomListController.close();
    await _sessionResumedController.close();
    await _giftRejectedController.close();
  }
}

/// What a refused WebSocket handshake looked like when probed over plain HTTP.
class _HandshakeProbe {
  final int status;
  final Map<String, dynamic>? json;
  final Duration? retryAfter;
  const _HandshakeProbe(this.status, this.json, this.retryAfter);
}
