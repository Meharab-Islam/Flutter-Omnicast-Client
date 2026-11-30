import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omnicast_client/omnicast_client.dart';

void main() {
  test('evaluate: protocol relations', () {
    ServerCompatibilityStatus s(int server, int min) =>
        ServerCompatibility.evaluate(serverProtocol: server, minSdkProtocol: min).status;
    final p = OmniCastVersion.protocol;
    expect(s(p, p), ServerCompatibilityStatus.compatible);
    expect(s(p + 1, p), ServerCompatibilityStatus.sdkOutdated);
    expect(s(p + 2, p + 1), ServerCompatibilityStatus.sdkUnsupported);
    expect(s(p - 1, p - 1), ServerCompatibilityStatus.serverOutdated);
    expect(ServerCompatibility.evaluate().status, ServerCompatibilityStatus.unknown);
    expect(ServerCompatibility.evaluate(serverProtocol: p + 2, minSdkProtocol: p + 1).canConnect, isFalse);
  });

  test('checkServerCompatibility reads /health, also from a draining 503, and never throws', () async {
    final cfg = OmniCastConfig.fromServer(serverUrl: 'media.example.com', apiKey: 'k');
    http.Client answering(int code, Object body) =>
        MockClient((req) async {
          expect(req.url.path, '/health');
          return http.Response(jsonEncode(body), code);
        });

    var api = OmniCastApi(config: cfg, client: answering(200, {'protocol_version': 1, 'min_sdk_protocol': 1}));
    expect((await api.checkServerCompatibility()).status, ServerCompatibilityStatus.compatible);

    api = OmniCastApi(config: cfg, client: answering(503, {'status': 'draining', 'protocol_version': 2, 'min_sdk_protocol': 2}));
    final drained = await api.checkServerCompatibility();
    expect(drained.status, ServerCompatibilityStatus.sdkUnsupported);
    expect(drained.canConnect, isFalse);

    api = OmniCastApi(config: cfg, client: answering(200, {'status': 'ok'}));
    expect((await api.checkServerCompatibility()).status, ServerCompatibilityStatus.unknown);

    api = OmniCastApi(config: cfg, client: MockClient((_) async => throw Exception('offline')));
    expect((await api.checkServerCompatibility()).status, ServerCompatibilityStatus.unknown);
  });

  test('pubspec and OmniCastVersion.sdk agree', () {
    // Guards the manual sync: bump both together.
    final line = File('pubspec.yaml').readAsLinesSync().firstWhere((l) => l.startsWith('version:'));
    expect(line.split(':').last.trim(), OmniCastVersion.sdk);
  });
}
