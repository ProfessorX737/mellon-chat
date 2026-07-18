import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:fluffychat/utils/dev_log_sink.dart';

void main() {
  test(
    'sanitizes identifiers and sensitive text before local or remote use',
    () {
      final payload = DevLogSink.sanitizePayloadForTesting(
        'mellon.project_chat.open_done',
        {
          'room_id': '!private-room:example.test',
          'project_room_id': '!private-project:example.test',
          'room_client_user_id': '@private-user:example.test',
          'event_id': r'$private-event',
          'conversation_key':
              r'!private-room:example.test:thread:$private-event',
          'error': 'private failure details',
          'stack': '/Users/private/source.dart:20',
          'body': 'Private message contents',
          'active_subchat_title': 'Private conversation title',
          'uri_path': '/rooms/!private-room:example.test',
          'note': 'opened by @private-user:example.test',
          'values': [1, 2, 3],
        },
      );

      final encoded = jsonEncode(payload);
      expect(encoded, isNot(contains('private-room')));
      expect(encoded, isNot(contains('private-project')));
      expect(encoded, isNot(contains('private-user')));
      expect(encoded, isNot(contains('private-event')));
      expect(encoded, isNot(contains('private failure')));
      expect(encoded, isNot(contains('Private message contents')));
      expect(encoded, isNot(contains('/Users/private')));
      expect(encoded, isNot(contains('Private conversation')));
      expect(payload['room_id'], matches(r'^room_[a-f0-9]{16}$'));
      expect(payload['project_room_id'], matches(r'^room_[a-f0-9]{16}$'));
      expect(payload['room_client_user_id'], matches(r'^user_[a-f0-9]{16}$'));
      expect(payload['event_id'], matches(r'^event_[a-f0-9]{16}$'));
      expect(
        payload['conversation_key'],
        matches(r'^conversation_[a-f0-9]{16}$'),
      );
      expect(payload['has_error'], isTrue);
      expect(payload['has_stack'], isTrue);
      expect(payload['has_body'], isTrue);
      expect(payload['has_active_subchat_title'], isTrue);
      expect(payload['has_uri_path'], isTrue);
      expect(payload['values_count'], 3);
    },
  );

  test('caller cannot replace the authoritative envelope or build fields', () {
    final payload = DevLogSink.sanitizePayloadForTesting('bad event', {
      'source': 'attacker',
      'event': 'attacker.event',
      'server_time': '1900-01-01T00:00:00Z',
      'build_id': 'attacker-build',
      'git_sha': 'attacker-sha',
    });

    expect(payload['source'], 'mellon-web');
    expect(payload['event'], 'mellon.invalid_event');
    expect(payload['server_time'], isNull);
    expect(payload['build_id'], isNot('attacker-build'));
    expect(payload['git_sha'], isNot('attacker-sha'));
    expect(payload['session_id'], matches(r'^session_[a-f0-9]{16}$'));
  });

  test(
    'pseudonyms are stable within a logging session and values are capped',
    () {
      final first = DevLogSink.sanitizePayloadForTesting('mellon.test.event', {
        'room_id': '!same-room:example.test',
        'elapsed_ms': double.infinity,
        'count': 1e30,
        'reason': List.filled(500, 'x').join(),
      });
      final second = DevLogSink.sanitizePayloadForTesting('mellon.test.event', {
        'room_id': '!same-room:example.test',
      });

      expect(first['room_id'], second['room_id']);
      expect(first.containsKey('elapsed_ms'), isFalse);
      expect(first['count'], 1000000000000);
      expect(first['has_reason'], isNull);
      expect(first['reason'], matches(r'^[A-Za-z0-9_.+-]{1,80}$'));
    },
  );

  test('camelCase IDs and future string fields fail closed', () {
    final payload = DevLogSink.sanitizePayloadForTesting('mellon.test.event', {
      'conversationId': '!private-conversation:example.test',
      'roomId': '!private-room:example.test',
      'preview': 'Private message preview',
      'rawValue': 'Private raw value',
      'newStringField': 'Private future data',
    });
    final encoded = jsonEncode(payload);

    expect(encoded, isNot(contains('private')));
    expect(payload['conversation_id'], matches(r'^conversation_[a-f0-9]{16}$'));
    expect(payload['room_id'], matches(r'^room_[a-f0-9]{16}$'));
    expect(payload['has_preview'], isTrue);
    expect(payload['has_raw_value'], isTrue);
    expect(payload['has_new_string_field'], isTrue);
  });
}
