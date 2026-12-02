import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import '../media/media_controller.dart';
import '../media/media_stream_manager.dart';

/// An atomic, headless, and lightweight WebRTC video rendering widget.
///
/// Designed with zero forced styling, borders, or fixed aspect ratios.
/// Implements lazy [RTCVideoRenderer] initialization upon mount and aggressive
/// disposal on unmount to completely eliminate memory and VRAM leaks.
class OmniCastVideoView extends StatefulWidget {
  /// The [MediaStreamManager] holding local and remote video streams.
  final MediaStreamManager mediaStreamManager;

  /// The user ID or peer ID to render. If null or `'local'`, renders local camera.
  final String? userId;

  /// Optional [MediaController] to dispatch adaptive streaming layer requests.
  final MediaController? mediaController;

  /// Whether to mirror the video rendering.
  /// If null (default), automatically mirrors only for local camera (`userId == null` or `'local'`)
  /// and NEVER mirrors for remote video streams (`userId != 'local'`).
  /// Pass `false` explicitly to disable mirroring, or `true` to enable it.
  final bool? mirror;

  /// The object fit strategy for rendering the video (cover, contain, fill).
  final RTCVideoViewObjectFit objectFit;

  /// Whether to automatically send adaptive streaming layer requests. Defaults to false (headless).
  final bool enableAdaptiveStreaming;

  /// Optional custom placeholder widget when video stream is loading or inactive.
  final Widget? placeholder;

  /// Optional callback invoked when the [RTCVideoRenderer] is initialized and ready.
  final void Function(RTCVideoRenderer renderer)? onRendererReady;

  const OmniCastVideoView({
    super.key,
    required this.mediaStreamManager,
    this.userId,
    this.mediaController,
    this.mirror,
    this.objectFit = RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
    this.enableAdaptiveStreaming = false,
    this.placeholder,
    this.onRendererReady,
  });

  @override
  State<OmniCastVideoView> createState() => _OmniCastVideoViewState();
}

class _OmniCastVideoViewState extends State<OmniCastVideoView> {
  RTCVideoRenderer? _renderer;
  bool _isMounted = false;
  String? _lastAdaptiveLayer;
  MediaStream? _lastKeyframeStream;

  bool get _effectiveMirror {
    if (widget.mirror != null) return widget.mirror!;
    final isLocal = widget.userId == null || widget.userId == 'local';
    return isLocal; // Local front camera = true, Remote streams = false (never mirrored)
  }

  bool get _isLocal => widget.userId == null || widget.userId == 'local';

  @override
  void initState() {
    super.initState();
    _isMounted = true;
    widget.mediaStreamManager.addListener(_onStreamManagerChanged);
    _registerTile();
    _initializeLazyRenderer();
  }

  /// With a [MediaController], this view is a remote tile on screen: report it so the server subscribes to its video.
  void _registerTile() {
    final id = widget.userId;
    if (_isLocal || id == null) return;
    widget.mediaController?.registerTile(id, this);
  }

  void _unregisterTile(OmniCastVideoView view) {
    final id = view.userId;
    if (id == null || id == 'local') return;
    view.mediaController?.unregisterTile(id, this);
  }

  @override
  void didUpdateWidget(covariant OmniCastVideoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaStreamManager != widget.mediaStreamManager) {
      oldWidget.mediaStreamManager.removeListener(_onStreamManagerChanged);
      widget.mediaStreamManager.addListener(_onStreamManagerChanged);
    }
    if (oldWidget.userId != widget.userId ||
        !identical(oldWidget.mediaController, widget.mediaController)) {
      _unregisterTile(oldWidget);
      _registerTile();
    }
    if (oldWidget.userId != widget.userId) {
      // A different participant: drop the old renderer and the layer/keyframe bookkeeping that belonged to them, then
      // look up (or create) the new one.
      _renderer = null;
      _lastAdaptiveLayer = null;
      _lastKeyframeStream = null;
      _onStreamManagerChanged();
      _initializeLazyRenderer();
    }
  }

  /// The manager notifies for every change anywhere (mute toggles, other participants, screen share...), and many views
  /// listen at once, so this must be cheap and must only rebuild or talk to the server when this view's own stream or
  /// renderer actually changed.
  void _onStreamManagerChanged() {
    if (!_isMounted) return;
    final isLocal = _isLocal;
    final manager = widget.mediaStreamManager;
    final targetStream = isLocal
        ? manager.localStream
        : manager.getRemoteStream(widget.userId);
    final targetRenderer = isLocal
        ? manager.localRenderer
        : manager.getRenderer(widget.userId);

    var changed = false;
    if (!identical(_renderer, targetRenderer)) {
      // Also covers the renderer being disposed (participant left): never keep drawing a renderer the manager no
      // longer owns, that throws "used after dispose" inside the video widget.
      _renderer = targetRenderer;
      changed = true;
    }

    final renderer = _renderer;
    if (renderer != null &&
        targetStream != null &&
        !identical(renderer.srcObject, targetStream)) {
      try {
        renderer.srcObject = targetStream;
        changed = true;
      } catch (_) {
        // Renderer not initialized yet (allocation failed or still pending): the lazy initializer will retry.
      }
    }

    // One keyframe request per newly shown stream, not one per notification (each is a keyframe the publisher encodes).
    if (!isLocal &&
        targetStream != null &&
        !identical(_lastKeyframeStream, targetStream) &&
        targetStream.getVideoTracks().isNotEmpty) {
      _lastKeyframeStream = targetStream;
      widget.mediaController?.requestKeyframe(targetUserId: widget.userId);
    }

    if (changed && mounted) {
      setState(() {});
    }
  }

  /// Lazy initialization: fetch or initialize renderer from MediaStreamManager without duplicate textures.
  Future<void> _initializeLazyRenderer() async {
    final requestedUserId = widget.userId;
    try {
      final isLocal = _isLocal;
      RTCVideoRenderer? renderer;
      if (isLocal) {
        renderer = await widget.mediaStreamManager.initLocalRenderer();
      } else {
        renderer = await widget.mediaStreamManager.getOrCreateRemoteRenderer(
          requestedUserId!,
        );
      }

      // The widget was unmounted, or pointed at another participant, while the renderer was being created.
      if (!_isMounted || widget.userId != requestedUserId) return;

      if (mounted) {
        setState(() {
          _renderer = renderer;
        });
        if (renderer != null) {
          widget.onRendererReady?.call(renderer);
        }
        _onStreamManagerChanged();
      }
    } catch (e) {
      // Graceful fallback if device has temporarily reached EGL context limits
    }
  }

  /// Picks the simulcast layer that fits this tile and asks the SFU for it, once per change and never from inside
  /// `build` (sending a message while building is a side effect Flutter may repeat on every rebuild).
  void _checkAdaptiveStreaming(BoxConstraints constraints) {
    if (!widget.enableAdaptiveStreaming ||
        widget.mediaController == null ||
        widget.userId == null ||
        widget.userId == 'local') {
      return;
    }

    final width = constraints.maxWidth;
    final height = constraints.maxHeight;
    if (width.isInfinite || height.isInfinite || width <= 0 || height <= 0) {
      return;
    }

    final maxDim = width > height ? width : height;
    final targetLayer = maxDim <= 360 ? 'q' : (maxDim <= 720 ? 'h' : 'f');

    if (_lastAdaptiveLayer != targetLayer) {
      _lastAdaptiveLayer = targetLayer;
      final userId = widget.userId!;
      final controller = widget.mediaController!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_isMounted || _lastAdaptiveLayer != targetLayer) return;
        controller.requestLayerForUser(
          targetUserId: userId,
          layer: targetLayer,
        );
      });
    }
  }

  @override
  void dispose() {
    _isMounted = false;
    _unregisterTile(widget);
    widget.mediaStreamManager.removeListener(_onStreamManagerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final renderer = _renderer;
    if (renderer == null ||
        renderer.srcObject == null ||
        renderer.srcObject!.getVideoTracks().isEmpty) {
      return widget.placeholder ?? const SizedBox.shrink();
    }

    // The texture is repainted by the engine on its own: wrapping it in a RepaintBoundary keeps the rest of the screen
    // (chat, hearts, gift animations) from being repainted with every video frame, and the other way round.
    final Widget video;
    if (widget.enableAdaptiveStreaming) {
      video = LayoutBuilder(
        builder: (context, constraints) {
          _checkAdaptiveStreaming(constraints);
          return RTCVideoView(
            renderer,
            mirror: _effectiveMirror,
            objectFit: widget.objectFit,
          );
        },
      );
    } else {
      video = RTCVideoView(
        renderer,
        mirror: _effectiveMirror,
        objectFit: widget.objectFit,
      );
    }
    return RepaintBoundary(child: video);
  }
}
