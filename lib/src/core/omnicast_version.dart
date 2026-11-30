/// Versions of this SDK and of the wire protocol it speaks.
class OmniCastVersion {
  OmniCastVersion._();

  /// The package version (keep in sync with `pubspec.yaml`).
  static const String sdk = '0.3.0';

  /// The signaling/REST contract version this SDK was built against. The server reports the one it speaks, and the
  /// oldest SDK protocol it still serves, in `GET /health` (`protocol_version`, `min_sdk_protocol`).
  static const int protocol = 1;
}

/// How this SDK relates to the server it talks to.
enum ServerCompatibilityStatus {
  /// Same contract: nothing to do.
  compatible,

  /// The server is newer than this SDK but still serves it: works, consider updating the app.
  sdkOutdated,

  /// The server no longer serves this SDK's protocol: the app must be updated.
  sdkUnsupported,

  /// The server is older than this SDK expects: some features may be missing until the server is updated.
  serverOutdated,

  /// The server did not answer, or did not report a version (a server from before versioning).
  unknown,
}

/// Result of `OmniCastClient.checkServerCompatibility()`.
class ServerCompatibility {
  final ServerCompatibilityStatus status;
  final int? serverProtocol;
  final int? minSdkProtocol;

  const ServerCompatibility(this.status, {this.serverProtocol, this.minSdkProtocol});

  /// False only when the server refuses this SDK's protocol.
  bool get canConnect => status != ServerCompatibilityStatus.sdkUnsupported;

  /// Decides the status from what `/health` reported.
  static ServerCompatibility evaluate({int? serverProtocol, int? minSdkProtocol}) {
    if (serverProtocol == null) {
      return const ServerCompatibility(ServerCompatibilityStatus.unknown);
    }
    final min = minSdkProtocol ?? serverProtocol;
    final ServerCompatibilityStatus status;
    if (OmniCastVersion.protocol < min) {
      status = ServerCompatibilityStatus.sdkUnsupported;
    } else if (OmniCastVersion.protocol < serverProtocol) {
      status = ServerCompatibilityStatus.sdkOutdated;
    } else if (OmniCastVersion.protocol > serverProtocol) {
      status = ServerCompatibilityStatus.serverOutdated;
    } else {
      status = ServerCompatibilityStatus.compatible;
    }
    return ServerCompatibility(status, serverProtocol: serverProtocol, minSdkProtocol: min);
  }
}
