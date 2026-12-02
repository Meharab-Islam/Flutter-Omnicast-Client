import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'video_parameters.dart';
import '../utils/omnicast_logger.dart';

/// Manages local media hardware (camera, microphone) and maintains a dynamic
/// registry of [RTCVideoRenderer] instances for local preview and all remote peers.
class MediaStreamManager with ChangeNotifier {
  MediaStream? _localStream;
  RTCVideoRenderer? _localRenderer;
  MediaStream? _screenStream;
  RTCVideoRenderer? _screenRenderer;
  MediaStreamTrack? _musicTrack;
  MediaStream? _musicStream;

  final Map<String, RTCVideoRenderer> _remoteRenderers = {};
  final Map<String, MediaStream> _remoteStreams = {};
  final Map<String, RTCVideoRenderer> _remoteScreenRenderers = {};
  final Map<String, MediaStream> _remoteScreenStreams = {};
  final Map<String, String> _aliases = {};

  /// `{stream_id: user_id}` as announced by the engine.
  final Map<String, String> _streamOwners = {};

  /// Bumped by [clearRemote]; a renderer that finished initializing for an older generation is disposed, not kept.
  int _remoteGeneration = 0;

  /// Renderers that are still being initialized, so two callers asking for the same user at the same moment share one
  /// renderer instead of each allocating a GPU texture (the loser of that race used to leak).
  final Map<String, Future<RTCVideoRenderer?>> _pendingRemoteRenderers = {};
  final Map<String, Future<RTCVideoRenderer?>> _pendingRemoteScreenRenderers = {};

  bool _remoteVideoSuspended = false;

  VideoParameters _currentParameters = VideoParameters.presetSmooth480p;
  bool _isAudioMuted = false;
  bool _isVideoMuted = false;
  bool _isScreenSharing = false;
  bool _isDisposed = false;

  // Getters
  MediaStream? get localStream => _localStream;
  RTCVideoRenderer? get localRenderer => _localRenderer;
  MediaStream? get screenStream => _screenStream;
  RTCVideoRenderer? get screenRenderer => _screenRenderer;
  MediaStreamTrack? get musicTrack => _musicTrack;
  MediaStream? get musicStream => _musicStream;
  bool get isScreenSharing => _isScreenSharing;
  bool get hasMusicTrack => _musicTrack != null;

  VideoParameters get currentParameters => _currentParameters;
  Map<String, RTCVideoRenderer> get remoteRenderers =>
      Map.unmodifiable(_remoteRenderers);
  Map<String, MediaStream> get remoteStreams =>
      Map.unmodifiable(_remoteStreams);
  Map<String, RTCVideoRenderer> get remoteScreenRenderers =>
      Map.unmodifiable(_remoteScreenRenderers);
  Map<String, MediaStream> get remoteScreenStreams =>
      Map.unmodifiable(_remoteScreenStreams);

  bool get isAudioMuted => _isAudioMuted;
  bool get isVideoMuted => _isVideoMuted;
  bool get hasLocalStream => _localStream != null;

  /// The id the engine gives a user inside SDP stream and track ids: every character outside letters, digits, `-` and
  /// `_` becomes `_` (the engine's `SanitizeSDPToken`). `mina@x.com` travels as `mina_x_com`.
  static String sanitizeWireId(String id) {
    if (id.isEmpty) return 'stream';
    return id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  }

  /// Finds the real user id a wire id belongs to among [knownIds]: the one id whose sanitized form equals [wireId].
  /// Null when none matches, or when two ids sanitize to the same string (then the wire id cannot tell them apart; the
  /// engine's `streams` map, see [registerStreamOwners], is the authority).
  static String? matchWireId(String wireId, Iterable<String> knownIds) {
    String? found;
    for (final id in knownIds) {
      if (id.isEmpty) continue;
      if (id == wireId || sanitizeWireId(id) == wireId) {
        if (found != null && found != id) return null;
        found = id;
      }
    }
    return found;
  }

  /// Registers an alias for a user ID (for example `'host'` for the host's user id). Matching is exact: an alias names
  /// one user, and a lookup never guesses from substrings or digits.
  void registerAlias(String alias, String targetId) {
    if (alias.isEmpty || targetId.isEmpty || alias == targetId) return;
    _aliases[alias] = targetId;
    final stream = _remoteStreams[targetId] ?? _remoteStreams[alias];
    if (stream != null) {
      _remoteStreams[alias] = stream;
      _remoteStreams[targetId] = stream;
    }
  }

  /// Records the engine's `streams` map (`{stream_id: user_id}`, sent in `new_cohost` and `room_info_sync`): the
  /// authority for which user publishes a received stream. A stream id carries a sanitized user id, so without the map
  /// the real id has to be guessed.
  void registerStreamOwners(Map<String, String> streams) {
    streams.forEach((streamId, userId) {
      if (streamId.isEmpty || userId.isEmpty) return;
      _streamOwners[streamId] = userId;
      registerAlias(streamId, userId);
    });
  }

  /// The user the engine said publishes [streamId], or null when the engine has not said.
  String? streamOwner(String streamId) => _streamOwners[streamId];

  /// Resolves an alias or canonical user ID (e.g. mapping alias to target user ID).
  String resolveUserId(String userId) => _aliases[userId] ?? userId;

  /// Exact lookup of [id] in [map]: the key itself, the user an alias points to, a key that is an alias of [id], then
  /// the engine's sanitized form of [id]. Null when there is no match: never a similar-looking or "only" entry.
  T? _lookup<T>(Map<String, T> map, String id) {
    final direct = map[id];
    if (direct != null) return direct;
    final target = _aliases[id];
    if (target != null) {
      final viaAlias = map[target];
      if (viaAlias != null) return viaAlias;
    }
    for (final e in _aliases.entries) {
      if (e.value == id) {
        final viaReverse = map[e.key];
        if (viaReverse != null) return viaReverse;
      }
    }
    final wire = sanitizeWireId(id);
    return wire == id ? null : map[wire];
  }

  /// Initializes the local video renderer safely without leaking EGL contexts.
  Future<RTCVideoRenderer?> initLocalRenderer() async {
    if (_localRenderer != null) {
      if (_localStream != null && _localRenderer!.srcObject != _localStream) {
        _localRenderer!.srcObject = _localStream;
      }
      return _localRenderer!;
    }

    final renderer = RTCVideoRenderer();
    try {
      await renderer.initialize();
      _localRenderer = renderer;
      if (_localStream != null) {
        renderer.srcObject = _localStream;
      }
    } catch (e) {
      OmniCastLogger.warn(
        '[MediaStreamManager] initLocalRenderer failed to allocate EGL context: $e',
      );
      return null;
    }
    notifyListeners();
    return renderer;
  }

  /// Initializes the local screen share video renderer.
  Future<RTCVideoRenderer?> initScreenRenderer() async {
    if (_screenRenderer != null) return _screenRenderer!;

    final renderer = RTCVideoRenderer();
    try {
      await renderer.initialize();
      _screenRenderer = renderer;
      if (_screenStream != null) {
        renderer.srcObject = _screenStream;
      }
    } catch (e) {
      OmniCastLogger.warn(
        '[MediaStreamManager] initScreenRenderer failed to allocate EGL context: $e',
      );
      return null;
    }
    notifyListeners();
    return renderer;
  }

  /// Starts capturing device display screen and optional system audio.
  ///
  /// [frameRate] defaults to 15 fps: screen content is mostly static, and 30 fps roughly doubles capture, encode and
  /// upload cost (heat and data) for no visible gain.
  Future<MediaStream?> startScreenShare({
    bool captureAudio = false,
    int frameRate = 15,
  }) async {
    if (_isDisposed) {
      throw StateError('Cannot start screen share on disposed MediaStreamManager');
    }

    await stopScreenShare();

    try {
      final Map<String, dynamic> mediaConstraints = {
        'audio': captureAudio,
        'video': {
          'mandatory': {
            'minWidth': '1280',
            'minHeight': '720',
            'minFrameRate': '$frameRate',
          },
          'frameRate': frameRate,
          'facingMode': 'user',
          'optional': [],
        }
      };

      final stream = await navigator.mediaDevices.getDisplayMedia(mediaConstraints);
      _screenStream = stream;
      _isScreenSharing = true;

      // Listen for screen share termination from OS system tray/notification
      for (final track in stream.getVideoTracks()) {
        track.onEnded = () {
          stopScreenShare();
        };
      }

      if (_screenRenderer != null) {
        _screenRenderer!.srcObject = stream;
      }

      notifyListeners();
      return stream;
    } catch (e) {
      OmniCastLogger.error('[MediaStreamManager] getDisplayMedia failed: $e');
      _isScreenSharing = false;
      notifyListeners();
      return null;
    }
  }

  /// Stops the local screen share stream and clears its renderer.
  Future<void> stopScreenShare() async {
    if (_screenStream != null) {
      for (final track in _screenStream!.getTracks()) {
        try {
          await track.stop();
        } catch (_) {}
      }
      try {
        await _screenStream!.dispose();
      } catch (_) {}
      _screenStream = null;
    }

    if (_screenRenderer != null) {
      _screenRenderer!.srcObject = null;
    }

    _isScreenSharing = false;
    notifyListeners();
  }

  /// Publishes a secondary auxiliary music/in-app audio track.
  Future<void> publishMusicTrack(MediaStreamTrack track) async {
    _musicTrack = track;
    try {
      _musicStream = await createLocalMediaStream('music_stream_${track.id}');
      await _musicStream!.addTrack(track);
    } catch (_) {}
    notifyListeners();
  }

  /// Stops publishing the secondary music track.
  Future<void> stopMusicTrack() async {
    if (_musicTrack != null) {
      try {
        await _musicTrack!.stop();
      } catch (_) {}
      _musicTrack = null;
    }
    if (_musicStream != null) {
      try {
        await _musicStream!.dispose();
      } catch (_) {}
      _musicStream = null;
    }
    notifyListeners();
  }

  /// Opens the device camera and microphone with custom [VideoParameters].
  Future<MediaStream> openUserMedia({
    VideoParameters? parameters,
    bool video = true,
    bool audio = true,
    int? width,
    int? height,
    int? frameRate,
    String? facingMode,
  }) async {
    if (_isDisposed) {
      throw StateError(
        'Cannot open user media on a disposed MediaStreamManager',
      );
    }

    if (parameters != null) {
      _currentParameters = parameters;
    } else if (width != null ||
        height != null ||
        frameRate != null ||
        facingMode != null) {
      _currentParameters = VideoParameters.custom(
        width: width ?? _currentParameters.width,
        height: height ?? _currentParameters.height,
        fps: frameRate ?? _currentParameters.frameRate,
        facingMode: facingMode ?? _currentParameters.facingMode,
      );
    }

    // Check if we already have an active local stream with the requested video/audio tracks
    final hasActiveVideo = _localStream != null &&
        _localStream!.getVideoTracks().any((t) => t.enabled && !(t.muted ?? false));
    final hasActiveAudio = _localStream != null &&
        _localStream!.getAudioTracks().isNotEmpty;

    if (_localStream != null &&
        (!video || hasActiveVideo) &&
        (!audio || hasActiveAudio) &&
        parameters == null &&
        width == null &&
        height == null) {
      OmniCastLogger.log(
        '[MediaStreamManager] Existing localStream is active, reusing without restarting camera hardware',
      );
      if (_localRenderer != null && _localRenderer!.srcObject != _localStream) {
        _localRenderer!.srcObject = _localStream;
      }
      _isAudioMuted = !audio;
      _isVideoMuted = !video;
      notifyListeners();
      return _localStream!;
    }

    // Stop existing local stream if any
    await stopLocalMedia();

    // Request permissions proactively if needed
    try {
      if (video) {
        await Permission.camera.request();
      }
      if (audio) {
        await Permission.microphone.request();
      }
    } catch (_) {}

    final mediaConstraints = _currentParameters.toMediaConstraints(
      video: video,
      audio: audio,
    );

    MediaStream stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia(mediaConstraints);
    } catch (e) {
      OmniCastLogger.error(
        '[MediaStreamManager] Primary getUserMedia failed ($e), attempting baseline fallback constraints',
      );
      try {
        stream = await navigator.mediaDevices.getUserMedia({
          'audio': audio,
          'video': video
              ? {'facingMode': _currentParameters.facingMode}
              : false,
        });
      } catch (fallbackError) {
        OmniCastLogger.error(
          '[MediaStreamManager] Fallback getUserMedia failed: $fallbackError',
        );
        rethrow;
      }
    }

    _localStream = stream;

    // Attach stream to existing local renderer if active without creating redundant EGL contexts
    if (_localRenderer != null && _localRenderer!.srcObject != stream) {
      _localRenderer!.srcObject = stream;
    }

    _isAudioMuted = !audio;
    _isVideoMuted = !video;

    notifyListeners();
    return stream;
  }

  /// Toggles front/back camera if a video track exists on the local stream.
  Future<void> switchCamera() async {
    if (_localStream == null) return;

    final videoTracks = _localStream!.getVideoTracks();
    if (videoTracks.isNotEmpty) {
      await Helper.switchCamera(videoTracks.first);
    }
  }

  /// Enables or disables the local audio track (mic mute/unmute).
  void toggleAudio(bool enabled) {
    if (_localStream == null) return;

    final audioTracks = _localStream!.getAudioTracks();
    for (final track in audioTracks) {
      track.enabled = enabled;
    }
    _isAudioMuted = !enabled;
    notifyListeners();
  }

  /// Enables or disables the local video track (camera mute/unmute).
  void toggleVideo(bool enabled) {
    if (_localStream == null) return;

    final videoTracks = _localStream!.getVideoTracks();
    for (final track in videoTracks) {
      track.enabled = enabled;
    }
    _isVideoMuted = !enabled;
    notifyListeners();
  }

  /// Explicitly mutes or unmutes a remote peer's media track by kind ('audio' or 'video').
  void setRemoteTrackEnabled(String? userId, String kind, bool enabled) {
    if (userId != null && userId.isNotEmpty) {
      final stream = getRemoteStream(userId);
      if (stream != null) {
        if (kind == 'audio') {
          for (final track in stream.getAudioTracks()) {
            track.enabled = enabled;
          }
        } else if (kind == 'video') {
          for (final track in stream.getVideoTracks()) {
            track.enabled = enabled;
          }
        }
      }
      // If a specific userId was targeted, do NOT touch other users' streams!
      return;
    }

    // Only if userId is explicitly omitted/empty, apply to all remote streams
    for (final stream in _remoteStreams.values) {
      if (kind == 'audio') {
        for (final track in stream.getAudioTracks()) {
          track.enabled = enabled;
        }
      } else if (kind == 'video') {
        for (final track in stream.getVideoTracks()) {
          track.enabled = enabled;
        }
      }
    }
  }

  /// Creates and initializes one renderer for [key], or joins the creation that is already running for it.
  /// Returns null when the platform could not allocate one (for example the EGL context limit was reached).
  Future<RTCVideoRenderer?> _createRendererOnce(
    Map<String, Future<RTCVideoRenderer?>> pending,
    String key,
    String label,
  ) {
    final running = pending[key];
    if (running != null) return running;
    final future = () async {
      final renderer = RTCVideoRenderer();
      try {
        await renderer.initialize();
        return renderer;
      } catch (e) {
        OmniCastLogger.warn(
          '[MediaStreamManager] Failed to initialize RTCVideoRenderer for $label: $e',
        );
        try {
          await renderer.dispose();
        } catch (_) {}
        return null;
      }
    }();
    pending[key] = future;
    return future.whenComplete(() => pending.remove(key));
  }

  void _safeSetSrc(RTCVideoRenderer renderer, MediaStream? stream) {
    try {
      renderer.srcObject = stream;
    } catch (e) {
      OmniCastLogger.warn('[MediaStreamManager] Could not attach stream: $e');
    }
  }

  /// Retrieves or creates and initializes an [RTCVideoRenderer] for a given [userId].
  Future<RTCVideoRenderer> getOrCreateRemoteRenderer(String userId) async {
    final resolvedId = _aliases[userId] ?? userId;
    final cached = _remoteRenderers[resolvedId] ?? _remoteRenderers[userId];
    if (cached != null) {
      final stream = getRemoteStream(userId);
      if (stream != null && cached.srcObject != stream) {
        _safeSetSrc(cached, stream);
      }
      return cached;
    }

    final generation = _remoteGeneration;
    final created = await _createRendererOnce(
      _pendingRemoteRenderers,
      resolvedId,
      userId,
    );
    if (generation != _remoteGeneration && created != null) {
      // The session ended while the texture was being allocated: it belongs to nobody.
      try {
        await created.dispose();
      } catch (_) {}
      return RTCVideoRenderer();
    }

    // Someone else registered a renderer while we were waiting, or the manager was disposed: use theirs.
    final existing = _remoteRenderers[resolvedId] ?? _remoteRenderers[userId];
    if (existing != null) {
      if (created != null && !identical(created, existing)) {
        try {
          await created.dispose();
        } catch (_) {}
      }
      return existing;
    }
    if (created == null) {
      // Allocation failed: hand back an unregistered, uninitialized renderer (it renders nothing) so callers keep a
      // non-null contract, and let the next call retry instead of caching the failure forever.
      return RTCVideoRenderer();
    }
    if (_isDisposed) {
      try {
        await created.dispose();
      } catch (_) {}
      return created;
    }

    _remoteRenderers[resolvedId] = created;
    _remoteRenderers[userId] = created;

    final stream = getRemoteStream(userId);
    if (stream != null) {
      _safeSetSrc(created, stream);
    }
    return created;
  }

  /// Attaches a remote [MediaStream] to storage and notifies listening UI components.
  Future<RTCVideoRenderer?> attachRemoteStream(
    String userId,
    MediaStream stream,
  ) async {
    final existingStream = _remoteStreams[userId];
    MediaStream effectiveStream;

    if (stream.getVideoTracks().isNotEmpty) {
      effectiveStream = stream;
      if (existingStream != null) {
        for (final at in existingStream.getAudioTracks()) {
          if (!effectiveStream.getTracks().any((t) => t.id == at.id || t.kind == 'audio')) {
            try {
              at.enabled = true;
              await effectiveStream.addTrack(at);
            } catch (_) {}
          }
        }
      }
    } else if (existingStream != null && existingStream.getVideoTracks().isNotEmpty) {
      effectiveStream = existingStream;
      for (final at in stream.getAudioTracks()) {
        if (!effectiveStream.getTracks().any((t) => t.id == at.id || t.kind == 'audio')) {
          try {
            at.enabled = true;
            await effectiveStream.addTrack(at);
          } catch (_) {}
        }
      }
    } else {
      effectiveStream = stream;
      if (existingStream != null) {
        for (final track in existingStream.getTracks()) {
          if (!effectiveStream.getTracks().any((t) => t.id == track.id || t.kind == track.kind)) {
            try {
              track.enabled = true;
              await effectiveStream.addTrack(track);
            } catch (_) {}
          }
        }
      }
    }

    // Explicitly guarantee all tracks in effectiveStream are enabled (video stays off while the app is suspended)
    for (final t in effectiveStream.getTracks()) {
      try {
        t.enabled = t.kind == 'video' ? !_remoteVideoSuspended : true;
      } catch (_) {}
    }

    _remoteStreams[userId] = effectiveStream;
    final resolvedId = _aliases[userId];
    if (resolvedId != null && resolvedId != userId) {
      _remoteStreams[resolvedId] = effectiveStream;
    }
    for (final entry in _aliases.entries) {
      if (entry.key == userId || entry.value == userId || (resolvedId != null && (entry.key == resolvedId || entry.value == resolvedId))) {
        _remoteStreams[entry.key] = effectiveStream;
        _remoteStreams[entry.value] = effectiveStream;
      }
    }

    final primaryKey = resolvedId ?? userId;
    var primaryRenderer = _remoteRenderers[primaryKey] ?? _remoteRenderers[userId];
    if (primaryRenderer == null) {
      final generation = _remoteGeneration;
      final newRenderer = await _createRendererOnce(
        _pendingRemoteRenderers,
        primaryKey,
        primaryKey,
      );
      if (generation != _remoteGeneration) {
        if (newRenderer != null) {
          try {
            await newRenderer.dispose();
          } catch (_) {}
        }
        return null;
      }
      // A concurrent getOrCreateRemoteRenderer may have registered one while we awaited: never replace it.
      primaryRenderer = _remoteRenderers[primaryKey] ?? _remoteRenderers[userId];
      if (primaryRenderer == null && newRenderer != null && !_isDisposed) {
        _remoteRenderers[primaryKey] = newRenderer;
        _remoteRenderers[userId] = newRenderer;
        primaryRenderer = newRenderer;
      } else if (newRenderer != null && !identical(newRenderer, primaryRenderer)) {
        try {
          await newRenderer.dispose();
        } catch (_) {}
      }
      if (primaryRenderer != null) _safeSetSrc(primaryRenderer, effectiveStream);
    } else {
      _safeSetSrc(primaryRenderer, effectiveStream);
    }

    // Link all matching keys / aliases to this renderer and stream
    final matchingKeys = [
      userId,
      ?resolvedId,
      ..._aliases.keys.where((k) => _aliases[k] == userId || (resolvedId != null && _aliases[k] == resolvedId)),
    ];
    for (final k in matchingKeys) {
      var r = _remoteRenderers[k];
      if (r == null && primaryRenderer != null) {
        _remoteRenderers[k] = primaryRenderer;
      } else if (r != null) {
        _safeSetSrc(r, effectiveStream);
      }
    }

    notifyListeners();
    return primaryRenderer ?? _remoteRenderers[resolvedId ?? userId] ?? _remoteRenderers[userId];
  }

  /// Safely removes and disposes the [RTCVideoRenderer] and cached stream for a given [userId].
  Future<void> removeRemoteRenderer(String userId) async {
    final resolvedId = _aliases[userId] ?? userId;
    final stream = _remoteStreams.remove(resolvedId) ?? _remoteStreams.remove(userId);
    final renderer = _remoteRenderers.remove(resolvedId) ?? _remoteRenderers.remove(userId);
    if (renderer != null) {
      _remoteRenderers.removeWhere((k, v) => identical(v, renderer));
    }
    _remoteStreams.removeWhere((k, v) => identical(v, stream));

    // Tell mounted video views first, so they stop drawing this renderer before its texture goes away.
    if (stream != null || renderer != null) notifyListeners();

    if (renderer != null) {
      try {
        renderer.srcObject = null;
      } catch (_) {}
    }
    if (stream != null) {
      for (final track in stream.getTracks()) {
        try {
          await track.stop();
        } catch (_) {}
      }
      try {
        await stream.dispose();
      } catch (_) {}
    }
    if (renderer != null) {
      try {
        await renderer.dispose();
      } catch (_) {}
    }
    notifyListeners();
  }

  /// Releases everything remote: every camera and screen renderer (each holds a GPU texture), every remote stream and
  /// every alias and stream-owner mapping. Called when a session ends (leave, close, kick, refused join) and before the
  /// next one starts, so joining and leaving repeatedly never accumulates renderers. Local media is not touched.
  Future<void> clearRemote() async {
    _remoteGeneration++;
    final renderers = <RTCVideoRenderer>{
      ..._remoteRenderers.values,
      ..._remoteScreenRenderers.values,
    };
    final streams = <MediaStream>{
      ..._remoteStreams.values,
      ..._remoteScreenStreams.values,
    };
    _remoteRenderers.clear();
    _remoteStreams.clear();
    _remoteScreenRenderers.clear();
    _remoteScreenStreams.clear();
    _aliases.clear();
    _streamOwners.clear();
    _remoteVideoSuspended = false;
    // Tell mounted video views first, so they stop drawing before the textures go away.
    notifyListeners();
    for (final renderer in renderers) {
      try {
        renderer.srcObject = null;
      } catch (_) {}
    }
    for (final stream in streams) {
      for (final track in stream.getTracks()) {
        try {
          await track.stop();
        } catch (_) {}
      }
      try {
        await stream.dispose();
      } catch (_) {}
    }
    for (final renderer in renderers) {
      try {
        await renderer.dispose();
      } catch (_) {}
    }
    notifyListeners();
  }

  /// Releases everything held for one remote user: camera and screen renderers and streams, and the stream-owner and
  /// alias entries that pointed at them. Called when the user leaves the stage or their track is removed.
  Future<void> removeRemoteUser(String userId) async {
    final owned = _streamOwners.entries
        .where((e) => e.value == userId)
        .map((e) => e.key)
        .toList();
    await removeRemoteRenderer(userId);
    await removeRemoteScreenStream(userId);
    for (final streamId in owned) {
      _streamOwners.remove(streamId);
      _aliases.remove(streamId);
      _remoteStreams.remove(streamId);
      _remoteScreenStreams.remove(streamId);
    }
    _aliases.removeWhere((alias, target) => alias == userId || target == userId);
  }

  /// Returns the remote [MediaStream] published by [userId], or null when there is none. The match is exact (the id,
  /// its alias, or its sanitized wire form): `user_1` never gets the stream of `user_10`, and the host's stream is
  /// never returned for somebody else.
  MediaStream? getRemoteStream(String? userId) {
    if (userId == null || userId.isEmpty || userId == 'local') return null;
    return _lookup(_remoteStreams, userId);
  }

  /// Returns the [RTCVideoRenderer] showing [userId], or null when there is none (exact match, see [getRemoteStream]).
  /// Returns [localRenderer] if [userId] is null or 'local'.
  RTCVideoRenderer? getRenderer(String? userId) {
    if (userId == null || userId == 'local') {
      return _localRenderer;
    }
    if (userId.isEmpty) return null;
    return _lookup(_remoteRenderers, userId);
  }

  /// Attaches a remote screen share [MediaStream] to storage and notifies listening UI components.
  Future<RTCVideoRenderer?> attachRemoteScreenStream(
    String userId,
    MediaStream stream,
  ) async {
    _remoteScreenStreams[userId] = stream;
    final resolvedId = _aliases[userId];
    if (resolvedId != null && resolvedId != userId) {
      _remoteScreenStreams[resolvedId] = stream;
    }

    final renderer = await getOrCreateRemoteScreenRenderer(userId);
    _safeSetSrc(renderer, stream);

    notifyListeners();
    return renderer;
  }

  /// Removes and disposes the remote screen share stream and renderer for a given [userId].
  Future<void> removeRemoteScreenStream(String userId) async {
    final resolvedId = _aliases[userId] ?? userId;
    final stream = _remoteScreenStreams.remove(resolvedId) ?? _remoteScreenStreams.remove(userId);
    if (stream != null) {
      _remoteScreenStreams.removeWhere((k, v) => identical(v, stream));
      for (final track in stream.getTracks()) {
        try {
          await track.stop();
        } catch (_) {}
      }
      try {
        await stream.dispose();
      } catch (_) {}
    }

    final renderer = _remoteScreenRenderers.remove(resolvedId) ?? _remoteScreenRenderers.remove(userId);
    if (renderer != null) {
      _remoteScreenRenderers.removeWhere((k, v) => identical(v, renderer));
      renderer.srcObject = null;
      try {
        await renderer.dispose();
      } catch (_) {}
    }
    notifyListeners();
  }

  /// Retrieves or creates and initializes an [RTCVideoRenderer] for screen sharing of a given [userId].
  Future<RTCVideoRenderer> getOrCreateRemoteScreenRenderer(String userId) async {
    final resolvedId = _aliases[userId] ?? userId;
    final cached = _remoteScreenRenderers[resolvedId];
    if (cached != null) return cached;

    final generation = _remoteGeneration;
    final created = await _createRendererOnce(
      _pendingRemoteScreenRenderers,
      resolvedId,
      'screen $userId',
    );
    if (generation != _remoteGeneration && created != null) {
      try {
        await created.dispose();
      } catch (_) {}
      return RTCVideoRenderer();
    }
    final existing = _remoteScreenRenderers[resolvedId];
    if (existing != null) {
      if (created != null && !identical(created, existing)) {
        try {
          await created.dispose();
        } catch (_) {}
      }
      return existing;
    }
    if (created == null) return RTCVideoRenderer();
    if (_isDisposed) {
      try {
        await created.dispose();
      } catch (_) {}
      return created;
    }

    _remoteScreenRenderers[resolvedId] = created;
    final stream = _remoteScreenStreams[resolvedId] ?? _remoteScreenStreams[userId];
    if (stream != null) {
      _safeSetSrc(created, stream);
    }
    return created;
  }

  /// Returns the remote screen share [MediaStream] of [userId] (exact match), or null.
  MediaStream? getRemoteScreenStream(String? userId) {
    if (userId == null || userId == 'local') return _screenStream;
    if (userId.isEmpty) return null;
    return _lookup(_remoteScreenStreams, userId);
  }

  /// Returns the remote screen share [RTCVideoRenderer] of [userId] (exact match), or null.
  RTCVideoRenderer? getRemoteScreenRenderer(String? userId) {
    if (userId == null || userId == 'local') return _screenRenderer;
    if (userId.isEmpty) return null;
    return _lookup(_remoteScreenRenderers, userId);
  }

  /// Whether remote video is currently switched off by [setRemoteVideoSuspended].
  bool get isRemoteVideoSuspended => _remoteVideoSuspended;

  /// Switches every remote video track off (or back on). While suspended the video renderers stop drawing and the GPU
  /// is released from the work, which is what an app in the background needs. Audio is never touched, so a viewer keeps
  /// hearing the room. New remote tracks that arrive while suspended start switched off.
  void setRemoteVideoSuspended(bool suspended) {
    if (_isDisposed || _remoteVideoSuspended == suspended) return;
    _remoteVideoSuspended = suspended;
    final seen = <MediaStream>{};
    for (final stream in [..._remoteStreams.values, ..._remoteScreenStreams.values]) {
      if (!seen.add(stream)) continue;
      for (final track in stream.getVideoTracks()) {
        try {
          track.enabled = !suspended;
        } catch (_) {}
      }
    }
  }

  /// Stops all tracks in the local media stream and clears the local renderer source.
  Future<void> stopLocalMedia() async {
    if (_localStream != null) {
      for (final track in _localStream!.getTracks()) {
        try {
          await track.stop().timeout(
            const Duration(milliseconds: 250),
            onTimeout: () {},
          );
        } catch (_) {}
      }
      try {
        await _localStream!.dispose().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () {},
        );
      } catch (_) {}
      _localStream = null;
    }
    if (_localRenderer != null) {
      _localRenderer!.srcObject = null;
    }
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_isDisposed) {
      super.notifyListeners();
    }
  }

  /// Permanently disposes all hardware media streams, local renderer, and all remote renderers.
  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    await stopLocalMedia();
    await stopScreenShare();
    await stopMusicTrack();

    if (_localRenderer != null) {
      try {
        await _localRenderer!.dispose().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () {},
        );
      } catch (_) {}
      _localRenderer = null;
    }

    if (_screenRenderer != null) {
      try {
        await _screenRenderer!.dispose().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () {},
        );
      } catch (_) {}
      _screenRenderer = null;
    }

    final remoteIds = List<String>.from(_remoteRenderers.keys);
    for (final id in remoteIds) {
      await removeRemoteRenderer(id);
    }
    final remoteScreenIds = List<String>.from(_remoteScreenRenderers.keys);
    for (final id in remoteScreenIds) {
      await removeRemoteScreenStream(id);
    }
    _remoteStreams.clear();
    _remoteRenderers.clear();
    _remoteScreenStreams.clear();
    _remoteScreenRenderers.clear();
    _aliases.clear();

    super.dispose();
  }
}
