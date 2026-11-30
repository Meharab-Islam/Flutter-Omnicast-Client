import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/server_pk_fixtures.dart';

/// A minimal WebSocket server that records what the SDK sends.
class _Recorder {
  late final HttpServer _http;
  final List<Map<String, dynamic>> received = [];
  final List<WebSocket> sockets = [];
  Uri get uri => Uri.parse('ws://127.0.0.1:${_http.port}/ws');

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      sockets.add(ws);
      ws.listen((d) {
        if (d is String) received.add(jsonDecode(d) as Map<String, dynamic>);
      }, onError: (_) {});
    });
  }

  Future<void> stop() async {
    for (final s in sockets) {
      await s.close().catchError((_) {});
    }
    await _http.close(force: true);
  }

  Map<String, dynamic> last(String event) =>
      received.lastWhere((m) => m['event'] == event);
}

Future<void> _until(bool Function() cond) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!cond()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  late SignalingClient signaling;
  late RoomState state;
  late PKManager pk;

  setUp(() {
    signaling = SignalingClient(
      autoReconnect: false,
      heartbeatInterval: Duration.zero,
    );
    state = RoomState();
    pk = PKManager(
      signalingClient: signaling,
      webRTCManager: WebRTCManager(mediaStreamManager: MediaStreamManager()),
      roomState: state,
    );
  });

  tearDown(() async {
    await pk.dispose();
    await signaling.dispose();
    state.dispose();
  });

  group('receiving the server\'s own PK messages', () {
    test(
      'pk_request becomes a typed PKRequest with the id the battle will have',
      () async {
        state.setSession(
          roomId: 'room-B',
          userId: 'host-B',
          role: UserRole.host,
        );
        final got = pk.onPKRequestReceived.first;
        await signaling.handleRawMessage(ServerPkFixtures.request);
        final r = await got.timeout(const Duration(seconds: 2));
        expect(r.fromRoomId, 'room-A');
        expect(r.fromHostId, 'host-A');
        expect(r.battleId, 'room-A_room-B');
      },
    );

    test(
      'pk_started fills the battle from the receiving room\'s point of view (both rooms)',
      () async {
        state.setSession(
          roomId: 'room-A',
          userId: 'viewer-1',
          role: UserRole.viewer,
          hostId: 'host-A',
        );
        await signaling.handleRawMessage(ServerPkFixtures.startedA);
        var b = state.activePK!;
        expect(b.battleId, 'room-A_room-B');
        expect(b.hostRoomId, 'room-A');
        expect(b.hostUserId, 'host-A');
        expect(b.opponentRoomId, 'room-B');
        expect(b.opponentUserId, 'host-B');
        expect(b.status, PKStatus.inProgress);
        expect(state.roomMode, RoomMode.pk);
        expect(state.activeRemoteUserIds, contains('host-B'));

        state.endPKBattle();
        state.setSession(
          roomId: 'room-B',
          userId: 'viewer-2',
          role: UserRole.viewer,
          hostId: 'host-B',
        );
        await signaling.handleRawMessage(ServerPkFixtures.startedB);
        b = state.activePK!;
        expect(b.hostRoomId, 'room-B');
        expect(b.opponentUserId, 'host-A');
      },
    );

    test(
      'pk_score_update shows my score vs the opponent\'s, mirrored per room',
      () async {
        state.setSession(
          roomId: 'room-B',
          userId: 'host-B',
          role: UserRole.host,
        );
        await signaling.handleRawMessage(ServerPkFixtures.startedB);
        final updates = <PKScoreUpdate>[];
        final sub = pk.onPKScoreUpdated.listen(updates.add);
        await signaling.handleRawMessage(ServerPkFixtures.scoreB);
        await sub.cancel();

        expect(updates.single.battleId, 'room-A_room-B');
        expect(updates.single.hostScore, 0, reason: 'room B has no points');
        expect(
          updates.single.opponentScore,
          50,
          reason: 'room A received the 50-coin gift',
        );
        expect(state.pkScoreNotifier.value.hostScore, 0);
        expect(state.pkScoreNotifier.value.opponentScore, 50);
        expect(state.pkState.isLosing, isTrue);
      },
    );

    test('pk_ended clears the battle', () async {
      state.setSession(roomId: 'room-B', userId: 'host-B', role: UserRole.host);
      await signaling.handleRawMessage(ServerPkFixtures.startedB);
      expect(state.activePK, isNotNull);
      final ended = pk.onPKEnded.first;
      await signaling.handleRawMessage(ServerPkFixtures.endedB);
      expect(await ended.timeout(const Duration(seconds: 2)), 'room-A_room-B');
      expect(state.activePK, isNull);
      expect(state.roomMode, RoomMode.solo);
    });

    test('pk_reject reaches the challenger as onPKRejected', () async {
      state.setSession(roomId: 'room-A', userId: 'host-A', role: UserRole.host);
      final got = pk.onPKRejected.first;
      await signaling.handleRawMessage(
        '{"event":"pk_reject","room_id":"room-A","user_id":"host-B","payload":{"battle_id":"room-A_room-B","from_room_id":"room-B","from_host_id":"host-B"}}',
      );
      final r = await got.timeout(const Duration(seconds: 2));
      expect(r.fromRoomId, 'room-B');
      expect(r.fromHostId, 'host-B');
    });

    test('PK refusals from the server are typed errors', () async {
      final errors = <OmniCastError>[];
      final sub = signaling.onError.listen(errors.add);
      await signaling.handleRawMessage(
        '{"event":"error","room_id":"room-A","payload":{"event":"error","code":"pk_target_not_found","status_code":404,"message":"The opponent\'s room is not live","room_id":"room-A"}}',
      );
      await signaling.handleRawMessage(
        '{"event":"error","room_id":"room-A","payload":{"event":"error","code":"pk_unavailable","status_code":409,"message":"already battling","room_id":"room-A"}}',
      );
      await sub.cancel();
      expect(errors.map((e) => e.code), [
        OmniCastErrorCode.pkTargetNotFound,
        OmniCastErrorCode.pkUnavailable,
      ]);
    });
  });

  group('sending what the server reads', () {
    late _Recorder server;
    setUp(() async {
      server = _Recorder();
      await server.start();
      await signaling.connect(wsUrl: server.uri.toString(), token: 'jwt');
      state.setSession(roomId: 'room-A', userId: 'host-A', role: UserRole.host);
    });
    tearDown(() => server.stop());

    test(
      'a challenge names the opponent ROOM in target_room (host id is only extra)',
      () async {
        pk.sendPKRequest(targetRoomId: 'room-B', targetHostId: 'host-B');
        await _until(
          () => server.received.any((m) => m['event'] == 'pk_request'),
        );
        final m = server.last('pk_request');
        final p = m['payload'] as Map<String, dynamic>;
        expect(m['room_id'], 'room-A');
        expect(
          m['target_user'],
          'room-B',
          reason: 'old servers read the room id from target_user',
        );
        expect(p['target_room'], 'room-B');
        expect(p['target_room_id'], 'room-B');
        expect(p['target_host_id'], 'host-B');
      },
    );

    test(
      'accepting names the challenger room in every field the server reads',
      () async {
        state.setSession(
          roomId: 'room-B',
          userId: 'host-B',
          role: UserRole.host,
        );
        final request = PKRequest.fromPayload(
          jsonDecode(ServerPkFixtures.request)['payload'],
        )!;
        pk.acceptPK(request);
        await _until(
          () => server.received.any((m) => m['event'] == 'pk_accept'),
        );
        final m = server.last('pk_accept');
        final p = m['payload'] as Map<String, dynamic>;
        expect(m['room_id'], 'room-B');
        expect(p['target_room'], 'room-A');
        expect(p['from_room_id'], 'room-A');
        expect(p['battle_id'], 'room-A_room-B');
      },
    );

    test(
      'rejecting sends pk_reject to the challenger room; accepting without a room sends nothing',
      () async {
        state.setSession(
          roomId: 'room-B',
          userId: 'host-B',
          role: UserRole.host,
        );
        pk.rejectPK(
          const PKRequest(
            battleId: 'room-A_room-B',
            fromRoomId: 'room-A',
            fromHostId: 'host-A',
          ),
        );
        pk.acceptPKRequest(
          'x',
        ); // no challenger room: refused locally instead of being dropped by the server
        await _until(
          () => server.received.any((m) => m['event'] == 'pk_reject'),
        );
        final p = server.last('pk_reject')['payload'] as Map<String, dynamic>;
        expect(p['from_room_id'], 'room-A');
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(
          server.received.where((m) => m['event'] == 'pk_accept'),
          isEmpty,
        );
      },
    );

    test('the useless subscribe_cross_room message is gone', () async {
      await signaling.handleRawMessage(ServerPkFixtures.startedA);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        server.received.where((m) => m['event'] == 'subscribe_cross_room'),
        isEmpty,
      );
    });

    test('only a host can challenge', () async {
      state.setSession(
        roomId: 'room-A',
        userId: 'viewer',
        role: UserRole.viewer,
        hostId: 'host-A',
      );
      pk.sendPKRequest(targetRoomId: 'room-B');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(server.received.where((m) => m['event'] == 'pk_request'), isEmpty);
    });
  });
}
