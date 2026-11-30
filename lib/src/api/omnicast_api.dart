import 'dart:convert';
import 'package:http/http.dart' as http;
import '../auth/omnicast_credentials.dart';
import '../core/omnicast_config.dart';
import '../core/omnicast_error.dart';
import '../core/omnicast_version.dart';
import '../models/room_models.dart';
import '../utils/omnicast_logger.dart';

/// REST API service for interacting with the OmniCast backend (fetching live rooms, server status, etc.).
class OmniCastApi {
  final OmniCastConfig config;
  final http.Client _client;

  OmniCastApi({required this.config, http.Client? client})
    : _client = client ?? http.Client();

  /// Whether a project API key + secret are configured (server-side or development use).
  bool get hasProjectCredentials =>
      (config.apiKey?.isNotEmpty ?? false) && (config.apiSecret?.isNotEmpty ?? false);

  /// Headers computed from the SDK initialization credentials. `X-API-KEY` / `X-API-SECRET` are what the server reads
  /// (HTTP header names are case-insensitive);
  /// they are only sent when both are configured, and never as a bearer token.
  Map<String, String> get defaultHeaders {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    if (hasProjectCredentials) {
      headers['X-API-KEY'] = config.apiKey!;
      headers['X-API-SECRET'] = config.apiSecret!;
    }
    return headers;
  }

  /// Resolves the base HTTP API URL from [OmniCastConfig.apiUrl] or derived from [OmniCastConfig.hostUrl].
  String get baseApiUrl {
    if (config.apiUrl != null && config.apiUrl!.isNotEmpty) {
      return config.apiUrl!.replaceAll(RegExp(r'/+$'), '');
    }
    final host = config.hostUrl.trim();
    if (host.startsWith('wss://')) {
      final replaced = host.replaceFirst('wss://', 'https://');
      return replaced
          .replaceAll(RegExp(r'/ws$'), '')
          .replaceAll(RegExp(r'/+$'), '');
    } else if (host.startsWith('ws://')) {
      final replaced = host.replaceFirst('ws://', 'http://');
      return replaced
          .replaceAll(RegExp(r'/ws$'), '')
          .replaceAll(RegExp(r'/+$'), '');
    }
    return host.replaceAll(RegExp(r'/+$'), '');
  }

  Uri _apiUri(String path) {
    final base = baseApiUrl;
    final root = base.replaceAll(RegExp(r'/api$'), '');
    return Uri.parse('$root/api$path');
  }

  Map<String, dynamic>? _tryJson(String body) {
    try {
      final d = jsonDecode(body);
      return d is Map<String, dynamic> ? d : null;
    } catch (_) {
      return null;
    }
  }

  /// Asks the OmniCast server for a session token (`POST /api/auth/token`) using [OmniCastConfig.apiKey] and
  /// [OmniCastConfig.apiSecret]. The server decides the project from the key; the returned token is bound to it.
  ///
  /// This is the development path. In production your backend makes this call and your app uses
  /// [OmniCastConfig.tokenProvider].
  ///
  /// Throws [OmniCastException]: `noCredentials`, `unauthorized` (bad key/secret), `tenantSuspended`,
  /// `rateLimited`, `invalidRoomId`/`invalidUserId`, `connectionFailed`.
  Future<OmniCastCredentials> fetchToken(
    OmniCastTokenRequest request, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!hasProjectCredentials) {
      throw const OmniCastException(OmniCastError(
        code: OmniCastErrorCode.noCredentials,
        message: 'apiKey and apiSecret are required to request a token',
      ));
    }
    final body = jsonEncode({
      'api_key': config.apiKey,
      'api_secret': config.apiSecret,
      ...request.toJson(),
    });

    http.Response response;
    try {
      response = await _client.post(_apiUri('/auth/token'), headers: defaultHeaders, body: body).timeout(timeout);
    } catch (e) {
      throw OmniCastException(OmniCastError(
        code: OmniCastErrorCode.connectionFailed,
        message: 'Could not reach the OmniCast server to get a token: $e',
      ));
    }

    final json = _tryJson(response.body);
    if (response.statusCode != 200) {
      throw OmniCastException(OmniCastError.fromHttp(response.statusCode, body: response.body, json: json));
    }
    try {
      return OmniCastCredentials.fromServerJson(json ?? const {});
    } on FormatException catch (e) {
      throw OmniCastException(OmniCastError(
        code: OmniCastErrorCode.unknown,
        message: 'Unexpected token response: ${e.message}',
        statusCode: response.statusCode,
      ));
    }
  }

  /// Fetches STUN/TURN servers with short-lived TURN credentials (`GET /api/ice-servers`).
  /// Returns an empty list when the endpoint is unavailable (the SDK then keeps its configured servers).
  Future<List<Map<String, dynamic>>> fetchIceServers({
    String? userId,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      final uri = _apiUri('/ice-servers').replace(queryParameters: {'user_id': ?userId});
      final response = await _client.get(uri, headers: defaultHeaders).timeout(timeout);
      if (response.statusCode != 200) return const [];
      final json = _tryJson(response.body);
      final list = json?['iceServers'] ?? json?['ice_servers'];
      if (list is! List) return const [];
      return list.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
    } catch (e) {
      OmniCastLogger.log('[OmniCastApi] ICE server fetch failed: $e');
      return const [];
    }
  }

  /// Fetches active live broadcasting rooms from the backend (`GET /rooms` or `GET /api/rooms`).
  Future<List<RoomModel>> getLiveRooms({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final base = baseApiUrl;
    final root = base.replaceAll(RegExp(r'/api$'), '');

    // With a project key + secret use the authenticated, project-scoped listing first. The unauthenticated `/rooms`
    // only ever shows the server's default project, so it is the fallback (single-project / demo servers).
    final authenticated = base != root ? '$base/rooms' : '$root/api/rooms';
    final candidateUrls = <String>[
      if (hasProjectCredentials) authenticated,
      '$root/rooms',
      if (!hasProjectCredentials) authenticated,
    ];

    Exception? lastError;

    for (final urlString in candidateUrls) {
      final uri = Uri.parse(urlString);
      try {
        final response = await _client
            .get(uri, headers: defaultHeaders)
            .timeout(timeout);

        OmniCastLogger.log(
          '[OmniCastApi] Rooms response from $urlString (${response.statusCode}): ${response.body}',
        );

        if (response.statusCode == 200) {
          final body = response.body.trim();
          if (body.isEmpty || body == 'null') return [];

          try {
            final decoded = jsonDecode(body);
            List roomList = [];

            if (decoded is List) {
              roomList = decoded;
            } else if (decoded is Map<String, dynamic>) {
              if (decoded['rooms'] is List) {
                roomList = decoded['rooms'] as List;
              } else if (decoded['rooms'] is Map<String, dynamic>) {
                roomList = (decoded['rooms'] as Map<String, dynamic>).values
                    .toList();
              } else if (decoded['data'] is List) {
                roomList = decoded['data'] as List;
              } else if (decoded['active_rooms'] is List) {
                roomList = decoded['active_rooms'] as List;
              } else if (decoded['result'] is List) {
                roomList = decoded['result'] as List;
              }
            }

            final rooms = roomList
                .whereType<Map<String, dynamic>>()
                .map((item) => RoomModel.fromJson(item))
                .toList();

            return rooms;
          } catch (e) {
            OmniCastLogger.error('[OmniCastApi] JSON Parsing Error: $e');
            rethrow;
          }
        } else if (response.statusCode == 404 || response.statusCode == 204) {
          continue; // Try next candidate endpoint
        } else {
          lastError = Exception(
            'OmniCastApi.getLiveRooms failed ($urlString): ${response.statusCode} - ${response.body}',
          );
        }
      } catch (e) {
        lastError = Exception(
          'OmniCastApi.getLiveRooms request error ($urlString): $e',
        );
      }
    }

    if (lastError != null) {
      OmniCastLogger.error(
        '[OmniCastApi] Error fetching live rooms: $lastError',
      );
      return []; // Graceful fallback to empty list instead of throwing
    }

    return [];
  }

  /// Fetches a single room's details including active viewers (`GET /rooms/{roomId}`).
  Future<Map<String, dynamic>?> getRoom(
    String roomId, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final base = baseApiUrl;
    final root = base.replaceAll(RegExp(r'/api$'), '');
    final candidateUrls = [
      '$root/rooms/$roomId',
      if (base != root) '$base/rooms/$roomId' else '$root/api/rooms/$roomId',
    ];

    for (final urlString in candidateUrls) {
      try {
        final response = await _client
            .get(Uri.parse(urlString), headers: defaultHeaders)
            .timeout(timeout);
        if (response.statusCode == 200 && response.body.isNotEmpty) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            return decoded;
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Reads `GET /health` and compares the server's protocol version with the one this SDK was built for.
  /// Never throws: an unreachable server or one without versioning yields [ServerCompatibilityStatus.unknown].
  Future<ServerCompatibility> checkServerCompatibility({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final root = baseApiUrl.replaceAll(RegExp(r'/api$'), '');
    try {
      final response = await _client
          .get(Uri.parse('$root/health'), headers: defaultHeaders)
          .timeout(timeout);
      // A draining server answers 503 with the same body: it still tells us its version.
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        return ServerCompatibility.evaluate(
          serverProtocol: (decoded['protocol_version'] as num?)?.toInt(),
          minSdkProtocol: (decoded['min_sdk_protocol'] as num?)?.toInt(),
        );
      }
    } catch (_) {}
    return const ServerCompatibility(ServerCompatibilityStatus.unknown);
  }

  /// Disposes the underlying HTTP client.
  void dispose() {
    _client.close();
  }
}
