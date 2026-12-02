import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/fake_ws_channel.dart';
import 'fixtures/fake_peer_connection.dart';

List<Map<String, dynamic>> _sentEvents(FakeChannel c) =>
    c.sent.map((e) => jsonDecode(e as String) as Map<String, dynamic>).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RoomState state;
  late FakeChannel channel;
  late SignalingClient signaling;
  late MediaStreamManager media;
  late WebRTCManager rtc;
  late FakePeerConnection pc;
  late RoomManager rm;

  Future<void> connected() => signaling.connect(wsUrl: 'ws://fake/ws', token: 'tok');

  setUp(() {
    state = RoomState();
    channel = FakeChannel();
    signaling = SignalingClient(
      autoReconnect: false,
      heartbeatInterval: Duration.zero,
      channelFactory: (_) => channel,
    );
    media = MediaStreamManager();
    rtc = WebRTCManager(mediaStreamManager: media);
    pc = FakePeerConnection();
    rtc.debugSetPeerConnection(pc);
    rm = RoomManager(signalingClient: signaling, webRTCManager: rtc, roomState: state);
  });

  tearDown(() async {
    rm.dispose();
    await rtc.dispose();
    await media.dispose();
    await signaling.dispose();
    state.dispose();
  });

  group('FL-4: recovery uses the message that fits the session and role', () {
    for (final role in UserRole.values) {
      test('ICE restart on a live session ($role) sends ice_restart and no offer', () async {
        await connected();
        state.setSession(roomId: 'room', userId: 'me', role: role);

        await rm.requestICERestart();

        final events = _sentEvents(channel);
        expect(events.map((e) => e['event']), ['ice_restart']);
        expect(events.single['payload'], isNull, reason: 'the server makes the offer, we answer it');
        expect(pc.log, isEmpty, reason: 'no local offer is created for an ICE restart');
      });
    }

    test('after a reconnect without resume: host creates, co-host publishes, viewer joins', () async {
      await connected();
      final expected = {
        UserRole.host: 'create_room',
        UserRole.coHost: 'publish',
        UserRole.viewer: 'join_room',
      };
      for (final entry in expected.entries) {
        channel.sent.clear();
        state.setSession(roomId: 'room', userId: 'me', role: entry.key);
        await rm.reestablishSession();
        final events = _sentEvents(channel);
        expect(events.single['event'], entry.value, reason: '${entry.key}');
        final payload = events.single['payload'] as Map;
        expect(payload['sdp'], isNotEmpty);
        expect(payload['ice_restart'], isTrue);
        if (entry.key == UserRole.coHost) expect(payload['role'], 'cohost');
      }
    });

    test('a rolled-back offer is re-sent by publishers only (host and co-host publish, a viewer never re-joins)', () async {
      await connected();
      state.setSession(roomId: 'room', userId: 'me', role: UserRole.host);
      await rm.resendOwnOffer();
      state.setSession(roomId: 'room', userId: 'me', role: UserRole.coHost);
      await rm.resendOwnOffer();
      final offersBefore = pc.log.where((e) => e == 'local:offer').length;
      state.setSession(roomId: 'room', userId: 'me', role: UserRole.viewer);
      await rm.resendOwnOffer();

      final events = _sentEvents(channel);
      // A join_room without ice_restart/reconnect makes the engine build a second PeerConnection: never for a re-offer.
      expect(events.map((e) => e['event']), ['publish', 'publish']);
      expect((events[0]['payload'] as Map).containsKey('role'), isFalse);
      expect((events[1]['payload'] as Map)['role'], 'cohost');
      expect(pc.log.where((e) => e == 'local:offer').length, offersBefore, reason: 'a viewer creates no offer');
    });
  });

  group('FL-15: a failed start is an error, not a silent success', () {
    test('createRoom throws when the socket cannot connect, and the state is reset', () async {
      final failing = SignalingClient(
        autoReconnect: false,
        channelFactory: (_) => throw StateError('network down'),
      );
      final manager = RoomManager(signalingClient: failing, webRTCManager: rtc, roomState: state);

      await expectLater(
        manager.createRoom(roomId: 'room', userId: 'host', token: 'tok', serverUrl: 'ws://fake/ws'),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.connectionFailed)),
      );
      expect(state.isInRoom, isFalse);
      manager.dispose();
      await failing.dispose();
    });

    test('createRoom throws when the create message cannot be sent, and the state is reset', () async {
      // No server URL and no socket: the offer is made but cannot be delivered.
      await expectLater(
        rm.createRoom(roomId: 'room', userId: 'host', token: 'tok'),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.connectionFailed)),
      );
      expect(state.isInRoom, isFalse);
    });

    test('createRoom throws negotiationFailed when the offer cannot be created', () async {
      await connected();
      pc.createOfferError = StateError('no media');
      await expectLater(
        rm.createRoom(roomId: 'room', userId: 'host', token: 'tok'),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.negotiationFailed)),
      );
      expect(state.isInRoom, isFalse);
    });

    test('createRoom succeeds and sends create_room when everything works', () async {
      await connected();
      await rm.createRoom(roomId: 'room', userId: 'host', token: 'tok');
      expect(_sentEvents(channel).any((e) => e['event'] == 'create_room'), isTrue);
      expect(state.isInRoom, isTrue);
    });
  });
}
