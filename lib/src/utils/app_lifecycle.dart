import 'package:flutter/widgets.dart';

/// True while the host app is in the background (`paused`, `hidden` or `detached`).
///
/// Used by the SDK's periodic work (room polling, lobby refresh) to skip network round-trips nobody can see, which
/// saves battery and mobile data. Returns `false` when no [WidgetsBinding] exists (pure Dart tests) or the platform has
/// not reported a lifecycle state yet, so callers keep working in those cases.
bool isAppInBackground() {
  try {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
  } catch (_) {
    return false;
  }
}
