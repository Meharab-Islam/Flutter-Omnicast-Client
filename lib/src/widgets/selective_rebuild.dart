import 'package:flutter/widgets.dart';

/// Like [ListenableBuilder], but rebuilds only when [select] returns a value that is not [equals] to the previous one.
class SelectiveRebuild<T> extends StatefulWidget {
  final Listenable listenable;
  final T Function() select;
  final bool Function(T a, T b) equals;
  final Widget Function(BuildContext context, T value) builder;

  const SelectiveRebuild({
    super.key,
    required this.listenable,
    required this.select,
    required this.equals,
    required this.builder,
  });

  @override
  State<SelectiveRebuild<T>> createState() => SelectiveRebuildState<T>();
}

class SelectiveRebuildState<T> extends State<SelectiveRebuild<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.select();
    widget.listenable.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant SelectiveRebuild<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable) {
      oldWidget.listenable.removeListener(_onChanged);
      widget.listenable.addListener(_onChanged);
    }
    // The parent rebuilt: pick up whatever it changed (new client, new options).
    _value = widget.select();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final next = widget.select();
    if (!widget.equals(_value, next)) {
      setState(() => _value = next);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _value);
}
