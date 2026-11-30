import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/pk_models.dart';
import '../models/signaling_message.dart';
import '../media/media_stream_manager.dart';
import '../signaling/signaling_client.dart';
import '../state/room_state.dart';
import '../webrtc/webrtc_manager.dart';
import '../utils/omnicast_logger.dart';

/// Manages Host vs Host PK Battles: requesting challenges, cross-room track subscriptions,
/// live score updates, battle countdown timer streams, and punishment phase transitions.
/// Exposes both pure [Stream]s and atomic [ValueNotifier]s for headless UI integration.
class PKManager {
  final SignalingClient _signalingClient;
  final WebRTCManager _webRTCManager;
  final RoomState _roomState;
  final MediaStreamManager? _mediaStreamManager;

  // Granular atomic ValueNotifiers for headless UI composition
  final ValueNotifier<PKState> pkStateNotifier = ValueNotifier<PKState>(
    PKState.idle,
  );
  final ValueNotifier<int> timerNotifier = ValueNotifier<int>(0);
  final ValueNotifier<bool> isPKActiveNotifier = ValueNotifier<bool>(false);

  // Pure Streams
  final _pkStartedController = StreamController<PKBattleInfo>.broadcast();
  final _pkTimerController = StreamController<PKTimerTick>.broadcast();
  final _pkScoreController = StreamController<PKScoreUpdate>.broadcast();
  final _pkEndedController = StreamController<String>.broadcast();
  final _pkRequestedController = StreamController<SignalingMessage>.broadcast();
  final _pkRequestReceivedController = StreamController<PKRequest>.broadcast();
  final _pkRejectedController = StreamController<PKRequest>.broadcast();

  PKManager({
    required SignalingClient signalingClient,
    required WebRTCManager webRTCManager,
    required RoomState roomState,
    MediaStreamManager? mediaStreamManager,
  }) : _signalingClient = signalingClient,
       _webRTCManager = webRTCManager,
       _roomState = roomState,
       _mediaStreamManager = mediaStreamManager {
    _bindStreams();
    _bindStateNotifiers();
  }

  WebRTCManager get webRTCManager => _webRTCManager;
  PKState get currentState => pkStateNotifier.value;
  bool get isPKActive => isPKActiveNotifier.value;

  // Streams
  Stream<PKBattleInfo> get onPKStarted => _pkStartedController.stream;
  Stream<PKTimerTick> get onPKTimerTick => _pkTimerController.stream;
  Stream<PKScoreUpdate> get onPKScoreUpdated => _pkScoreController.stream;
  Stream<String> get onPKEnded => _pkEndedController.stream;
  Stream<SignalingMessage> get onPKRequested => _pkRequestedController.stream;

  /// Challenges from other hosts, parsed. Answer with [acceptPK] or [rejectPK].
  Stream<PKRequest> get onPKRequestReceived =>
      _pkRequestReceivedController.stream;

  /// Fires on the challenger's side when the other host declined ([PKRequest.fromRoomId] is the declining room).
  Stream<PKRequest> get onPKRejected => _pkRejectedController.stream;

  void _bindStateNotifiers() {
    _roomState.addListener(_syncPKNotifiers);
  }

  void _syncPKNotifiers() {
    final newState = _roomState.pkState;
    pkStateNotifier.value = newState;
    isPKActiveNotifier.value = newState.isPKActive;
    timerNotifier.value = newState.remainingSeconds;
  }

  void _bindStreams() {
    _signalingClient.onMessage.listen((msg) {
      switch (msg.event) {
        case SignalingEvents.pkRequest:
          _pkRequestedController.add(msg);
          final request = PKRequest.fromPayload(
            msg.payload,
            fallbackHostId: msg.userId,
          );
          if (request != null) _pkRequestReceivedController.add(request);
          break;

        case SignalingEvents.pkReject:
          final rejected = PKRequest.fromPayload(
            msg.payload,
            fallbackHostId: msg.userId,
          );
          if (rejected != null) _pkRejectedController.add(rejected);
          break;

        case 'pk_started':
        case SignalingEvents.pkStart:
          if (msg.payload is Map<String, dynamic>) {
            final battle = PKBattleInfo.fromJson(
              msg.payload as Map<String, dynamic>,
            );
            _roomState.updatePKBattle(battle);
            _pkStartedController.add(battle);

            // Subscribe to opponent host's tracks from foreign room
            _subscribeToOpponentTracks(
              battle.opponentRoomId,
              battle.opponentUserId,
            );
          }
          break;

        case SignalingEvents.pkScoreUpdate:
          if (msg.payload is Map<String, dynamic>) {
            final scoreUpdate = PKScoreUpdate.fromJson(
              msg.payload as Map<String, dynamic>,
            );
            _pkScoreController.add(scoreUpdate);
            _roomState.updatePKScore(scoreUpdate);
          }
          break;

        case SignalingEvents.pkTimerTick:
          if (msg.payload is Map<String, dynamic>) {
            final timerTick = PKTimerTick.fromJson(
              msg.payload as Map<String, dynamic>,
            );
            _pkTimerController.add(timerTick);
            _roomState.updatePKTimer(timerTick);
          }
          break;

        case 'room_mode_changed':
          if (msg.payload is Map<String, dynamic>) {
            final payload = msg.payload as Map<String, dynamic>;
            final mode = payload['mode'] as String? ?? 'solo';
            if (mode == 'pk') {
              final opponentId =
                  payload['linked_host_id'] as String? ??
                  payload['opponent_user_id'] as String? ??
                  '';
              final opponentRoomId =
                  payload['linked_room_id'] as String? ??
                  payload['opponent_room_id'] as String? ??
                  '';
              final battleId =
                  payload['battle_id'] as String? ??
                  'pk_${DateTime.now().millisecondsSinceEpoch}';

              final battle = PKBattleInfo(
                battleId: battleId,
                hostRoomId: _roomState.roomId ?? '',
                hostUserId: _roomState.userId ?? '',
                opponentRoomId: opponentRoomId,
                opponentUserId: opponentId,
                status: PKStatus.inProgress,
                hostScore: (payload['host_score'] as num?)?.toInt() ?? 0,
                opponentScore:
                    (payload['opponent_score'] as num?)?.toInt() ?? 0,
                durationSeconds:
                    (payload['duration_seconds'] as num?)?.toInt() ?? 300,
                remainingSeconds:
                    (payload['remaining_seconds'] as num?)?.toInt() ?? 300,
                startedAt: DateTime.now(),
              );
              _roomState.updatePKBattle(battle);
              _pkStartedController.add(battle);
              if (opponentRoomId.isNotEmpty && opponentId.isNotEmpty) {
                _subscribeToOpponentTracks(opponentRoomId, opponentId);
              }
            } else {
              _roomState.endPKBattle();
              _pkEndedController.add('room_mode_solo');
            }
          }
          break;

        case 'pk_ended':
        case SignalingEvents.pkEnd:
          final battleId = msg.payload is Map
              ? (msg.payload['battle_id'] as String? ?? '')
              : msg.payload.toString();
          _finishBattle();
          _pkEndedController.add(battleId);
          break;
      }
    });
  }

  /// Sends a cross-room PK battle challenge to the host of [targetRoomId].
  ///
  /// The opponent's **room id** is what the server needs. If only [targetHostId] is known it is used as the room id,
  /// which is right for apps that name a host's room after the host. Refusals (room not live, already battling)
  /// arrive on `client.onError` as `pkTargetNotFound` / `pkUnavailable`.
  void sendPKRequest({
    String? targetRoomId,
    String? targetHostId,
    int durationSeconds = 300,
    int? duration,
  }) {
    if (!_roomState.isInRoom || !_roomState.isHost) return;
    final host = targetHostId ?? '';
    final room = (targetRoomId != null && targetRoomId.isNotEmpty)
        ? targetRoomId
        : host;
    if (room.isEmpty) return;
    final dur = duration ?? durationSeconds;

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.pkRequest,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        targetUser: room,
        payload: {
          'target_room': room,
          'target_room_id': room,
          if (host.isNotEmpty) 'target_host_id': host,
          'duration_seconds': dur,
        },
      ),
    );
  }

  /// Accepts a received challenge: the server starts the battle in both rooms (`pk_started`).
  void acceptPK(PKRequest request) {
    acceptPKRequest(
      request.battleId,
      opponentRoomId: request.fromRoomId,
      opponentHostId: request.fromHostId,
    );
  }

  /// Declines a received challenge; the challenger's host gets [onPKRejected].
  void rejectPK(PKRequest request) {
    rejectPKRequest(request.battleId, opponentRoomId: request.fromRoomId);
  }

  /// Accepts an incoming PK battle challenge. Prefer [acceptPK]; [opponentRoomId] (the challenger's room, `from_room_id`
  /// of the request) is required, without it nothing is sent.
  void acceptPKRequest(
    String battleId, {
    String? opponentRoomId,
    String? opponentHostId,
  }) {
    if (!_roomState.isInRoom || !_roomState.isHost) return;
    if (opponentRoomId == null || opponentRoomId.isEmpty) {
      OmniCastLogger.error(
        '[PKManager] acceptPKRequest needs the challenger room id (PKRequest.fromRoomId).',
      );
      return;
    }

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.pkAccept,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        targetUser: opponentRoomId,
        payload: {
          'battle_id': battleId,
          'target_room': opponentRoomId,
          'from_room_id': opponentRoomId,
          'opponent_room_id': opponentRoomId,
          if (opponentHostId != null && opponentHostId.isNotEmpty)
            'opponent_host_id': opponentHostId,
        },
      ),
    );
  }

  /// Declines an incoming PK challenge. Prefer [rejectPK].
  void rejectPKRequest(String battleId, {String? opponentRoomId}) {
    if (!_roomState.isInRoom || !_roomState.isHost) return;
    if (opponentRoomId == null || opponentRoomId.isEmpty) {
      OmniCastLogger.error(
        '[PKManager] rejectPKRequest needs the challenger room id (PKRequest.fromRoomId).',
      );
      return;
    }

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.pkReject,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        targetUser: opponentRoomId,
        payload: {
          'battle_id': battleId,
          'target_room': opponentRoomId,
          'from_room_id': opponentRoomId,
        },
      ),
    );
  }

  /// Terminates an ongoing PK battle.
  void endPK(String battleId) {
    if (!_roomState.isInRoom || !_roomState.isHost) return;

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.pkEnd,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        payload: {'battle_id': battleId},
      ),
    );

    _roomState.endPKBattle();
  }

  /// Maps the id of a `pk-<id>` track back to the opponent's real user id. The server sanitizes ids that go into SDP
  /// (anything but letters, digits, `-` and `_` becomes `_`), so the known opponent id is matched in its sanitized form.
  static String opponentUserIdForWireId(String wireId, String? opponentUserId) {
    final opponent = opponentUserId ?? '';
    if (opponent.isNotEmpty && opponent.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_') == wireId) {
      return opponent;
    }
    return wireId;
  }

  /// Ends the battle locally and releases the opponent's video renderer (the server detaches their tracks too).
  void _finishBattle() {
    final opponent = _roomState.activePK?.opponentUserId ?? '';
    _roomState.endPKBattle();
    if (opponent.isNotEmpty) {
      final media = _mediaStreamManager;
      if (media != null) {
        media.removeRemoteRenderer(opponent).catchError((Object e) {
          OmniCastLogger.error('[PKManager] releasing opponent renderer failed: $e');
        });
      }
    }
  }

  /// Marks the opponent as an active remote user so renderers are created as soon as their track arrives. The server
  /// itself injects the opponent host's audio/video into this room's PeerConnection and renegotiates; the client does
  /// not have to subscribe to anything.
  void _subscribeToOpponentTracks(
    String opponentRoomId,
    String opponentUserId,
  ) {
    OmniCastLogger.log(
      '[PKManager] Opponent room $opponentRoomId, host $opponentUserId: expecting their tracks from the server.',
    );
    if (opponentUserId.isNotEmpty)
      _roomState.addActiveRemoteUser(opponentUserId);
  }

  /// Disposes internal controllers and notifiers.
  Future<void> dispose() async {
    _roomState.removeListener(_syncPKNotifiers);
    pkStateNotifier.dispose();
    timerNotifier.dispose();
    isPKActiveNotifier.dispose();

    await _pkStartedController.close();
    await _pkTimerController.close();
    await _pkScoreController.close();
    await _pkEndedController.close();
    await _pkRequestedController.close();
    await _pkRequestReceivedController.close();
    await _pkRejectedController.close();
  }
}
