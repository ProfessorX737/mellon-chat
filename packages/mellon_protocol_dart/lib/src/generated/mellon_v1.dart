// Generated-compatible implementation for
// packages/mellon_protocol/schema/mellon-v1.schema.json.
// Do not add transport, persistence, Flutter, or Codex dependencies here.

const mellonProtocolVersion = '1.0';

typedef JsonMap = Map<String, Object?>;

T _required<T>(JsonMap json, String key) {
  final value = json[key];
  if (value is! T) {
    throw FormatException('Expected $key to be $T');
  }
  return value;
}

String? _optionalString(JsonMap json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) throw FormatException('Expected $key to be String?');
  return value;
}

JsonMap _requiredMap(JsonMap json, String key) {
  final value = json[key];
  if (value is! Map) throw FormatException('Expected $key to be an object');
  return value.cast<String, Object?>();
}

enum MellonRole { viewer, controller, approver, admin }

enum MellonHostStatus { online, offline, busy, revoked }

enum MellonTurnStatus {
  queued,
  running,
  waitingForApproval,
  reconnecting,
  completed,
  failed,
  interrupted;

  bool get isTerminal => switch (this) {
    completed || failed || interrupted => true,
    _ => false,
  };
}

enum MellonItemKind {
  userMessage,
  assistantMessage,
  reasoning,
  plan,
  command,
  tool,
  fileChange,
  diff,
  approval,
  image,
  artifact,
  error,
}

enum MellonEventKind {
  projectCreated,
  projectUpdated,
  threadCreated,
  threadUpdated,
  turnQueued,
  turnStarted,
  turnStatusChanged,
  itemStarted,
  itemDelta,
  itemCompleted,
  approvalRequested,
  approvalResolved,
  artifactCreated,
  hostStatusChanged,
  deviceRevoked,
}

enum MellonCommandKind {
  startTurn,
  steerTurn,
  interruptTurn,
  resolveApproval,
  reconcileThread,
}

enum MellonApprovalDecision { accept, acceptForSession, decline, cancel }

class MellonEnvelope<T> {
  const MellonEnvelope({
    required this.data,
    this.protocolVersion = mellonProtocolVersion,
    this.requestId,
  });

  final String protocolVersion;
  final String? requestId;
  final T data;

  factory MellonEnvelope.fromJson(
    JsonMap json,
    T Function(JsonMap json) decode,
  ) {
    final version = _required<String>(json, 'protocolVersion');
    if (version != mellonProtocolVersion) {
      throw FormatException('Unsupported Mellon protocol version: $version');
    }
    return MellonEnvelope<T>(
      protocolVersion: version,
      requestId: _optionalString(json, 'requestId'),
      data: decode(_requiredMap(json, 'data')),
    );
  }

  JsonMap toJson(JsonMap Function(T value) encode) => <String, Object?>{
    'protocolVersion': protocolVersion,
    'requestId': requestId,
    'data': encode(data),
  };
}

class MellonDevice {
  const MellonDevice({
    required this.id,
    required this.displayName,
    required this.platform,
    required this.roles,
    required this.createdAt,
    this.lastSeenAt,
    this.revokedAt,
  });

  final String id;
  final String displayName;
  final String platform;
  final List<MellonRole> roles;
  final String createdAt;
  final String? lastSeenAt;
  final String? revokedAt;

  factory MellonDevice.fromJson(JsonMap json) => MellonDevice(
    id: _required<String>(json, 'id'),
    displayName: _required<String>(json, 'displayName'),
    platform: _required<String>(json, 'platform'),
    roles: _required<List<Object?>>(json, 'roles')
        .map((value) => MellonRole.values.byName(value as String))
        .toList(growable: false),
    createdAt: _required<String>(json, 'createdAt'),
    lastSeenAt: _optionalString(json, 'lastSeenAt'),
    revokedAt: _optionalString(json, 'revokedAt'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'displayName': displayName,
    'platform': platform,
    'roles': roles.map((role) => role.name).toList(growable: false),
    'createdAt': createdAt,
    'lastSeenAt': lastSeenAt,
    'revokedAt': revokedAt,
  };
}

class MellonHost {
  const MellonHost({
    required this.id,
    required this.displayName,
    required this.platform,
    required this.status,
    this.lastSeenAt,
    this.revokedAt,
  });

  final String id;
  final String displayName;
  final String platform;
  final MellonHostStatus status;
  final String? lastSeenAt;
  final String? revokedAt;

  factory MellonHost.fromJson(JsonMap json) => MellonHost(
    id: _required<String>(json, 'id'),
    displayName: _required<String>(json, 'displayName'),
    platform: _required<String>(json, 'platform'),
    status: MellonHostStatus.values.byName(_required<String>(json, 'status')),
    lastSeenAt: _optionalString(json, 'lastSeenAt'),
    revokedAt: _optionalString(json, 'revokedAt'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'displayName': displayName,
    'platform': platform,
    'status': status.name,
    'lastSeenAt': lastSeenAt,
    'revokedAt': revokedAt,
  };
}

class MellonProject {
  const MellonProject({
    required this.id,
    required this.name,
    required this.hostId,
    required this.workspaceLabel,
    required this.createdAt,
    required this.updatedAt,
    this.archivedAt,
  });

  final String id;
  final String name;
  final String hostId;
  final String workspaceLabel;
  final String createdAt;
  final String updatedAt;
  final String? archivedAt;

  factory MellonProject.fromJson(JsonMap json) => MellonProject(
    id: _required<String>(json, 'id'),
    name: _required<String>(json, 'name'),
    hostId: _required<String>(json, 'hostId'),
    workspaceLabel: _required<String>(json, 'workspaceLabel'),
    createdAt: _required<String>(json, 'createdAt'),
    updatedAt: _required<String>(json, 'updatedAt'),
    archivedAt: _optionalString(json, 'archivedAt'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'hostId': hostId,
    'workspaceLabel': workspaceLabel,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'archivedAt': archivedAt,
  };
}

class MellonThread {
  const MellonThread({
    required this.id,
    required this.projectId,
    required this.title,
    required this.hostId,
    required this.createdAt,
    required this.updatedAt,
    required this.lastActivityAt,
    this.model,
    this.codexThreadId,
    this.archivedAt,
  });

  final String id;
  final String projectId;
  final String title;
  final String? model;
  final String hostId;
  final String? codexThreadId;
  final String createdAt;
  final String updatedAt;
  final String lastActivityAt;
  final String? archivedAt;

  factory MellonThread.fromJson(JsonMap json) => MellonThread(
    id: _required<String>(json, 'id'),
    projectId: _required<String>(json, 'projectId'),
    title: _required<String>(json, 'title'),
    model: _optionalString(json, 'model'),
    hostId: _required<String>(json, 'hostId'),
    codexThreadId: _optionalString(json, 'codexThreadId'),
    createdAt: _required<String>(json, 'createdAt'),
    updatedAt: _required<String>(json, 'updatedAt'),
    lastActivityAt: _required<String>(json, 'lastActivityAt'),
    archivedAt: _optionalString(json, 'archivedAt'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'projectId': projectId,
    'title': title,
    'model': model,
    'hostId': hostId,
    'codexThreadId': codexThreadId,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'lastActivityAt': lastActivityAt,
    'archivedAt': archivedAt,
  };
}

class MellonTurn {
  const MellonTurn({
    required this.id,
    required this.threadId,
    required this.clientIdempotencyKey,
    required this.status,
    required this.createdAt,
    this.codexTurnId,
    this.startedAt,
    this.completedAt,
    this.errorCategory,
  });

  final String id;
  final String threadId;
  final String clientIdempotencyKey;
  final MellonTurnStatus status;
  final String? codexTurnId;
  final String createdAt;
  final String? startedAt;
  final String? completedAt;
  final String? errorCategory;

  factory MellonTurn.fromJson(JsonMap json) => MellonTurn(
    id: _required<String>(json, 'id'),
    threadId: _required<String>(json, 'threadId'),
    clientIdempotencyKey: _required<String>(json, 'clientIdempotencyKey'),
    status: MellonTurnStatus.values.byName(_required<String>(json, 'status')),
    codexTurnId: _optionalString(json, 'codexTurnId'),
    createdAt: _required<String>(json, 'createdAt'),
    startedAt: _optionalString(json, 'startedAt'),
    completedAt: _optionalString(json, 'completedAt'),
    errorCategory: _optionalString(json, 'errorCategory'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'threadId': threadId,
    'clientIdempotencyKey': clientIdempotencyKey,
    'status': status.name,
    'codexTurnId': codexTurnId,
    'createdAt': createdAt,
    'startedAt': startedAt,
    'completedAt': completedAt,
    'errorCategory': errorCategory,
  };
}

class MellonItem {
  const MellonItem({
    required this.id,
    required this.threadId,
    required this.turnId,
    required this.kind,
    required this.status,
    required this.createdAt,
    required this.data,
    this.codexItemId,
    this.completedAt,
  });

  final String id;
  final String threadId;
  final String turnId;
  final MellonItemKind kind;
  final String status;
  final String? codexItemId;
  final String createdAt;
  final String? completedAt;
  final JsonMap data;

  factory MellonItem.fromJson(JsonMap json) => MellonItem(
    id: _required<String>(json, 'id'),
    threadId: _required<String>(json, 'threadId'),
    turnId: _required<String>(json, 'turnId'),
    kind: MellonItemKind.values.byName(_required<String>(json, 'kind')),
    status: _required<String>(json, 'status'),
    codexItemId: _optionalString(json, 'codexItemId'),
    createdAt: _required<String>(json, 'createdAt'),
    completedAt: _optionalString(json, 'completedAt'),
    data: _requiredMap(json, 'data'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'threadId': threadId,
    'turnId': turnId,
    'kind': kind.name,
    'status': status,
    'codexItemId': codexItemId,
    'createdAt': createdAt,
    'completedAt': completedAt,
    'data': data,
  };
}

class MellonDurableEvent {
  const MellonDurableEvent({
    required this.id,
    required this.sequence,
    required this.kind,
    required this.userId,
    required this.projectId,
    required this.createdAt,
    required this.payload,
    this.threadId,
    this.turnId,
    this.itemId,
    this.hostId,
  });

  final String id;
  final int sequence;
  final MellonEventKind kind;
  final String userId;
  final String projectId;
  final String? threadId;
  final String? turnId;
  final String? itemId;
  final String? hostId;
  final String createdAt;
  final JsonMap payload;

  factory MellonDurableEvent.fromJson(JsonMap json) => MellonDurableEvent(
    id: _required<String>(json, 'id'),
    sequence: _required<int>(json, 'sequence'),
    kind: MellonEventKind.values.byName(_required<String>(json, 'kind')),
    userId: _required<String>(json, 'userId'),
    projectId: _required<String>(json, 'projectId'),
    threadId: _optionalString(json, 'threadId'),
    turnId: _optionalString(json, 'turnId'),
    itemId: _optionalString(json, 'itemId'),
    hostId: _optionalString(json, 'hostId'),
    createdAt: _required<String>(json, 'createdAt'),
    payload: _requiredMap(json, 'payload'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'sequence': sequence,
    'kind': kind.name,
    'userId': userId,
    'projectId': projectId,
    'threadId': threadId,
    'turnId': turnId,
    'itemId': itemId,
    'hostId': hostId,
    'createdAt': createdAt,
    'payload': payload,
  };
}

class MellonApproval {
  const MellonApproval({
    required this.id,
    required this.projectId,
    required this.threadId,
    required this.turnId,
    required this.itemId,
    required this.hostId,
    required this.actionType,
    required this.actionDigest,
    required this.expiresAt,
    required this.status,
    required this.action,
  });

  final String id;
  final String projectId;
  final String threadId;
  final String turnId;
  final String itemId;
  final String hostId;
  final String actionType;
  final String actionDigest;
  final String expiresAt;
  final String status;
  final JsonMap action;

  factory MellonApproval.fromJson(JsonMap json) => MellonApproval(
    id: _required<String>(json, 'id'),
    projectId: _required<String>(json, 'projectId'),
    threadId: _required<String>(json, 'threadId'),
    turnId: _required<String>(json, 'turnId'),
    itemId: _required<String>(json, 'itemId'),
    hostId: _required<String>(json, 'hostId'),
    actionType: _required<String>(json, 'actionType'),
    actionDigest: _required<String>(json, 'actionDigest'),
    expiresAt: _required<String>(json, 'expiresAt'),
    status: _required<String>(json, 'status'),
    action: _requiredMap(json, 'action'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'projectId': projectId,
    'threadId': threadId,
    'turnId': turnId,
    'itemId': itemId,
    'hostId': hostId,
    'actionType': actionType,
    'actionDigest': actionDigest,
    'expiresAt': expiresAt,
    'status': status,
    'action': action,
  };
}

class MellonArtifact {
  const MellonArtifact({
    required this.id,
    required this.projectId,
    required this.threadId,
    required this.turnId,
    required this.fileName,
    required this.mediaType,
    required this.size,
    required this.sha256,
    required this.createdAt,
    required this.downloadPath,
    this.itemId,
  });

  final String id;
  final String projectId;
  final String threadId;
  final String turnId;
  final String? itemId;
  final String fileName;
  final String mediaType;
  final int size;
  final String sha256;
  final String createdAt;
  final String downloadPath;

  factory MellonArtifact.fromJson(JsonMap json) => MellonArtifact(
    id: _required<String>(json, 'id'),
    projectId: _required<String>(json, 'projectId'),
    threadId: _required<String>(json, 'threadId'),
    turnId: _required<String>(json, 'turnId'),
    itemId: _optionalString(json, 'itemId'),
    fileName: _required<String>(json, 'fileName'),
    mediaType: _required<String>(json, 'mediaType'),
    size: _required<int>(json, 'size'),
    sha256: _required<String>(json, 'sha256'),
    createdAt: _required<String>(json, 'createdAt'),
    downloadPath: _required<String>(json, 'downloadPath'),
  );

  JsonMap toJson() => <String, Object?>{
    'id': id,
    'projectId': projectId,
    'threadId': threadId,
    'turnId': turnId,
    'itemId': itemId,
    'fileName': fileName,
    'mediaType': mediaType,
    'size': size,
    'sha256': sha256,
    'createdAt': createdAt,
    'downloadPath': downloadPath,
  };
}
