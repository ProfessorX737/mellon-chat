import 'package:url_launcher/url_launcher.dart';

Future<bool> navigateToAuthorization(Uri uri) =>
    launchUrl(uri, mode: LaunchMode.externalApplication);
