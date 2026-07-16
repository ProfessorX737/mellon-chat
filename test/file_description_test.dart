import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:fluffychat/utils/file_description.dart';

import 'utils/test_client.dart';

void main() {
  test(
    'media captions use the plain Matrix body instead of raw HTML',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!room:example.invalid', client: client);
      final event = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'msgtype': MessageTypes.Image,
          'body': 'mocha gym arc has gone too far 😌💪',
          'filename': 'mocha.png',
          'format': 'org.matrix.custom.html',
          'formatted_body': '<p>mocha gym arc has gone too far 😌💪</p>',
          'url': 'mxc://example.invalid/mocha',
        },
        'event_id': r'$image',
        'sender': '@xavier2:example.invalid',
        'origin_server_ts': 1000,
      }, room);

      expect(event.fileDescription, 'mocha gym arc has gone too far 😌💪');
    },
  );
}
