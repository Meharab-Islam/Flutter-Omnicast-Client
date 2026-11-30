import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omnicast_client/omnicast_client.dart';

/// Records requests and answers with canned responses.
class _Recorder {
  final List<http.Request> requests = [];
  final http.Response Function(http.Request) respond;
  _Recorder(this.respond);

  MockClient get client => MockClient((req) async {
        requests.add(req);
        return respond(req);
      });
}

http.Response _json(int status, Object body) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

OmniCastConfig _cfg({
  String? apiKey = 'ak_test',
  String? apiSecret = 'sk_test',
  OmniCastTokenProvider? provider,
  bool legacy = false,
  bool fetchIce = true,
}) =>
    OmniCastConfig.fromServer(
      serverUrl: 'http://127.0.0.1:1',
      apiKey: apiKey,
      apiSecret: apiSecret,
      tokenProvider: provider,
      legacyLocalTokens: legacy,
      autoFetchIceServers: fetchIce,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ids mirror the server rules', () {
    test('valid room ids', () {
      for (final id in ['room-101', 'Room_1', 'a.b-c_d', '123', 'x' * 128]) {
        expect(OmniCastIds.roomIdProblem(id), isNull, reason: id);
      }
    });

    test('invalid room ids', () {
      for (final id in ['', 'a b', 'a/b', 'a*b', 'room?', 'x[1]', 'a:b', 'café', 'x' * 129, 'line\n']) {
        expect(OmniCastIds.roomIdProblem(id), isNotNull, reason: id);
      }
      expect(() => OmniCastIds.checkRoomId('a b'), throwsA(isA<OmniCastException>()));
    });

    test('user ids', () {
      for (final id in ['u1', 'john@example.com', 'uuid-1234-abcd', '12345']) {
        expect(OmniCastIds.userIdProblem(id), isNull, reason: id);
      }
      for (final id in ['', 'a b', 'a*b', 'a?b', 'a[b', 'a]b', r'a\b', 'x' * 129]) {
        expect(OmniCastIds.userIdProblem(id), isNotNull, reason: id);
      }
    });
  });

  group('server errors become typed errors', () {
    SignalingMessage ev(Map<String, dynamic> payload, {String room = ''}) =>
        SignalingMessage.fromJson({'event': 'error', 'room_id': room, 'payload': payload});

    test('quota error carries the limit name and room', () {
      final e = OmniCastError.fromSignaling(ev({
        'code': 'tenant_limit_exceeded',
        'limit': 'max_concurrent_rooms',
        'status_code': 429,
        'message': 'Your project has reached its maximum number of concurrent rooms',
        'room_id': 'r3',
      }))!;
      expect(e.code, OmniCastErrorCode.tenantLimitExceeded);
      expect(e.limit, 'max_concurrent_rooms');
      expect(e.roomId, 'r3');
      expect(e.statusCode, 429);
      expect(e.isSessionFatal, isTrue);
      expect(e.isRetryable, isTrue);
    });

    test('every documented server code maps', () {
      const map = {
        'room_full': OmniCastErrorCode.roomFull,
        'forbidden_room': OmniCastErrorCode.forbiddenRoom,
        'forbidden_publish': OmniCastErrorCode.forbiddenPublish,
        'forbidden_pk': OmniCastErrorCode.forbiddenPk,
        'invalid_room_id': OmniCastErrorCode.invalidRoomId,
        'user_banned': OmniCastErrorCode.userBanned,
        'rate_limited': OmniCastErrorCode.rateLimited,
        'seat_limit_reached': OmniCastErrorCode.seatLimitReached,
        'not_in_room': OmniCastErrorCode.notInRoom,
        'unauthorized': OmniCastErrorCode.notPermitted,
      };
      map.forEach((server, expected) {
        expect(OmniCastError.fromSignaling(ev({'code': server, 'message': 'x'}))!.code, expected, reason: server);
      });
    });

    test('older servers without a code are still understood', () {
      expect(
        OmniCastError.fromSignaling(ev({'status_code': 503, 'error': 'Service Unavailable: Server is draining'}))!.code,
        OmniCastErrorCode.serverDraining,
      );
      expect(
        OmniCastError.fromSignaling(ev({'status_code': 403, 'error': 'Forbidden: token claims do not permit publishing'}))!.code,
        OmniCastErrorCode.forbiddenPublish,
      );
      expect(OmniCastError.fromSignaling(ev({'foo': 'bar'}))!.code, OmniCastErrorCode.unknown);
    });

    test('non-error events are ignored', () {
      expect(OmniCastError.fromSignaling(const SignalingMessage(event: 'chat', roomId: '', userId: '')), isNull);
    });

    test('a per-action "unauthorized" is not a fatal token problem', () {
      final e = OmniCastError.fromSignaling(ev({'code': 'unauthorized', 'message': 'Only the Host can end this room'}))!;
      expect(e.isSessionFatal, isFalse);
    });

    test('HTTP statuses map to codes', () {
      expect(OmniCastError.fromHttp(401).code, OmniCastErrorCode.unauthorized);
      expect(OmniCastError.fromHttp(403).code, OmniCastErrorCode.tenantSuspended);
      expect(OmniCastError.fromHttp(429).code, OmniCastErrorCode.rateLimited);
      expect(OmniCastError.fromHttp(503).code, OmniCastErrorCode.serverDraining);
      expect(OmniCastError.fromHttp(400, json: {'error': 'room_id may only contain letters'}).code, OmniCastErrorCode.invalidRoomId);
      expect(OmniCastError.fromHttp(429, json: {'code': 'tenant_limit_exceeded', 'limit': 'x'}).code, OmniCastErrorCode.tenantLimitExceeded);
    });
  });

  group('credentials', () {
    test('parse the server token response incl. TURN servers', () {
      final c = OmniCastCredentials.fromServerJson({
        'token': 'jwt.token.sig',
        'expires_in': 86400,
        'ice_servers': [
          {'urls': ['stun:s:3478']},
          {'urls': ['turn:t:3478?transport=udp'], 'username': 'u', 'credential': 'p'},
        ],
      });
      expect(c.token, 'jwt.token.sig');
      expect(c.iceServers, hasLength(2));
      expect(c.iceServers![1]['username'], 'u');
      expect(c.isExpired, isFalse);
      expect(() => OmniCastCredentials.fromServerJson({'nope': 1}), throwsFormatException);
    });
  });

  group('OmniCastApi.fetchToken (server-issued, project-bound tokens)', () {
    test('sends key+secret as the server expects and parses the answer', () async {
      final rec = _Recorder((_) => _json(200, {
            'status': 'success',
            'token': 'T',
            'expires_in': 3600,
            'ice_servers': [
              {'urls': ['turn:x'], 'username': 'u', 'credential': 'c'}
            ],
          }));
      final api = OmniCastApi(config: _cfg(), client: rec.client);

      final creds = await api.fetchToken(const OmniCastTokenRequest(
        userId: 'user-1',
        roomId: 'room-9',
        role: 'host',
        userName: 'Alex',
      ));

      expect(creds.token, 'T');
      expect(creds.iceServers, isNotEmpty);
      final req = rec.requests.single;
      expect(req.method, 'POST');
      expect(req.url.toString(), 'http://127.0.0.1:1/api/auth/token');
      expect(req.headers['X-API-Key'], 'ak_test');
      expect(req.headers['X-API-Secret'], 'sk_test');
      expect(req.headers.containsKey('Authorization'), isFalse, reason: 'the key must not travel as a bearer token');
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      expect(body['api_key'], 'ak_test');
      expect(body['api_secret'], 'sk_test');
      expect(body['user_id'], 'user-1');
      expect(body['room_id'], 'room-9');
      expect(body['role'], 'host');
      expect(body['user_name'], 'Alex');
      expect(body.containsKey('tid'), isFalse, reason: 'the project comes from the key, never from the client');
    });

    test('maps failures to typed exceptions', () async {
      Future<OmniCastErrorCode> codeFor(http.Response Function(http.Request) r) async {
        final api = OmniCastApi(config: _cfg(), client: _Recorder(r).client);
        try {
          await api.fetchToken(const OmniCastTokenRequest(userId: 'u', role: 'viewer'));
        } on OmniCastException catch (e) {
          return e.code;
        }
        fail('expected an OmniCastException');
      }

      expect(await codeFor((_) => _json(401, {'error': 'Unauthorized: invalid api_key or api_secret'})), OmniCastErrorCode.unauthorized);
      expect(await codeFor((_) => _json(403, {'error': 'Forbidden: tenant is suspended'})), OmniCastErrorCode.tenantSuspended);
      expect(await codeFor((_) => _json(429, {'error': 'API rate limit exceeded for this project'})), OmniCastErrorCode.rateLimited);
      expect(await codeFor((_) => _json(400, {'error': "room_id may only contain letters, digits, '.', '_' and '-' (max 128)"})), OmniCastErrorCode.invalidRoomId);
      expect(await codeFor((_) => _json(200, {'status': 'success'})), OmniCastErrorCode.unknown);

      final offline = OmniCastApi(config: _cfg(), client: MockClient((_) async => throw Exception('no route')));
      await expectLater(
        offline.fetchToken(const OmniCastTokenRequest(userId: 'u', role: 'viewer')),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.connectionFailed)),
      );
    });

    test('refuses to call the server without key and secret', () async {
      final api = OmniCastApi(config: _cfg(apiKey: null, apiSecret: null), client: _Recorder((_) => _json(200, {})).client);
      await expectLater(
        api.fetchToken(const OmniCastTokenRequest(userId: 'u', role: 'viewer')),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.noCredentials)),
      );
    });
  });

  group('room listing is project scoped', () {
    test('with a project key the authenticated listing is tried first', () async {
      final rec = _Recorder((_) => _json(200, [
            {'room_id': 'mine', 'room_name': 'Mine', 'host_id': 'h', 'viewer_count': 3, 'created_at': '2026-01-01T00:00:00Z'}
          ]));
      final api = OmniCastApi(config: _cfg(), client: rec.client);
      final rooms = await api.getLiveRooms();
      expect(rec.requests.first.url.path, '/api/rooms');
      expect(rec.requests.first.headers['X-API-Key'], 'ak_test');
      expect(rooms.single.roomId, 'mine');
    });

    test('without credentials only the public (default project) listing is tried first', () async {
      final rec = _Recorder((_) => _json(200, <dynamic>[]));
      final api = OmniCastApi(config: _cfg(apiKey: null, apiSecret: null), client: rec.client);
      await api.getLiveRooms();
      expect(rec.requests.first.url.path, '/rooms');
      expect(rec.requests.first.headers.containsKey('X-API-Key'), isFalse);
    });
  });

  group('OmniCastAuth chooses the token source', () {
    test('explicit token beats everything', () async {
      final auth = OmniCastAuth(config: _cfg(provider: (_) async => throw StateError('must not be called')));
      final c = await auth.resolve(const OmniCastTokenRequest(userId: 'u', role: 'viewer'), explicitToken: 'EXPLICIT');
      expect(c.token, 'EXPLICIT');
    });

    test('tokenProvider beats project key/secret and receives the request', () async {
      final rec = _Recorder((_) => _json(200, {'token': 'FROM_SERVER'}));
      OmniCastTokenRequest? seen;
      final auth = OmniCastAuth(
        config: _cfg(
          fetchIce: false,
          provider: (r) async {
            seen = r;
            return const OmniCastCredentials(token: 'FROM_BACKEND');
          },
        ),
        api: OmniCastApi(config: _cfg(), client: rec.client),
      );
      final c = await auth.resolve(const OmniCastTokenRequest(userId: 'u1', roomId: 'r1', role: 'host'));
      expect(c.token, 'FROM_BACKEND');
      expect(seen!.userId, 'u1');
      expect(seen!.roomId, 'r1');
      expect(seen!.role, 'host');
      expect(rec.requests, isEmpty, reason: 'the server must not be called when a provider exists');
    });

    test('provider without TURN servers gets them from the server once (cached)', () async {
      final rec = _Recorder((r) => r.url.path.endsWith('/ice-servers')
          ? _json(200, {
              'iceServers': [
                {'urls': ['turn:t:3478'], 'username': 'u', 'credential': 'p'}
              ]
            })
          : _json(404, {}));
      final cfg = _cfg(provider: (_) async => const OmniCastCredentials(token: 'T'));
      final auth = OmniCastAuth(config: cfg, api: OmniCastApi(config: cfg, client: rec.client));

      final first = await auth.resolve(const OmniCastTokenRequest(userId: 'u', role: 'viewer'));
      final second = await auth.resolve(const OmniCastTokenRequest(userId: 'u', role: 'viewer'));
      expect(first.iceServers!.single['username'], 'u');
      expect(second.iceServers, isNotNull);
      expect(rec.requests, hasLength(1), reason: 'ICE servers are cached');
    });

    test('provider failures surface as typed errors', () async {
      final auth = OmniCastAuth(config: _cfg(provider: (_) async => throw Exception('backend down')));
      await expectLater(
        auth.resolve(const OmniCastTokenRequest(userId: 'u', role: 'viewer')),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.noCredentials)),
      );
    });

    test('key+secret ask the server (project-bound) and never sign locally', () async {
      final rec = _Recorder((_) => _json(200, {'token': 'SERVER_ISSUED'}));
      final cfg = _cfg();
      final auth = OmniCastAuth(config: cfg, api: OmniCastApi(config: cfg, client: rec.client));
      final c = await auth.resolve(const OmniCastTokenRequest(userId: 'u', roomId: 'r', role: 'viewer'));
      expect(c.token, 'SERVER_ISSUED');
      expect(rec.requests.single.url.path, '/api/auth/token');
    });

    test('legacy local signing only when explicitly enabled', () async {
      final cfg = _cfg(legacy: true, apiKey: null, apiSecret: 'sk_test');
      final c = await OmniCastAuth(config: cfg).resolve(const OmniCastTokenRequest(userId: 'u', roomId: 'r', role: 'viewer'));
      expect(c.token.split('.'), hasLength(3));

      final off = OmniCastAuth(config: _cfg(apiKey: null, apiSecret: 'sk_test'));
      await expectLater(
        off.resolve(const OmniCastTokenRequest(userId: 'u', roomId: 'r', role: 'viewer')),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.noCredentials)),
      );
    });

    test('no credentials at all is a clear error', () async {
      final auth = OmniCastAuth(config: _cfg(apiKey: null, apiSecret: null));
      expect(auth.canIssueTokens, isFalse);
      await expectLater(
        auth.resolve(const OmniCastTokenRequest(userId: 'u', role: 'viewer')),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.noCredentials)),
      );
    });
  });

  group('refused WebSocket handshakes are classified', () {
    Future<HttpServer> server(int status) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen((req) {
        req.response
          ..statusCode = status
          ..write('{"error":"nope"}')
          ..close();
      });
      return s;
    }

    Future<OmniCastErrorCode> codeFor(int status) async {
      HttpOverrides.global = null; // flutter_test blocks real sockets for HttpClient by default
      final s = await server(status);
      final client = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
      try {
        await client.connect(wsUrl: 'ws://127.0.0.1:${s.port}/ws', token: 'secret-token-value');
        fail('connect must fail');
      } on OmniCastException catch (e) {
        expect(e.message, isNot(contains('secret-token-value')), reason: 'tokens must not leak into errors');
        return e.code;
      } finally {
        await client.dispose();
        await s.close(force: true);
      }
    }

    test('401 -> unauthorized, 403 -> tenantSuspended, 503 -> serverDraining', () async {
      expect(await codeFor(401), OmniCastErrorCode.unauthorized);
      expect(await codeFor(403), OmniCastErrorCode.tenantSuspended);
      expect(await codeFor(503), OmniCastErrorCode.serverDraining);
    });

    test('anything else stays connectionFailed', () async {
      expect(await codeFor(500), OmniCastErrorCode.connectionFailed);
    });
  });

  group('SignalingClient surfaces server events', () {
    test('error events reach onError', () async {
      final client = SignalingClient();
      final got = client.onError.first;
      await client.handleRawMessage(jsonEncode({
        'event': 'error',
        'room_id': 'r1',
        'payload': {'code': 'room_full', 'message': 'Room has reached maximum viewer capacity', 'room_id': 'r1'},
      }));
      final err = await got.timeout(const Duration(seconds: 2));
      expect(err.code, OmniCastErrorCode.roomFull);
      expect(err.roomId, 'r1');
      await client.dispose();
    });

    test('room_list events reach onRoomList', () async {
      final client = SignalingClient();
      final got = client.onRoomList.first;
      await client.handleRawMessage(jsonEncode({
        'event': 'room_list',
        'payload': [
          {'room_id': 'a', 'room_name': 'A', 'host_id': 'h1', 'viewer_count': 2, 'created_at': '2026-01-01T00:00:00Z'},
          {'room_id': 'b', 'room_name': 'B', 'host_id': 'h2', 'viewer_count': 0, 'created_at': '2026-01-01T00:00:00Z'},
        ],
      }));
      final rooms = await got.timeout(const Duration(seconds: 2));
      expect(rooms.map((r) => r.roomId), ['a', 'b']);
      await client.dispose();
    });

    test('requestRoomList is empty when not connected', () async {
      final client = SignalingClient();
      expect(await client.requestRoomList(), isEmpty);
      await client.dispose();
    });

    test('chat sender comes from the server envelope, not the payload', () async {
      final client = SignalingClient();
      final got = client.onChat.first;
      await client.handleRawMessage(jsonEncode({
        'event': 'chat',
        'room_id': 'r1',
        'user_id': 'real-sender',
        'payload': {'id': '1', 'sender_id': 'the-host', 'sender_name': 'Host', 'text': 'hi'},
      }));
      final chat = await got.timeout(const Duration(seconds: 2));
      expect(chat.senderId, 'real-sender');
      expect(chat.text, 'hi');
      await client.dispose();
    });

    test('tokenExpiry reads the exp claim', () {
      final token = OmniCastTokenGenerator.generate(
        apiSecret: 'sk',
        roomId: 'r',
        userId: 'u',
        role: 'viewer',
        expiresIn: const Duration(hours: 1),
      );
      final exp = SignalingClient.tokenExpiry(token)!;
      expect(exp.isAfter(DateTime.now().add(const Duration(minutes: 59))), isTrue);
      expect(SignalingClient.tokenExpiry('garbage'), isNull);
      expect(SignalingClient.tokenExpiry(null), isNull);
    });
  });

  group('RoomManager', () {
    late RoomState state;
    late SignalingClient signaling;
    late MediaStreamManager media;
    late WebRTCManager rtc;

    setUp(() {
      state = RoomState();
      signaling = SignalingClient(autoReconnect: false);
      media = MediaStreamManager();
      rtc = WebRTCManager(mediaStreamManager: media);
    });

    tearDown(() async {
      await rtc.dispose();
      await media.dispose();
      await signaling.dispose();
      state.dispose();
    });

    RoomManager manager(OmniCastConfig cfg) =>
        RoomManager(signalingClient: signaling, webRTCManager: rtc, roomState: state, config: cfg);

    test('rejects invalid ids locally before any network call', () async {
      final calls = <OmniCastTokenRequest>[];
      final rm = manager(_cfg(provider: (r) async {
        calls.add(r);
        return const OmniCastCredentials(token: 'T');
      }));

      await expectLater(rm.createRoom(roomId: 'my room', userId: 'u'),
          throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.invalidRoomId)));
      await expectLater(rm.joinRoom(roomId: 'ok-room', userId: 'bad user'),
          throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.invalidUserId)));
      expect(calls, isEmpty);
      expect(state.isInRoom, isFalse);
      rm.dispose();
    });

    test('uses the token provider, role host/viewer, and applies the issued TURN servers', () async {
      final calls = <OmniCastTokenRequest>[];
      final rm = manager(OmniCastConfig.fromServer(
        hostUrl: 'ws://127.0.0.1:1/ws',
        apiUrl: 'http://127.0.0.1:1/api',
        tokenProvider: (r) async {
          calls.add(r);
          return OmniCastCredentials(token: 'TOKEN-${r.role}', iceServers: const [
            {'urls': ['turn:turn.example.com:3478'], 'username': 'user', 'credential': 'pass'},
          ]);
        },
      ));

      try {
        await rm.createRoom(roomId: 'room-1', userId: 'host-1', metadata: {'displayName': 'Alex'});
      } catch (_) {/* no media hardware / no server in unit tests */}
      expect(calls.single.role, 'host');
      expect(calls.single.roomId, 'room-1');
      expect(calls.single.userName, 'Alex');
      expect(signaling.token, 'TOKEN-host');
      expect((rtc.rtcConfiguration['iceServers'] as List).single['username'], 'user');

      try {
        await rm.joinRoom(roomId: 'room-2', userId: 'viewer-1');
      } catch (_) {}
      expect(calls.last.role, 'viewer');
      expect(calls.last.roomId, 'room-2');
      expect(signaling.token, 'TOKEN-viewer');
      rm.dispose();
    });

    test('no credentials gives a clear error instead of an anonymous socket', () async {
      final rm = manager(OmniCastConfig.fromServer(hostUrl: 'ws://127.0.0.1:1/ws'));
      await expectLater(rm.joinRoom(roomId: 'room-1', userId: 'u'),
          throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.noCredentials)));
      rm.dispose();
    });

    test('a refused join tears the half-started session down', () async {
      final rm = manager(_cfg());
      state.setSession(roomId: 'room-1', userId: 'u', role: UserRole.viewer);
      expect(state.isInRoom, isTrue);

      await signaling.handleRawMessage(jsonEncode({
        'event': 'error',
        'room_id': 'room-1',
        'payload': {'code': 'tenant_limit_exceeded', 'limit': 'max_participants_total', 'room_id': 'room-1'},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(state.isInRoom, isFalse);
      rm.dispose();
    });

    test('errors about another room or non-fatal errors keep the session', () async {
      final rm = manager(_cfg());
      state.setSession(roomId: 'room-1', userId: 'u', role: UserRole.viewer);

      await signaling.handleRawMessage(jsonEncode({
        'event': 'error',
        'payload': {'code': 'room_full', 'room_id': 'some-other-room'},
      }));
      await signaling.handleRawMessage(jsonEncode({
        'event': 'error',
        'room_id': 'room-1',
        'payload': {'code': 'rate_limited', 'room_id': 'room-1'},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(state.isInRoom, isTrue);
      rm.dispose();
    });
  });
}
