import '../api/omnicast_api.dart';
import '../core/omnicast_config.dart';
import '../core/omnicast_error.dart';
import '../utils/omnicast_logger.dart';
import 'omnicast_credentials.dart';
import 'omnicast_token_generator.dart';

/// Decides where a session token comes from. Order of preference:
///
/// 1. a `token` you pass explicitly to `createRoom` / `joinRoom` / `startAsHost`;
/// 2. [OmniCastConfig.tokenProvider] (production: your backend issues the token);
/// 3. only if [OmniCastConfig.legacyLocalTokens] is set: a token signed inside the app (deprecated, single-tenant
///    servers only; an explicit opt-in, so it wins over 4.);
/// 4. the OmniCast server itself, using [OmniCastConfig.apiKey] + [OmniCastConfig.apiSecret]
///    (development / trusted environments: the secret lives in the app).
class OmniCastAuth {
  final OmniCastConfig config;
  final OmniCastApi _api;
  bool _warnedSecretInApp = false;
  List<Map<String, dynamic>>? _fetchedIce;
  DateTime? _fetchedIceAt;

  OmniCastAuth({required this.config, OmniCastApi? api}) : _api = api ?? OmniCastApi(config: config);

  /// Whether any automatic source of tokens is configured.
  bool get canIssueTokens =>
      config.tokenProvider != null ||
      _hasKeyAndSecret ||
      (config.legacyLocalTokens && (config.jwtSecret ?? config.apiSecret) != null);

  bool get _hasKeyAndSecret =>
      (config.apiKey?.isNotEmpty ?? false) && (config.apiSecret?.isNotEmpty ?? false);

  /// Adds server-provided STUN/TURN servers when the token source supplied none (cached for 10 minutes).
  Future<OmniCastCredentials> _withIce(OmniCastCredentials creds, String userId) async {
    if ((creds.iceServers?.isNotEmpty ?? false) || !config.autoFetchIceServers) return creds;
    final fresh = _fetchedIceAt != null && DateTime.now().difference(_fetchedIceAt!) < const Duration(minutes: 10);
    if (!fresh) {
      _fetchedIce = await _api.fetchIceServers(userId: userId);
      _fetchedIceAt = DateTime.now();
    }
    if (_fetchedIce == null || _fetchedIce!.isEmpty) return creds;
    return OmniCastCredentials(token: creds.token, iceServers: _fetchedIce, expiresAt: creds.expiresAt);
  }

  /// Returns credentials for [request]; [explicitToken] wins when non-empty.
  /// Throws [OmniCastException] (`noCredentials`, `unauthorized`, `tenantSuspended`, `rateLimited`, ...).
  Future<OmniCastCredentials> resolve(OmniCastTokenRequest request, {String? explicitToken}) async {
    if (explicitToken != null && explicitToken.isNotEmpty) {
      return OmniCastCredentials(token: explicitToken);
    }

    final provider = config.tokenProvider;
    if (provider != null) {
      try {
        return await _withIce(await provider(request), request.userId);
      } on OmniCastException {
        rethrow;
      } catch (e) {
        throw OmniCastException(OmniCastError(
          code: OmniCastErrorCode.noCredentials,
          message: 'tokenProvider failed for ${request.userId}: $e',
        ));
      }
    }

    if (config.legacyLocalTokens) {
      final secret = config.jwtSecret ?? config.apiSecret;
      if (secret != null && secret.isNotEmpty) {
        return OmniCastCredentials(
          token: OmniCastTokenGenerator.generate(
            apiKey: config.apiKey,
            apiSecret: config.apiSecret,
            jwtSecret: secret,
            roomId: request.roomId ?? '',
            userId: request.userId,
            role: request.role,
          ),
        );
      }
    }

    if (_hasKeyAndSecret) {
      if (!_warnedSecretInApp) {
        _warnedSecretInApp = true;
        OmniCastLogger.error(
          '[OmniCast] apiSecret is configured inside the app. Anyone who unpacks the app can read it. '
          'Use OmniCastConfig.tokenProvider with your own backend in production.',
        );
      }
      return _api.fetchToken(request);
    }

    throw const OmniCastException(OmniCastError(
      code: OmniCastErrorCode.noCredentials,
      message: 'No way to obtain a token. Pass a token, set OmniCastConfig.tokenProvider, '
          'or (development only) apiKey + apiSecret.',
    ));
  }
}
