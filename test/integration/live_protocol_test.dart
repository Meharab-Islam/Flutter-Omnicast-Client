// Wire-protocol contract test against a REAL OmniCast server started with ENABLE_DEMO_TOKEN=true. Skipped unless
//
//   OMNICAST_DEMO_URL   e.g. http://127.0.0.1:18080
//
// is set. It checks the parts of the protocol this SDK relies on for gifts and session resumption.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:omnicast_client/omnicast_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final url = Platform.environment['OMNICAST_DEMO_URL'];
  final skip = (url == null || url.isEmpty) ? 'set OMNICAST_DEMO_URL to run against a real server' : null;

  setUpAll(() => HttpOverrides.global = null);

  Future<String> demoToken(String user, String role, String room) async {
    final res = await http.get(Uri.parse('$url/auth/demo-token?user_id=$user&role=$role&room_id=$room'));
    expect(res.statusCode, 200, reason: 'start the server with ENABLE_DEMO_TOKEN=true');
    return (jsonDecode(res.body) as Map<String, dynamic>)['token'] as String;
  }

  String wsUrl() => '${url!.replaceFirst('http', 'ws')}/ws';

  test('the server issues a resume token (session_info) on every connection', () async {
    final sc = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    await sc.connect(wsUrl: wsUrl(), token: await demoToken('sdk-live-1', 'viewer', 'sdk-live-room'));
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (sc.resumeToken == null && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(sc.resumeToken, isNotNull);
    expect(sc.resumeWindow, greaterThan(Duration.zero));
    await sc.dispose();
  }, skip: skip);

  test('a gift sent the way the SDK sends it is routed, and refused with a typed error by default', () async {
    final sc = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    final state = RoomState()..setSession(roomId: 'sdk-live-room', userId: 'sdk-live-2', role: UserRole.viewer, hostId: 'h');
    final im = InteractionManager(signalingClient: sc, roomState: state);
    await sc.connect(wsUrl: wsUrl(), token: await demoToken('sdk-live-2', 'viewer', 'sdk-live-room'));

    final rejection = sc.onGiftRejected.first;
    im.sendGift(giftId: 'rose', amount: 1, coinValue: 5);
    final r = await rejection.timeout(const Duration(seconds: 5));
    // 'room_not_found' (no such room on this server) or 'gift_forbidden' (room exists): either proves the event was
    // routed to the gift handler and answered; the old `gift_processed` event name was silently ignored.
    expect(r.code, anyOf('gift_forbidden', 'room_not_found'));
    await sc.dispose();
    state.dispose();
  }, skip: skip);

  test('reconnecting with a resume token for a session that cannot be resumed never leaves the SDK hanging', () async {
    final sc = SignalingClient(heartbeatInterval: Duration.zero);
    await sc.connect(wsUrl: wsUrl(), token: await demoToken('sdk-live-3', 'viewer', 'sdk-live-room'));
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (sc.resumeToken == null && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final firstToken = sc.resumeToken;
    expect(firstToken, isNotNull);

    final reconnected = sc.onReconnected.first;
    await sc.debugDropConnection();
    await reconnected.timeout(const Duration(seconds: 10));
    expect(sc.resumeAttempted, isTrue);
    // Not in a room, so the server has nothing parked: it answers session_resume_failed or stays silent. Both end
    // in `false` within the window, which makes the SDK rejoin normally.
    expect(await sc.waitForResume(timeout: const Duration(seconds: 3)), isFalse);
    expect(sc.isConnected, isTrue);
    await sc.dispose();
  }, skip: skip);

  test('PK messages are understood by the real server: a non-host gets a typed forbiddenPk for each', () async {
    final sc = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    final state = RoomState()..setSession(roomId: 'sdk-live-room', userId: 'sdk-live-4', role: UserRole.host);
    final pk = PKManager(
      signalingClient: sc,
      webRTCManager: WebRTCManager(mediaStreamManager: MediaStreamManager()),
      roomState: state,
    );
    await sc.connect(wsUrl: wsUrl(), token: await demoToken('sdk-live-4', 'viewer', 'sdk-live-room'));

    // The SDK believes it is the host (local state), the server knows better: it owns no room.
    final codes = <OmniCastErrorCode>[];
    final sub = sc.onError.listen((e) => codes.add(e.code));
    pk.sendPKRequest(targetRoomId: 'other-room');
    pk.acceptPKRequest('b', opponentRoomId: 'other-room');
    pk.rejectPKRequest('b', opponentRoomId: 'other-room');
    pk.endPK('b');
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (codes.length < 4 && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(codes, everyElement(OmniCastErrorCode.forbiddenPk));
    expect(codes, hasLength(4));
    await sub.cancel();
    await pk.dispose();
    await sc.dispose();
    state.dispose();
  }, skip: skip);

  // Needs a second server started with MAX_CLIENTS=1:  OMNICAST_DEMO_FULL_URL=http://127.0.0.1:18081
  final fullUrl = Platform.environment['OMNICAST_DEMO_FULL_URL'];
  test('a full node refuses new connections with a typed, retryable nodeFull error', () async {
    Future<String> tokenFor(String user) async {
      final res = await http.get(Uri.parse('$fullUrl/auth/demo-token?user_id=$user&role=viewer&room_id=r'));
      return (jsonDecode(res.body) as Map<String, dynamic>)['token'] as String;
    }

    final wsFull = '${fullUrl!.replaceFirst('http', 'ws')}/ws';
    final first = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    await first.connect(wsUrl: wsFull, token: await tokenFor('full-1'));

    final second = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    try {
      await second.connect(wsUrl: wsFull, token: await tokenFor('full-2'));
      fail('the second connection should have been refused');
    } on OmniCastException catch (e) {
      expect(e.code, OmniCastErrorCode.nodeFull);
      expect(e.error.isRetryable, isTrue);
      expect(e.error.retryAfter, const Duration(seconds: 5));
    }
    await first.dispose();
    await second.dispose();
  }, skip: (fullUrl == null || fullUrl.isEmpty) ? 'set OMNICAST_DEMO_FULL_URL (server with MAX_CLIENTS=1)' : null);
}
