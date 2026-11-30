import '../auth/omnicast_auth.dart';
import '../auth/omnicast_credentials.dart';
import '../core/omnicast_ids.dart';
import 'dart:async';
import 'package:flutter/widgets.dart';
import '../core/omnicast_config.dart';
import '../models/room_models.dart';
import '../models/signaling_message.dart';
import '../signaling/signaling_client.dart';
import '../state/room_state.dart';
import '../webrtc/webrtc_manager.dart';
import 'audio_level_detector.dart';
import 'global_media_config.dart';
import 'media_stream_manager.dart';
import 'video_parameters.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import '../utils/omnicast_logger.dart';

/// Controls local hardware media, video quality presets, simulcast layers,
/// adaptive streaming, Dynacast throttling, audio-only room enforcement, and lifecycle management.
class MediaController with WidgetsBindingObserver {
  final MediaStreamManager _mediaStreamManager;
  final SignalingClient _signalingClient;
  final WebRTCManager _webRTCManager;
  final RoomState _roomState;
  final GlobalMediaConfig _globalConfig;
  final OmniCastConfig? _config;
  late final AudioLevelDetector _audioLevelDetector;

  bool _adaptiveStreamingEnabled = true;
  bool _dynacastEnabled = true;
  final bool _autoPauseOnBackground;
  bool _wasCameraEnabledBeforePause = false;

  // Keyframe request throttling. The SFU answers a request with a room-wide PLI to the publisher, and a keyframe is
  // 5-10x the size of a normal frame, so a burst of requests (several video tiles mounting at once) makes the host
  // encode and upload a burst of keyframes that every viewer then downloads.
  static const Duration minKeyframeInterval = Duration(milliseconds: 1500);
  DateTime? _lastKeyframeSentAt;
  Timer? _keyframeTimer;
  String? _pendingKeyframeTarget;
  bool _keyframePending = false;

  // Viewport batching (which remote tiles are on screen), sent to the SFU as one debounced `set_viewport` message.
  static const Duration viewportDebounce = Duration(milliseconds: 250);
  final Set<String> _visibleRemoteTracks = {};
  final Set<String> _hiddenRemoteTracks = {};
  Timer? _viewportTimer;
  StreamSubscription? _reconnectSubscription;

  // Granular ValueNotifiers for headless UI reactivity
  final ValueNotifier<bool> isMicrophoneMutedNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<bool> isCameraEnabledNotifier = ValueNotifier<bool>(true);
  final ValueNotifier<String> simulcastLayerNotifier = ValueNotifier<String>(
    'f',
  );
  final ValueNotifier<bool> isHostCameraOffNotifier = ValueNotifier<bool>(
    false,
  );
  final ValueNotifier<bool> isHostMicrophoneMutedNotifier = ValueNotifier<bool>(
    false,
  );

  /// Callback triggered when remote host changes their audio/video state.
  void Function(String type, bool isMuted)? onHostMediaStateChanged;

  StreamSubscription? _dynacastSubscription;
  StreamSubscription? _mediaStateSubscription;

  MediaController({
    required MediaStreamManager mediaStreamManager,
    required SignalingClient signalingClient,
    required WebRTCManager webRTCManager,
    required RoomState roomState,
    GlobalMediaConfig? globalConfig,
    OmniCastConfig? config,
    bool autoPauseOnBackground = true,
  }) : _mediaStreamManager = mediaStreamManager,
       _signalingClient = signalingClient,
       _webRTCManager = webRTCManager,
       _roomState = roomState,
       _globalConfig = globalConfig ?? const GlobalMediaConfig(),
       _config = config,
       _autoPauseOnBackground =
           globalConfig?.autoPauseOnBackground ?? autoPauseOnBackground {
    _adaptiveStreamingEnabled = _globalConfig.enableAdaptiveStreaming;
    _dynacastEnabled = _globalConfig.enableDynacast;
    _audioLevelDetector = AudioLevelDetector(webRTCManager: _webRTCManager);

    _bindDynacastSignaling();
    _bindMediaStateSignaling();
    // A new socket is a new server-side session view: tell it again which tiles are hidden.
    _reconnectSubscription = _signalingClient.onReconnected.listen((_) {
      if (_hiddenRemoteTracks.isNotEmpty) _sendViewport();
    });
    _roomState.addListener(_onRoomStateChanged);
    if (_autoPauseOnBackground) {
      try {
        WidgetsBinding.instance.addObserver(this);
      } catch (_) {
        // Fallback when WidgetsBinding is not yet initialized (e.g. CLI/pure tests)
      }
    }
  }

  int _lastKnownSeatCount = 1;
  void _onRoomStateChanged() {
    final occupied = _roomState.occupiedSeatsCount;
    if (occupied != _lastKnownSeatCount) {
      _lastKnownSeatCount = occupied;
      _webRTCManager.updatePublishBitrateForSeatCount(occupied);
    }
  }

  MediaStreamManager get streamManager => _mediaStreamManager;
  WebRTCManager get webRTCManager => _webRTCManager;
  GlobalMediaConfig get globalConfig => _globalConfig;
  AudioLevelDetector get audioDetector => _audioLevelDetector;
  ValueNotifier<Map<String, double>> get audioLevelsNotifier =>
      _audioLevelDetector.audioLevelsNotifier;
  ValueNotifier<String?> get activeSpeakerNotifier =>
      _audioLevelDetector.activeSpeakerNotifier;
  RTCVideoRenderer? get localRenderer => _mediaStreamManager.localRenderer;
  Map<String, RTCVideoRenderer> get remoteRenderers =>
      _mediaStreamManager.remoteRenderers;
  Future<RTCVideoRenderer?> initLocalRenderer() =>
      _mediaStreamManager.initLocalRenderer();
  RTCVideoRenderer? getRenderer(String? userId) {
    if (userId == null || userId == 'local' || userId == _roomState.userId) {
      return _mediaStreamManager.localRenderer;
    }
    return _mediaStreamManager.getRenderer(userId);
  }

  VideoParameters get currentParameters =>
      _mediaStreamManager.currentParameters;
  bool get isMicrophoneMuted => isMicrophoneMutedNotifier.value;
  bool get isCameraEnabled => isCameraEnabledNotifier.value;
  bool get adaptiveStreamingEnabled => _adaptiveStreamingEnabled;
  bool get dynacastEnabled => _dynacastEnabled;
  String get currentSimulcastLayer => simulcastLayerNotifier.value;

  /// Starts real-time WebRTC audio energy and active speaker detection.
  void startAudioLevelDetection() => _audioLevelDetector.start();

  /// Stops real-time audio energy detection.
  void stopAudioLevelDetection() => _audioLevelDetector.stop();

  /// App Lifecycle Optimization: when the app goes to the background the speaking-indicator polling stops, remote video
  /// stops being drawn, and (for publishers) the camera is paused, so a backgrounded app does not heat the phone or
  /// drain the battery. Everything is restored when the app returns.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final toBackground =
        state == AppLifecycleState.paused || state == AppLifecycleState.hidden;
    final toForeground = state == AppLifecycleState.resumed;

    if (toBackground) {
      _audioLevelDetector.suspend();
    } else if (toForeground) {
      _audioLevelDetector.resume();
    }

    if (!_autoPauseOnBackground || _roomState.isAudioOnly) return;

    if (toBackground) {
      _mediaStreamManager.setRemoteVideoSuspended(true);
      if (isCameraEnabled) {
        _wasCameraEnabledBeforePause = true;
        OmniCastLogger.log(
          '[MediaController Lifecycle] App paused -> Pausing local camera',
        );
        setCameraEnabled(false);
      }
    } else if (toForeground) {
      if (_mediaStreamManager.isRemoteVideoSuspended) {
        _mediaStreamManager.setRemoteVideoSuspended(false);
        // Video that was switched off needs a fresh keyframe to show something right away.
        requestKeyframe();
      }
      if (_wasCameraEnabledBeforePause) {
        _wasCameraEnabledBeforePause = false;
        OmniCastLogger.log(
          '[MediaController Lifecycle] App resumed -> Resuming local camera',
        );
        setCameraEnabled(true);
      }
    }
  }

  /// Binds to SFU Dynacast layer consumption signals.
  void _bindDynacastSignaling() {
    _dynacastSubscription = _signalingClient.onMessage.listen((msg) {
      if (!_dynacastEnabled || _roomState.isAudioOnly) return;

      if (msg.event == 'dynacast_layer_update' ||
          msg.event == 'publisher_layers_update') {
        if (msg.payload is Map<String, dynamic>) {
          final payload = msg.payload as Map<String, dynamic>;
          final subscribedLayers =
              payload['subscribed_layers'] as List<dynamic>? ?? [];

          final hasFullSubscribers = subscribedLayers.contains('f');
          final hasHalfSubscribers = subscribedLayers.contains('h');
          final hasQuarterSubscribers = subscribedLayers.contains('q');

          _webRTCManager.setPublisherLayerActive('f', hasFullSubscribers);
          _webRTCManager.setPublisherLayerActive('h', hasHalfSubscribers);
          _webRTCManager.setPublisherLayerActive(
            'q',
            hasQuarterSubscribers || !hasFullSubscribers && !hasHalfSubscribers,
          );
        }
      }
    });
  }

  /// Sets custom video capture resolution and framerate parameters.
  Future<void> setVideoParameters(VideoParameters parameters) async {
    if (_roomState.isAudioOnly) return;

    if (_mediaStreamManager.hasLocalStream) {
      await _mediaStreamManager.openUserMedia(parameters: parameters);
      if (_webRTCManager.hasPeerConnection) {
        await _webRTCManager.addLocalMediaTracks(
          enableSimulcast: _webRTCManager.simulcastEnabled,
        );
      }
    }
  }

  /// Starts local hardware media capture and publishes streams as Host with custom metadata and JWT token.
  /// Strictly enforces audio-only (zero video bandwidth & zero camera permission) if roomType == RoomType.audio.
  Future<void> startAsHost({
    required String roomId,
    required String userId,
    String? token,
    String? serverUrl,
    RoomType roomType = RoomType.video,
    Map<String, dynamic>? metadata,
    VideoParameters? videoParameters,
    bool? enableSimulcast,
    Map<String, dynamic>? roomMetadata,
  }) async {
    OmniCastIds.checkRoomId(roomId);
    OmniCastIds.checkUserId(userId);
    OmniCastIds.checkMetadata(metadata);
    OmniCastIds.checkMetadata(roomMetadata, maxBytes: OmniCastIds.maxRoomMetadataBytes);
    String effectiveToken = token ?? '';
    final cfg = _config;
    if (cfg != null) {
      final creds = await OmniCastAuth(config: cfg).resolve(
        OmniCastTokenRequest(
          userId: userId,
          roomId: roomId,
          role: 'host',
          userName: (metadata?['displayName'] ?? metadata?['user_name'] ?? metadata?['name']) as String?,
          avatarUrl: (metadata?['avatarUrl'] ?? metadata?['avatar']) as String?,
        ),
        explicitToken: token,
      );
      effectiveToken = creds.token;
      final ice = creds.iceServers;
      if (ice != null && ice.isNotEmpty) _webRTCManager.updateIceServers(ice);
    }

    _roomState.setSession(
      roomId: roomId,
      userId: userId,
      role: UserRole.host,
      roomType: roomType,
    );
    final isAudioOnly = roomType == RoomType.audio || _roomState.isAudioOnly;

    final params = videoParameters ?? _globalConfig.defaultResolution;
    final simulcast = isAudioOnly
        ? false
        : (enableSimulcast ?? _globalConfig.enableSimulcast);

    // 🚀 CRITICAL: Open local hardware media FIRST so camera preview starts immediately!
    try {
      await _mediaStreamManager.openUserMedia(
        audio: true,
        video: !isAudioOnly,
        parameters: params,
      );
      isCameraEnabledNotifier.value = !isAudioOnly;
      await _webRTCManager.addLocalMediaTracks(enableSimulcast: simulcast);
    } catch (e) {
      OmniCastLogger.error('[MediaController] Error opening local hardware media: $e');
    }

    final wsUrl = serverUrl ?? _config?.hostUrl ?? _signalingClient.wsUrl;
    if (wsUrl != null) {
      if (!_signalingClient.isConnected ||
          _signalingClient.wsUrl != wsUrl ||
          _signalingClient.token != effectiveToken) {
        await _signalingClient.connect(wsUrl: wsUrl, token: effectiveToken);
      }
    }

    final offer = await _webRTCManager.createAndSetLocalOffer();

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.publish,
        roomId: roomId,
        userId: userId,
        payload: {
          'token': effectiveToken,
          'sdp': offer.sdp,
          'type': offer.type,
          'room_type': roomType.name,
          'simulcast': simulcast,
          'metadata': ?metadata,
          if (roomMetadata != null && roomMetadata.isNotEmpty) 'room_metadata': roomMetadata,
        },
      ),
    );
  }

  /// Toggles or sets microphone mute state (Host/Co-host control).
  void toggleMute(bool isMuted) => setMicrophoneMuted(isMuted);

  /// Enables or disables the local audio/mic.
  void toggleAudio(bool enabled) => setMicrophoneMuted(!enabled);

  /// Toggles or sets camera enabled/disabled state (Host/Co-host control).
  void toggleCamera(bool isOff) => setCameraEnabled(!isOff);

  /// Enables or disables the local video/camera.
  void toggleVideo(bool enabled) => setCameraEnabled(enabled);

  /// Enables or mutes the local microphone.
  void setMicrophoneMuted(bool muted) {
    _webRTCManager.setLocalTrackEnabled('audio', !muted);
    isMicrophoneMutedNotifier.value = muted;

    if (_roomState.userId != null) {
      _roomState.updateUserMediaState(_roomState.userId!, isMuted: muted);
    }

    if (_roomState.isInRoom && _signalingClient.isConnected) {
      _signalingClient.send(
        SignalingMessage(
          event: 'media_state_changed',
          roomId: _roomState.roomId ?? '',
          userId: _roomState.userId ?? '',
          payload: {
            'type': 'audio',
            'kind': 'audio',
            'muted': muted,
            'is_muted': muted,
            'audio_muted': muted,
          },
        ),
      );
    }
  }

  /// Enables or disables the local camera feed (no-op if audio-only).
  void setCameraEnabled(bool enabled) {
    if (_roomState.isAudioOnly) {
      isCameraEnabledNotifier.value = false;
      return;
    }
    _webRTCManager.setLocalTrackEnabled('video', enabled);
    isCameraEnabledNotifier.value = enabled;

    if (_roomState.userId != null) {
      _roomState.updateUserMediaState(
        _roomState.userId!,
        isCameraOff: !enabled,
      );
    }

    if (_roomState.isInRoom && _signalingClient.isConnected) {
      _signalingClient.send(
        SignalingMessage(
          event: 'media_state_changed',
          roomId: _roomState.roomId ?? '',
          userId: _roomState.userId ?? '',
          payload: {
            'type': 'video',
            'kind': 'video',
            'muted': !enabled,
            'video_muted': !enabled,
            'camera_off': !enabled,
            'is_camera_off': !enabled,
            'enabled': enabled,
          },
        ),
      );
    }
  }

  /// Listens for remote media state change events from the host/co-hosts.
  void _bindMediaStateSignaling() {
    _mediaStateSubscription = _signalingClient.onMediaStateChanged.listen((
      msg,
    ) {
      final payload = msg.payload;
      final targetUserId = msg.userId.isNotEmpty
          ? msg.userId
          : (msg.targetUser ?? '');

      if (payload is Map<String, dynamic>) {
        final type =
            payload['type'] as String? ?? payload['kind'] as String? ?? '';
        final isMuted =
            (payload['muted'] as bool?) ??
            (payload['is_muted'] as bool?) ??
            (payload['audio_muted'] as bool?) ??
            false;
        final isCameraOff =
            (payload['camera_off'] as bool?) ??
            (payload['is_camera_off'] as bool?) ??
            (payload['video_muted'] as bool?) ??
            (payload['enabled'] is bool
                ? !(payload['enabled'] as bool)
                : null) ??
            (type == 'video' ? isMuted : false);

        // If the host force-muted or disabled the camera of this local user
        final isTargetingMe = (_roomState.userId != null && _roomState.userId!.isNotEmpty) &&
            ((msg.targetUser != null && msg.targetUser!.isNotEmpty && msg.targetUser == _roomState.userId) ||
             (payload['target_user'] != null && payload['target_user'].toString().isNotEmpty && payload['target_user'] == _roomState.userId && payload['forced_by_host'] == true));
        if (isTargetingMe) {
          if (type == 'audio') {
            _webRTCManager.setLocalTrackEnabled('audio', !isMuted);
            isMicrophoneMutedNotifier.value = isMuted;
          } else if (type == 'video') {
            _webRTCManager.setLocalTrackEnabled('video', !isCameraOff);
            isCameraEnabledNotifier.value = !isCameraOff;
          }
        }

        // Synchronize remote media stream tracks to immediately mute sound or disable video frames
        if (type == 'audio') {
          _mediaStreamManager.setRemoteTrackEnabled(
            targetUserId.isNotEmpty ? targetUserId : null,
            'audio',
            !isMuted,
          );
        } else if (type == 'video') {
          _mediaStreamManager.setRemoteTrackEnabled(
            targetUserId.isNotEmpty ? targetUserId : null,
            'video',
            !isCameraOff,
          );
        }

        final bool isExplicitHostTarget = targetUserId.isNotEmpty &&
            _roomState.hostId != null &&
            _roomState.hostId!.isNotEmpty &&
            (targetUserId == _roomState.hostId || targetUserId == 'host');
        if (isExplicitHostTarget) {
          if (type == 'video') {
            isHostCameraOffNotifier.value = isCameraOff;
          } else if (type == 'audio') {
            isHostMicrophoneMutedNotifier.value = isMuted;
          }
        }

        if (targetUserId.isNotEmpty) {
          if (type == 'video') {
            _roomState.updateUserMediaState(
              targetUserId,
              isCameraOff: isCameraOff,
            );
          } else if (type == 'audio') {
            _roomState.updateUserMediaState(targetUserId, isMuted: isMuted);
          } else {
            _roomState.updateUserMediaState(
              targetUserId,
              isMuted: isMuted,
              isCameraOff: isCameraOff,
            );
          }
        }

        onHostMediaStateChanged?.call(type, isMuted);
      }
    });
  }

  /// Switches between front and back camera.
  Future<void> switchCamera() async {
    if (_roomState.isAudioOnly) return;
    await _mediaStreamManager.switchCamera();
  }

  /// Sets the preferred simulcast layer subscription: `'f'` (high), `'h'` (medium), `'q'` (low).
  void setSimulcastLayer(String layer, {String? targetUserId}) {
    if (_roomState.isAudioOnly) return;
    if (layer != 'f' && layer != 'h' && layer != 'q') {
      OmniCastLogger.error(
        '[MediaController] Invalid simulcast layer: $layer (expected f, h, or q)',
      );
      return;
    }
    simulcastLayerNotifier.value = layer;
    _signalingClient.send(
      SignalingMessage(
        event: 'request_layer',
        roomId: '',
        userId: '',
        targetUser: targetUserId,
        payload: {'layer': layer},
      ),
    );
  }

  /// Enables or disables adaptive streaming bandwidth management for viewers.
  ///
  /// `true` hands layer selection back to the SFU's bandwidth-based ABR (`request_layer` = `auto`);
  /// `false` pins the viewer to the currently selected layer ([currentSimulcastLayer]).
  void enableAdaptiveStreaming(bool enable) {
    _adaptiveStreamingEnabled = enable;
    if (_roomState.isAudioOnly) return;
    _signalingClient.send(
      SignalingMessage(
        event: 'request_layer',
        roomId: '',
        userId: '',
        payload: {'layer': enable ? 'auto' : simulcastLayerNotifier.value},
      ),
    );
  }

  /// Enables or disables Dynacast smart publisher layer muting.
  void enableDynacast(bool enable) {
    _dynacastEnabled = enable;
    if (!enable && !_roomState.isAudioOnly) {
      _webRTCManager.setPublisherLayerActive('f', true);
      _webRTCManager.setPublisherLayerActive('h', true);
      _webRTCManager.setPublisherLayerActive('q', true);
    }
  }

  /// Requests a specific simulcast layer from the SFU for a given remote peer.
  void requestLayerForUser({
    required String targetUserId,
    required String layer,
  }) {
    if (_roomState.isAudioOnly) return;
    if (layer != 'f' && layer != 'h' && layer != 'q') return;

    _signalingClient.send(
      SignalingMessage(
        event: 'request_layer',
        roomId: '',
        userId: '',
        targetUser: targetUserId,
        payload: {'layer': layer},
      ),
    );
  }

  /// Tells the SFU which remote tiles are currently on screen.
  ///
  /// Calls are cheap: only a real change schedules a message, and changes within [viewportDebounce] are merged into a
  /// single `set_viewport` carrying the full visible list (the server keeps a whitelist per viewer; the host is always
  /// visible). [OmniCastNativeViewportTracker] calls this for every item on every scroll tick, which used to send one
  /// message per item per tick.
  void setRemoteTrackVisibility(String targetUserId, bool isVisible) {
    if (!_dynacastEnabled || _roomState.isAudioOnly || targetUserId.isEmpty) {
      return;
    }
    final bool changed;
    if (isVisible) {
      changed = _hiddenRemoteTracks.remove(targetUserId) |
          _visibleRemoteTracks.add(targetUserId);
    } else {
      changed = _visibleRemoteTracks.remove(targetUserId) |
          _hiddenRemoteTracks.add(targetUserId);
    }
    if (!changed) return;
    _viewportTimer?.cancel();
    _viewportTimer = Timer(viewportDebounce, _sendViewport);
  }

  void _sendViewport() {
    _viewportTimer?.cancel();
    _viewportTimer = null;
    if (_hiddenRemoteTracks.isEmpty && _visibleRemoteTracks.isEmpty) return;
    if (!_signalingClient.isConnected) return;
    // An empty whitelist means "everything" to the server, so when every tile is hidden the host (always forwarded)
    // stands in to keep the whitelist non-empty.
    final visible = _hiddenRemoteTracks.isEmpty
        ? const <String>[]
        : (_visibleRemoteTracks.isEmpty
              ? const <String>['host']
              : _visibleRemoteTracks.toList());
    _signalingClient.send(
      SignalingMessage(
        event: 'set_viewport',
        roomId: _roomState.roomId ?? '',
        userId: _roomState.userId ?? '',
        payload: {'visible_speakers': visible},
      ),
    );
  }

  /// Asks the SFU for an immediate keyframe (PLI) so a newly shown video renders without waiting for the next one.
  ///
  /// Requests are rate limited to one per [minKeyframeInterval]: the SFU forwards each one to the publisher for the
  /// whole room, so requests that arrive faster are merged into a single trailing request instead of being dropped.
  void requestKeyframe({String? targetUserId}) {
    if (!_signalingClient.isConnected || !_roomState.isInRoom) return;
    final now = DateTime.now();
    final last = _lastKeyframeSentAt;
    if (last == null || now.difference(last) >= minKeyframeInterval) {
      _sendKeyframeRequest(targetUserId);
      return;
    }
    _pendingKeyframeTarget = targetUserId ?? _pendingKeyframeTarget;
    if (_keyframePending) return;
    _keyframePending = true;
    _keyframeTimer = Timer(minKeyframeInterval - now.difference(last), () {
      _keyframePending = false;
      final target = _pendingKeyframeTarget;
      _pendingKeyframeTarget = null;
      requestKeyframe(targetUserId: target);
    });
  }

  void _sendKeyframeRequest(String? targetUserId) {
    _lastKeyframeSentAt = DateTime.now();
    _signalingClient.send(
      SignalingMessage(
        event: 'request_keyframe',
        roomId: _roomState.roomId ?? '',
        userId: _roomState.userId ?? '',
        payload: {'target_user': targetUserId},
      ),
    );
  }

  /// Built-in hardware permission requester for Camera and Microphone.
  ///
  /// Automatically prompts the operating system (Android & iOS) to grant camera and audio access.
  Future<bool> requestPermissions({
    bool camera = true,
    bool microphone = true,
  }) async {
    try {
      final permissions = <Permission>[];
      if (camera) permissions.add(Permission.camera);
      if (microphone) permissions.add(Permission.microphone);

      if (permissions.isNotEmpty) {
        final statuses = await permissions.request();
        final allGranted = statuses.values.every((s) => s.isGranted);
        if (!allGranted) return false;
      }

      final stream = await _mediaStreamManager.openUserMedia(
        video: camera,
        audio: microphone,
      );
      return stream.getVideoTracks().isNotEmpty ||
          stream.getAudioTracks().isNotEmpty;
    } catch (e) {
      OmniCastLogger.error(
        '[MediaController] Permission or media access failed: $e',
      );
      return false;
    }
  }

  /// Disposes internal listeners, observers, and atomic notifiers.
  void dispose() {
    _roomState.removeListener(_onRoomStateChanged);
    if (_autoPauseOnBackground) {
      try {
        WidgetsBinding.instance.removeObserver(this);
      } catch (_) {}
    }
    _dynacastSubscription?.cancel();
    _mediaStateSubscription?.cancel();
    _reconnectSubscription?.cancel();
    _keyframeTimer?.cancel();
    _viewportTimer?.cancel();
    _audioLevelDetector.dispose();
    isMicrophoneMutedNotifier.dispose();
    isCameraEnabledNotifier.dispose();
    simulcastLayerNotifier.dispose();
    isHostCameraOffNotifier.dispose();
    isHostMicrophoneMutedNotifier.dispose();
  }
}
