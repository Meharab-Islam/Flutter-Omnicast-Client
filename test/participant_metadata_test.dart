import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omnicast_client/omnicast_client.dart';

String _event(String event, Map<String, dynamic> payload, {String userId = 'srv'}) =>
    jsonEncode({'event': event, 'room_id': 'r1', 'user_id': userId, 'payload': payload});

// The whole frame the server broadcasts for a join: the identity fields sit on the envelope as well as in the payload.
String _join(String id, {Map<String, dynamic>? meta, String role = 'viewer'}) => jsonEncode({
  'event': 'user_joined',
  'room_id': 'r1',
  'user_id': id,
  'display_name': 'Rafi',
  'avatar_url': 'https://cdn/a.png',
  'role': role,
  'total_viewers': 5,
  'payload': _serverJoin(id, meta: meta),
});

// What the server broadcasts when somebody joins (internal/signaling/room_manager.go).
Map<String, dynamic> _serverJoin(String id, {Map<String, dynamic>? meta}) => {
  'event': 'user_joined',
  'room_id': 'r1',
  'user_id': id,
  'display_name': 'Rafi',
  'avatar_url': 'https://cdn/a.png',
  'role': 'viewer',
  'total_viewers': 5,
  'participant': {
    'user_id': id,
    'display_name': 'Rafi',
    'avatar_url': 'https://cdn/a.png',
    'role': 'viewer',
    'metadata': meta ?? {'package': 'diamond', 'coins': 1200, 'entry_effect': {'anim': 'lion', 'ms': 3000}},
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  group('OmniCastParticipant', () {
    test('reads name, avatar and metadata from the server join event (nested participant)', () {
      final p = OmniCastParticipant.fromJson(_serverJoin('u9'));
      expect(p.userId, 'u9');
      expect(p.displayName, 'Rafi');
      expect(p.avatarUrl, 'https://cdn/a.png');
      expect(p.meta<String>('package'), 'diamond');
      expect(p.meta<int>('coins'), 1200);
      expect(p.meta<double>('coins'), 1200.0);
      expect(p.meta<Map<String, dynamic>>('entry_effect')?['anim'], 'lion');
      expect(p.meta<String>('missing'), isNull);
      expect(p.meta<int>('package'), isNull, reason: 'a value of another type is null, not an exception');
    });

    test('a flat payload (an older server or a relayed client event) still works', () {
      final p = OmniCastParticipant.fromJson({
        'user_id': 'u1',
        'display_name': 'Flat',
        'metadata': {'level': 7},
      });
      expect(p.displayName, 'Flat');
      expect(p.meta<int>('level'), 7);
    });
  });

  group('live room events', () {
    late OmniCastClient client;
    setUp(() {
      client = OmniCastClient.custom(
        config: OmniCastConfig.fromServer(serverUrl: '127.0.0.1:8080', apiKey: 'k'),
      );
    });
    tearDown(() => client.dispose());

    test('a joiner arrives with name, package, coins and entry effect: no API call needed', () async {
      final joined = <OmniCastParticipant>[];
      final sub = client.onParticipantJoined.listen(joined.add);
      await client.signaling.handleRawMessage(_join('u9'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await sub.cancel();

      expect(joined, hasLength(1));
      expect(joined.single.displayName, 'Rafi');
      expect(joined.single.meta<int>('coins'), 1200);
      expect(joined.single.meta<Map<String, dynamic>>('entry_effect')?['anim'], 'lion');
      expect(client.activeViewersList.value.single.meta<String>('package'), 'diamond');
    });

    test('a live update changes the participant everywhere and is announced', () async {
      await client.signaling.handleRawMessage(_join('u9'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final updates = <OmniCastParticipant>[];
      final sub = client.onParticipantUpdated.listen(updates.add);
      await client.signaling.handleRawMessage(_event('user_metadata_update', {
        'user_id': 'u9',
        'metadata': {'package': 'diamond', 'coins': 90},
        'patch': {'coins': 90},
      }, userId: 'u9'));
      await sub.cancel();

      expect(updates.single.meta<int>('coins'), 90);
      expect(client.activeViewersList.value.single.meta<int>('coins'), 90);
      expect(client.state.viewers.single.meta<int>('coins'), 90);
    });

    test('an update for somebody we do not know changes nothing and throws nothing', () async {
      await client.signaling.handleRawMessage(_event('user_metadata_update', {
        'user_id': 'ghost',
        'metadata': {'coins': 1},
      }, userId: 'ghost'));
      expect(client.activeViewersList.value, isEmpty);
    });

    test('updateMyMetadata needs a room and refuses what the server would refuse', () {
      expect(() => client.updateMyMetadata({'coins': 1}), throwsStateError);

      client.state.setSession(roomId: 'r1', userId: 'me', role: UserRole.viewer);
      expect(
        () => client.updateMyMetadata({'blob': 'x' * 5000}),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.invalidMetadata)),
      );
      expect(
        () => client.updateMyMetadata({for (var i = 0; i < 40; i++) 'k$i': i}),
        throwsA(isA<OmniCastException>()),
      );
    });
  });

  test('updateMyMetadata sends a patch to the server and shows it locally at once', () async {
    final http_ = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final received = <Map<String, dynamic>>[];
    http_.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((d) {
        if (d is String) received.add(jsonDecode(d) as Map<String, dynamic>);
      });
    });
    final client = OmniCastClient.custom(
      config: OmniCastConfig.fromServer(serverUrl: 'http://127.0.0.1:${http_.port}', apiKey: 'k'),
    );
    await client.signaling.connect(wsUrl: 'ws://127.0.0.1:${http_.port}/ws', token: 'jwt');
    client.state.setSession(roomId: 'r1', userId: 'me', role: UserRole.viewer);
    client.state.addParticipant(OmniCastParticipant(
      userId: 'me',
      displayName: 'Me',
      joinedAt: DateTime.now(),
      metadata: const {'coins': 100, 'package': 'gold'},
    ));

    final updated = <OmniCastParticipant>[];
    final sub = client.onParticipantUpdated.listen(updated.add);
    client.updateMyMetadata({'coins': 60, 'package': null});
    await Future<void>.delayed(Duration.zero); // broadcast streams deliver on a microtask
    await sub.cancel();

    final end = DateTime.now().add(const Duration(seconds: 3));
    while (received.where((m) => m['event'] == 'user_metadata_update').isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final sent = received.firstWhere((m) => m['event'] == 'user_metadata_update');
    expect(sent['payload']['metadata'], {'coins': 60, 'package': null}, reason: 'the wire carries the patch');
    expect(updated.single.metadata, {'coins': 60}, reason: 'locally: merged, null removed');

    await client.dispose();
    await http_.close(force: true);
  });

  roomMetadataTests();

  group('trusted metadata', () {
    test('goes into the token request, so the server signs it', () async {
      expect(
        const OmniCastTokenRequest(userId: 'u', role: 'viewer', metadata: {'package': 'diamond'}).toJson()['metadata'],
        {'package': 'diamond'},
      );
      expect(const OmniCastTokenRequest(userId: 'u', role: 'viewer').toJson().containsKey('metadata'), isFalse);

      Map<String, dynamic>? sentBody;
      final api = OmniCastApi(
        config: OmniCastConfig.fromServer(serverUrl: 'media.example.com', apiKey: 'k', apiSecret: 's'),
        client: MockClient((req) async {
          sentBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({'status': 'success', 'token': 'jwt', 'user_id': 'u'}), 200);
        }),
      );
      await api.fetchToken(const OmniCastTokenRequest(userId: 'u', role: 'viewer', metadata: {'coins': 5}));
      expect(sentBody!['metadata'], {'coins': 5});
    });

    test('the server error code maps to invalidMetadata', () {
      expect(OmniCastError.codeFromServer('metadata_invalid'), OmniCastErrorCode.invalidMetadata);
    });
  });
}

void roomMetadataTests() {
  group('room owner metadata', () {
    late OmniCastClient client;
    setUp(() {
      client = OmniCastClient.custom(
        config: OmniCastConfig.fromServer(serverUrl: '127.0.0.1:8080', apiKey: 'k'),
      );
    });
    tearDown(() => client.dispose());

    test('the room snapshot carries the owner metadata, and live updates change it', () async {
      await client.signaling.handleRawMessage(jsonEncode({
        'event': 'room_info_sync',
        'room_id': 'r1',
        'user_id': 'srv',
        'payload': {
          'room_id': 'r1',
          'host_id': 'h1',
          'room_metadata': {'title': 'Friday night', 'tags': ['music']},
          'participants': [
            {'user_id': 'h1', 'display_name': 'Host', 'role': 'host', 'metadata': {'package': 'gold'}},
            {'user_id': 'v1', 'display_name': 'Viewer', 'role': 'viewer'},
          ],
        },
      }));
      expect(client.roomMetadata.value['title'], 'Friday night');
      expect(client.hostProfile.value?.displayName, 'Host');
      expect(client.hostProfile.value?.meta<String>('package'), 'gold');
      expect(client.activeViewersList.value.map((p) => p.userId), ['v1'], reason: 'the host is not part of the audience');

      await client.signaling.handleRawMessage(jsonEncode({
        'event': 'room_metadata_update',
        'room_id': 'r1',
        'user_id': 'h1',
        'payload': {'room_id': 'r1', 'metadata': {'title': 'Saturday'}, 'patch': {'title': 'Saturday', 'tags': null}},
      }));
      expect(client.roomMetadata.value, {'title': 'Saturday'});
    });

    test('only the owner can change room metadata, and size is checked before sending', () {
      client.state.setSession(roomId: 'r1', userId: 'viewer', role: UserRole.viewer);
      expect(() => client.updateRoomMetadata({'title': 'x'}), throwsStateError);

      client.state.setSession(roomId: 'r1', userId: 'host', role: UserRole.host);
      expect(
        () => client.updateRoomMetadata({'blob': 'x' * 3000}),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.invalidMetadata)),
      );
    });

    test('a room list entry carries the metadata', () {
      final room = RoomModel.fromJson({
        'room_id': 'r1',
        'room_name': 'Friday',
        'host_id': 'h1',
        'metadata': {'cover': 'https://cdn/c.png'},
      });
      expect(room.metadata['cover'], 'https://cdn/c.png');
    });
  });
}
