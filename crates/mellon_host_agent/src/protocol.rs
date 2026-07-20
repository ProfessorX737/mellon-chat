use crate::limits::{MAX_EVENT_PAYLOAD_BYTES, MAX_PROMPT_BYTES};
use crate::util::{canonical_json, sha256_hex};
use crate::{AgentError, AgentResult, MELLON_PROTOCOL_VERSION};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

fn default_protocol_version() -> String {
    MELLON_PROTOCOL_VERSION.to_owned()
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(transparent)]
pub struct SecretString(String);

impl SecretString {
    pub fn new(value: impl Into<String>) -> AgentResult<Self> {
        let value = value.into();
        if value.len() < 8 || value.len() > 16 * 1024 || value.contains(['\r', '\n', '\0']) {
            return Err(AgentError::new(
                "invalid_credential",
                "credential length or characters are invalid",
            ));
        }
        Ok(Self(value))
    }

    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for SecretString {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("<redacted>")
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostCredential {
    pub host_id: String,
    pub host_token: SecretString,
    #[serde(default)]
    pub issued_at_ms: u64,
}

impl std::fmt::Debug for HostCredential {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("HostCredential")
            .field("host_id", &self.host_id)
            .field("host_token", &"<redacted>")
            .field("issued_at_ms", &self.issued_at_ms)
            .finish()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairRequest {
    pub code: SecretString,
    pub name: String,
    pub agent_version: String,
    pub codex_version: String,
    pub platform: String,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PairResponse {
    #[serde(default = "default_protocol_version")]
    pub protocol_version: String,
    #[serde(alias = "id")]
    pub host_id: String,
    #[serde(alias = "token", alias = "credential")]
    pub host_token: SecretString,
    #[serde(default)]
    pub expires_at: Option<String>,
}

impl std::fmt::Debug for PairResponse {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("PairResponse")
            .field("protocol_version", &self.protocol_version)
            .field("host_id", &self.host_id)
            .field("host_token", &"<redacted>")
            .field("expires_at", &self.expires_at)
            .finish()
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostCommand {
    #[serde(default = "default_protocol_version")]
    pub protocol_version: String,
    #[serde(alias = "id", alias = "command_id")]
    pub command_id: String,
    #[serde(alias = "commandType", alias = "type")]
    pub kind: String,
    #[serde(default)]
    pub idempotency_key: Option<String>,
    #[serde(default)]
    pub host_id: Option<String>,
    #[serde(default, alias = "project_id")]
    pub project_id: Option<String>,
    #[serde(default, alias = "thread_id")]
    pub thread_id: Option<String>,
    #[serde(default, alias = "turn_id")]
    pub turn_id: Option<String>,
    #[serde(default)]
    pub item_id: Option<String>,
    #[serde(default)]
    pub created_at: Option<String>,
    #[serde(default)]
    pub payload: Value,
}

impl HostCommand {
    pub fn validate(&self) -> AgentResult<()> {
        if self.protocol_version != MELLON_PROTOCOL_VERSION {
            return Err(AgentError::new(
                "unsupported_protocol_version",
                "host command protocol version is not supported",
            ));
        }
        if !crate::util::is_safe_identifier(&self.command_id) {
            return Err(AgentError::new(
                "invalid_command_id",
                "command id contains unsupported characters",
            ));
        }
        if self.kind.len() > 96 || self.kind.is_empty() {
            return Err(AgentError::new(
                "invalid_command",
                "command kind is invalid",
            ));
        }
        Ok(())
    }

    pub fn required_project_id(&self) -> AgentResult<&str> {
        self.project_id
            .as_deref()
            .filter(|value| crate::util::is_safe_identifier(value))
            .ok_or_else(|| AgentError::new("invalid_project_id", "project id is required"))
    }

    pub fn required_thread_id(&self) -> AgentResult<&str> {
        self.thread_id
            .as_deref()
            .filter(|value| crate::util::is_safe_identifier(value))
            .ok_or_else(|| AgentError::new("invalid_thread_id", "thread id is required"))
    }

    pub fn required_turn_id(&self) -> AgentResult<&str> {
        self.turn_id
            .as_deref()
            .filter(|value| crate::util::is_safe_identifier(value))
            .ok_or_else(|| AgentError::new("invalid_turn_id", "turn id is required"))
    }

    pub fn text(&self) -> AgentResult<&str> {
        let text = self
            .payload
            .get("text")
            .or_else(|| self.payload.get("prompt"))
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_input", "text input is required"))?;
        if text.len() > MAX_PROMPT_BYTES {
            return Err(AgentError::new(
                "prompt_too_large",
                format!("prompt exceeds {MAX_PROMPT_BYTES} bytes"),
            ));
        }
        Ok(text)
    }
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum AckStatus {
    Succeeded,
    Failed,
    Rejected,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandAck {
    #[serde(default = "default_protocol_version")]
    pub protocol_version: String,
    pub command_id: String,
    pub status: AckStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_category: Option<String>,
}

impl CommandAck {
    pub fn success(command_id: impl Into<String>, result: Value) -> Self {
        Self {
            protocol_version: default_protocol_version(),
            command_id: command_id.into(),
            status: AckStatus::Succeeded,
            result: Some(result),
            error_category: None,
        }
    }

    pub fn failure(command_id: impl Into<String>, error: &AgentError, rejected: bool) -> Self {
        Self {
            protocol_version: default_protocol_version(),
            command_id: command_id.into(),
            status: if rejected {
                AckStatus::Rejected
            } else {
                AckStatus::Failed
            },
            result: None,
            error_category: Some(error.category().to_owned()),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HostEvent {
    #[serde(default = "default_protocol_version")]
    pub protocol_version: String,
    pub event_id: String,
    pub sequence: u64,
    pub host_id: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_id: Option<String>,
    pub occurred_at: String,
    #[serde(default)]
    pub payload: Value,
}

impl HostEvent {
    pub fn validate_size(&self) -> AgentResult<()> {
        let size = serde_json::to_vec(&self.payload)?.len();
        if size > MAX_EVENT_PAYLOAD_BYTES {
            return Err(AgentError::new(
                "event_payload_too_large",
                format!("event payload exceeds {MAX_EVENT_PAYLOAD_BYTES} bytes"),
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum HostStatus {
    Online,
    Busy,
    Offline,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AttachmentManifest {
    pub id: String,
    pub sha256: String,
    #[serde(alias = "mime", alias = "mime_type")]
    pub mime_type: String,
    #[serde(alias = "byteSize", alias = "byte_size")]
    pub size: u64,
    #[serde(alias = "displayName", alias = "fileName", alias = "file_name")]
    pub name: String,
}

impl AttachmentManifest {
    pub fn validate(&self) -> AgentResult<()> {
        if !crate::util::is_safe_identifier(&self.id) {
            return Err(AgentError::new(
                "invalid_attachment",
                "attachment id is invalid",
            ));
        }
        if self.sha256.len() != 64
            || !self
                .sha256
                .bytes()
                .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
        {
            return Err(AgentError::new(
                "invalid_attachment",
                "attachment SHA-256 is invalid",
            ));
        }
        if self.size == 0 || self.size > crate::limits::MAX_ATTACHMENT_BYTES {
            return Err(AgentError::new(
                "invalid_attachment",
                "attachment size is outside the allowed range",
            ));
        }
        if self.name.is_empty()
            || self.name.len() > 255
            || self.name.contains(['/', '\\', '\0', '\r', '\n'])
        {
            return Err(AgentError::new(
                "invalid_attachment",
                "attachment display name is invalid",
            ));
        }
        if !matches!(
            self.mime_type.as_str(),
            "image/png"
                | "image/jpeg"
                | "image/webp"
                | "text/plain"
                | "application/json"
                | "application/pdf"
        ) {
            return Err(AgentError::new(
                "unsupported_attachment_type",
                "attachment MIME type is not supported",
            ));
        }
        Ok(())
    }

    pub fn is_image(&self) -> bool {
        self.mime_type.starts_with("image/")
    }
}

#[derive(Debug, Clone)]
pub struct StagedAttachment {
    pub manifest: AttachmentManifest,
    pub path: std::path::PathBuf,
}

#[derive(Debug, Clone)]
pub struct ArtifactUpload {
    pub idempotency_key: String,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub item_id: Option<String>,
    pub media_type: String,
    pub file_name: String,
    pub kind: String,
    pub sha256: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ArtifactReceipt {
    #[serde(alias = "artifactId")]
    pub id: String,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub turn_id: Option<String>,
    #[serde(default)]
    pub item_id: Option<String>,
    #[serde(default, alias = "mimeType")]
    pub media_type: Option<String>,
    #[serde(default, alias = "filename")]
    pub file_name: Option<String>,
    #[serde(default, alias = "byteSize")]
    pub size: Option<u64>,
    #[serde(default)]
    pub sha256: Option<String>,
}

pub fn approval_action_digest(
    project_id: &str,
    thread_id: &str,
    turn_id: &str,
    item_id: &str,
    method: &str,
    request_id: &Value,
    params: &Value,
) -> AgentResult<String> {
    let action = json!({
        "protocolVersion": MELLON_PROTOCOL_VERSION,
        "projectId": project_id,
        "threadId": thread_id,
        "turnId": turn_id,
        "itemId": item_id,
        "method": method,
        "codexRequestId": request_id,
        "params": params,
    });
    Ok(sha256_hex(canonical_json(&action)?))
}

pub fn normalize_terminal_status(value: &str) -> AgentResult<&'static str> {
    match value {
        "completed" => Ok("completed"),
        "failed" => Ok("failed"),
        "interrupted" => Ok("interrupted"),
        _ => Err(AgentError::new(
            "invalid_terminal_status",
            "turn/completed did not contain a terminal status",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secrets_are_redacted_from_debug() {
        let secret = SecretString::new("0123456789abcdef").unwrap();
        assert_eq!(format!("{secret:?}"), "<redacted>");
        let credential = HostCredential {
            host_id: "host-1".into(),
            host_token: secret,
            issued_at_ms: 1,
        };
        assert!(!format!("{credential:?}").contains("0123456789abcdef"));
    }

    #[test]
    fn approval_digest_is_canonical_and_context_bound() {
        let first = approval_action_digest(
            "p1",
            "t1",
            "u1",
            "i1",
            "item/commandExecution/requestApproval",
            &json!(7),
            &json!({"z": 1, "a": 2}),
        )
        .unwrap();
        let second = approval_action_digest(
            "p1",
            "t1",
            "u1",
            "i1",
            "item/commandExecution/requestApproval",
            &json!(7),
            &json!({"a": 2, "z": 1}),
        )
        .unwrap();
        assert_eq!(first, second);
        assert_ne!(
            first,
            approval_action_digest(
                "p2",
                "t1",
                "u1",
                "i1",
                "item/commandExecution/requestApproval",
                &json!(7),
                &json!({"a": 2, "z": 1}),
            )
            .unwrap()
        );
    }

    #[test]
    fn host_command_accepts_control_plane_aliases() {
        let command: HostCommand = serde_json::from_value(json!({
            "protocolVersion": "1.0",
            "id": "cmd-1",
            "commandType": "turn.start",
            "projectId": "p1",
            "threadId": "t1",
            "turnId": "u1",
            "payload": {"text": "hello"}
        }))
        .unwrap();
        command.validate().unwrap();
        assert_eq!(command.command_id, "cmd-1");
        assert_eq!(command.text().unwrap(), "hello");
    }

    #[test]
    fn attachment_manifest_accepts_canonical_and_rolling_upgrade_shapes() {
        let canonical: AttachmentManifest = serde_json::from_value(json!({
            "id": "att_123",
            "sha256": "a".repeat(64),
            "mimeType": "image/png",
            "size": 8,
            "name": "input.png"
        }))
        .unwrap();
        canonical.validate().unwrap();
        assert_eq!(canonical.size, 8);
        assert_eq!(canonical.name, "input.png");

        let prior_writer: AttachmentManifest = serde_json::from_value(json!({
            "id": "att_123",
            "sha256": "a".repeat(64),
            "mimeType": "image/png",
            "byteSize": 8,
            "fileName": "input.png"
        }))
        .unwrap();
        prior_writer.validate().unwrap();
        assert_eq!(prior_writer.size, canonical.size);
        assert_eq!(prior_writer.name, canonical.name);
    }
}
