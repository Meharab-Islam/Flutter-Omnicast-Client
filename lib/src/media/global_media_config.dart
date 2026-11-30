import 'video_parameters.dart';

/// Centralized global configuration for all media capture, quality presets, simulcast,
/// Dynacast, and adaptive streaming across the OmniCast SDK.
class GlobalMediaConfig {
  /// Default video capture and encoding resolution/framerate parameters.
  /// Defaults to [VideoParameters.presetSmooth480p] (640x480 @ 24fps) for stable, glitch-free Android & iOS streaming.
  final VideoParameters defaultResolution;

  /// Whether multi-layer simulcast ('f', 'h', 'q') is enabled by default for publishers.
  final bool enableSimulcast;

  /// Whether smart publisher layer muting (Dynacast) is active.
  final bool enableDynacast;

  /// Whether viewers dynamically adjust subscribed layer based on viewport size.
  final bool enableAdaptiveStreaming;

  /// Whether camera automatically pauses when app enters background state to save battery.
  final bool autoPauseOnBackground;

  /// Video codec offered first when publishing: `'VP8'` (default) or `'H264'`.
  ///
  /// H264 uses the phone's hardware encoder, which runs much cooler and uses far less battery than VP8's software
  /// encoder. VP8 copes best with heavy packet loss. Try `'H264'` on your target devices if publishers report heat;
  /// a codec the device or server lacks silently falls back to the others.
  final String preferredVideoCodec;

  const GlobalMediaConfig({
    this.defaultResolution = VideoParameters.presetSmooth480p,
    this.enableSimulcast = false,
    this.enableDynacast = true,
    this.enableAdaptiveStreaming = true,
    this.autoPauseOnBackground = true,
    this.preferredVideoCodec = 'VP8',
  });
}
