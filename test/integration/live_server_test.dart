// Contract test against a REAL OmniCast server. Skipped unless these environment variables are set:
//
//   OMNICAST_LIVE_URL        e.g. http://127.0.0.1:18080
//   OMNICAST_LIVE_KEY        API key of a project limited to ONE concurrent room (max_concurrent_rooms: 1)
//   OMNICAST_LIVE_SECRET     its secret
//   OMNICAST_LIVE_OTHER_KEY  API key of a second, unrelated project
//   OMNICAST_LIVE_OTHER_SECRET
//
//   flutter test test/integration/live_server_test.dart \
//     --dart-define=... (not needed; the variables are read from the process environment)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

String? _env(String k) {
  final v = Platform.environment[k];
  return (v == null || v.isEmpty) ? null : v;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final url = _env('OMNICAST_LIVE_URL');
  final key = _env('OMNICAST_LIVE_KEY');
  final secret = _env('OMNICAST_LIVE_SECRET');
  final otherKey = _env('OMNICAST_LIVE_OTHER_KEY');
  final otherSecret = _env('OMNICAST_LIVE_OTHER_SECRET');
  final skip = (url == null || key == null || secret == null || otherKey == null || otherSecret == null)
      ? 'set OMNICAST_LIVE_URL / _KEY / _SECRET / _OTHER_KEY / _OTHER_SECRET to run against a real server'
      : null;

  setUpAll(() {
    HttpOverrides.global = null; // flutter_test blocks real HTTP by default
  });

  OmniCastConfig cfg(String k, String s) => OmniCastConfig.fromServer(serverUrl: url!, apiKey: k, apiSecret: s);

  Future<SignalingClient> connect(OmniCastConfig c, String userId, {String? roomId, String role = 'viewer'}) async {
    final creds = await OmniCastAuth(config: c).resolve(OmniCastTokenRequest(userId: userId, roomId: roomId, role: role));
    final sc = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    await sc.connect(wsUrl: c.hostUrl, token: creds.token);
    return sc;
  }

  Future<OmniCastError> nextError(SignalingClient sc) => sc.onError.first.timeout(const Duration(seconds: 5));

  test('the server issues a project-bound token with TURN credentials', () async {
    final api = OmniCastApi(config: cfg(key!, secret!));
    final creds = await api.fetchToken(const OmniCastTokenRequest(userId: 'sdk-user', roomId: 'sdk-room', role: 'viewer'));
    expect(creds.token.split('.'), hasLength(3));
    expect(creds.iceServers, isNotEmpty);
    expect(creds.iceServers!.any((s) => s.containsKey('username')), isTrue, reason: 'TURN credentials expected');
    expect(creds.isExpired, isFalse);
    api.dispose();
  }, skip: skip);

  test('wrong secret and bad ids are typed errors', () async {
    final bad = OmniCastApi(config: cfg(key!, 'definitely-wrong'));
    await expectLater(
      bad.fetchToken(const OmniCastTokenRequest(userId: 'u', role: 'viewer')),
      throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.unauthorized)),
    );
    final api = OmniCastApi(config: cfg(key, secret!));
    await expectLater(
      api.fetchToken(const OmniCastTokenRequest(userId: 'u', roomId: 'no spaces', role: 'viewer')),
      throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.invalidRoomId)),
    );
  }, skip: skip);

  test('a rejected token fails the handshake with unauthorized, not a vague error', () async {
    final sc = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    await expectLater(
      sc.connect(wsUrl: cfg(key!, secret!).hostUrl, token: 'not.a.token'),
      throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.unauthorized)),
    );
    await sc.dispose();
  }, skip: skip);

  test('a lobby token connects and lists rooms over the socket', () async {
    final sc = await connect(cfg(key!, secret!), 'lobby-user');
    expect(sc.isConnected, isTrue);
    final rooms = await sc.requestRoomList();
    expect(rooms, isA<List<RoomModel>>());
    await sc.dispose();
  }, skip: skip);

  test('project quota: the 2nd concurrent room is refused with tenantLimitExceeded', () async {
    final c = cfg(key!, secret!);
    final first = await connect(c, 'quota-host-1', roomId: 'quota-room-1', role: 'host');
    first.send(const SignalingMessage(event: 'create_room', roomId: 'quota-room-1', userId: 'quota-host-1', payload: {'sdp': 'v=0', 'type': 'offer'}));
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final second = await connect(c, 'quota-host-2', roomId: 'quota-room-2', role: 'host');
    final err = nextError(second);
    second.send(const SignalingMessage(event: 'create_room', roomId: 'quota-room-2', userId: 'quota-host-2', payload: {'sdp': 'v=0', 'type': 'offer'}));
    final e = await err;
    expect(e.code, OmniCastErrorCode.tenantLimitExceeded);
    expect(e.limit, 'max_concurrent_rooms');
    expect(e.isSessionFatal, isTrue);

    await first.dispose();
    await second.dispose();
  }, skip: skip);

  test('another project cannot see this project\'s rooms', () async {
    final mine = await connect(cfg(key!, secret!), 'iso-me');
    final theirs = await connect(cfg(otherKey!, otherSecret!), 'iso-them');
    final mineRooms = await mine.requestRoomList();
    final theirRooms = await theirs.requestRoomList();
    expect(mineRooms.map((r) => r.roomId), contains('quota-room-1'));
    expect(theirRooms.map((r) => r.roomId), isNot(contains('quota-room-1')));
    for (final r in [...mineRooms, ...theirRooms]) {
      expect(r.roomId, isNot(contains('/')), reason: 'internal keys must never reach the app');
    }
    await mine.dispose();
    await theirs.dispose();
  }, skip: skip);

  test('a room-bound token cannot be used for another room', () async {
    final sc = await connect(cfg(key!, secret!), 'bound-user', roomId: 'bound-room');
    final err = nextError(sc);
    sc.send(const SignalingMessage(event: 'join_room', roomId: 'someone-elses-room', userId: 'bound-user', payload: {'sdp': 'v=0', 'type': 'offer'}));
    expect((await err).code, OmniCastErrorCode.forbiddenRoom);
    await sc.dispose();
  }, skip: skip);

  test('invalid room ids are refused by the server too', () async {
    final sc = await connect(cfg(key!, secret!), 'badid-user');
    final err = nextError(sc);
    sc.send(const SignalingMessage(event: 'join_room', roomId: 'a*b', userId: 'badid-user'));
    expect((await err).code, OmniCastErrorCode.invalidRoomId);
    await sc.dispose();
  }, skip: skip);
}
