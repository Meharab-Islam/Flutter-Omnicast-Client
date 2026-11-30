import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

/// Records what the SDK sends over the WebSocket.
class _Recorder {
  late final HttpServer _http;
  final List<Map<String, dynamic>> received = [];
  final List<WebSocket> sockets = [];
  Uri get uri => Uri.parse('ws://127.0.0.1:${_http.port}/ws');

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _http.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      sockets.add(ws);
      ws.listen((d) {
        if (d is String) received.add(jsonDecode(d) as Map<String, dynamic>);
      }, onError: (_) {});
    });
  }

  Future<void> stop() async {
    for (final s in sockets) {
      await s.close().catchError((_) {});
    }
    await _http.close(force: true);
  }
}

OmniCastClient _client({OmniCastGiftHandler? handler, SignalingClient? signaling, RoomState? state}) {
  final s = state ??
      (RoomState()..setSession(roomId: 'room-A', userId: 'viewer-1', role: UserRole.viewer, hostId: 'host-A'));
  return OmniCastClient.custom(
    config: OmniCastConfig(hostUrl: 'ws://127.0.0.1:1/ws', giftHandler: handler),
    roomState: s,
    signalingClient: signaling ?? SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);

  group('your backend handles the gift', () {
    test('the handler gets a typed request; the SDK sends nothing over the WebSocket', () async {
      final server = _Recorder();
      await server.start();
      addTearDown(server.stop);
      final signaling = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
      await signaling.connect(wsUrl: server.uri.toString(), token: 'jwt');

      GiftRequest? seen;
      final client = _client(
        signaling: signaling,
        handler: (r) {
          seen = r;
          return const GiftResult.ok();
        },
      );

      final outcomes = <GiftOutcome>[];
      final sub = client.onGiftOutcome.listen(outcomes.add);
      final result = await client.sendGiftRequest(giftId: 'rose', giftName: 'Rose', coinPrice: 5, amount: 3);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await sub.cancel();

      expect(result.success, isTrue);
      expect(seen, isNotNull);
      expect(seen!.giftId, 'rose');
      expect(seen!.roomId, 'room-A');
      expect(seen!.senderId, 'viewer-1');
      expect(seen!.targetUserId, 'host-A', reason: 'defaults to the room host');
      expect(seen!.totalCoins, 15);
      expect(seen!.transactionId, startsWith('tx_'));
      expect(seen!.toJson()['coins'], 15);
      expect(seen!.toJson()['transaction_id'], seen!.transactionId);
      expect(outcomes.single.success, isTrue);
      expect(server.received.where((m) => m['event'] == 'gift'), isEmpty, reason: 'the backend credits it, not the app');
      await client.dispose();
    });

    test('an async handler is awaited, and isSendingGift is true meanwhile', () async {
      final gate = Completer<GiftResult>();
      final client = _client(handler: (r) => gate.future);
      final flags = <bool>[];
      client.isSendingGift.addListener(() => flags.add(client.isSendingGift.value));

      final pending = client.sendGiftRequest(giftId: 'rose', coinPrice: 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(client.isSendingGift.value, isTrue);
      gate.complete(const GiftResult.ok());
      expect((await pending).success, isTrue);
      expect(client.isSendingGift.value, isFalse);
      expect(flags, [true, false]);
      await client.dispose();
    });

    test('a refusal from the backend reaches the UI as a failure with the backend\'s message and code', () async {
      final client = _client(handler: (r) => const GiftResult.failed('Not enough coins', code: 'insufficient_coins'));
      final r = await client.sendGiftRequest(giftId: 'dragon', coinPrice: 500);
      expect(r.success, isFalse);
      expect(r.message, 'Not enough coins');
      expect(r.code, 'insufficient_coins');
      expect(r.retryable, isFalse);
      await client.dispose();
    });

    test('a throwing handler is a retryable failure, never an exception', () async {
      final client = _client(handler: (r) => throw const SocketException('offline'));
      final r = await client.sendGiftRequest(giftId: 'rose', coinPrice: 1);
      expect(r.success, isFalse);
      expect(r.retryable, isTrue);
      expect(r.code, 'handler_error');
      await client.dispose();
    });

    test('a handler that never answers times out as retryable', () async {
      final client = _client(handler: (r) => Completer<GiftResult>().future);
      final outcome = await client.interaction.submitGift(
        giftId: 'rose',
        coinPrice: 1,
        timeout: const Duration(milliseconds: 100),
      );
      expect(outcome.result.code, 'timeout');
      expect(outcome.result.retryable, isTrue);
      await client.dispose();
    });

    test('a double tap on the same purchase is sent once; a retry reuses the transaction id', () async {
      final seen = <String>[];
      var calls = 0;
      final gate = Completer<GiftResult>();
      final client = _client(handler: (r) {
        seen.add(r.transactionId);
        calls++;
        return calls == 1 ? gate.future : const GiftResult.ok();
      });

      final first = client.submitGift(giftId: 'rose', coinPrice: 1, transactionId: 'order-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final second = await client.submitGift(giftId: 'rose', coinPrice: 1, transactionId: 'order-1');
      expect(second.result.code, 'in_progress');
      expect(seen, ['order-1'], reason: 'the second tap never reached the backend');

      gate.complete(const GiftResult.failed('busy', retryable: true));
      final failed = await first;
      expect(failed.success, isFalse);

      final retried = await client.retryGift(failed.request);
      expect(retried.success, isTrue);
      expect(seen, ['order-1', 'order-1'], reason: 'the retry is the same purchase');
      await client.dispose();
    });

    test('the handler can be set later, e.g. after login', () async {
      final client = _client();
      expect(client.giftHandler, isNull);
      client.giftHandler = (r) => const GiftResult.ok(message: 'later');
      expect((await client.sendGiftRequest(giftId: 'rose', coinPrice: 1)).message, 'later');
      await client.dispose();
    });

    test('in a PK battle the gift can be addressed to the opponent host', () async {
      GiftRequest? seen;
      final client = _client(handler: (r) {
        seen = r;
        return const GiftResult.ok();
      });
      await client.sendGiftRequest(giftId: 'rose', coinPrice: 1, targetUserId: 'host-B');
      expect(seen!.targetUserId, 'host-B');
      await client.dispose();
    });

    test('bad calls fail cleanly', () async {
      final outside = _client(state: RoomState());
      expect((await outside.sendGiftRequest(giftId: 'rose')).code, 'not_in_room');
      await outside.dispose();
      final client = _client();
      expect((await client.sendGiftRequest(giftId: 'rose', amount: 0)).code, 'invalid_amount');
      await client.dispose();
    });
  });

  group('without a handler (development)', () {
    test('the gift goes over the WebSocket with coins, target and transaction id', () async {
      final server = _Recorder();
      await server.start();
      addTearDown(server.stop);
      final signaling = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
      await signaling.connect(wsUrl: server.uri.toString(), token: 'jwt');
      final client = _client(signaling: signaling);

      final r = await client.sendGiftRequest(giftId: 'rose', coinPrice: 5, amount: 2, transactionId: 'order-9');
      expect(r.success, isTrue);
      final end = DateTime.now().add(const Duration(seconds: 3));
      while (!server.received.any((m) => m['event'] == 'gift') && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final p = server.received.firstWhere((m) => m['event'] == 'gift')['payload'] as Map<String, dynamic>;
      expect(p['coins'], 10);
      expect(p['transaction_id'], 'order-9');
      expect(p['target_host_id'], 'host-A');
      await client.dispose();
    });
  });

  group('the gift sheet', () {
    Future<void> openSheet(WidgetTester tester, OmniCastClient client, Widget Function(OmniCastClient) build) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) {
        return ElevatedButton(
          onPressed: () => showModalBottomSheet(context: context, isScrollControlled: true, builder: (_) => build(client)),
          child: const Text('open'),
        );
      }))));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('sends through the backend handler and closes on success', (tester) async {
      GiftRequest? seen;
      final client = _client(handler: (r) {
        seen = r;
        return const GiftResult.ok();
      });
      GiftOutcome? reported;
      await openSheet(tester, client, (c) => OmniCastGiftingBottomSheet(client: c, onResult: (o) => reported = o));

      await tester.tap(find.text('Heart'));
      await tester.pump();
      await tester.tap(find.text('Send Gift (5 Coins)'));
      await tester.pumpAndSettle();

      expect(seen!.giftId, 'heart');
      expect(seen!.coinPrice, 5);
      expect(seen!.targetUserId, 'host-A');
      expect(reported!.success, isTrue);
      expect(find.text('Send Gift (5 Coins)'), findsNothing, reason: 'the sheet closed');
      await client.dispose();
    });

    testWidgets('a failure stays visible and Retry sends the same transaction again', (tester) async {
      final ids = <String>[];
      var n = 0;
      final client = _client(handler: (r) {
        ids.add(r.transactionId);
        return ++n == 1 ? const GiftResult.failed('Server busy, try again', retryable: true) : const GiftResult.ok();
      });
      await openSheet(tester, client, (c) => OmniCastGiftingBottomSheet(client: c));

      await tester.tap(find.text('Send Gift (1 Coins)'));
      await tester.pumpAndSettle();
      expect(find.text('Server busy, try again'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(ids, hasLength(2));
      expect(ids[1], ids[0], reason: 'the retry must be the same purchase');
      expect(find.text('Send Gift (1 Coins)'), findsNothing, reason: 'closed after the successful retry');
      await client.dispose();
    });

    testWidgets('a non-retryable failure shows the reason without a Retry button', (tester) async {
      final client = _client(handler: (r) => const GiftResult.failed('Not enough coins'));
      await openSheet(tester, client, (c) => OmniCastGiftingBottomSheet(client: c));
      await tester.tap(find.text('Send Gift (1 Coins)'));
      await tester.pumpAndSettle();
      expect(find.text('Not enough coins'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      await client.dispose();
    });

    testWidgets('texts, theme and every part can be replaced', (tester) async {
      GiftRequest? seen;
      final client = _client(handler: (r) {
        seen = r;
        return const GiftResult.ok();
      });
      await openSheet(
        tester,
        client,
        (c) => OmniCastGiftingBottomSheet(
          client: c,
          gifts: const [
            VirtualGiftItem(id: 'g1', name: 'Gulab', emoji: '🌹', coinPrice: 10),
            VirtualGiftItem(id: 'g2', name: 'Chand', emoji: '🌙', coinPrice: 50),
          ],
          labels: const OmniCastGiftSheetLabels(title: 'উপহার পাঠান', send: '{price} কয়েন পাঠান'),
          theme: const OmniCastGiftSheetTheme(backgroundColor: Colors.black),
          itemBuilder: (context, gift, selected, select) => InkWell(
            key: ValueKey('mine-${gift.id}'),
            onTap: select,
            child: Text('my ${gift.name} ${selected ? '*' : ''}'),
          ),
          sendButtonBuilder: (context, s) => TextButton(
            key: const ValueKey('my-send'),
            onPressed: s.onSend,
            child: Text('GO: ${s.label}'),
          ),
        ),
      );

      expect(find.text('উপহার পাঠান'), findsOneWidget);
      expect(find.byKey(const ValueKey('mine-g1')), findsOneWidget);
      expect(find.text('Send Gift (1 Coins)'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('mine-g2')));
      await tester.pump();
      expect(find.text('GO: 50 কয়েন পাঠান'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('my-send')));
      await tester.pumpAndSettle();
      expect(seen!.giftId, 'g2');
      expect(seen!.item!.name, 'Chand');
      await client.dispose();
    });

    testWidgets('in a PK battle the user picks the host, and the choice is in the request', (tester) async {
      GiftRequest? seen;
      final state = RoomState()
        ..setSession(roomId: 'room-A', userId: 'viewer-1', role: UserRole.viewer, hostId: 'host-A')
        ..updatePKBattle(PKBattleInfo(
          battleId: 'b',
          hostRoomId: 'room-A',
          hostUserId: 'host-A',
          opponentRoomId: 'room-B',
          opponentUserId: 'host-B',
          opponentDisplayName: 'Bob',
          startedAt: DateTime.now(),
        ));
      final client = _client(state: state, handler: (r) {
        seen = r;
        return const GiftResult.ok();
      });
      await openSheet(tester, client, (c) => OmniCastGiftingBottomSheet(client: c));

      expect(find.text('Support Bob'), findsWidgets);
      await tester.tap(find.text('Support Bob').first);
      await tester.pump();
      await tester.tap(find.text('Send to Support Bob'));
      await tester.pumpAndSettle();
      expect(seen!.targetUserId, 'host-B');
      await client.dispose();
    });

    testWidgets('apps that still use onSendGift keep working', (tester) async {
      final calls = <List<Object?>>[];
      final client = _client();
      await openSheet(
        tester,
        client,
        (c) => OmniCastGiftingBottomSheet(
          client: c,
          sendOverWebSocket: false,
          onSendGift: (String id, String name, int price, int amount, {String? targetUserId}) {
            calls.add([id, name, price, amount, targetUserId]);
          },
        ),
      );
      await tester.tap(find.text('Send Gift (1 Coins)'));
      await tester.pumpAndSettle();
      expect(calls.single, ['rose', 'Rose', 1, 1, 'host-A']);
      await client.dispose();
    });
  });
}
