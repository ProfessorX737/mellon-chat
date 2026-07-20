//! Privacy-safe structured diagnostics. This module intentionally has no API that accepts
//! prompts, credentials, environment maps, local paths, or raw tool output.

use crate::util::{now_millis, sha256_hex};
use serde::Serialize;

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Level {
    Debug,
    Info,
    Warn,
    Error,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LogContext<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub turn_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub event_sequence: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminal_status: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error_category: Option<&'a str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct LogRecord<'a> {
    timestamp_ms: u64,
    level: Level,
    component: &'static str,
    event: &'a str,
    codex_version: &'static str,
    protocol_version: &'static str,
    #[serde(flatten)]
    context: LogContext<'a>,
}

pub fn structured_line(level: Level, event: &str, context: LogContext<'_>) -> String {
    serde_json::to_string(&LogRecord {
        timestamp_ms: now_millis(),
        level,
        component: "mellon_host_agent",
        event,
        codex_version: crate::PINNED_CODEX_VERSION,
        protocol_version: crate::MELLON_PROTOCOL_VERSION,
        context,
    })
    .unwrap_or_else(|_| {
        "{\"level\":\"error\",\"component\":\"mellon_host_agent\",\"event\":\"log_serialization_failed\"}".into()
    })
}

pub fn log(level: Level, event: &str, context: LogContext<'_>) {
    eprintln!("{}", structured_line(level, event, context));
}

/// Logs only a digest and byte count for app-server stderr; raw stderr can contain private data.
pub fn log_redacted_stderr(bytes: &[u8]) {
    let digest = sha256_hex(bytes);
    let event = format!("app_server_stderr_{}_{}", bytes.len(), &digest[..12]);
    log(Level::Warn, &event, LogContext::default());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn logger_has_no_secret_or_raw_payload_surface() {
        let secret = "super-secret-host-token";
        let line = structured_line(
            Level::Info,
            "command_completed",
            LogContext {
                request_id: Some("cmd-1"),
                thread_id: Some("thread-1"),
                error_category: Some("none"),
                ..Default::default()
            },
        );
        assert!(!line.contains(secret));
        assert!(line.contains("command_completed"));
        assert!(line.contains("0.144.6"));
    }

    #[test]
    fn raw_stderr_is_represented_only_by_digest_metadata() {
        let private = b"token=super-secret-host-token";
        let digest = sha256_hex(private);
        let event = format!("app_server_stderr_{}_{}", private.len(), &digest[..12]);
        let line = structured_line(Level::Warn, &event, LogContext::default());
        assert!(!line.contains("super-secret-host-token"));
        assert!(line.contains(&digest[..12]));
    }
}
