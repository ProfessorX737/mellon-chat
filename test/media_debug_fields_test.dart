import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';

import 'package:fluffychat/utils/media_debug_fields.dart';

import 'utils/test_client.dart';

void main() {
  test(
    'media debug fields are useful without exposing media secrets',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!room:example.invalid', client: client);
      final event = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'msgtype': MessageTypes.Image,
          'body': 'private caption that must not be logged',
          'filename': 'private-file-name.png',
          'url': 'mxc://example.invalid/private-media-id',
          'info': {'mimetype': 'image/png', 'w': 1024, 'h': 1024, 'size': 2048},
          'm.relates_to': {
            'rel_type': RelationshipTypes.thread,
            'event_id': r'$thread',
          },
        },
        'event_id': r'$image',
        'sender': '@bot:example.invalid',
        'origin_server_ts': 1000,
      }, room);

      final fields = mediaEventDebugFields(event);

      expect(fields['message_type'], MessageTypes.Image);
      expect(fields['has_mxc_url'], isTrue);
      expect(fields['width'], 1024);
      expect(fields['height'], 1024);
      expect(fields['declared_size_bytes'], 2048);
      expect(fields['relationship_event_id'], r'$thread');
      expect(fields['body_length'], 39);

      final serialized = fields.toString();
      expect(serialized, isNot(contains('private caption')));
      expect(serialized, isNot(contains('private-file-name')));
      expect(serialized, isNot(contains('private-media-id')));
    },
  );
}
