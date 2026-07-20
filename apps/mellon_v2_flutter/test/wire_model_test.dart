import 'package:flutter_test/flutter_test.dart';
import 'package:mellon_v2_flutter/src/models.dart';

void main() {
  test('canonical host, device, thread, and turn fields decode exactly', () {
    final host = MellonHost.fromJson({
      'id': 'host-1',
      'displayName': 'Studio',
      'platform': 'macOS',
      'status': 'busy',
      'lastSeenAt': '2026-07-20T00:00:00Z',
      'revokedAt': null,
    });
    expect(host.name, 'Studio');
    expect(host.state, PresenceState.busy);

    final device = EnrolledDevice.fromJson({
      'id': 'device-1',
      'displayName': 'Phone',
      'platform': 'iOS',
      'roles': ['viewer', 'approver'],
      'createdAt': '2026-07-20T00:00:00Z',
      'lastSeenAt': '2026-07-20T00:00:00Z',
      'revokedAt': null,
    });
    expect(device.name, 'Phone');
    expect(device.role, 'approver');

    final thread = Conversation.fromJson({
      'id': 'thread-1',
      'projectId': 'project-1',
      'title': 'Independent',
      'model': null,
      'hostId': 'host-1',
      'createdAt': '2026-07-20T00:00:00Z',
      'updatedAt': '2026-07-20T00:00:00Z',
      'lastActivityAt': '2026-07-20T01:00:00Z',
      'archivedAt': '2026-07-20T02:00:00Z',
    });
    expect(thread.archived, isTrue);
    expect(thread.model, isEmpty);

    final turn = TurnSnapshot.fromJson({
      'id': 'turn-1',
      'threadId': 'thread-1',
      'status': 'waitingForApproval',
    });
    expect(turn.phase, TurnPhase.waitingForApproval);
    expect(turn.phase.isTerminal, isFalse);
  });
}
