/// What the SDK needs a token for. Passed to your [OmniCastTokenProvider].
class OmniCastTokenRequest {
  /// The user this token is for. Must be stable and unique inside your project.
  final String userId;

  /// The room the token is valid for. `null` requests a lobby token (can list rooms and join any room as a viewer).
  final String? roomId;

  /// `host` when creating a room, `viewer` when joining. Your backend decides what is actually granted.
  final String role;

  final String? userName;
  final String? avatarUrl;
  final bool? canPublish;
  final bool? canSubscribe;

  /// Profile values to sign into the token (level, VIP package, coin balance, entry effect...). Everybody in the room
  /// sees them and the user cannot change these keys later. A backend that issues tokens should fill them from its own
  /// database and ignore what the app sends.
  final Map<String, dynamic>? metadata;

  const OmniCastTokenRequest({
    required this.userId,
    this.roomId,
    required this.role,
    this.userName,
    this.avatarUrl,
    this.canPublish,
    this.canSubscribe,
    this.metadata,
  });

  /// JSON body suitable for forwarding to your own backend, which then calls the OmniCast server
  /// (`POST /api/auth/token`) with your API key and secret.
  Map<String, dynamic> toJson() => {
        'user_id': userId,
        'role': role,
        if (roomId != null) 'room_id': roomId,
        if (userName != null) 'user_name': userName,
        if (avatarUrl != null) 'avatar_url': avatarUrl,
        if (canPublish != null) 'can_publish': canPublish,
        if (canSubscribe != null) 'can_subscribe': canSubscribe,
        if (metadata != null && metadata!.isNotEmpty) 'metadata': metadata,
      };

  @override
  String toString() => 'OmniCastTokenRequest(user: $userId, room: $roomId, role: $role)';
}

/// A token for the WebSocket plus (optionally) the STUN/TURN servers to use with it.
class OmniCastCredentials {
  /// The session token. Opaque to your app.
  final String token;

  /// ICE servers in WebRTC format, e.g. `[{'urls': ['turn:...'], 'username': '...', 'credential': '...'}]`.
  /// The OmniCast server returns these with short-lived TURN credentials, which are required for users behind
  /// strict NATs / mobile carriers.
  final List<Map<String, dynamic>>? iceServers;

  /// When the token stops being accepted. The SDK asks the provider again before reconnecting after that.
  final DateTime? expiresAt;

  const OmniCastCredentials({required this.token, this.iceServers, this.expiresAt});

  bool get isExpired => expiresAt != null && DateTime.now().isAfter(expiresAt!.subtract(const Duration(minutes: 1)));

  /// Parses the response of the OmniCast server's `POST /api/auth/token`
  /// (`{"token": "...", "expires_in": 86400, "ice_servers": [{"urls": [...], "username": "...", "credential": "..."}]}`).
  /// Your backend can simply return that response body to the app and the app can feed it to this factory.
  factory OmniCastCredentials.fromServerJson(Map<String, dynamic> json) {
    final token = json['token'];
    if (token is! String || token.isEmpty) {
      throw const FormatException('response has no "token"');
    }
    List<Map<String, dynamic>>? ice;
    final rawIce = json['ice_servers'] ?? json['iceServers'];
    if (rawIce is List) {
      ice = rawIce.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    }
    DateTime? expires;
    final expiresIn = json['expires_in'];
    if (expiresIn is num) {
      expires = DateTime.now().add(Duration(seconds: expiresIn.toInt()));
    }
    return OmniCastCredentials(token: token, iceServers: ice, expiresAt: expires);
  }
}

/// Returns credentials for a user. Implement this by calling YOUR backend, which holds the API key and secret.
///
/// ```dart
/// OmniCastClient.init(
///   serverUrl: 'live.example.com',
///   tokenProvider: (req) async {
///     final res = await http.post(Uri.parse('https://api.example.com/live/token'),
///         headers: {'Authorization': 'Bearer $appUserSessionToken'},
///         body: jsonEncode(req.toJson()));
///     return OmniCastCredentials.fromServerJson(jsonDecode(res.body));
///   },
/// );
/// ```
typedef OmniCastTokenProvider = Future<OmniCastCredentials> Function(OmniCastTokenRequest request);
