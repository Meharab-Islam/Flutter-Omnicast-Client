import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/server_pk_fixtures.dart';

/// The live-room PK scenario as an app sees it, driven with messages captured from the real server:
/// opponent media is named, a viewer who joins mid-battle sees the battle, comments of both rooms are shown (once) and
/// stay after the battle, and gifts for either host reach the gift banner.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SignalingClient signaling;
  late RoomState state;
  late MediaStreamManager media;
  late PKManager pk;
  late InteractionManager interaction;

  setUp(() {
    signaling = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    state = RoomState();
    media = MediaStreamManager();
    pk = PKManager(
      signalingClient: signaling,
      webRTCManager: WebRTCManager(mediaStreamManager: media),
      roomState: state,
      mediaStreamManager: media,
    );
    interaction = InteractionManager(signalingClient: signaling, roomState: state);
    // The facade feeds incoming comments into RoomState; do the same here.
    signaling.onChat.listen(state.addChatMessage);
  });

  tearDown(() async {
    await pk.dispose();
    await signaling.dispose();
    state.dispose();
  });

  group('a viewer who enters while the battle is running', () {
    test('the server\'s own late-join sync puts the viewer into the battle, and the one after it takes them out', () async {
      state.setSession(roomId: 'room-A', userId: 'late', role: UserRole.viewer);
      // The facade routes every room_info_sync into RoomState.syncRoomInfo; do the same here.
      final sub = signaling.onRoomInfoSync.listen((m) => state.syncRoomInfo(m.payload as Map<String, dynamic>));

      await signaling.handleRawMessage(ServerPkFixtures.lateJoinSyncA);
      final b = state.activePK!;
      expect(b.battleId, 'room-A_room-B');
      expect(b.opponentUserId, 'host-B');
      expect(b.opponentRoomId, 'room-B');
      expect(state.roomMode, RoomMode.pk);

      await signaling.handleRawMessage(ServerPkFixtures.afterEndSyncA);
      expect(state.activePK, isNull);
      expect(state.roomMode, isNot(RoomMode.pk));
      await sub.cancel();
    });

    test('RoomState.syncRoomInfo starts and ends the battle from pk_state', () {
      state.setSession(roomId: 'room-A', userId: 'late', role: UserRole.viewer);
      state.syncRoomInfo({
        'room_id': 'room-A',
        'host_id': 'host-A',
        'pk_state': {
          'is_active': true,
          'session_id': 'room-A_room-B',
          'opponent_id': 'host-B',
          'opponent_room_id': 'room-B',
          'host_score': 30,
          'opponent_score': 5,
        },
      });
      final b = state.activePK!;
      expect(b.battleId, 'room-A_room-B');
      expect(b.hostRoomId, 'room-A');
      expect(b.hostUserId, 'host-A');
      expect(b.opponentUserId, 'host-B');
      expect(b.opponentRoomId, 'room-B');
      expect(b.hostScore, 30);
      expect(b.opponentScore, 5);
      expect(state.roomMode, RoomMode.pk);
      expect(state.activeRemoteUserIds, contains('host-B'));
      expect(state.pkState.myScore, 30);
      expect(state.pkState.opponentScore, 5);

      // The next sync (battle over) has no pk_state: the viewer's UI leaves PK mode.
      state.syncRoomInfo({'room_id': 'room-A', 'host_id': 'host-A'});
      expect(state.activePK, isNull);
      expect(state.roomMode, isNot(RoomMode.pk));
    });

    test('a score update after joining keeps the right sides', () async {
      state.setSession(roomId: 'room-B', userId: 'late', role: UserRole.viewer);
      state.syncRoomInfo({
        'room_id': 'room-B',
        'host_id': 'host-B',
        'pk_state': {'is_active': true, 'session_id': 'room-A_room-B', 'opponent_id': 'host-A', 'opponent_room_id': 'room-A'},
      });
      await signaling.handleRawMessage(ServerPkFixtures.scoreB); // room B: 0 vs room A: 50
      expect(state.pkScoreNotifier.value.hostScore, 0);
      expect(state.pkScoreNotifier.value.opponentScore, 50);
    });
  });

  group('opponent media is told apart from the own host', () {
    test('wire ids pk-<host> map back to the real opponent user id (also when the id was sanitized)', () {
      state.setSession(roomId: 'room-A', userId: 'v', role: UserRole.viewer, hostId: 'host-A');
      state.updatePKBattle(PKBattleInfo(
        battleId: 'b',
        hostRoomId: 'room-A',
        hostUserId: 'host-A',
        opponentRoomId: 'room-B',
        opponentUserId: 'user 42@live',
        startedAt: DateTime.now(),
      ));
      expect(PKManager.opponentUserIdForWireId('user_42_live', state.activePK?.opponentUserId), 'user 42@live');
      expect(PKManager.opponentUserIdForWireId('someone-else', state.activePK?.opponentUserId), 'someone-else');
      expect(PKManager.opponentUserIdForWireId('host-B', null), 'host-B');
    });
  });

  group('comments', () {
    test('the opponent room\'s comment appears once, and the history survives the end of the battle', () async {
      state.setSession(roomId: 'room-B', userId: 'viewer-B', role: UserRole.viewer, hostId: 'host-B');
      final seen = <ChatMessage>[];
      final sub = interaction.onChat.listen(seen.add);

      await signaling.handleRawMessage(ServerPkFixtures.chatInB); // typed in room A, delivered to room B
      await signaling.handleRawMessage(ServerPkFixtures.chatInB); // a duplicate delivery must not double it
      await signaling.handleRawMessage(ServerPkFixtures.startedB);
      expect(seen, hasLength(1));
      expect(seen.single.senderId, 'viewer-A');
      expect(seen.single.text, 'hello both rooms');
      expect(state.chatHistory.where((m) => m.id == 'viewer-A_1'), hasLength(1));

      await signaling.handleRawMessage(ServerPkFixtures.endedB);
      expect(state.activePK, isNull);
      expect(state.chatHistory.where((m) => m.id == 'viewer-A_1'), hasLength(1), reason: 'comments stay after the battle');
      await sub.cancel();
    });

    test('my own comment is shown once even though the server echoes it back', () async {
      state.setSession(roomId: 'room-A', userId: 'viewer-A', role: UserRole.viewer);
      final seen = <ChatMessage>[];
      final sub = interaction.onChat.listen(seen.add);
      // sendChat needs a connection to deliver; without one the local copy is still recorded exactly once.
      interaction.sendChat('first');
      final mine = state.chatHistory.single;
      expect(mine.id, startsWith('viewer-A_'));
      // the echo of the very same message
      await signaling.handleRawMessage(
        '{"event":"chat","room_id":"room-A","user_id":"viewer-A","payload":{"id":"${mine.id}","sender_id":"viewer-A","sender_name":"viewer-A","text":"first","timestamp":"2026-12-01T10:00:00Z"}}',
      );
      expect(state.chatHistory, hasLength(1));
      expect(seen, hasLength(1));
      await sub.cancel();
    });

    test('two people commenting in the same millisecond are both kept', () async {
      state.setSession(roomId: 'room-A', userId: 'me', role: UserRole.viewer);
      for (final u in ['u1', 'u2']) {
        await signaling.handleRawMessage(
          '{"event":"chat","room_id":"room-A","user_id":"$u","payload":{"id":"170000000","sender_id":"$u","sender_name":"$u","text":"hi","timestamp":"2026-12-01T10:00:00Z"}}',
        );
      }
      expect(state.chatHistory.map((m) => m.senderId), ['u1', 'u2']);
    });
  });

  group('gifts', () {
    test('a gift for the opponent host arrives at the banner with the receiving host and the coins', () async {
      state.setSession(roomId: 'room-B', userId: 'viewer-B', role: UserRole.viewer, hostId: 'host-B');
      final gifts = <GiftEvent>[];
      final sub = interaction.onGift.listen(gifts.add);
      await signaling.handleRawMessage(ServerPkFixtures.giftInB);
      await sub.cancel();

      expect(gifts, hasLength(1));
      expect(gifts.single.senderId, 'viewer-A');
      expect(gifts.single.giftId, 'rose');
      expect(gifts.single.coinValue, 50);
      expect(gifts.single.targetUserId, 'host-B', reason: 'the banner can say which host received it');
    });
  });
}
