import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/server_pk_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(OmniCastClient, SignalingClient)> setUpClient() async {
    final signaling = SignalingClient(autoReconnect: false, heartbeatInterval: Duration.zero);
    final state = RoomState()..setSession(roomId: 'room-B', userId: 'viewer-B', role: UserRole.viewer, hostId: 'host-B');
    final client = OmniCastClient.custom(
      config: const OmniCastConfig(hostUrl: 'ws://127.0.0.1:1/ws'),
      roomState: state,
      signalingClient: signaling,
    );
    return (client, signaling);
  }

  testWidgets('eventBuilder restyles only the lines it returns; null keeps the default look', (tester) async {
    final (client, signaling) = await setUpClient();
    addTearDown(client.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: OmniCastLiveChat(
          client: client,
          eventBuilder: (context, e) => e.type == LiveChatEventType.gift
              ? Text('MY GIFT LINE ${e.userName} x${e.giftCount}', key: const ValueKey('mine'))
              : null,
        ),
      ),
    ));

    await signaling.handleRawMessage(ServerPkFixtures.chatInB); // a comment typed in the other room
    await signaling.handleRawMessage(ServerPkFixtures.giftInB);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const ValueKey('mine')), findsOneWidget, reason: 'the gift line is the app\'s');
    expect(find.textContaining('hello both rooms', findRichText: true), findsOneWidget, reason: 'the comment keeps the default look');
  });

  testWidgets('the chat widget stops listening when it leaves the screen', (tester) async {
    final (client, signaling) = await setUpClient();
    addTearDown(client.dispose);

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: OmniCastLiveChat(client: client))));
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    // Would throw "setState() called after dispose()" if the subscription had leaked.
    await signaling.handleRawMessage(ServerPkFixtures.chatInB);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });
}
