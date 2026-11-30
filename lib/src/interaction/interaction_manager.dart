import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import '../gifts/gift_models.dart';
import '../models/interaction_models.dart';
import '../utils/omnicast_logger.dart';
import '../models/signaling_message.dart';
import '../signaling/signaling_client.dart';
import '../state/room_state.dart';

/// Manages live interactions (chat, gifts, balance updates) and exposes both
/// pure [Stream]s and atomic [ValueNotifier]s for headless UI composition.
class InteractionManager {
  final SignalingClient _signalingClient;
  final RoomState _roomState;

  // Granular atomic ValueNotifiers for headless UI reactivity
  final ValueNotifier<int> userBalanceNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> hostCoinBalanceNotifier = ValueNotifier<int>(0);
  final ValueNotifier<GiftEvent?> latestGiftNotifier =
      ValueNotifier<GiftEvent?>(null);

  /// True while a gift handed to [sendGiftRequest] is waiting for your backend (disable your send button on it).
  final ValueNotifier<bool> isSendingGiftNotifier = ValueNotifier<bool>(false);

  /// How gifts are sent: your backend call. Null = over the WebSocket (development servers only).
  OmniCastGiftHandler? giftHandler;

  final _giftOutcomeController = StreamController<GiftOutcome>.broadcast();
  final Set<String> _giftsInFlight = <String>{};
  bool _disposed = false;

  /// Every gift attempt made through [sendGiftRequest], with how it ended.
  Stream<GiftOutcome> get onGiftOutcome => _giftOutcomeController.stream;

  // Pure Streams
  final _chatController = StreamController<ChatMessage>.broadcast();
  final _giftReceivedController = StreamController<GiftEvent>.broadcast();
  final _balanceUpdatedController = StreamController<BalanceUpdate>.broadcast();

  InteractionManager({
    required SignalingClient signalingClient,
    required RoomState roomState,
  }) : _signalingClient = signalingClient,
       _roomState = roomState {
    _bindStreams();
    _bindStateNotifiers();
  }

  // Pure Stream Getters
  Stream<ChatMessage> get chatStream => _chatController.stream;
  Stream<ChatMessage> get onChat => _chatController.stream;
  Stream<GiftEvent> get giftStream => _giftReceivedController.stream;
  Stream<GiftEvent> get onGift => _giftReceivedController.stream;
  Stream<GiftEvent> get onGiftReceived => _giftReceivedController.stream;
  Stream<BalanceUpdate> get onBalanceUpdated =>
      _balanceUpdatedController.stream;
  Stream<BalanceUpdate> get balanceStream => _balanceUpdatedController.stream;

  void _bindStateNotifiers() {
    _roomState.addListener(_syncInteractionNotifiers);
  }

  void _syncInteractionNotifiers() {
    if (userBalanceNotifier.value != _roomState.userCoinBalance) {
      userBalanceNotifier.value = _roomState.userCoinBalance;
    }
    if (hostCoinBalanceNotifier.value != _roomState.hostCoinBalance) {
      hostCoinBalanceNotifier.value = _roomState.hostCoinBalance;
    }
  }

  void _bindStreams() {
    _signalingClient.onChat.listen((chat) {
      // The server echoes a comment to its sender too (and to the opponent room during a PK battle): show it once.
      if (!_rememberChat(chat)) return;
      _chatController.add(chat);
    });

    _signalingClient.onGift.listen((gift) {
      latestGiftNotifier.value = gift;
      _giftReceivedController.add(gift);
      _roomState.processGift(gift);
    });

    _signalingClient.onMessage.listen((msg) {
      if (msg.event == SignalingEvents.balanceUpdate &&
          msg.payload is Map<String, dynamic>) {
        final update = BalanceUpdate.fromJson(
          msg.payload as Map<String, dynamic>,
        );
        _balanceUpdatedController.add(update);
        _roomState.updateBalance(update);
      }
    });
  }

  final Set<String> _chatKeys = <String>{};

  /// Remembers a comment; false when it was already seen.
  bool _rememberChat(ChatMessage m) {
    if (m.id.isEmpty) return true;
    if (_chatKeys.length > 400) _chatKeys.clear();
    return _chatKeys.add('${m.senderId}|${m.id}');
  }

  /// Sends a real-time chat message to the room.
  void sendChat(String text) {
    if (!_roomState.isInRoom) return;

    final msg = ChatMessage(
      id: '${_roomState.userId}_${DateTime.now().microsecondsSinceEpoch}',
      senderId: _roomState.userId!,
      senderName: _roomState.userId!,
      text: text,
      timestamp: DateTime.now(),
    );

    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.chat,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        payload: msg.toJson(),
      ),
    );

    _rememberChat(msg);
    _chatController.add(msg);
    _roomState.addChatMessage(msg);
  }

  /// Sends a gift to the room host or a specific co-host [targetUserId], with optional [giftSoundUrl] and [giftIconUrl].
  ///
  /// Returns the `transaction_id` that identifies this gift on the wire. Reuse the same [transactionId] when retrying
  /// the same purchase: the server credits a transaction id once. Returns an empty string when not in a room.
  String sendGift({
    required String giftId,
    required int amount,
    String? targetUserId,
    String giftName = 'Gift',
    String? giftIconUrl,
    String? giftSoundUrl,
    int coinValue = 0,
    String? transactionId,
  }) {
    if (!_roomState.isInRoom) return '';

    final txId = (transactionId != null && transactionId.isNotEmpty)
        ? transactionId
        : newTransactionId();
    final target = targetUserId ?? _roomState.hostId;
    final giftEvent = GiftEvent(
      giftId: giftId,
      giftName: giftName,
      giftIconUrl: giftIconUrl,
      giftSoundUrl: giftSoundUrl,
      senderId: _roomState.userId!,
      senderName: _roomState.userId!,
      targetUserId: target,
      amount: amount,
      coinValue: coinValue,
      hostTotalCoins: _roomState.hostCoinBalance + (coinValue * amount),
      timestamp: DateTime.now(),
    );

    // The server reads `coins` (total value), `target_host_id` and `transaction_id`; `amount` alone would be taken as
    // the coin value, crediting the host the item COUNT instead of count x price.
    _signalingClient.send(
      SignalingMessage(
        event: SignalingEvents.gift,
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        targetUser: targetUserId,
        payload: {
          ...giftEvent.toJson(),
          if (coinValue > 0) 'coins': coinValue * amount,
          if (target != null && target.isNotEmpty) 'target_host_id': target,
          'transaction_id': txId,
        },
      ),
    );
    return txId;
  }

  static final math.Random _idRandom = math.Random.secure();

  /// A random 128-bit id for a gift transaction (hex, 32 characters).
  @visibleForTesting
  static String newTransactionId() {
    final b = StringBuffer('tx_');
    for (var i = 0; i < 4; i++) {
      b.write(_idRandom.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'));
    }
    return b.toString();
  }

  /// Sends a gift the way the app configured it, and tells how it went.
  ///
  /// With a [giftHandler] (your backend) the handler is called with a [GiftRequest]; your backend takes the coins and
  /// credits the host through the server's `POST /api/gift`, the server then shows the gift to everybody in the room(s).
  /// Without a handler the gift is sent over the WebSocket (development servers with `GIFT_WS_MODE=trust`; the server
  /// refuses it otherwise, see `client.onGiftRejected`).
  ///
  /// Never throws: failures come back as a [GiftResult]. A second tap while the same transaction is still running is
  /// ignored (`in_progress`). To retry after a failure pass the SAME [transactionId] (see [retryGift]): the server and
  /// your backend then treat it as one purchase.
  Future<GiftResult> sendGiftRequest({
    required String giftId,
    String giftName = 'Gift',
    int coinPrice = 0,
    int amount = 1,
    String? targetUserId,
    String? transactionId,
    VirtualGiftItem? item,
    Duration timeout = const Duration(seconds: 15),
  }) async => (await submitGift(
    giftId: giftId,
    giftName: giftName,
    coinPrice: coinPrice,
    amount: amount,
    targetUserId: targetUserId,
    transactionId: transactionId,
    item: item,
    timeout: timeout,
  )).result;

  /// [sendGiftRequest] that also returns the [GiftRequest] it was sent as (with its transaction id), so a failed
  /// attempt can be retried with [retryGift].
  Future<GiftOutcome> submitGift({
    required String giftId,
    String giftName = 'Gift',
    int coinPrice = 0,
    int amount = 1,
    String? targetUserId,
    String? transactionId,
    VirtualGiftItem? item,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final request = GiftRequest(
      transactionId: (transactionId != null && transactionId.isNotEmpty) ? transactionId : newTransactionId(),
      roomId: _roomState.roomId ?? '',
      senderId: _roomState.userId ?? '',
      giftId: giftId,
      giftName: giftName,
      coinPrice: coinPrice,
      amount: amount,
      targetUserId: targetUserId ?? _roomState.hostId,
      item: item,
    );
    if (!_roomState.isInRoom) {
      return _finish(request, const GiftResult.failed('Join a room before sending gifts.', code: 'not_in_room'));
    }
    if (amount < 1) {
      return _finish(request, const GiftResult.failed('A gift needs an amount of at least 1.', code: 'invalid_amount'));
    }
    return GiftOutcome(request, await _run(request, timeout));
  }

  /// Sends [request] again with the same transaction id (after a retryable failure).
  Future<GiftResult> retryGift(GiftRequest request, {Duration timeout = const Duration(seconds: 15)}) =>
      _run(request, timeout);

  Future<GiftResult> _run(GiftRequest request, Duration timeout) async {
    if (!_giftsInFlight.add(request.transactionId)) {
      return const GiftResult.failed('This gift is already being sent.', code: 'in_progress');
    }
    if (!_disposed) isSendingGiftNotifier.value = true;
    GiftResult result;
    try {
      final handler = giftHandler;
      if (handler != null) {
        try {
          result = await Future<GiftResult>.sync(() => handler(request)).timeout(timeout);
        } on TimeoutException {
          result = const GiftResult.failed('The gift took too long. Check your connection and try again.',
              code: 'timeout', retryable: true);
        } catch (e) {
          OmniCastLogger.error('[InteractionManager] gift handler failed: $e');
          result = const GiftResult.failed('The gift could not be sent. Please try again.',
              code: 'handler_error', retryable: true);
        }
      } else {
        sendGift(
          giftId: request.giftId,
          giftName: request.giftName,
          amount: request.amount,
          coinValue: request.coinPrice,
          targetUserId: request.targetUserId,
          transactionId: request.transactionId,
        );
        result = const GiftResult.ok(message: 'Sent over the WebSocket; the server decides whether it counts.');
      }
    } finally {
      _giftsInFlight.remove(request.transactionId);
      if (!_disposed) isSendingGiftNotifier.value = _giftsInFlight.isNotEmpty;
    }
    return _finish(request, result).result;
  }

  GiftOutcome _finish(GiftRequest request, GiftResult result) {
    final outcome = GiftOutcome(request, result);
    if (!_disposed && !_giftOutcomeController.isClosed) _giftOutcomeController.add(outcome);
    return outcome;
  }

  /// Sends a like/heart reaction to the room.
  void sendLike({String emoji = '❤️'}) {
    if (!_roomState.isInRoom) return;
    _signalingClient.send(
      SignalingMessage(
        event: 'like',
        roomId: _roomState.roomId!,
        userId: _roomState.userId!,
        payload: {'type': 'like', 'user': _roomState.userId!, 'emoji': emoji},
      ),
    );
  }

  /// Disposes internal controllers and notifiers.
  Future<void> dispose() async {
    _disposed = true;
    _roomState.removeListener(_syncInteractionNotifiers);
    userBalanceNotifier.dispose();
    hostCoinBalanceNotifier.dispose();
    latestGiftNotifier.dispose();
    isSendingGiftNotifier.dispose();
    await _giftOutcomeController.close();

    await _chatController.close();
    await _giftReceivedController.close();
    await _balanceUpdatedController.close();
  }
}
