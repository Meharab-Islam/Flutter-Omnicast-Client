import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

import 'fixtures/fake_peer_connection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePeerConnection pc;
  late WebRTCManager rtc;
  late int reoffers;

  setUp(() {
    pc = FakePeerConnection();
    rtc = WebRTCManager(mediaStreamManager: MediaStreamManager())..debugSetPeerConnection(pc);
    reoffers = 0;
    rtc.onOwnOfferRolledBack = () async => reoffers++;
  });

  tearDown(() async => rtc.dispose());

  group('FL-1: glare is resolved with a rollback', () {
    test('a server offer during have-local-offer: rollback, then answer at once', () async {
      pc.state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;

      final answer = await rtc
          .handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'})
          .timeout(const Duration(seconds: 1));

      expect(answer.type, 'answer');
      expect(pc.log, ['local:rollback', 'remote:offer', 'local:answer']);
      expect(rtc.ownOfferRolledBack, isTrue);
    });

    test('ordering A: the server answers our replayed offer first -> that answer is dropped and a new offer is made', () async {
      pc.state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'});
      expect(reoffers, 0, reason: 'not before the stale answer or the grace period');

      await rtc.handleRemoteAnswer({'sdp': fakeSdp('SRV'), 'type': 'answer'});

      expect(reoffers, 1);
      expect(pc.log.where((e) => e == 'remote:answer'), isEmpty, reason: 'a stale answer must not be applied');
      expect(rtc.ownOfferRolledBack, isFalse);
    });

    test('ordering B: no answer ever arrives -> the new offer is made after the grace period, once', () async {
      rtc.rollbackReofferGrace = const Duration(milliseconds: 80);
      pc.state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'});

      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(reoffers, 1);
      // a late stale answer afterwards does not re-offer a second time
      await rtc.handleRemoteAnswer({'sdp': fakeSdp('SRV'), 'type': 'answer'});
      expect(reoffers, 1);
    });

    test('the server offer fails after our offer was rolled back -> we still offer again', () async {
      rtc.rollbackReofferGrace = const Duration(milliseconds: 80);
      pc.state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      pc.setRemoteOfferError = StateError('rejected by the platform');

      await expectLater(
        rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'}),
        throwsA(isA<StateError>()),
      );
      expect(pc.log, ['local:rollback', 'remote:offer']);

      // Nothing answers the rolled-back offer (the server is still waiting for the answer to its own): without the
      // fallback what that offer carried would be lost.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(reoffers, 1);
      expect(rtc.ownOfferRolledBack, isFalse);
    });

    test('no glare: a stable connection is answered without a rollback', () async {
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'});
      expect(pc.log, ['remote:offer', 'local:answer']);
      expect(rtc.ownOfferRolledBack, isFalse);
      expect(reoffers, 0);
    });
  });

  group('FL-9: ICE candidates are serialized with SDP', () {
    test('a candidate arriving during setRemoteDescription waits for it', () async {
      pc.holdRemote = Completer<void>();
      final answerFuture = rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final candidateFuture = rtc.addRemoteCandidate({'candidate': fakeCandidate('SRV'), 'sdpMid': '0', 'sdpMLineIndex': 0});
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(pc.log, ['remote:offer'], reason: 'the candidate must not run inside the description change');
      pc.holdRemote!.complete();
      await answerFuture;
      await candidateFuture;
      expect(pc.log, ['remote:offer', 'local:answer', 'candidate:SRV']);
    });

    test('a candidate of another ufrag is buffered until its description arrives', () async {
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('AAA'), 'type': 'offer'});
      pc.log.clear();

      await rtc.addRemoteCandidate({'candidate': fakeCandidate('BBB'), 'sdpMid': '0', 'sdpMLineIndex': 0});
      await rtc.addRemoteCandidate({'candidate': fakeCandidate('AAA'), 'sdpMid': '0', 'sdpMLineIndex': 0});
      expect(pc.log, ['candidate:AAA']);

      // The next description (an ICE restart) carries the new ufrag: the held candidate is applied then.
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('BBB'), 'type': 'offer'});
      expect(pc.log.where((e) => e.startsWith('candidate:')).toList(), ['candidate:AAA', 'candidate:BBB']);
    });

    test('candidates before any remote description are held and applied after it', () async {
      await rtc.addRemoteCandidate({'candidate': fakeCandidate('SRV'), 'sdpMid': '0', 'sdpMLineIndex': 0});
      expect(pc.log, isEmpty);
      await rtc.handleRemoteOfferAndCreateAnswer({'sdp': fakeSdp('SRV'), 'type': 'offer'});
      expect(pc.log, ['remote:offer', 'candidate:SRV', 'local:answer']);
    });
  });

  group('FL-15: negotiation failures are typed', () {
    test('createAndSetLocalOffer throws negotiationFailed', () async {
      pc.createOfferError = StateError('no media');
      await expectLater(
        rtc.createAndSetLocalOffer(),
        throwsA(isA<OmniCastException>().having((e) => e.code, 'code', OmniCastErrorCode.negotiationFailed)),
      );
    });

    test('waitForFirstAnswer completes on the first applied answer', () async {
      pc.state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      final waiting = rtc.waitForFirstAnswer(timeout: const Duration(seconds: 1));
      await rtc.handleRemoteAnswer({'sdp': fakeSdp('SRV'), 'type': 'answer'});
      await waiting;
    });
  });
}
