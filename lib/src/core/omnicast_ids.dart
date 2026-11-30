import 'dart:convert';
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

  /// Largest profile metadata the server accepts, and the limits it enforces (see the server's `ValidateMetadata`).
  static const int maxMetadataBytes = 4096;
  static const int maxMetadataKeys = 32;
  static const int maxMetadataKeyLength = 64;

  /// Room-level metadata (set by the room owner) is smaller: it is repeated in every room list.
  static const int maxRoomMetadataBytes = 2048;

  /// Why [metadata] would be refused by the server, or null when it is fine.
  static String? metadataProblem(Map<String, dynamic>? metadata, {int maxBytes = maxMetadataBytes}) {
    if (metadata == null || metadata.isEmpty) return null;
    if (metadata.length > maxMetadataKeys) {
      return 'metadata has ${metadata.length} keys (max $maxMetadataKeys)';
    }
    for (final k in metadata.keys) {
      if (k.isEmpty || k.length > maxMetadataKeyLength) {
        return 'metadata key "$k" must be 1-$maxMetadataKeyLength characters';
      }
    }
    final String encoded;
    try {
      encoded = jsonEncode(metadata);
    } catch (e) {
      return 'metadata is not JSON-encodable: $e';
    }
    final bytes = utf8.encode(encoded).length;
    if (bytes > maxBytes) return 'metadata is $bytes bytes (max $maxBytes)';
    return null;
  }

  /// Throws [OmniCastException] (`invalidMetadata`) when the server would refuse [metadata].
  static void checkMetadata(Map<String, dynamic>? metadata, {int maxBytes = maxMetadataBytes}) {
    final problem = metadataProblem(metadata, maxBytes: maxBytes);
    if (problem != null) {
      throw OmniCastException(OmniCastError(code: OmniCastErrorCode.invalidMetadata, message: problem));
    }
  }
}
