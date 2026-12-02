import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/fake_ws_channel.dart';

/// Stands in for the native flutter_webrtc plugin: counts renderer textures created and disposed.
class _RendererPlugin {
  int created = 0;
  int disposed = 0;
  int get live => created - disposed;

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('FlutterWebRTC.Method'),
      (call) async {
        switch (call.method) {
          case 'createVideoRenderer':
            created++;
            return {'textureId': created};
          case 'videoRendererDispose':
            disposed++;
            return null;
          default:
            return null;
        }
      },
    );
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('FlutterWebRTC.Method'),
      null,
    );
  }
}

class _Track extends Fake implements MediaStreamTrack {
  _Track(this._kind, this._id);
  final String _kind;
  final String _id;
  @override
  String? get kind => _kind;
  @override
  String? get id => _id;
  @override
  bool enabled = true;
  @override
  Future<void> stop() async {}
}

class _Stream extends Fake implements MediaStream {
  _Stream(this._id) : _video = _Track('video', 'v-$_id'), _audio = _Track('audio', 'a-$_id');
  final String _id;
  final _Track _video;
  final _Track _audio;
  @override
  String get id => _id;
  @override
  List<MediaStreamTrack> getVideoTracks() => [_video];
  @override
  List<MediaStreamTrack> getAudioTracks() => [_audio];
  @override
  List<MediaStreamTrack> getTracks() => [_video, _audio];
  @override
  Future<void> dispose() async {}
}

List<Map<String, dynamic>> _sent(FakeChannel channel, String event) => channel.sent
    .map((e) => jsonDecode(e as String) as Map<String, dynamic>)
    .where((m) => m['event'] == event)
    .toList();

String _frame(String event, {String userId = 'srv', Map<String, dynamic>? envelope, Object? payload}) =>
    jsonEncode({
      'event': event,
      'room_id': 'r1',
      'user_id': userId,
      ...?envelope,
      'payload': payload,
    });

Future<(OmniCastClient, FakeChannel)> _connectedClient({UserRole role = UserRole.viewer}) async {
  final channel = FakeChannel();
  final signaling = SignalingClient(
    autoReconnect: false,
    heartbeatInterval: Duration.zero,
    channelFactory: (_) => channel,
  );
  final client = OmniCastClient.custom(
    config: OmniCastConfig.fromServer(serverUrl: '127.0.0.1:8080', apiKey: 'k'),
    signalingClient: signaling,
  );
  await signaling.connect(wsUrl: 'ws://fake/ws');
  client.state.setSession(roomId: 'r1', userId: 'me', role: role, hostId: 'host-1');
  return (client, channel);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FL-2: layer requests carry their target in the payload', () {
    test('request_layer{payload:{layer, rid, target_user}} and layer_switched is applied', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);

      client.media.requestLayerForUser(targetUserId: 'cohost-a', layer: 'q');
      client.media.setSimulcastLayer('h', targetUserId: 'cohost-b');
      client.media.setSimulcastLayer('f');

      final sent = _sent(channel, 'request_layer');
      expect(sent[0]['payload'], {'layer': 'q', 'rid': 'q', 'target_user': 'cohost-a'});
      expect(sent[1]['payload'], {'layer': 'h', 'rid': 'h', 'target_user': 'cohost-b'});
      expect(sent[2]['payload'], {'layer': 'f', 'rid': 'f'}, reason: 'no target: the host');

      channel.incoming.add(_frame('layer_switched', payload: {
        'event': 'layer_switched',
        'target_user': 'cohost-a',
        'layer': 'q',
        'requested': 'q',
        'status': 'ok',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(client.media.appliedLayersNotifier.value, {'cohost-a': 'q'});
    });
  });

  group('FL-3: the stage reports the tiles it lays out', () {
    testWidgets('DynamicStage with 10 seats sends set_viewport with exactly 3 co-hosts on the first frame', (tester) async {
      late OmniCastClient client;
      late FakeChannel channel;
      await tester.runAsync(() async {
        (client, channel) = await _connectedClient();
      });
      addTearDown(() => tester.runAsync(client.dispose));
      client.state.updateActiveSeats({
        for (var i = 1; i <= 10; i++) '$i': 'cohost-$i',
      });

      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: OmniCastDynamicStage(client: client))),
      );
      await tester.pump(const Duration(milliseconds: 400));

      final viewports = _sent(channel, 'set_viewport');
      expect(viewports, hasLength(1));
      final visible = (viewports.single['payload']['visible_cohosts'] as List).cast<String>();
      expect(visible, hasLength(3), reason: 'the stage shows the host and 3 co-hosts');
      expect(visible.every((id) => id.startsWith('cohost-')), isTrue);
      expect(visible.contains('host-1'), isFalse, reason: 'the host is always forwarded and never listed');

      // Unmounting the stage releases the tiles: the set goes back to "no co-host" (the host id stands in).
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
      final after = _sent(channel, 'set_viewport');
      expect(after, hasLength(2));
      expect(after.last['payload']['visible_cohosts'], ['host-1']);
    });

    test('an empty visible set is still sent (it is not skipped), and a reconnect and a renegotiation resend it', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      final media = client.media;
      final owner = Object();

      media.registerTile('cohost-a', owner);
      media.resendViewport();
      expect(_sent(channel, 'set_viewport').last['payload'], {'visible_cohosts': ['cohost-a']});

      media.unregisterTile('cohost-a', owner);
      media.resendViewport();
      expect(_sent(channel, 'set_viewport').last['payload'], {'visible_cohosts': ['host-1']});

      media.resendViewport();
      expect(_sent(channel, 'set_viewport'), hasLength(3), reason: 'a forced resend is never swallowed');
    });

    test('tiles of 360 logical px or less ask for the low layer, bigger ones go back to the server', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      final media = client.media;
      final owner = Object();

      media.registerTile('cohost-a', owner, width: 180);
      media.resendViewport();
      expect(_sent(channel, 'request_layer').last['payload'],
          {'layer': 'q', 'rid': 'q', 'target_user': 'cohost-a'});

      media.registerTile('cohost-a', owner, width: 720);
      media.resendViewport();
      expect(_sent(channel, 'request_layer').last['payload'],
          {'layer': 'auto', 'rid': 'auto', 'target_user': 'cohost-a'});
    });
  });

  group('FL-14: backgrounding pauses video and resuming asks each publisher once', () {
    test('message sequence', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      final media = client.media;
      final owner = Object();
      media.registerTile('cohost-a', owner);
      media.resendViewport();
      channel.sent.clear();

      media.didChangeAppLifecycleState(AppLifecycleState.paused);
      var viewports = _sent(channel, 'set_viewport');
      expect(viewports, hasLength(1));
      expect(viewports.single['payload'], {'visible_cohosts': ['host-1']}, reason: 'no co-host video while backgrounded');
      expect(_sent(channel, 'request_keyframe'), isEmpty);

      media.didChangeAppLifecycleState(AppLifecycleState.resumed);
      viewports = _sent(channel, 'set_viewport');
      expect(viewports, hasLength(2));
      expect(viewports.last['payload'], {'visible_cohosts': ['cohost-a']}, reason: 'the set is restored');
      // One targeted request per publisher, never a room-wide one; the server takes one per second.
      expect(_sent(channel, 'request_keyframe').single['payload'], {'target_user': 'host-1'});
      await Future<void>.delayed(MediaController.minKeyframeInterval + const Duration(milliseconds: 200));
      final keyframes = _sent(channel, 'request_keyframe');
      expect(keyframes.map((m) => m['payload']['target_user']), ['host-1', 'cohost-a']);
    });
  });

  group('FL-6: remote video is keyed by exact id', () {
    late _RendererPlugin plugin;
    late MediaStreamManager streams;

    setUp(() {
      plugin = _RendererPlugin()..install();
      streams = MediaStreamManager();
    });
    tearDown(() async {
      await streams.dispose();
      plugin.uninstall();
    });

    test("'user_1' with no track gets null, not 'user_10'", () async {
      await streams.attachRemoteStream('user_10', _Stream('s10'));
      expect(streams.getRenderer('user_10'), isNotNull);
      expect(streams.getRenderer('user_1'), isNull);
      expect(streams.getRemoteStream('user_1'), isNull);
      expect(streams.getRenderer('10'), isNull, reason: 'digits are not an id');
      expect(streams.getRenderer('user_'), isNull, reason: 'a substring is not an id');
      expect(streams.getRenderer('cohost_1'), isNull, reason: 'no first-renderer fallback');
    });

    test('the host stream is never handed to somebody else', () async {
      await streams.attachRemoteStream('host', _Stream('sh'));
      streams.registerAlias('host-1', 'host');
      expect(streams.getRenderer('host-1'), isNotNull);
      expect(streams.getRenderer('someone-else'), isNull);
      expect(streams.getRenderer('ghost'), isNull, reason: "'host' inside another id is not the host");
    });

    test("the engine's streams map and the sanitized wire form resolve to the real id", () async {
      streams.registerStreamOwners({'sid-1': 'mina@x.com'});
      await streams.attachRemoteStream('mina@x.com', _Stream('sid-1'));
      expect(streams.streamOwner('sid-1'), 'mina@x.com');
      expect(streams.getRenderer('mina@x.com'), isNotNull);
      expect(streams.getRenderer('sid-1'), isNotNull, reason: 'the stream id is an alias of its owner');

      // Without the map, a track named by its sanitized id still resolves to the one user it belongs to.
      await streams.attachRemoteStream('bob_y_org', _Stream('sid-2'));
      expect(streams.getRenderer('bob@y.org'), isNotNull);
      expect(MediaStreamManager.matchWireId('bob_y_org', ['bob@y.org', 'mina@x.com']), 'bob@y.org');
      expect(MediaStreamManager.matchWireId('a_b', ['a.b', 'a@b']), isNull, reason: 'ambiguous ids never guess');
    });
  });

  group('FL-7: renderers are released', () {
    late _RendererPlugin plugin;

    setUp(() => plugin = _RendererPlugin()..install());
    tearDown(() => plugin.uninstall());

    test('clearRemote disposes every renderer and clears the registries', () async {
      final streams = MediaStreamManager();
      addTearDown(streams.dispose);
      await streams.attachRemoteStream('a', _Stream('sa'));
      await streams.attachRemoteStream('b', _Stream('sb'));
      await streams.attachRemoteScreenStream('a', _Stream('screen-a'));
      expect(plugin.live, 3);

      await streams.clearRemote();
      expect(plugin.live, 0);
      expect(streams.remoteRenderers, isEmpty);
      expect(streams.remoteScreenRenderers, isEmpty);
      expect(streams.remoteStreams, isEmpty);
    });

    test('join, leave, join: the renderer count returns to 0 every time', () async {
      final (client, _) = await _connectedClient();
      addTearDown(client.dispose);
      for (var session = 0; session < 3; session++) {
        client.state.setSession(roomId: 'r1', userId: 'me', role: UserRole.viewer, hostId: 'host-1');
        await client.streamManager.attachRemoteStream('host', _Stream('h$session'));
        await client.streamManager.attachRemoteStream('cohost-$session', _Stream('c$session'));
        expect(plugin.live, greaterThan(0));
        await client.room.leaveRoom();
        expect(plugin.live, 0, reason: 'leaving releases every remote renderer');
      }
    });

    test('a co-host that leaves the stage loses its renderer (cohost_left)', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      await client.streamManager.attachRemoteStream('cohost-a', _Stream('sa'));
      await client.streamManager.attachRemoteStream('cohost-b', _Stream('sb'));
      expect(plugin.live, 2);

      channel.incoming.add(_frame('cohost_left', userId: 'cohost-a', payload: {'user_id': 'cohost-a'}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.streamManager.getRenderer('cohost-a'), isNull);
      expect(client.streamManager.getRenderer('cohost-b'), isNotNull);
      expect(plugin.live, 1);
    });
  });

  group('FL-10: identity and role come from the envelope', () {
    test('a payload that claims role host or another user id changes nothing', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);

      channel.incoming.add(_frame(
        'user_joined',
        userId: 'viewer-9',
        envelope: {'role': 'viewer', 'display_name': 'Real Name'},
        payload: {
          'user_id': 'host-1',
          'role': 'host',
          'display_name': 'Fake Host',
          'participant': {'user_id': 'host-1', 'role': 'host', 'metadata': {'coins': 5}},
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(client.hostProfile.value, isNull);
      final joined = client.activeViewersList.value.single;
      expect(joined.userId, 'viewer-9');
      expect(joined.role, UserRole.viewer);
      expect(joined.displayName, 'Real Name');
      expect(joined.meta<int>('coins'), 5, reason: 'profile metadata still comes from the server payload');
    });

    test('a genuine host join (envelope role host) sets the host profile', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      channel.incoming.add(_frame('user_joined',
          userId: 'host-1', envelope: {'role': 'host', 'display_name': 'The Host'}, payload: {}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.hostProfile.value?.userId, 'host-1');
    });

    test('the SDK sends no user_joined or user_left of its own', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      await client.room.leaveRoom();
      final events = channel.sent.map((e) => (jsonDecode(e as String) as Map)['event']).toList();
      expect(events, contains('leave_room'));
      expect(events, isNot(contains('user_joined')));
      expect(events, isNot(contains('user_left')));
    });
  });

  group('FL-11: no polling while the socket is up', () {
    testWidgets('no REST request and no get_room_info for a minute, and one REST poll cycle only while the socket is down',
        (tester) async {
      late OmniCastClient client;
      late FakeChannel channel;
      final api = _CountingApi();
      await tester.runAsync(() async {
        (client, channel) = await _connectedClient();
      });
      // Built in the test zone, so its timers are the fake clock's.
      final manager = RoomManager(
        signalingClient: client.signaling,
        webRTCManager: client.webrtc,
        roomState: client.state,
        api: api,
      );
      addTearDown(() async {
        await tester.runAsync(client.dispose);
      });

      await tester.pump(const Duration(seconds: 60));
      expect(api.getRoomCalls, 0);
      expect(_sent(channel, 'get_room_info'), isEmpty);

      await tester.runAsync(() async {
        await channel.incoming.close();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      expect(client.signaling.isConnected, isFalse);
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(api.getRoomCalls, 1, reason: 'while the socket is down the REST snapshot is the source of truth');
      manager.dispose(); // cancels the poll timer: the test must not end with one pending
    });
  });

  group('FL-12: one source for the viewer count', () {
    test('presence_update: total_viewers wins, the capped list never defines the count', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);

      channel.incoming.add(_frame('presence_update', payload: {
        'total_viewers': 4321,
        'count': 9,
        'joined': [
          {'user_id': 'v1', 'display_name': 'One', 'role': 'viewer'},
          {'user_id': 'v2', 'display_name': 'Two', 'role': 'viewer'},
        ],
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.totalViewerCount.value, 4321);
      expect(client.state.viewersCount, 4321);
      expect(client.activeViewersList.value.map((p) => p.userId), ['v2', 'v1']);

      channel.incoming.add(_frame('presence_update', payload: {
        'total_viewers': 4320,
        'left': ['v1'],
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.totalViewerCount.value, 4320);
      expect(client.activeViewersList.value.map((p) => p.userId), ['v2']);
    });

    test('viewer_update handled once, with total_viewers ?? count ?? viewers_count', () async {
      final (client, channel) = await _connectedClient();
      addTearDown(client.dispose);
      var changes = 0;
      client.totalViewerCount.addListener(() => changes++);

      channel.incoming.add(_frame('viewer_update', payload: {
        'viewers_count': 7,
        'viewers': [
          {'user_id': 'a'},
          {'user_id': 'b'},
        ],
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.totalViewerCount.value, 7, reason: 'the list has 2 entries; the count is the server number');
      expect(client.state.viewersCount, 7);
      expect(changes, 1, reason: 'one handler: the value changes once, not 0 -> 7 -> 2 -> 7');

      channel.incoming.add(_frame('viewer_update', payload: {'viewers_count': 7, 'count': 11, 'total_viewers': 12}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.totalViewerCount.value, 12);
      channel.incoming.add(_frame('viewer_update', payload: {'viewers_count': 7, 'count': 11}));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(client.totalViewerCount.value, 11);
    });
  });

  group('FL-13: unrelated traffic does not rebuild the stage', () {
    testWidgets('chat messages rebuild neither the stage grid nor its seat tiles; a seat change does', (tester) async {
      final client = OmniCastClient.custom(
        config: OmniCastConfig.fromServer(serverUrl: '127.0.0.1:8080', apiKey: 'k'),
      );
      addTearDown(client.dispose);
      client.state.setSession(roomId: 'r1', userId: 'me', role: UserRole.viewer, hostId: 'host-1');
      client.state.updateActiveSeats({'1': 'cohost-a'});

      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: OmniCastStageGrid(client: client, maxSeats: 3))),
      );

      var stageRebuilds = 0;
      debugPrintRebuildDirtyWidgets = true;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        final name = element.widget.runtimeType.toString();
        if (name.startsWith('SelectiveRebuild') || name.startsWith('ValueListenableBuilder<List<StageSeat>>')) {
          stageRebuilds++;
        }
      };
      try {
        for (var i = 0; i < 20; i++) {
          client.state.addChatMessage(ChatMessage(
            id: 'm$i',
            senderId: 'u$i',
            senderName: 'U$i',
            text: 'hi $i',
            timestamp: DateTime.now(),
          ));
          await tester.pump();
        }
        expect(stageRebuilds, 0);

        client.state.updateActiveSeats({'1': 'cohost-a', '2': 'cohost-b'});
        await tester.pump();
        expect(stageRebuilds, greaterThan(0));
      } finally {
        debugPrintRebuildDirtyWidgets = false;
        debugOnRebuildDirtyWidget = null;
      }
    });

    test('the chat, gifts and viewer-count notifiers change only with their own data', () {
      final state = RoomState();
      addTearDown(state.dispose);
      var chat = 0, count = 0;
      state.chatHistoryNotifier.addListener(() => chat++);
      state.viewersCountNotifier.addListener(() => count++);

      state.updateViewers(count: 5);
      state.addChatMessage(ChatMessage(
          id: 'a', senderId: 's', senderName: 'S', text: 't', timestamp: DateTime.now()));
      state.updateViewers(count: 5);
      state.updateConnectionState(ClientConnectionState.connected);
      expect(chat, 1);
      expect(count, 1);
      expect(state.chatHistoryNotifier.value, hasLength(1));
    });
  });
}

class _CountingApi extends OmniCastApi {
  _CountingApi() : super(config: const OmniCastConfig(hostUrl: 'http://127.0.0.1:1'));
  int getRoomCalls = 0;

  @override
  Future<Map<String, dynamic>?> getRoom(
    String roomId, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    getRoomCalls++;
    return null;
  }
}
