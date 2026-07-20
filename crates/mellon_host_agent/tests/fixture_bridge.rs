use mellon_host_agent::app_server::{AppServerConfig, AppServerSupervisor};
use mellon_host_agent::bridge::{HostBridge, PathPolicy};
use mellon_host_agent::control_plane::{ArtifactPublisher, AttachmentFetcher};
use mellon_host_agent::protocol::{
    AckStatus, ArtifactReceipt, ArtifactUpload, AttachmentManifest, HostCommand, StagedAttachment,
};
use mellon_host_agent::store::StateStore;
use mellon_host_agent::{AgentError, AgentResult};
use serde_json::{Value, json};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

static TEST_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
struct TestServices {
    uploads: Vec<ArtifactUpload>,
}

impl AttachmentFetcher for TestServices {
    fn fetch_attachment(
        &mut self,
        _manifest: &AttachmentManifest,
        _staging_root: &Path,
    ) -> AgentResult<StagedAttachment> {
        Err(AgentError::new(
            "unexpected_attachment",
            "no fixture attachment expected",
        ))
    }
}

impl ArtifactPublisher for TestServices {
    fn publish_artifact(&mut self, artifact: &ArtifactUpload) -> AgentResult<ArtifactReceipt> {
        self.uploads.push(artifact.clone());
        Ok(ArtifactReceipt {
            id: format!("artifact-{}", self.uploads.len()),
            project_id: Some(artifact.project_id.clone()),
            thread_id: Some(artifact.thread_id.clone()),
            turn_id: Some(artifact.turn_id.clone()),
            item_id: artifact.item_id.clone(),
            media_type: Some(artifact.media_type.clone()),
            file_name: Some(artifact.file_name.clone()),
            size: Some(artifact.bytes.len() as u64),
            sha256: Some(artifact.sha256.clone()),
        })
    }
}

struct Harness {
    root: PathBuf,
    bridge: HostBridge,
    services: TestServices,
}

impl Harness {
    fn new(label: &str) -> Self {
        let root = std::env::temp_dir().join(format!(
            "mellon-host-fixture-{label}-{}-{}",
            std::process::id(),
            TEST_COUNTER.fetch_add(1, Ordering::Relaxed)
        ));
        let workspace = root.join("workspace");
        let staging = root.join("staging");
        let state = root.join("state");
        fs::create_dir_all(&workspace).unwrap();
        fs::create_dir_all(&staging).unwrap();
        fs::create_dir_all(&state).unwrap();
        let supervisor = AppServerSupervisor::start(AppServerConfig::fixture(env!(
            "CARGO_BIN_EXE_mellon-host-agent"
        )))
        .unwrap();
        let policy = PathPolicy::new([("workspace-alpha".into(), workspace)], [staging]).unwrap();
        let bridge = HostBridge::load(
            "host-fixture",
            supervisor,
            StateStore::new(&state).unwrap(),
            policy,
        )
        .unwrap();
        Self {
            root,
            bridge,
            services: TestServices::default(),
        }
    }

    fn command(
        &self,
        id: &str,
        kind: &str,
        thread_id: &str,
        turn_id: Option<&str>,
        payload: Value,
    ) -> HostCommand {
        HostCommand {
            protocol_version: "1.0".into(),
            command_id: id.into(),
            kind: kind.into(),
            idempotency_key: Some(id.into()),
            host_id: Some("host-fixture".into()),
            project_id: Some("project-fixture".into()),
            thread_id: Some(thread_id.into()),
            turn_id: turn_id.map(str::to_owned),
            item_id: None,
            created_at: Some("2026-07-20T00:00:00.000Z".into()),
            payload,
        }
    }

    fn start_turn(&mut self, id: &str, thread: &str, turn: &str, text: &str) -> AckStatus {
        let command = self.command(
            id,
            "startTurn",
            thread,
            Some(turn),
            json!({"workspaceRef": "workspace-alpha", "text": text}),
        );
        self.bridge
            .process_command_with_services(command, &mut self.services)
            .status
    }

    fn drain_until(&mut self, predicate: impl Fn(&HostBridge) -> bool) -> AgentResult<()> {
        for _ in 0..100 {
            match self
                .bridge
                .drain_app_server_with_publisher(&mut self.services)
            {
                Ok(_) => {}
                Err(error) => return Err(error),
            }
            if predicate(&self.bridge) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        Err(AgentError::new(
            "fixture_timeout",
            "fixture predicate timed out",
        ))
    }
}

impl Drop for Harness {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

#[test]
fn two_threads_are_independent_and_duplicate_start_is_idempotent() {
    let mut harness = Harness::new("independent");
    assert_eq!(
        harness.start_turn("command-1", "thread-one", "turn-one", "hello one"),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-one"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    assert_eq!(
        harness.start_turn("command-2", "thread-two", "turn-two", "hello two"),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-two"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    assert_ne!(
        harness.bridge.state().threads["thread-one"].codex_thread_id,
        harness.bridge.state().threads["thread-two"].codex_thread_id
    );
    let duplicate = harness.command(
        "command-2",
        "startTurn",
        "thread-two",
        Some("turn-two"),
        json!({"workspaceRef": "workspace-alpha", "text": "must not replay"}),
    );
    assert_eq!(
        harness
            .bridge
            .process_command_with_services(duplicate, &mut harness.services)
            .status,
        AckStatus::Succeeded
    );
    assert_eq!(harness.bridge.state().threads.len(), 2);
    assert_eq!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .filter(|event| event.kind == "thread.ready")
            .count(),
        2
    );
    harness.bridge.recover_after_agent_restart().unwrap();
    assert_eq!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .filter(|event| event.kind == "thread.reconciled")
            .count(),
        2
    );
}

#[test]
fn approval_targets_command_item_and_exact_host_binding() {
    let mut harness = Harness::new("approval");
    assert_eq!(
        harness.start_turn("command-approval", "thread-a", "turn-a", "[approval]"),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| !bridge.state().pending_approvals.is_empty())
        .unwrap();
    let pending = harness
        .bridge
        .state()
        .pending_approvals
        .values()
        .next()
        .unwrap()
        .clone();
    let started = harness
        .bridge
        .state()
        .outbox
        .iter()
        .find(|event| {
            event.kind == "item.started" && event.item_id.as_deref() == Some(&pending.item_id)
        })
        .unwrap();
    assert_eq!(
        started
            .payload
            .pointer("/item/type")
            .and_then(Value::as_str),
        Some("commandExecution")
    );
    let forged = harness.command(
        "command-forged",
        "resolveApproval",
        "thread-a",
        Some("turn-a"),
        json!({
            "approvalId": "control-approval-1",
            "actionDigest": "b".repeat(64),
            "hostApprovalId": pending.approval_id,
            "hostActionDigest": "0".repeat(64),
            "decision": "accept"
        }),
    );
    let forged_ack = harness
        .bridge
        .process_command_with_services(forged, &mut harness.services);
    assert_eq!(forged_ack.status, AckStatus::Rejected);
    assert_eq!(
        forged_ack.error_category.as_deref(),
        Some("forged_approval")
    );
    assert_eq!(harness.bridge.state().pending_approvals.len(), 1);
    let resolve = harness.command(
        "command-resolve",
        "resolveApproval",
        "thread-a",
        Some("turn-a"),
        json!({
            "approvalId": "control-approval-1",
            "actionDigest": "b".repeat(64),
            "hostApprovalId": pending.approval_id,
            "hostActionDigest": pending.action_digest,
            "decision": "accept"
        }),
    );
    let ack = harness
        .bridge
        .process_command_with_services(resolve, &mut harness.services);
    assert_eq!(ack.status, AckStatus::Succeeded);
    harness
        .drain_until(|bridge| bridge.state().threads["thread-a"].active_turn_id.is_none())
        .unwrap();
    let resolved = harness
        .bridge
        .state()
        .outbox
        .iter()
        .find(|event| event.kind == "approval.resolved")
        .unwrap();
    assert_eq!(resolved.payload["status"], "accepted");
    assert_eq!(resolved.payload["approvalId"], "control-approval-1");
}

#[test]
fn generated_data_url_becomes_validated_artifact_manifest() {
    let mut harness = Harness::new("artifact");
    assert_eq!(
        harness.start_turn("command-artifact", "thread-art", "turn-art", "[artifact]"),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    assert_eq!(harness.services.uploads.len(), 1);
    let upload = &harness.services.uploads[0];
    assert_eq!(upload.media_type, "image/png");
    assert!(upload.bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
    assert!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .any(|event| event.kind == "artifact.created")
    );
}

#[test]
fn app_server_crash_reconciles_active_turn_and_restarts() {
    let mut harness = Harness::new("crash");
    let generation = harness.bridge.app_server_generation();
    assert_eq!(
        harness.start_turn("command-crash", "thread-crash", "turn-crash", "[crash]"),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|_| false)
        .expect_err("fixture must terminate");
    assert_eq!(error.category(), "app_server_exited");
    assert!(harness.bridge.app_server_generation() > generation);
    let mapping = &harness.bridge.state().threads["thread-crash"];
    assert!(mapping.active_turn_id.is_none());
    assert_eq!(mapping.turns["turn-crash"].status, "failed");
}

#[test]
fn oversized_app_server_frame_fails_closed_and_reconciles() {
    let mut harness = Harness::new("oversized");
    assert_eq!(
        harness.start_turn(
            "command-oversized",
            "thread-large",
            "turn-large",
            "[oversized]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|_| false)
        .expect_err("oversized frame must stop the reader");
    assert_eq!(error.category(), "app_server_frame_too_large");
    assert_eq!(
        harness.bridge.state().threads["thread-large"].turns["turn-large"].status,
        "failed"
    );
}

#[test]
#[ignore = "requires MELLON_REAL_CODEX_BINARY pointing at the exact pinned Codex 0.144.6 binary"]
fn pinned_real_app_server_smoke() {
    let binary = std::env::var_os("MELLON_REAL_CODEX_BINARY")
        .expect("set MELLON_REAL_CODEX_BINARY for the ignored real smoke test");
    let mut supervisor = AppServerSupervisor::start(AppServerConfig::pinned(binary)).unwrap();
    assert!(supervisor.is_running());
}
