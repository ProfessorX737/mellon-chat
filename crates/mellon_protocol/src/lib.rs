//! Stable Matrix-free Mellon protocol types.
//!
//! Codex app-server JSON-RPC is deliberately confined to the host bridge. The
//! Flutter client and control plane exchange only these versioned Mellon types.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;

pub const PROTOCOL_VERSION: &str = "1.0";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Envelope<T> {
    pub protocol_version: String,
    pub request_id: Option<String>,
    pub data: T,
}

impl<T> Envelope<T> {
    pub fn new(data: T) -> Self {
        Self {
            protocol_version: PROTOCOL_VERSION.to_owned(),
            request_id: None,
            data,
        }
    }

    pub fn validate_version(&self) -> Result<(), ProtocolError> {
        if self.protocol_version == PROTOCOL_VERSION {
            Ok(())
        } else {
            Err(ProtocolError::UnsupportedVersion(
                self.protocol_version.clone(),
            ))
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProtocolError {
    UnsupportedVersion(String),
    NonTerminalStatus(TurnStatus),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Role {
    Viewer,
    Controller,
    Approver,
    Admin,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum HostStatus {
    Online,
    Offline,
    Busy,
    Revoked,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TurnStatus {
    Queued,
    Running,
    WaitingForApproval,
    Reconnecting,
    Completed,
    Failed,
    Interrupted,
}

impl TurnStatus {
    pub const fn is_terminal(self) -> bool {
        matches!(self, Self::Completed | Self::Failed | Self::Interrupted)
    }

    pub fn require_terminal(self) -> Result<(), ProtocolError> {
        if self.is_terminal() {
            Ok(())
        } else {
            Err(ProtocolError::NonTerminalStatus(self))
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ItemKind {
    UserMessage,
    AssistantMessage,
    Reasoning,
    Plan,
    Command,
    Tool,
    FileChange,
    Diff,
    Approval,
    Image,
    Artifact,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EventKind {
    ProjectCreated,
    ProjectUpdated,
    ThreadCreated,
    ThreadUpdated,
    TurnQueued,
    TurnStarted,
    TurnStatusChanged,
    ItemStarted,
    ItemDelta,
    ItemCompleted,
    ApprovalRequested,
    ApprovalResolved,
    ArtifactCreated,
    HostStatusChanged,
    DeviceRevoked,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CommandKind {
    StartTurn,
    SteerTurn,
    InterruptTurn,
    ResolveApproval,
    ReconcileThread,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ApprovalDecision {
    Accept,
    AcceptForSession,
    Decline,
    Cancel,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DurableEvent {
    pub id: String,
    pub sequence: u64,
    pub kind: EventKind,
    pub user_id: String,
    pub project_id: String,
    pub thread_id: Option<String>,
    pub turn_id: Option<String>,
    pub item_id: Option<String>,
    pub host_id: Option<String>,
    pub created_at: String,
    pub payload: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostCommand {
    pub id: String,
    pub idempotency_key: String,
    pub kind: CommandKind,
    pub host_id: String,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: Option<String>,
    pub item_id: Option<String>,
    pub created_at: String,
    pub payload: Value,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    pub display_name: String,
    pub platform: String,
    pub roles: Vec<Role>,
    pub created_at: String,
    pub last_seen_at: Option<String>,
    pub revoked_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Host {
    pub id: String,
    pub display_name: String,
    pub platform: String,
    pub status: HostStatus,
    pub last_seen_at: Option<String>,
    pub revoked_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Project {
    pub id: String,
    pub name: String,
    pub host_id: String,
    pub workspace_label: String,
    pub created_at: String,
    pub updated_at: String,
    pub archived_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Thread {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub model: Option<String>,
    pub host_id: String,
    pub codex_thread_id: Option<String>,
    pub created_at: String,
    pub updated_at: String,
    pub last_activity_at: String,
    pub archived_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Turn {
    pub id: String,
    pub thread_id: String,
    pub client_idempotency_key: String,
    pub status: TurnStatus,
    pub codex_turn_id: Option<String>,
    pub created_at: String,
    pub started_at: Option<String>,
    pub completed_at: Option<String>,
    pub error_category: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub kind: ItemKind,
    pub status: String,
    pub codex_item_id: Option<String>,
    pub created_at: String,
    pub completed_at: Option<String>,
    pub data: Value,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApprovalBinding {
    pub id: String,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub item_id: String,
    pub host_id: String,
    pub action_type: String,
    pub action_digest: String,
    pub expires_at: String,
    pub status: String,
    pub action: Value,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactManifest {
    pub id: String,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub item_id: Option<String>,
    pub file_name: String,
    pub media_type: String,
    pub size: u64,
    pub sha256: String,
    pub created_at: String,
    pub download_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApiError {
    pub code: String,
    pub category: String,
    pub message: String,
    pub request_id: Option<String>,
    #[serde(default)]
    pub fields: BTreeMap<String, String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terminal_states_are_exhaustive() {
        assert!(TurnStatus::Completed.is_terminal());
        assert!(TurnStatus::Failed.is_terminal());
        assert!(TurnStatus::Interrupted.is_terminal());
        assert!(!TurnStatus::Running.is_terminal());
        assert!(TurnStatus::Reconnecting.require_terminal().is_err());
    }

    #[test]
    fn envelope_round_trips_with_camel_case_wire_names() {
        let envelope = Envelope::new(Turn {
            id: "turn_1".into(),
            thread_id: "thread_1".into(),
            client_idempotency_key: "idem_1".into(),
            status: TurnStatus::WaitingForApproval,
            codex_turn_id: None,
            created_at: "2026-07-20T00:00:00Z".into(),
            started_at: None,
            completed_at: None,
            error_category: None,
        });
        let json = serde_json::to_string(&envelope).expect("serialize");
        assert!(json.contains("\"protocolVersion\":\"1.0\""));
        assert!(json.contains("\"waitingForApproval\""));
        let decoded: Envelope<Turn> = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(decoded, envelope);
        decoded.validate_version().expect("supported version");
    }
}
