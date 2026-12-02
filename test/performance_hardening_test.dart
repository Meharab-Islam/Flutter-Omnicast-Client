import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:omnicast_client/omnicast_client.dart';

/// Records every frame the client sends.
class _Server {
  late final HttpServer _http;
  final List<Map<String, dynamic>> received = [];
  final List<WebSocket> _sockets = [];

  String get url => 'ws://127.0.0.1:${_http.port}/ws';

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      _sockets.add(ws);
      ws.listen((data) {
        if (data is String) received.add(jsonDecode(data) as Map<String, dynamic>);
      }, onError: (_) {});
    });
  }

  Future<void> stop() async {
    for (final s in _sockets) {
      await s.close().catchError((_) {});
    }
    await _http.close(force: true);
  }

  List<Map<String, dynamic>> events(String name) =>
      received.where((m) => m['event'] == name).toList();
}

Future<void> _until(bool Function() cond,
    {Duration timeout = const Duration(seconds: 5)}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  int calls = 0;
  int concurrent = 0;
  int maxConcurrent = 0;
  Duration latency = Duration.zero;
  List<StatsReport> Function() reports = () => const [];

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async {
    calls++;
    concurrent++;
    if (concurrent > maxConcurrent) maxConcurrent = concurrent;
    await Future<void>.delayed(latency);
    concurrent--;
    return reports();
  }
}

class _FakeWebRTCManager extends WebRTCManager {
  _FakeWebRTCManager(MediaStreamManager m) : super(mediaStreamManager: m);
  RTCPeerConnection? fakePc;
  @override
  RTCPeerConnection? get peerConnection => fakePc;
}

class _FakeTrack extends Fake implements MediaStreamTrack {
  _FakeTrack(this._kind);
  final String _kind;
  bool _enabled = true;
  @override
  String? get kind => _kind;
  @override
  String? get id => 'track-$_kind';
  @override
  bool get enabled => _enabled;
  @override
  set enabled(bool value) => _enabled = value;
}

class _FakeStream extends Fake implements MediaStream {
  _FakeStream(this.video, this.audio);
  final _FakeTrack video;
  final _FakeTrack audio;
  @override
  String get id => 'stream-1';
  @override
  List<MediaStreamTrack> getVideoTracks() => [video];
  @override
  List<MediaStreamTrack> getAudioTracks() => [audio];
  @override
  List<MediaStreamTrack> getTracks() => [video, audio];
}

StatsReport _audioReport(String track, double level) =>
    StatsReport(track, 'inbound-rtp', 0, {'audioLevel': level, 'trackIdentifier': track});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  group('keyframe requests', () {
    late _Server server;
    late SignalingClient signaling;
    late MediaStreamManager streams;
    late WebRTCManager rtc;
    late RoomState state;
    late MediaController controller;

    setUp(() async {
      server = _Server();
      await server.start();
      signaling = SignalingClient(heartbeatInterval: Duration.zero, autoReconnect: false);
      streams = MediaStreamManager();
      rtc = WebRTCManager(mediaStreamManager: streams);
      state = RoomState()..setSession(roomId: 'r1', userId: 'u1', role: UserRole.viewer);
      controller = MediaController(
        mediaStreamManager: streams,
        signalingClient: signaling,
        webRTCManager: rtc,
        roomState: state,
      );
      await signaling.connect(wsUrl: server.url, token: 'jwt');
    });

    tearDown(() async {
      controller.dispose();
      await rtc.dispose();
      await streams.dispose();
      await signaling.dispose();
      state.dispose();
      await server.stop();
    });

    test('requests are queued per publisher, one per interval, and a repeat merges', () async {
      for (final id in ['cohost_a', 'cohost_b', 'cohost_b', 'cohost_c']) {
        controller.requestKeyframe(targetUserId: id);
      }
      await _until(() => server.events('request_keyframe').isNotEmpty);
      // The server accepts one request per second per client: nothing else arrives inside the window.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.events('request_keyframe'), hasLength(1));

      await _until(() => server.events('request_keyframe').length == 3,
          timeout: const Duration(seconds: 6));
      await Future<void>.delayed(MediaController.minKeyframeInterval + const Duration(milliseconds: 300));
      final targets = server
          .events('request_keyframe')
          .map((m) => m['payload']['target_user'])
          .toList();
      // Every publisher got exactly one request, in order; the repeated cohost_b merged.
      expect(targets, ['cohost_a', 'cohost_b', 'cohost_c']);
    });
  });

  group('viewport reporting', () {
    late _Server server;
    late SignalingClient signaling;
    late MediaStreamManager streams;
    late WebRTCManager rtc;
    late RoomState state;
    late MediaController controller;

    setUp(() async {
      server = _Server();
      await server.start();
      signaling = SignalingClient(heartbeatInterval: Duration.zero, autoReconnect: false);
      streams = MediaStreamManager();
      rtc = WebRTCManager(mediaStreamManager: streams);
      state = RoomState()..setSession(roomId: 'r1', userId: 'u1', role: UserRole.viewer);
      controller = MediaController(
        mediaStreamManager: streams,
        signalingClient: signaling,
        webRTCManager: rtc,
        roomState: state,
      );
      await signaling.connect(wsUrl: server.url, token: 'jwt');
    });

    tearDown(() async {
      controller.dispose();
      await rtc.dispose();
      await streams.dispose();
      await signaling.dispose();
      state.dispose();
      await server.stop();
    });

    test('scroll ticks over many tiles collapse into one set_viewport', () async {
      // The viewport tracker calls this for every tile on every scroll notification.
      for (var tick = 0; tick < 10; tick++) {
        for (var i = 0; i < 12; i++) {
          controller.setRemoteTrackVisibility('cohost_$i', i < 4);
        }
      }
      await _until(() => server.events('set_viewport').isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final sent = server.events('set_viewport');
      expect(sent, hasLength(1));
      final visible = (sent.single['payload']['visible_cohosts'] as List).cast<String>();
      expect(visible.toSet(), {'cohost_0', 'cohost_1', 'cohost_2', 'cohost_3'});

      // Repeating the same picture sends nothing.
      for (var i = 0; i < 12; i++) {
        controller.setRemoteTrackVisibility('cohost_$i', i < 4);
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(server.events('set_viewport'), hasLength(1));
    });

    test('hiding every tile keeps a non-empty whitelist (empty would mean "show everything")', () async {
      controller.setRemoteTrackVisibility('cohost_1', false);
      controller.setRemoteTrackVisibility('cohost_2', false);
      await _until(() => server.events('set_viewport').isNotEmpty);
      final visible =
          (server.events('set_viewport').single['payload']['visible_cohosts'] as List).cast<String>();
      expect(visible, ['host']);
    });
  });

  group('AudioLevelDetector', () {
    late MediaStreamManager streams;
    late _FakeWebRTCManager rtc;
    late _FakePeerConnection pc;

    setUp(() {
      streams = MediaStreamManager();
      rtc = _FakeWebRTCManager(streams);
      pc = _FakePeerConnection();
      rtc.fakePc = pc;
    });

    tearDown(() async {
      await rtc.dispose();
      await streams.dispose();
    });

    test('publishes only when the rounded levels change', () async {
      final detector = AudioLevelDetector(webRTCManager: rtc);
      var notifications = 0;
      detector.audioLevelsNotifier.addListener(() => notifications++);

      pc.reports = () => [_audioReport('a', 0.101)];
      await detector.pollStats();
      pc.reports = () => [_audioReport('a', 0.103)]; // same bucket after rounding to 0.05
      await detector.pollStats();
      await detector.pollStats();
      expect(notifications, 1);

      pc.reports = () => [_audioReport('a', 0.31)];
      await detector.pollStats();
      expect(notifications, 2);
      expect(detector.audioLevelsNotifier.value['a'], closeTo(0.3, 1e-9));
      detector.dispose();
    });

    test('a slow getStats is never joined by a second one', () async {
      final detector = AudioLevelDetector(webRTCManager: rtc);
      pc.latency = const Duration(milliseconds: 120);
      final polls = [for (var i = 0; i < 5; i++) detector.pollStats()];
      await Future.wait(polls);
      expect(pc.calls, 1);
      expect(pc.maxConcurrent, 1);
      detector.dispose();
    });

    test('suspend stops polling and resume restarts it', () async {
      final detector = AudioLevelDetector(
        webRTCManager: rtc,
        pollInterval: const Duration(milliseconds: 20),
      );
      detector.start();
      await _until(() => pc.calls >= 2);

      detector.suspend();
      final atSuspend = pc.calls;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(pc.calls, lessThanOrEqualTo(atSuspend + 1)); // one poll may have been in flight
      expect(detector.isRunning, isTrue);

      detector.resume();
      final beforeResume = pc.calls;
      await _until(() => pc.calls > beforeResume + 1);
      detector.dispose();
    });
  });

  group('remote video suspension', () {
    test('background switches remote video off, keeps audio, and new tracks follow', () async {
      final streams = MediaStreamManager();
      final video = _FakeTrack('video');
      final audio = _FakeTrack('audio');
      await streams.attachRemoteStream('host', _FakeStream(video, audio));

      streams.setRemoteVideoSuspended(true);
      expect(video.enabled, isFalse);
      expect(audio.enabled, isTrue);

      // A stream that arrives while suspended starts switched off too.
      final video2 = _FakeTrack('video');
      await streams.attachRemoteStream('cohost_1', _FakeStream(video2, _FakeTrack('audio')));
      expect(video2.enabled, isFalse);

      streams.setRemoteVideoSuspended(false);
      expect(video.enabled, isTrue);
      expect(video2.enabled, isTrue);
      await streams.dispose();
    });

    test('a renderer that could not be allocated is not cached, so the next call can retry', () async {
      final streams = MediaStreamManager();
      // No native plugin in unit tests, so initialize() fails exactly like an exhausted EGL context would.
      final results = await Future.wait([
        streams.getOrCreateRemoteRenderer('cohost_1'),
        streams.getOrCreateRemoteRenderer('cohost_1'),
      ]);
      expect(results, hasLength(2));
      expect(streams.remoteRenderers, isEmpty);
      await streams.dispose();
    });
  });

  group('OmniCastLogger', () {
    tearDown(() {
      OmniCastLogger.onLog = null;
      OmniCastLogger.enableLogging = false;
    });

    test('onLog gets warnings and errors always, informational lines only when enabled', () {
      final seen = <String>[];
      OmniCastLogger.onLog = (level, message) => seen.add('$level:$message');

      OmniCastLogger.log('quiet');
      OmniCastLogger.warn('w');
      OmniCastLogger.error('e', 'boom');
      expect(seen, ['warn:w', 'error:e boom']);

      OmniCastLogger.enableLogging = true;
      OmniCastLogger.log('loud');
      expect(seen.last, 'info:loud');
    });

    test('a throwing sink never breaks the SDK', () {
      OmniCastLogger.onLog = (_, __) => throw StateError('sink failed');
      expect(() => OmniCastLogger.error('x'), returnsNormally);
    });
  });
}
