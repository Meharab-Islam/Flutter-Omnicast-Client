import 'video_parameters.dart';

/// Centralized global configuration for all media capture, quality presets, simulcast,
/// Dynacast, and adaptive streaming across the OmniCast SDK.
class GlobalMediaConfig {
  /// Default video capture and encoding resolution/framerate parameters.
  /// Defaults to [VideoParameters.presetSmooth480p] (640x480 @ 24fps) for stable, glitch-free Android & iOS streaming.
  final VideoParameters defaultResolution;

  /// Capture and encoding parameters used when a viewer goes on stage as a co-host.
  ///
  /// Every viewer receives one full video stream per person on stage, so with several people up the viewers' downlink
  /// (and every phone's decoder) is the first thing to run out. A smaller co-host stream (default 360p, 600 kbps)
  /// keeps a full stage watchable on a mobile connection; the host keeps [defaultResolution]. Set it to
  /// [defaultResolution] to give co-hosts the same quality as the host.
  final VideoParameters coHostResolution;

  /// Whether multi-layer simulcast ('f', 'h', 'q') is enabled by default for publishers.
  final bool enableSimulcast;

  /// Whether a viewer that goes on stage publishes two simulcast layers (`q` quarter-size and `h` full co-host size).
  ///
  /// libwebrtc can only declare send encodings when a transceiver is created, so this adds a NEW send-only video
  /// m-line instead of reusing the receive-only one the viewer joined with (which keeps carrying the host's video).
  /// The SFU then lets every viewer choose a layer per co-host tile (`request_layer` with `target_user`, sent by the
  /// video tiles when adaptive streaming is on) and, with `STREAM_ALLOCATOR=on`, lowers tiles on a weak downlink.
  /// Costs the co-host roughly 120 kbps extra uplink. Off by default: it changes the negotiation of the stage upgrade,
  /// so switch it on, test it on devices, then keep it.
  final bool coHostSimulcast;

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
    this.coHostResolution = VideoParameters.presetVGA360p,
    this.enableSimulcast = false,
    this.coHostSimulcast = false,
    this.enableDynacast = true,
    this.enableAdaptiveStreaming = true,
    this.autoPauseOnBackground = true,
    this.preferredVideoCodec = 'VP8',
  });
}
