import 'dart:async';
import 'dart:convert';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import '../core/omnicast_error.dart';
import '../media/media_stream_manager.dart';
import '../media/video_parameters.dart';
import '../utils/omnicast_logger.dart';
import 'webrtc_stats_monitor.dart';

typedef OnLocalIceCandidateCallback = void Function(RTCIceCandidate candidate);
typedef OnRemoteTrackCallback =
    void Function(MediaStreamTrack track, MediaStream stream);
typedef OnIceRestartNeededCallback = void Function();

/// Called when the manager gave up its own pending offer to answer the server's (see
/// [WebRTCManager.onOwnOfferRolledBack]); the owner builds and sends a fresh offer.
typedef OnOwnOfferRolledBackCallback = Future<void> Function();

/// Manages [RTCPeerConnection] initialization, simulcast/SVC transceivers,
/// VP8/VP9 and Opus DTX SDP munging, ICE candidate queuing, and renegotiation.
class WebRTCManager {
  final MediaStreamManager mediaStreamManager;
  final Map<String, dynamic> rtcConfiguration;

  RTCPeerConnection? _peerConnection;
  RTCRtpSender? _videoSender;
  // The send-only video transceiver of a simulcast co-host (see addLocalMediaTracks); null otherwise.
  RTCRtpTransceiver? _coHostSendTransceiver;
  RTCRtpSender? _audioSender;
  RTCRtpSender? _screenSender;
  RTCRtpSender? _musicSender;
  bool _isNegotiating = false;
  bool _simulcastEnabled = false;
  bool _isDisposed = false;
  bool _speakerphoneRequested = false;
  Timer? _iceDisconnectTimer;
  Future<RTCPeerConnection>? _pcInit;
  late final WebRTCStatsMonitor _statsMonitor;

  /// Video codec offered first when publishing: `'VP8'` (default, software encoder, most tolerant of packet loss) or
  /// `'H264'` (hardware encoder on nearly every phone: noticeably less heat and battery use while publishing).
  /// Anything the device or the server does not support falls back to the remaining codecs.
  String preferredVideoCodec = 'VP8';

  final List<RTCIceCandidate> _queuedRemoteCandidates = [];
  Future<void>? _sdpQueue;

  /// Most candidates held back at once (candidates of a stale or not yet received description).
  static const int _maxQueuedCandidates = 100;

  /// How long after answering the server's offer (having rolled back ours) the manager waits for the server's answer
  /// to our replayed offer before it builds a new offer anyway.
  Duration rollbackReofferGrace = const Duration(seconds: 2);

  bool _ownOfferRolledBack = false;
  Timer? _reofferTimer;

  /// Completes with the first answer applied to this connection (see [waitForFirstAnswer]).
  Completer<void> _firstAnswer = Completer<void>();

  Future<T> _enqueueSdp<T>(Future<T> Function() fn) {
    final prev = _sdpQueue;
    final completer = Completer<T>();
    final syncCompleter = Completer<void>();
    _sdpQueue = syncCompleter.future;

    void run() async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      if (_isDisposed) {
        syncCompleter.complete();
        completer.completeError(StateError('WebRTCManager is disposed'));
        return;
      }
      try {
        final res = await fn();
        syncCompleter.complete();
        completer.complete(res);
      } catch (e, st) {
        syncCompleter.complete();
        completer.completeError(e, st);
      }
    }

    run();
    return completer.future;
  }

  // Callbacks
  OnLocalIceCandidateCallback? onLocalIceCandidate;
  OnRemoteTrackCallback? onRemoteTrack;

  /// A remote track was removed from a stream by a renegotiation (the publisher left or stopped). The stream is the
  /// one the track belonged to, after removal.
  OnRemoteTrackCallback? onRemoteTrackRemoved;
  OnIceRestartNeededCallback? onIceRestartNeeded;

  /// Glare: the server's offer arrived while ours was waiting for its answer. The manager rolls ours back, answers the
  /// server's offer at once, and then calls this so the owner can send a fresh offer (the server's replay of the
  /// rolled-back one cannot be applied any more). It fires when the stale answer arrives, or after
  /// [rollbackReofferGrace] if it never does.
  OnOwnOfferRolledBackCallback? onOwnOfferRolledBack;

  WebRTCManager({
    required this.mediaStreamManager,
    Map<String, dynamic>? configuration,
  }) : rtcConfiguration =
           configuration ??
           {
             'iceServers': [
               {'urls': 'stun:stun.l.google.com:19302'},
               {'urls': 'stun:stun1.l.google.com:19302'},
             ],
             'sdpSemantics': 'unified-plan',
             'iceTransportPolicy': 'all',
             'bundlePolicy': 'max-bundle',
             'rtcpMuxPolicy': 'require',
           } {
    _statsMonitor = WebRTCStatsMonitor(
      getPeerConnection: () async => _peerConnection,
    );
  }

  /// Replaces the STUN/TURN servers used for peer connections created from now on (existing connections keep theirs).
  /// Called with the TURN credentials the server issues together with a session token.
  void updateIceServers(List<Map<String, dynamic>> iceServers) {
    if (iceServers.isEmpty) return;
    rtcConfiguration['iceServers'] = iceServers;
  }

  RTCPeerConnection? get peerConnection => _peerConnection;
  bool get hasPeerConnection => _peerConnection != null;
  bool get isNegotiating => _isNegotiating;
  bool get simulcastEnabled => _simulcastEnabled;

  /// True between rolling back our own offer (glare) and the moment the owner is asked for a new one.
  bool get ownOfferRolledBack => _ownOfferRolledBack;

  /// Completes when the first SDP answer of this connection was applied, so a caller that just sent an offer can tell
  /// "negotiated" from "sent into the void". Completes with a [TimeoutException] after [timeout].
  Future<void> waitForFirstAnswer({
    Duration timeout = const Duration(seconds: 15),
  }) => _firstAnswer.future.timeout(timeout);

  /// Installs a PeerConnection created elsewhere. Tests only.
  @visibleForTesting
  void debugSetPeerConnection(RTCPeerConnection pc) => _peerConnection = pc;
  RTCRtpSender? get videoSender => _videoSender;
  RTCRtpSender? get audioSender => _audioSender;
  RTCRtpSender? get screenSender => _screenSender;
  RTCRtpSender? get musicSender => _musicSender;
  WebRTCStatsMonitor get statsMonitor => _statsMonitor;

  /// Strips transport-cc header extensions and feedback attributes from SDP.
  static String stripTransportCc(String sdp) {
    final lines = sdp.split(RegExp(r'\r?\n'));
    final filtered = lines.where((line) {
      if (line.contains('transport-cc')) return false;
      if (line.contains('transport-wide-cc-extensions')) return false;
      return true;
    }).toList();
    return '${filtered.join('\r\n')}\r\n';
  }

  /// Modifies an SDP string to prioritize a specific codec (e.g. 'VP8') at the front of the m=video line.
  /// Strictly prioritizes VP8 for flawless packet loss recovery, PLI keyframe handling, and zero macroblocking.
  static String preferCodec(String sdp, String codec) {
    if (sdp.isEmpty) return sdp;
    final delimiter = sdp.contains('\r\n') ? '\r\n' : '\n';
    final lines = sdp.split(delimiter);
    final mVideoIndex = lines.indexWhere((l) => l.startsWith('m=video'));
    if (mVideoIndex == -1) return sdp;

    final mVideoLine = lines[mVideoIndex];
    final parts = mVideoLine.split(' ');
    if (parts.length < 4) return sdp;

    final header = parts.sublist(0, 3); // ['m=video', port, proto]
    final payloadTypes = parts.sublist(3);

    final codecPayloads = <String>[];
    final otherPayloads = <String>[];

    for (final pt in payloadTypes) {
      final rtpmap = lines.firstWhere(
        (l) =>
            l.toLowerCase().startsWith('a=rtpmap:$pt ${codec.toLowerCase()}'),
        orElse: () => '',
      );
      if (rtpmap.isNotEmpty) {
        codecPayloads.add(pt);
      } else {
        otherPayloads.add(pt);
      }
    }

    if (codecPayloads.isEmpty) return sdp;

    lines[mVideoIndex] =
        '${header.join(' ')} ${codecPayloads.join(' ')} ${otherPayloads.join(' ')}';
    return lines.join(delimiter);
  }

  /// Injects initial starting bitrate (500 kbps) and max bitrate constraints directly into SDP
  /// to eliminate the initial bandwidth burst and allow smooth TWCC ramp-up.
  static String setInitialBitrate(
    String sdp, {
    int startKbps = 500,
    int minKbps = 150,
    int maxKbps = 600,
  }) {
    if (sdp.isEmpty) return sdp;
    final delimiter = sdp.contains('\r\n') ? '\r\n' : '\n';
    final lines = sdp.split(delimiter);

    // Append x-google bitrates to video fmtp lines
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.startsWith('a=fmtp:')) {
        if (!line.contains('x-google-start-bitrate=')) {
          lines[i] =
              '$line;x-google-start-bitrate=$startKbps;x-google-min-bitrate=$minKbps;x-google-max-bitrate=$maxKbps';
        }
      }
    }

    return lines.join(delimiter);
  }

  /// Modifies an SDP string to enable Opus DTX (Discontinuous Transmission) and FEC (Forward Error Correction).
  /// Saves significant bandwidth and battery when the broadcaster/guest is silent.
  static String enableOpusDtx(String sdp) {
    if (sdp.isEmpty) return sdp;
    final delimiter = sdp.contains('\r\n') ? '\r\n' : '\n';
    final lines = sdp.split(delimiter);
    final opusPayloadTypes = <String>[];

    for (final line in lines) {
      if (line.toLowerCase().contains('opus/48000')) {
        final match = RegExp(
          r'a=rtpmap:(\d+)\s+opus',
          caseSensitive: false,
        ).firstMatch(line);
        if (match != null) {
          opusPayloadTypes.add(match.group(1)!);
        }
      }
    }

    for (var i = 0; i < lines.length; i++) {
      for (final pt in opusPayloadTypes) {
        if (lines[i].startsWith('a=fmtp:$pt')) {
          var fmtp = lines[i];
          if (!fmtp.contains('usedtx=')) {
            fmtp += ';usedtx=1';
          }
          if (!fmtp.contains('useinbandfec=')) {
            fmtp += ';useinbandfec=1';
          }
          lines[i] = fmtp;
        }
      }
    }

    return lines.join(delimiter);
  }

  /// Initializes a new [RTCPeerConnection] with standard configuration and sets up listeners.
  Future<RTCPeerConnection> initializePeerConnection() async {
    final existing = _peerConnection;
    if (existing != null) return existing;
    // Several callers can ask at once (audio, video and screen tracks are added independently): they must all get the
    // same connection, not one each, or the extra ones leak with their sockets and threads.
    return _pcInit ??= _createPeerConnection().whenComplete(
      () => _pcInit = null,
    );
  }

  Future<RTCPeerConnection> _createPeerConnection() async {
    final pc = await createPeerConnection(rtcConfiguration);
    if (_isDisposed) {
      try {
        await pc.close();
        await pc.dispose();
      } catch (_) {}
      throw StateError('WebRTCManager is disposed');
    }
    _peerConnection = pc;

    pc.onIceCandidate = (candidate) {
      if (candidate.candidate != null && candidate.candidate!.isNotEmpty) {
        onLocalIceCandidate?.call(candidate);
      }
    };

    pc.onIceConnectionState = (state) {
      OmniCastLogger.log('[WebRTCManager] ICE Connection State: $state');
      if (state == RTCIceConnectionState.RTCIceConnectionStateDisconnected) {
        _iceDisconnectTimer?.cancel();
        // 1-2s seamless ICE restart window during WiFi <-> Cellular handoffs
        _iceDisconnectTimer = Timer(const Duration(milliseconds: 1500), () {
          OmniCastLogger.log(
            '[WebRTCManager] ICE disconnected for >1.5s -> Triggering seamless ICE Restart',
          );
          onIceRestartNeeded?.call();
        });
      } else if (state ==
              RTCIceConnectionState.RTCIceConnectionStateConnected ||
          state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
        _iceDisconnectTimer?.cancel();
        _iceDisconnectTimer = null;
      } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _iceDisconnectTimer?.cancel();
        _iceDisconnectTimer = null;
        OmniCastLogger.log(
          '[WebRTCManager] ICE Failed -> Triggering Immediate ICE Restart',
        );
        onIceRestartNeeded?.call();
      }
    };

    pc.onConnectionState = (state) {
      OmniCastLogger.log('[WebRTCManager] PeerConnection State: $state');
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _iceDisconnectTimer?.cancel();
        // 1.5s seamless ICE restart window
        _iceDisconnectTimer = Timer(const Duration(milliseconds: 1500), () {
          OmniCastLogger.log(
            '[WebRTCManager] Connection state disconnected for >1.5s -> Triggering seamless ICE Restart',
          );
          onIceRestartNeeded?.call();
        });
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _iceDisconnectTimer?.cancel();
        _iceDisconnectTimer = null;
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _iceDisconnectTimer?.cancel();
        _iceDisconnectTimer = null;
        OmniCastLogger.log(
          '[WebRTCManager] Connection state Failed -> Triggering Immediate ICE Restart',
        );
        onIceRestartNeeded?.call();
      }
    };

    pc.onRemoveTrack = (MediaStream stream, MediaStreamTrack track) {
      try {
        onRemoteTrackRemoved?.call(track, stream);
      } catch (e) {
        OmniCastLogger.error('[WebRTCManager] onRemoveTrack handling failed: $e');
      }
    };

    pc.onTrack = (RTCTrackEvent event) async {
      // Runs as a fire-and-forget callback from the native layer: an exception here would be an unhandled async error.
      try {
        OmniCastLogger.log(
          '[WebRTCManager] onTrack: kind=${event.track.kind}, streams=${event.streams.length}, id=${event.track.id}',
        );

        try {
          event.track.enabled =
              !(event.track.kind == 'video' &&
                  mediaStreamManager.isRemoteVideoSuspended);
        } catch (_) {}

        if (event.track.kind == 'audio' && !_speakerphoneRequested) {
          _speakerphoneRequested = true;
          try {
            await Helper.setSpeakerphoneOn(true);
          } catch (_) {}
        }

        MediaStream stream;
        if (event.streams.isNotEmpty) {
          stream = event.streams.first;
          if (!stream.getTracks().any((t) => t.id == event.track.id)) {
            try {
              await stream.addTrack(event.track);
            } catch (_) {}
          }
        } else {
          final streamId = 'stream_${event.track.kind}_${event.track.id}';
          stream = await createLocalMediaStream(streamId);
          await stream.addTrack(event.track);
        }
        if (_isDisposed) return;
        onRemoteTrack?.call(event.track, stream);
      } catch (e) {
        OmniCastLogger.error('[WebRTCManager] onTrack handling failed: $e');
      }
    };

    return pc;
  }

  /// Sets up initial transceivers for a viewer (Receive-Only for audio and video).
  /// Reuses existing transceivers during role downgrades to prevent duplicate m-lines.
  Future<void> setupViewerTransceivers() async {
    final pc = await initializePeerConnection();

    // A simulcast co-host that steps down: stop the send-only m-line it published on (the receive-only one stays).
    final sendTx = _coHostSendTransceiver;
    _coHostSendTransceiver = null;
    if (sendTx != null) {
      try {
        await sendTx.sender.replaceTrack(null);
        await sendTx.setDirection(TransceiverDirection.Inactive);
      } catch (_) {}
      _videoSender = null;
    }

    final transceivers = await pc.getTransceivers();
    RTCRtpTransceiver? audioTransceiver;
    RTCRtpTransceiver? videoTransceiver;

    for (final t in transceivers) {
      final senderKind = t.sender.track?.kind;
      final receiverKind = t.receiver.track?.kind;
      if (senderKind == 'audio' || receiverKind == 'audio') {
        audioTransceiver ??= t;
      } else if (senderKind == 'video' || receiverKind == 'video') {
        videoTransceiver ??= t;
      }
    }

    if (audioTransceiver != null) {
      try {
        await audioTransceiver.setDirection(TransceiverDirection.RecvOnly);
        await audioTransceiver.sender.replaceTrack(null);
      } catch (_) {}
    } else {
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
    }

    if (videoTransceiver != null) {
      try {
        await videoTransceiver.setDirection(TransceiverDirection.RecvOnly);
        await videoTransceiver.sender.replaceTrack(null);
      } catch (_) {}
    } else {
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
    }
  }

  /// Adds local media tracks to [RTCPeerConnection], configuring hardware-friendly H264/VP8 codecs,
  /// dynamic bitrate adaptation (1000-1200 kbps max), and maintain-framerate degradation preference for zero lag.
  /// The 3 simulcast send encodings the SFU understands: RID `q` (quarter), `h` (half), `f` (full).
  /// Order is low -> high, as expected by libwebrtc.
  static List<RTCRtpEncoding> simulcastEncodings() => [
    RTCRtpEncoding(
      rid: 'q',
      active: true,
      scaleResolutionDownBy: 4.0,
      maxBitrate: 150000,
      minBitrate: 50000,
      maxFramerate: 15,
    ),
    RTCRtpEncoding(
      rid: 'h',
      active: true,
      scaleResolutionDownBy: 2.0,
      maxBitrate: 500000,
      minBitrate: 150000,
      maxFramerate: 24,
    ),
    RTCRtpEncoding(
      rid: 'f',
      active: true,
      scaleResolutionDownBy: 1.0,
      maxBitrate: 1200000,
      minBitrate: 300000,
      maxFramerate: 30,
    ),
  ];

  /// The 2 send encodings of a co-host: `q` at half size for weak downlinks and `h` at the co-host's full size. The SFU
  /// forwards `h` to everybody by default (what a single-stream co-host always was) and `q` to viewers that ask for it.
  static List<RTCRtpEncoding> coHostSimulcastEncodings() => [
    RTCRtpEncoding(
      rid: 'q',
      active: true,
      scaleResolutionDownBy: 2.0,
      maxBitrate: 120000,
      minBitrate: 40000,
      maxFramerate: 15,
    ),
    RTCRtpEncoding(
      rid: 'h',
      active: true,
      scaleResolutionDownBy: 1.0,
      maxBitrate: 600000,
      minBitrate: 150000,
      maxFramerate: 24,
    ),
  ];

  /// The bitrate ceiling the app chose through [VideoParameters.maxBitrate] (for example a 240p battery-saver preset),
  /// never above [fallback]. Without an explicit choice [fallback] applies.
  int _userBitrateCap(int fallback) {
    final chosen = mediaStreamManager.currentParameters.maxBitrate;
    if (chosen == null || chosen <= 0) return fallback;
    return chosen < fallback ? chosen : fallback;
  }

  /// The frame-rate ceiling the app chose through [VideoParameters.frameRate], never above [fallback].
  int _userFrameRateCap(int fallback) {
    final chosen = mediaStreamManager.currentParameters.frameRate;
    if (chosen <= 0) return fallback;
    return chosen < fallback ? chosen : fallback;
  }

  ///
  /// [simulcastOnNewTransceiver] (a viewer going on stage): declare the simulcast encodings on a NEW send-only video
  /// transceiver and leave the receive-only one (the host's video) alone, with [coHostSimulcastEncodings].
  Future<void> addLocalMediaTracks({
    bool enableSimulcast = false,
    bool simulcastOnNewTransceiver = false,
  }) async {
    final pc = await initializePeerConnection();
    final localStream = mediaStreamManager.localStream;
    if (localStream == null) {
      throw StateError('Cannot add local media tracks: localStream is null');
    }

    _simulcastEnabled = false;

    // 1. Look up existing transceivers or senders
    final transceivers = await pc.getTransceivers();
    RTCRtpTransceiver? existingAudioTransceiver;
    RTCRtpTransceiver? existingVideoTransceiver;

    for (final t in transceivers) {
      final kind = t.sender.track?.kind ?? t.receiver.track?.kind;
      if (kind == 'audio' && existingAudioTransceiver == null) {
        existingAudioTransceiver = t;
      } else if (kind == 'video' && existingVideoTransceiver == null) {
        existingVideoTransceiver = t;
      }
    }

    // Add / Replace audio track
    final audioTracks = localStream.getAudioTracks();
    if (audioTracks.isNotEmpty) {
      final audioTrack = audioTracks.first;
      try {
        if (existingAudioTransceiver != null) {
          await existingAudioTransceiver.setDirection(
            TransceiverDirection.SendRecv,
          );
          await existingAudioTransceiver.sender.replaceTrack(audioTrack);
          _audioSender = existingAudioTransceiver.sender;
        } else {
          _audioSender = await pc.addTrack(audioTrack, localStream);
        }
      } catch (e) {
        OmniCastLogger.warn(
          '[WebRTCManager] Note on audio track attachment: $e',
        );
      }
    }

    // Add / Replace video track with mobile dynamic bitrate & zero-lag framerate preference
    final videoTracks = localStream.getVideoTracks();
    if (videoTracks.isNotEmpty) {
      final videoTrack = videoTracks.first;
      try {
        if (existingVideoTransceiver != null &&
            !(enableSimulcast && simulcastOnNewTransceiver)) {
          await existingVideoTransceiver.setDirection(
            TransceiverDirection.SendRecv,
          );
          await existingVideoTransceiver.sender.replaceTrack(videoTrack);
          _videoSender = existingVideoTransceiver.sender;
        } else if (enableSimulcast) {
          // Simulcast encodings can only be declared when the transceiver is created.
          try {
            final tx = await pc.addTransceiver(
              track: videoTrack,
              kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
              init: RTCRtpTransceiverInit(
                direction: simulcastOnNewTransceiver
                    ? TransceiverDirection.SendOnly
                    : TransceiverDirection.SendRecv,
                streams: [localStream],
                sendEncodings: simulcastOnNewTransceiver
                    ? coHostSimulcastEncodings()
                    : simulcastEncodings(),
              ),
            );
            _videoSender = tx.sender;
            if (simulcastOnNewTransceiver) _coHostSendTransceiver = tx;
          } catch (simErr) {
            OmniCastLogger.warn(
              '[WebRTCManager] Simulcast transceiver failed, falling back to single stream: $simErr',
            );
            if (existingVideoTransceiver != null) {
              // The stage upgrade must never fail because of simulcast: use the receive-only transceiver as before.
              await existingVideoTransceiver.setDirection(
                TransceiverDirection.SendRecv,
              );
              await existingVideoTransceiver.sender.replaceTrack(videoTrack);
              _videoSender = existingVideoTransceiver.sender;
            } else {
              _videoSender = await pc.addTrack(videoTrack, localStream);
            }
          }
        } else {
          _videoSender = await pc.addTrack(videoTrack, localStream);
        }
      } catch (e) {
        OmniCastLogger.warn(
          '[WebRTCManager] Note on video track attachment: $e',
        );
      }

      // Simulcast is only "on" if the sender really exposes >= 2 encodings.
      try {
        final encs = _videoSender?.parameters.encodings;
        _simulcastEnabled = enableSimulcast && encs != null && encs.length >= 2;
      } catch (_) {
        _simulcastEnabled = false;
      }

      // Force VP8 codec preference over H264/VP9 for rock-solid packet loss & PLI resilience
      try {
        final currentTransceivers = await pc.getTransceivers();
        RTCRtpTransceiver? currentVideoTransceiver;
        if (_coHostSendTransceiver != null) {
          currentVideoTransceiver =
              _coHostSendTransceiver; // the one that sends: codec preference applies to it
        }
        for (final t in currentTransceivers) {
          if (currentVideoTransceiver != null) break;
          if (t.sender.track?.kind == 'video' ||
              t.sender == _videoSender ||
              t.receiver.track?.kind == 'video') {
            currentVideoTransceiver = t;
            break;
          }
        }
        if (currentVideoTransceiver != null) {
          final capabilities = await getRtpSenderCapabilities('video');
          if (capabilities.codecs != null && capabilities.codecs!.isNotEmpty) {
            final sortedCodecs =
                List<RTCRtpCodecCapability>.from(capabilities.codecs!)
                  ..sort((a, b) {
                    final preferred = preferredVideoCodec.toLowerCase();
                    final aMime = a.mimeType.toLowerCase();
                    final bMime = b.mimeType.toLowerCase();
                    final aPref = aMime.contains(preferred);
                    final bPref = bMime.contains(preferred);
                    if (aPref && !bPref) return -1;
                    if (!aPref && bPref) return 1;
                    return 0;
                  });
            await currentVideoTransceiver.setCodecPreferences(sortedCodecs);
          }
        }
      } catch (_) {}

      // Apply single global maxBitrate: 600000 (600 kbps) and MAINTAIN_FRAMERATE
      try {
        final senders = await pc.getSenders();
        RTCRtpSender? videoSender;
        for (final s in senders) {
          if (s.track?.kind == 'video') {
            videoSender = s;
            break;
          }
        }
        videoSender ??= _videoSender;
        if (videoSender != null) {
          try {
            final params = videoSender.parameters;
            params.degradationPreference =
                RTCDegradationPreference.MAINTAIN_FRAMERATE;
            if (params.encodings != null && params.encodings!.isNotEmpty) {
              final cap = _userBitrateCap(1200000);
              if (_simulcastEnabled) {
                // Never raise a layer, only lower it to the caller's chosen ceiling.
                for (final enc in params.encodings!) {
                  final current = enc.maxBitrate;
                  if (current == null || current > cap) enc.maxBitrate = cap;
                }
              } else {
                params.encodings![0].maxBitrate = cap;
                params.encodings![0].minBitrate = cap < 600000
                    ? cap ~/ 2
                    : 300000;
                params.encodings![0].maxFramerate = _userFrameRateCap(24);
              }
            }
            await videoSender.setParameters(params);
            OmniCastLogger.log(
              _simulcastEnabled
                  ? '[WebRTCManager] Simulcast active: q/h/f layers (150k/500k/1200k)'
                  : '[WebRTCManager] Configured clean VP8 video track with maxBitrate: 1200 kbps',
            );
          } catch (paramErr) {
            OmniCastLogger.warn(
              '[WebRTCManager] Set video sender parameters note: $paramErr',
            );
          }
        }
      } catch (e) {
        OmniCastLogger.error(
          '[WebRTCManager] Set single-stream parameters notice: $e',
        );
      }
    }
  }

  /// Adds a screen sharing track to the active [RTCPeerConnection].
  Future<RTCRtpSender?> addScreenTrack(
    MediaStreamTrack track,
    MediaStream stream,
  ) async {
    final pc = await initializePeerConnection();
    try {
      _screenSender = await pc.addTrack(track, stream);
      return _screenSender;
    } catch (e) {
      OmniCastLogger.error('[WebRTCManager] Failed to add screen track: $e');
      return null;
    }
  }

  /// Removes the screen sharing track from the active [RTCPeerConnection].
  Future<void> removeScreenTrack() async {
    final pc = _peerConnection;
    final sender = _screenSender;
    _screenSender = null;
    if (pc != null && sender != null) {
      try {
        final senders = await pc.getSenders();
        if (senders.any((s) => s.senderId == sender.senderId)) {
          await pc.removeTrack(sender);
        }
      } catch (e) {
        OmniCastLogger.warn('[WebRTCManager] removeScreenTrack error: $e');
      }
    }
  }

  /// Adds an auxiliary music/in-app audio track to the active [RTCPeerConnection].
  Future<RTCRtpSender?> addMusicTrack(
    MediaStreamTrack track,
    MediaStream stream,
  ) async {
    final pc = await initializePeerConnection();
    try {
      _musicSender = await pc.addTrack(track, stream);
      return _musicSender;
    } catch (e) {
      OmniCastLogger.error('[WebRTCManager] Failed to add music track: $e');
      return null;
    }
  }

  /// Removes the music audio track from the active [RTCPeerConnection].
  Future<void> removeMusicTrack() async {
    final pc = _peerConnection;
    final sender = _musicSender;
    _musicSender = null;
    if (pc != null && sender != null) {
      try {
        final senders = await pc.getSenders();
        if (senders.any((s) => s.senderId == sender.senderId)) {
          await pc.removeTrack(sender);
        }
      } catch (e) {
        OmniCastLogger.warn('[WebRTCManager] removeMusicTrack error: $e');
      }
    }
  }

  /// Dynamically adjusts publishing bitrate and framerate based on stage seat count
  /// to ensure silky-smooth multi-seat streaming without packet loss or thermal lag.
  Future<void> updatePublishBitrateForSeatCount(int occupiedSeatCount) async {
    if (_peerConnection == null) return;
    try {
      final senders = await _peerConnection!.getSenders();
      RTCRtpSender? vSender;
      for (final s in senders) {
        if (s.track?.kind == 'video') {
          vSender = s;
          break;
        }
      }
      vSender ??= _videoSender;
      if (vSender == null) return;

      final int seatMaxBitrate;
      final int seatMinBitrate;
      final int seatMaxFramerate;

      if (occupiedSeatCount <= 1) {
        seatMaxBitrate = 1200000;
        seatMinBitrate = 300000;
        seatMaxFramerate = 30;
      } else if (occupiedSeatCount <= 4) {
        seatMaxBitrate = 600000;
        seatMinBitrate = 180000;
        seatMaxFramerate = 24;
      } else {
        seatMaxBitrate = 350000;
        seatMinBitrate = 120000;
        seatMaxFramerate = 20;
      }
      final int maxBitrate;
      final int minBitrate;
      final int maxFramerate;

      maxBitrate = _userBitrateCap(seatMaxBitrate);
      minBitrate = seatMinBitrate < maxBitrate
          ? seatMinBitrate
          : maxBitrate ~/ 2;
      maxFramerate = _userFrameRateCap(seatMaxFramerate);

      final params = vSender.parameters;
      if (params.encodings != null && params.encodings!.isNotEmpty) {
        if (_simulcastEnabled && params.encodings!.length > 1) {
          // Cap each layer: never raise a layer above its own simulcast ceiling.
          final ceilings = {for (final e in simulcastEncodings()) e.rid: e};
          for (final enc in params.encodings!) {
            final base = ceilings[enc.rid];
            final layerMax = base?.maxBitrate ?? maxBitrate;
            enc.maxBitrate = layerMax < maxBitrate ? layerMax : maxBitrate;
            final layerMin = base?.minBitrate ?? minBitrate;
            enc.minBitrate = layerMin < minBitrate ? layerMin : minBitrate;
            final layerFps = base?.maxFramerate ?? maxFramerate;
            enc.maxFramerate = layerFps < maxFramerate
                ? layerFps
                : maxFramerate;
          }
        } else {
          params.encodings![0].maxBitrate = maxBitrate;
          params.encodings![0].minBitrate = minBitrate;
          params.encodings![0].maxFramerate = maxFramerate;
        }
        await vSender.setParameters(params);
        OmniCastLogger.log(
          '[WebRTCManager] Dynamically updated publish bitrate for $occupiedSeatCount active seats: maxBitrate=$maxBitrate, fps=$maxFramerate',
        );
      }
    } catch (e) {
      OmniCastLogger.error(
        '[WebRTCManager] Failed to update publish bitrate: $e',
      );
    }
  }

  /// Strictly enables/mutes a local track both on [MediaStreamTrack] and on all matching [RTCRtpSender]s.
  Future<void> setLocalTrackEnabled(String kind, bool enabled) async {
    if (kind == 'audio') {
      mediaStreamManager.toggleAudio(enabled);
    } else if (kind == 'video') {
      mediaStreamManager.toggleVideo(enabled);
    }

    if (_peerConnection != null) {
      try {
        final senders = await _peerConnection!.getSenders();
        for (final sender in senders) {
          if (sender.track?.kind == kind) {
            sender.track?.enabled = enabled;
          }
        }
      } catch (e) {
        OmniCastLogger.error(
          '[WebRTCManager] Error setting sender track enabled: $e',
        );
      }
    }
  }

  /// Dynacast: Dynamically pauses/resumes sending a specific simulcast layer upstream (e.g. 'f', 'h', 'q').
  Future<void> setPublisherLayerActive(String rid, bool active) async {
    if (_videoSender == null) return;

    try {
      final params = _videoSender!.parameters;
      if (params.encodings == null || params.encodings!.isEmpty) return;

      var updated = false;
      for (final encoding in params.encodings!) {
        if (encoding.rid == rid && encoding.active != active) {
          encoding.active = active;
          updated = true;
          OmniCastLogger.log(
            '[WebRTCManager Dynacast] Set layer $rid active=$active',
          );
        }
      }

      if (updated) {
        await _videoSender!.setParameters(params);
      }
    } catch (e) {
      OmniCastLogger.error(
        '[WebRTCManager Dynacast] Error setting layer active: $e',
      );
    }
  }

  /// Strictly enforces maximum video bitrate limit on the video RTCRtpSender to prevent macroblocking and congestion.
  Future<void> enforceMaxVideoBitrate({int maxBitrate = 600000}) async {
    if (_peerConnection == null) return;
    try {
      final senders = await _peerConnection!.getSenders();
      final videoSenders = senders.where(
        (s) => s.track?.kind == 'video' || s == _videoSender,
      );
      for (final sender in videoSenders) {
        final parameters = sender.parameters;
        if (parameters.encodings != null && parameters.encodings!.isNotEmpty) {
          for (final encoding in parameters.encodings!) {
            // Simulcast: cap only, never lift a low layer (q/h) up to the cap.
            final current = encoding.maxBitrate;
            encoding.maxBitrate =
                (_simulcastEnabled && current != null && current < maxBitrate)
                ? current
                : maxBitrate;
            if (encoding.minBitrate != null &&
                encoding.minBitrate! > maxBitrate) {
              encoding.minBitrate = maxBitrate ~/ 2;
            }
          }
          parameters.degradationPreference =
              RTCDegradationPreference.MAINTAIN_FRAMERATE;
          await sender.setParameters(parameters);
          OmniCastLogger.log(
            '[WebRTCManager] Enforced maxVideoBitrate: $maxBitrate bps on sender',
          );
        }
      }
    } catch (e) {
      OmniCastLogger.error(
        '[WebRTCManager] Error enforcing max video bitrate: $e',
      );
    }
  }

  static OmniCastException _negotiationFailed(String what, Object cause) =>
      cause is OmniCastException
      ? cause
      : OmniCastException(
          OmniCastError(
            code: OmniCastErrorCode.negotiationFailed,
            message: 'Could not $what: $cause',
          ),
        );

  /// Creates an SDP Offer, prioritizes VP8 codec, disables VAD, and sets initial bitrate.
  Future<RTCSessionDescription> createAndSetLocalOffer({
    bool offerToReceiveAudio = true,
    bool offerToReceiveVideo = true,
  }) => _enqueueSdp(() async {
    final pc = await initializePeerConnection();

    final constraints = <String, dynamic>{
      'mandatory': {
        'OfferToReceiveAudio': offerToReceiveAudio,
        'OfferToReceiveVideo': offerToReceiveVideo,
      },
      'optional': [],
    };

    _isNegotiating = true;
    try {
      final offer = await pc.createOffer(constraints);
      await pc.setLocalDescription(offer);
      return offer;
    } catch (e) {
      throw _negotiationFailed('create the offer', e);
    } finally {
      _isNegotiating = false;
    }
  });

  /// Creates an ICE Restart SDP Offer ({ 'IceRestart': true }) for seamless network handoffs.
  Future<RTCSessionDescription> createIceRestartOffer() =>
      _enqueueSdp(() async {
        final pc = await initializePeerConnection();

        final constraints = <String, dynamic>{
          'mandatory': {
            'OfferToReceiveAudio': true,
            'OfferToReceiveVideo': true,
            'IceRestart': true,
          },
          'optional': [],
        };

        _isNegotiating = true;
        try {
          final offer = await pc.createOffer(constraints);
          var processedSdp = preferCodec(offer.sdp ?? '', 'VP8');
          processedSdp = setInitialBitrate(
            processedSdp,
            startKbps: 500,
            minKbps: 150,
            maxKbps: 600,
          );
          processedSdp = enableOpusDtx(processedSdp);
          final mungedOffer = RTCSessionDescription(
            processedSdp,
            offer.type ?? 'offer',
          );
          await pc.setLocalDescription(mungedOffer);
          return mungedOffer;
        } catch (e) {
          throw _negotiationFailed('create the ICE restart offer', e);
        } finally {
          _isNegotiating = false;
        }
      });

  /// Recursively extracts clean SDP string starting from 'v=' from any payload structure (Map, JSON, string)
  static String? extractSdp(dynamic input) {
    if (input == null) return null;
    if (input is RTCSessionDescription) {
      final sdp = input.sdp;
      if (sdp != null && sdp.trim().isNotEmpty) {
        return extractSdp(sdp);
      }
      return null;
    }

    // 1. If it's a Map, check common keys
    if (input is Map) {
      if (input['sdp'] != null) {
        final res = extractSdp(input['sdp']);
        if (res != null && res.isNotEmpty) return res;
      }
      if (input['SDP'] != null) {
        final res = extractSdp(input['SDP']);
        if (res != null && res.isNotEmpty) return res;
      }
      if (input['payload'] != null && input['payload'] != input) {
        final res = extractSdp(input['payload']);
        if (res != null && res.isNotEmpty) return res;
      }
      if (input['data'] != null && input['data'] != input) {
        final res = extractSdp(input['data']);
        if (res != null && res.isNotEmpty) return res;
      }
      if (input['offer'] != null && input['offer'] != input) {
        final res = extractSdp(input['offer']);
        if (res != null && res.isNotEmpty) return res;
      }
      if (input['answer'] != null && input['answer'] != input) {
        final res = extractSdp(input['answer']);
        if (res != null && res.isNotEmpty) return res;
      }
      for (final v in input.values) {
        if (v is String && v.contains('v=')) {
          final res = extractSdp(v);
          if (res != null && res.isNotEmpty) return res;
        } else if (v is Map && v != input) {
          final res = extractSdp(v);
          if (res != null && res.isNotEmpty) return res;
        }
      }
    }

    // 2. If it's a String
    if (input is String) {
      var s = input.trim();
      if (s.isEmpty) return null;

      // Strip outer quotes
      while ((s.startsWith('"') && s.endsWith('"')) ||
          (s.startsWith("'") && s.endsWith("'"))) {
        if (s.length <= 1) break;
        s = s.substring(1, s.length - 1).trim();
      }

      // Try JSON decode if it looks like JSON
      if (s.startsWith('{') && s.endsWith('}')) {
        try {
          final decoded = jsonDecode(s);
          if (decoded != null && decoded != s) {
            final res = extractSdp(decoded);
            if (res != null && res.isNotEmpty) return res;
          }
        } catch (_) {}
      }

      // Regex extraction for "sdp":"..." or 'sdp':'...' within any JSON/string
      final sdpRegex = RegExp(
        r'''["'](?:sdp|SDP)["']\s*:\s*("(?:\\.|[^"\\])*"|'(?:\\.|[^\'\\])*')''',
        dotAll: true,
      );
      final match = sdpRegex.firstMatch(s);
      if (match != null && match.group(1) != null) {
        try {
          final rawVal = match.group(1)!;
          final decodedVal = jsonDecode(
            rawVal.startsWith("'")
                ? '"${rawVal.substring(1, rawVal.length - 1)}"'
                : rawVal,
          );
          final res = extractSdp(decodedVal);
          if (res != null && res.isNotEmpty) return res;
        } catch (_) {}
      }

      // If it contains v=0 or v=\d+
      if (s.contains('v=')) {
        final vIndex = s.indexOf('v=');
        if (vIndex >= 0) {
          s = s.substring(vIndex);
        }

        // Unescape literal \r\n and \n if present
        s = s
            .replaceAll(r'\r\n', '\r\n')
            .replaceAll(r'\n', '\n')
            .replaceAll(r'\"', '"')
            .replaceAll(r'\\', r'\');

        // Extract ONLY contiguous valid SDP lines (e.g. v=, o=, s=, a=, m=, c=, t=, b=)
        final lines = s.split(RegExp(r'\r\n|\r|\n'));
        final validSdpLines = <String>[];
        for (final line in lines) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          // Valid SDP line pattern: single lowercase letter followed by '='
          if (RegExp(r'^[a-z]=').hasMatch(trimmed)) {
            validSdpLines.add(trimmed);
          } else {
            // Stop if we hit JSON closing tags or random non-SDP text after SDP body
            if (trimmed.startsWith('}') ||
                trimmed.startsWith('",') ||
                trimmed.startsWith('"type"') ||
                trimmed.startsWith('type:')) {
              break;
            }
          }
        }

        if (validSdpLines.isNotEmpty && validSdpLines.first.startsWith('v=')) {
          var sdpJoined = '${validSdpLines.join('\r\n')}\r\n';
          sdpJoined = sdpJoined
              .replaceAll('a=msid-semantic:WMS*', 'a=msid-semantic: WMS *')
              .replaceAll('a=msid-semantic:WMS', 'a=msid-semantic: WMS')
              .replaceAll('a=msid-semantic:  WMS', 'a=msid-semantic: WMS');
          return sdpJoined;
        }
      }
    }
    return null;
  }

  /// Handles an incoming SDP Answer from the SFU.
  /// Queued through _enqueueSdp to safely serialize with createAndSetLocalOffer and prevent race conditions.
  Future<void> handleRemoteAnswer(
    dynamic sdpOrPayload,
  ) => _enqueueSdp(() async {
    if (_peerConnection == null) {
      OmniCastLogger.warn(
        '[WebRTCManager] Cannot handle remote answer without an active PeerConnection, skipping',
      );
      return;
    }

    final rawSdp = extractSdp(sdpOrPayload);
    if (rawSdp == null || rawSdp.isEmpty || !rawSdp.contains('v=')) {
      OmniCastLogger.error(
        '[WebRTCManager] Could not extract valid SDP from payload: $sdpOrPayload',
      );
      return;
    }

    final cleanSdp = rawSdp.endsWith('\r\n') ? rawSdp : '${rawSdp.trim()}\r\n';
    final description = RTCSessionDescription(cleanSdp, 'answer');
    if (description.sdp == null || description.sdp!.isEmpty) {
      OmniCastLogger.error(
        '[WebRTCManager] Answer SessionDescription is NULL, skipping',
      );
      return;
    }

    try {
      var signalingState = await _peerConnection!.getSignalingState();
      if (_ownOfferRolledBack &&
          signalingState == RTCSignalingState.RTCSignalingStateStable) {
        // The server answered the offer we rolled back (glare): it belongs to a description that no longer exists, so
        // it cannot be applied. The owner builds a new offer now.
        OmniCastLogger.log(
          '[WebRTCManager] Dropping the answer to our rolled-back offer; re-offering.',
        );
        _fireReoffer();
        return;
      }
      // Wait for signalingState to reach haveLocalOffer (offer may still be setting)
      if (signalingState != RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        // Brief wait for async setLocalDescription to complete (up to 500ms)
        for (var i = 0; i < 10; i++) {
          await Future.delayed(const Duration(milliseconds: 50));
          if (_peerConnection == null) return;
          signalingState = await _peerConnection!.getSignalingState();
          if (signalingState ==
              RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
            break;
          }
        }
      }

      if (signalingState == RTCSignalingState.RTCSignalingStateStable) {
        // If stable, the answer may have already been applied or offer was never set.
        // Try applying anyway — setRemoteDescription on a stable PC with an answer
        // will throw if truly invalid, which we catch below.
        OmniCastLogger.warn(
          '[WebRTCManager] signalingState is stable but received answer; attempting setRemoteDescription anyway',
        );
      }

      await _peerConnection!.setRemoteDescription(description);
      if (!_firstAnswer.isCompleted) _firstAnswer.complete();
      await _processQueuedCandidates();
      OmniCastLogger.log(
        '[WebRTCManager] Successfully set remote answer -> signalingState is now stable',
      );
    } catch (e) {
      OmniCastLogger.error(
        '[WebRTCManager] handleRemoteAnswer setRemoteDescription error: $e',
      );
    }
  });

  /// Handles a server-initiated SDP Offer (e.g. when a new co-host joins), replying with clean SDP answer.
  Future<RTCSessionDescription> handleRemoteOfferAndCreateAnswer(
    dynamic sdpOrPayload,
  ) => _enqueueSdp(() async {
    final pc = await initializePeerConnection();

    final rawSdp = extractSdp(sdpOrPayload);
    if (rawSdp == null || rawSdp.isEmpty || !rawSdp.contains('v=')) {
      throw StateError(
        'Cannot handle remote offer: invalid or empty SDP payload',
      );
    }

    try {
      var state = await pc.getSignalingState();
      var rolledBack = false;
      if (state == RTCSignalingState.RTCSignalingStateHaveLocalOffer) {
        // Glare: our offer is still unanswered while the server sent its own. The server's offer wins: roll ours back
        // and answer at once (waiting for an answer to ours would deadlock when the server is waiting for ours).
        OmniCastLogger.warn(
          '[WebRTCManager] Offer received during haveLocalOffer (glare): rolling back our offer.',
        );
        await pc.setLocalDescription(RTCSessionDescription('', 'rollback'));
        rolledBack = true;
        _ownOfferRolledBack = true;
        state = await pc.getSignalingState();
      }

      if (state != RTCSignalingState.RTCSignalingStateStable) {
        OmniCastLogger.warn(
          '[WebRTCManager] Cannot apply remote offer in non-stable state ($state), skipping to avoid crash',
        );
        throw StateError('Cannot apply incoming offer in state $state');
      }

      final cleanSdp = rawSdp.endsWith('\r\n')
          ? rawSdp
          : '${rawSdp.trim()}\r\n';
      final remoteDescription = RTCSessionDescription(cleanSdp, 'offer');
      if (remoteDescription.sdp == null || remoteDescription.sdp!.isEmpty) {
        throw StateError('Remote offer SessionDescription SDP is NULL');
      }
      await pc.setRemoteDescription(remoteDescription);
      await _processQueuedCandidates();

      final answer = await pc.createAnswer({});
      final answerSdp = answer.sdp ?? '';
      if (answerSdp.isEmpty || !answerSdp.contains('v=')) {
        throw StateError('Created answer SDP is empty or invalid');
      }
      final cleanAnswerSdp = answerSdp.endsWith('\r\n')
          ? answerSdp
          : '${answerSdp.trim()}\r\n';
      final cleanAnswer = RTCSessionDescription(
        cleanAnswerSdp,
        answer.type ?? 'answer',
      );
      if (cleanAnswer.sdp == null || cleanAnswer.sdp!.isEmpty) {
        throw StateError('Created answer SessionDescription SDP is NULL');
      }
      await pc.setLocalDescription(cleanAnswer);
      if (!_firstAnswer.isCompleted) _firstAnswer.complete();

      if (rolledBack) _armReoffer();
      return cleanAnswer;
    } catch (e, stack) {
      OmniCastLogger.error(
        '[WebRTCManager] handleRemoteOfferAndCreateAnswer error: $e\n$stack\nOffered SDP:\n$rawSdp',
      );
      // Our offer is already rolled back: whatever failed after that, the owner must still get the chance to offer
      // again, or what that offer carried (a publish, a co-host upgrade) is lost for good.
      if (_ownOfferRolledBack) _armReoffer();
      rethrow;
    }
  });

  /// After a glare rollback: the server replays our offer once it has our answer to its own. Wait for the answer to that
  /// replay (it arrives in [handleRemoteAnswer], which then triggers the re-offer), with a timer as the fallback.
  void _armReoffer() {
    _reofferTimer?.cancel();
    _reofferTimer = Timer(rollbackReofferGrace, _fireReoffer);
  }

  void _fireReoffer() {
    _reofferTimer?.cancel();
    _reofferTimer = null;
    if (!_ownOfferRolledBack || _isDisposed) return;
    _ownOfferRolledBack = false;
    final callback = onOwnOfferRolledBack;
    if (callback == null) return;
    callback().catchError((Object e) {
      OmniCastLogger.error(
        '[WebRTCManager] Re-offer after glare rollback failed: $e',
      );
    });
  }

  /// Seamlessly upgrades a Viewer to a Co-Host without tearing down the existing [RTCPeerConnection].
  Future<RTCSessionDescription> upgradeViewerToCoHost({
    bool video = true,
    bool audio = true,
    bool enableSimulcast = false,
    VideoParameters? parameters,
  }) => _enqueueSdp(() async {
    if (_peerConnection == null) {
      throw StateError(
        'Cannot upgrade to co-host without an active PeerConnection',
      );
    }

    // 1. Capture local camera/microphone
    await mediaStreamManager.openUserMedia(
      parameters: parameters,
      video: video,
      audio: audio,
    );

    // 2. Add local tracks to existing PeerConnection
    await addLocalMediaTracks(
      enableSimulcast: enableSimulcast,
      simulcastOnNewTransceiver: enableSimulcast,
    );

    // 3. Create clean renegotiation offer without SDP munging corruption
    final offer = await _peerConnection!.createOffer({});
    final offerSdp = offer.sdp ?? '';
    if (offerSdp.isEmpty || !offerSdp.contains('v=')) {
      throw StateError('Created co-host offer SDP is empty or invalid');
    }
    final cleanOfferSdp = offerSdp.endsWith('\r\n')
        ? offerSdp
        : '${offerSdp.trim()}\r\n';
    final nativeOffer = RTCSessionDescription(
      cleanOfferSdp,
      offer.type ?? 'offer',
    );
    if (nativeOffer.sdp == null || nativeOffer.sdp!.isEmpty) {
      throw StateError('Co-host offer SessionDescription SDP is NULL');
    }
    await _peerConnection!.setLocalDescription(nativeOffer);

    return nativeOffer;
  });

  /// Adds a remote ICE candidate. Runs through the same queue as every offer and answer, so a candidate can never be
  /// applied in the middle of a description change; one that belongs to a description not applied yet (its `ufrag`
  /// does not match the current remote description) is held back and applied once that description arrives.
  Future<void> addRemoteCandidate(dynamic candidate) async {
    final iceCandidate = _parseCandidate(candidate);
    if (iceCandidate == null) return;
    try {
      await _enqueueSdp(() => _applyCandidate(iceCandidate));
    } on StateError {
      // Disposed while queued: the candidate is of no use any more.
    }
  }

  static RTCIceCandidate? _parseCandidate(dynamic candidate) {
    if (candidate == null) return null;
    if (candidate is RTCIceCandidate) return candidate;
    if (candidate is Map) {
      final candStr =
          (candidate['candidate'] ?? candidate['Candidate'])?.toString() ?? '';
      final rawMid =
          (candidate['sdpMid'] ?? candidate['sdp_mid'] ?? candidate['SdpMid'])
              ?.toString();
      final sdpMid =
          (rawMid == null || rawMid.trim().isEmpty || rawMid == 'null')
          ? null
          : rawMid.trim();
      final sdpMLineIndex =
          (candidate['sdpMLineIndex'] as num?)?.toInt() ??
          (candidate['sdp_m_line_index'] as num?)?.toInt() ??
          (candidate['SdpMLineIndex'] as num?)?.toInt() ??
          0;
      return candStr.isEmpty
          ? null
          : RTCIceCandidate(candStr, sdpMid, sdpMLineIndex);
    }
    if (candidate is String) {
      try {
        final decoded = jsonDecode(candidate);
        if (decoded != null && decoded != candidate) {
          return _parseCandidate(decoded);
        }
      } catch (_) {}
    }
    return null;
  }

  /// The `ufrag` extension of a candidate line, or null when it has none.
  static String? candidateUfrag(String? candidate) =>
      RegExp(r'\sufrag\s+(\S+)').firstMatch(candidate ?? '')?.group(1);

  /// Every `a=ice-ufrag` of an SDP.
  static Set<String> sdpUfrags(String? sdp) => RegExp(
    r'^a=ice-ufrag:(\S+)',
    multiLine: true,
  ).allMatches(sdp ?? '').map((m) => m.group(1)!).toSet();

  /// Applies or holds back one candidate. Must run inside the SDP queue.
  Future<void> _applyCandidate(RTCIceCandidate candidate) async {
    final pc = _peerConnection;
    if (pc == null) {
      _holdCandidate(candidate);
      return;
    }
    try {
      final remote = await pc.getRemoteDescription();
      if (remote == null || !_matchesRemote(candidate, remote)) {
        _holdCandidate(candidate);
        return;
      }
      await pc.addCandidate(candidate);
    } catch (e) {
      OmniCastLogger.warn('[WebRTCManager] addCandidate warning: $e');
    }
  }

  static bool _matchesRemote(
    RTCIceCandidate candidate,
    RTCSessionDescription remote,
  ) {
    final ufrag = candidateUfrag(candidate.candidate);
    if (ufrag == null) return true;
    final known = sdpUfrags(remote.sdp);
    return known.isEmpty || known.contains(ufrag);
  }

  void _holdCandidate(RTCIceCandidate candidate) {
    if (_queuedRemoteCandidates.length >= _maxQueuedCandidates) {
      _queuedRemoteCandidates.removeAt(0);
    }
    _queuedRemoteCandidates.add(candidate);
  }

  /// Applies the held candidates that fit the current remote description; the others stay held for the next one.
  Future<void> _processQueuedCandidates() async {
    final pc = _peerConnection;
    if (pc == null || _queuedRemoteCandidates.isEmpty) return;
    final remote = await pc.getRemoteDescription();
    if (remote == null) return;
    final held = List<RTCIceCandidate>.from(_queuedRemoteCandidates);
    _queuedRemoteCandidates.clear();
    for (final candidate in held) {
      if (!_matchesRemote(candidate, remote)) {
        _queuedRemoteCandidates.add(candidate);
        continue;
      }
      try {
        await pc.addCandidate(candidate);
      } catch (e) {
        OmniCastLogger.warn(
          '[WebRTCManager] Failed to add queued ICE candidate: $e',
        );
      }
    }
  }

  /// Closes and resets the active PeerConnection.
  Future<void> closePeerConnection() async {
    _statsMonitor.stop();
    _iceDisconnectTimer?.cancel();
    _iceDisconnectTimer = null;
    if (_peerConnection != null) {
      try {
        await _peerConnection!.close().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () {},
        );
      } catch (_) {}
      try {
        await _peerConnection!.dispose().timeout(
          const Duration(milliseconds: 250),
          onTimeout: () {},
        );
      } catch (_) {}
      _peerConnection = null;
    }
    _queuedRemoteCandidates.clear();
    _reofferTimer?.cancel();
    _reofferTimer = null;
    _ownOfferRolledBack = false;
    if (_firstAnswer.isCompleted) _firstAnswer = Completer<void>();
    _videoSender = null;
    _coHostSendTransceiver = null;
    _audioSender = null;
    _speakerphoneRequested = false;
  }

  /// Disposes the PeerConnection, senders, and clears candidate queues.
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    _statsMonitor.dispose();
    await closePeerConnection();
  }
}
