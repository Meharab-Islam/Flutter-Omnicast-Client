import 'package:flutter/material.dart';
import '../core/omnicast_client.dart';
import '../gifts/gift_models.dart';
import '../models/room_models.dart';

export '../gifts/gift_models.dart' show VirtualGiftItem;

/// Colors and sizes of [OmniCastGiftingBottomSheet]. Every value has a default; override what you want.
class OmniCastGiftSheetTheme {
  final Color backgroundColor;
  final Color cardColor;
  final Color textColor;
  final Color priceColor;
  final Color errorColor;

  /// Highlight of the send button outside a PK battle.
  final Color accentColor;

  /// Highlight of "your host" and of the opponent in a PK battle (and of the selected gift).
  final Color ownHostColor;
  final Color opponentColor;

  final double giftItemWidth;
  final double giftListHeight;
  final BorderRadius sheetRadius;

  const OmniCastGiftSheetTheme({
    this.backgroundColor = const Color(0xFF0F172A),
    this.cardColor = const Color(0xFF1E293B),
    this.textColor = Colors.white,
    this.priceColor = Colors.amber,
    this.errorColor = const Color(0xFFF87171),
    this.accentColor = const Color(0xFFEC4899),
    this.ownHostColor = const Color(0xFF3B82F6),
    this.opponentColor = const Color(0xFFEF4444),
    this.giftItemWidth = 85,
    this.giftListHeight = 110,
    this.sheetRadius = const BorderRadius.vertical(top: Radius.circular(24)),
  });
}

/// Every text of [OmniCastGiftingBottomSheet], so you can translate or reword it.
class OmniCastGiftSheetLabels {
  final String title;

  /// Next to the balance; `{n}` is replaced by the amount.
  final String coins;

  /// Button text in a PK battle; `{name}` is replaced by the receiving host's label.
  final String sendTo;

  /// Button text outside a battle; `{price}` is replaced by the price.
  final String send;
  final String sending;
  final String retry;
  final String supportOwnHost;
  final String supportOpponent;

  const OmniCastGiftSheetLabels({
    this.title = 'Send Virtual Gift',
    this.coins = '{n} Coins',
    this.sendTo = 'Send to {name}',
    this.send = 'Send Gift ({price} Coins)',
    this.sending = 'Sending...',
    this.retry = 'Retry',
    this.supportOwnHost = 'Support Host A (Blue)',
    this.supportOpponent = 'Support Rival Host (Red)',
  });
}

/// Who can receive the gift: the room's host, and in a PK battle also the opponent host.
class GiftTargetOption {
  final String userId;
  final String label;
  final Color color;
  final bool isOpponent;
  const GiftTargetOption({required this.userId, required this.label, required this.color, this.isOpponent = false});
}

/// What the send button needs to know. Passed to [OmniCastGiftingBottomSheet.sendButtonBuilder].
class GiftSendState {
  final VirtualGiftItem? gift;
  final GiftTargetOption target;
  final bool sending;

  /// False while sending or when there is nothing to send.
  final bool enabled;

  /// The default text for the button (translated through [OmniCastGiftSheetLabels]).
  final String label;

  /// Sends the selected gift. Null when [enabled] is false.
  final VoidCallback? onSend;

  const GiftSendState({
    required this.gift,
    required this.target,
    required this.sending,
    required this.enabled,
    required this.label,
    required this.onSend,
  });
}

/// Builds one gift of the list. Call [select] when the user taps it.
typedef GiftItemBuilder = Widget Function(BuildContext context, VirtualGiftItem gift, bool selected, VoidCallback select);

/// Builds the "who gets the gift" selector shown in a PK battle.
typedef GiftTargetBuilder = Widget Function(
  BuildContext context,
  List<GiftTargetOption> targets,
  GiftTargetOption selected,
  ValueChanged<GiftTargetOption> select,
);

/// Builds the error shown when sending failed. Call `retry` to try again with the same transaction id (the user is
/// never charged twice).
typedef GiftErrorBuilder = Widget Function(BuildContext context, GiftResult result, VoidCallback retry);

const List<VirtualGiftItem> _defaultGifts = [
  VirtualGiftItem(id: 'rose', name: 'Rose', emoji: '🌹', coinPrice: 1),
  VirtualGiftItem(id: 'heart', name: 'Heart', emoji: '💖', coinPrice: 5),
  VirtualGiftItem(id: 'diamond', name: 'Diamond', emoji: '💎', coinPrice: 20),
  VirtualGiftItem(id: 'rocket', name: 'Rocket', emoji: '🚀', coinPrice: 100),
  VirtualGiftItem(id: 'dragon', name: 'Dragon', emoji: '🐉', coinPrice: 500),
];

/// Gifting bottom sheet. Works out of the box, and every part can be replaced:
///
/// * what happens on send: `client.giftHandler` (your backend), see [OmniCastGiftHandler];
/// * look: [theme], [labels], and the builders [itemBuilder], [headerBuilder], [targetBuilder], [sendButtonBuilder],
///   [errorBuilder];
/// * or skip the sheet and use `client.sendGiftRequest(...)` from your own UI.
///
/// In a PK battle the user chooses which host receives the gift ([targetBuilder]); the receiving host is part of the
/// [GiftRequest] your backend gets.
class OmniCastGiftingBottomSheet extends StatefulWidget {
  final OmniCastClient client;
  final List<VirtualGiftItem> gifts;
  final OmniCastGiftSheetTheme theme;
  final OmniCastGiftSheetLabels labels;

  final GiftItemBuilder? itemBuilder;
  final Widget Function(BuildContext context, int? balance)? headerBuilder;
  final GiftTargetBuilder? targetBuilder;
  final Widget Function(BuildContext context, GiftSendState state)? sendButtonBuilder;
  final GiftErrorBuilder? errorBuilder;

  /// Show the user's coin balance in the header (needs `balance_update` events).
  final bool showBalance;

  /// Close the sheet after a successful send. Defaults to true. On failure it stays open so the user can retry.
  final bool closeOnSuccess;

  /// Called after every attempt, success or not.
  final void Function(GiftOutcome outcome)? onResult;

  /// Called after a successful send.
  final VoidCallback? onGiftSent;

  /// Deprecated: set `client.giftHandler` (or `OmniCastConfig.giftHandler`) instead; it is typed, awaited and reports
  /// failures. Still called as `(giftId, giftName, coinPrice, amount, {targetUserId})` for existing apps.
  final Function? onSendGift;

  /// Deprecated, only used together with [onSendGift]: also send over the WebSocket.
  final bool sendOverWebSocket;

  const OmniCastGiftingBottomSheet({
    super.key,
    required this.client,
    this.gifts = _defaultGifts,
    this.theme = const OmniCastGiftSheetTheme(),
    this.labels = const OmniCastGiftSheetLabels(),
    this.itemBuilder,
    this.headerBuilder,
    this.targetBuilder,
    this.sendButtonBuilder,
    this.errorBuilder,
    this.showBalance = true,
    this.closeOnSuccess = true,
    this.onResult,
    this.onGiftSent,
    this.onSendGift,
    this.sendOverWebSocket = true,
  });

  /// Opens the sheet as a modal bottom sheet. Takes the same customization as the constructor.
  static Future<void> show(
    BuildContext context, {
    required OmniCastClient client,
    List<VirtualGiftItem>? gifts,
    OmniCastGiftSheetTheme theme = const OmniCastGiftSheetTheme(),
    OmniCastGiftSheetLabels labels = const OmniCastGiftSheetLabels(),
    GiftItemBuilder? itemBuilder,
    Widget Function(BuildContext context, int? balance)? headerBuilder,
    GiftTargetBuilder? targetBuilder,
    Widget Function(BuildContext context, GiftSendState state)? sendButtonBuilder,
    GiftErrorBuilder? errorBuilder,
    bool showBalance = true,
    bool closeOnSuccess = true,
    void Function(GiftOutcome outcome)? onResult,
    VoidCallback? onGiftSent,
    Function? onSendGift,
    bool sendOverWebSocket = true,
  }) {
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) => OmniCastGiftingBottomSheet(
        client: client,
        gifts: gifts ?? _defaultGifts,
        theme: theme,
        labels: labels,
        itemBuilder: itemBuilder,
        headerBuilder: headerBuilder,
        targetBuilder: targetBuilder,
        sendButtonBuilder: sendButtonBuilder,
        errorBuilder: errorBuilder,
        showBalance: showBalance,
        closeOnSuccess: closeOnSuccess,
        onResult: onResult,
        onGiftSent: onGiftSent,
        onSendGift: onSendGift,
        sendOverWebSocket: sendOverWebSocket,
      ),
    );
  }

  @override
  State<OmniCastGiftingBottomSheet> createState() => _OmniCastGiftingBottomSheetState();
}

class _OmniCastGiftingBottomSheetState extends State<OmniCastGiftingBottomSheet> {
  int _selectedGift = 0;
  int _selectedTarget = 0;
  bool _sending = false;
  GiftResult? _error;
  GiftRequest? _failedRequest;

  OmniCastGiftSheetTheme get _theme => widget.theme;

  List<GiftTargetOption> _targets() {
    final state = widget.client.state;
    final own = GiftTargetOption(
      userId: state.hostId ?? '',
      label: widget.labels.supportOwnHost,
      color: _theme.ownHostColor,
    );
    final pk = state.roomMode == RoomMode.pk ? state.activePK : null;
    if (pk == null || pk.opponentUserId.isEmpty) return [own];
    return [
      own,
      GiftTargetOption(
        userId: pk.opponentUserId,
        label: pk.opponentDisplayName != null ? 'Support ${pk.opponentDisplayName}' : widget.labels.supportOpponent,
        color: _theme.opponentColor,
        isOpponent: true,
      ),
    ];
  }

  Future<void> _send(VirtualGiftItem gift, GiftTargetOption target, {GiftRequest? retryOf}) async {
    setState(() {
      _sending = true;
      _error = null;
    });

    final GiftOutcome outcome;
    final legacy = widget.onSendGift;
    if (legacy != null && widget.client.giftHandler == null) {
      outcome = await _sendLegacy(gift, target, legacy);
    } else if (retryOf != null) {
      outcome = GiftOutcome(retryOf, await widget.client.retryGift(retryOf));
    } else {
      outcome = await widget.client.submitGift(
        giftId: gift.id,
        giftName: gift.name,
        coinPrice: gift.coinPrice,
        targetUserId: target.userId.isEmpty ? null : target.userId,
        item: gift,
      );
    }
    if (!mounted) return;

    widget.onResult?.call(outcome);
    if (outcome.success) {
      widget.onGiftSent?.call();
      if (widget.closeOnSuccess) {
        Navigator.of(context).maybePop();
        return;
      }
    }
    setState(() {
      _sending = false;
      _error = outcome.success ? null : outcome.result;
      _failedRequest = outcome.success ? null : outcome.request;
    });
  }

  GiftRequest _requestFor(VirtualGiftItem gift, GiftTargetOption target) => GiftRequest(
        transactionId: '',
        roomId: widget.client.state.roomId ?? '',
        senderId: widget.client.state.userId ?? '',
        giftId: gift.id,
        giftName: gift.name,
        coinPrice: gift.coinPrice,
        targetUserId: target.userId,
        item: gift,
      );

  Future<GiftOutcome> _sendLegacy(VirtualGiftItem gift, GiftTargetOption target, Function legacy) async {
    if (widget.sendOverWebSocket) {
      widget.client.interaction.sendGift(
        giftId: gift.id,
        giftName: gift.name,
        coinValue: gift.coinPrice,
        targetUserId: target.userId,
        amount: 1,
      );
    }
    try {
      try {
        await (legacy as dynamic)(gift.id, gift.name, gift.coinPrice, 1, targetUserId: target.userId);
      } on NoSuchMethodError {
        await (legacy as dynamic)(gift.id, gift.name, gift.coinPrice, 1);
      }
      return GiftOutcome(_requestFor(gift, target), const GiftResult.ok());
    } catch (_) {
      return GiftOutcome(
        _requestFor(gift, target),
        const GiftResult.failed('The gift could not be sent.', retryable: true),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = _theme;
    final targets = _targets();
    if (_selectedTarget >= targets.length) _selectedTarget = 0;
    final target = targets[_selectedTarget];
    final gift = widget.gifts.isEmpty ? null : widget.gifts[_selectedGift.clamp(0, widget.gifts.length - 1)];
    final isBattle = targets.length > 1;

    final label = _sending
        ? widget.labels.sending
        : (isBattle
            ? widget.labels.sendTo.replaceAll('{name}', target.label)
            : widget.labels.send.replaceAll('{price}', '${gift?.coinPrice ?? 0}'));
    final sendState = GiftSendState(
      gift: gift,
      target: target,
      sending: _sending,
      enabled: gift != null && !_sending,
      label: label,
      onSend: (gift == null || _sending) ? null : () => _send(gift, target),
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      decoration: BoxDecoration(color: t.backgroundColor, borderRadius: t.sheetRadius),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(2)),
          ),
          const SizedBox(height: 12),
          _header(context),
          const SizedBox(height: 16),
          if (isBattle) ...[
            (widget.targetBuilder ?? _defaultTargets)(
              context,
              targets,
              target,
              (o) => setState(() => _selectedTarget = targets.indexOf(o).clamp(0, targets.length - 1)),
            ),
            const SizedBox(height: 16),
          ],
          SizedBox(
            height: t.giftListHeight,
            child: widget.gifts.isEmpty
                ? const SizedBox.shrink()
                : ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: widget.gifts.length,
                    separatorBuilder: (context, index) => const SizedBox(width: 10),
                    itemBuilder: (context, index) {
                      final item = widget.gifts[index];
                      final selected = _selectedGift == index;
                      void select() => setState(() => _selectedGift = index);
                      final built = (widget.itemBuilder ?? _defaultItem)(context, item, selected, select);
                      // The list scrolls sideways, so a custom item needs a width: giftItemWidth (a Material ancestor
                      // keeps ListTile/InkWell items painting correctly).
                      return widget.itemBuilder == null
                          ? built
                          : SizedBox(width: t.giftItemWidth, child: Material(type: MaterialType.transparency, child: built));
                    },
                  ),
          ),
          const SizedBox(height: 12),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: (widget.errorBuilder ?? _defaultError)(context, _error!, () {
                final g = gift;
                if (g != null) _send(g, target, retryOf: _failedRequest);
              }),
            ),
          (widget.sendButtonBuilder ?? (c, s) => _defaultSendButton(c, s, isBattle))(context, sendState),
        ],
      ),
    );
  }

  Widget _header(BuildContext context) {
    final state = widget.client.state;
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final balance = widget.showBalance ? state.userCoinBalance : null;
        if (widget.headerBuilder != null) return widget.headerBuilder!(context, balance);
        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              widget.labels.title,
              style: TextStyle(color: _theme.textColor, fontSize: 16, fontWeight: FontWeight.bold),
            ),
            if (balance != null)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: _theme.priceColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: _theme.priceColor.withValues(alpha: 0.4)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.monetization_on, color: _theme.priceColor, size: 14),
                    const SizedBox(width: 4),
                    Text(
                      widget.labels.coins.replaceAll('{n}', '$balance'),
                      style: TextStyle(color: _theme.priceColor, fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _defaultTargets(
    BuildContext context,
    List<GiftTargetOption> targets,
    GiftTargetOption selected,
    ValueChanged<GiftTargetOption> select,
  ) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: _theme.cardColor, borderRadius: BorderRadius.circular(12)),
      child: Row(
        children: [
          for (var i = 0; i < targets.length; i++) ...[
            if (i > 0) const SizedBox(width: 4),
            Expanded(
              child: GestureDetector(
                onTap: () => select(targets[i]),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: identical(targets[i], selected) ? targets[i].color : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    targets[i].label,
                    style: TextStyle(color: _theme.textColor, fontSize: 12, fontWeight: FontWeight.bold),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _defaultItem(BuildContext context, VirtualGiftItem gift, bool selected, VoidCallback select) {
    final t = _theme;
    return GestureDetector(
      onTap: select,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        width: t.giftItemWidth,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: selected ? t.ownHostColor.withValues(alpha: 0.2) : t.cardColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: selected ? t.ownHostColor : Colors.white10, width: selected ? 2.0 : 1.0),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (gift.iconUrl != null)
              Image.network(
                gift.iconUrl!,
                width: 32,
                height: 32,
                errorBuilder: (_, _, _) => Text(gift.emoji, style: const TextStyle(fontSize: 28)),
              )
            else
              Text(gift.emoji, style: const TextStyle(fontSize: 28)),
            const SizedBox(height: 4),
            Text(gift.name, style: TextStyle(color: t.textColor, fontSize: 11), maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              '${gift.coinPrice} 🪙',
              style: TextStyle(color: t.priceColor, fontSize: 10, fontWeight: FontWeight.bold),
            ),
          ],
        ),
      ),
    );
  }

  Widget _defaultError(BuildContext context, GiftResult result, VoidCallback retry) {
    return Row(
      children: [
        Icon(Icons.error_outline, color: _theme.errorColor, size: 16),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            result.message ?? 'The gift could not be sent.',
            style: TextStyle(color: _theme.errorColor, fontSize: 12),
          ),
        ),
        if (result.retryable) TextButton(onPressed: retry, child: Text(widget.labels.retry)),
      ],
    );
  }

  Widget _defaultSendButton(BuildContext context, GiftSendState s, bool isBattle) {
    final color = isBattle ? s.target.color : _theme.accentColor;
    return SizedBox(
      width: double.infinity,
      height: 44,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          disabledBackgroundColor: color.withValues(alpha: 0.4),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        ),
        onPressed: s.onSend,
        child: s.sending
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
            : Text(s.label, style: TextStyle(color: _theme.textColor, fontWeight: FontWeight.bold, fontSize: 14)),
      ),
    );
  }
}
