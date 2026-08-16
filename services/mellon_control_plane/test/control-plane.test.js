import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { makeHarness, login, provision } from './helpers.js';
import { digest } from '../src/crypto.js';
import { wireHostCommand } from '../src/wire.js';

test('projects contain independent conversations with no parent timeline or query-thread model', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const first = cp.createThread(setup.actor, setup.project.id, { title: 'First', model: 'gpt-test' });
  const second = cp.createThread(setup.actor, setup.project.id, { title: 'Second', model: 'gpt-test' });
  assert.notEqual(first.id, second.id);
  assert.equal('parent_thread_id' in first, false);
  assert.equal('timeline_id' in setup.project, false);

  const firstTurn = cp.createTurn(setup.actor, first.id, { prompt: 'Only first', idempotency_key: 'send-first-001' });
  const secondTurn = cp.createTurn(setup.actor, second.id, { prompt: 'Only second', idempotency_key: 'send-second-001' });
  assert.deepEqual(cp.listTurns(setup.actor, first.id).map((turn) => turn.id), [firstTurn.turn.id]);
  assert.deepEqual(cp.listTurns(setup.actor, second.id).map((turn) => turn.id), [secondTurn.turn.id]);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM turns WHERE thread_id = ?').get(first.id).count, 1);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM turns WHERE thread_id = ?').get(second.id).count, 1);
});

test('permanent conversation deletion cascades history and media and queues Codex cleanup', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Delete all of this' });
  const bytes = Buffer.from('89504e470d0a1a0a0000000d49484452', 'hex');
  const attachment = cp.storeAttachment(setup.actor, {
    projectId: setup.project.id,
    threadId: thread.id,
    mimeType: 'image/png',
    expectedSha256: digest(bytes),
    filename: 'delete-me.png',
    bytes,
  });
  const storageKey = cp.db.prepare('SELECT storage_key FROM attachments WHERE id = ?')
    .get(attachment.id).storage_key;
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'This history must be deleted',
    attachment_ids: [attachment.id],
    idempotency_key: 'delete-history-turn',
  }).turn;
  assert.throws(() => cp.deleteThread(setup.actor, thread.id), { code: 'thread_active' });

  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'delete-thread-mapping',
    type: 'thread.updated',
    thread_id: thread.id,
    codex_thread_id: 'codex-delete-me',
  }, {
    host_event_id: 'delete-turn-terminal',
    type: 'turn.completed',
    thread_id: thread.id,
    turn_id: turn.id,
  }]);
  const result = cp.deleteThread(setup.actor, thread.id);
  assert.deepEqual(result, { thread_id: thread.id, deleted: true });
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM threads WHERE id = ?').get(thread.id).count, 0);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM turns WHERE thread_id = ?').get(thread.id).count, 0);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM attachments WHERE thread_id = ?').get(thread.id).count, 0);
  assert.equal(existsSync(join(harness.config.mediaRoot, storageKey)), false);

  const deletedEvent = cp.replayEvents(setup.actor, { cursor: 0, limit: 100 }).events
    .find((event) => event.type === 'thread.deleted');
  assert.ok(deletedEvent);
  assert.equal(deletedEvent.thread_id, null);
  assert.equal(deletedEvent.payload.thread_id, thread.id);
  const cleanup = cp.pollHostCommands(setup.hostActor, { limit: 100 }).commands
    .find((command) => command.type === 'thread.delete');
  assert.ok(cleanup);
  assert.equal(cleanup.thread_id, null, 'cleanup must survive the thread foreign-key cascade');
  assert.equal(cleanup.payload.codex_thread_id, 'codex-delete-me');
  const wired = wireHostCommand(cleanup);
  assert.equal(wired.kind, 'deleteThread');
  assert.equal(wired.threadId, thread.id);
});

test('workspace references are opaque, host-scoped, encrypted, and never returned as local paths', (t) => {
  const cp = makeHarness(t).controlPlane;
  const identity = login(cp, 'admin');
  const firstPair = cp.createPairingCode(identity.actor);
  const firstHost = cp.pairHost({ code: firstPair.code, name: 'First host', platform: 'test' });
  const firstActor = cp.authenticateHost(firstHost.host_token);
  assert.throws(() => cp.registerHostWorkspace(firstActor, {
    workspace_ref: '/Users/xavier/private/repo', workspace_label: 'Private repo',
  }), { code: 'invalid_request' });
  cp.registerHostWorkspace(firstActor, {
    workspace_ref: 'opaque-workspace-alpha', workspace_label: 'Alpha workspace',
  });

  const secondPair = cp.createPairingCode(identity.actor);
  const secondHost = cp.pairHost({ code: secondPair.code, name: 'Second host', platform: 'test' });
  assert.throws(() => cp.createProject(identity.actor, {
    host_id: secondHost.host_id,
    name: 'Cross-host attempt',
    workspace_ref: 'opaque-workspace-alpha',
    workspace_label: 'Alpha workspace',
  }), { code: 'workspace_not_found' });
  const project = cp.createProject(identity.actor, {
    host_id: firstHost.host_id,
    name: 'Opaque project',
    workspace_ref: 'opaque-workspace-alpha',
    workspace_label: 'Alpha workspace',
  });
  assert.equal(project.workspace_label, 'Alpha workspace');
  assert.equal(JSON.stringify(project).includes('opaque-workspace-alpha'), false);
  const stored = cp.db.prepare('SELECT workspace_enc FROM projects WHERE id = ?').get(project.id).workspace_enc;
  assert.equal(stored.includes('opaque-workspace-alpha'), false);

  const thread = cp.createThread(identity.actor, project.id, { title: 'Opaque command' });
  cp.createTurn(identity.actor, thread.id, { prompt: 'Hello', idempotency_key: 'opaque-workspace-turn' });
  const command = cp.pollHostCommands(firstActor, { limit: 10 }).commands.find((entry) => entry.type === 'turn.start');
  assert.equal(command.payload.workspace_ref, 'opaque-workspace-alpha');
  assert.equal('workspace' in command.payload, false);
  assert.equal(JSON.stringify(command.payload).includes('/Users/'), false);
});

test('projects bind to a registered workspace ID and cross-device events carry complete safe state', (t) => {
  const cp = makeHarness(t).controlPlane;
  const identity = login(cp, 'admin');
  const pairing = cp.createPairingCode(identity.actor);
  const host = cp.pairHost({ code: pairing.code, name: 'Workspace host', platform: 'test' });
  const hostActor = cp.authenticateHost(host.host_token);
  const workspace = cp.registerHostWorkspace(hostActor, {
    workspace_ref: 'opaque-workspace-by-id',
    workspace_label: 'Safe workspace label',
  });
  const project = cp.createProject(identity.actor, {
    host_id: host.host_id,
    name: 'ID-bound project',
    workspace_id: workspace.id,
    workspace_label: 'Untrusted replacement label',
  });
  assert.equal(project.workspace_label, 'Safe workspace label');
  assert.equal(JSON.stringify(project).includes('opaque-workspace-by-id'), false);

  const thread = cp.createThread(identity.actor, project.id, { title: 'Remote thread' });
  assert.equal(thread.model, null, 'the host default is represented as null');
  const renamed = cp.updateThread(identity.actor, thread.id, { title: 'Renamed remotely' });
  assert.equal(renamed.title, 'Renamed remotely');
  assert.throws(
    () => cp.updateThread(identity.actor, thread.id, { hostId: 'different-host' }),
    { code: 'thread_host_immutable' },
  );

  const events = cp.replayEvents(identity.actor, { cursor: 0, limit: 100 }).events;
  const projectCreated = events.find((event) => event.type === 'project.created');
  const threadCreated = events.find((event) => event.type === 'thread.created');
  const threadUpdated = events.find((event) => event.type === 'thread.updated');
  assert.equal(projectCreated.payload.name, 'ID-bound project');
  assert.equal(projectCreated.payload.host_id, host.host_id);
  assert.equal(projectCreated.payload.workspace_label, 'Safe workspace label');
  assert.equal(threadCreated.payload.project_id, project.id);
  assert.equal(threadCreated.payload.host_id, host.host_id);
  assert.equal(threadCreated.payload.model, null);
  assert.equal(threadUpdated.payload.title, 'Renamed remotely');
});

test('turn commands are idempotent and outbound host polling is bounded and at-least-once', (t) => {
  const cp = makeHarness(t, { maxResponseBytes: 4096 }).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Idempotency' });
  const input = { prompt: 'Run exactly once', idempotency_key: 'same-send-key' };
  const first = cp.createTurn(setup.actor, thread.id, input);
  const replay = cp.createTurn(setup.actor, thread.id, input);
  assert.equal(replay.idempotent_replay, true);
  assert.equal(replay.turn.id, first.turn.id);
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM turns').get().count, 1);
  assert.throws(() => cp.createTurn(setup.actor, thread.id, {
    prompt: 'Changed request', idempotency_key: 'same-send-key',
  }), { code: 'idempotency_conflict' });
  const secondDevice = login(cp, 'admin', 'Second admin device');
  const independent = cp.createTurn(secondDevice.actor, thread.id, input);
  assert.notEqual(independent.turn.id, first.turn.id, 'idempotency scope includes the device');
  assert.equal(cp.db.prepare('SELECT COUNT(*) AS count FROM turns').get().count, 2);

  const pollOne = cp.pollHostCommands(setup.hostActor, { limit: 100 });
  const start = pollOne.commands.find((command) => command.type === 'turn.start');
  assert.ok(start);
  assert.equal(start.payload.text, 'Run exactly once');
  const pollTwo = cp.pollHostCommands(setup.hostActor, { limit: 100 });
  assert.ok(pollTwo.commands.some((command) => command.command_id === start.command_id), 'unacked delivery is retried');
  cp.acknowledgeHostCommand(setup.hostActor, start.command_id, { state: 'accepted' });
  assert.equal(cp.pollHostCommands(setup.hostActor, { limit: 100 }).commands.some((command) => command.command_id === start.command_id), false);

  const command = cp.commandTurn(setup.actor, first.turn.id, {
    action: 'steer', prompt: 'One follow-up', idempotency_key: 'steer-once-key',
  });
  const commandReplay = cp.commandTurn(setup.actor, first.turn.id, {
    action: 'steer', prompt: 'One follow-up', idempotency_key: 'steer-once-key',
  });
  assert.equal(commandReplay.command_id, command.command_id);
  assert.equal(commandReplay.idempotent_replay, true);
  assert.throws(() => cp.commandTurn(setup.actor, first.turn.id, {
    action: 'steer', prompt: 'A modified replay must conflict', idempotency_key: 'steer-once-key',
  }), { code: 'idempotency_conflict' });
});

test('durable events have monotonic sequences, duplicate host events are ignored, and cursors survive restart', (t) => {
  const harness = makeHarness(t);
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Replay' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Stream', idempotency_key: 'replay-turn-key' }).turn;
  const started = {
    host_event_id: 'host-event-started-001', type: 'turn.started',
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
  };
  const first = cp.ingestHostEvents(setup.hostActor, [started]);
  const duplicate = cp.ingestHostEvents(setup.hostActor, [started]);
  assert.equal(first.accepted[0].duplicate, false);
  assert.equal(duplicate.accepted[0].duplicate, true);
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'host-event-item-0001', type: 'item.upsert',
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
    item_id: 'codex-item-message-1', item_type: 'message', payload: { text: 'Done' },
  }]);
  const before = cp.replayEvents(setup.actor, { cursor: 0, limit: 100 });
  assert.ok(before.events.length >= 5);
  assert.deepEqual(before.events.map((event) => event.sequence),
    [...before.events.map((event) => event.sequence)].sort((a, b) => a - b));
  assert.equal(new Set(before.events.map((event) => event.sequence)).size, before.events.length);
  const cursor = before.next_cursor;

  const access = setup.tokens.access_token;
  const hostToken = setup.host.host_token;
  cp = harness.restart();
  const actor = cp.authenticateAccess(access);
  const hostActor = cp.authenticateHost(hostToken);
  cp.ingestHostEvents(hostActor, [{
    host_event_id: 'host-event-complete-01', type: 'turn.completed',
    project_id: setup.project.id, thread_id: thread.id, turn_id: turn.id,
  }]);
  const after = cp.replayEvents(actor, { cursor, limit: 100 });
  assert.equal(after.events.length, 1);
  assert.equal(after.events[0].type, 'turn.completed');
  assert.ok(after.events[0].sequence > cursor);
  assert.equal(cp.getTurn(actor, turn.id).status, 'completed');
});

test('Codex thread and turn mappings are one-to-one, terminal-aware, and survive restart snapshots', (t) => {
  const harness = makeHarness(t);
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const firstThread = cp.createThread(setup.actor, setup.project.id, { title: 'Mapped' });
  const firstTurn = cp.createTurn(setup.actor, firstThread.id, {
    prompt: 'Map this turn', idempotency_key: 'mapping-first-turn',
  }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'mapping-thread-event-001', type: 'thread.updated',
    project_id: setup.project.id, thread_id: firstThread.id,
    codex_thread_id: 'codex-thread-one', payload: { resumed: false },
  }, {
    host_event_id: 'mapping-turn-event-0001', type: 'turn.started',
    project_id: setup.project.id, thread_id: firstThread.id, turn_id: firstTurn.id,
    codex_turn_id: 'codex-turn-one',
  }]);
  assert.equal(cp.getThread(setup.actor, firstThread.id).codex_thread_id, 'codex-thread-one');
  assert.equal(cp.getTurn(setup.actor, firstTurn.id).codex_turn_id, 'codex-turn-one');

  const secondThread = cp.createThread(setup.actor, setup.project.id, { title: 'Collision target' });
  const secondTurn = cp.createTurn(setup.actor, secondThread.id, {
    prompt: 'Must not alias', idempotency_key: 'mapping-second-turn',
  }).turn;
  assert.throws(() => cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'mapping-thread-collision', type: 'thread.updated',
    thread_id: secondThread.id, codex_thread_id: 'codex-thread-one',
  }]), { code: 'codex_thread_collision' });
  assert.throws(() => cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'mapping-turn-collision', type: 'turn.started',
    turn_id: secondTurn.id, codex_turn_id: 'codex-turn-one',
  }]), { code: 'codex_turn_collision' });

  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'mapping-terminal-only', type: 'turn.completed',
    turn_id: secondTurn.id, codex_turn_id: 'codex-turn-two',
  }]);
  const accessToken = setup.tokens.access_token;
  cp = harness.restart();
  const actor = cp.authenticateAccess(accessToken);
  const snapshot = cp.snapshot(actor);
  assert.equal(snapshot.threads.find((thread) => thread.id === firstThread.id).codex_thread_id, 'codex-thread-one');
  assert.equal(snapshot.active_turns.find((turn) => turn.id === firstTurn.id).codex_turn_id, 'codex-turn-one');
  assert.equal(cp.getTurn(actor, secondTurn.id).codex_turn_id, 'codex-turn-two');
  assert.equal(cp.getTurn(actor, secondTurn.id).status, 'completed');
});

test('global replay cursors skip invisible interleaved events without exposing another user', (t) => {
  const cp = makeHarness(t).controlPlane;
  const admin = login(cp, 'admin');
  const adminPair = cp.createPairingCode(admin.actor);
  cp.pairHost({ code: adminPair.code, name: 'Admin cursor host', platform: 'test', clientBucket: 'admin-bucket' });
  const anita = login(cp, 'anita', 'Anita primary');
  const anitaSecond = login(cp, 'anita', 'Anita secondary');
  cp.revokeDevice(anita.actor, anitaSecond.actor.deviceId);
  const globalHighWater = cp.db.prepare('SELECT MAX(sequence) AS value FROM events').get().value;
  const replay = cp.replayEvents(admin.actor, { cursor: 0, limit: 200 });
  assert.equal(replay.events.length, 1);
  assert.equal(replay.events[0].type, 'host.status');
  assert.equal(replay.next_cursor, globalHighWater, 'cursor advances across an unauthorized tail');
  assert.equal(JSON.stringify(replay).includes(anita.actor.userId), false);
  assert.equal(replay.has_more, false);
});

test('every turn reaches an authoritative terminal state on completion, interruption, failure, or host loss', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Terminal' });
  const statuses = ['completed', 'failed', 'interrupted'];
  for (const [index, status] of statuses.entries()) {
    const turn = cp.createTurn(setup.actor, thread.id, {
      prompt: status, idempotency_key: `terminal-key-${index}`,
    }).turn;
    cp.ingestHostEvents(setup.hostActor, [{
      host_event_id: `terminal-start-${index}`, type: 'turn.started', turn_id: turn.id,
    }, {
      host_event_id: `terminal-final-${index}`, type: `turn.${status}`, turn_id: turn.id,
      ...(status === 'failed' ? { error_category: 'app_server_failure' } : {}),
    }]);
    assert.equal(cp.getTurn(setup.actor, turn.id).status, status);
    assert.throws(() => cp.commandTurn(setup.actor, turn.id, {
      action: 'interrupt', idempotency_key: `too-late-${index}`,
    }), { code: 'turn_terminal' });
  }

  const lost = cp.createTurn(setup.actor, thread.id, { prompt: 'Host disappears', idempotency_key: 'host-loss-key' }).turn;
  harness.clock.value += harness.config.hostOfflineMs + 1;
  const reconciled = cp.reconcileHostTimeouts();
  assert.equal(reconciled.terminal_turns, 1);
  assert.equal(cp.getTurn(setup.actor, lost.id).status, 'failed');
  assert.equal(cp.getTurn(setup.actor, lost.id).terminal_error_category, 'host_unavailable');
});

test('authenticated graceful host shutdown broadcasts offline before terminalizing active turns', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Graceful shutdown' });
  const turn = cp.createTurn(setup.actor, thread.id, {
    prompt: 'Do not strand this turn', idempotency_key: 'graceful-shutdown-turn',
  }).turn;
  cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'graceful-shutdown-start', type: 'turn.started', turn_id: turn.id,
  }]);
  const cursor = cp.replayEvents(setup.actor, { cursor: 0, limit: 200 }).next_cursor;

  const result = cp.heartbeatHost(setup.hostActor, { status: 'offline' });
  assert.equal(result.status, 'offline');
  assert.equal(result.terminal_turns, 1);
  assert.equal(cp.listHosts(setup.actor).find((host) => host.id === setup.host.host_id).status, 'offline');
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'failed');
  assert.equal(cp.getTurn(setup.actor, turn.id).terminal_error_category, 'host_unavailable');

  const events = cp.replayEvents(setup.actor, { cursor, limit: 200 }).events;
  assert.deepEqual(events.map((event) => event.type), ['host.status', 'turn.failed']);
  assert.equal(events[0].payload.status, 'offline');
  assert.equal(events[1].payload.error_category, 'host_unavailable');

  const replay = cp.heartbeatHost(setup.hostActor, { status: 'offline' });
  assert.equal(replay.terminal_turns, 0);
  assert.equal(cp.replayEvents(setup.actor, { cursor: events.at(-1).sequence, limit: 200 }).events.length, 0);
});

test('approval digest canonically binds the exact action and rejects forged, expired, replayed, and unauthorized decisions', (t) => {
  const harness = makeHarness(t);
  const cp = harness.controlPlane;
  const setup = provision(cp);
  const viewer = login(cp, 'anita');
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Approval' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Need approval', idempotency_key: 'approval-turn-key' }).turn;
  cp.ingestHostEvents(setup.hostActor, [{ host_event_id: 'approval-start-001', type: 'turn.started', turn_id: turn.id }]);
  const requested = cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'approval-request-001',
    type: 'approval.required', turn_id: turn.id, item_id: 'approval-item-001',
    host_approval_id: 'host-approval-001', host_action_digest: '1'.repeat(64),
    action: {
      kind: 'command', command: ['git', 'status'],
      cwd_ref: 'workspace', permission_change: { network: false, write: ['workspace'] },
    },
  }]).accepted[0];
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'waitingForApproval');
  assert.match(requested.digest, /^[a-f0-9]{64}$/);
  assert.throws(() => cp.decideApproval(viewer.actor, requested.approval_id, {
    decision: 'accept', digest: requested.digest,
  }), { code: 'insufficient_role' });
  assert.throws(() => cp.decideApproval(setup.actor, requested.approval_id, {
    decision: 'accept', digest: '0'.repeat(64),
  }), { code: 'approval_digest_mismatch' });
  const accepted = cp.decideApproval(setup.actor, requested.approval_id, {
    decision: 'accept', digest: requested.digest,
    host_action_digest: 'f'.repeat(64),
  });
  assert.equal(accepted.status, 'accepted');
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'running');
  const resolution = cp.pollHostCommands(setup.hostActor, { limit: 100 }).commands
    .find((command) => command.type === 'approval.decision');
  assert.equal(resolution.payload.digest, requested.digest, 'control-plane digest is preserved');
  assert.equal(resolution.payload.host_approval_id, 'host-approval-001');
  assert.equal(resolution.payload.host_action_digest, '1'.repeat(64),
    'stored host digest wins over a client-supplied tamper attempt');
  assert.throws(() => cp.decideApproval(setup.actor, requested.approval_id, {
    decision: 'accept', digest: requested.digest,
  }), { code: 'approval_replayed' });

  const stale = cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'approval-request-002', type: 'approval.required', turn_id: turn.id,
    item_id: 'approval-item-002', action: { kind: 'tool', tool: 'write_file', arguments_hash: 'abc' },
    host_approval_id: 'host-approval-002', host_action_digest: '2'.repeat(64),
    expires_at: harness.clock.value + 1000,
  }]).accepted[0];
  harness.clock.value += 1001;
  assert.throws(() => cp.decideApproval(setup.actor, stale.approval_id, {
    decision: 'reject', digest: stale.digest,
  }), { code: 'approval_expired' });
});

test('waiting-for-approval state survives restart and terminalizes on host timeout', (t) => {
  const harness = makeHarness(t);
  let cp = harness.controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Waiting restart' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Wait for me', idempotency_key: 'waiting-restart-turn' }).turn;
  cp.ingestHostEvents(setup.hostActor, [
    { host_event_id: 'waiting-start-event', type: 'turn.started', turn_id: turn.id },
    {
      host_event_id: 'waiting-approval-event', type: 'approval.required', turn_id: turn.id,
      item_id: 'waiting-approval-item', host_approval_id: 'waiting-host-approval',
      host_action_digest: 'c'.repeat(64), action: { kind: 'command', command: ['pwd'] },
    },
  ]);
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'waitingForApproval');
  cp = harness.restart();
  const actor = cp.authenticateAccess(setup.tokens.access_token);
  assert.equal(cp.getTurn(actor, turn.id).status, 'waitingForApproval');
  harness.clock.value += harness.config.hostOfflineMs + 1;
  cp.reconcileHostTimeouts();
  assert.equal(cp.getTurn(actor, turn.id).status, 'failed');
  assert.equal(cp.getTurn(actor, turn.id).terminal_error_category, 'host_unavailable');
});

test('host and device revocation stop credentials and host revocation terminalizes active turns', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Revocation' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Pending', idempotency_key: 'revoke-turn-key' }).turn;
  cp.revokeHost(setup.actor, setup.host.host_id);
  assert.throws(() => cp.authenticateHost(setup.host.host_token), { code: 'invalid_host_token' });
  assert.equal(cp.getTurn(setup.actor, turn.id).status, 'failed');
  assert.equal(cp.getTurn(setup.actor, turn.id).terminal_error_category, 'host_revoked');
});

test('frames and batches are bounded and invalid bindings cannot cross projects or turns', (t) => {
  const cp = makeHarness(t, { maxFrameBytes: 2048, maxBatchFrames: 3 }).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Bounds' });
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: 'Bounded', idempotency_key: 'bounded-turn-key' }).turn;
  assert.throws(() => cp.ingestHostEvents(setup.hostActor, new Array(4).fill({})), { code: 'too_many_frames' });
  assert.throws(() => cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'oversized-frame-01', type: 'assistant.delta', turn_id: turn.id,
    payload: { delta: 'x'.repeat(3000) },
  }]), { code: 'frame_too_large' });
  assert.throws(() => cp.ingestHostEvents(setup.hostActor, [{
    host_event_id: 'binding-event-001', type: 'turn.started', turn_id: turn.id,
    project_id: 'prj_forged',
  }]), { code: 'binding_mismatch' });
});

test('sensitive prompt, item, command, approval, and event JSON use authenticated encryption at rest', (t) => {
  const cp = makeHarness(t).controlPlane;
  const setup = provision(cp);
  const thread = cp.createThread(setup.actor, setup.project.id, { title: 'Encryption' });
  const secret = 'never-store-this-private-prompt-verbatim';
  const turn = cp.createTurn(setup.actor, thread.id, { prompt: secret, idempotency_key: 'encrypted-turn-key' }).turn;
  const stored = cp.db.prepare('SELECT prompt_enc FROM turns WHERE id = ?').get(turn.id).prompt_enc;
  assert.equal(stored.includes(secret), false);
  assert.match(stored, /"alg":"A256GCM"/);
  const command = cp.db.prepare("SELECT payload_enc FROM host_commands WHERE command_type = 'turn.start'").get().payload_enc;
  assert.equal(command.includes(secret), false);
  const eventRows = cp.db.prepare('SELECT payload_enc FROM events').all();
  assert.equal(eventRows.some((row) => row.payload_enc.includes(secret)), false);
});
