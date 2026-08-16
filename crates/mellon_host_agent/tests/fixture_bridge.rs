use mellon_host_agent::app_server::{AppServerConfig, AppServerSupervisor};
use mellon_host_agent::bridge::{HostBridge, PathPolicy};
use mellon_host_agent::control_plane::{ArtifactPublisher, AttachmentFetcher, ControlPlane};
use mellon_host_agent::limits::MAX_PENDING_ARTIFACTS;
use mellon_host_agent::protocol::{
    AckStatus, ArtifactReceipt, ArtifactUpload, AttachmentManifest, CommandAck, HostCommand,
    HostEvent, StagedAttachment,
};
use mellon_host_agent::store::{CompletedArtifact, StateStore};
use mellon_host_agent::{AgentError, AgentResult};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

static TEST_COUNTER: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, PartialEq, Eq)]
enum ServiceAction {
    Events(Vec<String>),
    Artifact(String),
}

#[derive(Default)]
struct TestServices {
    uploads: Vec<ArtifactUpload>,
    remote_artifacts: BTreeMap<String, (ArtifactUpload, ArtifactReceipt)>,
    sent_events: Vec<HostEvent>,
    actions: Vec<ServiceAction>,
    fail_next_event_send: bool,
    event_send_attempts: usize,
    artifact_attempts: usize,
    fail_next_artifact_after_commit: bool,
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
        self.actions.push(ServiceAction::Artifact(
            artifact.item_id.clone().unwrap_or_default(),
        ));
        self.artifact_attempts += 1;
        self.uploads.push(artifact.clone());
        let receipt = if let Some((existing, receipt)) =
            self.remote_artifacts.get(&artifact.idempotency_key)
        {
            if !same_upload(existing, artifact) {
                return Err(AgentError::new(
                    "fixture_artifact_idempotency_conflict",
                    "artifact key was reused with different bytes or bindings",
                ));
            }
            receipt.clone()
        } else {
            let receipt = ArtifactReceipt {
                id: format!("artifact-{}", self.remote_artifacts.len() + 1),
                project_id: Some(artifact.project_id.clone()),
                thread_id: Some(artifact.thread_id.clone()),
                turn_id: Some(artifact.turn_id.clone()),
                item_id: artifact.item_id.clone(),
                media_type: Some(artifact.media_type.clone()),
                file_name: Some(artifact.file_name.clone()),
                size: Some(artifact.bytes.len() as u64),
                sha256: Some(artifact.sha256.clone()),
            };
            self.remote_artifacts.insert(
                artifact.idempotency_key.clone(),
                (artifact.clone(), receipt.clone()),
            );
            receipt
        };
        if std::mem::take(&mut self.fail_next_artifact_after_commit) {
            return Err(AgentError::new(
                "fixture_artifact_timeout",
                "injected timeout after the remote artifact commit",
            ));
        }
        Ok(receipt)
    }
}

fn same_upload(left: &ArtifactUpload, right: &ArtifactUpload) -> bool {
    left.idempotency_key == right.idempotency_key
        && left.project_id == right.project_id
        && left.thread_id == right.thread_id
        && left.turn_id == right.turn_id
        && left.item_id == right.item_id
        && left.media_type == right.media_type
        && left.file_name == right.file_name
        && left.kind == right.kind
        && left.sha256 == right.sha256
        && left.bytes == right.bytes
}

impl ControlPlane for TestServices {
    fn poll_commands(&mut self) -> AgentResult<Vec<HostCommand>> {
        Ok(Vec::new())
    }

    fn acknowledge(&mut self, _ack: &CommandAck) -> AgentResult<()> {
        Ok(())
    }

    fn send_events(&mut self, events: &[HostEvent]) -> AgentResult<()> {
        self.event_send_attempts += 1;
        if std::mem::take(&mut self.fail_next_event_send) {
            return Err(AgentError::new(
                "fixture_event_send_failed",
                "injected event send failure",
            ));
        }
        self.actions.push(ServiceAction::Events(
            events.iter().map(|event| event.kind.clone()).collect(),
        ));
        self.sent_events.extend_from_slice(events);
        Ok(())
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
            self.bridge.retry_pending_artifacts(&mut self.services)?;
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

    fn reload_bridge(&mut self) -> AgentResult<()> {
        let supervisor = AppServerSupervisor::start(AppServerConfig::fixture(env!(
            "CARGO_BIN_EXE_mellon-host-agent"
        )))?;
        let policy = PathPolicy::new(
            [("workspace-alpha".into(), self.root.join("workspace"))],
            [self.root.join("staging")],
        )?;
        self.bridge = HostBridge::load(
            "host-fixture",
            supervisor,
            StateStore::new(self.root.join("state"))?,
            policy,
        )?;
        Ok(())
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
fn permanent_delete_removes_the_codex_thread_and_durable_host_mapping() {
    let mut harness = Harness::new("delete-thread");
    assert_eq!(
        harness.start_turn(
            "command-delete-start",
            "thread-delete",
            "turn-delete",
            "finish before deletion"
        ),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-delete"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    let codex_thread_id = harness.bridge.state().threads["thread-delete"]
        .codex_thread_id
        .clone();
    let delete = harness.command(
        "command-delete-thread",
        "deleteThread",
        "thread-delete",
        None,
        json!({"codexThreadId": codex_thread_id}),
    );
    let ack = harness
        .bridge
        .process_command_with_services(delete, &mut harness.services);
    assert_eq!(ack.status, AckStatus::Succeeded);
    assert!(!harness.bridge.state().threads.contains_key("thread-delete"));
    assert!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .all(|event| event.thread_id.as_deref() != Some("thread-delete"))
    );
    harness.reload_bridge().unwrap();
    assert!(!harness.bridge.state().threads.contains_key("thread-delete"));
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
    let artifact_action = harness
        .services
        .actions
        .iter()
        .position(|action| matches!(action, ServiceAction::Artifact(_)))
        .expect("artifact upload action");
    assert!(harness.services.actions[..artifact_action].iter().any(
        |action| matches!(action, ServiceAction::Events(kinds) if kinds.iter().any(|kind| kind == "item.completed"))
    ));
    let completed = harness
        .services
        .sent_events
        .iter()
        .find(|event| event.kind == "item.completed")
        .expect("completed item prerequisite");
    assert_eq!(completed.thread_id.as_deref(), Some("thread-art"));
    assert_eq!(completed.turn_id.as_deref(), Some("turn-art"));
    assert!(matches!(
        &harness.services.actions[artifact_action],
        ServiceAction::Artifact(item_id) if Some(item_id.as_str()) == completed.item_id.as_deref()
    ));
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
fn invalid_generated_artifact_becomes_an_explicit_error_without_stopping_host() {
    let mut harness = Harness::new("artifact-invalid");
    assert_eq!(
        harness.start_turn(
            "command-artifact-invalid",
            "thread-art-invalid",
            "turn-art-invalid",
            "[artifact] [invalid-artifact]"
        ),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-invalid"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    assert!(harness.bridge.state().pending_artifacts.is_empty());
    assert!(harness.services.uploads.is_empty());
    let failed_item = harness
        .bridge
        .state()
        .outbox
        .iter()
        .find(|event| {
            event.kind == "item.completed"
                && event.thread_id.as_deref() == Some("thread-art-invalid")
        })
        .expect("durable failed image item");
    assert_eq!(failed_item.payload["item"]["artifactPending"], false);
    assert_eq!(failed_item.payload["item"]["status"], "failed");
    assert_eq!(
        failed_item.payload["item"]["artifactErrorCategory"],
        "invalid_artifact_base64"
    );
    assert!(harness.bridge.state().outbox.iter().any(|event| {
        event.kind == "turn.terminal" && event.thread_id.as_deref() == Some("thread-art-invalid")
    }));

    assert_eq!(
        harness.start_turn(
            "command-after-invalid-artifact",
            "thread-after-invalid-artifact",
            "turn-after-invalid-artifact",
            "host still healthy"
        ),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-after-invalid-artifact"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
}

#[test]
fn full_artifact_backlog_rejects_new_turns_until_it_drains() {
    let mut harness = Harness::new("artifact-backpressure");
    for index in 0..MAX_PENDING_ARTIFACTS {
        let thread = format!("thread-backlog-{index}");
        let turn = format!("turn-backlog-{index}");
        assert_eq!(
            harness.start_turn(
                &format!("command-backlog-{index}"),
                &thread,
                &turn,
                "[artifact]"
            ),
            AckStatus::Succeeded
        );
        for _ in 0..100 {
            harness
                .bridge
                .drain_app_server_with_publisher(&mut harness.services)
                .unwrap();
            if harness.bridge.state().threads[&thread]
                .active_turn_id
                .is_none()
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(
            harness.bridge.state().threads[&thread]
                .active_turn_id
                .is_none()
        );
    }
    assert_eq!(
        harness.bridge.state().pending_artifacts.len(),
        MAX_PENDING_ARTIFACTS
    );
    let rejected = harness.start_turn(
        "command-backlog-rejected",
        "thread-backlog-rejected",
        "turn-backlog-rejected",
        "must wait",
    );
    assert_eq!(rejected, AckStatus::Rejected);
}

#[test]
fn artifact_prerequisites_remain_durable_when_event_send_fails() {
    let mut harness = Harness::new("artifact-send-failure");
    harness.services.fail_next_event_send = true;
    assert_eq!(
        harness.start_turn(
            "command-artifact-failure",
            "thread-art-failure",
            "turn-art-failure",
            "[artifact]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-failure"]
                .active_turn_id
                .is_none()
        })
        .expect_err("injected prerequisite send must stop artifact publication");
    assert_eq!(error.category(), "fixture_event_send_failed");
    assert_eq!(harness.services.event_send_attempts, 1);
    assert!(harness.services.uploads.is_empty());
    let pending_ids: Vec<_> = harness
        .bridge
        .state()
        .outbox
        .iter()
        .map(|event| event.event_id.clone())
        .collect();
    assert!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .any(|event| event.kind == "item.completed")
    );
    let persisted = StateStore::new(harness.root.join("state"))
        .unwrap()
        .load()
        .unwrap();
    assert_eq!(
        persisted
            .outbox
            .iter()
            .map(|event| event.event_id.clone())
            .collect::<Vec<_>>(),
        pending_ids
    );

    while harness.bridge.flush_outbox(&mut harness.services).unwrap() != 0 {}
    assert!(harness.bridge.state().outbox.is_empty());
    assert!(harness.services.sent_events.iter().any(|event| {
        event.kind == "item.completed" && event.thread_id.as_deref() == Some("thread-art-failure")
    }));
    assert_eq!(
        harness
            .bridge
            .retry_pending_artifacts(&mut harness.services)
            .unwrap(),
        1
    );
    assert_eq!(harness.services.uploads.len(), 1);
    assert!(harness.bridge.state().pending_artifacts.is_empty());
}

#[test]
fn artifact_timeout_after_remote_commit_recovers_once_after_host_restart() {
    let mut harness = Harness::new("artifact-timeout-restart");
    harness.services.fail_next_artifact_after_commit = true;
    assert_eq!(
        harness.start_turn(
            "command-artifact-timeout",
            "thread-art-timeout",
            "turn-art-timeout",
            "[artifact]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-timeout"]
                .active_turn_id
                .is_none()
        })
        .expect_err("the first artifact response is intentionally lost");
    assert_eq!(error.category(), "fixture_artifact_timeout");
    assert_eq!(harness.services.artifact_attempts, 1);
    assert_eq!(harness.services.remote_artifacts.len(), 1);
    assert_eq!(harness.bridge.state().pending_artifacts.len(), 1);
    assert!(harness.bridge.state().completed_artifacts.is_empty());
    assert!(
        !harness
            .bridge
            .state()
            .outbox
            .iter()
            .any(|event| event.kind == "artifact.created")
    );

    let state_text = fs::read_to_string(harness.root.join("state/host-state.json")).unwrap();
    assert!(!state_text.contains("data:image"));
    assert!(!state_text.contains("contentBase64"));
    assert!(!state_text.contains(".bin"));
    assert_eq!(
        fs::read_dir(harness.root.join("state/pending-artifacts"))
            .unwrap()
            .count(),
        1
    );

    harness.reload_bridge().unwrap();
    assert_eq!(
        harness
            .bridge
            .retry_pending_artifacts(&mut harness.services)
            .unwrap(),
        1
    );
    assert_eq!(harness.services.artifact_attempts, 2);
    assert_eq!(harness.services.remote_artifacts.len(), 1);
    assert!(harness.bridge.state().pending_artifacts.is_empty());
    assert_eq!(harness.bridge.state().completed_artifacts.len(), 1);
    assert_eq!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .filter(|event| event.kind == "artifact.created")
            .count(),
        1
    );
    assert_eq!(
        fs::read_dir(harness.root.join("state/pending-artifacts"))
            .unwrap()
            .count(),
        0
    );
    assert_eq!(
        harness
            .bridge
            .retry_pending_artifacts(&mut harness.services)
            .unwrap(),
        0
    );
    assert_eq!(harness.services.artifact_attempts, 2);
}

#[test]
fn orphaned_self_describing_artifact_is_recovered_after_state_write_crash_gap() {
    let mut harness = Harness::new("artifact-envelope-recovery");
    harness.services.fail_next_event_send = true;
    assert_eq!(
        harness.start_turn(
            "command-artifact-envelope",
            "thread-art-envelope",
            "turn-art-envelope",
            "[artifact]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-envelope"]
                .active_turn_id
                .is_none()
        })
        .expect_err("the prerequisite event send is intentionally lost");
    assert_eq!(error.category(), "fixture_event_send_failed");
    assert_eq!(harness.bridge.state().pending_artifacts.len(), 1);
    assert!(harness.services.remote_artifacts.is_empty());

    // Model a kill after the envelope fsync but before the queue metadata was made durable.
    let store = StateStore::new(harness.root.join("state")).unwrap();
    let mut pre_envelope_state = store.load().unwrap();
    pre_envelope_state.pending_artifacts.clear();
    let staged_item = pre_envelope_state
        .outbox
        .iter_mut()
        .find(|event| {
            event.kind == "item.completed"
                && event.thread_id.as_deref() == Some("thread-art-envelope")
        })
        .unwrap()
        .payload
        .get_mut("item")
        .and_then(Value::as_object_mut)
        .unwrap();
    staged_item.insert("artifactPending".into(), Value::Bool(false));
    staged_item.insert("status".into(), Value::String("staging".into()));
    staged_item.insert(
        "artifactErrorCategory".into(),
        Value::String("artifact_stage_incomplete".into()),
    );
    store.save(&pre_envelope_state).unwrap();

    harness.reload_bridge().unwrap();
    assert_eq!(harness.bridge.state().pending_artifacts.len(), 1);
    assert_eq!(store.load().unwrap().pending_artifacts.len(), 1);
    let recovered_item = harness
        .bridge
        .state()
        .outbox
        .iter()
        .find(|event| {
            event.kind == "item.completed"
                && event.thread_id.as_deref() == Some("thread-art-envelope")
        })
        .unwrap();
    assert_eq!(recovered_item.payload["item"]["artifactPending"], true);
    assert_eq!(recovered_item.payload["item"]["status"], "completed");
    assert!(
        recovered_item.payload["item"]
            .get("artifactErrorCategory")
            .is_none()
    );
    while harness.bridge.flush_outbox(&mut harness.services).unwrap() != 0 {}
    assert_eq!(
        harness
            .bridge
            .retry_pending_artifacts(&mut harness.services)
            .unwrap(),
        1
    );
    assert_eq!(harness.services.remote_artifacts.len(), 1);
    assert!(harness.bridge.state().pending_artifacts.is_empty());
    assert_eq!(
        harness
            .bridge
            .state()
            .outbox
            .iter()
            .filter(|event| event.kind == "artifact.created")
            .count(),
        1
    );
}

#[test]
fn incomplete_pending_artifact_temp_file_is_discarded_on_restart() {
    let mut harness = Harness::new("artifact-temp-cleanup");
    let root = harness.root.join("state/pending-artifacts");
    let temp = root.join(format!(
        ".pending-artifact-{}.bin.999.1.tmp",
        "a".repeat(64)
    ));
    fs::write(&temp, b"truncated envelope").unwrap();
    assert!(temp.exists());

    harness.reload_bridge().unwrap();
    assert!(!temp.exists());
    assert!(harness.bridge.state().pending_artifacts.is_empty());
}

#[cfg(unix)]
#[test]
fn completed_artifact_tombstone_removes_redundant_symlink_without_parsing_target() {
    use std::os::unix::fs::symlink;

    let mut harness = Harness::new("artifact-completed-symlink");
    harness.services.fail_next_artifact_after_commit = true;
    assert_eq!(
        harness.start_turn(
            "command-artifact-completed-symlink",
            "thread-art-completed-symlink",
            "turn-art-completed-symlink",
            "[artifact]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-completed-symlink"]
                .active_turn_id
                .is_none()
        })
        .expect_err("first artifact response is intentionally lost");
    assert_eq!(error.category(), "fixture_artifact_timeout");
    let key = harness
        .bridge
        .state()
        .pending_artifacts
        .keys()
        .next()
        .unwrap()
        .clone();
    let pending_path = harness
        .root
        .join("state/pending-artifacts")
        .join(format!("{key}.bin"));
    let sentinel = harness.root.join("completed-artifact-sentinel");
    fs::write(&sentinel, b"remote commit is authoritative").unwrap();

    let store = StateStore::new(harness.root.join("state")).unwrap();
    let mut completed_state = store.load().unwrap();
    completed_state.record_completed_artifact(
        key.clone(),
        CompletedArtifact {
            artifact_id: "artifact-1".into(),
            announcement_event_id: "host-fixture-completed-artifact".into(),
            completed_at_ms: 1,
        },
    );
    store.save(&completed_state).unwrap();
    fs::remove_file(&pending_path).unwrap();
    symlink(&sentinel, &pending_path).unwrap();

    harness.reload_bridge().unwrap();
    assert!(harness.bridge.state().pending_artifacts.is_empty());
    assert!(
        harness
            .bridge
            .state()
            .completed_artifacts
            .contains_key(&key)
    );
    assert!(!pending_path.exists());
    assert_eq!(
        fs::read(&sentinel).unwrap(),
        b"remote commit is authoritative"
    );
}

#[cfg(unix)]
#[test]
fn pending_artifact_symlink_is_rejected_without_touching_its_target() {
    use std::os::unix::fs::symlink;

    let mut harness = Harness::new("artifact-symlink");
    harness.services.fail_next_artifact_after_commit = true;
    assert_eq!(
        harness.start_turn(
            "command-artifact-symlink",
            "thread-art-symlink",
            "turn-art-symlink",
            "[artifact]"
        ),
        AckStatus::Succeeded
    );
    let error = harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-art-symlink"]
                .active_turn_id
                .is_none()
        })
        .expect_err("the first artifact response is intentionally lost");
    assert_eq!(error.category(), "fixture_artifact_timeout");
    let key = harness
        .bridge
        .state()
        .pending_artifacts
        .keys()
        .next()
        .unwrap()
        .clone();
    let pending = harness
        .root
        .join("state/pending-artifacts")
        .join(format!("{key}.bin"));
    let sentinel = harness.root.join("external-sentinel");
    fs::write(&sentinel, b"must remain untouched").unwrap();
    fs::remove_file(&pending).unwrap();
    symlink(&sentinel, &pending).unwrap();

    let supervisor = AppServerSupervisor::start(AppServerConfig::fixture(env!(
        "CARGO_BIN_EXE_mellon-host-agent"
    )))
    .unwrap();
    let policy = PathPolicy::new(
        [("workspace-alpha".into(), harness.root.join("workspace"))],
        [harness.root.join("staging")],
    )
    .unwrap();
    let load_error = match HostBridge::load(
        "host-fixture",
        supervisor,
        StateStore::new(harness.root.join("state")).unwrap(),
        policy,
    ) {
        Ok(_) => panic!("symlinked pending artifact must fail closed"),
        Err(error) => error,
    };
    assert_eq!(load_error.category(), "unsafe_pending_artifact_file");
    assert_eq!(fs::read(&sentinel).unwrap(), b"must remain untouched");
    assert_eq!(harness.services.artifact_attempts, 1);
}

#[test]
fn app_server_crash_reconciles_active_turn_and_restarts() {
    let mut harness = Harness::new("crash");
    let generation = harness.bridge.app_server_generation();
    assert_eq!(
        harness.start_turn("command-crash", "thread-crash", "turn-crash", "[crash]"),
        AckStatus::Succeeded
    );
    let original_codex_thread_id = harness.bridge.state().threads["thread-crash"]
        .codex_thread_id
        .clone();
    let original_codex_turn_id = harness.bridge.state().threads["thread-crash"].turns["turn-crash"]
        .codex_turn_id
        .clone();
    let error = harness
        .drain_until(|_| false)
        .expect_err("fixture must terminate");
    assert_eq!(error.category(), "app_server_exited");
    assert!(harness.bridge.app_server_generation() > generation);
    let mapping = &harness.bridge.state().threads["thread-crash"];
    assert!(mapping.active_turn_id.is_none());
    assert_eq!(mapping.turns["turn-crash"].status, "failed");
    assert_eq!(mapping.codex_thread_id, original_codex_thread_id);
    assert_eq!(
        mapping.turns["turn-crash"].codex_turn_id,
        original_codex_turn_id
    );

    assert_eq!(
        harness.start_turn(
            "command-after-crash",
            "thread-after-crash",
            "turn-after-crash",
            "hello after restart"
        ),
        AckStatus::Succeeded
    );
    harness
        .drain_until(|bridge| {
            bridge.state().threads["thread-after-crash"]
                .active_turn_id
                .is_none()
        })
        .unwrap();
    let restarted = &harness.bridge.state().threads["thread-after-crash"];
    assert_ne!(restarted.codex_thread_id, original_codex_thread_id);
    assert_ne!(
        restarted.turns["turn-after-crash"].codex_turn_id,
        original_codex_turn_id
    );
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
