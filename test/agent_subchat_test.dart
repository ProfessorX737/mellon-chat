import 'package:flutter_test/flutter_test.dart';
import 'package:matrix/matrix.dart';
import 'package:matrix/src/models/timeline_chunk.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fluffychat/ai_stream/agent_subchat.dart';
import 'package:fluffychat/ai_stream/ai_stream_model.dart';
import 'package:fluffychat/ai_stream/mellon_response.dart';
import 'package:fluffychat/config/setting_keys.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/display_event_extension.dart';
import 'package:fluffychat/utils/matrix_sdk_extensions/filtered_timeline_extension.dart';

import 'utils/test_client.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await AppSettings.init(loadWebConfigFile: false);
  });

  test('indexed subchats render without a loaded timeline', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(
      id: '!agent:example.invalid',
      client: client,
      roomAccountData: {
        agentSubchatsRoomAccountDataKey: BasicEvent(
          type: agentSubchatsRoomAccountDataKey,
          content: {
            'version': 1,
            'subchats': {
              r'$root': {
                'threadRootEventId': r'$root',
                'title': 'Planning notes',
                'preview': 'Sketch the migration',
                'updatedAt': '2026-05-19T00:00:00Z',
                'replyCount': 3,
                'canRename': true,
              },
            },
          },
        ),
      },
    );

    final subchats = mergeAgentSubchats(room: room);

    expect(subchats, hasLength(1));
    expect(subchats.single.threadRootEventId, r'$root');
    expect(subchats.single.title, 'Planning notes');
    expect(subchats.single.preview, 'Sketch the migration');
    expect(subchats.single.replyCount, 3);
    expect(subchats.single.canRename, isTrue);
  });

  test('indexed rename wins over a default server title', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(
      id: '!agent:example.invalid',
      client: client,
      roomAccountData: {
        agentSubchatsRoomAccountDataKey: BasicEvent(
          type: agentSubchatsRoomAccountDataKey,
          content: {
            'version': 1,
            'subchats': {
              r'$root': {
                'threadRootEventId': r'$root',
                'title': 'Renamed subchat',
                'preview': 'Old preview',
                'updatedAt': '2026-05-19T00:00:00Z',
                'replyCount': 1,
                'canRename': true,
              },
            },
          },
        ),
      },
    );

    final subchats = mergeAgentSubchats(
      room: room,
      serverSubchats: [
        AgentSubchat(
          threadRootEventId: r'$root',
          title: defaultAgentSubchatTitle,
          preview: 'Fresh reply',
          updatedAt: DateTime.parse('2026-05-19T01:00:00Z'),
          replyCount: 2,
          canRename: false,
        ),
      ],
    );

    expect(subchats.single.title, 'Renamed subchat');
    expect(subchats.single.preview, 'Fresh reply');
    expect(subchats.single.replyCount, 2);
    expect(subchats.single.canRename, isTrue);
  });

  test(
    'manual indexed rename survives generated timeline title sync',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      FakeMatrixApi.client = client;
      final room = Room(
        id: '!agent:example.invalid',
        client: client,
        roomAccountData: {
          agentSubchatsRoomAccountDataKey: BasicEvent(
            type: agentSubchatsRoomAccountDataKey,
            content: {
              'version': 1,
              'subchats': {
                r'$root': {
                  'threadRootEventId': r'$root',
                  'title': 'Manual title',
                  'isTitleManual': true,
                  'preview': 'Old preview',
                  'updatedAt': '2026-05-19T00:00:00Z',
                  'replyCount': 1,
                  'canRename': true,
                },
              },
            },
          ),
        },
      );

      await upsertAgentSubchatIndexEntries(
        room: room,
        subchats: [
          AgentSubchat(
            threadRootEventId: r'$root',
            title: 'First user message became generated title',
            preview: 'Latest bot reply',
            updatedAt: DateTime.parse('2026-05-19T01:00:00Z'),
            replyCount: 3,
            canRename: true,
          ),
        ],
      );

      final entry = agentSubchatIndexEntryForRoom(room, r'$root');
      expect(entry?.title, 'Manual title');
      expect(entry?.isTitleManual, isTrue);
      expect(entry?.preview, 'Latest bot reply');
      expect(entry?.replyCount, 3);
    },
  );

  test('mellon display event prefers the completed stream edit', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final source = Event.fromJson({
      'type': EventTypes.Message,
      'content': {'body': 'Starting...', 'msgtype': MessageTypes.Text},
      'event_id': r'$source',
      'sender': '@case:example.invalid',
      'origin_server_ts': 1000,
    }, room);

    Map<String, dynamic> editJson({
      required String eventId,
      required String body,
      required String status,
    }) => {
      'type': EventTypes.Message,
      'content': {
        'body': '* $body',
        'msgtype': MessageTypes.Text,
        'm.new_content': {
          'body': body,
          'msgtype': MessageTypes.Text,
          'org.mellonchat.ai_stream': {'status': status},
        },
        'm.relates_to': {
          'event_id': r'$source',
          'rel_type': RelationshipTypes.edit,
        },
      },
      'event_id': eventId,
      'sender': '@case:example.invalid',
      'origin_server_ts': 2000,
    };

    final completeEdit = Event.fromJson(
      editJson(
        eventId: r'$complete',
        body: 'Want full abstracts for any of these? I can pull them next.',
        status: 'complete',
      ),
      room,
    );
    final partialEdit = Event.fromJson(
      editJson(
        eventId: r'$partial',
        body: 'Want full abstracts for any of these? I',
        status: 'streaming',
      ),
      room,
    );
    final timeline = Timeline(
      chunk: TimelineChunk(events: [source, completeEdit, partialEdit]),
      room: room,
    );

    final displayEvent = source.getMellonDisplayEvent(timeline);

    expect(displayEvent.body, endsWith('I can pull them next.'));
    expect(
      displayEvent.content.aiStreamContent?.status,
      AIStreamStatus.complete,
    );
  });

  test(
    'same-timestamp attention and terminal edits outrank streaming',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!agent:example.invalid', client: client);

      for (final status in <Object>[
        'needs_input',
        'blocked',
        'complete',
        'completed',
        'final',
        'failed',
        'error',
        'cancelled',
        'canceled',
        'interrupted',
        'future_terminal_status',
        42,
      ]) {
        final source = Event.fromJson({
          'type': EventTypes.Message,
          'content': {'body': 'Starting...', 'msgtype': MessageTypes.Text},
          'event_id': r'$source',
          'sender': '@case:example.invalid',
          'origin_server_ts': 1000,
        }, room);
        Map<String, dynamic> edit(String eventId, String body, Object value) =>
            {
              'type': EventTypes.Message,
              'content': {
                'body': '* $body',
                'msgtype': MessageTypes.Text,
                'm.new_content': {
                  'body': body,
                  'msgtype': MessageTypes.Text,
                  'org.mellonchat.ai_stream': {'status': value},
                },
                'm.relates_to': {
                  'event_id': r'$source',
                  'rel_type': RelationshipTypes.edit,
                },
              },
              'event_id': eventId,
              'sender': '@case:example.invalid',
              'origin_server_ts': 2000,
            };
        final active = Event.fromJson(
          edit(r'$active', 'A much longer partial streaming body', 'streaming'),
          room,
        );
        final resolved = Event.fromJson(
          edit(r'$resolved', 'Done', status),
          room,
        );
        final timeline = Timeline(
          chunk: TimelineChunk(events: [source, resolved, active]),
          room: room,
        );

        expect(
          source.getMellonDisplayEvent(timeline).eventId,
          r'$resolved',
          reason: '$status',
        );
        if (status is! String) {
          expect(
            source
                .getMellonDisplayEvent(timeline)
                .content
                .aiStreamContent
                ?.status,
            AIStreamStatus.interrupted,
          );
        }
      }
    },
  );

  test(
    'same-sequence native response attention and terminal states outrank active states',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!agent:example.invalid', client: client);

      Event snapshot(String eventId, String status) => Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': status,
          'msgtype': MessageTypes.Text,
          mellonResponseContentKey: {
            'response_id': 'answer-1',
            'sequence': 3,
            'kind': 'snapshot',
            'status': status,
          },
          'org.mellonchat.ai_stream': {'status': status},
        },
        'event_id': eventId,
        'sender': '@case:example.invalid',
        'origin_server_ts': 2000,
      }, room);

      final streaming = snapshot(r'$streaming', 'streaming');
      for (final status in [
        'needs_input',
        'blocked',
        'complete',
        'failed',
        'cancelled',
        'interrupted',
      ]) {
        expect(
          compareMellonResponseEvents(
            streaming,
            snapshot(r'$resolved', status),
          ),
          lessThan(0),
          reason: status,
        );
      }
    },
  );

  test(
    'native response snapshots collapse to the latest visible event',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!agent:example.invalid', client: client);
      final root = Event.fromJson({
        'type': EventTypes.Message,
        'content': {'body': 'Research this', 'msgtype': MessageTypes.Text},
        'event_id': r'$root',
        'sender': '@alice:example.invalid',
        'origin_server_ts': 1000,
      }, room);

      Map<String, dynamic> snapshotJson({
        required String eventId,
        required String body,
        required int sequence,
        required String status,
      }) => {
        'type': EventTypes.Message,
        'content': {
          'body': body,
          'msgtype': MessageTypes.Text,
          mellonResponseContentKey: {
            'response_id': 'answer-1',
            'sequence': sequence,
            'thread_root_event_id': r'$root',
            'kind': 'snapshot',
            'status': status,
          },
          'org.mellonchat.ai_stream': {'status': status},
          'm.relates_to': {
            'event_id': r'$root',
            'rel_type': RelationshipTypes.thread,
          },
        },
        'event_id': eventId,
        'sender': '@case:example.invalid',
        'origin_server_ts': 2000 + sequence,
      };

      final partial = Event.fromJson(
        snapshotJson(
          eventId: r'$partial',
          body: 'The answer starts',
          sequence: 1,
          status: 'streaming',
        ),
        room,
      );
      final complete = Event.fromJson(
        snapshotJson(
          eventId: r'$complete',
          body: 'The answer starts and finishes.',
          sequence: 2,
          status: 'complete',
        ),
        room,
      );
      final timeline = Timeline(
        chunk: TimelineChunk(events: [root, partial, complete]),
        room: room,
      );

      final visible = timeline.events.filterByVisibleInGui(threadId: r'$root');

      expect(visible.map((event) => event.eventId), [r'$root', r'$complete']);
      expect(partial.getMellonDisplayEvent(timeline).eventId, r'$complete');
      expect(
        partial.getMellonDisplayEvent(timeline).body,
        endsWith('finishes.'),
      );
    },
  );

  test(
    'synthetic subchat roots stay durable but hidden from the thread',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!agent:example.invalid', client: client);
      final root = Event.fromJson({
        'type': EventTypes.Message,
        'content': buildAgentSubchatRootContent(
          agentUserId: '@case:example.invalid',
        ),
        'event_id': r'$root',
        'sender': '@alice:example.invalid',
        'origin_server_ts': 1000,
      }, room);
      final reply = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': 'First real response',
          'msgtype': MessageTypes.Text,
          'm.relates_to': {
            'event_id': r'$root',
            'rel_type': RelationshipTypes.thread,
          },
        },
        'event_id': r'$reply',
        'sender': '@case:example.invalid',
        'origin_server_ts': 2000,
      }, room);

      expect(
        [root, reply]
            .filterByVisibleInGui(threadId: r'$root')
            .map((event) => event.eventId),
        [r'$reply'],
      );
      expect(
        [root, reply]
            .filterByVisibleInGui(
              threadId: r'$root',
              exceptionEventId: r'$root',
            )
            .map((event) => event.eventId),
        [r'$root', r'$reply'],
        reason: 'Explicit event lookup must still be able to reveal the root',
      );
    },
  );

  test('ordinary user-authored thread roots remain visible', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final root = Event.fromJson({
      'type': EventTypes.Message,
      'content': {'body': 'Research this', 'msgtype': MessageTypes.Text},
      'event_id': r'$root',
      'sender': '@alice:example.invalid',
      'origin_server_ts': 1000,
    }, room);

    expect(
      [
        root,
      ].filterByVisibleInGui(threadId: r'$root').map((event) => event.eventId),
      [r'$root'],
    );
  });

  test('31-second intermediate media keeps a live stream active', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Generating an image...',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {'status': 'streaming'},
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - const Duration(seconds: 31).inMilliseconds,
    }, room);
    final image = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'generated-image.png',
        'msgtype': MessageTypes.Image,
        'url': 'mxc://example.invalid/image',
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$image',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now,
    }, room);
    final timeline = Timeline(
      chunk: TimelineChunk(events: [stream, image]),
      room: room,
    );

    final activity = aiStreamActivityForTimeline(
      timeline,
      threadRootEventId: r'$root',
    );

    expect(activity.activeContent?.status, AIStreamStatus.streaming);
    expect(activity.latestStatus, AIStreamStatus.streaming);
    expect(activity.mediaTerminatedStaleStream, isFalse);
    expect(activity.terminatingMediaEvent, isNull);
  });

  test('an actually expired stream fails closed as interrupted', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Still working...',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {'status': 'streaming'},
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts':
          now - aiStreamActivityStaleAfter.inMilliseconds - 1000,
    }, room);
    final activity = aiStreamActivityForTimeline(
      Timeline(
        chunk: TimelineChunk(events: [stream]),
        room: room,
      ),
      threadRootEventId: r'$root',
    );

    expect(activity.activeContent, isNull);
    expect(activity.latestStatus, AIStreamStatus.interrupted);
    expect(activity.mediaTerminatedStaleStream, isFalse);
  });

  test('activity preserves attention and terminal lifecycle status', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final expectedStatuses = <String, AIStreamStatus>{
      'needs_input': AIStreamStatus.needsInput,
      'blocked': AIStreamStatus.blocked,
      'failed': AIStreamStatus.failed,
      'cancelled': AIStreamStatus.cancelled,
      'interrupted': AIStreamStatus.interrupted,
      'complete': AIStreamStatus.complete,
    };

    for (final entry in expectedStatuses.entries) {
      final lifecycleEvent = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': entry.key,
          'msgtype': MessageTypes.Text,
          'org.mellonchat.ai_stream': {'status': entry.key},
          'm.relates_to': {
            'event_id': r'$root',
            'rel_type': RelationshipTypes.thread,
          },
        },
        'event_id': r'$lifecycle',
        'sender': '@xavier2:example.invalid',
        'origin_server_ts': now,
      }, room);
      final activity = aiStreamActivityForTimeline(
        Timeline(
          chunk: TimelineChunk(events: [lifecycleEvent]),
          room: room,
        ),
        threadRootEventId: r'$root',
      );

      expect(activity.latestStatus, entry.value, reason: entry.key);
      expect(activity.isRunning, isFalse, reason: entry.key);
    }
  });

  test('fresh same-bot media does not end a still-active response', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Preparing several artifacts...',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {
          'status': 'streaming',
          'completed_tools': [
            {'name': 'web_search', 'status': 'completed'},
          ],
        },
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - 1000,
    }, room);
    final intermediateImage = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'first-draft.png',
        'msgtype': MessageTypes.Image,
        'url': 'mxc://example.invalid/first-draft',
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$image',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now,
    }, room);
    final timeline = Timeline(
      chunk: TimelineChunk(events: [stream, intermediateImage]),
      room: room,
    );

    final activity = aiStreamActivityForTimeline(
      timeline,
      threadRootEventId: r'$root',
    );

    expect(activity.activeContent?.status, AIStreamStatus.streaming);
    expect(activity.mediaTerminatedStaleStream, isFalse);
  });

  test('fresh media ends a completed matching media tool', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Image tool finished',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {
          'status': 'streaming',
          'completed_tools': [
            {'name': 'image_generation', 'status': 'completed'},
          ],
        },
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - 300,
    }, room);
    final image = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'result.png',
        'msgtype': MessageTypes.Image,
        'url': 'mxc://example.invalid/result',
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$image',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now,
    }, room);
    final activity = aiStreamActivityForTimeline(
      Timeline(
        chunk: TimelineChunk(events: [stream, image]),
        room: room,
      ),
      threadRootEventId: r'$root',
    );

    expect(activity.mediaTerminatedStaleStream, isTrue);
    expect(activity.mediaMatchedCompletedTool, isTrue);
    expect(activity.mediaMatchedResponse, isFalse);
    expect(activity.mediaQuietPeriod, const Duration(milliseconds: 300));
  });

  test('response-correlated media can end a fresh active response', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic> responseMeta(String kind) => {
      'response_id': 'answer-1',
      'sequence': 1,
      'thread_root_event_id': r'$root',
      'kind': kind,
      'visible': true,
    };
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Generating...',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {'status': 'streaming'},
        mellonResponseContentKey: responseMeta('snapshot'),
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - 1000,
    }, room);
    final image = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'result.png',
        'msgtype': MessageTypes.Image,
        'url': 'mxc://example.invalid/result',
        mellonResponseContentKey: responseMeta('artifact'),
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$image',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now,
    }, room);
    final timeline = Timeline(
      chunk: TimelineChunk(events: [stream, image]),
      room: room,
    );

    final activity = aiStreamActivityForTimeline(
      timeline,
      threadRootEventId: r'$root',
    );

    expect(activity.mediaTerminatedStaleStream, isTrue);
    expect(activity.mediaMatchedResponse, isTrue);
    expect(activity.mediaQuietPeriod, const Duration(seconds: 1));
  });

  test('unrelated newer media does not terminate an agent stream', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Still working',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {'status': 'thinking'},
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - const Duration(seconds: 31).inMilliseconds,
    }, room);
    final userImage = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'reference.png',
        'msgtype': MessageTypes.Image,
        'url': 'mxc://example.invalid/reference',
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$image',
      'sender': '@alice:example.invalid',
      'origin_server_ts': now,
    }, room);
    final timeline = Timeline(
      chunk: TimelineChunk(events: [stream, userImage]),
      room: room,
    );

    final activity = aiStreamActivityForTimeline(
      timeline,
      threadRootEventId: r'$root',
    );

    expect(activity.activeContent?.status, AIStreamStatus.thinking);
    expect(activity.mediaTerminatedStaleStream, isFalse);
    expect(activity.terminatingMediaEvent, isNull);
  });

  test('newer bot sticker terminates its matching completed tool', () async {
    final client = await prepareTestClient(loggedIn: true);
    final room = Room(id: '!agent:example.invalid', client: client);
    final now = DateTime.now().millisecondsSinceEpoch;
    final stream = Event.fromJson({
      'type': EventTypes.Message,
      'content': {
        'body': 'Generating a sticker...',
        'msgtype': MessageTypes.Text,
        'org.mellonchat.ai_stream': {
          'status': 'streaming',
          'completed_tools': [
            {'name': 'sticker_generation', 'status': 'completed'},
          ],
        },
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$stream',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now - 300,
    }, room);
    final sticker = Event.fromJson({
      'type': EventTypes.Sticker,
      'content': {
        'body': 'generated-sticker.png',
        'url': 'mxc://example.invalid/sticker',
        'info': {'mimetype': 'image/png'},
        'm.relates_to': {
          'event_id': r'$root',
          'rel_type': RelationshipTypes.thread,
        },
      },
      'event_id': r'$sticker',
      'sender': '@xavier2:example.invalid',
      'origin_server_ts': now,
    }, room);
    final timeline = Timeline(
      chunk: TimelineChunk(events: [stream, sticker]),
      room: room,
    );

    final activity = aiStreamActivityForTimeline(
      timeline,
      threadRootEventId: r'$root',
    );

    expect(activity.activeContent, isNull);
    expect(activity.mediaTerminatedStaleStream, isTrue);
    expect(activity.terminatingMediaEvent?.eventId, r'$sticker');
    expect(activity.terminatingMediaEvent?.type, EventTypes.Sticker);
    expect(activity.mediaMatchedCompletedTool, isTrue);
    expect(activity.latestStatus, AIStreamStatus.complete);
  });

  test(
    'newer bot text without a terminal status keeps the stream active',
    () async {
      final client = await prepareTestClient(loggedIn: true);
      final room = Room(id: '!agent:example.invalid', client: client);
      final now = DateTime.now().millisecondsSinceEpoch;
      final stream = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': 'Still generating...',
          'msgtype': MessageTypes.Text,
          'org.mellonchat.ai_stream': {'status': 'streaming'},
          'm.relates_to': {
            'event_id': r'$root',
            'rel_type': RelationshipTypes.thread,
          },
        },
        'event_id': r'$stream',
        'sender': '@xavier2:example.invalid',
        'origin_server_ts': now - 1000,
      }, room);
      final progressNote = Event.fromJson({
        'type': EventTypes.Message,
        'content': {
          'body': 'Almost there',
          'msgtype': MessageTypes.Text,
          'm.relates_to': {
            'event_id': r'$root',
            'rel_type': RelationshipTypes.thread,
          },
        },
        'event_id': r'$progress',
        'sender': '@xavier2:example.invalid',
        'origin_server_ts': now,
      }, room);
      final timeline = Timeline(
        chunk: TimelineChunk(events: [stream, progressNote]),
        room: room,
      );

      expect(
        activeAiStreamContentForTimeline(
          timeline,
          threadRootEventId: r'$root',
        )?.status,
        AIStreamStatus.streaming,
      );
    },
  );
}
