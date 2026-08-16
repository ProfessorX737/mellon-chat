import { HttpError } from './errors.js';

export const PROTOCOL_VERSION = '1.0';

export function iso(value) {
  return value === null || value === undefined ? null : new Date(Number(value)).toISOString();
}

export function envelope(data, requestId = null) {
  return { protocolVersion: PROTOCOL_VERSION, requestId, data };
}

export function unwrapEnvelope(input, { required = false } = {}) {
  if (input && typeof input === 'object' && input.protocolVersion !== undefined) {
    if (input.protocolVersion !== PROTOCOL_VERSION) {
      throw new HttpError(400, 'unsupported_protocol_version', `protocolVersion must be ${PROTOCOL_VERSION}`);
    }
    if (input.data && typeof input.data === 'object') return input.data;
  }
  if (required) throw new HttpError(400, 'protocol_envelope_required', 'A versioned Mellon protocol envelope is required');
  return input;
}

export function wireDevice(row) {
  return {
    id: row.id,
    displayName: row.name,
    platform: row.kind,
    roles: row.roles,
    createdAt: iso(row.created_at),
    lastSeenAt: iso(row.last_seen_at),
    revokedAt: iso(row.revoked_at),
  };
}

export function wireHost(row) {
  return {
    id: row.id,
    displayName: row.name,
    platform: row.platform,
    status: row.status,
    lastSeenAt: iso(row.last_seen_at),
    revokedAt: iso(row.revoked_at),
  };
}

export function wireWorkspace(row) {
  return {
    id: row.id,
    hostId: row.host_id,
    workspaceLabel: row.workspace_label || row.label || 'Approved workspace',
    createdAt: iso(row.created_at),
  };
}

export function wireProject(row) {
  return {
    id: row.id,
    name: row.name,
    hostId: row.host_id,
    workspaceLabel: row.workspace_label || 'Approved workspace',
    createdAt: iso(row.created_at),
    updatedAt: iso(row.updated_at),
    archivedAt: iso(row.archived_at),
  };
}

export function wireThread(row) {
  return {
    id: row.id,
    projectId: row.project_id,
    title: row.title,
    model: row.model,
    hostId: row.host_id,
    codexThreadId: row.codex_thread_id || null,
    createdAt: iso(row.created_at),
    updatedAt: iso(row.updated_at),
    lastActivityAt: iso(row.last_activity_at),
    archivedAt: iso(row.archived_at),
  };
}

export function wireTurn(row) {
  const status = row.status || row.phase;
  return {
    id: row.id,
    threadId: row.thread_id,
    clientIdempotencyKey: row.idempotency_key || row.client_idempotency_key,
    status,
    codexTurnId: row.codex_turn_id || null,
    createdAt: iso(row.created_at),
    startedAt: iso(row.started_at),
    completedAt: iso(row.terminal_at),
    errorCategory: row.terminal_error_category || null,
  };
}

const ITEM_KIND = {
  message: 'assistantMessage',
  user_message: 'userMessage',
  assistant_message: 'assistantMessage',
  reasoning: 'reasoning',
  plan: 'plan',
  command: 'command',
  tool: 'tool',
  file_change: 'fileChange',
  diff: 'diff',
  approval: 'approval',
  image: 'image',
  artifact: 'artifact',
  error: 'error',
};

export function wireItem(row) {
  const status = row.status || 'completed';
  return {
    id: row.id,
    threadId: row.thread_id,
    turnId: row.turn_id,
    kind: ITEM_KIND[row.item_type] || row.kind || 'error',
    status,
    codexItemId: row.codex_item_id || row.id,
    createdAt: iso(row.created_at),
    completedAt: status === 'running' ? null : iso(row.updated_at),
    data: camelMetadata(row.payload || row.data || {}),
  };
}

const EVENT_KIND = {
  'project.created': 'projectCreated',
  'project.updated': 'projectUpdated',
  'thread.created': 'threadCreated',
  'thread.updated': 'threadUpdated',
  'thread.deleted': 'threadDeleted',
  'turn.queued': 'turnQueued',
  'turn.started': 'turnStarted',
  'turn.completed': 'turnStatusChanged',
  'turn.failed': 'turnStatusChanged',
  'turn.interrupted': 'turnStatusChanged',
  'turn.status': 'turnStatusChanged',
  'turn.steer_requested': 'turnStatusChanged',
  'turn.interrupt_requested': 'turnStatusChanged',
  'item.created': 'itemStarted',
  'item.updated': 'itemCompleted',
  'item.delta': 'itemDelta',
  'assistant.delta': 'itemDelta',
  'reasoning.delta': 'itemDelta',
  'approval.required': 'approvalRequested',
  'approval.accepted': 'approvalResolved',
  'approval.declined': 'approvalResolved',
  'artifact.created': 'artifactCreated',
  'host.status': 'hostStatusChanged',
  'device.revoked': 'deviceRevoked',
};

export function wireEvent(row) {
  const kind = EVENT_KIND[row.type];
  if (!kind) throw new HttpError(500, 'unsupported_stored_event', `Stored event kind ${row.type} is not in protocol 1.0`);
  let payload = camelMetadata(row.payload);
  if (row.type === 'item.created' || row.type === 'item.updated' || row.type === 'item.delta') {
    const stored = row.payload && typeof row.payload === 'object' ? row.payload : {};
    const itemType = stored.item_type || stored.itemType;
    const status = stored.status || (row.type === 'item.updated' ? 'completed' : 'running');
    payload = {
      id: row.item_id || stored.item_id || stored.itemId || row.event_id,
      threadId: row.thread_id,
      turnId: row.turn_id,
      kind: ITEM_KIND[itemType] || 'error',
      status,
      codexItemId: row.item_id || stored.item_id || stored.itemId || null,
      createdAt: iso(row.created_at),
      completedAt: status === 'running' ? null : iso(row.created_at),
      data: camelMetadata(stored.payload || stored.data || {}),
    };
  }
  return {
    id: row.event_id,
    sequence: row.sequence,
    kind,
    userId: row.user_id,
    projectId: row.project_id,
    threadId: row.thread_id,
    turnId: row.turn_id,
    itemId: row.item_id,
    hostId: row.host_id || null,
    createdAt: iso(row.created_at),
    payload,
  };
}

const COMMAND_KIND = {
  'turn.start': 'startTurn',
  'turn.steer': 'steerTurn',
  'turn.interrupt': 'interruptTurn',
  'approval.decision': 'resolveApproval',
  'thread.reconcile': 'reconcileThread',
  'thread.delete': 'deleteThread',
};

export function wireHostCommand(row) {
  const kind = COMMAND_KIND[row.type];
  if (!kind) throw new HttpError(500, 'unsupported_stored_command', `Stored command ${row.type} is not in protocol 1.0`);
  return {
    id: row.command_id,
    idempotencyKey: row.command_key || row.command_id,
    kind,
    hostId: row.host_id,
    projectId: row.project_id,
    threadId: row.thread_id || row.payload?.thread_id || row.payload?.threadId || null,
    turnId: row.turn_id,
    itemId: row.item_id || null,
    createdAt: iso(row.created_at),
    payload: camelMetadata(row.payload),
  };
}

export function wireAttachment(row) {
  return {
    id: row.id,
    projectId: row.project_id,
    threadId: row.thread_id,
    turnId: row.turn_id,
    name: row.filename,
    mimeType: row.mime_type,
    size: row.byte_size,
    sha256: row.sha256,
    createdAt: iso(row.created_at),
    downloadUrl: `/v1/attachments/${encodeURIComponent(row.id)}`,
  };
}

export function wireArtifact(row) {
  return {
    id: row.artifact_id,
    projectId: row.project_id,
    threadId: row.thread_id,
    turnId: row.turn_id,
    itemId: row.item_id || null,
    fileName: row.filename,
    mediaType: row.media_type,
    size: row.byte_size,
    sha256: row.sha256,
    createdAt: iso(row.created_at),
    downloadPath: `/v1/artifacts/${encodeURIComponent(row.artifact_id)}/content`,
  };
}

export function wireApproval(row) {
  return {
    id: row.id,
    projectId: row.project_id,
    threadId: row.thread_id,
    turnId: row.turn_id,
    itemId: row.item_id,
    hostId: row.host_id,
    actionType: row.action_type,
    actionDigest: row.action_digest,
    expiresAt: iso(row.expires_at),
    status: row.status,
    action: row.action,
  };
}

export function camelMetadata(value) {
  if (Array.isArray(value)) return value.map(camelMetadata);
  if (!value || typeof value !== 'object') return value;
  const result = {};
  for (const [key, item] of Object.entries(value)) {
    const camelKey = key.replace(/_([a-z])/g, (_, letter) => letter.toUpperCase());
    result[camelKey] = /_at$/.test(key) && typeof item === 'number' ? iso(item) : camelMetadata(item);
  }
  return result;
}
