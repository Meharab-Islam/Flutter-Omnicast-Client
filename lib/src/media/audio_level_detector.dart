import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import '../webrtc/webrtc_manager.dart';

/// Real-time WebRTC audio energy and active speaker detector.
/// Polls [RTCPeerConnection.getStats] to extract normalized levels (0.0 to 1.0).
///
/// `getStats()` marshals every report across the platform channel, so it is the most expensive thing the SDK does on a
/// timer. The detector therefore: never runs two polls at once (a slow poll no longer queues up more), rounds levels to
/// [levelStep] and only publishes when the rounded map actually changed (silent rooms cause zero UI rebuilds), and can
/// be suspended while the app is in the background.
class AudioLevelDetector {
  final WebRTCManager _webRTCManager;
  final Duration pollInterval;

  /// Levels are rounded to a multiple of this step before they are published.
  final double levelStep;

  Timer? _pollTimer;
  bool _isDisposed = false;
  bool _polling = false;
  bool _running = false;
  bool _suspended = false;

  /// Map of trackId or userId -> audioLevel (0.0 = silence, 1.0 = maximum volume)
  final ValueNotifier<Map<String, double>> audioLevelsNotifier =
      ValueNotifier<Map<String, double>>({});

  /// Identifier of the currently loudest speaker
  final ValueNotifier<String?> activeSpeakerNotifier = ValueNotifier<String?>(
    null,
  );

  AudioLevelDetector({
    required WebRTCManager webRTCManager,
    this.pollInterval = const Duration(milliseconds: 300),
    this.levelStep = 0.05,
  }) : _webRTCManager = webRTCManager;

  /// Whether [start] was called and [stop] has not been (the timer may still be paused by [suspend]).
  bool get isRunning => _running;

  /// Starts polling audio levels from active WebRTC PeerConnection stats.
  void start() {
    if (_isDisposed) return;
    _running = true;
    if (_suspended) return;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(pollInterval, (_) => pollStats());
  }

  /// Pauses polling without forgetting that it was started (call [resume] to continue). Used while the app is in the
  /// background, where nobody can see a speaking indicator.
  void suspend() {
    _suspended = true;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// Continues polling after [suspend] if [start] had been called.
  void resume() {
    if (!_suspended) return;
    _suspended = false;
    if (_running && !_isDisposed) start();
  }

  /// Manually polls audio stats for active audio tracks. Calls made while another poll is still running are ignored.
  Future<void> pollStats() async {
    if (_isDisposed || _polling) return;
    final pc = _webRTCManager.peerConnection;
    if (pc == null) return;

    _polling = true;
    try {
      final stats = await pc.getStats();
      final currentLevels = <String, double>{};
      String? loudestSpeakerId;
      double maxLevel = 0.05; // Minimum speech activity threshold

      for (final report in stats) {
        if (report.values.containsKey('audioLevel')) {
          final level =
              (report.values['audioLevel'] as num?)?.toDouble() ?? 0.0;
          final trackId =
              report.values['trackIdentifier'] as String? ?? report.id;

          currentLevels[trackId] = _quantize(level);

          if (level > maxLevel) {
            maxLevel = level;
            loudestSpeakerId = trackId;
          }
        }
      }

      if (!_isDisposed) {
        if (!mapEquals(audioLevelsNotifier.value, currentLevels)) {
          audioLevelsNotifier.value = currentLevels;
        }
        activeSpeakerNotifier.value = loudestSpeakerId;
      }
    } catch (_) {
      // Ignored during connection handshakes or renegotiations
    } finally {
      _polling = false;
    }
  }

  double _quantize(double level) {
    if (levelStep <= 0) return level;
    final q = (level / levelStep).round() * levelStep;
    return q.clamp(0.0, 1.0).toDouble();
  }

  /// Stops audio polling.
  void stop() {
    _running = false;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  /// Cleans up internal timers and notifiers.
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    stop();
    audioLevelsNotifier.dispose();
    activeSpeakerNotifier.dispose();
  }
}
