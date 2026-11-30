// The "three values" setup, against a REAL server started with API_KEY / API_SECRET (a single default project):
//
//   OMNICAST_KEYSECRET_URL     e.g. http://127.0.0.1:18090
//   OMNICAST_KEYSECRET_KEY     the server's API_KEY
//   OMNICAST_KEYSECRET_SECRET  the server's API_SECRET
//
// Skipped unless all three are set. Shows that `OmniCastClient.init(serverUrl, apiKey, apiSecret)` is all an app
// needs: the SDK fetches its own tokens and TURN servers, connects, and lists rooms.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  String? env(String k) {
    final v = Platform.environment[k];
    return (v == null || v.isEmpty) ? null : v;
  }

  final url = env('OMNICAST_KEYSECRET_URL');
  final key = env('OMNICAST_KEYSECRET_KEY');
  final secret = env('OMNICAST_KEYSECRET_SECRET');
  final skip = (url == null || key == null || secret == null)
      ? 'set OMNICAST_KEYSECRET_URL / _KEY / _SECRET to run against a real server'
      : null;

  setUpAll(() => HttpOverrides.global = null);

  test('init with only serverUrl + apiKey + apiSecret connects and lists rooms', () async {
    final client = await OmniCastClient.init(
      serverUrl: url!,
      apiKey: key!,
      apiSecret: secret!,
      lobbyUserId: 'sdk-three-values',
    );
    addTearDown(client.dispose);

    expect(client.signaling.isConnected, isTrue);
    final rooms = await client.fetchRooms();
    expect(rooms, isA<List<RoomModel>>());
    expect((await client.checkServerCompatibility()).canConnect, isTrue);
  }, skip: skip);

  test('the SDK asks the server for host and viewer tokens by itself', () async {
    final config = OmniCastConfig.fromServer(serverUrl: url!, apiKey: key!, apiSecret: secret!);
    final auth = OmniCastAuth(config: config);
    final host = await auth.resolve(OmniCastTokenRequest(userId: 'h1', roomId: 'room-1', role: 'host'));
    final viewer = await auth.resolve(OmniCastTokenRequest(userId: 'v1', roomId: 'room-1', role: 'viewer'));
    expect(host.token, isNotEmpty);
    expect(viewer.token, isNotEmpty);
    expect(host.token, isNot(viewer.token));
    expect(host.iceServers, isNotEmpty, reason: 'TURN/STUN servers come with the token');
  }, skip: skip);

  test('a wrong secret is a typed unauthorized error, not a hang', () async {
    final config = OmniCastConfig.fromServer(serverUrl: url!, apiKey: key!, apiSecret: 'definitely-wrong-secret');
    final auth = OmniCastAuth(config: config);
    await expectLater(
      auth.resolve(OmniCastTokenRequest(userId: 'x', role: 'viewer')),
      throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.unauthorized)),
    );
  }, skip: skip);
}
