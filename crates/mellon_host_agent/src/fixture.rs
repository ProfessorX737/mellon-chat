//! Deterministic app-server fixture used by integration and fault-injection tests.
//! It implements only the typed surface the host bridge is allowed to use.

use crate::limits::MAX_APP_SERVER_FRAME_BYTES;
use crate::util::read_bounded_line;
use crate::{AgentError, AgentResult};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::{BufReader, Write};

#[derive(Debug, Clone)]
struct ActiveTurn {
    turn_id: String,
    item_id: String,
    item_type: String,
    item_completed: bool,
    approval_request_id: Option<String>,
}

#[derive(Default)]
struct FixtureState {
    initialized: bool,
    next_thread: u64,
    next_turn: u64,
    next_approval: u64,
    active: BTreeMap<String, ActiveTurn>,
}

pub fn run_fixture_app_server() -> AgentResult<()> {
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut reader = BufReader::new(stdin.lock());
    let mut writer = stdout.lock();
    let mut state = FixtureState::default();

    while let Some(line) = read_bounded_line(&mut reader, MAX_APP_SERVER_FRAME_BYTES)? {
        let frame: Value = serde_json::from_slice(&line).map_err(|error| {
            AgentError::new("fixture_invalid_json", format!("{:?}", error.classify()))
        })?;
        if frame.get("method").and_then(Value::as_str) == Some("initialized") {
            state.initialized = true;
            continue;
        }
        if frame.get("method").is_none() && frame.get("id").is_some() {
            handle_approval_response(&mut state, &mut writer, &frame)?;
            continue;
        }
        let Some(method) = frame.get("method").and_then(Value::as_str) else {
            continue;
        };
        let id = frame.get("id").cloned().unwrap_or(Value::Null);
        let params = frame.get("params").cloned().unwrap_or_else(|| json!({}));
        match method {
            "initialize" => {
                write_frame(
                    &mut writer,
                    &json!({
                        "id": id,
                        "result": {
                            "codexHome": "/fixture/codex-home",
                            "platformFamily": "unix",
                            "platformOs": "fixture",
                            "userAgent": "codex-cli/0.144.6 fixture"
                        }
                    }),
                )?;
            }
            "thread/start" => {
                require_initialized(&state, &mut writer, id.clone())?;
                state.next_thread += 1;
                let thread_id = format!(
                    "codex-thread-{}-{:04}",
                    std::process::id(),
                    state.next_thread
                );
                let thread = thread_value(&thread_id);
                write_frame(
                    &mut writer,
                    &json!({"id": id, "result": {"thread": thread, "model": "fixture", "modelProvider": "fixture", "cwd": params.get("cwd").cloned().unwrap_or(json!("/fixture")), "approvalPolicy": "on-request", "approvalsReviewer": "user", "sandbox": {"type": "workspaceWrite", "writableRoots": []}}}),
                )?;
                write_frame(
                    &mut writer,
                    &json!({"method": "thread/started", "params": {"thread": thread_value(&thread_id)}}),
                )?;
            }
            "thread/resume" => {
                require_initialized(&state, &mut writer, id.clone())?;
                let thread_id = params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .unwrap_or("missing-thread");
                write_frame(
                    &mut writer,
                    &json!({"id": id, "result": {"thread": thread_value(thread_id), "model": "fixture", "modelProvider": "fixture", "cwd": params.get("cwd").cloned().unwrap_or(json!("/fixture")), "approvalPolicy": "on-request", "approvalsReviewer": "user", "sandbox": {"type": "workspaceWrite", "writableRoots": []}}}),
                )?;
            }
            "thread/delete" => {
                require_initialized(&state, &mut writer, id.clone())?;
                let thread_id = params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .unwrap_or("missing-thread");
                state.active.remove(thread_id);
                write_frame(&mut writer, &json!({"id": id, "result": {}}))?;
            }
            "turn/start" => {
                require_initialized(&state, &mut writer, id.clone())?;
                let thread_id = params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .unwrap_or("missing-thread")
                    .to_owned();
                state.next_turn += 1;
                let turn_id = format!("codex-turn-{}-{:04}", std::process::id(), state.next_turn);
                let item_id = format!("item-{turn_id}");
                let marker = input_text(&params);
                let item_type = if marker.contains("[approval]") {
                    "commandExecution"
                } else if marker.contains("[artifact]") {
                    "imageGeneration"
                } else {
                    "agentMessage"
                };
                state.active.insert(
                    thread_id.clone(),
                    ActiveTurn {
                        turn_id: turn_id.clone(),
                        item_id: item_id.clone(),
                        item_type: item_type.into(),
                        item_completed: false,
                        approval_request_id: None,
                    },
                );
                write_frame(
                    &mut writer,
                    &json!({"id": id, "result": {"turn": turn_value(&turn_id, "inProgress", None)}}),
                )?;
                write_frame(
                    &mut writer,
                    &json!({"method": "turn/started", "params": {"threadId": thread_id, "turn": turn_value(&turn_id, "inProgress", None)}}),
                )?;
                write_frame(
                    &mut writer,
                    &json!({"method": "item/started", "params": {"threadId": thread_id, "turnId": turn_id, "item": fixture_item(&item_id, item_type, "inProgress")}}),
                )?;
                if marker.contains("[crash]") {
                    writer
                        .flush()
                        .map_err(|error| AgentError::io("fixture_flush_failed", error))?;
                    return Ok(());
                }
                if marker.contains("[oversized]") {
                    let oversized = "x".repeat(MAX_APP_SERVER_FRAME_BYTES + 128);
                    write_frame(
                        &mut writer,
                        &json!({"method": "item/agentMessage/delta", "params": {"threadId": thread_id, "turnId": turn_id, "itemId": item_id, "delta": oversized}}),
                    )?;
                    continue;
                }
                if marker.contains("[approval]") {
                    state.next_approval += 1;
                    let approval_id = format!(
                        "fixture-approval-{}-{:04}",
                        std::process::id(),
                        state.next_approval
                    );
                    if let Some(active) = state.active.get_mut(&thread_id) {
                        active.approval_request_id = Some(approval_id.clone());
                    }
                    write_frame(
                        &mut writer,
                        &json!({
                            "id": approval_id,
                            "method": "item/commandExecution/requestApproval",
                            "params": {
                                "threadId": thread_id,
                                "turnId": turn_id,
                                "itemId": item_id,
                                "startedAtMs": 1,
                                "environmentId": null,
                                "command": "printf fixture",
                                "cwd": "/fixture",
                                "commandActions": []
                            }
                        }),
                    )?;
                    continue;
                }
                if marker.contains("[artifact]") {
                    let item = json!({
                        "id": item_id,
                        "type": "imageGeneration",
                        "status": "completed",
                        "revisedPrompt": null,
                        "result": if marker.contains("[invalid-artifact]") {
                            "data:image/png;base64,not-canonical"
                        } else {
                            "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2K7sAAAAASUVORK5CYII="
                        }
                    });
                    write_frame(
                        &mut writer,
                        &json!({"method": "item/completed", "params": {"threadId": thread_id, "turnId": turn_id, "item": item}}),
                    )?;
                    if let Some(active) = state.active.get_mut(&thread_id) {
                        active.item_completed = true;
                    }
                    complete_turn(&mut state, &mut writer, &thread_id, "completed", None)?;
                    continue;
                }
                if marker.contains("[interruptible]") {
                    write_delta(&mut writer, &thread_id, &turn_id, &item_id, "working")?;
                    continue;
                }
                if marker.contains("[fail]") {
                    complete_turn(
                        &mut state,
                        &mut writer,
                        &thread_id,
                        "failed",
                        Some("fixture_failure"),
                    )?;
                    continue;
                }
                write_delta(
                    &mut writer,
                    &thread_id,
                    &turn_id,
                    &item_id,
                    "fixture response",
                )?;
                complete_turn(&mut state, &mut writer, &thread_id, "completed", None)?;
            }
            "turn/steer" => {
                require_initialized(&state, &mut writer, id.clone())?;
                let thread_id = params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .unwrap_or("missing-thread");
                let expected_turn = params
                    .get("expectedTurnId")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                let Some(active) = state.active.get(thread_id) else {
                    write_rpc_error(&mut writer, id, -32001, "no_active_turn")?;
                    continue;
                };
                if active.turn_id != expected_turn {
                    write_rpc_error(&mut writer, id, -32002, "active_turn_mismatch")?;
                    continue;
                }
                let turn_id = active.turn_id.clone();
                let item_id = active.item_id.clone();
                write_frame(
                    &mut writer,
                    &json!({"id": id, "result": {"turnId": turn_id}}),
                )?;
                write_delta(&mut writer, thread_id, &turn_id, &item_id, "steered")?;
            }
            "turn/interrupt" => {
                require_initialized(&state, &mut writer, id.clone())?;
                let thread_id = params
                    .get("threadId")
                    .and_then(Value::as_str)
                    .unwrap_or("missing-thread")
                    .to_owned();
                let expected_turn = params
                    .get("turnId")
                    .and_then(Value::as_str)
                    .unwrap_or_default();
                let matches = state
                    .active
                    .get(&thread_id)
                    .is_some_and(|active| active.turn_id == expected_turn);
                if !matches {
                    write_rpc_error(&mut writer, id, -32002, "active_turn_mismatch")?;
                    continue;
                }
                write_frame(&mut writer, &json!({"id": id, "result": {}}))?;
                complete_turn(&mut state, &mut writer, &thread_id, "interrupted", None)?;
            }
            _ => write_rpc_error(&mut writer, id, -32601, "method_not_found")?,
        }
    }
    Ok(())
}

fn require_initialized(
    state: &FixtureState,
    writer: &mut impl Write,
    id: Value,
) -> AgentResult<()> {
    if state.initialized {
        Ok(())
    } else {
        write_rpc_error(writer, id, -32000, "not_initialized")?;
        Err(AgentError::new(
            "fixture_not_initialized",
            "initialized notification was not received",
        ))
    }
}

fn handle_approval_response(
    state: &mut FixtureState,
    writer: &mut impl Write,
    frame: &Value,
) -> AgentResult<()> {
    let Some(request_id) = frame.get("id").and_then(Value::as_str) else {
        return Ok(());
    };
    let thread_id = state.active.iter().find_map(|(thread_id, active)| {
        (active.approval_request_id.as_deref() == Some(request_id)).then(|| thread_id.clone())
    });
    let Some(thread_id) = thread_id else {
        return Ok(());
    };
    let decision = frame
        .get("result")
        .and_then(|result| result.get("decision"))
        .and_then(Value::as_str)
        .unwrap_or("decline");
    if let Some(active) = state.active.get(&thread_id) {
        write_frame(
            writer,
            &json!({
                "method": "item/completed",
                "params": {
                    "threadId": thread_id,
                    "turnId": active.turn_id,
                    "item": {
                        "id": active.item_id,
                        "type": "commandExecution",
                        "command": "printf fixture",
                        "cwd": "/fixture",
                        "status": if decision == "accept" { "completed" } else { "declined" },
                        "aggregatedOutput": if decision == "accept" { "approved" } else { "declined" },
                        "exitCode": if decision == "accept" { json!(0) } else { Value::Null },
                        "durationMs": 1
                    }
                }
            }),
        )?;
    }
    if let Some(active) = state.active.get_mut(&thread_id) {
        active.item_completed = true;
    }
    complete_turn(state, writer, &thread_id, "completed", None)
}

fn complete_turn(
    state: &mut FixtureState,
    writer: &mut impl Write,
    thread_id: &str,
    status: &str,
    error_category: Option<&str>,
) -> AgentResult<()> {
    let Some(active) = state.active.remove(thread_id) else {
        return Ok(());
    };
    if !active.item_completed {
        write_frame(
            writer,
            &json!({"method": "item/completed", "params": {"threadId": thread_id, "turnId": active.turn_id, "item": fixture_item(&active.item_id, &active.item_type, status)}}),
        )?;
    }
    write_frame(
        writer,
        &json!({"method": "turn/completed", "params": {"threadId": thread_id, "turn": turn_value(&active.turn_id, status, error_category)}}),
    )
}

fn fixture_item(item_id: &str, item_type: &str, status: &str) -> Value {
    match item_type {
        "commandExecution" => json!({
            "id": item_id,
            "type": "commandExecution",
            "command": "printf fixture",
            "cwd": "/fixture",
            "status": status,
            "aggregatedOutput": "",
            "exitCode": null,
            "durationMs": null
        }),
        "imageGeneration" => json!({
            "id": item_id,
            "type": "imageGeneration",
            "status": status,
            "revisedPrompt": null,
            "result": ""
        }),
        _ => json!({"id": item_id, "type": "agentMessage", "text": "fixture response"}),
    }
}

fn write_delta(
    writer: &mut impl Write,
    thread_id: &str,
    turn_id: &str,
    item_id: &str,
    delta: &str,
) -> AgentResult<()> {
    write_frame(
        writer,
        &json!({"method": "item/agentMessage/delta", "params": {"threadId": thread_id, "turnId": turn_id, "itemId": item_id, "delta": delta}}),
    )
}

fn write_rpc_error(
    writer: &mut impl Write,
    id: Value,
    code: i64,
    message: &str,
) -> AgentResult<()> {
    write_frame(
        writer,
        &json!({"id": id, "error": {"code": code, "message": message}}),
    )
}

fn write_frame(writer: &mut impl Write, value: &Value) -> AgentResult<()> {
    serde_json::to_writer(&mut *writer, value)?;
    writer
        .write_all(b"\n")
        .and_then(|_| writer.flush())
        .map_err(|error| AgentError::io("fixture_write_failed", error))
}

fn input_text(params: &Value) -> String {
    params
        .get("input")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|input| input.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|input| input.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n")
}

fn thread_value(thread_id: &str) -> Value {
    json!({
        "id": thread_id,
        "preview": "",
        "ephemeral": false,
        "modelProvider": "fixture",
        "createdAt": 1,
        "updatedAt": 1,
        "status": {"type": "idle"},
        "path": "/fixture/thread.jsonl",
        "cwd": "/fixture",
        "cliVersion": "0.144.6",
        "source": "appServer",
        "agentNickname": null,
        "agentRole": null,
        "gitInfo": null,
        "name": null,
        "turns": []
    })
}

fn turn_value(turn_id: &str, status: &str, error_category: Option<&str>) -> Value {
    json!({
        "id": turn_id,
        "items": [],
        "itemsView": "full",
        "status": status,
        "error": error_category.map(|category| json!({
            "message": "fixture turn failed",
            "codexErrorInfo": category,
            "additionalDetails": null
        })),
        "startedAt": 1,
        "completedAt": if status == "inProgress" { Value::Null } else { json!(2) },
        "durationMs": if status == "inProgress" { Value::Null } else { json!(1) }
    })
}
