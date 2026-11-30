import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

/// A scriptable WebSocket server: records every handshake query and everything the client sends.
class _FakeServer {
  late final HttpServer _http;
  final List<Map<String, String>> handshakes = [];
  final List<Map<String, dynamic>> received = [];
  final List<WebSocket> sockets = [];

  /// When set, handshakes are refused with this status/body (e.g. 503 node_full).
  int? refuseStatus;
  Map<String, dynamic>? refuseBody;
  int? refuseRetryAfter;

  /// Frames sent to every new connection right after the handshake (in order).
  List<Map<String, dynamic>> Function(
    Map<String, String> query,
    int connectionNumber,
  )?
  greeting;

  int _connections = 0;

  Uri get wsUri => Uri.parse('ws://127.0.0.1:${_http.port}/ws');

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen((req) async {
      if (refuseStatus != null) {
        req.response.statusCode = refuseStatus!;
        req.response.headers.contentType = ContentType.json;
        if (refuseRetryAfter != null)
          req.response.headers.set('Retry-After', '$refuseRetryAfter');
        req.response.write(jsonEncode(refuseBody ?? {}));
        await req.response.close();
        return;
      }
      final query = Map<String, String>.from(req.uri.queryParameters);
      handshakes.add(query);
      final ws = await WebSocketTransformer.upgrade(req);
      sockets.add(ws);
      final n = ++_connections;
      ws.listen((data) {
        if (data is String)
          received.add(jsonDecode(data) as Map<String, dynamic>);
      }, onError: (_) {});
      for (final frame in (greeting?.call(query, n) ?? const [])) {
        ws.add(jsonEncode(frame));
      }
    });
  }

  Future<void> stop() async {
    for (final s in sockets) {
      await s.close().catchError((_) {});
    }
    await _http.close(force: true);
  }

  /// Drops the newest connection without a closing handshake, like a phone switching networks.
  Future<void> dropLast() async =>
      sockets.last.close(WebSocketStatus.goingAway);
}

Map<String, dynamic> _sessionInfo(String token, {int ttl = 22}) => {
  'event': 'session_info',
  'room_id': '',
  'user_id': 'u1',
  'payload': {'resume_token': token, 'ttl_sec': ttl},
};

Future<void> _until(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end))
      fail('condition not reached within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(
    () => HttpOverrides.global = null,
  ); // flutter_test blocks real sockets by default

  late _FakeServer server;
  setUp(() async {
    server = _FakeServer();
    await server.start();
  });
  tearDown(() => server.stop());

  group('session resumption', () {
    test(
      'the token from session_info is presented once, as ?resume=, when the socket drops',
      () async {
        server.greeting = (q, n) => [_sessionInfo('tok-$n')];
        final sc = SignalingClient(heartbeatInterval: Duration.zero);
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        await _until(() => sc.resumeToken == 'tok-1');
        expect(
          server.handshakes.first.containsKey('resume'),
          isFalse,
          reason: 'a fresh connect never resumes',
        );

        final reconnected = sc.onReconnected.first;
        await server.dropLast();
        await reconnected.timeout(const Duration(seconds: 8));

        expect(server.handshakes, hasLength(2));
        expect(server.handshakes[1]['resume'], 'tok-1');
        expect(sc.resumeAttempted, isTrue);
        // The server rotates the token on every connection; the old one is gone.
        await _until(() => sc.resumeToken == 'tok-2');
        await sc.dispose();
      },
    );

    test(
      'session_resumed completes waitForResume with true, even if it arrives before anyone listens',
      () async {
        server.greeting = (q, n) => q.containsKey('resume')
            ? [
                _sessionInfo('tok-$n'),
                {
                  'event': 'session_resumed',
                  'room_id': 'r1',
                  'user_id': 'u1',
                  'payload': {'rooms_restored': 1},
                },
              ]
            : [_sessionInfo('tok-$n')];
        final sc = SignalingClient(heartbeatInterval: Duration.zero);
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        await _until(() => sc.resumeToken != null);

        final reconnected = sc.onReconnected.first;
        await server.dropLast();
        await reconnected.timeout(const Duration(seconds: 8));
        await Future<void>.delayed(
          const Duration(milliseconds: 300),
        ); // the outcome frame was already processed

        expect(
          await sc.waitForResume(timeout: const Duration(seconds: 1)),
          isTrue,
        );
        expect(sc.isResuming, isFalse);
        await sc.dispose();
      },
    );

    test(
      'session_resume_failed makes waitForResume false so the SDK rejoins',
      () async {
        server.greeting = (q, n) => q.containsKey('resume')
            ? [
                {
                  'event': 'session_resume_failed',
                  'user_id': 'u1',
                  'payload': {'reason': 'session_expired'},
                },
                _sessionInfo('tok-$n'),
              ]
            : [_sessionInfo('tok-$n')];
        final sc = SignalingClient(heartbeatInterval: Duration.zero);
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        await _until(() => sc.resumeToken != null);

        final reconnected = sc.onReconnected.first;
        await server.dropLast();
        await reconnected.timeout(const Duration(seconds: 8));

        expect(
          await sc.waitForResume(timeout: const Duration(seconds: 1)),
          isFalse,
        );
        await sc.dispose();
      },
    );

    test(
      'a server that stays silent (unknown token) times out to false instead of hanging',
      () async {
        server.greeting = (q, n) => [
          _sessionInfo('tok-$n'),
        ]; // no session_resumed, no session_resume_failed
        final sc = SignalingClient(heartbeatInterval: Duration.zero);
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        await _until(() => sc.resumeToken != null);

        final reconnected = sc.onReconnected.first;
        await server.dropLast();
        await reconnected.timeout(const Duration(seconds: 8));

        expect(sc.isResuming, isTrue);
        final sw = Stopwatch()..start();
        expect(
          await sc.waitForResume(timeout: const Duration(milliseconds: 300)),
          isFalse,
        );
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        expect(sc.isResuming, isFalse);
        await sc.dispose();
      },
    );

    test('without a resume attempt waitForResume is false at once', () async {
      server.greeting = (q, n) => [_sessionInfo('tok-$n')];
      final sc = SignalingClient(
        heartbeatInterval: Duration.zero,
        autoReconnect: false,
      );
      await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
      expect(sc.resumeAttempted, isFalse);
      expect(await sc.waitForResume(), isFalse);
      await sc.dispose();
    });

    test(
      'a deliberate disconnect forgets the token: reconnecting never resumes',
      () async {
        server.greeting = (q, n) => [_sessionInfo('tok-$n')];
        final sc = SignalingClient(
          heartbeatInterval: Duration.zero,
          autoReconnect: false,
        );
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        await _until(() => sc.resumeToken != null);
        await sc.disconnect();
        expect(sc.resumeToken, isNull);

        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        expect(server.handshakes.last.containsKey('resume'), isFalse);
        await sc.dispose();
      },
    );

    test('a failed reconnect attempt keeps the token for the next try', () async {
      server.greeting = (q, n) => [_sessionInfo('tok-$n')];
      final sc = SignalingClient(heartbeatInterval: Duration.zero);
      await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
      await _until(() => sc.resumeToken == 'tok-1');

      server.refuseStatus =
          503; // the network is back but the node is momentarily refusing
      server.refuseBody = {'error': 'node_full'};
      server.refuseRetryAfter = 0;
      final errors = <OmniCastError>[];
      final sub = sc.onError.listen(errors.add);
      await server.dropLast();
      await _until(() => errors.isNotEmpty, timeout: const Duration(seconds: 20));
      expect(
        sc.resumeToken,
        'tok-1',
        reason:
            'the handshake never reached the server, so the token is still valid',
      );

      server.refuseStatus = null;
      await _until(
        () => server.handshakes.length >= 2,
        timeout: const Duration(seconds: 30),
      );
      expect(server.handshakes.last['resume'], 'tok-1');
      await sub.cancel();
      await sc.dispose();
    });

    test('the resume token never reaches the logs or error text', () {
      expect(
        // ignore: invalid_use_of_visible_for_testing_member
        SignalingClient.redactForTest(
          'failed: ws://h/ws?token=abc&resume=SECRET123&x=1',
        ),
        allOf(
          isNot(contains('abc')),
          isNot(contains('SECRET123')),
          contains('x=1'),
          contains('token=***'),
          contains('resume=***'),
        ),
      );
    });
  });

  group('node_full (HTTP 503) at the handshake', () {
    test('is a typed, retryable nodeFull error carrying Retry-After', () async {
      server.refuseStatus = 503;
      server.refuseBody = {
        'success': false,
        'status': 503,
        'error': 'node_full',
        'reason': 'max_clients',
      };
      server.refuseRetryAfter = 5;
      final sc = SignalingClient(
        heartbeatInterval: Duration.zero,
        autoReconnect: false,
      );
      Object? thrown;
      try {
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isA<OmniCastException>());
      final err = (thrown as OmniCastException).error;
      expect(err.code, OmniCastErrorCode.nodeFull);
      expect(err.isRetryable, isTrue);
      expect(err.isSessionFatal, isTrue);
      expect(err.retryAfter, const Duration(seconds: 5));
      await sc.dispose();
    });

    test('a draining 503 stays serverDraining', () async {
      server.refuseStatus = 503;
      server.refuseBody = {'success': false, 'message': 'server is draining'};
      final sc = SignalingClient(
        heartbeatInterval: Duration.zero,
        autoReconnect: false,
      );
      try {
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');
        fail('expected a refusal');
      } on OmniCastException catch (e) {
        expect(e.code, OmniCastErrorCode.serverDraining);
      }
      await sc.dispose();
    });
  });

  group('gifts', () {
    test(
      'gift_rejected is surfaced on onGiftRejected AND onError with a typed code',
      () async {
        server.greeting = (q, n) => [
          {
            'event': 'gift_rejected',
            'room_id': 'r1',
            'payload': {
              'event': 'gift_rejected',
              'code': 'gift_forbidden',
              'message': 'clients may not credit gifts over WebSocket',
              'room_id': 'r1',
            },
          },
        ];
        final sc = SignalingClient(
          heartbeatInterval: Duration.zero,
          autoReconnect: false,
        );
        final rejected = sc.onGiftRejected.first;
        final error = sc.onError.first;
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');

        final r = await rejected.timeout(const Duration(seconds: 3));
        expect(r.code, 'gift_forbidden');
        expect(r.roomId, 'r1');
        final e = await error.timeout(const Duration(seconds: 3));
        expect(e.code, OmniCastErrorCode.giftNotAllowed);
        expect(e.isRetryable, isFalse);
        await sc.dispose();
      },
    );

    test('server error codes map to typed gift errors', () {
      OmniCastError mapped(String code) => OmniCastError.fromSignaling(
        SignalingMessage(
          event: 'gift_rejected',
          roomId: 'r',
          userId: '',
          payload: {'code': code, 'message': 'm'},
        ),
      )!;
      expect(mapped('invalid_gift').code, OmniCastErrorCode.invalidGift);
      expect(mapped('room_not_found').code, OmniCastErrorCode.invalidGift);
      expect(
        mapped('gift_unavailable').code,
        OmniCastErrorCode.giftUnavailable,
      );
      expect(mapped('gift_unavailable').isRetryable, isTrue);
    });

    test(
      'sendGift uses the event the server routes, with coins, target and a transaction id',
      () async {
        final sc = SignalingClient(
          heartbeatInterval: Duration.zero,
          autoReconnect: false,
        );
        final state = RoomState()
          ..setSession(
            roomId: 'r1',
            userId: 'viewer',
            role: UserRole.viewer,
            hostId: 'host',
          );
        final im = InteractionManager(signalingClient: sc, roomState: state);
        await sc.connect(wsUrl: server.wsUri.toString(), token: 'jwt');

        final tx = im.sendGift(
          giftId: 'rose',
          amount: 3,
          coinValue: 5,
          giftName: 'Rose',
        );
        await _until(() => server.received.any((m) => m['event'] == 'gift'));

        final msg = server.received.firstWhere((m) => m['event'] == 'gift');
        final p = msg['payload'] as Map<String, dynamic>;
        expect(msg['room_id'], 'r1');
        expect(p['coins'], 15, reason: 'count x price, not the item count');
        expect(p['target_host_id'], 'host');
        expect(p['transaction_id'], tx);
        expect(tx, startsWith('tx_'));
        expect(tx, isNot(InteractionManager.newTransactionId()));

        // A retry with the caller's own id keeps that id, so the server can deduplicate it.
        expect(
          im.sendGift(giftId: 'rose', amount: 1, transactionId: 'order-77'),
          'order-77',
        );
        await _until(
          () => server.received.any(
            (m) => (m['payload'] as Map?)?['transaction_id'] == 'order-77',
          ),
        );
        await sc.dispose();
        state.dispose();
      },
    );

    test(
      'sendGift outside a room sends nothing and returns an empty id',
      () async {
        final sc = SignalingClient(
          heartbeatInterval: Duration.zero,
          autoReconnect: false,
        );
        final state = RoomState();
        final im = InteractionManager(signalingClient: sc, roomState: state);
        expect(im.sendGift(giftId: 'rose', amount: 1), isEmpty);
        await sc.dispose();
        state.dispose();
      },
    );

    test('the server broadcast (coins/new_score) parses into a GiftEvent', () {
      final e = GiftEvent.fromJson({
        'event': 'gift_processed',
        'sender_id': 'u9',
        'gift_id': 'rose',
        'coins': 15,
        'new_score': 400,
        'room_id': 'r1',
      });
      expect(e.senderId, 'u9');
      expect(e.giftId, 'rose');
      expect(e.coinValue, 15);
      expect(e.hostTotalCoins, 400);
    });
  });
}
