import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnicast_client/omnicast_client.dart';

String fakeSdp(String ufrag) =>
    'v=0\r\no=- 1 1 IN IP4 0.0.0.0\r\ns=-\r\nt=0 0\r\na=ice-ufrag:$ufrag\r\n';

String fakeCandidate(String ufrag) =>
    'candidate:1 1 udp 2113937151 10.0.0.1 5000 typ host generation 0 ufrag $ufrag network-id 1';

/// A PeerConnection that models just the signaling state machine and records every call in [log].
class FakePeerConnection extends Fake implements RTCPeerConnection {
  RTCSignalingState state = RTCSignalingState.RTCSignalingStateStable;
  RTCSessionDescription? remote;
  final log = <String>[];

  /// When set, setRemoteDescription waits for it (to prove that other work queues behind it).
  Completer<void>? holdRemote;
  Object? createOfferError;

  /// When set, setRemoteDescription of an offer throws it (a server offer the platform rejects).
  Object? setRemoteOfferError;

  @override
  Future<RTCSignalingState?> getSignalingState() async => state;

  @override
  Future<RTCSessionDescription?> getRemoteDescription() async => remote;

  @override
  Future<RTCSessionDescription> createOffer([Map<String, dynamic>? constraints]) async {
    if (createOfferError != null) throw createOfferError!;
    return RTCSessionDescription(fakeSdp('LOCAL'), 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([Map<String, dynamic>? constraints]) async =>
      RTCSessionDescription(fakeSdp('LOCAL'), 'answer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    log.add('local:${description.type}');
    switch (description.type) {
      case 'offer':
        state = RTCSignalingState.RTCSignalingStateHaveLocalOffer;
      case 'rollback':
      case 'answer':
        state = RTCSignalingState.RTCSignalingStateStable;
    }
  }

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    log.add('remote:${description.type}');
    if (description.type == 'offer' && setRemoteOfferError != null) throw setRemoteOfferError!;
    if (holdRemote != null) await holdRemote!.future;
    remote = description;
    state = description.type == 'offer'
        ? RTCSignalingState.RTCSignalingStateHaveRemoteOffer
        : RTCSignalingState.RTCSignalingStateStable;
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    log.add('candidate:${WebRTCManager.candidateUfrag(candidate.candidate)}');
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}
