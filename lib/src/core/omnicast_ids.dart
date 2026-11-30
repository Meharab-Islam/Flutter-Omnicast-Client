import 'omnicast_error.dart';

/// Client-side validation that mirrors the server's rules, so a bad id fails immediately with a clear error instead
/// of being dropped by the server.
abstract final class OmniCastIds {
  static final RegExp _roomId = RegExp(r'^[A-Za-z0-9._-]{1,128}$');

  /// Returns a problem description, or null when [roomId] is valid.
  /// Allowed: letters, digits, `.`, `_`, `-`, 1-128 characters.
  static String? roomIdProblem(String roomId) {
    if (roomId.isEmpty) return 'roomId must not be empty';
    if (roomId.length > 128) return 'roomId must be at most 128 characters';
    if (!_roomId.hasMatch(roomId)) {
      return "roomId may only contain letters, digits, '.', '_' and '-' (got \"$roomId\")";
    }
    return null;
  }

  /// Returns a problem description, or null when [userId] is valid.
  /// Allowed: 1-128 characters, no whitespace/control characters and none of `* ? [ ] \`.
  static String? userIdProblem(String userId) {
    if (userId.isEmpty) return 'userId must not be empty';
    if (userId.length > 128) return 'userId must be at most 128 characters';
    for (final r in userId.runes) {
      if (r <= 0x20 || r == 0x7f || r == 0x2a || r == 0x3f || r == 0x5b || r == 0x5d || r == 0x5c) {
        return "userId contains a forbidden character (whitespace, control characters or any of * ? [ ] \\)";
      }
    }
    return null;
  }

  /// Throws [OmniCastException] when [roomId] is invalid.
  static void checkRoomId(String roomId) {
    final problem = roomIdProblem(roomId);
    if (problem != null) {
      throw OmniCastException(OmniCastError(code: OmniCastErrorCode.invalidRoomId, message: problem, roomId: roomId));
    }
  }

  /// Throws [OmniCastException] when [userId] is invalid.
  static void checkUserId(String userId) {
    final problem = userIdProblem(userId);
    if (problem != null) {
      throw OmniCastException(OmniCastError(code: OmniCastErrorCode.invalidUserId, message: problem));
    }
  }
}
