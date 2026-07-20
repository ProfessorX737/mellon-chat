import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

import 'src/api/control_plane_client.dart';
import 'src/api/fake_api_transport.dart';
import 'src/api/http_api_transport.dart';
import 'src/app.dart';
import 'src/state/app_controller.dart';
import 'src/ui/url_strategy.dart';

void main() {
  configureUrlStrategy();
  WidgetsFlutterBinding.ensureInitialized();
  const synthetic = bool.fromEnvironment('MELLON_SYNTHETIC_AUTH');
  const fakeApi = bool.fromEnvironment('MELLON_FAKE_API');
  const configuredBase = String.fromEnvironment('MELLON_CONTROL_PLANE_URL');
  final baseUri = kIsWeb
      ? Uri.parse(Uri.base.origin)
      : configuredBase.isNotEmpty
      ? Uri.parse(configuredBase)
      : Uri.parse('http://127.0.0.1:8787');
  final transport = fakeApi
      ? FakeApiTransport()
      : HttpApiTransport(baseUri: baseUri);
  final controller = AppController(
    client: ControlPlaneClient(transport: transport, baseUri: baseUri),
    syntheticAuthEnabled: synthetic,
    fakeApiEnabled: fakeApi,
  );
  runApp(MellonApp(controller: controller));
}
