import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('v2 application is isolated from forbidden legacy architecture', () {
    final root = Directory.current;
    final files = <File>[
      File('${root.path}/pubspec.yaml'),
      ...Directory(
        '${root.path}/lib',
      ).listSync(recursive: true).whereType<File>(),
      ...Directory(
        '${root.path}/android/app/src/main',
      ).listSync(recursive: true).whereType<File>(),
      ...Directory(
        '${root.path}/ios/Runner',
      ).listSync(recursive: true).whereType<File>(),
    ];
    final textExtensions = {
      '.dart',
      '.yaml',
      '.kts',
      '.kt',
      '.swift',
      '.xml',
      '.plist',
      '.pbxproj',
    };
    final forbidden = <String>[
      'package:matrix',
      'package:fluffychat',
      'vodozemac',
      'mxc://',
      '_matrix/client',
      'matrix.org',
    ];
    final violations = <String>[];
    for (final file in files) {
      if (!textExtensions.any(file.path.endsWith)) continue;
      final content = file.readAsStringSync().toLowerCase();
      for (final token in forbidden) {
        if (content.contains(token)) {
          violations.add('${file.path}: $token');
        }
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });

  test('native application identifiers are development-only and distinct', () {
    final android = File('android/app/build.gradle.kts').readAsStringSync();
    final ios = File('ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
    expect(android, contains('applicationId = "chat.mellon.v2.dev"'));
    expect(ios, contains('PRODUCT_BUNDLE_IDENTIFIER = chat.mellon.v2.dev;'));
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    final info = File('ios/Runner/Info.plist').readAsStringSync();
    final debugInfo = File('ios/Runner/Info-Debug.plist').readAsStringSync();
    expect(manifest, contains('android.permission.INTERNET'));
    expect(manifest, contains('android:scheme="mellon-v2"'));
    expect(manifest, contains('android:host="auth"'));
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
    expect(info, contains('<string>mellon-v2</string>'));
    expect(info, contains('<string>Mellon Chat v2</string>'));
    expect(info, isNot(contains('NSExceptionAllowsInsecureHTTPLoads')));
    expect(debugInfo, contains('NSExceptionAllowsInsecureHTTPLoads'));
  });

  test('application OAuth callback cannot collide with the control plane', () {
    final controller = File(
      'lib/src/state/app_controller.dart',
    ).readAsStringSync();
    final router = File('lib/src/app.dart').readAsStringSync();
    final main = File('lib/main.dart').readAsStringSync();
    final webUrlStrategy = File(
      'lib/src/ui/url_strategy_web.dart',
    ).readAsStringSync();
    final nginx = File(
      '../../deploy/mellon_v2/nginx.conf.template',
    ).readAsStringSync();
    expect(controller, contains("Uri.base.resolve('/auth/callback')"));
    expect(controller, contains("Uri.parse('mellon-v2://auth/callback')"));
    expect(router, contains("path: '/auth/callback'"));
    expect(router, contains("path: '/callback'"));
    expect(main, contains('configureUrlStrategy();'));
    expect(webUrlStrategy, contains('usePathUrlStrategy()'));
    expect(nginx, contains(r'^/(oauth|v1)(/|$)'));
    expect(nginx, isNot(contains(r'^/(auth|oauth|v1)')));
  });

  test('web control-plane traffic is same-origin and edge proxied', () {
    final main = File('lib/main.dart').readAsStringSync();
    final deployment = File(
      '../../deploy/mellon_v2/README.md',
    ).readAsStringSync();
    final nginx = File(
      '../../deploy/mellon_v2/nginx.conf.template',
    ).readAsStringSync();
    expect(main, contains('final baseUri = kIsWeb'));
    expect(main, contains('? Uri.parse(Uri.base.origin)'));
    expect(deployment, isNot(contains('MELLON_CONTROL_PLANE_URL')));
    expect(nginx, contains(r'^/(oauth|v1)(/|$)'));
    expect(nginx, contains('proxy_pass http://host.docker.internal:'));
  });
}
