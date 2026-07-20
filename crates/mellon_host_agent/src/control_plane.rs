use crate::limits::{
    MAX_ARTIFACT_BYTES, MAX_ARTIFACT_UPLOAD_REQUEST_BYTES, MAX_ATTACHMENT_BYTES,
    MAX_COMMANDS_PER_POLL, MAX_CONTROL_REQUEST_BYTES, MAX_CONTROL_RESPONSE_BYTES,
};
use crate::protocol::{
    ArtifactReceipt, ArtifactUpload, AttachmentManifest, CommandAck, HostCommand, HostCredential,
    HostEvent, PairRequest, PairResponse, SecretString, StagedAttachment,
};
use crate::store::prepare_secure_dir;
use crate::util::{is_safe_identifier, now_millis, read_bounded_to_end, sha256_hex};
use crate::{AgentError, AgentResult, MELLON_PROTOCOL_VERSION};
use serde::Serialize;
use serde_json::{Value, json};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

static HEADER_COUNTER: AtomicU64 = AtomicU64::new(1);

pub struct TransportRequest {
    pub method: &'static str,
    pub path: String,
    pub bearer: Option<SecretString>,
    pub body: Option<Vec<u8>>,
    pub max_request_bytes: usize,
    pub max_response_bytes: usize,
}

impl std::fmt::Debug for TransportRequest {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("TransportRequest")
            .field("method", &self.method)
            .field("path", &self.path)
            .field("bearer", &self.bearer.as_ref().map(|_| "<redacted>"))
            .field("body_bytes", &self.body.as_ref().map(Vec::len))
            .field("max_request_bytes", &self.max_request_bytes)
            .field("max_response_bytes", &self.max_response_bytes)
            .finish()
    }
}

pub trait ControlTransport {
    fn execute(&mut self, request: TransportRequest) -> AgentResult<Vec<u8>>;
}

pub trait ControlPlane {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>>;
    fn acknowledge(&mut self, ack: &CommandAck) -> AgentResult<()>;
    fn send_events(&mut self, events: &[HostEvent]) -> AgentResult<()>;
}

pub trait AttachmentFetcher {
    fn fetch_attachment(
        &mut self,
        manifest: &AttachmentManifest,
        staging_root: &Path,
    ) -> AgentResult<StagedAttachment>;
}

/// Artifact uploads are causally dependent on the host events that describe their owning item.
/// Requiring the event transport here lets the bridge establish that ordering before upload.
pub trait ArtifactPublisher: ControlPlane {
    fn publish_artifact(&mut self, artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt>;
}

pub struct HttpControlPlane<T> {
    transport: T,
    credential: Option<HostCredential>,
}

impl<T: ControlTransport> HttpControlPlane<T> {
    pub fn new(transport: T) -> Self {
        Self {
            transport,
            credential: None,
        }
    }

    pub fn with_credential(transport: T, credential: HostCredential) -> Self {
        Self {
            transport,
            credential: Some(credential),
        }
    }

    pub fn set_credential(&mut self, credential: HostCredential) {
        self.credential = Some(credential);
    }

    pub fn pair(&mut self, request: &PairRequest) -> AgentResult<HostCredential> {
        let request_id = format!("host-pair-{}", now_millis());
        let bytes = envelope_bytes(
            Some(&request_id),
            &json!({
                "code": request.code,
                "name": request.name,
                "platform": request.platform,
                "agentVersion": request.agent_version,
                "codexVersion": request.codex_version,
            }),
        )?;
        let response = self.transport.execute(TransportRequest {
            method: "POST",
            path: "/v1/hosts/pair".into(),
            bearer: None,
            body: Some(bytes),
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        let pair: PairResponse = serde_json::from_value(unwrap_response_data(&response)?)?;
        if pair.protocol_version != MELLON_PROTOCOL_VERSION || !is_safe_identifier(&pair.host_id) {
            return Err(AgentError::new(
                "invalid_pair_response",
                "control plane returned an invalid host enrollment",
            ));
        }
        let credential = HostCredential {
            host_id: pair.host_id,
            host_token: pair.host_token,
            issued_at_ms: now_millis(),
        };
        self.credential = Some(credential.clone());
        Ok(credential)
    }

    fn token(&self) -> AgentResult<SecretString> {
        self.credential
            .as_ref()
            .map(|credential| credential.host_token.clone())
            .ok_or_else(|| AgentError::new("not_enrolled", "host is not enrolled"))
    }

    pub fn into_transport(self) -> T {
        self.transport
    }

    pub fn register_workspace(&mut self, workspace_ref: &str, label: &str) -> AgentResult<()> {
        if !is_safe_identifier(workspace_ref)
            || workspace_ref.len() < 8
            || workspace_ref.starts_with('.')
            || workspace_ref.contains("..")
            || label.is_empty()
            || label.len() > 160
            || label.contains(['\0', '\r', '\n'])
        {
            return Err(AgentError::new(
                "invalid_workspace_registration",
                "workspace reference or label is invalid",
            ));
        }
        let token = self.token()?;
        let body = envelope_bytes(
            Some(workspace_ref),
            &json!({"workspaceRef": workspace_ref, "workspaceLabel": label}),
        )?;
        let response = self.transport.execute(TransportRequest {
            method: "POST",
            path: "/v1/host/workspaces".into(),
            bearer: Some(token),
            body: Some(body),
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        let _ = unwrap_response_data(&response)?;
        Ok(())
    }

    pub fn heartbeat(&mut self, status: crate::protocol::HostStatus) -> AgentResult<()> {
        let token = self.token()?;
        let body = envelope_bytes(None, &json!({"status": status}))?;
        let response = self.transport.execute(TransportRequest {
            method: "POST",
            path: "/v1/host/heartbeat".into(),
            bearer: Some(token),
            body: Some(body),
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        let _ = unwrap_response_data(&response)?;
        Ok(())
    }
}

impl<T: ControlTransport> ControlPlane for HttpControlPlane<T> {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>> {
        let token = self.token()?;
        let response = self.transport.execute(TransportRequest {
            method: "GET",
            path: "/v1/host/commands".into(),
            bearer: Some(token),
            body: None,
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        let value = unwrap_response_data(&response)?;
        let command_values = match value {
            Value::Array(commands) => commands,
            Value::Object(mut object) => object
                .remove("commands")
                .and_then(|commands| commands.as_array().cloned())
                .ok_or_else(|| {
                    AgentError::new("invalid_poll_response", "commands array is missing")
                })?,
            _ => {
                return Err(AgentError::new(
                    "invalid_poll_response",
                    "poll response must be an object or array",
                ));
            }
        };
        if command_values.len() > MAX_COMMANDS_PER_POLL {
            return Err(AgentError::new(
                "too_many_commands",
                format!("poll exceeds {MAX_COMMANDS_PER_POLL} commands"),
            ));
        }
        command_values
            .into_iter()
            .map(|value| serde_json::from_value(value).map_err(Into::into))
            .collect()
    }

    fn acknowledge(&mut self, ack: &CommandAck) -> AgentResult<()> {
        if !is_safe_identifier(&ack.command_id) {
            return Err(AgentError::new(
                "invalid_command_id",
                "cannot place command id in acknowledgement path",
            ));
        }
        let token = self.token()?;
        let state = match ack.status {
            crate::protocol::AckStatus::Succeeded => "completed",
            crate::protocol::AckStatus::Failed | crate::protocol::AckStatus::Rejected => "failed",
        };
        let body = envelope_bytes(
            Some(&ack.command_id),
            &json!({
                "state": state,
                "result": ack.result,
                "errorCategory": ack.error_category
            }),
        )?;
        self.transport.execute(TransportRequest {
            method: "POST",
            path: format!("/v1/host/commands/{}/ack", ack.command_id),
            bearer: Some(token),
            body: Some(body),
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        Ok(())
    }

    fn send_events(&mut self, events: &[HostEvent]) -> AgentResult<()> {
        if events.is_empty() {
            return Ok(());
        }
        for event in events {
            if event.protocol_version != MELLON_PROTOCOL_VERSION {
                return Err(AgentError::new(
                    "unsupported_protocol_version",
                    "event protocol version is unsupported",
                ));
            }
            event.validate_size()?;
        }
        let token = self.token()?;
        let wire_events: Vec<_> = events
            .iter()
            .map(wire_host_event)
            .collect::<AgentResult<_>>()?;
        let body = envelope_bytes(None, &json!({"events": wire_events}))?;
        self.transport.execute(TransportRequest {
            method: "POST",
            path: "/v1/host/events".into(),
            bearer: Some(token),
            body: Some(body),
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        Ok(())
    }
}

impl<T: ControlTransport> ArtifactPublisher for HttpControlPlane<T> {
    fn publish_artifact(&mut self, artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt> {
        validate_artifact_upload(artifact)?;
        let token = self.token()?;
        let request_id = artifact.idempotency_key.clone();
        let body = envelope_bytes(
            Some(&request_id),
            &json!({
                "projectId": artifact.project_id,
                "threadId": artifact.thread_id,
                "turnId": artifact.turn_id,
                "itemId": artifact.item_id,
                "mediaType": artifact.media_type,
                "contentBase64": base64_encode(&artifact.bytes),
                "sha256": artifact.sha256,
                "fileName": artifact.file_name,
                "kind": artifact.kind,
                "idempotencyKey": artifact.idempotency_key,
            }),
        )?;
        let response = self.transport.execute(TransportRequest {
            method: "POST",
            path: "/v1/host/artifacts".into(),
            bearer: Some(token),
            body: Some(body),
            max_request_bytes: MAX_ARTIFACT_UPLOAD_REQUEST_BYTES,
            max_response_bytes: MAX_CONTROL_RESPONSE_BYTES,
        })?;
        let receipt: ArtifactReceipt = serde_json::from_value(unwrap_response_data(&response)?)?;
        if !is_safe_identifier(&receipt.id) {
            return Err(AgentError::new(
                "invalid_artifact_response",
                "artifact receipt id is invalid",
            ));
        }
        if receipt.project_id.as_deref() != Some(artifact.project_id.as_str())
            || receipt.thread_id.as_deref() != Some(artifact.thread_id.as_str())
            || receipt.turn_id.as_deref() != Some(artifact.turn_id.as_str())
            || receipt.item_id.as_deref() != artifact.item_id.as_deref()
            || receipt.media_type.as_deref() != Some(artifact.media_type.as_str())
            || receipt.file_name.as_deref() != Some(artifact.file_name.as_str())
            || receipt.sha256.as_deref() != Some(artifact.sha256.as_str())
            || receipt.size != Some(artifact.bytes.len() as u64)
        {
            return Err(AgentError::new(
                "artifact_receipt_mismatch",
                "artifact receipt does not match uploaded bytes",
            ));
        }
        Ok(receipt)
    }
}

pub(crate) fn validate_artifact_upload(artifact: &ArtifactUpload) -> AgentResult<()> {
    if artifact.idempotency_key.len() != 73
        || !artifact.idempotency_key.starts_with("artifact-")
        || !artifact.idempotency_key[9..]
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        || !is_safe_identifier(&artifact.project_id)
        || !is_safe_identifier(&artifact.thread_id)
        || !is_safe_identifier(&artifact.turn_id)
        || artifact
            .item_id
            .as_deref()
            .is_some_and(|id| !is_safe_identifier(id))
    {
        return Err(AgentError::new(
            "invalid_artifact_binding",
            "artifact binding contains an invalid identifier",
        ));
    }
    if artifact.bytes.is_empty() || artifact.bytes.len() as u64 > MAX_ARTIFACT_BYTES {
        return Err(AgentError::new(
            "invalid_artifact_size",
            "artifact size is outside the allowed range",
        ));
    }
    if artifact.sha256 != sha256_hex(&artifact.bytes) {
        return Err(AgentError::new(
            "artifact_hash_mismatch",
            "artifact SHA-256 does not match its bytes",
        ));
    }
    if !matches!(
        artifact.media_type.as_str(),
        "image/png" | "image/jpeg" | "image/webp"
    ) || artifact.kind != "image"
    {
        return Err(AgentError::new(
            "unsupported_artifact_type",
            "only validated generated image artifacts are supported",
        ));
    }
    validate_attachment_content(&artifact.media_type, &artifact.bytes)?;
    if artifact.file_name.is_empty()
        || artifact.file_name.len() > 255
        || artifact.file_name.trim() != artifact.file_name
        || artifact.file_name.chars().any(char::is_control)
        || artifact.file_name.contains(['/', '\\'])
    {
        return Err(AgentError::new(
            "invalid_artifact_name",
            "artifact file name is invalid",
        ));
    }
    Ok(())
}

fn base64_encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut encoded = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let first = chunk[0];
        let second = chunk.get(1).copied().unwrap_or(0);
        let third = chunk.get(2).copied().unwrap_or(0);
        encoded.push(ALPHABET[(first >> 2) as usize] as char);
        encoded.push(ALPHABET[(((first & 0x03) << 4) | (second >> 4)) as usize] as char);
        encoded.push(if chunk.len() > 1 {
            ALPHABET[(((second & 0x0f) << 2) | (third >> 6)) as usize] as char
        } else {
            '='
        });
        encoded.push(if chunk.len() > 2 {
            ALPHABET[(third & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    encoded
}

impl<T: ControlTransport> AttachmentFetcher for HttpControlPlane<T> {
    fn fetch_attachment(
        &mut self,
        manifest: &AttachmentManifest,
        staging_root: &Path,
    ) -> AgentResult<StagedAttachment> {
        manifest.validate()?;
        prepare_secure_dir(staging_root)?;
        let token = self.token()?;
        let max_response_bytes = usize::try_from(manifest.size.saturating_add(1))
            .unwrap_or(MAX_ATTACHMENT_BYTES as usize)
            .min(MAX_ATTACHMENT_BYTES as usize);
        let bytes = self.transport.execute(TransportRequest {
            method: "GET",
            path: format!("/v1/host/attachments/{}", manifest.id),
            bearer: Some(token),
            body: None,
            max_request_bytes: MAX_CONTROL_REQUEST_BYTES,
            max_response_bytes,
        })?;
        if bytes.len() as u64 != manifest.size {
            return Err(AgentError::new(
                "attachment_size_mismatch",
                "downloaded attachment size does not match its immutable manifest",
            ));
        }
        if sha256_hex(&bytes) != manifest.sha256 {
            return Err(AgentError::new(
                "attachment_hash_mismatch",
                "downloaded attachment hash does not match its immutable manifest",
            ));
        }
        validate_attachment_content(&manifest.mime_type, &bytes)?;
        let extension = mime_extension(&manifest.mime_type);
        let path = create_staging_path(staging_root, extension)?;
        let result = write_owner_only(&path, &bytes);
        if result.is_err() {
            let _ = fs::remove_file(&path);
        }
        result?;
        Ok(StagedAttachment {
            manifest: manifest.clone(),
            path,
        })
    }
}

fn validate_attachment_content(mime_type: &str, bytes: &[u8]) -> AgentResult<()> {
    let valid = match mime_type {
        "image/png" => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        "image/jpeg" => bytes.starts_with(&[0xff, 0xd8, 0xff]),
        "image/webp" => bytes.len() >= 12 && bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP",
        "application/pdf" => bytes.starts_with(b"%PDF-"),
        "text/plain" => std::str::from_utf8(bytes).is_ok() && !bytes.contains(&0),
        "application/json" => serde_json::from_slice::<Value>(bytes).is_ok(),
        _ => false,
    };
    if !valid {
        return Err(AgentError::new(
            "attachment_mime_mismatch",
            "downloaded bytes do not match the declared MIME type",
        ));
    }
    Ok(())
}

fn mime_extension(mime_type: &str) -> &'static str {
    match mime_type {
        "image/png" => "png",
        "image/jpeg" => "jpg",
        "image/webp" => "webp",
        "application/pdf" => "pdf",
        "application/json" => "json",
        "text/plain" => "txt",
        _ => "bin",
    }
}

fn create_staging_path(root: &Path, extension: &str) -> AgentResult<PathBuf> {
    for _ in 0..16 {
        let suffix = random_suffix()?;
        let path = root.join(format!(".mellon-attachment-{suffix}.{extension}"));
        if !path.exists() {
            return Ok(path);
        }
    }
    Err(AgentError::new(
        "attachment_stage_failed",
        "could not allocate a unique staging path",
    ))
}

fn random_suffix() -> AgentResult<String> {
    let mut bytes = [0_u8; 16];
    #[cfg(unix)]
    {
        let mut random = fs::File::open("/dev/urandom")
            .map_err(|error| AgentError::io("random_source_failed", error))?;
        random
            .read_exact(&mut bytes)
            .map_err(|error| AgentError::io("random_source_failed", error))?;
    }
    #[cfg(not(unix))]
    {
        let material = format!(
            "{}:{}:{}",
            now_millis(),
            std::process::id(),
            HEADER_COUNTER.fetch_add(1, Ordering::Relaxed)
        );
        let digest = sha256_hex(material);
        for (index, chunk) in digest.as_bytes().chunks_exact(2).take(16).enumerate() {
            bytes[index] = u8::from_str_radix(std::str::from_utf8(chunk).unwrap_or("00"), 16)
                .unwrap_or_default();
        }
    }
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn write_owner_only(path: &Path, bytes: &[u8]) -> AgentResult<()> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(path)
        .map_err(|error| AgentError::io("attachment_stage_failed", error))?;
    file.write_all(bytes)
        .map_err(|error| AgentError::io("attachment_stage_failed", error))?;
    file.sync_all()
        .map_err(|error| AgentError::io("attachment_stage_failed", error))
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireEnvelope<'a, T> {
    protocol_version: &'static str,
    request_id: Option<&'a str>,
    data: T,
}

fn envelope_bytes(request_id: Option<&str>, data: &Value) -> AgentResult<Vec<u8>> {
    serde_json::to_vec(&WireEnvelope {
        protocol_version: MELLON_PROTOCOL_VERSION,
        request_id,
        data,
    })
    .map_err(Into::into)
}

/// Public responses are versioned envelopes. Raw data remains a tolerant-reader path for local
/// fixtures and rolling upgrades, but writers always emit envelopes.
fn unwrap_response_data(bytes: &[u8]) -> AgentResult<Value> {
    let mut value: Value = serde_json::from_slice(bytes)?;
    let Some(object) = value.as_object_mut() else {
        return Ok(value);
    };
    if object.contains_key("protocolVersion") {
        if object.get("protocolVersion").and_then(Value::as_str) != Some(MELLON_PROTOCOL_VERSION) {
            return Err(AgentError::new(
                "unsupported_protocol_version",
                "control-plane response protocol version is unsupported",
            ));
        }
        if let Some(data) = object.remove("data") {
            return Ok(data);
        }
        object.remove("protocolVersion");
        object.remove("requestId");
    }
    Ok(value)
}

fn wire_host_event(event: &HostEvent) -> AgentResult<Value> {
    let public_kind = match event.kind.as_str() {
        "turn.started" => "turnStarted",
        "turn.terminal" => "turnStatusChanged",
        "item.started" => "itemStarted",
        "item.completed" => "itemCompleted",
        "item.delta" | "turn.diff.updated" | "turn.plan.updated" | "turn.error" => "itemDelta",
        "approval.required" => "approvalRequested",
        "approval.resolved" | "approval.invalidated" => "approvalResolved",
        "artifact.created" => "artifactCreated",
        "host.heartbeat" => "hostStatusChanged",
        "thread.ready" | "thread.reconciled" => "threadUpdated",
        _ => {
            return Err(AgentError::new(
                "unsupported_host_event",
                "internal host event has no protocol 1.0 mapping",
            ));
        }
    };
    let mut data = json!({
        "protocolVersion": MELLON_PROTOCOL_VERSION,
        "eventId": event.event_id,
        "sequence": event.sequence,
        "kind": public_kind,
        "hostId": event.host_id,
        "projectId": event.project_id,
        "threadId": event.thread_id,
        "turnId": event.turn_id,
        "itemId": event.item_id,
        "occurredAt": event.occurred_at,
        "payload": event.payload,
    });
    if event.kind == "turn.started" {
        data["payload"]["status"] = json!("running");
    }
    if matches!(event.kind.as_str(), "item.started" | "item.completed") {
        let item = event
            .payload
            .get("item")
            .cloned()
            .unwrap_or_else(|| json!({}));
        let (item_kind, item_data) = normalize_codex_item(&item);
        data["itemKind"] = json!(item_kind);
        data["payload"] = json!({
            "id": event.item_id,
            "kind": item_kind,
            "status": if event.kind == "item.started" { "running" } else { "completed" },
            "data": item_data,
        });
    }
    if event.kind == "item.delta" {
        let delta_kind = event
            .payload
            .get("deltaKind")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let (item_kind, item_data) = normalize_codex_delta(delta_kind, &event.payload);
        data["itemKind"] = json!(item_kind);
        data["payload"] = json!({
            "id": event.item_id,
            "kind": item_kind,
            "status": "running",
            "data": item_data,
        });
    }
    if event.kind == "approval.required" {
        data["action"] = event
            .payload
            .get("action")
            .cloned()
            .unwrap_or_else(|| event.payload.clone());
        if let Some(expires_at) = event.payload.get("expiresAt") {
            data["expiresAt"] = expires_at.clone();
        }
    }
    if event.kind == "approval.invalidated" {
        data["payload"]["status"] = json!("declined");
    }
    Ok(data)
}

fn codex_item_type(value: &str) -> &'static str {
    match value {
        "agentMessage" => "assistantMessage",
        "userMessage" => "userMessage",
        "reasoning" => "reasoning",
        "plan" => "plan",
        "commandExecution" => "command",
        "fileChange" => "fileChange",
        "mcpToolCall" | "dynamicToolCall" => "tool",
        "imageGeneration" => "image",
        _ => "error",
    }
}

/// Converts the pinned Codex app-server item union into Mellon-owned card data. The control
/// plane persists this representation, so clients never need to understand Codex's evolving
/// item fields and a reopened conversation renders exactly like the live stream.
fn normalize_codex_item(item: &Value) -> (&'static str, Value) {
    let item_type = item.get("type").and_then(Value::as_str).unwrap_or_default();
    if item_type == "imageGeneration"
        && item.get("artifactPending").and_then(Value::as_bool) == Some(false)
    {
        return (
            "error",
            json!({
                "text": "Generated image could not be staged.",
                "errorCategory": item
                    .get("artifactErrorCategory")
                    .and_then(Value::as_str)
                    .unwrap_or("artifact_stage_failed"),
            }),
        );
    }
    let kind = codex_item_type(item_type);
    let data = match item_type {
        "userMessage" => {
            let text = item
                .get("content")
                .and_then(Value::as_array)
                .map(|content| {
                    content
                        .iter()
                        .filter(|part| part.get("type").and_then(Value::as_str) == Some("text"))
                        .filter_map(|part| part.get("text").and_then(Value::as_str))
                        .collect::<Vec<_>>()
                        .join("\n")
                })
                .filter(|text| !text.is_empty())
                .or_else(|| item.get("text").and_then(Value::as_str).map(str::to_owned))
                .unwrap_or_else(|| "Shared attachment".to_owned());
            json!({"text": text})
        }
        "agentMessage" => json!({
            "text": item.get("text").and_then(Value::as_str).unwrap_or_default()
        }),
        "reasoning" => {
            let summary = join_string_values(item.get("summary"));
            json!({"summary": summary})
        }
        "plan" => {
            let text = item.get("text").and_then(Value::as_str).unwrap_or_default();
            let steps = text
                .lines()
                .map(|line| line.trim().trim_start_matches(['-', '*']).trim())
                .filter(|line| !line.is_empty())
                .collect::<Vec<_>>();
            json!({"title": "Plan", "text": text, "steps": steps})
        }
        "commandExecution" => json!({
            "command": item.get("command").and_then(Value::as_str).unwrap_or_default(),
            "status": item.get("status").and_then(Value::as_str).unwrap_or("running"),
            "output": item.get("aggregatedOutput").and_then(Value::as_str).unwrap_or_default(),
            "exitCode": item.get("exitCode").cloned().unwrap_or(Value::Null),
            "durationMs": item.get("durationMs").cloned().unwrap_or(Value::Null),
        }),
        "fileChange" => {
            let changes = item
                .get("changes")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let path = if changes.len() == 1 {
                changes[0]
                    .get("path")
                    .and_then(Value::as_str)
                    .unwrap_or("File")
                    .to_owned()
            } else if changes.is_empty() {
                "File".to_owned()
            } else {
                format!("{} files", changes.len())
            };
            let normalized_changes = changes
                .into_iter()
                .map(|change| {
                    json!({
                        "path": change.get("path").and_then(Value::as_str).unwrap_or("File"),
                        "kind": change.get("kind").and_then(Value::as_str).unwrap_or("update"),
                        "diff": change.get("diff").and_then(Value::as_str).unwrap_or_default(),
                    })
                })
                .collect::<Vec<_>>();
            json!({
                "path": path,
                "status": item.get("status").and_then(Value::as_str).unwrap_or("running"),
                "changes": normalized_changes,
            })
        }
        "mcpToolCall" | "dynamicToolCall" => {
            let server = item.get("server").and_then(Value::as_str);
            let tool = item
                .get("tool")
                .and_then(Value::as_str)
                .unwrap_or("Tool call");
            let name = server
                .map(|server| format!("{server}/{tool}"))
                .unwrap_or_else(|| tool.to_owned());
            json!({
                "name": name,
                "status": item.get("status").and_then(Value::as_str).unwrap_or("running"),
                "summary": item.pointer("/error/message").and_then(Value::as_str).unwrap_or("Tool completed."),
            })
        }
        "imageGeneration" => json!({
            "status": item.get("status").and_then(Value::as_str).unwrap_or("running"),
            "prompt": item.get("revisedPrompt").and_then(Value::as_str),
            "artifactPending": item.get("artifactPending").and_then(Value::as_bool).unwrap_or(true),
        }),
        _ => json!({"text": format!("Unsupported Codex item type: {item_type}")}),
    };
    (kind, data)
}

fn normalize_codex_delta(method: &str, payload: &Value) -> (&'static str, Value) {
    let delta = payload
        .get("delta")
        .and_then(Value::as_str)
        .unwrap_or_default();
    match method {
        "item/agentMessage/delta" => ("assistantMessage", json!({"text": delta})),
        "item/reasoning/summaryTextDelta" | "item/reasoning/textDelta" => {
            ("reasoning", json!({"summary": delta}))
        }
        "item/plan/delta" => ("plan", json!({"text": delta, "steps": [delta]})),
        "item/commandExecution/outputDelta" => ("command", json!({"output": delta})),
        "item/fileChange/outputDelta" => ("fileChange", json!({"output": delta})),
        _ => ("error", json!({"text": delta})),
    }
}

fn join_string_values(value: Option<&Value>) -> String {
    value
        .and_then(Value::as_array)
        .map(|values| {
            values
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join("\n")
        })
        .or_else(|| value.and_then(Value::as_str).map(str::to_owned))
        .unwrap_or_default()
}

/// HTTPS transport implemented with the system curl binary so this small host binary does not
/// embed a second TLS stack. Tokens are passed through an owner-only temporary header file, never
/// process arguments. Plain HTTP is accepted only for an explicitly enabled loopback fixture.
pub struct CurlTransport {
    base_url: String,
    private_dir: PathBuf,
    allow_insecure_loopback: bool,
    curl_binary: PathBuf,
}

impl CurlTransport {
    pub fn new(
        base_url: impl Into<String>,
        private_dir: impl AsRef<Path>,
        allow_insecure_loopback: bool,
    ) -> AgentResult<Self> {
        let base_url = base_url.into().trim_end_matches('/').to_owned();
        validate_control_plane_url(&base_url, allow_insecure_loopback)?;
        prepare_secure_dir(private_dir.as_ref())?;
        Ok(Self {
            base_url,
            private_dir: private_dir.as_ref().to_owned(),
            allow_insecure_loopback,
            curl_binary: PathBuf::from("curl"),
        })
    }

    pub fn with_curl_binary(mut self, binary: impl Into<PathBuf>) -> Self {
        self.curl_binary = binary.into();
        self
    }
}

impl ControlTransport for CurlTransport {
    fn execute(&mut self, request: TransportRequest) -> AgentResult<Vec<u8>> {
        if !request.path.starts_with('/')
            || request.path.contains(['\r', '\n', '#', '?'])
            || !matches!(request.method, "GET" | "POST")
        {
            return Err(AgentError::new(
                "invalid_control_request",
                "control-plane method or path is invalid",
            ));
        }
        let body_len = request.body.as_ref().map_or(0, Vec::len);
        if request.max_request_bytes == 0
            || request.max_request_bytes > MAX_ARTIFACT_UPLOAD_REQUEST_BYTES
        {
            return Err(AgentError::new(
                "invalid_control_request_limit",
                "control-plane request limit is invalid",
            ));
        }
        if body_len > request.max_request_bytes {
            return Err(AgentError::new(
                "control_request_too_large",
                format!("request exceeds {} bytes", request.max_request_bytes),
            ));
        }
        let header_file = request
            .bearer
            .as_ref()
            .map(|token| AuthHeaderFile::create(&self.private_dir, token))
            .transpose()?;

        let mut command = Command::new(&self.curl_binary);
        command
            .args([
                "--silent",
                "--show-error",
                "--fail-with-body",
                "--max-time",
                "35",
                "--connect-timeout",
                "10",
                "--request",
                request.method,
                "--url",
            ])
            .arg(format!("{}{}", self.base_url, request.path))
            .args(["--header", "Content-Type: application/json"]);
        if self.base_url.starts_with("https://") {
            command.args(["--proto", "=https", "--proto-redir", "=https", "--tlsv1.3"]);
        } else if !self.allow_insecure_loopback {
            return Err(AgentError::new(
                "tls_required",
                "plain HTTP control-plane transport is disabled",
            ));
        }
        if let Some(header_file) = &header_file {
            command
                .arg("--header")
                .arg(format!("@{}", header_file.path.display()));
        }
        if request.body.is_some() {
            command.args(["--data-binary", "@-"]);
        }
        command
            .stdin(if request.body.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut child = command
            .spawn()
            .map_err(|error| AgentError::io("control_transport_spawn_failed", error))?;
        if let Some(body) = request.body {
            let write_result = child
                .stdin
                .take()
                .ok_or_else(|| AgentError::new("control_transport_failed", "stdin unavailable"))?
                .write_all(&body);
            if let Err(error) = write_result {
                let _ = child.kill();
                let _ = child.wait();
                return Err(AgentError::io("control_request_write_failed", error));
            }
        }
        let result = {
            let stdout = child
                .stdout
                .as_mut()
                .ok_or_else(|| AgentError::new("control_transport_failed", "stdout unavailable"))?;
            read_bounded_to_end(stdout, request.max_response_bytes)
        };
        if result.is_err() {
            let _ = child.kill();
        }
        let status = child
            .wait()
            .map_err(|error| AgentError::io("control_transport_wait_failed", error))?;
        let bytes = result?;
        if !status.success() {
            return Err(AgentError::new(
                "control_transport_failed",
                format!("curl exited with {}", status.code().unwrap_or(-1)),
            ));
        }
        Ok(bytes)
    }
}

fn validate_control_plane_url(url: &str, allow_insecure_loopback: bool) -> AgentResult<()> {
    if url.contains(['\r', '\n', '\0', '?', '#']) || url.ends_with('/') {
        return Err(AgentError::new(
            "invalid_control_plane_url",
            "control-plane URL contains unsupported characters",
        ));
    }
    if url.starts_with("https://") {
        let authority = url
            .strip_prefix("https://")
            .unwrap_or_default()
            .split('/')
            .next()
            .unwrap_or_default();
        if authority.is_empty() || authority.contains('@') {
            return Err(AgentError::new(
                "invalid_control_plane_url",
                "control-plane authority is invalid",
            ));
        }
        return Ok(());
    }
    if allow_insecure_loopback && url.starts_with("http://") {
        let authority = url
            .strip_prefix("http://")
            .unwrap_or_default()
            .split('/')
            .next()
            .unwrap_or_default();
        let host = authority
            .trim_start_matches('[')
            .split([':', ']'])
            .next()
            .unwrap_or_default();
        if matches!(host, "127.0.0.1" | "localhost" | "::1") {
            return Ok(());
        }
    }
    Err(AgentError::new(
        "tls_required",
        "control-plane URL must use HTTPS; fixture HTTP is loopback-only",
    ))
}

struct AuthHeaderFile {
    path: PathBuf,
}

impl AuthHeaderFile {
    fn create(directory: &Path, token: &SecretString) -> AgentResult<Self> {
        prepare_secure_dir(directory)?;
        let path = directory.join(format!(
            ".curl-auth-{}-{}",
            std::process::id(),
            HEADER_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options
            .open(&path)
            .map_err(|error| AgentError::io("auth_header_create_failed", error))?;
        writeln!(file, "Authorization: Bearer {}", token.expose())
            .map_err(|error| AgentError::io("auth_header_write_failed", error))?;
        file.sync_all()
            .map_err(|error| AgentError::io("auth_header_sync_failed", error))?;
        Ok(Self { path })
    }
}

impl Drop for AuthHeaderFile {
    fn drop(&mut self) {
        if let Ok(mut file) = OpenOptions::new().write(true).open(&self.path)
            && let Ok(metadata) = file.metadata()
        {
            let zeros = vec![0_u8; metadata.len().min(64 * 1024) as usize];
            let _ = file.write_all(&zeros);
            let _ = file.sync_all();
        }
        let _ = fs::remove_file(&self.path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{AckStatus, HostStatus};
    use std::collections::VecDeque;

    #[derive(Default)]
    struct MockTransport {
        requests: Vec<TransportRequest>,
        responses: VecDeque<Vec<u8>>,
    }

    impl ControlTransport for MockTransport {
        fn execute(&mut self, request: TransportRequest) -> AgentResult<Vec<u8>> {
            self.requests.push(request);
            Ok(self.responses.pop_front().unwrap_or_else(|| b"{}".to_vec()))
        }
    }

    fn credential() -> HostCredential {
        HostCredential {
            host_id: "host-1".into(),
            host_token: SecretString::new("host-token-0123456789").unwrap(),
            issued_at_ms: 1,
        }
    }

    #[test]
    fn exact_control_plane_routes_and_bearer_are_used() {
        let mut transport = MockTransport::default();
        transport.responses.push_back(
            serde_json::to_vec(&json!({"commands": [{
                "protocolVersion": "1.0", "commandId": "cmd-1", "kind": "noop"
            }]}))
            .unwrap(),
        );
        transport.responses.push_back(b"{}".to_vec());
        transport.responses.push_back(b"{}".to_vec());
        let mut client = HttpControlPlane::with_credential(transport, credential());
        let commands = client.poll_commands().unwrap();
        assert_eq!(commands.len(), 1);
        client
            .acknowledge(&CommandAck {
                protocol_version: "1.0".into(),
                command_id: "cmd-1".into(),
                status: AckStatus::Succeeded,
                result: Some(json!({})),
                error_category: None,
            })
            .unwrap();
        client
            .send_events(&[HostEvent {
                protocol_version: "1.0".into(),
                event_id: "event-1".into(),
                sequence: 1,
                host_id: "host-1".into(),
                kind: "host.heartbeat".into(),
                project_id: None,
                thread_id: None,
                turn_id: None,
                item_id: None,
                occurred_at: "1970-01-01T00:00:00.001Z".into(),
                payload: serde_json::to_value(HostStatus::Online).unwrap(),
            }])
            .unwrap();
        let transport = client.into_transport();
        assert_eq!(transport.requests[0].path, "/v1/host/commands");
        assert_eq!(transport.requests[1].path, "/v1/host/commands/cmd-1/ack");
        assert_eq!(transport.requests[2].path, "/v1/host/events");
        assert!(
            transport
                .requests
                .iter()
                .all(|request| request.bearer.is_some())
        );
        assert!(!format!("{:?}", transport.requests[0]).contains("host-token"));
        let event_body: Value =
            serde_json::from_slice(transport.requests[2].body.as_deref().expect("event body"))
                .unwrap();
        assert_eq!(event_body["protocolVersion"], "1.0");
        assert_eq!(event_body["data"]["events"][0]["kind"], "hostStatusChanged");
        assert_eq!(event_body["data"]["events"][0]["eventId"], "event-1");
        assert!(event_body["data"]["events"][0].get("type").is_none());
        assert!(event_body["data"]["events"][0].get("hostEventId").is_none());
    }

    #[test]
    fn pairing_is_the_only_unauthenticated_route() {
        let mut transport = MockTransport::default();
        transport.responses.push_back(
            serde_json::to_vec(&json!({
                "protocolVersion": "1.0",
                "data": {
                    "hostId": "host-1",
                    "hostToken": "new-host-token-0123456789"
                }
            }))
            .unwrap(),
        );
        let mut client = HttpControlPlane::new(transport);
        let result = client
            .pair(&PairRequest {
                code: SecretString::new("pairing-code-012345").unwrap(),
                name: "Fixture host".into(),
                agent_version: "0.1.0".into(),
                codex_version: "0.144.6".into(),
                platform: "test".into(),
            })
            .unwrap();
        assert_eq!(result.host_id, "host-1");
        let transport = client.into_transport();
        assert_eq!(transport.requests[0].path, "/v1/hosts/pair");
        assert!(transport.requests[0].bearer.is_none());
        assert!(!format!("{:?}", transport.requests[0]).contains("pairing-code"));
    }

    #[test]
    fn insecure_transport_is_loopback_and_opt_in_only() {
        let directory = std::env::temp_dir().join(format!(
            "mellon-curl-test-{}-{}",
            std::process::id(),
            HEADER_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        assert!(CurlTransport::new("http://example.com", &directory, true).is_err());
        assert!(CurlTransport::new("http://127.0.0.1:8080", &directory, false).is_err());
        assert!(CurlTransport::new("http://127.0.0.1:8080", &directory, true).is_ok());
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn attachment_download_is_hash_and_content_bound() {
        let expected = b"expected png bytes";
        let manifest = AttachmentManifest {
            id: "attachment-1".into(),
            sha256: sha256_hex(expected),
            mime_type: "image/png".into(),
            size: expected.len() as u64,
            name: "image.png".into(),
        };
        let mut transport = MockTransport::default();
        transport
            .responses
            .push_back(b"tampered png bytes".to_vec());
        let mut client = HttpControlPlane::with_credential(transport, credential());
        let directory = std::env::temp_dir().join(format!(
            "mellon-attachment-test-{}-{}",
            std::process::id(),
            HEADER_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&directory).unwrap();
        let error = client.fetch_attachment(&manifest, &directory).unwrap_err();
        assert!(matches!(
            error.category(),
            "attachment_size_mismatch" | "attachment_hash_mismatch"
        ));
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 0);
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn artifact_upload_uses_canonical_envelope_and_exact_route() {
        let bytes = b"\x89PNG\r\n\x1a\nfixture".to_vec();
        let sha256 = sha256_hex(&bytes);
        let mut transport = MockTransport::default();
        transport.responses.push_back(
            serde_json::to_vec(&json!({
                "protocolVersion": "1.0",
                "data": {
                    "id": "artifact-1",
                    "projectId": "project-1",
                    "threadId": "thread-1",
                    "turnId": "turn-1",
                    "itemId": "item-1",
                    "mediaType": "image/png",
                    "fileName": "generated.png",
                    "size": bytes.len(),
                    "sha256": sha256
                }
            }))
            .unwrap(),
        );
        let mut client = HttpControlPlane::with_credential(transport, credential());
        let receipt = client
            .publish_artifact(&ArtifactUpload {
                idempotency_key: format!("artifact-{}", "a".repeat(64)),
                project_id: "project-1".into(),
                thread_id: "thread-1".into(),
                turn_id: "turn-1".into(),
                item_id: Some("item-1".into()),
                media_type: "image/png".into(),
                file_name: "generated.png".into(),
                kind: "image".into(),
                sha256: sha256_hex(&bytes),
                bytes,
            })
            .unwrap();
        assert_eq!(receipt.id, "artifact-1");
        let transport = client.into_transport();
        assert_eq!(transport.requests[0].path, "/v1/host/artifacts");
        assert_eq!(
            transport.requests[0].max_request_bytes,
            MAX_ARTIFACT_UPLOAD_REQUEST_BYTES
        );
        let body: Value = serde_json::from_slice(
            transport.requests[0]
                .body
                .as_deref()
                .expect("artifact body"),
        )
        .unwrap();
        assert_eq!(body["protocolVersion"], "1.0");
        assert_eq!(body["requestId"], format!("artifact-{}", "a".repeat(64)));
        assert_eq!(body["data"]["idempotencyKey"], body["requestId"]);
        assert_eq!(body["data"]["projectId"], "project-1");
        assert_eq!(body["data"]["mediaType"], "image/png");
        assert!(body.get("contentBase64").is_none());
    }

    #[test]
    fn artifact_upload_rejects_noncanonical_filename_before_transport() {
        let bytes = b"\x89PNG\r\n\x1a\nfixture".to_vec();
        let mut client = HttpControlPlane::with_credential(MockTransport::default(), credential());
        let error = client
            .publish_artifact(&ArtifactUpload {
                idempotency_key: format!("artifact-{}", "a".repeat(64)),
                project_id: "project-1".into(),
                thread_id: "thread-1".into(),
                turn_id: "turn-1".into(),
                item_id: Some("item-1".into()),
                media_type: "image/png".into(),
                file_name: " generated.png".into(),
                kind: "image".into(),
                sha256: sha256_hex(&bytes),
                bytes,
            })
            .expect_err("whitespace-normalized filenames would break exact receipt binding");
        assert_eq!(error.category(), "invalid_artifact_name");
        assert!(client.into_transport().requests.is_empty());
    }

    #[test]
    fn workspace_registration_is_idempotent_and_never_contains_a_local_path() {
        let mut transport = MockTransport::default();
        transport
            .responses
            .extend([b"{}".to_vec(), b"{}".to_vec(), b"{}".to_vec()]);
        let mut client = HttpControlPlane::with_credential(transport, credential());
        client
            .register_workspace("workspace-alpha", "workspace-alpha")
            .unwrap();
        client
            .register_workspace("workspace-alpha", "workspace-alpha")
            .unwrap();
        client.heartbeat(HostStatus::Online).unwrap();
        let transport = client.into_transport();
        assert_eq!(transport.requests[0].path, "/v1/host/workspaces");
        assert_eq!(transport.requests[1].path, "/v1/host/workspaces");
        assert_eq!(transport.requests[2].path, "/v1/host/heartbeat");
        let body: Value = serde_json::from_slice(
            transport.requests[0]
                .body
                .as_deref()
                .expect("workspace registration body"),
        )
        .unwrap();
        assert_eq!(body["data"]["workspaceRef"], "workspace-alpha");
        assert_eq!(body["data"]["workspaceLabel"], "workspace-alpha");
        assert!(!body.to_string().contains("/private/"));
    }

    #[test]
    fn codex_items_are_normalized_to_stable_mellon_card_data() {
        let event = |sequence, item_id: &str, item: Value| HostEvent {
            protocol_version: "1.0".into(),
            event_id: format!("event-{sequence}"),
            sequence,
            host_id: "host-1".into(),
            kind: "item.completed".into(),
            project_id: Some("project-1".into()),
            thread_id: Some("thread-1".into()),
            turn_id: Some("turn-1".into()),
            item_id: Some(item_id.into()),
            occurred_at: "1970-01-01T00:00:00.001Z".into(),
            payload: json!({"item": item}),
        };

        let user = wire_host_event(&event(
            1,
            "user-item",
            json!({
                "id": "user-item",
                "type": "userMessage",
                "clientId": null,
                "content": [
                    {"type": "text", "text": "Inspect the contract.", "text_elements": []},
                    {"type": "localImage", "path": "/private/local-only.png"}
                ]
            }),
        ))
        .unwrap();
        assert_eq!(user["itemKind"], "userMessage");
        assert_eq!(user["payload"]["kind"], "userMessage");
        assert_eq!(
            user["payload"]["data"],
            json!({"text": "Inspect the contract."})
        );
        assert!(!user.to_string().contains("/private/local-only.png"));

        let assistant = wire_host_event(&event(
            2,
            "assistant-item",
            json!({"id": "assistant-item", "type": "agentMessage", "text": "Contract is stable."}),
        ))
        .unwrap();
        assert_eq!(assistant["itemKind"], "assistantMessage");
        assert_eq!(assistant["payload"]["data"]["text"], "Contract is stable.");

        let file = wire_host_event(&event(
            3,
            "file-item",
            json!({
                "id": "file-item",
                "type": "fileChange",
                "status": "completed",
                "changes": [{"path": "lib/card.dart", "kind": "update", "diff": "+stable"}]
            }),
        ))
        .unwrap();
        assert_eq!(file["itemKind"], "fileChange");
        assert_eq!(file["payload"]["data"]["path"], "lib/card.dart");
        assert_eq!(file["payload"]["data"]["status"], "completed");

        let failed_image = wire_host_event(&event(
            4,
            "failed-image-item",
            json!({
                "id": "failed-image-item",
                "type": "imageGeneration",
                "status": "failed",
                "artifactPending": false,
                "artifactErrorCategory": "invalid_artifact_base64"
            }),
        ))
        .unwrap();
        assert_eq!(failed_image["itemKind"], "error");
        assert_eq!(
            failed_image["payload"]["data"]["errorCategory"],
            "invalid_artifact_base64"
        );

        let delta = wire_host_event(&HostEvent {
            protocol_version: "1.0".into(),
            event_id: "event-5".into(),
            sequence: 5,
            host_id: "host-1".into(),
            kind: "item.delta".into(),
            project_id: Some("project-1".into()),
            thread_id: Some("thread-1".into()),
            turn_id: Some("turn-1".into()),
            item_id: Some("assistant-item".into()),
            occurred_at: "1970-01-01T00:00:00.001Z".into(),
            payload: json!({
                "deltaKind": "item/agentMessage/delta",
                "delta": "streamed"
            }),
        })
        .unwrap();
        assert_eq!(delta["itemKind"], "assistantMessage");
        assert_eq!(delta["payload"]["data"], json!({"text": "streamed"}));
    }

    #[test]
    fn graceful_shutdown_heartbeat_serializes_canonical_offline_status() {
        let mut transport = MockTransport::default();
        transport.responses.push_back(b"{}".to_vec());
        let mut client = HttpControlPlane::with_credential(transport, credential());

        client.heartbeat(HostStatus::Offline).unwrap();

        let transport = client.into_transport();
        assert_eq!(transport.requests.len(), 1);
        assert_eq!(transport.requests[0].method, "POST");
        assert_eq!(transport.requests[0].path, "/v1/host/heartbeat");
        assert!(transport.requests[0].bearer.is_some());
        let body: Value = serde_json::from_slice(
            transport.requests[0]
                .body
                .as_deref()
                .expect("shutdown heartbeat body"),
        )
        .unwrap();
        assert_eq!(body["protocolVersion"], MELLON_PROTOCOL_VERSION);
        assert_eq!(body["data"]["status"], "offline");
    }
}
