import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/fake_ws_channel.dart';

String _msg(String event, [Object? payload]) =>
    jsonEncode({'event': event, 'room_id': 'r', 'user_id': 'u', 'payload': payload});

void main() {
  group('FL-8: inbound messages are processed in arrival order', () {
    test('a 20 KB offer is delivered before the candidate that follows it', () async {
      final channel = FakeChannel();
      final client = SignalingClient(
        autoReconnect: false,
        heartbeatInterval: Duration.zero,
        channelFactory: (_) => channel,
      );
      await client.connect(wsUrl: 'ws://fake/ws');
      final seen = <String>[];
      final sub = client.onMessage.listen((m) => seen.add(m.event));

      final bigSdp = 'v=0\r\n${'a=x-padding:${'y' * 60}\r\n' * 330}';
      expect(bigSdp.length, greaterThan(20000));
      channel.incoming.add(_msg('sdp_offer', {'sdp': bigSdp, 'type': 'offer'}));
      channel.incoming.add(_msg('ice', {'candidate': 'candidate:1 1 udp 1 1.2.3.4 5 typ host'}));
      channel.incoming.add(_msg('chat', {'text': 'hi'}));

      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(seen.take(3).toList(), ['sdp_offer', 'ice', 'chat']);

      await sub.cancel();
      await client.dispose();
    });
  });

  group('FL-5: a silent WebSocket is detected', () {
    test('a channel that delivers nothing is torn down and the connection reported lost', () async {
      final channel = FakeChannel();
      final client = SignalingClient(
        autoReconnect: false,
        heartbeatInterval: const Duration(milliseconds: 100),
        channelFactory: (_) => channel,
      );
      await client.connect(wsUrl: 'ws://fake/ws');
      expect(client.isConnected, isTrue);
      expect(client.livenessTimeout, const Duration(milliseconds: 200));

      final lost = client.onConnectionStateChanged.firstWhere(
        (s) => s == ClientConnectionState.disconnected,
      );
      await lost.timeout(const Duration(seconds: 2));
      expect(client.isConnected, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(channel.closed, isTrue);
      await client.dispose();
    });

    test('a connection that keeps receiving stays up, and reconnects after a loss', () async {
      final channels = <FakeChannel>[];
      final client = SignalingClient(
        heartbeatInterval: const Duration(milliseconds: 100),
        channelFactory: (_) {
          final c = FakeChannel();
          channels.add(c);
          return c;
        },
      );
      await client.connect(wsUrl: 'ws://fake/ws');
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        channels.first.incoming.add(_msg('pong'));
      }
      expect(client.isConnected, isTrue, reason: 'traffic proves liveness');

      // Then silence: it is replaced by a new socket (auto-reconnect), not left half-open.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(channels.length, greaterThan(1));
      await client.dispose();
    });

    test('the server pong ping_timeout_ms lengthens the silence limit', () async {
      final channel = FakeChannel();
      final client = SignalingClient(
        autoReconnect: false,
        heartbeatInterval: const Duration(seconds: 1),
        channelFactory: (_) => channel,
      );
      await client.connect(wsUrl: 'ws://fake/ws');
      expect(client.livenessTimeout, const Duration(seconds: 2));
      await client.handleRawMessage(_msg('pong', {'ping_timeout_ms': 15000}));
      expect(client.livenessTimeout, const Duration(seconds: 15));
      await client.dispose();
    });

    test('notifyNetworkChanged replaces the socket at once', () async {
      final channels = <FakeChannel>[];
      final client = SignalingClient(
        heartbeatInterval: Duration.zero,
        channelFactory: (_) {
          final c = FakeChannel();
          channels.add(c);
          return c;
        },
      );
      await client.connect(wsUrl: 'ws://fake/ws');
      client.notifyNetworkChanged();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(channels.length, 2);
      expect(channels.first.closed, isTrue);
      expect(client.isConnected, isTrue);
      await client.dispose();
    });
  });
}
