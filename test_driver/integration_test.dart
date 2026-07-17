import 'dart:io';
import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() async {
  try {
    await integrationDriver(
      onScreenshot: (screenshotName, screenshotBytes, [args]) async {
        final image = await File(
          'screenshots/$screenshotName.png',
        ).create(recursive: true);
        image.writeAsBytesSync(screenshotBytes);
        return true;
      },
    );
  } catch (error, stackTrace) {
    stderr.writeln('Integration test failed: $error\n$stackTrace');
    rethrow;
  }
}
