import 'dart:async';

/// A gift of the app's catalog. Show it however you like: [emoji], [iconUrl], or something of your own in [metadata].
class VirtualGiftItem {
  final String id;
  final String name;
  final String emoji;

  /// Price of ONE, in your app's coins.
  final int coinPrice;

  /// Optional artwork / sound / animation for your own widgets (the SDK never loads them for you).
  final String? iconUrl;
  final String? soundUrl;
  final String? animationUrl;

  /// Anything else your UI or backend wants to carry with the item (category, tier, ...). Returned in [GiftRequest].
  final Map<String, dynamic> metadata;

  const VirtualGiftItem({
    required this.id,
    required this.name,
    this.emoji = '🎁',
    required this.coinPrice,
    this.iconUrl,
    this.soundUrl,
    this.animationUrl,
    this.metadata = const {},
  });
}

/// What the user asked to send. Passed to your [OmniCastGiftHandler].
class GiftRequest {
  /// Identifies this purchase. The server credits one transaction id once, so retrying the SAME request (same id) can
  /// never charge or credit twice. Send it to your backend as the idempotency key.
  final String transactionId;

  final String roomId;
  final String senderId;

  final String giftId;
  final String giftName;

  /// Price of one item and how many.
  final int coinPrice;
  final int amount;

  /// The host that receives the gift: the room's host, or in a PK battle the host the user picked.
  final String? targetUserId;

  /// The catalog item, if the request came from one.
  final VirtualGiftItem? item;

  const GiftRequest({
    required this.transactionId,
    required this.roomId,
    required this.senderId,
    required this.giftId,
    this.giftName = 'Gift',
    this.coinPrice = 0,
    this.amount = 1,
    this.targetUserId,
    this.item,
  });

  /// What the user pays: [coinPrice] x [amount].
  int get totalCoins => coinPrice * amount;

  /// A ready-made JSON body for your backend (rename keys to what your API expects).
  Map<String, dynamic> toJson() => {
        'transaction_id': transactionId,
        'room_id': roomId,
        'sender_id': senderId,
        'gift_id': giftId,
        'gift_name': giftName,
        'coin_price': coinPrice,
        'amount': amount,
        'coins': totalCoins,
        if (targetUserId != null) 'target_host_id': targetUserId,
      };

  @override
  String toString() => 'GiftRequest($transactionId: $amount x $giftId -> $targetUserId)';
}

/// The answer of your [OmniCastGiftHandler].
class GiftResult {
  final bool success;

  /// Text for the user (shown by the built-in gift sheet when it fails).
  final String? message;

  /// A machine-readable reason of your own, e.g. `insufficient_coins`. Passed through to [GiftOutcome].
  final String? code;

  /// Whether trying again with the same [GiftRequest.transactionId] makes sense (network error, backend busy).
  final bool retryable;

  /// True when your backend reports that this transaction was already processed (the gift is not lost: it counts).
  final bool duplicate;

  const GiftResult._(this.success, this.message, this.code, this.retryable, this.duplicate);

  /// The gift was paid and credited by your backend.
  const GiftResult.ok({String? message, bool duplicate = false}) : this._(true, message, null, false, duplicate);

  /// The gift was not sent. [message] is shown to the user.
  const GiftResult.failed(String message, {String? code, bool retryable = false})
      : this._(false, message, code, retryable, false);

  @override
  String toString() => success ? 'GiftResult.ok' : 'GiftResult.failed($code: $message)';
}

/// Your backend call. It receives the request, takes the coins from the user and credits the host (your backend calls
/// the OmniCast server's `POST /api/gift`), then returns the result. Throwing is treated as a retryable failure.
typedef OmniCastGiftHandler = FutureOr<GiftResult> Function(GiftRequest request);

/// A finished attempt: the request and how it ended. Delivered on `client.onGiftOutcome`.
class GiftOutcome {
  final GiftRequest request;
  final GiftResult result;
  const GiftOutcome(this.request, this.result);

  bool get success => result.success;

  @override
  String toString() => 'GiftOutcome($request -> $result)';
}
