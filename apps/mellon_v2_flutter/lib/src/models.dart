import 'dart:typed_data';

enum TurnPhase {
  queued,
  running,
  waitingForApproval,
  reconnecting,
  completed,
  failed,
  interrupted;

  bool get isTerminal =>
      this == completed || this == failed || this == interrupted;

  static TurnPhase parse(Object? value) => TurnPhase.values.firstWhere(
    (phase) => phase.name == value,
    orElse: () => TurnPhase.failed,
  );
}

enum ItemKind {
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
  error;

  static ItemKind parse(Object? value) {
    final name = value?.toString();
    final stableName = switch (name) {
      'user_message' => 'userMessage',
      'message' || 'assistant_message' || 'agentMessage' => 'assistantMessage',
      'file_change' => 'fileChange',
      _ => name,
    };
    return ItemKind.values.firstWhere(
      (kind) => kind.name == stableName,
      orElse: () => ItemKind.error,
    );
  }
}

enum PresenceState {
  online,
  offline,
  busy,
  revoked;

  static PresenceState parse(Object? value) => PresenceState.values.firstWhere(
    (state) => state.name == value,
    orElse: () => PresenceState.offline,
  );
}

enum SyncStatus { connected, reconnecting, offline, revoked }

class CurrentUser {
  const CurrentUser({required this.displayName, required this.roles});

  final String displayName;
  final List<String> roles;

  String get initial {
    final trimmed = displayName.trim();
    return trimmed.isEmpty ? 'M' : trimmed.substring(0, 1).toUpperCase();
  }

  String get roleLabel => switch (_preferredRole(roles)) {
    'admin' => 'Admin',
    'approver' => 'Approver',
    'controller' => 'Controller',
    _ => 'Viewer',
  };

  factory CurrentUser.fromJson(Map<String, Object?> json) => CurrentUser(
    displayName: (json['displayName'] ?? json['display_name'] ?? 'Mellon user')
        .toString(),
    roles: (json['roles'] as List<Object?>? ?? const [])
        .map((role) => role.toString())
        .toList(growable: false),
  );
}

class CurrentSession {
  const CurrentSession({required this.user, required this.deviceId});

  final CurrentUser user;
  final String? deviceId;

  factory CurrentSession.fromJson(Map<String, Object?> json) {
    final user = json['user'];
    return CurrentSession(
      user: CurrentUser.fromJson(
        user is Map<String, Object?> ? user : const {},
      ),
      deviceId: (json['deviceId'] ?? json['device_id']) as String?,
    );
  }
}

class Project {
  const Project({
    required this.id,
    required this.name,
    required this.hostId,
    this.workspaceLabel = '',
    this.description = '',
  });

  final String id;
  final String name;
  final String hostId;
  final String workspaceLabel;
  final String description;

  Project copyWith({
    String? name,
    String? hostId,
    String? workspaceLabel,
    String? description,
  }) => Project(
    id: id,
    name: name ?? this.name,
    hostId: hostId ?? this.hostId,
    workspaceLabel: workspaceLabel ?? this.workspaceLabel,
    description: description ?? this.description,
  );

  factory Project.fromJson(Map<String, Object?> json) => Project(
    id: json['id'] as String,
    name: (json['name'] ?? json['title'] ?? 'Untitled project') as String,
    hostId: (json['hostId'] ?? json['host_id'] ?? '') as String,
    workspaceLabel:
        (json['workspaceLabel'] ?? json['workspace_label'] ?? '') as String,
    description: (json['description'] ?? '') as String,
  );
}

class RegisteredWorkspace {
  const RegisteredWorkspace({
    required this.id,
    required this.hostId,
    required this.label,
    required this.createdAt,
  });

  final String id;
  final String hostId;
  final String label;
  final DateTime createdAt;

  factory RegisteredWorkspace.fromJson(Map<String, Object?> json) =>
      RegisteredWorkspace(
        id: json['id'] as String,
        hostId: (json['hostId'] ?? json['host_id'] ?? '') as String,
        label:
            (json['workspaceLabel'] ??
                    json['workspace_label'] ??
                    json['label'] ??
                    'Approved workspace')
                as String,
        createdAt:
            DateTime.tryParse(
              (json['createdAt'] ?? json['created_at'] ?? '').toString(),
            ) ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      );
}

class Conversation {
  const Conversation({
    required this.id,
    required this.projectId,
    required this.title,
    required this.model,
    required this.hostId,
    required this.updatedAt,
    this.archived = false,
  });

  final String id;
  final String projectId;
  final String title;
  final String model;
  final String hostId;
  final DateTime updatedAt;
  final bool archived;

  Conversation copyWith({
    String? title,
    String? model,
    String? hostId,
    DateTime? updatedAt,
    bool? archived,
  }) => Conversation(
    id: id,
    projectId: projectId,
    title: title ?? this.title,
    model: model ?? this.model,
    hostId: hostId ?? this.hostId,
    updatedAt: updatedAt ?? this.updatedAt,
    archived: archived ?? this.archived,
  );

  factory Conversation.fromJson(Map<String, Object?> json) => Conversation(
    id: json['id'] as String,
    projectId: (json['projectId'] ?? json['project_id']) as String,
    title: (json['title'] ?? 'New conversation') as String,
    model: (json['model'] ?? '') as String,
    hostId: (json['hostId'] ?? json['host_id'] ?? '') as String,
    updatedAt:
        DateTime.tryParse(
          (json['lastActivityAt'] ??
                  json['updatedAt'] ??
                  json['updated_at'] ??
                  '')
              .toString(),
        ) ??
        DateTime.now(),
    archived: json['archivedAt'] != null || (json['archived'] ?? false) as bool,
  );
}

class MellonHost {
  const MellonHost({
    required this.id,
    required this.name,
    required this.platform,
    required this.state,
    required this.lastSeen,
    this.revoked = false,
  });

  final String id;
  final String name;
  final String platform;
  final PresenceState state;
  final DateTime lastSeen;
  final bool revoked;

  MellonHost copyWith({PresenceState? state, bool? revoked}) => MellonHost(
    id: id,
    name: name,
    platform: platform,
    state: state ?? this.state,
    lastSeen: lastSeen,
    revoked: revoked ?? this.revoked,
  );

  factory MellonHost.fromJson(Map<String, Object?> json) => MellonHost(
    id: json['id'] as String,
    name: (json['displayName'] ?? json['name'] ?? 'Host') as String,
    platform: (json['platform'] ?? 'unknown') as String,
    state: PresenceState.parse(json['status'] ?? json['state']),
    lastSeen:
        DateTime.tryParse(
          (json['lastSeenAt'] ?? json['lastSeen'] ?? json['last_seen'] ?? '')
              .toString(),
        ) ??
        DateTime.now(),
    revoked: json['revokedAt'] != null || (json['revoked'] ?? false) as bool,
  );
}

class EnrolledDevice {
  const EnrolledDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.role,
    required this.current,
    required this.lastSeen,
    this.revoked = false,
  });

  final String id;
  final String name;
  final String platform;
  final String role;
  final bool current;
  final DateTime lastSeen;
  final bool revoked;

  EnrolledDevice copyWith({bool? revoked, bool? current}) => EnrolledDevice(
    id: id,
    name: name,
    platform: platform,
    role: role,
    current: current ?? this.current,
    lastSeen: lastSeen,
    revoked: revoked ?? this.revoked,
  );

  factory EnrolledDevice.fromJson(Map<String, Object?> json) => EnrolledDevice(
    id: json['id'] as String,
    name: (json['displayName'] ?? json['name'] ?? 'Device') as String,
    platform: (json['platform'] ?? 'unknown') as String,
    role: _preferredRole(json['roles'] ?? json['role']),
    current: (json['current'] ?? false) as bool,
    lastSeen:
        DateTime.tryParse(
          (json['lastSeenAt'] ?? json['lastSeen'] ?? json['last_seen'] ?? '')
              .toString(),
        ) ??
        DateTime.now(),
    revoked: json['revokedAt'] != null || (json['revoked'] ?? false) as bool,
  );
}

String _preferredRole(Object? value) {
  final roles = value is List
      ? value.map((item) => item.toString()).toSet()
      : {if (value != null) value.toString()};
  for (final role in const ['admin', 'approver', 'controller', 'viewer']) {
    if (roles.contains(role)) return role;
  }
  return 'viewer';
}

class TimelineItem {
  const TimelineItem({
    required this.id,
    required this.threadId,
    required this.turnId,
    required this.kind,
    required this.createdAt,
    required this.data,
    this.sequence = 0,
  });

  final String id;
  final String threadId;
  final String turnId;
  final ItemKind kind;
  final DateTime createdAt;
  final Map<String, Object?> data;
  final int sequence;

  String get text =>
      (data['text'] ?? data['summary'] ?? data['message'] ?? '').toString();

  TimelineItem merge(TimelineItem newer) => TimelineItem(
    id: id,
    threadId: newer.threadId,
    turnId: newer.turnId,
    kind: newer.kind,
    createdAt: newer.createdAt,
    data: {...data, ...newer.data},
    sequence: newer.sequence,
  );

  factory TimelineItem.fromJson(Map<String, Object?> json) {
    final rawData = json['data'] ?? json['payload'];
    final data = rawData is Map
        ? Map<String, Object?>.from(rawData)
        : <String, Object?>{};
    return TimelineItem(
      id: json['id'] as String,
      threadId: (json['threadId'] ?? json['thread_id']) as String,
      turnId: (json['turnId'] ?? json['turn_id'] ?? '') as String,
      kind: ItemKind.parse(
        json['kind'] ??
            json['itemKind'] ??
            json['itemType'] ??
            json['item_type'],
      ),
      createdAt:
          DateTime.tryParse(
            (json['createdAt'] ?? json['created_at'] ?? '').toString(),
          ) ??
          DateTime.now(),
      data: data,
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
    );
  }
}

class TurnSnapshot {
  const TurnSnapshot({
    required this.id,
    required this.threadId,
    required this.phase,
    this.errorCategory,
  });

  final String id;
  final String threadId;
  final TurnPhase phase;
  final String? errorCategory;

  TurnSnapshot copyWith({TurnPhase? phase, String? errorCategory}) =>
      TurnSnapshot(
        id: id,
        threadId: threadId,
        phase: phase ?? this.phase,
        errorCategory: errorCategory ?? this.errorCategory,
      );

  factory TurnSnapshot.fromJson(Map<String, Object?> json) => TurnSnapshot(
    id: json['id'] as String,
    threadId: (json['threadId'] ?? json['thread_id']) as String,
    phase: TurnPhase.parse(json['status'] ?? json['state'] ?? json['phase']),
    errorCategory: (json['errorCategory'] ?? json['error_category']) as String?,
  );
}

class AttachmentManifest {
  const AttachmentManifest({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.size,
    required this.sha256,
    this.downloadUrl,
  });

  final String id;
  final String name;
  final String mimeType;
  final int size;
  final String sha256;
  final String? downloadUrl;

  factory AttachmentManifest.fromJson(Map<String, Object?> json) =>
      AttachmentManifest(
        id: json['id'] as String,
        name: (json['name'] ?? 'attachment') as String,
        mimeType:
            (json['mimeType'] ??
                    json['mime_type'] ??
                    'application/octet-stream')
                as String,
        size: (json['size'] as num?)?.toInt() ?? 0,
        sha256: (json['sha256'] ?? '') as String,
        downloadUrl: (json['downloadUrl'] ?? json['download_url']) as String?,
      );
}

class DownloadedArtifact {
  const DownloadedArtifact({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.sha256,
    required this.bytes,
    required this.statusCode,
    this.contentRange,
  });

  final String id;
  final String name;
  final String mimeType;
  final String sha256;
  final Uint8List bytes;
  final int statusCode;
  final String? contentRange;
}

class ControlPlaneEvent {
  const ControlPlaneEvent({
    required this.id,
    required this.sequence,
    required this.kind,
    required this.projectId,
    required this.createdAt,
    required this.payload,
    this.hostId,
    this.threadId,
    this.turnId,
    this.itemId,
  });

  final String id;
  final int sequence;
  final String kind;
  final String projectId;
  final String? hostId;
  final String? threadId;
  final String? turnId;
  final String? itemId;
  final DateTime createdAt;
  final Map<String, Object?> payload;

  factory ControlPlaneEvent.fromJson(Map<String, Object?> json) =>
      ControlPlaneEvent(
        id: json['id'] as String,
        sequence: (json['sequence'] as num).toInt(),
        kind: json['kind'] as String,
        projectId: (json['projectId'] ?? json['project_id'] ?? '') as String,
        hostId: (json['hostId'] ?? json['host_id']) as String?,
        threadId: (json['threadId'] ?? json['thread_id']) as String?,
        turnId: (json['turnId'] ?? json['turn_id']) as String?,
        itemId: (json['itemId'] ?? json['item_id']) as String?,
        createdAt: DateTime.parse(
          (json['createdAt'] ?? json['created_at']) as String,
        ),
        payload: Map<String, Object?>.from(
          (json['payload'] ?? const <String, Object?>{}) as Map,
        ),
      );
}

class SessionTokens {
  const SessionTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
}
