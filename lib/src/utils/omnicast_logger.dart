import 'package:flutter/foundation.dart';

/// Centralized logger for the OmniCast Client SDK.
///
/// Console output is off by default in release builds: set [enableLogging] (or `OmniCastClient.enableLogging`) to turn
/// on informational logs. Warnings and errors print in debug builds and whenever [enableLogging] is on, but a release
/// build stays silent, so a flaky network that logs a reconnect failure every few seconds costs no CPU or log buffer.
///
/// To keep errors visible in production, install [onLog] and forward them to Crashlytics, Sentry or your own backend.
class OmniCastLogger {
  OmniCastLogger._();

  /// Global master switch for SDK console logs. Defaults to `false`.
  static bool enableLogging = false;

  /// Optional sink that receives every warning and error (`level` is `'warn'` or `'error'`) in every build mode, and
  /// informational messages (`'info'`) while [enableLogging] is on. Exceptions thrown by the sink are swallowed.
  static void Function(String level, String message)? onLog;

  static bool get _console => enableLogging || kDebugMode;

  static void _emit(String level, String message) {
    final sink = onLog;
    if (sink != null) {
      try {
        sink(level, message);
      } catch (_) {}
    }
  }

  /// Logs a standard informational message to console if [enableLogging] is true.
  static void log(String message) {
    if (!enableLogging) return;
    _emit('info', message);
    debugPrint(message);
  }

  /// Logs a warning message.
  static void warn(String message) {
    _emit('warn', message);
    if (_console) debugPrint('[WARN] $message');
  }

  /// Logs an error or warning message.
  static void error(String message, [dynamic error]) {
    final text = '$message ${error ?? ""}'.trimRight();
    _emit('error', text);
    if (_console) debugPrint('[ERROR] $text');
  }
}
