use crate::app_server::AppServerSupervisor;
use crate::control_plane::{
    ArtifactPublisher, AttachmentFetcher, ControlPlane, validate_artifact_upload,
};
use crate::limits::{
    MAX_ARTIFACT_BYTES, MAX_CONTROL_REQUEST_BYTES, MAX_DELTA_BYTES, MAX_EVENT_PAYLOAD_BYTES,
    MAX_LOCAL_IMAGE_BYTES, MAX_LOCAL_IMAGES, MAX_PENDING_ARTIFACT_BYTES, MAX_PENDING_ARTIFACTS,
};
use crate::protocol::{
    ArtifactReceipt, ArtifactUpload, AttachmentManifest, CommandAck, HostCommand, HostEvent,
    HostStatus, StagedAttachment, approval_action_digest, normalize_terminal_status,
};
use crate::store::{
    CommandStage, CompletedArtifact, PendingApproval, PendingArtifact, PersistentState, StateStore,
    ThreadMapping, TurnMapping,
};
use crate::util::{
    canonical_json, is_safe_identifier, iso8601_millis, now_millis, read_bounded_to_end, sha256_hex,
};
use crate::{AgentError, AgentResult, MELLON_PROTOCOL_VERSION};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

const APPROVAL_TTL_MS: u64 = 5 * 60 * 1000;
const OUTBOX_SEND_BATCH: usize = 32;
const PENDING_ARTIFACT_MAGIC: &[u8] = b"MELLON_PENDING_ARTIFACT_V1\n";
const MAX_PENDING_ARTIFACT_METADATA_BYTES: usize = 16 * 1024;
static PENDING_ARTIFACT_TEMP_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub struct PathPolicy {
    workspace_refs: BTreeMap<String, PathBuf>,
    attachment_roots: Vec<PathBuf>,
}

impl PathPolicy {
    pub fn new(
        workspaces: impl IntoIterator<Item = (String, PathBuf)>,
        attachment_roots: impl IntoIterator<Item = PathBuf>,
    ) -> AgentResult<Self> {
        let mut workspace_refs = BTreeMap::new();
        for (reference, path) in workspaces {
            if !valid_workspace_ref(&reference) || workspace_refs.contains_key(&reference) {
                return Err(AgentError::new(
                    "invalid_workspace_ref",
                    "workspace reference is invalid or duplicated",
                ));
            }
            let canonical =
                fs::canonicalize(path).map_err(|error| AgentError::io("workspace_root", error))?;
            if !canonical.is_dir() {
                return Err(AgentError::new(
                    "workspace_root",
                    "mapped workspace must be a directory",
                ));
            }
            workspace_refs.insert(reference, canonical);
        }
        if workspace_refs.is_empty() {
            return Err(AgentError::new(
                "workspace_roots_required",
                "at least one opaque workspace mapping is required",
            ));
        }
        let attachment_roots = canonical_roots(attachment_roots, "attachment_root")?;
        if attachment_roots.is_empty() {
            return Err(AgentError::new(
                "attachment_root_required",
                "a dedicated owner-only attachment staging root is required",
            ));
        }
        Ok(Self {
            workspace_refs,
            attachment_roots,
        })
    }

    fn staging_root(&self) -> &Path {
        &self.attachment_roots[0]
    }

    pub fn resolve_workspace(&self, reference: &str) -> AgentResult<PathBuf> {
        if !valid_workspace_ref(reference) {
            return Err(AgentError::new(
                "invalid_workspace_ref",
                "workspace reference is path-like or invalid",
            ));
        }
        self.workspace_refs.get(reference).cloned().ok_or_else(|| {
            AgentError::new(
                "workspace_not_approved",
                "workspace reference is not configured on this host",
            )
        })
    }

    fn validate_artifact_path(&self, workspace: &Path, path: &Path) -> AgentResult<PathBuf> {
        if !path.is_absolute() {
            return Err(AgentError::new(
                "artifact_path_rejected",
                "generated artifact path must be absolute",
            ));
        }
        let canonical = fs::canonicalize(path)
            .map_err(|error| AgentError::io("artifact_path_invalid", error))?;
        if !canonical.starts_with(workspace) || !canonical.is_file() {
            return Err(AgentError::new(
                "artifact_path_rejected",
                "generated artifact is outside the bound workspace",
            ));
        }
        Ok(canonical)
    }
}

fn valid_workspace_ref(reference: &str) -> bool {
    reference.len() >= 8
        && is_safe_identifier(reference)
        && !reference.starts_with('.')
        && !reference.contains("..")
        && !reference.contains(['/', '\\'])
}

fn canonical_roots(
    roots: impl IntoIterator<Item = PathBuf>,
    category: &'static str,
) -> AgentResult<Vec<PathBuf>> {
    let mut unique = BTreeSet::new();
    for root in roots {
        let canonical = fs::canonicalize(&root).map_err(|error| AgentError::io(category, error))?;
        if !canonical.is_dir() {
            return Err(AgentError::new(
                category,
                "approved root must be a directory",
            ));
        }
        unique.insert(canonical);
    }
    Ok(unique.into_iter().collect())
}

pub struct HostBridge {
    host_id: String,
    app_server: AppServerSupervisor,
    state_store: StateStore,
    state: PersistentState,
    path_policy: PathPolicy,
}

impl HostBridge {
    pub fn load(
        host_id: impl Into<String>,
        app_server: AppServerSupervisor,
        state_store: StateStore,
        path_policy: PathPolicy,
    ) -> AgentResult<Self> {
        let host_id = host_id.into();
        if !is_safe_identifier(&host_id) {
            return Err(AgentError::new("invalid_host_id", "host id is invalid"));
        }
        let mut state = state_store.load()?;
        if state.version != 1 {
            return Err(AgentError::new(
                "unsupported_state_version",
                "host state version is not supported",
            ));
        }
        let pending_root = state_store.pending_artifact_root()?;
        if reconcile_pending_artifact_files(&pending_root, &host_id, &mut state)? {
            state_store.save(&state)?;
        }
        Ok(Self {
            host_id,
            app_server,
            state_store,
            state,
            path_policy,
        })
    }

    pub fn state(&self) -> &PersistentState {
        &self.state
    }

    pub fn app_server_generation(&self) -> u64 {
        self.app_server.generation()
    }

    /// Reconciles commands/turns left active by a previous host-agent process before accepting
    /// new effects. Ambiguous commands are failed rather than replayed.
    pub fn recover_after_agent_restart(&mut self) -> AgentResult<()> {
        let in_flight: Vec<_> = self
            .state
            .commands
            .iter()
            .filter(|(_, record)| record.stage == CommandStage::InFlight)
            .map(|(id, record)| {
                (
                    id.clone(),
                    record.project_id.clone(),
                    record.thread_id.clone(),
                    record.turn_id.clone(),
                )
            })
            .collect();
        for (command_id, _, _, _) in in_flight {
            let error = AgentError::new(
                "ambiguous_after_restart",
                "command outcome was ambiguous after host restart",
            );
            self.state
                .complete_command(&command_id, CommandAck::failure(&command_id, &error, false));
        }
        self.reconcile_active("host_agent_restarted")?;
        for mapping in self.state.threads.values_mut() {
            mapping.needs_resume = true;
        }
        self.state_store.save(&self.state)?;
        self.resume_all_threads()
    }

    pub fn process_command(&mut self, command: HostCommand) -> CommandAck {
        self.process_command_with_services(command, &mut RejectingHostServices)
    }

    pub fn process_command_with_fetcher(
        &mut self,
        command: HostCommand,
        fetcher: &mut impl AttachmentFetcher,
    ) -> CommandAck {
        let mut services = FetchOnlyServices { fetcher };
        self.process_command_with_services(command, &mut services)
    }

    pub fn process_command_with_services<T>(
        &mut self,
        command: HostCommand,
        services: &mut T,
    ) -> CommandAck
    where
        T: AttachmentFetcher + ArtifactPublisher,
    {
        if let Err(error) = command.validate() {
            return CommandAck::failure(command.command_id, &error, true);
        }
        if command.host_id.as_deref() != Some(self.host_id.as_str()) {
            let error = AgentError::new(
                "host_binding_mismatch",
                "command is not bound to this enrolled host",
            );
            return CommandAck::failure(command.command_id, &error, true);
        }
        if let Some(ack) = self.state.cached_ack(&command.command_id) {
            return ack;
        }
        if self
            .state
            .commands
            .get(&command.command_id)
            .is_some_and(|record| record.stage == CommandStage::InFlight)
        {
            let error = AgentError::new(
                "ambiguous_command",
                "in-flight command will not be replayed",
            );
            let ack = CommandAck::failure(&command.command_id, &error, false);
            self.state
                .complete_command(&command.command_id, ack.clone());
            let _ = self.state_store.save(&self.state);
            return ack;
        }

        self.state.start_command(
            command.command_id.clone(),
            command.project_id.clone(),
            command.thread_id.clone(),
            command.turn_id.clone(),
        );
        if let Err(error) = self.state_store.save(&self.state) {
            return CommandAck::failure(command.command_id, &error, false);
        }

        let execution = self.execute_command(&command, services);
        let ack = match execution {
            Ok(result) => CommandAck::success(&command.command_id, result),
            Err(error) => CommandAck::failure(
                &command.command_id,
                &error,
                is_rejected_category(error.category()),
            ),
        };
        self.state
            .complete_command(&command.command_id, ack.clone());
        let _ = self.state_store.save(&self.state);
        ack
    }

    pub fn drain_app_server(&mut self) -> AgentResult<usize> {
        self.drain_app_server_with_publisher(&mut RejectingArtifactPublisher)
    }

    pub fn drain_app_server_with_publisher(
        &mut self,
        publisher: &mut impl ArtifactPublisher,
    ) -> AgentResult<usize> {
        match self.app_server.drain() {
            Ok(frames) => {
                let count = frames.len();
                self.handle_frames_with_publisher(frames, publisher)?;
                Ok(count)
            }
            Err(error) => {
                self.handle_app_server_loss(error.category())?;
                Err(error)
            }
        }
    }

    pub fn enqueue_heartbeat(&mut self, status: HostStatus) -> AgentResult<()> {
        let active_turns = self
            .state
            .threads
            .values()
            .filter(|thread| thread.active_turn_id.is_some())
            .count();
        self.enqueue_event(
            "host.heartbeat",
            None,
            None,
            None,
            None,
            json!({
                "status": status,
                "activeTurns": active_turns,
                "appServerGeneration": self.app_server.generation(),
                "codexVersion": crate::PINNED_CODEX_VERSION,
            }),
        )
    }

    pub fn expire_approvals(&mut self) -> AgentResult<usize> {
        let now = now_millis();
        let expired: Vec<_> = self
            .state
            .pending_approvals
            .values()
            .filter(|approval| approval.expires_at_ms <= now)
            .cloned()
            .collect();
        for pending in &expired {
            self.app_server.respond(
                pending.codex_request_id.clone(),
                codex_approval_response(pending, "decline")?,
            )?;
            self.state.pending_approvals.remove(&pending.approval_id);
            self.enqueue_event(
                "approval.invalidated",
                Some(pending.project_id.clone()),
                Some(pending.thread_id.clone()),
                Some(pending.turn_id.clone()),
                Some(pending.item_id.clone()),
                json!({
                    "hostApprovalId": pending.approval_id,
                    "hostActionDigest": pending.action_digest,
                    "status": "declined",
                    "reason": "expired"
                }),
            )?;
        }
        self.state_store.save(&self.state)?;
        Ok(expired.len())
    }

    pub fn flush_outbox(&mut self, control_plane: &mut impl ControlPlane) -> AgentResult<usize> {
        let mut batch = Vec::new();
        let mut estimated_bytes = 0_usize;
        for event in self.state.outbox.iter().take(OUTBOX_SEND_BATCH) {
            let event_bytes = serde_json::to_vec(event)?.len();
            if !batch.is_empty()
                && estimated_bytes.saturating_add(event_bytes) > MAX_CONTROL_REQUEST_BYTES / 2
            {
                break;
            }
            estimated_bytes = estimated_bytes.saturating_add(event_bytes);
            batch.push(event.clone());
        }
        if batch.is_empty() {
            return Ok(0);
        }
        control_plane.send_events(&batch)?;
        for _ in 0..batch.len() {
            self.state.outbox.pop_front();
        }
        self.state_store.save(&self.state)?;
        Ok(batch.len())
    }

    fn execute_command<T>(&mut self, command: &HostCommand, services: &mut T) -> AgentResult<Value>
    where
        T: AttachmentFetcher + ArtifactPublisher,
    {
        if matches!(
            command.kind.as_str(),
            "turn.start" | "turn_start" | "startTurn"
        ) && self.artifact_queue_at_capacity()
        {
            return Err(AgentError::new(
                "artifact_backlog_full",
                "new turns are paused until the durable artifact backlog drains",
            ));
        }
        match command.kind.as_str() {
            "thread.start" | "thread_start" | "startThread" => self.start_thread(command),
            "turn.start" | "turn_start" | "startTurn" => self.start_turn(command, services),
            "turn.steer" | "turn_steer" | "steerTurn" => self.steer_turn(command, services),
            "turn.interrupt" | "turn_interrupt" | "interruptTurn" => self.interrupt_turn(command),
            "approval.respond" | "approval_response" | "respondApproval" => {
                self.respond_to_approval(command)
            }
            "resolveApproval" => self.respond_to_approval(command),
            "reconcileThread" | "thread.reconcile" => self.reconcile_thread(command),
            "deleteThread" | "thread.delete" => self.delete_thread(command),
            kind if is_generic_remote_capability(kind, &command.payload) => Err(AgentError::new(
                "forbidden_remote_capability",
                "generic shell, filesystem, or JSON-RPC commands are not exposed remotely",
            )),
            _ => Err(AgentError::new(
                "unsupported_host_command",
                "host command kind is not supported",
            )),
        }
    }

    fn artifact_queue_at_capacity(&self) -> bool {
        self.state.pending_artifacts.len() >= MAX_PENDING_ARTIFACTS
            || self
                .state
                .pending_artifacts
                .values()
                .map(|artifact| artifact.byte_size)
                .fold(0_u64, u64::saturating_add)
                >= MAX_PENDING_ARTIFACT_BYTES.saturating_sub(MAX_ARTIFACT_BYTES)
    }

    fn start_thread(&mut self, command: &HostCommand) -> AgentResult<Value> {
        let project_id = command.required_project_id()?.to_owned();
        let thread_id = command.required_thread_id()?.to_owned();
        if let Some(existing) = self.state.threads.get(&thread_id) {
            if existing.project_id != project_id {
                return Err(AgentError::new(
                    "thread_project_mismatch",
                    "thread is already bound to a different project",
                ));
            }
            let codex_thread_id = existing.codex_thread_id.clone();
            self.resume_thread(&thread_id)?;
            return Ok(json!({"codexThreadId": codex_thread_id, "resumed": true}));
        }
        let workspace_ref = command
            .payload
            .get("workspaceRef")
            .or_else(|| command.payload.pointer("/workspace/reference"))
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_workspace_ref", "workspaceRef is required"))?;
        let cwd = self.path_policy.resolve_workspace(workspace_ref)?;
        let model = command
            .payload
            .get("model")
            .and_then(Value::as_str)
            .map(validate_model)
            .transpose()?
            .map(str::to_owned);
        let exchange = self.app_server.request(
            "thread/start",
            json!({
                "cwd": cwd,
                "model": model,
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
                "sandbox": "workspace-write",
                "ephemeral": false
            }),
        )?;
        let codex_thread_id = exchange
            .result
            .pointer("/thread/id")
            .and_then(Value::as_str)
            .filter(|id| is_safe_identifier(id))
            .ok_or_else(|| AgentError::new("invalid_app_server_response", "thread id is missing"))?
            .to_owned();
        if self
            .state
            .threads
            .values()
            .any(|mapping| mapping.codex_thread_id == codex_thread_id)
        {
            return Err(AgentError::new(
                "codex_thread_collision",
                "app-server reused a Codex thread id",
            ));
        }
        self.state.threads.insert(
            thread_id.clone(),
            ThreadMapping {
                project_id: project_id.clone(),
                codex_thread_id: codex_thread_id.clone(),
                cwd,
                model,
                active_turn_id: None,
                needs_resume: false,
                turns: Default::default(),
            },
        );
        self.state_store.save(&self.state)?;
        self.handle_frames(exchange.side_frames)?;
        self.enqueue_event(
            "thread.ready",
            Some(project_id),
            Some(thread_id),
            None,
            None,
            json!({"codexThreadId": codex_thread_id, "resumed": false}),
        )?;
        Ok(json!({"codexThreadId": codex_thread_id, "resumed": false}))
    }

    fn delete_thread(&mut self, command: &HostCommand) -> AgentResult<Value> {
        let thread_id = command.required_thread_id()?.to_owned();
        let mapped_codex_id = self
            .state
            .threads
            .get(&thread_id)
            .map(|mapping| mapping.codex_thread_id.clone());
        let codex_thread_id = mapped_codex_id.or_else(|| {
            command
                .payload
                .get("codexThreadId")
                .and_then(Value::as_str)
                .filter(|id| is_safe_identifier(id))
                .map(str::to_owned)
        });
        if let Some(codex_thread_id) = codex_thread_id.as_deref() {
            self.app_server
                .request("thread/delete", json!({"threadId": codex_thread_id}))?;
        }
        self.state.threads.remove(&thread_id);
        self.state
            .pending_approvals
            .retain(|_, approval| approval.thread_id != thread_id);
        self.state
            .pending_artifacts
            .retain(|_, artifact| artifact.thread_id != thread_id);
        self.state
            .outbox
            .retain(|event| event.thread_id.as_deref() != Some(thread_id.as_str()));
        self.state_store.save(&self.state)?;
        Ok(json!({"deleted": true}))
    }

    fn start_turn<T>(&mut self, command: &HostCommand, services: &mut T) -> AgentResult<Value>
    where
        T: AttachmentFetcher + ArtifactPublisher,
    {
        let project_id = command.required_project_id()?.to_owned();
        let thread_id = command.required_thread_id()?.to_owned();
        let turn_id = command.required_turn_id()?.to_owned();
        let text = command.text()?.to_owned();
        if !self.state.threads.contains_key(&thread_id) {
            self.start_thread(command)?;
        }
        let mapping = self
            .state
            .threads
            .get(&thread_id)
            .ok_or_else(|| AgentError::new("thread_not_found", "thread is not mapped"))?;
        if mapping.project_id != project_id {
            return Err(AgentError::new(
                "thread_project_mismatch",
                "thread is not part of the supplied project",
            ));
        }
        if mapping.active_turn_id.is_some() {
            return Err(AgentError::new(
                "turn_already_active",
                "thread already has an active turn",
            ));
        }
        if mapping.turns.contains_key(&turn_id) {
            return Err(AgentError::new(
                "turn_already_exists",
                "turn id is already mapped",
            ));
        }
        let codex_thread_id = mapping.codex_thread_id.clone();
        let cwd = mapping.cwd.clone();
        let (input, staged_paths) = self.build_input(&command.payload, &text, &cwd, services)?;
        let exchange = self.app_server.request(
            "turn/start",
            json!({
                "threadId": codex_thread_id,
                "clientUserMessageId": command.command_id,
                "input": input
            }),
        );
        let exchange = match exchange {
            Ok(exchange) => exchange,
            Err(error) => {
                cleanup_paths(&staged_paths, self.path_policy.staging_root());
                return Err(error);
            }
        };
        let codex_turn_id = match exchange
            .result
            .pointer("/turn/id")
            .and_then(Value::as_str)
            .filter(|id| is_safe_identifier(id))
        {
            Some(id) => id.to_owned(),
            None => {
                cleanup_paths(&staged_paths, self.path_policy.staging_root());
                return Err(AgentError::new(
                    "invalid_app_server_response",
                    "turn id is missing",
                ));
            }
        };
        let mapping = self.state.threads.get_mut(&thread_id).ok_or_else(|| {
            AgentError::new("thread_not_found", "thread disappeared during turn start")
        })?;
        mapping.active_turn_id = Some(turn_id.clone());
        mapping.turns.insert(
            turn_id.clone(),
            TurnMapping {
                codex_turn_id: codex_turn_id.clone(),
                status: "inProgress".into(),
                staged_paths,
            },
        );
        self.state_store.save(&self.state)?;
        self.handle_frames_with_publisher(exchange.side_frames, services)?;
        Ok(json!({"codexTurnId": codex_turn_id, "status": "inProgress"}))
    }

    fn steer_turn<T>(&mut self, command: &HostCommand, services: &mut T) -> AgentResult<Value>
    where
        T: AttachmentFetcher + ArtifactPublisher,
    {
        let project_id = command.required_project_id()?;
        let thread_id = command.required_thread_id()?;
        let turn_id = command.required_turn_id()?;
        let text = command.text()?.to_owned();
        let mapping = self
            .state
            .threads
            .get(thread_id)
            .ok_or_else(|| AgentError::new("thread_not_found", "thread is not mapped"))?;
        if mapping.project_id != project_id || mapping.active_turn_id.as_deref() != Some(turn_id) {
            return Err(AgentError::new(
                "active_turn_mismatch",
                "steer target is not the active turn",
            ));
        }
        let codex_turn_id = mapping
            .turns
            .get(turn_id)
            .map(|turn| turn.codex_turn_id.clone())
            .ok_or_else(|| AgentError::new("turn_not_found", "turn is not mapped"))?;
        let codex_thread_id = mapping.codex_thread_id.clone();
        let cwd = mapping.cwd.clone();
        let (input, staged_paths) = self.build_input(&command.payload, &text, &cwd, services)?;
        let exchange = self.app_server.request(
            "turn/steer",
            json!({
                "threadId": codex_thread_id,
                "expectedTurnId": codex_turn_id,
                "clientUserMessageId": command.command_id,
                "input": input
            }),
        );
        let exchange = match exchange {
            Ok(exchange) => exchange,
            Err(error) => {
                cleanup_paths(&staged_paths, self.path_policy.staging_root());
                return Err(error);
            }
        };
        if let Some(turn) = self
            .state
            .threads
            .get_mut(thread_id)
            .and_then(|mapping| mapping.turns.get_mut(turn_id))
        {
            turn.staged_paths.extend(staged_paths);
        }
        self.state_store.save(&self.state)?;
        self.handle_frames_with_publisher(exchange.side_frames, services)?;
        Ok(json!({"codexTurnId": codex_turn_id, "steered": true}))
    }

    fn interrupt_turn(&mut self, command: &HostCommand) -> AgentResult<Value> {
        let project_id = command.required_project_id()?;
        let thread_id = command.required_thread_id()?;
        let turn_id = command.required_turn_id()?;
        let mapping = self
            .state
            .threads
            .get(thread_id)
            .ok_or_else(|| AgentError::new("thread_not_found", "thread is not mapped"))?;
        if mapping.project_id != project_id || mapping.active_turn_id.as_deref() != Some(turn_id) {
            return Err(AgentError::new(
                "active_turn_mismatch",
                "interrupt target is not the active turn",
            ));
        }
        let codex_turn_id = mapping
            .turns
            .get(turn_id)
            .map(|turn| turn.codex_turn_id.clone())
            .ok_or_else(|| AgentError::new("turn_not_found", "turn is not mapped"))?;
        let codex_thread_id = mapping.codex_thread_id.clone();
        let exchange = self.app_server.request(
            "turn/interrupt",
            json!({"threadId": codex_thread_id, "turnId": codex_turn_id}),
        )?;
        self.handle_frames(exchange.side_frames)?;
        Ok(json!({"codexTurnId": codex_turn_id, "interruptRequested": true}))
    }

    fn respond_to_approval(&mut self, command: &HostCommand) -> AgentResult<Value> {
        let approval_id = command
            .payload
            .get("hostApprovalId")
            .or_else(|| command.payload.get("approvalId"))
            .and_then(Value::as_str)
            .filter(|id| is_safe_identifier(id))
            .ok_or_else(|| AgentError::new("invalid_approval", "approval id is required"))?;
        let digest = command
            .payload
            .get("hostActionDigest")
            .or_else(|| command.payload.get("actionDigest"))
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_approval", "action digest is required"))?;
        let decision = command
            .payload
            .get("decision")
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_approval", "approval decision is required"))?;
        let decision = match decision {
            "reject" => "decline",
            decision => decision,
        };
        if !matches!(decision, "accept" | "decline") {
            return Err(AgentError::new(
                "invalid_approval_decision",
                "approval decision is not supported",
            ));
        }
        let pending = self
            .state
            .pending_approvals
            .get(approval_id)
            .cloned()
            .ok_or_else(|| AgentError::new("stale_approval", "approval is no longer pending"))?;
        if pending.expires_at_ms <= now_millis() {
            self.app_server.respond(
                pending.codex_request_id.clone(),
                codex_approval_response(&pending, "decline")?,
            )?;
            self.state.pending_approvals.remove(approval_id);
            self.state_store.save(&self.state)?;
            self.enqueue_event(
                "approval.invalidated",
                Some(pending.project_id),
                Some(pending.thread_id),
                Some(pending.turn_id),
                Some(pending.item_id),
                json!({
                    "hostApprovalId": approval_id,
                    "hostActionDigest": pending.action_digest,
                    "status": "declined",
                    "reason": "expired"
                }),
            )?;
            return Err(AgentError::new("expired_approval", "approval has expired"));
        }
        if command.required_project_id()? != pending.project_id
            || command.required_thread_id()? != pending.thread_id
            || command.required_turn_id()? != pending.turn_id
            || !constant_time_eq(digest.as_bytes(), pending.action_digest.as_bytes())
        {
            return Err(AgentError::new(
                "forged_approval",
                "approval context or digest does not match",
            ));
        }
        let control_approval_id = command
            .payload
            .get("approvalId")
            .and_then(Value::as_str)
            .filter(|id| is_safe_identifier(id))
            .ok_or_else(|| {
                AgentError::new("invalid_approval", "control-plane approval id is required")
            })?;
        let control_digest = command
            .payload
            .get("actionDigest")
            .or_else(|| command.payload.get("digest"))
            .and_then(Value::as_str)
            .filter(|digest| {
                digest.len() == 64
                    && digest
                        .bytes()
                        .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
            })
            .ok_or_else(|| {
                AgentError::new(
                    "invalid_approval",
                    "control-plane approval digest is required",
                )
            })?;
        let response = codex_approval_response(&pending, decision)?;
        self.app_server
            .respond(pending.codex_request_id.clone(), response)?;
        self.state.pending_approvals.remove(approval_id);
        self.state_store.save(&self.state)?;
        self.enqueue_event(
            "approval.resolved",
            Some(pending.project_id),
            Some(pending.thread_id),
            Some(pending.turn_id),
            Some(pending.item_id),
            json!({
                "approvalId": control_approval_id,
                "actionDigest": control_digest,
                "hostApprovalId": approval_id,
                "hostActionDigest": pending.action_digest,
                "status": if decision == "accept" { "accepted" } else { "declined" },
                "decision": decision
            }),
        )?;
        Ok(json!({
            "approvalId": control_approval_id,
            "hostApprovalId": approval_id,
            "decision": decision
        }))
    }

    fn reconcile_thread(&mut self, command: &HostCommand) -> AgentResult<Value> {
        let thread_id = command.required_thread_id()?.to_owned();
        if self.state.threads.contains_key(&thread_id) {
            self.resume_thread(&thread_id)?;
            let codex_thread_id = self.state.threads[&thread_id].codex_thread_id.clone();
            Ok(json!({"codexThreadId": codex_thread_id, "resumed": true}))
        } else {
            self.start_thread(command)
        }
    }

    fn build_input(
        &self,
        payload: &Value,
        text: &str,
        _workspace: &Path,
        fetcher: &mut impl AttachmentFetcher,
    ) -> AgentResult<(Vec<Value>, Vec<PathBuf>)> {
        let mut input = vec![json!({"type": "text", "text": text, "text_elements": []})];
        if payload.get("localImages").is_some()
            || payload.get("images").is_some()
            || payload.get("path").is_some()
        {
            return Err(AgentError::new(
                "remote_path_rejected",
                "remote commands cannot nominate host-local attachment paths",
            ));
        }
        let attachments = payload
            .get("attachments")
            .map(|attachments| {
                attachments.as_array().ok_or_else(|| {
                    AgentError::new("invalid_attachment", "attachments must be an array")
                })
            })
            .transpose()?
            .map_or(&[][..], Vec::as_slice);
        if attachments.len() > 10 {
            return Err(AgentError::new(
                "too_many_attachments",
                "turn exceeds 10 attachments",
            ));
        }
        let mut staged_paths = Vec::new();
        let mut image_count = 0;
        for attachment in attachments {
            let manifest: AttachmentManifest = serde_json::from_value(attachment.clone())?;
            manifest.validate()?;
            if manifest.is_image() {
                image_count += 1;
                if image_count > MAX_LOCAL_IMAGES || manifest.size > MAX_LOCAL_IMAGE_BYTES {
                    cleanup_paths(&staged_paths, self.path_policy.staging_root());
                    return Err(AgentError::new(
                        "too_many_local_images",
                        "image count or image byte limit exceeded",
                    ));
                }
            }
            let staged = match fetcher.fetch_attachment(&manifest, self.path_policy.staging_root())
            {
                Ok(staged) => staged,
                Err(error) => {
                    cleanup_paths(&staged_paths, self.path_policy.staging_root());
                    return Err(error);
                }
            };
            append_staged_input(&mut input, &staged);
            staged_paths.push(staged.path);
        }
        Ok((input, staged_paths))
    }

    fn handle_frames(&mut self, frames: Vec<Value>) -> AgentResult<()> {
        self.handle_frames_with_publisher(frames, &mut RejectingArtifactPublisher)
    }

    fn handle_frames_with_publisher(
        &mut self,
        frames: Vec<Value>,
        publisher: &mut impl ArtifactPublisher,
    ) -> AgentResult<()> {
        for frame in frames {
            self.handle_frame(frame, publisher)?;
        }
        Ok(())
    }

    fn handle_frame(
        &mut self,
        frame: Value,
        publisher: &mut impl ArtifactPublisher,
    ) -> AgentResult<()> {
        let Some(method) = frame.get("method").and_then(Value::as_str) else {
            return Ok(());
        };
        if let Some(request_id) = frame.get("id").cloned() {
            return self.handle_server_request(method, request_id, frame.get("params"));
        }
        self.handle_notification(method, frame.get("params"), publisher)
    }

    fn handle_server_request(
        &mut self,
        method: &str,
        request_id: Value,
        params: Option<&Value>,
    ) -> AgentResult<()> {
        let params = params.cloned().unwrap_or_else(|| json!({}));
        if !matches!(
            method,
            "item/commandExecution/requestApproval"
                | "item/fileChange/requestApproval"
                | "item/permissions/requestApproval"
                | "execCommandApproval"
                | "applyPatchApproval"
        ) {
            self.app_server
                .respond_error(request_id, -32601, "unsupported_server_request")?;
            crate::logging::log(
                crate::logging::Level::Warn,
                "app_server_request_rejected",
                crate::logging::LogContext {
                    error_category: Some("unsupported_server_request"),
                    ..Default::default()
                },
            );
            return Ok(());
        }
        let codex_thread_id = params
            .get("threadId")
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_approval", "Codex thread id is missing"))?;
        let codex_turn_id = params
            .get("turnId")
            .and_then(Value::as_str)
            .ok_or_else(|| AgentError::new("invalid_approval", "Codex turn id is missing"))?;
        let item_id = params
            .get("itemId")
            .and_then(Value::as_str)
            .filter(|id| is_safe_identifier(id))
            .ok_or_else(|| AgentError::new("invalid_approval", "item id is missing"))?
            .to_owned();
        let (thread_id, mapping) = self
            .state
            .threads
            .iter()
            .find(|(_, mapping)| mapping.codex_thread_id == codex_thread_id)
            .ok_or_else(|| AgentError::new("unknown_codex_thread", "approval thread is unknown"))?;
        let (turn_id, _) = mapping
            .turns
            .iter()
            .find(|(_, turn)| turn.codex_turn_id == codex_turn_id)
            .ok_or_else(|| AgentError::new("unknown_codex_turn", "approval turn is unknown"))?;
        let thread_id = thread_id.clone();
        let turn_id = turn_id.clone();
        let project_id = mapping.project_id.clone();
        let action_digest = approval_action_digest(
            &project_id,
            &thread_id,
            &turn_id,
            &item_id,
            method,
            &request_id,
            &params,
        )?;
        let request_id_digest = sha256_hex(canonical_json(&request_id)?);
        let approval_id = format!(
            "approval-{}-{}",
            &action_digest[..16],
            &request_id_digest[..8]
        );
        let expires_at_ms = now_millis().saturating_add(APPROVAL_TTL_MS);
        let expires_at = iso8601_millis(expires_at_ms);
        self.state.pending_approvals.insert(
            approval_id.clone(),
            PendingApproval {
                approval_id: approval_id.clone(),
                action_digest: action_digest.clone(),
                codex_request_id: request_id,
                method: method.to_owned(),
                params: params.clone(),
                project_id: project_id.clone(),
                thread_id: thread_id.clone(),
                turn_id: turn_id.clone(),
                item_id: item_id.clone(),
                expires_at_ms,
            },
        );
        self.state_store.save(&self.state)?;
        self.enqueue_event(
            "approval.required",
            Some(project_id),
            Some(thread_id),
            Some(turn_id),
            Some(item_id),
            bounded_payload(json!({
                "approvalId": approval_id,
                "actionDigest": action_digest,
                "hostApprovalId": approval_id,
                "hostActionDigest": action_digest,
                "method": method,
                "expiresAt": expires_at,
                "action": {
                    "kind": approval_action_kind(method),
                    "hostApprovalId": approval_id,
                    "hostActionDigest": action_digest,
                    "codexMethod": method,
                    "request": params
                }
            }))?,
        )
    }

    fn handle_notification(
        &mut self,
        method: &str,
        params: Option<&Value>,
        _publisher: &mut impl ArtifactPublisher,
    ) -> AgentResult<()> {
        let params = params.cloned().unwrap_or_else(|| json!({}));
        let codex_thread_id = params
            .get("threadId")
            .and_then(Value::as_str)
            .or_else(|| params.pointer("/thread/id").and_then(Value::as_str));
        let Some((thread_id, project_id)) = codex_thread_id.and_then(|codex_id| {
            self.state
                .threads
                .iter()
                .find(|(_, mapping)| mapping.codex_thread_id == codex_id)
                .map(|(thread_id, mapping)| (thread_id.clone(), mapping.project_id.clone()))
        }) else {
            return Ok(());
        };
        let codex_turn_id = params
            .get("turnId")
            .and_then(Value::as_str)
            .or_else(|| params.pointer("/turn/id").and_then(Value::as_str));
        let turn_id = codex_turn_id.and_then(|codex_id| {
            self.state.threads.get(&thread_id).and_then(|mapping| {
                mapping
                    .turns
                    .iter()
                    .find(|(_, turn)| turn.codex_turn_id == codex_id)
                    .map(|(turn_id, _)| turn_id.clone())
            })
        });
        let item_id = params
            .get("itemId")
            .and_then(Value::as_str)
            .or_else(|| params.pointer("/item/id").and_then(Value::as_str))
            .filter(|id| is_safe_identifier(id))
            .map(str::to_owned);

        match method {
            "turn/started" => self.enqueue_event(
                "turn.started",
                Some(project_id),
                Some(thread_id),
                turn_id,
                None,
                json!({"codexTurnId": codex_turn_id}),
            ),
            "item/started" => self.enqueue_event(
                "item.started",
                Some(project_id),
                Some(thread_id),
                turn_id,
                item_id,
                bounded_payload(json!({"item": params.get("item")}))?,
            ),
            "item/completed" => {
                let item = params.get("item").cloned().unwrap_or_else(|| json!({}));
                let public_item = sanitize_item_for_event(&item);
                self.enqueue_event(
                    "item.completed",
                    Some(project_id.clone()),
                    Some(thread_id.clone()),
                    turn_id.clone(),
                    item_id.clone(),
                    bounded_payload(json!({"item": public_item}))?,
                )?;
                if item.get("type").and_then(Value::as_str) == Some("imageGeneration") {
                    let turn_id = turn_id.ok_or_else(|| {
                        AgentError::new("artifact_binding_missing", "artifact turn is not mapped")
                    })?;
                    let item_id = item_id.ok_or_else(|| {
                        AgentError::new("artifact_binding_missing", "artifact item id is missing")
                    })?;
                    match self.stage_image_artifact(
                        &project_id,
                        &thread_id,
                        &turn_id,
                        &item_id,
                        &item,
                    ) {
                        Ok(()) => self.mark_image_artifact_pending(
                            &project_id,
                            &thread_id,
                            &turn_id,
                            &item_id,
                        )?,
                        Err(error) if is_terminal_artifact_staging_error(error.category()) => {
                            self.mark_image_artifact_failed(
                                &project_id,
                                &thread_id,
                                &turn_id,
                                &item_id,
                                error.category(),
                            )?;
                        }
                        Err(error) => return Err(error),
                    }
                }
                Ok(())
            }
            "item/agentMessage/delta"
            | "item/reasoning/summaryTextDelta"
            | "item/reasoning/textDelta"
            | "item/plan/delta"
            | "item/commandExecution/outputDelta"
            | "item/fileChange/outputDelta" => {
                let delta = params
                    .get("delta")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                let chunks = utf8_chunks(delta, MAX_DELTA_BYTES);
                let chunk_count = chunks.len();
                for (chunk_index, chunk) in chunks.into_iter().enumerate() {
                    self.enqueue_event(
                        "item.delta",
                        Some(project_id.clone()),
                        Some(thread_id.clone()),
                        turn_id.clone(),
                        item_id.clone(),
                        json!({
                            "deltaKind": method,
                            "delta": chunk,
                            "chunkIndex": chunk_index,
                            "chunkCount": chunk_count
                        }),
                    )?;
                }
                Ok(())
            }
            "turn/diff/updated" | "turn/plan/updated" => self.enqueue_event(
                if method == "turn/diff/updated" {
                    "turn.diff.updated"
                } else {
                    "turn.plan.updated"
                },
                Some(project_id),
                Some(thread_id),
                turn_id,
                None,
                bounded_payload(params)?,
            ),
            "error" => self.enqueue_event(
                "turn.error",
                Some(project_id),
                Some(thread_id),
                turn_id,
                item_id,
                json!({
                    "errorCategory": extract_error_category(params.get("error")),
                    "willRetry": params.get("willRetry").and_then(Value::as_bool).unwrap_or(false)
                }),
            ),
            "turn/completed" => {
                let status = params
                    .pointer("/turn/status")
                    .and_then(Value::as_str)
                    .ok_or_else(|| {
                        AgentError::new("invalid_terminal_status", "turn status is missing")
                    })?;
                let status = normalize_terminal_status(status)?.to_owned();
                let turn_id = turn_id.ok_or_else(|| {
                    AgentError::new("unknown_codex_turn", "terminal turn is not mapped")
                })?;
                if let Some(mapping) = self.state.threads.get_mut(&thread_id) {
                    mapping.active_turn_id = mapping
                        .active_turn_id
                        .take()
                        .filter(|active| active != &turn_id);
                    if let Some(turn) = mapping.turns.get_mut(&turn_id) {
                        turn.status = status.clone();
                        let staged_paths = std::mem::take(&mut turn.staged_paths);
                        cleanup_paths(&staged_paths, self.path_policy.staging_root());
                    }
                }
                self.invalidate_approvals_for_turn(&thread_id, &turn_id, "turn_terminal")?;
                self.state_store.save(&self.state)?;
                self.enqueue_event(
                    "turn.terminal",
                    Some(project_id),
                    Some(thread_id),
                    Some(turn_id),
                    None,
                    json!({
                        "status": status,
                        "errorCategory": extract_error_category(params.pointer("/turn/error")),
                        "codexTurnId": codex_turn_id
                    }),
                )
            }
            _ => Ok(()),
        }
    }

    fn stage_image_artifact(
        &mut self,
        project_id: &str,
        thread_id: &str,
        turn_id: &str,
        item_id: &str,
        item: &Value,
    ) -> AgentResult<()> {
        let mapping = self.state.threads.get(thread_id).ok_or_else(|| {
            AgentError::new("artifact_binding_missing", "artifact thread is not mapped")
        })?;
        if mapping.project_id != project_id
            || !mapping.turns.contains_key(turn_id)
            || !is_safe_identifier(item_id)
        {
            return Err(AgentError::new(
                "artifact_binding_mismatch",
                "artifact does not belong to the mapped turn",
            ));
        }
        let (bytes, media_type, file_name) =
            if let Some(saved_path) = item.get("savedPath").and_then(Value::as_str) {
                let path = self
                    .path_policy
                    .validate_artifact_path(&mapping.cwd, Path::new(saved_path))?;
                let metadata = fs::metadata(&path)
                    .map_err(|error| AgentError::io("artifact_read_failed", error))?;
                if metadata.len() == 0 || metadata.len() > MAX_ARTIFACT_BYTES {
                    return Err(AgentError::new(
                        "invalid_artifact_size",
                        "generated artifact size is outside the allowed range",
                    ));
                }
                let mut file = fs::File::open(&path)
                    .map_err(|error| AgentError::io("artifact_read_failed", error))?;
                let bytes = read_bounded_to_end(&mut file, MAX_ARTIFACT_BYTES as usize)?;
                let media_type = detected_image_mime(&bytes)?;
                let file_name = safe_artifact_file_name(path.file_name(), item_id, media_type);
                (bytes, media_type.to_owned(), file_name)
            } else {
                let result = item.get("result").and_then(Value::as_str).ok_or_else(|| {
                    AgentError::new(
                        "artifact_content_missing",
                        "image generation item has no saved path or data URL",
                    )
                })?;
                let (bytes, declared_type) = decode_image_data_url(result)?;
                let detected_type = detected_image_mime(&bytes)?;
                if declared_type != detected_type {
                    return Err(AgentError::new(
                        "artifact_mime_mismatch",
                        "generated artifact bytes do not match the data URL MIME type",
                    ));
                }
                let file_name = safe_artifact_file_name(None, item_id, detected_type);
                (bytes, detected_type.to_owned(), file_name)
            };
        let sha256 = sha256_hex(&bytes);
        let mut pending = PendingArtifact {
            idempotency_key: String::new(),
            project_id: project_id.to_owned(),
            thread_id: thread_id.to_owned(),
            turn_id: turn_id.to_owned(),
            item_id: item_id.to_owned(),
            media_type,
            file_name,
            kind: "image".into(),
            sha256,
            byte_size: bytes.len() as u64,
            created_at_ms: now_millis(),
        };
        pending.idempotency_key = stable_artifact_key(&self.host_id, &pending)?;
        self.persist_pending_artifact(pending, &bytes)
    }

    fn mark_image_artifact_pending(
        &mut self,
        project_id: &str,
        thread_id: &str,
        turn_id: &str,
        item_id: &str,
    ) -> AgentResult<()> {
        let item = self.image_artifact_item_mut(project_id, thread_id, turn_id, item_id)?;
        item.insert("artifactPending".into(), Value::Bool(true));
        item.insert("status".into(), Value::String("completed".into()));
        item.remove("artifactErrorCategory");
        self.state_store.save(&self.state)
    }

    fn mark_image_artifact_failed(
        &mut self,
        project_id: &str,
        thread_id: &str,
        turn_id: &str,
        item_id: &str,
        error_category: &str,
    ) -> AgentResult<()> {
        let item = self.image_artifact_item_mut(project_id, thread_id, turn_id, item_id)?;
        item.insert("artifactPending".into(), Value::Bool(false));
        item.insert("status".into(), Value::String("failed".into()));
        item.insert(
            "artifactErrorCategory".into(),
            Value::String(error_category.to_owned()),
        );
        self.state_store.save(&self.state)
    }

    fn image_artifact_item_mut(
        &mut self,
        project_id: &str,
        thread_id: &str,
        turn_id: &str,
        item_id: &str,
    ) -> AgentResult<&mut serde_json::Map<String, Value>> {
        let event = self
            .state
            .outbox
            .iter_mut()
            .rev()
            .find(|event| {
                event.kind == "item.completed"
                    && event.project_id.as_deref() == Some(project_id)
                    && event.thread_id.as_deref() == Some(thread_id)
                    && event.turn_id.as_deref() == Some(turn_id)
                    && event.item_id.as_deref() == Some(item_id)
            })
            .ok_or_else(|| {
                AgentError::new(
                    "artifact_item_event_missing",
                    "artifact staging state could not be bound to its durable item",
                )
            })?;
        let item = event
            .payload
            .get_mut("item")
            .and_then(Value::as_object_mut)
            .ok_or_else(|| {
                AgentError::new(
                    "artifact_item_event_invalid",
                    "artifact item event payload is invalid",
                )
            })?;
        Ok(item)
    }

    fn persist_pending_artifact(
        &mut self,
        pending: PendingArtifact,
        bytes: &[u8],
    ) -> AgentResult<()> {
        let key = pending.idempotency_key.clone();
        if self.state.completed_artifacts.contains_key(&key) {
            return Ok(());
        }
        if let Some(existing) = self.state.pending_artifacts.get(&key) {
            if same_pending_artifact(existing, &pending) {
                return Ok(());
            }
            return Err(AgentError::new(
                "artifact_idempotency_conflict",
                "pending artifact key is already bound to different metadata",
            ));
        }
        if self.state.pending_artifacts.len() >= MAX_PENDING_ARTIFACTS {
            return Err(AgentError::new(
                "pending_artifact_queue_full",
                "pending artifact count reached its bound",
            ));
        }
        let pending_bytes = self
            .state
            .pending_artifacts
            .values()
            .map(|artifact| artifact.byte_size)
            .fold(0_u64, u64::saturating_add);
        if pending_bytes.saturating_add(pending.byte_size) > MAX_PENDING_ARTIFACT_BYTES {
            return Err(AgentError::new(
                "pending_artifact_queue_full",
                "pending artifact bytes reached their bound",
            ));
        }
        let root = self.state_store.pending_artifact_root()?;
        let path = pending_artifact_path(&root, &key)?;
        write_pending_artifact_file(&path, &pending, bytes)?;
        sync_directory(&root)?;
        let previous = self.state.clone();
        self.state.pending_artifacts.insert(key, pending);
        if let Err(error) = self.state_store.save(&self.state) {
            self.state = previous;
            // The envelope is self-describing. Keep it durable when the state write fails so a
            // restarted agent can recover an app-server notification that was already consumed.
            return Err(error);
        }
        Ok(())
    }

    pub fn retry_pending_artifacts(
        &mut self,
        publisher: &mut impl ArtifactPublisher,
    ) -> AgentResult<usize> {
        let root = self.state_store.pending_artifact_root()?;
        let mut keys: Vec<_> = self.state.pending_artifacts.keys().cloned().collect();
        keys.sort_by(|left, right| {
            self.state.pending_artifacts[left]
                .created_at_ms
                .cmp(&self.state.pending_artifacts[right].created_at_ms)
                .then_with(|| left.cmp(right))
        });
        let mut uploaded = 0;
        for key in keys {
            if self.state.completed_artifacts.contains_key(&key) {
                let path = pending_artifact_path(&root, &key)?;
                remove_pending_artifact_file(&path)?;
                let completed_state = self.state.clone();
                self.state.pending_artifacts.remove(&key);
                if let Err(error) = self.state_store.save(&self.state) {
                    self.state = completed_state;
                    return Err(error);
                }
                continue;
            }
            // A single upload can be several MiB. Bound each loop pass so command polling and
            // heartbeats cannot be starved by a healthy artifact backlog.
            if uploaded != 0 {
                break;
            }
            let pending = self
                .state
                .pending_artifacts
                .get(&key)
                .cloned()
                .ok_or_else(|| {
                    AgentError::new("pending_artifact_missing", "pending artifact disappeared")
                })?;
            let expected_key = stable_artifact_key(&self.host_id, &pending)?;
            if expected_key != key || pending.idempotency_key != key {
                return Err(AgentError::new(
                    "pending_artifact_key_mismatch",
                    "pending artifact metadata does not match its stable key",
                ));
            }
            let path = pending_artifact_path(&root, &key)?;
            let bytes = read_pending_artifact_file(&path, &pending)?;
            let upload = ArtifactUpload {
                idempotency_key: key.clone(),
                project_id: pending.project_id.clone(),
                thread_id: pending.thread_id.clone(),
                turn_id: pending.turn_id.clone(),
                item_id: Some(pending.item_id.clone()),
                media_type: pending.media_type.clone(),
                file_name: pending.file_name.clone(),
                kind: pending.kind.clone(),
                sha256: pending.sha256.clone(),
                bytes,
            };
            validate_artifact_upload(&upload)?;

            // The control plane binds an artifact to an existing item. Every prerequisite event,
            // including item.completed, must be accepted before the idempotent upload is attempted.
            while self.flush_outbox(publisher)? != 0 {}
            let receipt = publisher.publish_artifact(&upload)?;
            validate_artifact_receipt(&receipt, &upload)?;

            let before_completion = self.state.clone();
            let sequence = self.state.next_event_sequence;
            let event_id = format!("{}-{sequence}", self.host_id);
            let event = HostEvent {
                protocol_version: MELLON_PROTOCOL_VERSION.into(),
                event_id: event_id.clone(),
                sequence,
                host_id: self.host_id.clone(),
                kind: "artifact.created".into(),
                project_id: Some(pending.project_id.clone()),
                thread_id: Some(pending.thread_id.clone()),
                turn_id: Some(pending.turn_id.clone()),
                item_id: Some(pending.item_id.clone()),
                occurred_at: iso8601_millis(now_millis()),
                payload: json!({
                    "artifactId": receipt.id,
                    "idempotencyKey": key,
                    "mediaType": pending.media_type,
                    "fileName": pending.file_name,
                    "sha256": pending.sha256,
                    "size": pending.byte_size,
                    "kind": pending.kind
                }),
            };
            self.state.push_event(event)?;
            self.state.next_event_sequence = self.state.next_event_sequence.saturating_add(1);
            self.state.record_completed_artifact(
                key.clone(),
                CompletedArtifact {
                    artifact_id: receipt.id,
                    announcement_event_id: event_id,
                    completed_at_ms: now_millis(),
                },
            );
            if let Err(error) = self.state_store.save(&self.state) {
                self.state = before_completion;
                return Err(error);
            }

            remove_pending_artifact_file(&path)?;
            sync_directory(&root)?;
            let completed_state = self.state.clone();
            self.state.pending_artifacts.remove(&key);
            if let Err(error) = self.state_store.save(&self.state) {
                self.state = completed_state;
                return Err(error);
            }
            uploaded += 1;
        }
        Ok(uploaded)
    }

    fn handle_app_server_loss(&mut self, category: &str) -> AgentResult<()> {
        self.reconcile_active(category)?;
        for mapping in self.state.threads.values_mut() {
            mapping.needs_resume = true;
        }
        self.state_store.save(&self.state)?;
        self.app_server.restart()?;
        self.resume_all_threads()
    }

    fn reconcile_active(&mut self, category: &str) -> AgentResult<()> {
        let active: Vec<_> = self
            .state
            .threads
            .iter()
            .filter_map(|(thread_id, mapping)| {
                mapping.active_turn_id.as_ref().map(|turn_id| {
                    (
                        mapping.project_id.clone(),
                        thread_id.clone(),
                        turn_id.clone(),
                    )
                })
            })
            .collect();
        for (project_id, thread_id, turn_id) in active {
            if let Some(mapping) = self.state.threads.get_mut(&thread_id) {
                mapping.active_turn_id = None;
                if let Some(turn) = mapping.turns.get_mut(&turn_id) {
                    turn.status = "failed".into();
                    let staged_paths = std::mem::take(&mut turn.staged_paths);
                    cleanup_paths(&staged_paths, self.path_policy.staging_root());
                }
            }
            self.invalidate_approvals_for_turn(&thread_id, &turn_id, category)?;
            self.enqueue_event(
                "turn.terminal",
                Some(project_id),
                Some(thread_id),
                Some(turn_id),
                None,
                json!({"status": "failed", "errorCategory": category, "reconciled": true}),
            )?;
        }
        let pending: Vec<_> = self.state.pending_approvals.keys().cloned().collect();
        for approval_id in pending {
            if let Some(approval) = self.state.pending_approvals.remove(&approval_id) {
                self.enqueue_event(
                    "approval.invalidated",
                    Some(approval.project_id),
                    Some(approval.thread_id),
                    Some(approval.turn_id),
                    Some(approval.item_id),
                    json!({
                        "hostApprovalId": approval_id,
                        "hostActionDigest": approval.action_digest,
                        "status": "declined",
                        "reason": category
                    }),
                )?;
            }
        }
        self.state_store.save(&self.state)
    }

    fn invalidate_approvals_for_turn(
        &mut self,
        thread_id: &str,
        turn_id: &str,
        reason: &str,
    ) -> AgentResult<()> {
        let approvals: Vec<_> = self
            .state
            .pending_approvals
            .iter()
            .filter(|(_, approval)| approval.thread_id == thread_id && approval.turn_id == turn_id)
            .map(|(id, _)| id.clone())
            .collect();
        for approval_id in approvals {
            if let Some(approval) = self.state.pending_approvals.remove(&approval_id) {
                self.enqueue_event(
                    "approval.invalidated",
                    Some(approval.project_id),
                    Some(approval.thread_id),
                    Some(approval.turn_id),
                    Some(approval.item_id),
                    json!({
                        "hostApprovalId": approval_id,
                        "hostActionDigest": approval.action_digest,
                        "status": "declined",
                        "reason": reason
                    }),
                )?;
            }
        }
        Ok(())
    }

    fn resume_all_threads(&mut self) -> AgentResult<()> {
        let thread_ids: Vec<_> = self.state.threads.keys().cloned().collect();
        for thread_id in thread_ids {
            self.resume_thread(&thread_id)?;
        }
        Ok(())
    }

    fn resume_thread(&mut self, thread_id: &str) -> AgentResult<()> {
        let mapping = self
            .state
            .threads
            .get(thread_id)
            .cloned()
            .ok_or_else(|| AgentError::new("thread_not_found", "thread is not mapped"))?;
        let exchange = self.app_server.request(
            "thread/resume",
            json!({
                "threadId": mapping.codex_thread_id,
                "cwd": mapping.cwd,
                "model": mapping.model,
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user"
            }),
        )?;
        let resumed_id = exchange
            .result
            .pointer("/thread/id")
            .and_then(Value::as_str)
            .ok_or_else(|| {
                AgentError::new(
                    "invalid_app_server_response",
                    "resumed thread id is missing",
                )
            })?;
        if resumed_id != mapping.codex_thread_id {
            return Err(AgentError::new(
                "thread_resume_mismatch",
                "app-server resumed a different thread",
            ));
        }
        if let Some(mapping) = self.state.threads.get_mut(thread_id) {
            mapping.needs_resume = false;
        }
        self.state_store.save(&self.state)?;
        self.handle_frames(exchange.side_frames)?;
        self.enqueue_event(
            "thread.reconciled",
            Some(mapping.project_id),
            Some(thread_id.to_owned()),
            None,
            None,
            json!({"codexThreadId": mapping.codex_thread_id, "resumed": true}),
        )
    }

    fn enqueue_event(
        &mut self,
        kind: &str,
        project_id: Option<String>,
        thread_id: Option<String>,
        turn_id: Option<String>,
        item_id: Option<String>,
        payload: Value,
    ) -> AgentResult<()> {
        let sequence = self.state.next_event_sequence;
        self.state.next_event_sequence = self.state.next_event_sequence.saturating_add(1);
        let event = HostEvent {
            protocol_version: MELLON_PROTOCOL_VERSION.into(),
            event_id: format!("{}-{sequence}", self.host_id),
            sequence,
            host_id: self.host_id.clone(),
            kind: kind.to_owned(),
            project_id,
            thread_id,
            turn_id,
            item_id,
            occurred_at: iso8601_millis(now_millis()),
            payload,
        };
        self.state.push_event(event)?;
        self.state_store.save(&self.state)
    }
}

fn stable_artifact_key(host_id: &str, artifact: &PendingArtifact) -> AgentResult<String> {
    let canonical = canonical_json(&json!({
        "protocolVersion": MELLON_PROTOCOL_VERSION,
        "hostId": host_id,
        "projectId": artifact.project_id,
        "threadId": artifact.thread_id,
        "turnId": artifact.turn_id,
        "itemId": artifact.item_id,
        "mediaType": artifact.media_type,
        "fileName": artifact.file_name,
        "kind": artifact.kind,
        "sha256": artifact.sha256,
        "byteSize": artifact.byte_size
    }))?;
    Ok(format!("artifact-{}", sha256_hex(canonical)))
}

fn same_pending_artifact(left: &PendingArtifact, right: &PendingArtifact) -> bool {
    left.idempotency_key == right.idempotency_key
        && left.project_id == right.project_id
        && left.thread_id == right.thread_id
        && left.turn_id == right.turn_id
        && left.item_id == right.item_id
        && left.media_type == right.media_type
        && left.file_name == right.file_name
        && left.kind == right.kind
        && left.sha256 == right.sha256
        && left.byte_size == right.byte_size
}

fn valid_artifact_key(key: &str) -> bool {
    key.len() == 73
        && key.starts_with("artifact-")
        && key[9..]
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn pending_artifact_path(root: &Path, key: &str) -> AgentResult<PathBuf> {
    if !valid_artifact_key(key) {
        return Err(AgentError::new(
            "invalid_pending_artifact_key",
            "pending artifact key is invalid",
        ));
    }
    Ok(root.join(format!("{key}.bin")))
}

fn valid_pending_artifact_temp_name(name: &str) -> bool {
    let Some(value) = name
        .strip_prefix(".pending-")
        .and_then(|value| value.strip_suffix(".tmp"))
    else {
        return false;
    };
    let Some((value, counter)) = value.rsplit_once('.') else {
        return false;
    };
    let Some((final_name, process_id)) = value.rsplit_once('.') else {
        return false;
    };
    let Some(key) = final_name.strip_suffix(".bin") else {
        return false;
    };
    valid_artifact_key(key)
        && !process_id.is_empty()
        && process_id.len() <= 20
        && process_id.bytes().all(|byte| byte.is_ascii_digit())
        && !counter.is_empty()
        && counter.len() <= 20
        && counter.bytes().all(|byte| byte.is_ascii_digit())
}

fn write_pending_artifact_file(
    path: &Path,
    pending: &PendingArtifact,
    bytes: &[u8],
) -> AgentResult<()> {
    if bytes.is_empty()
        || bytes.len() as u64 > MAX_ARTIFACT_BYTES
        || bytes.len() as u64 != pending.byte_size
        || sha256_hex(bytes) != pending.sha256
    {
        return Err(AgentError::new(
            "invalid_artifact_size",
            "pending artifact bytes do not match their durable metadata",
        ));
    }
    let metadata = serde_json::to_vec(pending)?;
    if metadata.is_empty() || metadata.len() > MAX_PENDING_ARTIFACT_METADATA_BYTES {
        return Err(AgentError::new(
            "pending_artifact_metadata_too_large",
            "pending artifact metadata exceeds its bound",
        ));
    }
    let metadata_length = u32::try_from(metadata.len()).map_err(|_| {
        AgentError::new(
            "pending_artifact_metadata_too_large",
            "pending artifact metadata length is invalid",
        )
    })?;
    let parent = path.parent().ok_or_else(|| {
        AgentError::new(
            "invalid_pending_artifact_path",
            "pending artifact path has no parent",
        )
    })?;
    let final_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| {
            AgentError::new(
                "invalid_pending_artifact_path",
                "pending artifact filename is invalid",
            )
        })?;
    match fs::symlink_metadata(path) {
        Ok(_) => {
            return Err(AgentError::new(
                "pending_artifact_already_exists",
                "pending artifact already exists",
            ));
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(AgentError::io("pending_artifact_metadata_failed", error));
        }
    }
    let temp_path = parent.join(format!(
        ".pending-{final_name}.{}.{}.tmp",
        std::process::id(),
        PENDING_ARTIFACT_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed)
    ));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(&temp_path)
        .map_err(|error| AgentError::io("pending_artifact_create_failed", error))?;
    let write_result = file
        .write_all(PENDING_ARTIFACT_MAGIC)
        .and_then(|_| file.write_all(&metadata_length.to_be_bytes()))
        .and_then(|_| file.write_all(&metadata))
        .and_then(|_| file.write_all(bytes))
        .and_then(|_| file.sync_all());
    if let Err(error) = write_result {
        drop(file);
        let _ = fs::remove_file(&temp_path);
        return Err(AgentError::io("pending_artifact_write_failed", error));
    }
    drop(file);
    if let Err(error) = fs::rename(&temp_path, path) {
        let _ = fs::remove_file(&temp_path);
        return Err(AgentError::io("pending_artifact_publish_failed", error));
    }
    sync_directory(parent)?;
    Ok(())
}

fn pending_file_metadata(path: &Path) -> AgentResult<fs::Metadata> {
    let metadata = fs::symlink_metadata(path)
        .map_err(|error| AgentError::io("pending_artifact_metadata_failed", error))?;
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err(AgentError::new(
            "unsafe_pending_artifact_file",
            "pending artifact must be a regular file, not a symlink",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        if metadata.permissions().mode() & 0o077 != 0 || metadata.nlink() != 1 {
            return Err(AgentError::new(
                "unsafe_pending_artifact_file",
                "pending artifact permissions or link count are unsafe",
            ));
        }
    }
    Ok(metadata)
}

fn read_pending_artifact_record(path: &Path) -> AgentResult<(PendingArtifact, Vec<u8>)> {
    let before = pending_file_metadata(path)?;
    let maximum_file_bytes = PENDING_ARTIFACT_MAGIC
        .len()
        .saturating_add(4)
        .saturating_add(MAX_PENDING_ARTIFACT_METADATA_BYTES)
        .saturating_add(MAX_ARTIFACT_BYTES as usize) as u64;
    if before.len() <= (PENDING_ARTIFACT_MAGIC.len() + 4) as u64
        || before.len() > maximum_file_bytes
    {
        return Err(AgentError::new(
            "pending_artifact_size_mismatch",
            "pending artifact envelope size is outside its bound",
        ));
    }
    let mut file =
        File::open(path).map_err(|error| AgentError::io("pending_artifact_open_failed", error))?;
    let after = file
        .metadata()
        .map_err(|error| AgentError::io("pending_artifact_metadata_failed", error))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if before.dev() != after.dev() || before.ino() != after.ino() {
            return Err(AgentError::new(
                "unsafe_pending_artifact_file",
                "pending artifact changed while it was opened",
            ));
        }
    }
    let mut magic = vec![0_u8; PENDING_ARTIFACT_MAGIC.len()];
    file.read_exact(&mut magic)
        .map_err(|error| AgentError::io("pending_artifact_read_failed", error))?;
    if magic != PENDING_ARTIFACT_MAGIC {
        return Err(AgentError::new(
            "invalid_pending_artifact_envelope",
            "pending artifact envelope magic is invalid",
        ));
    }
    let mut length_bytes = [0_u8; 4];
    file.read_exact(&mut length_bytes)
        .map_err(|error| AgentError::io("pending_artifact_read_failed", error))?;
    let metadata_length = u32::from_be_bytes(length_bytes) as usize;
    if metadata_length == 0 || metadata_length > MAX_PENDING_ARTIFACT_METADATA_BYTES {
        return Err(AgentError::new(
            "invalid_pending_artifact_envelope",
            "pending artifact metadata length is invalid",
        ));
    }
    let minimum_size = PENDING_ARTIFACT_MAGIC
        .len()
        .saturating_add(4)
        .saturating_add(metadata_length) as u64;
    if before.len() <= minimum_size {
        return Err(AgentError::new(
            "invalid_pending_artifact_envelope",
            "pending artifact envelope has no payload",
        ));
    }
    let mut metadata = vec![0_u8; metadata_length];
    file.read_exact(&mut metadata)
        .map_err(|error| AgentError::io("pending_artifact_read_failed", error))?;
    let pending: PendingArtifact = serde_json::from_slice(&metadata)?;
    let bytes = read_bounded_to_end(&mut file, MAX_ARTIFACT_BYTES as usize)?;
    if bytes.is_empty()
        || bytes.len() as u64 != pending.byte_size
        || sha256_hex(&bytes) != pending.sha256
        || before.len() != minimum_size.saturating_add(bytes.len() as u64)
    {
        return Err(AgentError::new(
            "pending_artifact_size_mismatch",
            "pending artifact payload does not match its envelope metadata",
        ));
    }
    Ok((pending, bytes))
}

fn read_pending_artifact_file(path: &Path, expected: &PendingArtifact) -> AgentResult<Vec<u8>> {
    let (actual, bytes) = read_pending_artifact_record(path)?;
    if &actual != expected {
        return Err(AgentError::new(
            "pending_artifact_metadata_mismatch",
            "pending artifact envelope differs from durable state",
        ));
    }
    Ok(bytes)
}

fn remove_pending_artifact_file(path: &Path) -> AgentResult<()> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(AgentError::io("pending_artifact_metadata_failed", error)),
    };
    if metadata.file_type().is_symlink() || !metadata.is_file() {
        return Err(AgentError::new(
            "unsafe_pending_artifact_file",
            "refusing to remove a non-regular pending artifact",
        ));
    }
    pending_file_metadata(path)?;
    fs::remove_file(path).map_err(|error| AgentError::io("pending_artifact_remove_failed", error))
}

fn unlink_redundant_pending_entry(path: &Path) -> AgentResult<()> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(AgentError::io("pending_artifact_metadata_failed", error)),
    };
    if metadata.is_dir() {
        return Err(AgentError::new(
            "unsafe_pending_artifact_file",
            "refusing to remove a directory from the pending artifact queue",
        ));
    }
    fs::remove_file(path).map_err(|error| AgentError::io("pending_artifact_remove_failed", error))
}

fn sync_directory(path: &Path) -> AgentResult<()> {
    File::open(path)
        .and_then(|directory| directory.sync_all())
        .map_err(|error| AgentError::io("pending_artifact_dir_sync_failed", error))
}

fn reconcile_pending_artifact_files(
    root: &Path,
    host_id: &str,
    state: &mut PersistentState,
) -> AgentResult<bool> {
    let mut changed = false;
    let mut seen = BTreeSet::new();
    let completed_pending: Vec<_> = state
        .pending_artifacts
        .keys()
        .filter(|key| state.completed_artifacts.contains_key(*key))
        .cloned()
        .collect();
    for key in completed_pending {
        state.pending_artifacts.remove(&key);
        changed = true;
    }
    let mut recovered_count = state.pending_artifacts.len();
    let mut recovered_bytes = state
        .pending_artifacts
        .values()
        .map(|artifact| artifact.byte_size)
        .fold(0_u64, u64::saturating_add);
    if recovered_count > MAX_PENDING_ARTIFACTS || recovered_bytes > MAX_PENDING_ARTIFACT_BYTES {
        return Err(AgentError::new(
            "pending_artifact_queue_full",
            "durable pending artifact state exceeds its queue bound",
        ));
    }
    for entry in
        fs::read_dir(root).map_err(|error| AgentError::io("pending_artifact_list_failed", error))?
    {
        let entry = entry.map_err(|error| AgentError::io("pending_artifact_list_failed", error))?;
        let name = entry.file_name().into_string().map_err(|_| {
            AgentError::new(
                "unsafe_pending_artifact_file",
                "pending artifact filename is not valid UTF-8",
            )
        })?;
        if valid_pending_artifact_temp_name(&name) {
            unlink_redundant_pending_entry(&entry.path())?;
            changed = true;
            continue;
        }
        let Some(key) = name.strip_suffix(".bin") else {
            return Err(AgentError::new(
                "unsafe_pending_artifact_file",
                "unexpected file exists in the pending artifact directory",
            ));
        };
        if !valid_artifact_key(key) {
            return Err(AgentError::new(
                "unsafe_pending_artifact_file",
                "pending artifact filename is invalid",
            ));
        }
        if state.completed_artifacts.contains_key(key) {
            unlink_redundant_pending_entry(&entry.path())?;
            changed = true;
            continue;
        }
        let (pending, bytes) = read_pending_artifact_record(&entry.path())?;
        if pending.idempotency_key != key || stable_artifact_key(host_id, &pending)? != key {
            return Err(AgentError::new(
                "pending_artifact_key_mismatch",
                "pending artifact filename does not match its envelope metadata",
            ));
        }
        let upload = ArtifactUpload {
            idempotency_key: key.to_owned(),
            project_id: pending.project_id.clone(),
            thread_id: pending.thread_id.clone(),
            turn_id: pending.turn_id.clone(),
            item_id: Some(pending.item_id.clone()),
            media_type: pending.media_type.clone(),
            file_name: pending.file_name.clone(),
            kind: pending.kind.clone(),
            sha256: pending.sha256.clone(),
            bytes,
        };
        validate_artifact_upload(&upload)?;
        if promote_recovered_artifact_item(state, &pending)? {
            changed = true;
        }
        seen.insert(key.to_owned());
        if let Some(existing) = state.pending_artifacts.get(key) {
            if existing != &pending {
                return Err(AgentError::new(
                    "pending_artifact_metadata_mismatch",
                    "pending artifact envelope differs from durable state",
                ));
            }
            continue;
        }
        if recovered_count >= MAX_PENDING_ARTIFACTS
            || recovered_bytes.saturating_add(pending.byte_size) > MAX_PENDING_ARTIFACT_BYTES
        {
            return Err(AgentError::new(
                "pending_artifact_queue_full",
                "recovered pending artifacts exceed the durable queue bound",
            ));
        }
        recovered_count += 1;
        recovered_bytes = recovered_bytes.saturating_add(pending.byte_size);
        state.pending_artifacts.insert(key.to_owned(), pending);
        changed = true;
    }
    let pending_keys: Vec<_> = state.pending_artifacts.keys().cloned().collect();
    for key in pending_keys {
        if !seen.contains(&key) {
            return Err(AgentError::new(
                "pending_artifact_file_missing",
                "durable pending artifact bytes are missing",
            ));
        }
    }
    if changed {
        sync_directory(root)?;
    }
    Ok(changed)
}

fn promote_recovered_artifact_item(
    state: &mut PersistentState,
    pending: &PendingArtifact,
) -> AgentResult<bool> {
    let Some(event) = state.outbox.iter_mut().rev().find(|event| {
        event.kind == "item.completed"
            && event.project_id.as_deref() == Some(pending.project_id.as_str())
            && event.thread_id.as_deref() == Some(pending.thread_id.as_str())
            && event.turn_id.as_deref() == Some(pending.turn_id.as_str())
            && event.item_id.as_deref() == Some(pending.item_id.as_str())
    }) else {
        // The prerequisite may already have been acknowledged and removed from the outbox.
        return Ok(false);
    };
    let item = event
        .payload
        .get_mut("item")
        .and_then(Value::as_object_mut)
        .ok_or_else(|| {
            AgentError::new(
                "artifact_item_event_invalid",
                "recovered artifact item event payload is invalid",
            )
        })?;
    let changed = item.get("artifactPending").and_then(Value::as_bool) != Some(true)
        || item.get("status").and_then(Value::as_str) != Some("completed")
        || item.contains_key("artifactErrorCategory");
    if changed {
        item.insert("artifactPending".into(), Value::Bool(true));
        item.insert("status".into(), Value::String("completed".into()));
        item.remove("artifactErrorCategory");
    }
    Ok(changed)
}

fn validate_artifact_receipt(
    receipt: &ArtifactReceipt,
    upload: &ArtifactUpload,
) -> AgentResult<()> {
    if !is_safe_identifier(&receipt.id)
        || receipt.project_id.as_deref() != Some(upload.project_id.as_str())
        || receipt.thread_id.as_deref() != Some(upload.thread_id.as_str())
        || receipt.turn_id.as_deref() != Some(upload.turn_id.as_str())
        || receipt.item_id.as_deref() != upload.item_id.as_deref()
        || receipt.media_type.as_deref() != Some(upload.media_type.as_str())
        || receipt.file_name.as_deref() != Some(upload.file_name.as_str())
        || receipt.sha256.as_deref() != Some(upload.sha256.as_str())
        || receipt.size != Some(upload.bytes.len() as u64)
    {
        return Err(AgentError::new(
            "artifact_receipt_mismatch",
            "artifact receipt does not match the durable pending upload",
        ));
    }
    Ok(())
}

fn validate_model(model: &str) -> AgentResult<&str> {
    if model.is_empty()
        || model.len() > 128
        || !model.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'/' | b':')
        })
    {
        return Err(AgentError::new(
            "invalid_model",
            "model identifier is invalid",
        ));
    }
    Ok(model)
}

struct RejectingHostServices;

impl AttachmentFetcher for RejectingHostServices {
    fn fetch_attachment(
        &mut self,
        _manifest: &AttachmentManifest,
        _staging_root: &Path,
    ) -> AgentResult<StagedAttachment> {
        Err(AgentError::new(
            "attachment_fetch_unavailable",
            "this command path has no authenticated attachment fetcher",
        ))
    }
}

impl ArtifactPublisher for RejectingHostServices {
    fn publish_artifact(&mut self, _artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt> {
        Err(AgentError::new(
            "artifact_publish_unavailable",
            "this command path has no authenticated artifact publisher",
        ))
    }
}

impl ControlPlane for RejectingHostServices {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }

    fn acknowledge(&mut self, _ack: &CommandAck) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }

    fn send_events(&mut self, _events: &[HostEvent]) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }
}

struct RejectingArtifactPublisher;

impl ArtifactPublisher for RejectingArtifactPublisher {
    fn publish_artifact(&mut self, _artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt> {
        Err(AgentError::new(
            "artifact_publish_unavailable",
            "this drain path has no authenticated artifact publisher",
        ))
    }
}

impl ControlPlane for RejectingArtifactPublisher {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this drain path has no authenticated control plane",
        ))
    }

    fn acknowledge(&mut self, _ack: &CommandAck) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this drain path has no authenticated control plane",
        ))
    }

    fn send_events(&mut self, _events: &[HostEvent]) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this drain path has no authenticated control plane",
        ))
    }
}

struct FetchOnlyServices<'a, T> {
    fetcher: &'a mut T,
}

impl<T: AttachmentFetcher> AttachmentFetcher for FetchOnlyServices<'_, T> {
    fn fetch_attachment(
        &mut self,
        manifest: &AttachmentManifest,
        staging_root: &Path,
    ) -> AgentResult<StagedAttachment> {
        self.fetcher.fetch_attachment(manifest, staging_root)
    }
}

impl<T> ArtifactPublisher for FetchOnlyServices<'_, T> {
    fn publish_artifact(&mut self, _artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt> {
        Err(AgentError::new(
            "artifact_publish_unavailable",
            "this command path has no authenticated artifact publisher",
        ))
    }
}

impl<T> ControlPlane for FetchOnlyServices<'_, T> {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }

    fn acknowledge(&mut self, _ack: &CommandAck) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }

    fn send_events(&mut self, _events: &[HostEvent]) -> AgentResult<()> {
        Err(AgentError::new(
            "control_plane_unavailable",
            "this command path has no authenticated control plane",
        ))
    }
}

fn append_staged_input(input: &mut Vec<Value>, staged: &StagedAttachment) {
    if staged.manifest.is_image() {
        input.push(json!({
            "type": "localImage",
            "path": staged.path,
            "detail": "auto"
        }));
    } else {
        input.push(json!({
            "type": "mention",
            "name": staged.manifest.name,
            "path": staged.path
        }));
    }
}

fn cleanup_paths(paths: &[PathBuf], staging_root: &Path) {
    for path in paths {
        if path.starts_with(staging_root) && path.is_file() {
            let _ = fs::remove_file(path);
        }
    }
}

fn sanitize_item_for_event(item: &Value) -> Value {
    let mut sanitized = item.clone();
    if sanitized.get("type").and_then(Value::as_str) == Some("imageGeneration")
        && let Some(object) = sanitized.as_object_mut()
    {
        object.remove("result");
        object.remove("savedPath");
        // Fail-safe default: a crash during staging renders an explicit error rather than an
        // image that waits forever. Durable staging flips this flag before the outbox is sent.
        object.insert("artifactPending".into(), Value::Bool(false));
        object.insert("status".into(), Value::String("staging".into()));
        object.insert(
            "artifactErrorCategory".into(),
            Value::String("artifact_stage_incomplete".into()),
        );
    }
    sanitized
}

fn detected_image_mime(bytes: &[u8]) -> AgentResult<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Ok("image/png")
    } else if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        Ok("image/jpeg")
    } else if bytes.len() >= 12 && bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP" {
        Ok("image/webp")
    } else {
        Err(AgentError::new(
            "unsupported_artifact_type",
            "generated artifact is not a supported image",
        ))
    }
}

fn safe_artifact_file_name(
    candidate: Option<&std::ffi::OsStr>,
    item_id: &str,
    media_type: &str,
) -> String {
    let extension = match media_type {
        "image/jpeg" => "jpg",
        "image/webp" => "webp",
        _ => "png",
    };
    candidate
        .and_then(std::ffi::OsStr::to_str)
        .filter(|name| {
            !name.is_empty()
                && name.len() <= 255
                && name.trim() == *name
                && !name.chars().any(char::is_control)
                && !name.contains(['/', '\\'])
        })
        .filter(|name| {
            let lower = name.to_ascii_lowercase();
            match media_type {
                "image/jpeg" => lower.ends_with(".jpg") || lower.ends_with(".jpeg"),
                "image/webp" => lower.ends_with(".webp"),
                _ => lower.ends_with(".png"),
            }
        })
        .map(str::to_owned)
        .unwrap_or_else(|| format!("generated-{item_id}.{extension}"))
}

fn decode_image_data_url(value: &str) -> AgentResult<(Vec<u8>, &'static str)> {
    let (media_type, encoded) = [
        ("image/png", "data:image/png;base64,"),
        ("image/jpeg", "data:image/jpeg;base64,"),
        ("image/webp", "data:image/webp;base64,"),
    ]
    .into_iter()
    .find_map(|(media_type, prefix)| value.strip_prefix(prefix).map(|data| (media_type, data)))
    .ok_or_else(|| {
        AgentError::new(
            "artifact_url_rejected",
            "generated image result must be a supported base64 data URL",
        )
    })?;
    if encoded.len() > (MAX_ARTIFACT_BYTES as usize).div_ceil(3) * 4 + 4 {
        return Err(AgentError::new(
            "invalid_artifact_size",
            "encoded generated artifact exceeds the byte limit",
        ));
    }
    let bytes = base64_decode(encoded)?;
    if bytes.is_empty() || bytes.len() as u64 > MAX_ARTIFACT_BYTES {
        return Err(AgentError::new(
            "invalid_artifact_size",
            "generated artifact size is outside the allowed range",
        ));
    }
    Ok((bytes, media_type))
}

fn base64_decode(value: &str) -> AgentResult<Vec<u8>> {
    if value.is_empty()
        || !value.len().is_multiple_of(4)
        || value.bytes().any(|byte| byte.is_ascii_whitespace())
    {
        return Err(AgentError::new(
            "invalid_artifact_base64",
            "generated artifact data URL has invalid base64",
        ));
    }
    let mut output = Vec::with_capacity(value.len() / 4 * 3);
    let chunk_count = value.len() / 4;
    for (index, chunk) in value.as_bytes().chunks_exact(4).enumerate() {
        let last = index + 1 == chunk_count;
        let a = base64_value(chunk[0])?;
        let b = base64_value(chunk[1])?;
        let pad_c = chunk[2] == b'=';
        let pad_d = chunk[3] == b'=';
        if pad_c && !pad_d || pad_d && !last {
            return Err(AgentError::new(
                "invalid_artifact_base64",
                "generated artifact data URL has invalid padding",
            ));
        }
        let c = if pad_c { 0 } else { base64_value(chunk[2])? };
        let d = if pad_d { 0 } else { base64_value(chunk[3])? };
        if (pad_c && b & 0x0f != 0) || (pad_d && !pad_c && c & 0x03 != 0) {
            return Err(AgentError::new(
                "invalid_artifact_base64",
                "generated artifact data URL has non-canonical padding",
            ));
        }
        output.push((a << 2) | (b >> 4));
        if !pad_c {
            output.push((b << 4) | (c >> 2));
        }
        if !pad_d {
            output.push((c << 6) | d);
        }
    }
    Ok(output)
}

fn base64_value(byte: u8) -> AgentResult<u8> {
    match byte {
        b'A'..=b'Z' => Ok(byte - b'A'),
        b'a'..=b'z' => Ok(byte - b'a' + 26),
        b'0'..=b'9' => Ok(byte - b'0' + 52),
        b'+' => Ok(62),
        b'/' => Ok(63),
        _ => Err(AgentError::new(
            "invalid_artifact_base64",
            "generated artifact data URL has invalid base64 characters",
        )),
    }
}

fn is_rejected_category(category: &str) -> bool {
    matches!(
        category,
        "forbidden_remote_capability"
            | "unsupported_host_command"
            | "unsupported_protocol_version"
            | "invalid_command"
            | "invalid_command_id"
            | "invalid_project_id"
            | "invalid_thread_id"
            | "invalid_turn_id"
            | "workspace_not_approved"
            | "workspace_roots_required"
            | "local_image_not_approved"
            | "invalid_local_image"
            | "artifact_backlog_full"
            | "forged_approval"
            | "stale_approval"
            | "expired_approval"
            | "invalid_approval_decision"
    )
}

fn is_terminal_artifact_staging_error(category: &str) -> bool {
    matches!(
        category,
        "artifact_binding_missing"
            | "artifact_binding_mismatch"
            | "artifact_path_invalid"
            | "artifact_path_rejected"
            | "artifact_read_failed"
            | "artifact_content_missing"
            | "artifact_url_rejected"
            | "invalid_artifact_size"
            | "unsupported_artifact_type"
            | "artifact_mime_mismatch"
            | "invalid_artifact_base64"
            | "artifact_idempotency_conflict"
            | "pending_artifact_queue_full"
            | "pending_artifact_create_failed"
            | "pending_artifact_write_failed"
            | "pending_artifact_publish_failed"
    )
}

fn is_generic_remote_capability(kind: &str, payload: &Value) -> bool {
    let lowered = kind.to_ascii_lowercase();
    lowered.contains("shell")
        || lowered.contains("filesystem")
        || lowered.starts_with("fs.")
        || lowered.contains("jsonrpc")
        || lowered.ends_with(".rpc")
        || lowered == "command.exec"
        || payload
            .get("method")
            .and_then(Value::as_str)
            .is_some_and(|method| {
                method.starts_with("fs/")
                    || method.starts_with("command/")
                    || method == "thread/shellCommand"
            })
}

fn bounded_payload(payload: Value) -> AgentResult<Value> {
    let bytes = canonical_json(&payload)?;
    if bytes.len() <= MAX_EVENT_PAYLOAD_BYTES {
        return Ok(payload);
    }
    Ok(json!({
        "truncated": true,
        "originalBytes": bytes.len(),
        "sha256": sha256_hex(bytes),
        "errorCategory": "event_payload_too_large"
    }))
}

fn utf8_chunks(value: &str, max_bytes: usize) -> Vec<&str> {
    if value.is_empty() {
        return vec![""];
    }
    let mut chunks = Vec::new();
    let mut start = 0;
    while start < value.len() {
        let mut end = (start + max_bytes).min(value.len());
        while end > start && !value.is_char_boundary(end) {
            end -= 1;
        }
        if end == start {
            end = value[start..]
                .char_indices()
                .nth(1)
                .map_or(value.len(), |(offset, _)| start + offset);
        }
        chunks.push(&value[start..end]);
        start = end;
    }
    chunks
}

fn extract_error_category(error: Option<&Value>) -> Value {
    let Some(error) = error else {
        return Value::Null;
    };
    if let Some(category) = error.as_str() {
        return json!(category);
    }
    if let Some(category) = error.get("codexErrorInfo") {
        if let Some(category) = category.as_str() {
            return json!(category);
        }
        if let Some(first) = category.as_object().and_then(|object| object.keys().next()) {
            return json!(first);
        }
    }
    if let Some(first) = error.as_object().and_then(|object| object.keys().next()) {
        return json!(first);
    }
    json!("other")
}

fn approval_action_kind(method: &str) -> &'static str {
    match method {
        "item/commandExecution/requestApproval" | "execCommandApproval" => "command",
        "item/fileChange/requestApproval" | "applyPatchApproval" => "fileChange",
        "item/permissions/requestApproval" => "permissionChange",
        _ => "tool",
    }
}

fn codex_approval_response(pending: &PendingApproval, decision: &str) -> AgentResult<Value> {
    match pending.method.as_str() {
        "item/commandExecution/requestApproval"
        | "item/fileChange/requestApproval"
        | "execCommandApproval"
        | "applyPatchApproval" => Ok(json!({"decision": decision})),
        "item/permissions/requestApproval" => {
            let permissions = if decision == "accept" {
                pending
                    .params
                    .get("permissions")
                    .cloned()
                    .unwrap_or_else(|| json!({}))
            } else {
                json!({})
            };
            Ok(json!({"permissions": permissions, "scope": "turn"}))
        }
        _ => Err(AgentError::new(
            "unsupported_approval",
            "approval method is not supported",
        )),
    }
}

fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    let mut difference = left.len() ^ right.len();
    let max = left.len().max(right.len());
    for index in 0..max {
        let left_byte = left.get(index).copied().unwrap_or(0);
        let right_byte = right.get(index).copied().unwrap_or(0);
        difference |= (left_byte ^ right_byte) as usize;
    }
    difference == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_COUNTER: AtomicU64 = AtomicU64::new(1);

    #[test]
    fn generic_remote_access_is_rejected() {
        assert!(is_generic_remote_capability("fs.read", &json!({})));
        assert!(is_generic_remote_capability("shell.exec", &json!({})));
        assert!(is_generic_remote_capability(
            "app.rpc",
            &json!({"method": "command/exec"})
        ));
        assert!(!is_generic_remote_capability("turn.start", &json!({})));
    }

    #[test]
    fn unicode_delta_chunks_respect_byte_limit() {
        let value = "🙂".repeat(50);
        let chunks = utf8_chunks(&value, 17);
        assert!(chunks.iter().all(|chunk| chunk.len() <= 17));
        assert_eq!(chunks.concat(), value);
    }

    #[test]
    fn constant_time_comparison_checks_length_and_content() {
        assert!(constant_time_eq(b"abc", b"abc"));
        assert!(!constant_time_eq(b"abc", b"abd"));
        assert!(!constant_time_eq(b"abc", b"abcx"));
    }

    #[test]
    fn workspace_references_and_artifact_paths_cannot_escape() {
        let root = std::env::temp_dir().join(format!(
            "mellon-path-policy-{}-{}",
            std::process::id(),
            TEST_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let workspace = root.join("workspace");
        let staging = root.join("staging");
        let outside = root.join("outside.png");
        fs::create_dir_all(&workspace).unwrap();
        fs::create_dir_all(&staging).unwrap();
        fs::write(&outside, b"\x89PNG\r\n\x1a\nfixture").unwrap();
        let policy =
            PathPolicy::new([("opaque-workspace".into(), workspace.clone())], [staging]).unwrap();
        assert!(policy.resolve_workspace("../workspace").is_err());
        assert!(policy.resolve_workspace("/absolute/path").is_err());
        assert!(policy.resolve_workspace("unknown-workspace").is_err());
        assert_eq!(
            policy
                .validate_artifact_path(&fs::canonicalize(&workspace).unwrap(), &outside)
                .unwrap_err()
                .category(),
            "artifact_path_rejected"
        );
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn artifact_result_rejects_network_urls_and_bad_mime() {
        assert_eq!(
            decode_image_data_url("https://example.invalid/private.png")
                .unwrap_err()
                .category(),
            "artifact_url_rejected"
        );
        let (bytes, media_type) = decode_image_data_url(
            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2K7sAAAAASUVORK5CYII=",
        )
        .unwrap();
        assert_eq!(media_type, "image/png");
        assert_eq!(detected_image_mime(&bytes).unwrap(), "image/png");
    }
}
