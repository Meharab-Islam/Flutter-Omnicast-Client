import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart'
    show debugOnRebuildDirtyWidget, debugPrintRebuildDirtyWidgets;
import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'chat, gifts and viewer joins do not rebuild the stage; a seat change does',
    (tester) async {
      final client = OmniCastClient.custom(
        config: OmniCastConfig.fromServer(
          serverUrl: '127.0.0.1:8080',
          apiKey: 'k',
        ),
      );
      addTearDown(client.dispose);
      client.state.syncRoomInfo({'room_id': 'r1', 'host_id': 'host-1'});

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: OmniCastDynamicStage(client: client)),
        ),
      );

      var stageRebuilds = 0;
      debugPrintRebuildDirtyWidgets = true;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        if (element.widget.runtimeType.toString().startsWith(
          '_SelectiveRebuild',
        ))
          stageRebuilds++;
      };

      try {
        for (var i = 0; i < 20; i++) {
          client.state.addChatMessage(
            ChatMessage(
              id: 'm$i',
              senderId: 'u$i',
              senderName: 'User $i',
              text: 'hello $i',
              timestamp: DateTime.now(),
            ),
          );
          client.state.addParticipant(
            OmniCastParticipant(
              userId: 'viewer-$i',
              displayName: 'Viewer $i',
              joinedAt: DateTime.now(),
            ),
          );
          await tester.pump();
        }
        expect(
          stageRebuilds,
          0,
          reason: 'chat and viewer traffic must not touch the stage',
        );

        client.state.syncRoomInfo({
          'room_id': 'r1',
          'host_id': 'host-1',
          'active_seats': {'1': 'user-bob'},
        });
        await tester.pump();
        expect(
          stageRebuilds,
          greaterThan(0),
          reason: 'a co-host taking a seat must update the stage',
        );
      } finally {
        debugPrintRebuildDirtyWidgets = false;
        debugOnRebuildDirtyWidget = null;
      }
    },
  );
}
