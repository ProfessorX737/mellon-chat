import 'package:web/web.dart' as web;

Future<bool> navigateToAuthorization(Uri uri) async {
  web.window.location.assign(uri.toString());
  return true;
}
