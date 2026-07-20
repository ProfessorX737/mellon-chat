use crate::limits::{
    MAX_COMMAND_RECORDS, MAX_COMPLETED_ARTIFACT_RECORDS, MAX_CREDENTIAL_FILE_BYTES,
    MAX_OUTBOX_BYTES, MAX_OUTBOX_EVENTS, MAX_STATE_FILE_BYTES,
};
use crate::protocol::{CommandAck, HostCredential, HostEvent};
use crate::util::now_millis;
use crate::{AgentError, AgentResult};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum CommandStage {
    InFlight,
    Completed,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandRecord {
    pub stage: CommandStage,
    pub started_at_ms: u64,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub turn_id: Option<String>,
    #[serde(default)]
    pub ack: Option<CommandAck>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TurnMapping {
    pub codex_turn_id: String,
    pub status: String,
    #[serde(default)]
    pub staged_paths: Vec<PathBuf>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThreadMapping {
    pub project_id: String,
    pub codex_thread_id: String,
    pub cwd: PathBuf,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub active_turn_id: Option<String>,
    #[serde(default)]
    pub needs_resume: bool,
    #[serde(default)]
    pub turns: BTreeMap<String, TurnMapping>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingApproval {
    pub approval_id: String,
    pub action_digest: String,
    pub codex_request_id: Value,
    pub method: String,
    pub params: Value,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub item_id: String,
    pub expires_at_ms: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PendingArtifact {
    pub idempotency_key: String,
    pub project_id: String,
    pub thread_id: String,
    pub turn_id: String,
    pub item_id: String,
    pub media_type: String,
    pub file_name: String,
    pub kind: String,
    pub sha256: String,
    pub byte_size: u64,
    pub created_at_ms: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CompletedArtifact {
    pub artifact_id: String,
    pub announcement_event_id: String,
    pub completed_at_ms: u64,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PersistentState {
    pub version: u32,
    pub next_event_sequence: u64,
    #[serde(default)]
    pub threads: BTreeMap<String, ThreadMapping>,
    #[serde(default)]
    pub commands: BTreeMap<String, CommandRecord>,
    #[serde(default)]
    pub command_order: VecDeque<String>,
    #[serde(default)]
    pub pending_approvals: BTreeMap<String, PendingApproval>,
    #[serde(default)]
    pub outbox: VecDeque<HostEvent>,
    #[serde(default)]
    pub pending_artifacts: BTreeMap<String, PendingArtifact>,
    #[serde(default)]
    pub completed_artifacts: BTreeMap<String, CompletedArtifact>,
    #[serde(default)]
    pub completed_artifact_order: VecDeque<String>,
}

impl Default for PersistentState {
    fn default() -> Self {
        Self {
            version: 1,
            next_event_sequence: 1,
            threads: BTreeMap::new(),
            commands: BTreeMap::new(),
            command_order: VecDeque::new(),
            pending_approvals: BTreeMap::new(),
            outbox: VecDeque::new(),
            pending_artifacts: BTreeMap::new(),
            completed_artifacts: BTreeMap::new(),
            completed_artifact_order: VecDeque::new(),
        }
    }
}

impl PersistentState {
    pub fn start_command(
        &mut self,
        command_id: String,
        project_id: Option<String>,
        thread_id: Option<String>,
        turn_id: Option<String>,
    ) {
        if !self.commands.contains_key(&command_id) {
            self.command_order.push_back(command_id.clone());
        }
        self.commands.insert(
            command_id,
            CommandRecord {
                stage: CommandStage::InFlight,
                started_at_ms: now_millis(),
                project_id,
                thread_id,
                turn_id,
                ack: None,
            },
        );
        self.prune_commands();
    }

    pub fn complete_command(&mut self, command_id: &str, ack: CommandAck) {
        if let Some(record) = self.commands.get_mut(command_id) {
            record.stage = CommandStage::Completed;
            record.ack = Some(ack);
        }
    }

    pub fn cached_ack(&self, command_id: &str) -> Option<CommandAck> {
        self.commands.get(command_id).and_then(|record| {
            (record.stage == CommandStage::Completed)
                .then(|| record.ack.clone())
                .flatten()
        })
    }

    fn prune_commands(&mut self) {
        while self.commands.len() > MAX_COMMAND_RECORDS {
            let Some(oldest) = self.command_order.pop_front() else {
                break;
            };
            if self
                .commands
                .get(&oldest)
                .is_some_and(|record| record.stage == CommandStage::Completed)
            {
                self.commands.remove(&oldest);
            } else {
                self.command_order.push_back(oldest);
                break;
            }
        }
    }

    pub fn push_event(&mut self, event: HostEvent) -> AgentResult<()> {
        event.validate_size()?;
        if self.outbox.len() >= MAX_OUTBOX_EVENTS {
            return Err(AgentError::new(
                "outbox_full",
                format!("outbox contains {MAX_OUTBOX_EVENTS} pending events"),
            ));
        }
        let current_bytes: usize = self
            .outbox
            .iter()
            .map(|event| serde_json::to_vec(event).map_or(MAX_OUTBOX_BYTES, |bytes| bytes.len()))
            .sum();
        let event_bytes = serde_json::to_vec(&event)?.len();
        if current_bytes.saturating_add(event_bytes) > MAX_OUTBOX_BYTES {
            return Err(AgentError::new(
                "outbox_full",
                format!("outbox exceeds {MAX_OUTBOX_BYTES} bytes"),
            ));
        }
        self.outbox.push_back(event);
        Ok(())
    }

    pub fn record_completed_artifact(
        &mut self,
        idempotency_key: String,
        completed: CompletedArtifact,
    ) {
        if !self.completed_artifacts.contains_key(&idempotency_key) {
            self.completed_artifact_order
                .push_back(idempotency_key.clone());
        }
        self.completed_artifacts.insert(idempotency_key, completed);
        while self.completed_artifacts.len() > MAX_COMPLETED_ARTIFACT_RECORDS {
            let Some(oldest) = self.completed_artifact_order.pop_front() else {
                break;
            };
            self.completed_artifacts.remove(&oldest);
        }
    }
}

#[derive(Debug, Clone)]
pub struct StateStore {
    path: PathBuf,
}

impl StateStore {
    pub fn new(state_dir: impl AsRef<Path>) -> AgentResult<Self> {
        let state_dir = state_dir.as_ref();
        prepare_secure_dir(state_dir)?;
        Ok(Self {
            path: state_dir.join("host-state.json"),
        })
    }

    pub fn load(&self) -> AgentResult<PersistentState> {
        if !self.path.exists() {
            return Ok(PersistentState::default());
        }
        read_secure_json(&self.path, MAX_STATE_FILE_BYTES)
    }

    pub fn save(&self, state: &PersistentState) -> AgentResult<()> {
        write_secure_json(&self.path, state)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn pending_artifact_root(&self) -> AgentResult<PathBuf> {
        let parent = self
            .path
            .parent()
            .ok_or_else(|| AgentError::new("invalid_state_path", "state path has no parent"))?;
        let root = parent.join("pending-artifacts");
        prepare_secure_dir(&root)?;
        Ok(root)
    }
}

#[derive(Debug, Clone)]
pub struct CredentialStore {
    path: PathBuf,
}

impl CredentialStore {
    pub fn new(state_dir: impl AsRef<Path>) -> AgentResult<Self> {
        let state_dir = state_dir.as_ref();
        prepare_secure_dir(state_dir)?;
        Ok(Self {
            path: state_dir.join("host-credential.json"),
        })
    }

    pub fn load(&self) -> AgentResult<Option<HostCredential>> {
        if !self.path.exists() {
            return Ok(None);
        }
        read_secure_json(&self.path, MAX_CREDENTIAL_FILE_BYTES).map(Some)
    }

    /// Claims an empty credential slot. Existing enrollment is never silently replaced.
    pub fn claim(&self, credential: &HostCredential) -> AgentResult<()> {
        if self.path.exists() {
            return Err(AgentError::new(
                "already_enrolled",
                "host credential already exists",
            ));
        }
        write_secure_json(&self.path, credential)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

pub fn prepare_secure_dir(path: &Path) -> AgentResult<()> {
    if path.exists() {
        let metadata = fs::symlink_metadata(path)
            .map_err(|error| AgentError::io("state_dir_metadata_failed", error))?;
        if metadata.file_type().is_symlink() || !metadata.is_dir() {
            return Err(AgentError::new(
                "unsafe_state_dir",
                "state directory must be a real directory, not a symlink",
            ));
        }
    } else {
        fs::create_dir_all(path)
            .map_err(|error| AgentError::io("state_dir_create_failed", error))?;
    }
    set_dir_owner_only(path)?;
    Ok(())
}

fn read_secure_json<T: DeserializeOwned>(path: &Path, max_bytes: usize) -> AgentResult<T> {
    let metadata = fs::symlink_metadata(path)
        .map_err(|error| AgentError::io("state_metadata_failed", error))?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err(AgentError::new(
            "unsafe_state_file",
            "state file must be a regular file, not a symlink",
        ));
    }
    ensure_file_owner_only(path)?;
    if metadata.len() > max_bytes as u64 {
        return Err(AgentError::new(
            "state_file_too_large",
            format!("state file exceeds {max_bytes} bytes"),
        ));
    }
    let mut file = File::open(path).map_err(|error| AgentError::io("state_open_failed", error))?;
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.read_to_end(&mut bytes)
        .map_err(|error| AgentError::io("state_read_failed", error))?;
    serde_json::from_slice(&bytes).map_err(Into::into)
}

fn write_secure_json<T: Serialize>(path: &Path, value: &T) -> AgentResult<()> {
    let parent = path
        .parent()
        .ok_or_else(|| AgentError::new("invalid_state_path", "state path has no parent"))?;
    prepare_secure_dir(parent)?;
    if path.exists() {
        let metadata = fs::symlink_metadata(path)
            .map_err(|error| AgentError::io("state_metadata_failed", error))?;
        if metadata.file_type().is_symlink() || !metadata.is_file() {
            return Err(AgentError::new(
                "unsafe_state_file",
                "refusing to replace non-regular state file",
            ));
        }
    }

    let bytes = serde_json::to_vec(value)?;
    let temp_name = format!(
        ".{}.{}.{}.tmp",
        path.file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("state"),
        std::process::id(),
        TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
    );
    let temp_path = parent.join(temp_name);
    let result = (|| {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        set_open_options_owner_only(&mut options);
        let mut file = options
            .open(&temp_path)
            .map_err(|error| AgentError::io("state_temp_create_failed", error))?;
        file.write_all(&bytes)
            .map_err(|error| AgentError::io("state_write_failed", error))?;
        file.sync_all()
            .map_err(|error| AgentError::io("state_sync_failed", error))?;
        drop(file);
        fs::rename(&temp_path, path)
            .map_err(|error| AgentError::io("state_replace_failed", error))?;
        set_file_owner_only(path)?;
        File::open(parent)
            .and_then(|directory| directory.sync_all())
            .map_err(|error| AgentError::io("state_dir_sync_failed", error))?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp_path);
    }
    result
}

#[cfg(unix)]
fn set_open_options_owner_only(options: &mut OpenOptions) {
    use std::os::unix::fs::OpenOptionsExt;
    options.mode(0o600);
}

#[cfg(not(unix))]
fn set_open_options_owner_only(_options: &mut OpenOptions) {}

#[cfg(unix)]
fn set_dir_owner_only(path: &Path) -> AgentResult<()> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
        .map_err(|error| AgentError::io("state_dir_permissions_failed", error))
}

#[cfg(not(unix))]
fn set_dir_owner_only(_path: &Path) -> AgentResult<()> {
    Ok(())
}

#[cfg(unix)]
fn set_file_owner_only(path: &Path) -> AgentResult<()> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|error| AgentError::io("state_permissions_failed", error))
}

#[cfg(not(unix))]
fn set_file_owner_only(_path: &Path) -> AgentResult<()> {
    Ok(())
}

#[cfg(unix)]
fn ensure_file_owner_only(path: &Path) -> AgentResult<()> {
    use std::os::unix::fs::PermissionsExt;
    let mode = fs::metadata(path)
        .map_err(|error| AgentError::io("state_metadata_failed", error))?
        .permissions()
        .mode();
    if mode & 0o077 != 0 {
        return Err(AgentError::new(
            "unsafe_state_permissions",
            "state file is readable or writable by another user",
        ));
    }
    Ok(())
}

#[cfg(not(unix))]
fn ensure_file_owner_only(_path: &Path) -> AgentResult<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::SecretString;
    use std::fs;

    fn test_dir(label: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!(
            "mellon-host-store-{label}-{}-{}",
            std::process::id(),
            TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn credential_is_owner_only_and_cannot_be_reclaimed() {
        let directory = test_dir("credential");
        let store = CredentialStore::new(&directory).unwrap();
        let credential = HostCredential {
            host_id: "host-1".into(),
            host_token: SecretString::new("secret-value-0123456789").unwrap(),
            issued_at_ms: 7,
        };
        store.claim(&credential).unwrap();
        assert_eq!(store.load().unwrap().unwrap().host_id, "host-1");
        assert_eq!(
            store.claim(&credential).unwrap_err().category(),
            "already_enrolled"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(store.path()).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let _ = fs::remove_dir_all(directory);
    }

    #[test]
    fn mapping_state_never_contains_host_token() {
        let directory = test_dir("mapping");
        let store = StateStore::new(&directory).unwrap();
        store.save(&PersistentState::default()).unwrap();
        let text = fs::read_to_string(store.path()).unwrap();
        assert!(!text.contains("hostToken"));
        assert!(!text.contains("secret-value"));
        let _ = fs::remove_dir_all(directory);
    }
}
