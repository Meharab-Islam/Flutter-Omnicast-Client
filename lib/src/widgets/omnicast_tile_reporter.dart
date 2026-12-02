import 'package:flutter/widgets.dart';
import '../media/media_controller.dart';

/// Reports that its [child] is a remote video tile on screen, so the server subscribes this client to that user's video.
///
/// The server forwards co-host video only for the users a client reports (`set_viewport`, capped server-side), so every
/// widget that lays out a remote participant's video must be wrapped in one of these. The built-in stage widgets
/// ([OmniCastDynamicStage], [OmniCastStageGrid], [OmniCastVideoCanvas], [OmniCastVideoView]) already do it; wrap the tiles
/// of a custom stage yourself:
///
/// ```dart
/// OmniCastTileReporter(
///   mediaController: client.media,
///   userId: seat.userId!,
///   child: MyTile(...),
/// )
/// ```
///
/// The tile is registered when it is mounted (so the first frame already reports it), its width is updated when it
/// changes (a tile of 360 logical pixels or less asks for the low simulcast layer), and it is released when it is
/// unmounted. Reporting the local user, the host or an empty id does nothing useful and is ignored by the controller.
class OmniCastTileReporter extends StatefulWidget {
  final MediaController mediaController;
  final String userId;
  final Widget child;

  const OmniCastTileReporter({
    super.key,
    required this.mediaController,
    required this.userId,
    required this.child,
  });

  @override
  State<OmniCastTileReporter> createState() => _OmniCastTileReporterState();
}

class _OmniCastTileReporterState extends State<OmniCastTileReporter> {
  double? _reportedWidth;

  @override
  void initState() {
    super.initState();
    widget.mediaController.registerTile(widget.userId, this);
  }

  @override
  void didUpdateWidget(covariant OmniCastTileReporter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.userId != widget.userId ||
        !identical(oldWidget.mediaController, widget.mediaController)) {
      oldWidget.mediaController.unregisterTile(oldWidget.userId, this);
      _reportedWidth = null;
      widget.mediaController.registerTile(widget.userId, this);
    }
  }

  @override
  void dispose() {
    widget.mediaController.unregisterTile(widget.userId, this);
    super.dispose();
  }

  void _reportWidth(double width) {
    if (_reportedWidth == width) return;
    _reportedWidth = width;
    widget.mediaController.registerTile(widget.userId, this, width: width);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (width.isFinite && width > 0 && width != _reportedWidth) {
          // Not from inside layout: registering schedules a timer, never a rebuild, so it is safe, but defer it anyway
          // so a tile that is rebuilt many times in a frame reports once.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _reportWidth(width);
          });
        }
        return widget.child;
      },
    );
  }
}
