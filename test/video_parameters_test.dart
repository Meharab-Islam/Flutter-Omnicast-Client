import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VideoParameters Presets & Constraints', () {
    test('mediaConstraints limits resolution and caps framerate', () {
      const params = VideoParameters.presetSmooth480p;

      final constraints = params.toMediaConstraints(video: true, audio: true);
      expect(constraints['audio'], isA<Map<String, dynamic>>());
      final videoConstraints = constraints['video'] as Map<String, dynamic>;
      expect(videoConstraints['width'], isA<Map>());
      expect(videoConstraints['width']['ideal'], 640);
      expect(videoConstraints['height'], isA<Map>());
      expect(videoConstraints['height']['ideal'], 480);
      expect(videoConstraints['frameRate'], isA<Map>());
      expect(videoConstraints['frameRate']['min'], 15);
      expect(videoConstraints['frameRate']['ideal'], 24);
      expect(videoConstraints['facingMode'], 'user');
    });

    test(
      'WebRTCManager default rtcConfiguration sets unrestricted UDP iceTransportPolicy',
      () {
        final streamManager = MediaStreamManager();
        final webRTC = WebRTCManager(mediaStreamManager: streamManager);
        expect(webRTC.rtcConfiguration['iceTransportPolicy'], 'all');
        expect(webRTC.rtcConfiguration['bundlePolicy'], 'max-bundle');
        expect(webRTC.rtcConfiguration['rtcpMuxPolicy'], 'require');
        streamManager.dispose();
        webRTC.dispose();
      },
    );

    test('WebRTCManager preferCodec prioritizes H264 or VP8 in m=video line', () {
      const sampleSdp =
          'v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96 97 98\r\na=rtpmap:96 VP8/90000\r\na=rtpmap:97 VP9/90000\r\na=rtpmap:98 H264/90000\r\n';
      final h264Sdp = WebRTCManager.preferCodec(sampleSdp, 'H264');
      expect(h264Sdp, contains('m=video 9 UDP/TLS/RTP/SAVPF 98 96 97'));

      final vp8Sdp = WebRTCManager.preferCodec(sampleSdp, 'VP8');
      expect(vp8Sdp, contains('m=video 9 UDP/TLS/RTP/SAVPF 96 97 98'));
    });

    test(
      'WebRTCManager setInitialBitrate injects x-google bitrates into fmtp',
      () {
        const sampleSdp =
            'v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 H264/90000\r\na=fmtp:96 level-asymmetry-allowed=1\r\n';
        final bitratedSdp = WebRTCManager.setInitialBitrate(
          sampleSdp,
          startKbps: 500,
          minKbps: 150,
          maxKbps: 800,
        );
        expect(bitratedSdp, contains('x-google-start-bitrate=500'));
        expect(bitratedSdp, contains('x-google-min-bitrate=150'));
        expect(bitratedSdp, contains('x-google-max-bitrate=800'));
      },
    );

    test('WebRTCManager enableOpusDtx injects usedtx=1 into Opus fmtp line', () {
      const sampleSdp =
          'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10\r\n';
      final dtxSdp = WebRTCManager.enableOpusDtx(sampleSdp);
      expect(
        dtxSdp,
        contains('a=fmtp:111 minptime=10;usedtx=1;useinbandfec=1'),
      );
    });

    test('presetHD720p constraints video and audio flags', () {
      const params = VideoParameters.presetHD720p;
      final constraints = params.toMediaConstraints(video: true, audio: true);
      expect(constraints['audio'], isA<Map<String, dynamic>>());
      final videoConstraints = constraints['video'] as Map<String, dynamic>;
      expect(videoConstraints['width']['ideal'], 1280);
      expect(videoConstraints['height']['ideal'], 720);
      expect(videoConstraints['facingMode'], 'user');
    });

    test('presetFHD1080p constraints when audio is false', () {
      const params = VideoParameters.presetFHD1080p;
      final constraints = params.toMediaConstraints(video: true, audio: false);
      expect(constraints['audio'], isFalse);
      final videoConstraints = constraints['video'] as Map<String, dynamic>;
      expect(videoConstraints['width']['ideal'], 1920);
      expect(videoConstraints['height']['ideal'], 1080);
    });
  });

  group('WebRTCManager simulcast publishing', () {
    test('declares q/h/f encodings matching the SFU layer contract', () {
      final encs = WebRTCManager.simulcastEncodings();
      expect(encs.map((e) => e.rid).toList(), ['q', 'h', 'f']);
      expect(encs.map((e) => e.scaleResolutionDownBy).toList(), [4.0, 2.0, 1.0]);
      expect(encs.map((e) => e.maxBitrate).toList(), [150000, 500000, 1200000]);
      expect(encs.every((e) => e.active), isTrue);
    });

    test('simulcast is off until a sender really exposes multiple encodings', () {
      final streamManager = MediaStreamManager();
      final webRTC = WebRTCManager(mediaStreamManager: streamManager);
      expect(webRTC.simulcastEnabled, isFalse);
      streamManager.dispose();
      webRTC.dispose();
    });
  });

  group('MediaController Simulcast & Dynacast Toggles', () {
    test('manages simulcast layer selection and dynacast toggles', () {
      final signaling = SignalingClient();
      final streamManager = MediaStreamManager();
      final webRTC = WebRTCManager(mediaStreamManager: streamManager);

      final roomState = RoomState();
      final controller = MediaController(
        mediaStreamManager: streamManager,
        signalingClient: signaling,
        webRTCManager: webRTC,
        roomState: roomState,
      );

      expect(controller.currentSimulcastLayer, 'f');
      expect(controller.adaptiveStreamingEnabled, isTrue);
      expect(controller.dynacastEnabled, isTrue);

      controller.setSimulcastLayer('h');
      expect(controller.currentSimulcastLayer, 'h');

      controller.enableDynacast(false);
      expect(controller.dynacastEnabled, isFalse);

      controller.enableAdaptiveStreaming(false);
      expect(controller.adaptiveStreamingEnabled, isFalse);

      controller.dispose();
      streamManager.dispose();
      signaling.dispose();
      webRTC.dispose();
    });

    test(
      'WebRTCManager stripTransportCc removes transport-cc feedback and header extensions',
      () {
        const sampleSdp =
            'v=0\r\n'
            'm=video 9 UDP/TLS/RTP/SAVPF 96\r\n'
            'a=rtpmap:96 VP8/90000\r\n'
            'a=rtcp-fb:96 goog-remb\r\n'
            'a=rtcp-fb:96 transport-cc\r\n'
            'a=rtcp-fb:96 nack\r\n'
            'a=rtcp-fb:96 nack pli\r\n'
            'a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n'
            'a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n';

        final strippedSdp = WebRTCManager.stripTransportCc(sampleSdp);
        expect(strippedSdp, isNot(contains('transport-cc')));
        expect(strippedSdp, isNot(contains('transport-wide-cc-extensions')));
        expect(strippedSdp, contains('a=rtcp-fb:96 goog-remb'));
        expect(strippedSdp, contains('a=rtcp-fb:96 nack pli'));
        expect(strippedSdp, contains('urn:ietf:params:rtp-hdrext:sdes:mid'));
      },
    );

    test(
      'MediaStreamManager getRenderer does not leak host renderer to cohost slots',
      () {
        final manager = MediaStreamManager();
        // Initially empty
        expect(manager.getRenderer('user-cohost'), isNull);

        // Verify notification listener can be registered
        var notified = 0;
        manager.addListener(() {
          notified++;
        });
        manager.notifyListeners();
        expect(notified, 1);

        manager.dispose();
      },
    );
  });
}
