import '../auth/omnicast_auth.dart';
import '../auth/omnicast_credentials.dart';
import '../core/omnicast_ids.dart';
import 'dart:async';
import 'package:flutter/foundation.dart';
import '../api/omnicast_api.dart';
import '../core/omnicast_config.dart';
import '../models/room_models.dart';
import '../models/seat_models.dart';
import '../models/signaling_message.dart';
import '../signaling/signaling_client.dart';
import '../state/room_state.dart';
import '../utils/app_lifecycle.dart';
import '../utils/omnicast_logger.dart';
import '../webrtc/webrtc_manager.dart';

/// Manages room lifecycle, participant tracking, and provides granular [ValueNotifier]
/// state providers with event batch throttling for high-scale rooms (10,000+ viewers).
class RoomManager {
  final SignalingClient _signalingClient;
  final WebRTCManager _webRTCManager;
  final RoomState _roomState;
  final OmniCastConfig? _config;
  late final OmniCastApi _api;

  // Maximum active viewer avatar objects kept in UI memory
  static const int maxViewersInMemory = 200;

  // Granular Notifiers for Headless UI Integration
  final ValueNotifier<int> totalViewerCount = ValueNotifier<int>(0);
  final ValueNotifier<List<OmniCastParticipant>> activeViewersList =
      ValueNotifier<List<OmniCastParticipant>>(const []);
  final ValueNotifier<ClientConnectionState> connectionStateNotifier =
      ValueNotifier<ClientConnectionState>(ClientConnectionState.disconnected);
  final ValueNotifier<UserRole> roleNotifier = ValueNotifier<UserRole>(
    UserRole.viewer,
  );
  final ValueNotifier<List<StageSeat>> activeSeatsNotifier =
      ValueNotifier<List<StageSeat>>(const []);
  /// The room owner's profile (name, avatar, metadata), or null until it is known. It is not part of
  /// [activeViewersList], which lists the audience.
  final ValueNotifier<OmniCastParticipant?> hostProfile =
      ValueNotifier<OmniCastParticipant?>(null);
  final ValueNotifier<String?> pinnedUserNotifier = ValueNotifier<String?>(
    null,
  );

  // Backward compatibility alias getters
  ValueNotifier<int> get viewerCountNotifier => totalViewerCount;
  ValueNotifier<List<OmniCastParticipant>> get viewersNotifier =>
      activeViewersList;
  String? get userId => _roomState.userId;
  String? get roomId => _roomState.roomId;
  String? get hostId => _roomState.hostId;
  String? get hostUserId => _roomState.hostId;
  RoomState get roomState => _roomState;

  // Internal high-frequency event batching queue
  final List<OmniCastParticipant> _pendingJoins = [];
  final Set<String> _pendingLeaves = {};
  Timer? _batchDebounceTimer;
  Timer? _roomSyncTimer;
  StreamSubscription? _signalingSubscription;

  RoomManager({
    required SignalingClient signalingClient,
    required WebRTCManager webRTCManager,
    required RoomState roomState,
    OmniCastConfig? config,
    OmniCastApi? api,
    OmniCastAuth? auth,
  }) : _signalingClient = signalingClient,
       _webRTCManager = webRTCManager,
       _roomState = roomState,
       _config = config,
       _api =
           api ??
           OmniCastApi(config: config ?? const OmniCastConfig(hostUrl: '')) {
    _auth = auth ?? (config == null ? null : OmniCastAuth(config: config, api: _api));
    _bindSignalingEvents();
    _bindStateNotifiers();
    _bindErrorHandling();
  }

  OmniCastAuth? _auth;
  StreamSubscription? _errorSubscription;

  /// Validates the ids, obtains a token (explicit > tokenProvider > project key/secret) and applies the TURN servers
  /// that come with it. Without a config (headless tests) the explicit token, or an empty one, is used.
  Future<String> _resolveToken({
    required String userId,
    required String roomId,
    required String role,
    String? token,
    Map<String, dynamic>? metadata,
    Map<String, dynamic>? trustedMetadata,
  }) async {
    OmniCastIds.checkRoomId(roomId);
    OmniCastIds.checkUserId(userId);
    OmniCastIds.checkMetadata(metadata);
    OmniCastIds.checkMetadata(trustedMetadata);
    final auth = _auth;
    if (auth == null) return token ?? '';
    final creds = await auth.resolve(
      OmniCastTokenRequest(
        userId: userId,
        roomId: roomId,
        role: role,
        userName: (metadata?['displayName'] ?? metadata?['user_name'] ?? metadata?['name']) as String?,
        avatarUrl: (metadata?['avatarUrl'] ?? metadata?['avatar']) as String?,
        metadata: trustedMetadata,
      ),
      explicitToken: token,
    );
    final ice = creds.iceServers;
    if (ice != null && ice.isNotEmpty) _webRTCManager.updateIceServers(ice);
    // Let the signaling client fetch a fresh token if this one expires while the app is in the background.
    _signalingClient.tokenRefresher ??= () async {
      final rid = _roomState.roomId;
      final uid = _roomState.userId;
      if (uid == null) return null;
      final fresh = await auth.resolve(OmniCastTokenRequest(
        userId: uid,
        roomId: rid,
        role: _roomState.role == UserRole.host ? 'host' : 'viewer',
      ));
      return fresh.token;
    };
    return creds.token;
  }

  /// When the server refuses the join/publish that was just attempted (quota reached, room full, banned, not
  /// allowed...) the half-started local session (camera, peer connection) is torn down so the app is not left
  /// "in a room" that does not exist. The error itself is delivered on `SignalingClient.onError`.
  void _bindErrorHandling() {
    _errorSubscription = _signalingClient.onError.listen((err) {
      if (!err.isSessionFatal || !_roomState.isInRoom) return;
      if (err.roomId != null && err.roomId != _roomState.roomId) return;
      OmniCastLogger.error('[RoomManager] Session refused by server: $err');
      unawaited(_abortRefusedSession());
    });
  }

  Future<void> _abortRefusedSession() async {
    _roomSyncTimer?.cancel();
    _roomSyncTimer = null;
    await _webRTCManager.closePeerConnection();
    await _webRTCManager.mediaStreamManager.stopLocalMedia();
    _roomState.reset();
  }

  void _bindStateNotifiers() {
    _roomState.addListener(_syncGranularNotifiers);
  }

  void _syncGranularNotifiers() {
    if (totalViewerCount.value != _roomState.viewersCount) {
      totalViewerCount.value = _roomState.viewersCount;
    }
    if (connectionStateNotifier.value != _roomState.connectionState) {
      connectionStateNotifier.value = _roomState.connectionState;
    }
    if (roleNotifier.value != _roomState.role) {
      roleNotifier.value = _roomState.role;
    }
    if (pinnedUserNotifier.value != _roomState.pinnedStageUserId) {
      pinnedUserNotifier.value = _roomState.pinnedStageUserId;
    }
    activeSeatsNotifier.value = _roomState.activeSeats;
    activeViewersList.value = _roomState.viewers;
  }

  final _roomClosedByHostController = StreamController<String>.broadcast();
  final _kickedFromRoomController = StreamController<KickedEvent>.broadcast();
  final _userKickedController = StreamController<String>.broadcast();
  final _participantJoinedController =
      StreamController<OmniCastParticipant>.broadcast();
  final _participantLeftController = StreamController<String>.broadcast();
  final _participantUpdatedController =
      StreamController<OmniCastParticipant>.broadcast();

  /// Stream emitting when the room is terminated/closed by the host.
  Stream<String> get onRoomClosedByHost => _roomClosedByHostController.stream;

  /// Stream emitting when the local user has been kicked out of the room by host.
  Stream<KickedEvent> get onKickedFromRoom => _kickedFromRoomController.stream;

  /// Stream emitting the userId whenever any user in the room is kicked.
  Stream<String> get onUserKicked => _userKickedController.stream;

  /// Stream emitting whenever a new participant joins the live broadcast room.
  Stream<OmniCastParticipant> get onParticipantJoined =>
      _participantJoinedController.stream;

  /// Stream emitting the participant (with its new metadata) whenever someone in the room changes their profile
  /// metadata live: coin balance, level, package... (see [updateMyMetadata]).
  Stream<OmniCastParticipant> get onParticipantUpdated =>
      _participantUpdatedController.stream;

  /// Stream emitting the userId whenever a participant leaves the live broadcast room.
  Stream<String> get onParticipantLeft => _participantLeftController.stream;

  /// Stream aliases for seamless developer experience
  Stream<OmniCastParticipant> get onUserJoined =>
      _participantJoinedController.stream;
  Stream<String> get onUserLeft => _participantLeftController.stream;

  /// Listens to real-time participant signaling events with high-performance debouncing.
  /// Listens to real-time participant signaling events with high-performance debouncing.
  void _bindSignalingEvents() {
    _signalingSubscription = _signalingClient.onMessage.listen((msg) {
      final event = msg.event.toLowerCase().replaceAll('-', '_');

      switch (event) {
        // 1. Initial Snapshot on Join
        case 'room_info_sync':
        case 'room_info':
        case 'roominfosync':
        case 'sync_room_info':
        case 'room_sync':
        case 'sync':
        case 'get_room_info':
          if (msg.payload is Map<String, dynamic>) {
            _handleRoomInfoSync(msg.payload as Map<String, dynamic>);
          } else if (msg.payload is Map) {
            _handleRoomInfoSync(Map<String, dynamic>.from(msg.payload as Map));
          }
          break;

        // 2. Real-time User Joined Event
        case 'user_joined':
        case 'userjoined':
        case 'user_join':
        case 'userjoin':
        case 'participant_joined':
        case 'participantjoined':
        case 'participant_join':
        case 'viewer_joined':
        case 'viewerjoined':
        case 'viewer_join':
        case 'room_user_joined':
        case 'member_joined':
        case 'member_join':
        case 'new_participant':
        case 'peer_joined':
        case 'peer_connect':
        case 'peer_connected':
        case 'join_room':
        case 'join':
          final payloadMap = msg.payload is Map<String, dynamic>
              ? msg.payload as Map<String, dynamic>
              : (msg.payload is Map
                    ? Map<String, dynamic>.from(msg.payload as Map)
                    : <String, dynamic>{});
          final effectivePayload = {'user_id': msg.userId, ...payloadMap};
          final participant = OmniCastParticipant.fromJson(effectivePayload);
          if (participant.userId.isNotEmpty) {
            if (participant.role == UserRole.host ||
                participant.userId == _roomState.hostUserId) {
              hostProfile.value = participant;
            }
            _queueUserJoined(participant);
          }
          break;

        // 2b. A participant changed their profile metadata live (coin balance, level, package...)
        case 'user_metadata_update':
        case 'metadata_update':
        case 'metadata_updated':
          final map = msg.payload is Map
              ? Map<String, dynamic>.from(msg.payload as Map)
              : <String, dynamic>{};
          final who = (map['user_id'] ?? msg.userId).toString();
          final fullMeta = map['metadata'];
          if (who.isNotEmpty && fullMeta is Map) {
            _applyMetadataUpdate(who, Map<String, dynamic>.from(fullMeta));
          }
          break;

        // 2c. The room owner changed the room-level metadata (title, cover, tags...)
        case 'room_metadata_update':
          final rmap = msg.payload is Map
              ? Map<String, dynamic>.from(msg.payload as Map)
              : <String, dynamic>{};
          final rm = rmap['metadata'];
          if (rm is Map) {
            _roomState.roomMetadataNotifier.value = Map<String, dynamic>.unmodifiable(
              Map<String, dynamic>.from(rm),
            );
          }
          break;

        // 3. Real-time User Left Event
        case 'user_left':
        case 'userleft':
        case 'user_leave':
        case 'userleave':
        case 'participant_left':
        case 'participantleft':
        case 'participant_leave':
        case 'viewer_left':
        case 'viewerleft':
        case 'viewer_leave':
        case 'room_user_left':
        case 'member_left':
        case 'member_leave':
        case 'leave_room':
        case 'leave':
        case 'peer_left':
        case 'peer_disconnected':
          final leftUserId =
              msg.payload is Map && msg.payload['user_id'] != null
              ? msg.payload['user_id'].toString()
              : (msg.payload is Map && msg.payload['userId'] != null
                    ? msg.payload['userId'].toString()
                    : msg.userId);
          if (leftUserId.isNotEmpty) {
            _queueUserLeft(leftUserId);
          }
          break;

        // 4. Batch Viewer Count Sync
        case 'viewer_update':
        case 'viewers_update':
        case 'viewerupdate':
        case 'viewersupdate':
        case 'viewer_count':
        case 'viewers_count':
        case 'room_viewers':
        case 'viewers':
          if (msg.payload is Map<String, dynamic>) {
            final payload = msg.payload as Map<String, dynamic>;
            final count =
                (payload['viewers_count'] as num?)?.toInt() ??
                (payload['viewer_count'] as num?)?.toInt() ??
                (payload['count'] as num?)?.toInt() ??
                totalViewerCount.value;
            totalViewerCount.value = count;
            if (payload['viewers'] is List) {
              final viewers = (payload['viewers'] as List)
                  .whereType<Map>()
                  .map(
                    (e) => OmniCastParticipant.fromJson(
                      Map<String, dynamic>.from(e),
                    ),
                  )
                  .where(
                    (p) =>
                        p.role != UserRole.host &&
                        p.userId != _roomState.hostUserId,
                  )
                  .take(maxViewersInMemory)
                  .toList();
              activeViewersList.value = viewers;
            }
          } else if (msg.payload is Map) {
            final payload = Map<String, dynamic>.from(msg.payload as Map);
            final count =
                (payload['viewers_count'] as num?)?.toInt() ??
                (payload['viewer_count'] as num?)?.toInt() ??
                (payload['count'] as num?)?.toInt() ??
                totalViewerCount.value;
            totalViewerCount.value = count;
          } else if (msg.payload is num) {
            totalViewerCount.value = (msg.payload as num).toInt();
          }
          break;

        // 5. Host Terminated Room / Room Closed Event
        case 'room_closed':
        case 'roomclosed':
        case 'room_ended':
        case 'end_room':
        case 'host_left':
        case 'room_terminated':
          final closedRoomId = msg.roomId.isNotEmpty
              ? msg.roomId
              : (msg.payload is Map<String, dynamic>
                    ? (msg.payload['room_id'] as String? ??
                          msg.payload['roomId'] as String? ??
                          '')
                    : (msg.payload is String ? msg.payload as String : ''));
          if (_roomState.isInRoom &&
              (closedRoomId.isEmpty || closedRoomId == _roomState.roomId)) {
            _handleHostClosedRoom(
              closedRoomId.isNotEmpty
                  ? closedRoomId
                  : (_roomState.roomId ?? ''),
            );
          }
          break;

        // 6. User Kicked / Ejected Event
        case 'kick_user':
        case 'user_kicked':
        case 'userkicked':
        case 'kicked':
        case 'user_ejected':
        case 'ejected':
          final targetUser =
              msg.targetUser ??
              (msg.payload is Map<String, dynamic>
                  ? (msg.payload['target_user'] as String? ??
                        msg.payload['user_id'] as String?)
                  : msg.userId);
          if (targetUser != null && targetUser.isNotEmpty) {
            _handleUserKicked(targetUser, msg);
          }
          break;
      }
    });
  }

  void _applyMetadataUpdate(String userId, Map<String, dynamic> metadata) {
    final updated = _roomState.updateParticipantMetadata(userId, metadata);
    final list = activeViewersList.value;
    final idx = list.indexWhere((p) => p.userId == userId);
    OmniCastParticipant? result = updated;
    if (idx >= 0) {
      result = list[idx].copyWith(metadata: Map<String, dynamic>.unmodifiable(metadata));
      final next = List<OmniCastParticipant>.of(list);
      next[idx] = result;
      activeViewersList.value = List.unmodifiable(next);
    }
    if (result != null) _participantUpdatedController.add(result);
    final host = hostProfile.value;
    if (host != null && host.userId == userId) {
      hostProfile.value = host.copyWith(metadata: Map<String, dynamic>.unmodifiable(metadata));
    }
  }

  /// Changes the room-level metadata (title, cover, tags, theme...) that everybody in the room sees. Room owner only.
  /// [patch] is merged into the current room metadata; a `null` value removes a key. At most 2048 bytes in total.
  void updateRoomMetadata(Map<String, dynamic> patch) {
    final roomId = _roomState.roomId;
    if (roomId == null || !_roomState.isHost) {
      throw StateError('updateRoomMetadata is for the room owner while the room is live');
    }
    final current = Map<String, dynamic>.from(_roomState.roomMetadataNotifier.value);
    for (final e in patch.entries) {
      if (e.value == null) {
        current.remove(e.key);
      } else {
        current[e.key] = e.value;
      }
    }
    OmniCastIds.checkMetadata(current, maxBytes: OmniCastIds.maxRoomMetadataBytes);
    _signalingClient.send(
      SignalingMessage(
        event: 'room_metadata_update',
        roomId: roomId,
        userId: _roomState.userId ?? '',
        payload: {'metadata': patch},
      ),
    );
    _roomState.roomMetadataNotifier.value = Map<String, dynamic>.unmodifiable(current);
  }

  /// Changes your own profile metadata while you are in the room, and shows it to everybody at once: a new coin balance,
  /// a level-up, a new package. [patch] is merged into the current metadata; a `null` value removes a key. Keys that
  /// your backend signed into the token (`trustedMetadata`) cannot be changed. Throws
  /// [OmniCastException] (`invalidMetadata`) when the result would be refused by the server (4096 bytes, 32 keys).
  ///
  /// The server allows two changes per second; send the final value, not every intermediate one.
  void updateMyMetadata(Map<String, dynamic> patch) {
    final roomId = _roomState.roomId;
    final userId = _roomState.userId;
    if (roomId == null || userId == null) {
      throw StateError('updateMyMetadata needs an active room: call joinRoom or createRoom first');
    }
    final current = Map<String, dynamic>.from(
      _roomState.viewers.cast<OmniCastParticipant?>().firstWhere(
            (p) => p?.userId == userId,
            orElse: () => null,
          )?.metadata ??
          const {},
    );
    for (final e in patch.entries) {
      if (e.value == null) {
        current.remove(e.key);
      } else {
        current[e.key] = e.value;
      }
    }
    OmniCastIds.checkMetadata(current);
    _signalingClient.send(
      SignalingMessage(
        event: 'user_metadata_update',
        roomId: roomId,
        userId: userId,
        payload: {'metadata': patch},
      ),
    );
    _applyMetadataUpdate(userId, current); // shown at once on this device; the server's echo confirms it
  }

  Future<void> _handleUserKicked(
    String targetUserId,
    SignalingMessage msg,
  ) async {
    final payloadMap = msg.payload is Map<String, dynamic>
        ? msg.payload as Map<String, dynamic>
        : <String, dynamic>{};
    final event = KickedEvent.fromJson(
      payloadMap,
      defaultRoomId: _roomState.roomId,
      defaultUserId: targetUserId,
    );

    _userKickedController.add(targetUserId);

    // If the local user is the one who was kicked:
    if (_roomState.userId == targetUserId) {
      OmniCastLogger.log(
        '[RoomManager] Local user $targetUserId was kicked from room ${_roomState.roomId} by host',
      );
      _kickedFromRoomController.add(event);
      await _webRTCManager.closePeerConnection();
      await _webRTCManager.mediaStreamManager.stopLocalMedia();
      _roomState.reset();
    } else {
      // Remote participant was kicked: remove from local viewer and seat state
      OmniCastLogger.log(
        '[RoomManager] Participant $targetUserId was kicked from room ${_roomState.roomId}',
      );
      _queueUserLeft(targetUserId);
    }
  }

  Future<void> _handleHostClosedRoom(String roomId) async {
    OmniCastLogger.log(
      '[RoomManager] Host closed room $roomId -> Forcefully ejecting participants & clearing WebRTC resources',
    );
    _roomClosedByHostController.add(roomId);
    await _webRTCManager.closePeerConnection();
    await _webRTCManager.mediaStreamManager.stopLocalMedia();
    _roomState.reset();
  }

  void _handleRoomInfoSync(Map<String, dynamic> data) {
    final root = data['data'] is Map<String, dynamic>
        ? data['data'] as Map<String, dynamic>
        : (data['room'] is Map<String, dynamic>
              ? data['room'] as Map<String, dynamic>
              : (data['active_room'] is Map<String, dynamic>
                    ? data['active_room'] as Map<String, dynamic>
                    : data));

    final count =
        (root['viewers_count'] as num?)?.toInt() ??
        (root['viewer_count'] as num?)?.toInt() ??
        (root['total_viewers'] as num?)?.toInt() ??
        (root['count'] as num?)?.toInt();

    final viewersRaw =
        root['viewers'] ?? root['participants'] ?? root['members'];
    List<OmniCastParticipant>? parsedList;

    if (viewersRaw is List) {
      parsedList = viewersRaw
          .whereType<Map>()
          .map(
            (e) => OmniCastParticipant.fromJson(Map<String, dynamic>.from(e)),
          )
          .where(
            (p) =>
                p.role != UserRole.host &&
                p.userId != _roomState.hostUserId,
          )
          .take(maxViewersInMemory)
          .toList();
      activeViewersList.value = List.unmodifiable(parsedList);
    }

    if (viewersRaw is List) {
      for (final e in viewersRaw.whereType<Map>()) {
        final p = OmniCastParticipant.fromJson(Map<String, dynamic>.from(e));
        if (p.role == UserRole.host || (p.userId.isNotEmpty && p.userId == _roomState.hostUserId)) {
          hostProfile.value = p;
          break;
        }
      }
    }

    final effectiveCount =
        count ??
        (parsedList != null ? parsedList.length : totalViewerCount.value);
    totalViewerCount.value = effectiveCount;
    _roomState.syncRoomInfo(root);
    _roomState.updateViewers(count: effectiveCount, viewersList: parsedList);
  }

  /// Queues user joined event with immediate in-memory reactivity and micro-batch throttle.
  void _queueUserJoined(OmniCastParticipant participant) {
    _pendingLeaves.remove(participant.userId);
    _pendingJoins.add(participant);

    _roomState.addParticipant(participant);
    _participantJoinedController.add(participant);
    _flushParticipantBatch();
  }

  /// Queues user left event with immediate in-memory reactivity.
  void _queueUserLeft(String userId) {
    _pendingJoins.removeWhere((p) => p.userId == userId);
    _pendingLeaves.add(userId);

    _roomState.removeParticipant(userId);
    _participantLeftController.add(userId);
    _flushParticipantBatch();
  }

  void _flushParticipantBatch() {
    if (_pendingJoins.isEmpty && _pendingLeaves.isEmpty) return;

    final currentList = List<OmniCastParticipant>.from(activeViewersList.value);

    // Apply leaves
    if (_pendingLeaves.isNotEmpty) {
      currentList.removeWhere((p) => _pendingLeaves.contains(p.userId));
      _pendingLeaves.clear();
    }

    // Apply joins (prepend latest)
    if (_pendingJoins.isNotEmpty) {
      for (final p in _pendingJoins.reversed) {
        if (p.role == UserRole.host || p.userId == _roomState.hostUserId) {
          continue;
        }
        currentList.removeWhere((existing) => existing.userId == p.userId);
        currentList.insert(0, p);
      }
      _pendingJoins.clear();
    }

    // Cap to maximum viewers in UI memory
    if (currentList.length > maxViewersInMemory) {
      currentList.removeRange(maxViewersInMemory, currentList.length);
    }

    activeViewersList.value = List.unmodifiable(currentList);
    totalViewerCount.value = currentList.length;
  }

  /// Creates and starts a new live broadcasting room as Host.
  ///
  /// If [token] is not provided, the SDK automatically generates one using the configured credentials.
  Future<void> createRoom({
    required String roomId,
    required String userId,
    String? token,
    String? serverUrl,
    RoomOptions options = const RoomOptions(),
    Map<String, dynamic>? metadata,
    String? displayName,
    String? avatarUrl,
    Map<String, dynamic>? trustedMetadata,
    Map<String, dynamic>? roomMetadata,
  }) async {
    OmniCastIds.checkMetadata(roomMetadata, maxBytes: OmniCastIds.maxRoomMetadataBytes);
    final mergedMetadata = {
      ...?options.metadata,
      ...?metadata,
      'displayName': ?displayName,
      'avatarUrl': ?avatarUrl,
    };

    final effectiveToken = await _resolveToken(
      userId: userId,
      roomId: roomId,
      role: 'host',
      token: token,
      metadata: mergedMetadata,
      trustedMetadata: trustedMetadata,
    );

    _roomState.setSession(
      roomId: roomId,
      userId: userId,
      role: UserRole.host,
      roomType: options.roomType,
    );
    _roomState.roomMetadataNotifier.value =
        Map<String, dynamic>.unmodifiable(roomMetadata ?? const {});

    // Initial Host Participant in Viewers List
    final hostParticipant = OmniCastParticipant(
      userId: userId,
      displayName:
          mergedMetadata['displayName'] as String? ??
          mergedMetadata['user_name'] as String? ??
          mergedMetadata['name'] as String? ??
          userId,
      avatarUrl:
          mergedMetadata['avatarUrl'] as String? ??
          mergedMetadata['avatar'] as String?,
      role: UserRole.host,
      joinedAt: DateTime.now(),
      metadata: mergedMetadata,
    );
    _roomState.addParticipant(hostParticipant);
    activeViewersList.value = const [];
    totalViewerCount.value = 0;

    _startRoomStateSync();

    // 1. Open media hardware & add tracks immediately so local camera preview starts without waiting for network!
    try {
      if (options.isAudioOnly) {
        await _webRTCManager.mediaStreamManager.openUserMedia(
          audio: true,
          video: false,
        );
        await _webRTCManager.addLocalMediaTracks(enableSimulcast: false);
      } else if (options.enableAudio || options.enableVideo) {
        await _webRTCManager.mediaStreamManager.openUserMedia(
          audio: options.enableAudio,
          video: options.enableVideo,
        );
        await _webRTCManager.addLocalMediaTracks(
          enableSimulcast: options.enableSimulcast,
        );
      }
    } catch (e) {
      OmniCastLogger.error('[RoomManager] Media open deferred or headless: $e');
    }

    // 2. Connect signaling WebSocket and publish room session
    final wsUrl = serverUrl ?? _config?.hostUrl ?? _signalingClient.wsUrl;
    if (wsUrl != null) {
      if (!_signalingClient.isConnected ||
          _signalingClient.wsUrl != wsUrl ||
          _signalingClient.token != effectiveToken) {
        try {
          await _signalingClient.connect(wsUrl: wsUrl, token: effectiveToken);
        } catch (e) {
          OmniCastLogger.error(
            '[RoomManager] WebSocket connection deferred or offline: $e',
          );
        }
      }
    }

    final offer = await _webRTCManager.createAndSetLocalOffer();

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.createRoom,
        roomId: roomId,
        userId: userId,
        payload: {
          'token': effectiveToken,
          'options': options.toJson(),
          'sdp': offer.sdp,
          'type': offer.type,
          'metadata': mergedMetadata.isEmpty ? null : mergedMetadata,
          if (roomMetadata != null && roomMetadata.isNotEmpty) 'room_metadata': roomMetadata,
        },
      ),
    );
  }

  /// Joins an existing live room as a Viewer.
  ///
  /// If [token] is not provided, the SDK automatically generates one using the configured credentials.
  Future<void> joinRoom({
    required String roomId,
    required String userId,
    String? token,
    String? serverUrl,
    Map<String, dynamic>? metadata,
    String? displayName,
    String? avatarUrl,
    Map<String, dynamic>? trustedMetadata,
  }) async {
    final declared = <String, dynamic>{
      ...?metadata,
      'displayName': ?displayName,
      'avatarUrl': ?avatarUrl,
    };
    metadata = declared.isEmpty ? null : declared;
    final effectiveToken = await _resolveToken(
      userId: userId,
      roomId: roomId,
      role: 'viewer',
      token: token,
      metadata: metadata,
      trustedMetadata: trustedMetadata,
    );

    final wsUrl = serverUrl ?? _config?.hostUrl ?? _signalingClient.wsUrl;
    if (wsUrl != null) {
      if (!_signalingClient.isConnected ||
          _signalingClient.wsUrl != wsUrl ||
          _signalingClient.token != effectiveToken) {
        await _signalingClient.connect(wsUrl: wsUrl, token: effectiveToken);
      }
    }

    _roomState.setSession(
      roomId: roomId,
      userId: userId,
      role: UserRole.viewer,
    );

    // Initial Joining Viewer in Viewers List
    final joinParticipant = OmniCastParticipant(
      userId: userId,
      displayName:
          metadata?['displayName'] as String? ??
          metadata?['user_name'] as String? ??
          metadata?['name'] as String? ??
          userId,
      avatarUrl:
          metadata?['avatarUrl'] as String? ?? metadata?['avatar'] as String?,
      role: UserRole.viewer,
      joinedAt: DateTime.now(),
      metadata: metadata ?? const {},
    );
    _roomState.addParticipant(joinParticipant);
    final currentList = List<OmniCastParticipant>.from(activeViewersList.value);
    if (!currentList.any((p) => p.userId == userId)) {
      currentList.insert(0, joinParticipant);
      activeViewersList.value = currentList;
      totalViewerCount.value = currentList.length;
    }

    _startRoomStateSync();

    await _webRTCManager.setupViewerTransceivers();
    final offer = await _webRTCManager.createAndSetLocalOffer();

    final dName =
        metadata?['displayName'] as String? ??
        metadata?['user_name'] as String? ??
        metadata?['name'] as String? ??
        userId;
    final aUrl =
        metadata?['avatarUrl'] as String? ?? metadata?['avatar'] as String?;

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.joinRoom,
        roomId: roomId,
        userId: userId,
        payload: {
          'token': effectiveToken,
          'sdp': offer.sdp,
          'type': offer.type,
          'metadata': metadata,
          'user_id': userId,
          'userId': userId,
          'displayName': dName,
          'display_name': dName,
          'name': dName,
          'avatar': aUrl,
          'avatar_url': aUrl,
        },
      ),
    );

    // Also broadcast explicit user_joined notification to room peers
    _signalingClient.send(
      SignalingMessage(
        event: 'user_joined',
        roomId: roomId,
        userId: userId,
        payload: {
          'user_id': userId,
          'userId': userId,
          'displayName': dName,
          'display_name': dName,
          'name': dName,
          'avatar': aUrl,
          'avatar_url': aUrl,
          'role': 'viewer',
          'metadata': metadata,
        },
      ),
    );
  }

  /// How often the room snapshot is re-fetched while the WebSocket is healthy. Room changes (joins, leaves, seats, chat,
  /// gifts) are pushed over the socket as they happen, so this is only a safety net for a missed event.
  static const Duration roomSyncInterval = Duration(seconds: 15);

  /// How often it is re-fetched while the socket is down, when the REST snapshot is the only source of truth.
  static const Duration roomSyncFallbackInterval = Duration(seconds: 4);

  /// Safety-net synchronization of room state, active seats, and viewers from the backend.
  ///
  /// This used to fire a WebSocket request plus a REST request every 4 s for every participant, which is thousands of
  /// requests per minute in a big room and a steady drain on battery and mobile data. It now runs every
  /// [roomSyncInterval] while the socket is connected ([roomSyncFallbackInterval] otherwise), skips the round-trip while
  /// the app is in the background, and never overlaps itself: the next run is scheduled after the previous one ends.
  void _startRoomStateSync() {
    _roomSyncTimer?.cancel();
    _roomSyncTimer = null;
    _scheduleRoomSync(const Duration(milliseconds: 800));
  }

  void _scheduleRoomSync(Duration delay) {
    late final Timer timer;
    timer = Timer(delay, () async {
      if (!identical(_roomSyncTimer, timer)) return; // stopped or restarted meanwhile
      final background = isAppInBackground();
      if (_roomState.isInRoom && !background) {
        await _syncRoomStateFromApi();
      }
      if (!identical(_roomSyncTimer, timer) || !_roomState.isInRoom) return;
      // Re-check quickly while backgrounded so the state is fresh almost as soon as the app returns.
      _scheduleRoomSync(
        background || !_signalingClient.isConnected
            ? roomSyncFallbackInterval
            : roomSyncInterval,
      );
    });
    _roomSyncTimer = timer;
  }

  Future<void> _syncRoomStateFromApi() async {
    final rId = _roomState.roomId;
    if (rId == null || rId.isEmpty) return;

    try {
      // 1. Send WebSocket sync request
      if (_signalingClient.isConnected) {
        _signalingClient.send(
          SignalingMessage(
            event: 'get_room_info',
            roomId: rId,
            userId: _roomState.userId ?? '',
            payload: {'roomId': rId, 'room_id': rId},
          ),
        );
      }

      // 2. Query REST API snapshot
      final roomData = await _api.getRoom(rId);
      if (roomData != null) {
        _handleRoomInfoSync(roomData);
      }
    } catch (_) {}
  }

  /// Manually requests an ICE Restart for network handoff or recovery.
  Future<void> requestICERestart() async {
    if (_roomState.isInRoom) {
      final restartOffer = await _webRTCManager.createIceRestartOffer();
      final eventName = _roomState.isHost
          ? SignalingEvents.createRoom
          : SignalingEvents.joinRoom;
      _signalingClient.send(
        SignalingMessage(
          event: eventName,
          roomId: _roomState.roomId!,
          userId: _roomState.userId!,
          payload: {
            'token': _signalingClient.token,
            'sdp': restartOffer.sdp,
            'type': restartOffer.type,
            'ice_restart': true,
            'reconnect': true,
          },
        ),
      );
    }
  }

  /// Leaves the current room session and resets resources.
  Future<void> leaveRoom() async {
    _roomSyncTimer?.cancel();
    _roomSyncTimer = null;

    if (_roomState.isInRoom) {
      _signalingClient.send(
        SignalingMessage(
          event: SignalingEvents.leaveRoom,
          roomId: _roomState.roomId!,
          userId: _roomState.userId!,
        ),
      );
      _signalingClient.send(
        SignalingMessage(
          event: 'user_left',
          roomId: _roomState.roomId!,
          userId: _roomState.userId!,
          payload: {
            'user_id': _roomState.userId!,
            'userId': _roomState.userId!,
          },
        ),
      );
    }

    await _webRTCManager.closePeerConnection();
    await _webRTCManager.mediaStreamManager.stopLocalMedia();
    _roomState.reset();
  }

  /// Host action: Explicitly terminates the live stream and forcefully ejects all viewers.
  Future<void> closeRoom() async {
    if (_roomState.isInRoom) {
      _signalingClient.send(
        SignalingMessage(
          event: SignalingEvents.roomClosed,
          roomId: _roomState.roomId!,
          userId: _roomState.userId!,
          payload: {'room_id': _roomState.roomId!, 'reason': 'host_closed'},
        ),
      );
    }

    await leaveRoom();
  }

  /// Host action: Kicks a specific user out of the room with an optional reason message.
  void kickUser(String targetUserId, {String? reason}) {
    if (!_roomState.isInRoom || !_roomState.isHost) return;

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.kickUser,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        targetUser: targetUserId,
        payload: {
          'room_id': _roomState.roomId!,
          'target_user': targetUserId,
          'user_id': targetUserId,
          'reason': reason ?? 'Kicked by host',
          'kicked_by': _roomState.userId,
        },
      ),
    );
  }

  /// Disposes granular notifiers, timers, and subscriptions.
  void dispose() {
    _batchDebounceTimer?.cancel();
    _signalingSubscription?.cancel();
    _errorSubscription?.cancel();
    _roomState.removeListener(_syncGranularNotifiers);
    _roomClosedByHostController.close();
    _kickedFromRoomController.close();
    _userKickedController.close();
    _participantJoinedController.close();
    _participantLeftController.close();
    _participantUpdatedController.close();

    totalViewerCount.dispose();
    activeViewersList.dispose();
    connectionStateNotifier.dispose();
    roleNotifier.dispose();
    activeSeatsNotifier.dispose();
    pinnedUserNotifier.dispose();
  }
}
