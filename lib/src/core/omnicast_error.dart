import '../models/signaling_message.dart';

/// Machine-readable reasons the OmniCast server (or the SDK itself) can refuse or fail an action.
enum OmniCastErrorCode {
  /// The project (tenant) reached a quota. See [OmniCastError.limit] for which one, e.g.
  /// `max_concurrent_rooms` or `max_participants_total`.
  tenantLimitExceeded,

  /// The room has reached its maximum number of viewers.
  roomFull,

  /// The token does not grant access to the requested room, or you are not in that room.
  forbiddenRoom,

  /// You are not allowed to publish media (no stage seat granted by the host).
  forbiddenPublish,

  /// Only the host of a room may start, accept or stop PK battles.
  forbiddenPk,

  /// The PK opponent's room is not live (or the opponent host is unreachable), or no opponent room was named.
  pkTargetNotFound,

  /// A PK battle cannot start now: one of the rooms is already battling, the room was challenged against itself, or
  /// the challenger left before the request was accepted.
  pkUnavailable,

  /// The room id is not valid (allowed: letters, digits, `.`, `_`, `-`; max 128 characters).
  invalidRoomId,

  /// The user id is not valid (1-128 characters, no whitespace or `* ? [ ] \`).
  invalidUserId,

  /// The profile metadata is refused: more than 4096 bytes of JSON, more than 32 keys, or an empty / over-long key.
  invalidMetadata,

  /// You were banned from this room by the host.
  userBanned,

  /// Too many messages / requests in a short time.
  rateLimited,

  /// The host tried to accept a co-host but no stage seat is free.
  seatLimitReached,

  /// An action needs a room but this connection is not in one.
  notInRoom,

  /// The credentials / token were rejected (HTTP 401).
  unauthorized,

  /// The action is not allowed for this user (e.g. only the host can end the room or kick people).
  notPermitted,

  /// The project is suspended (HTTP 403).
  tenantSuspended,

  /// The server is draining for maintenance and does not accept new rooms.
  serverDraining,

  /// This server node is at its connection or memory limit and refuses NEW connections (HTTP 503 `node_full`).
  /// Retry after [OmniCastError.retryAfter]; a load balancer in front of several nodes will route the retry elsewhere.
  nodeFull,

  /// The server does not let app clients credit gifts over the WebSocket (`GIFT_WS_MODE=off`, the secure default).
  /// Deduct the coins in your own backend and let it call the server's `POST /api/gift`.
  giftNotAllowed,

  /// The gift was malformed (non-positive or too many coins, missing transaction id) or the room does not exist.
  invalidGift,

  /// The server could not check the gift's transaction id right now. Retry the SAME gift with the same transaction id.
  giftUnavailable,

  /// No way to obtain a token: configure a `tokenProvider`, or `apiKey` + `apiSecret` (development only).
  noCredentials,

  /// Network / WebSocket / HTTP failure.
  connectionFailed,

  /// The local WebRTC negotiation failed: the offer could not be created or applied, or the signaling message that
  /// carries it could not be sent.
  negotiationFailed,

  /// Anything else; see [OmniCastError.message] and [OmniCastError.serverCode].
  unknown,
}

/// A typed error, delivered on `OmniCastClient.onError` (asynchronous server refusals) and thrown as
/// [OmniCastException] from `Future`s (REST calls and local validation).
class OmniCastError {
  final OmniCastErrorCode code;

  /// Human readable description (safe to log; written for developers, not end users).
  final String message;

  /// For [OmniCastErrorCode.tenantLimitExceeded]: the quota name, e.g. `max_concurrent_rooms`.
  final String? limit;

  /// The room this refusal relates to, if any.
  final String? roomId;

  /// HTTP status (REST / WebSocket handshake) or the `status_code` the server put in the event.
  final int? statusCode;

  /// The raw `code` string the server sent (useful for codes this SDK version does not know yet).
  final String? serverCode;

  /// How long the server asked the client to wait before retrying (`Retry-After`), if it said so.
  final Duration? retryAfter;

  const OmniCastError({
    required this.code,
    required this.message,
    this.limit,
    this.roomId,
    this.statusCode,
    this.serverCode,
    this.retryAfter,
  });

  /// Whether the action can reasonably be retried after waiting (rate limits, full rooms, drains).
  bool get isRetryable =>
      code == OmniCastErrorCode.rateLimited ||
      code == OmniCastErrorCode.serverDraining ||
      code == OmniCastErrorCode.nodeFull ||
      code == OmniCastErrorCode.giftUnavailable ||
      code == OmniCastErrorCode.connectionFailed ||
      code == OmniCastErrorCode.roomFull ||
      code == OmniCastErrorCode.tenantLimitExceeded;

  /// Errors that mean the join / publish that was just attempted did not happen.
  bool get isSessionFatal => const {
    OmniCastErrorCode.tenantLimitExceeded,
    OmniCastErrorCode.roomFull,
    OmniCastErrorCode.forbiddenRoom,
    OmniCastErrorCode.invalidRoomId,
    OmniCastErrorCode.userBanned,
    OmniCastErrorCode.unauthorized,
    OmniCastErrorCode.tenantSuspended,
    OmniCastErrorCode.serverDraining,
    OmniCastErrorCode.nodeFull,
  }.contains(code);

  static OmniCastErrorCode codeFromServer(String? serverCode) {
    switch (serverCode) {
      case 'tenant_limit_exceeded':
        return OmniCastErrorCode.tenantLimitExceeded;
      case 'room_full':
        return OmniCastErrorCode.roomFull;
      case 'forbidden_room':
        return OmniCastErrorCode.forbiddenRoom;
      case 'forbidden_publish':
        return OmniCastErrorCode.forbiddenPublish;
      case 'forbidden_pk':
        return OmniCastErrorCode.forbiddenPk;
      case 'pk_target_not_found':
        return OmniCastErrorCode.pkTargetNotFound;
      case 'pk_unavailable':
        return OmniCastErrorCode.pkUnavailable;
      case 'invalid_room_id':
        return OmniCastErrorCode.invalidRoomId;
      case 'user_banned':
        return OmniCastErrorCode.userBanned;
      case 'rate_limited':
        return OmniCastErrorCode.rateLimited;
      case 'metadata_invalid':
        return OmniCastErrorCode.invalidMetadata;
      case 'node_full':
        return OmniCastErrorCode.nodeFull;
      case 'gift_forbidden':
        return OmniCastErrorCode.giftNotAllowed;
      case 'invalid_gift':
      case 'room_not_found':
        return OmniCastErrorCode.invalidGift;
      case 'gift_unavailable':
        return OmniCastErrorCode.giftUnavailable;
      case 'seat_limit_reached':
        return OmniCastErrorCode.seatLimitReached;
      case 'not_in_room':
        return OmniCastErrorCode.notInRoom;
      case 'unauthorized':
        // Sent by the server for an action this user may not perform; token rejection is an HTTP 401 instead.
        return OmniCastErrorCode.notPermitted;
      default:
        return OmniCastErrorCode.unknown;
    }
  }

  /// Builds an error from a server `error` or `gift_rejected` event. Returns null for any other event.
  static OmniCastError? fromSignaling(SignalingMessage msg) {
    if (msg.event != 'error' && msg.event != 'gift_rejected') return null;
    final p = msg.payload is Map
        ? Map<String, dynamic>.from(msg.payload as Map)
        : <String, dynamic>{};

    final serverCode = p['code'] is String ? p['code'] as String : null;
    final status = p['status_code'] is num
        ? (p['status_code'] as num).toInt()
        : null;
    final text = (p['message'] ?? p['error'] ?? '').toString();

    var code = codeFromServer(serverCode);
    if (code == OmniCastErrorCode.unknown) {
      // Older server responses carry only a status code and a text.
      if (status == 503 || text.toLowerCase().contains('draining')) {
        code = OmniCastErrorCode.serverDraining;
      } else if (status == 403 && text.toLowerCase().contains('publish')) {
        code = OmniCastErrorCode.forbiddenPublish;
      } else if (status == 429) {
        code = OmniCastErrorCode.rateLimited;
      }
    }

    final roomId = (p['room_id'] ?? msg.roomId).toString();
    return OmniCastError(
      code: code,
      message: text.isEmpty ? (serverCode ?? 'Server reported an error') : text,
      limit: p['limit'] is String ? p['limit'] as String : null,
      roomId: roomId.isEmpty ? null : roomId,
      statusCode: status,
      serverCode: serverCode,
    );
  }

  /// Maps an HTTP status (REST or WebSocket handshake) and optional server body to an error.
  static OmniCastError fromHttp(
    int status, {
    String? body,
    Map<String, dynamic>? json,
    Duration? retryAfter,
  }) {
    // `node_full` arrives as {"error": "node_full", "reason": "..."}; other codes as {"code": "..."}.
    final serverCode = json?['code'] is String
        ? json!['code'] as String
        : (json?['error'] == 'node_full' ? 'node_full' : null);
    final text = (json?['error'] ?? json?['message'] ?? body ?? 'HTTP $status')
        .toString();
    var code = codeFromServer(serverCode);
    if (code == OmniCastErrorCode.unknown) {
      switch (status) {
        case 400:
          code = text.toLowerCase().contains('room_id')
              ? OmniCastErrorCode.invalidRoomId
              : (text.toLowerCase().contains('user_id')
                    ? OmniCastErrorCode.invalidUserId
                    : OmniCastErrorCode.unknown);
          break;
        case 401:
          code = OmniCastErrorCode.unauthorized;
          break;
        case 403:
          code = OmniCastErrorCode.tenantSuspended;
          break;
        case 429:
          code = OmniCastErrorCode.rateLimited;
          break;
        case 503:
          code = OmniCastErrorCode.serverDraining;
          break;
      }
    }
    return OmniCastError(
      code: code,
      message: text,
      limit: json?['limit'] is String ? json!['limit'] as String : null,
      statusCode: status,
      serverCode: serverCode,
      retryAfter: retryAfter,
    );
  }

  @override
  String toString() =>
      'OmniCastError(${code.name}${limit != null ? ', limit: $limit' : ''}${roomId != null ? ', room: $roomId' : ''}: $message)';
}

/// Thrown by SDK `Future`s when an action cannot even be attempted or a REST call fails.
class OmniCastException implements Exception {
  final OmniCastError error;
  const OmniCastException(this.error);

  OmniCastErrorCode get code => error.code;
  String get message => error.message;

  @override
  String toString() =>
      'OmniCastException: ${error.message} [${error.code.name}]';
}
