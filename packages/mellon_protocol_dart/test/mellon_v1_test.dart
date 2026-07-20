import 'package:mellon_protocol_dart/mellon_protocol_dart.dart';
import 'package:test/test.dart';

void main() {
  test('terminal states are authoritative', () {
    expect(MellonTurnStatus.completed.isTerminal, isTrue);
    expect(MellonTurnStatus.failed.isTerminal, isTrue);
    expect(MellonTurnStatus.interrupted.isTerminal, isTrue);
    expect(MellonTurnStatus.reconnecting.isTerminal, isFalse);
  });

  test('thread envelope round trips without a parent transcript', () {
    const thread = MellonThread(
      id: 'thread_01',
      projectId: 'project_01',
      title: 'Independent conversation',
      hostId: 'host_01',
      createdAt: '2026-07-20T00:00:00Z',
      updatedAt: '2026-07-20T00:00:00Z',
      lastActivityAt: '2026-07-20T00:00:00Z',
    );
    const envelope = MellonEnvelope<MellonThread>(data: thread);
    final json = envelope.toJson((value) => value.toJson());
    final decoded = MellonEnvelope<MellonThread>.fromJson(
      json,
      MellonThread.fromJson,
    );
    expect(decoded.protocolVersion, mellonProtocolVersion);
    expect(decoded.data.id, thread.id);
    expect(json.toString(), isNot(contains('parent')));
    expect(json.toString(), isNot(contains('query')));
  });

  test('unknown protocol versions fail closed', () {
    expect(
      () => MellonEnvelope<MellonThread>.fromJson(<String, Object?>{
        'protocolVersion': '2.0',
        'data': <String, Object?>{},
      }, MellonThread.fromJson),
      throwsFormatException,
    );
  });
}
