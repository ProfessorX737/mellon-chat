use crate::limits::{
    APP_SERVER_FRAME_QUEUE_CAPACITY, MAX_APP_SERVER_DRAIN_FRAMES, MAX_APP_SERVER_FRAME_BYTES,
    MAX_APP_SERVER_REQUEST_BYTES, MAX_APP_SERVER_SIDE_FRAME_BYTES, MAX_APP_SERVER_SIDE_FRAMES,
    MAX_STDERR_BYTES,
};
use crate::logging::log_redacted_stderr;
use crate::util::{read_bounded_line, read_bounded_to_end};
use crate::{AGENT_VERSION, AgentError, AgentResult, PINNED_CODEX_SHA256, PINNED_CODEX_VERSION};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::{BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};

const ALLOWED_CLIENT_METHODS: &[&str] = &[
    "thread/start",
    "thread/resume",
    "thread/delete",
    "turn/start",
    "turn/steer",
    "turn/interrupt",
];

#[derive(Debug, Clone)]
pub struct AppServerConfig {
    pub binary: PathBuf,
    pub arguments: Vec<String>,
    pub expected_version: Option<String>,
    pub expected_sha256: Option<String>,
    pub max_frame_bytes: usize,
    pub request_timeout: Duration,
}

impl AppServerConfig {
    pub fn pinned(binary: impl Into<PathBuf>) -> Self {
        Self {
            binary: binary.into(),
            arguments: vec!["app-server".into(), "--listen".into(), "stdio://".into()],
            expected_version: Some(PINNED_CODEX_VERSION.into()),
            expected_sha256: Some(PINNED_CODEX_SHA256.into()),
            max_frame_bytes: MAX_APP_SERVER_FRAME_BYTES,
            request_timeout: Duration::from_secs(15),
        }
    }

    pub fn fixture(binary: impl Into<PathBuf>) -> Self {
        Self {
            binary: binary.into(),
            arguments: vec!["--fixture-app-server".into()],
            expected_version: None,
            expected_sha256: None,
            max_frame_bytes: MAX_APP_SERVER_FRAME_BYTES,
            request_timeout: Duration::from_secs(5),
        }
    }
}

#[derive(Debug)]
pub struct AppExchange {
    pub result: Value,
    pub side_frames: Vec<Value>,
}

enum ReaderMessage {
    Frame(Value),
    Fatal(AgentError),
    Eof,
}

struct ProcessState {
    child: Child,
    stdin: ChildStdin,
    receiver: Receiver<ReaderMessage>,
}

pub struct AppServerSupervisor {
    config: AppServerConfig,
    process: Option<ProcessState>,
    next_request_id: u64,
    startup_frames: Vec<Value>,
    generation: u64,
}

impl AppServerSupervisor {
    pub fn start(config: AppServerConfig) -> AgentResult<Self> {
        let mut supervisor = Self {
            config,
            process: None,
            next_request_id: 1,
            startup_frames: Vec::new(),
            generation: 0,
        };
        supervisor.spawn_and_initialize()?;
        Ok(supervisor)
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn restart(&mut self) -> AgentResult<()> {
        self.terminate();
        self.spawn_and_initialize()
    }

    pub fn request(&mut self, method: &str, params: Value) -> AgentResult<AppExchange> {
        if !ALLOWED_CLIENT_METHODS.contains(&method) {
            return Err(AgentError::new(
                "forbidden_app_server_method",
                "only typed thread and turn operations are allowed",
            ));
        }
        self.request_internal(method, params)
    }

    pub fn respond(&mut self, request_id: Value, result: Value) -> AgentResult<()> {
        if !matches!(request_id, Value::String(_) | Value::Number(_)) {
            return Err(AgentError::new(
                "invalid_app_request_id",
                "app-server request id must be a string or number",
            ));
        }
        self.write_json(&json!({"id": request_id, "result": result}))
    }

    pub fn respond_error(
        &mut self,
        request_id: Value,
        code: i64,
        category: &str,
    ) -> AgentResult<()> {
        if !matches!(request_id, Value::String(_) | Value::Number(_)) {
            return Err(AgentError::new(
                "invalid_app_request_id",
                "app-server request id must be a string or number",
            ));
        }
        self.write_json(&json!({
            "id": request_id,
            "error": {"code": code, "message": category}
        }))
    }

    pub fn drain(&mut self) -> AgentResult<Vec<Value>> {
        let mut frames = std::mem::take(&mut self.startup_frames);
        let mut fatal = None;
        if let Some(process) = self.process.as_mut() {
            let mut frame_bytes = 0_usize;
            loop {
                match process.receiver.try_recv() {
                    Ok(ReaderMessage::Frame(frame)) => {
                        frame_bytes = frame_bytes.saturating_add(serde_json::to_vec(&frame)?.len());
                        frames.push(frame);
                        if frames.len() >= MAX_APP_SERVER_DRAIN_FRAMES
                            || frame_bytes >= MAX_APP_SERVER_SIDE_FRAME_BYTES
                        {
                            break;
                        }
                    }
                    Ok(ReaderMessage::Fatal(error)) => {
                        fatal = Some(error);
                        break;
                    }
                    Ok(ReaderMessage::Eof) => {
                        fatal = Some(AgentError::new(
                            "app_server_exited",
                            "app-server stdout closed",
                        ));
                        break;
                    }
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => {
                        fatal = Some(AgentError::new(
                            "app_server_exited",
                            "app-server reader stopped",
                        ));
                        break;
                    }
                }
            }
            if fatal.is_none() {
                match process.child.try_wait() {
                    Ok(Some(status)) => {
                        fatal = Some(AgentError::new(
                            "app_server_exited",
                            format!("app-server exited with {}", status.code().unwrap_or(-1)),
                        ));
                    }
                    Ok(None) => {}
                    Err(error) => fatal = Some(AgentError::io("app_server_wait_failed", error)),
                }
            }
        } else {
            fatal = Some(AgentError::new(
                "app_server_unavailable",
                "app-server is not running",
            ));
        }
        if let Some(error) = fatal {
            self.terminate();
            return Err(error);
        }
        Ok(frames)
    }

    pub fn is_running(&mut self) -> bool {
        self.process.as_mut().is_some_and(|process| {
            process
                .child
                .try_wait()
                .is_ok_and(|status| status.is_none())
        })
    }

    fn spawn_and_initialize(&mut self) -> AgentResult<()> {
        self.check_pinned_version()?;
        let mut command = Command::new(&self.config.binary);
        command
            .args(&self.config.arguments)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .env_remove("MELLON_PAIRING_CODE")
            .env_remove("MELLON_HOST_TOKEN")
            .env("NO_COLOR", "1");
        let mut child = command
            .spawn()
            .map_err(|error| AgentError::io("app_server_spawn_failed", error))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| AgentError::new("app_server_spawn_failed", "stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| AgentError::new("app_server_spawn_failed", "stdout unavailable"))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| AgentError::new("app_server_spawn_failed", "stderr unavailable"))?;
        // A bounded queue propagates backpressure through the stdout pipe instead of allowing an
        // untrusted tool/output burst to consume unbounded host memory.
        let (sender, receiver) = mpsc::sync_channel(APP_SERVER_FRAME_QUEUE_CAPACITY);
        let max_frame_bytes = self.config.max_frame_bytes;
        thread::Builder::new()
            .name("mellon-app-server-stdout".into())
            .spawn(move || {
                let mut reader = BufReader::new(stdout);
                loop {
                    match read_bounded_line(&mut reader, max_frame_bytes) {
                        Ok(Some(line)) => match serde_json::from_slice(&line) {
                            Ok(frame) => {
                                if sender.send(ReaderMessage::Frame(frame)).is_err() {
                                    return;
                                }
                            }
                            Err(error) => {
                                let _ = sender.send(ReaderMessage::Fatal(AgentError::new(
                                    "malformed_app_server_frame",
                                    format!("{:?}", error.classify()),
                                )));
                                return;
                            }
                        },
                        Ok(None) => {
                            let _ = sender.send(ReaderMessage::Eof);
                            return;
                        }
                        Err(error) => {
                            let category = if error.category() == "frame_too_large" {
                                "app_server_frame_too_large"
                            } else {
                                "app_server_frame_read_failed"
                            };
                            let _ = sender.send(ReaderMessage::Fatal(AgentError::new(
                                category,
                                error.detail(),
                            )));
                            return;
                        }
                    }
                }
            })
            .map_err(|error| AgentError::io("app_server_reader_spawn_failed", error))?;
        thread::Builder::new()
            .name("mellon-app-server-stderr".into())
            .spawn(move || {
                let mut reader = stderr;
                if let Ok(bytes) = read_bounded_to_end(&mut reader, MAX_STDERR_BYTES)
                    && !bytes.is_empty()
                {
                    log_redacted_stderr(&bytes);
                }
            })
            .map_err(|error| AgentError::io("app_server_stderr_spawn_failed", error))?;
        self.process = Some(ProcessState {
            child,
            stdin,
            receiver,
        });
        self.generation = self.generation.saturating_add(1);

        let initialize = self.request_internal(
            "initialize",
            json!({
                "clientInfo": {
                    "name": "mellon-host-agent",
                    "title": "Mellon Host Agent",
                    "version": AGENT_VERSION
                },
                "capabilities": {
                    "experimentalApi": false,
                    "requestAttestation": false
                }
            }),
        );
        match initialize {
            Ok(exchange) => {
                if !exchange.result.is_object() {
                    self.terminate();
                    return Err(AgentError::new(
                        "app_server_initialize_failed",
                        "initialize result is not an object",
                    ));
                }
                self.startup_frames.extend(exchange.side_frames);
                self.write_json(&json!({"method": "initialized"}))?;
                Ok(())
            }
            Err(error) => {
                self.terminate();
                Err(error)
            }
        }
    }

    fn request_internal(&mut self, method: &str, params: Value) -> AgentResult<AppExchange> {
        let id = self.next_request_id;
        self.next_request_id = self.next_request_id.saturating_add(1);
        self.write_json(&json!({"id": id, "method": method, "params": params}))?;
        let deadline = Instant::now() + self.config.request_timeout;
        let mut side_frames = Vec::new();
        let mut side_frame_bytes = 0_usize;
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(AgentError::new(
                    "app_server_timeout",
                    "timed out waiting for app-server response",
                ));
            }
            let message = self
                .process
                .as_ref()
                .ok_or_else(|| {
                    AgentError::new("app_server_unavailable", "app-server is not running")
                })?
                .receiver
                .recv_timeout(remaining);
            match message {
                Ok(ReaderMessage::Frame(frame)) => {
                    let frame_id = frame.get("id");
                    let is_response = frame_id.is_some_and(|frame_id| {
                        frame_id.as_u64() == Some(id)
                            && (frame.get("result").is_some() || frame.get("error").is_some())
                    });
                    if is_response {
                        if let Some(error) = frame.get("error") {
                            let code = error.get("code").and_then(Value::as_i64).unwrap_or(-1);
                            return Err(AgentError::new(
                                "app_server_rpc_error",
                                format!("method {method} failed with code {code}"),
                            ));
                        }
                        return Ok(AppExchange {
                            result: frame.get("result").cloned().unwrap_or(Value::Null),
                            side_frames,
                        });
                    }
                    side_frame_bytes =
                        side_frame_bytes.saturating_add(serde_json::to_vec(&frame)?.len());
                    if side_frames.len() >= MAX_APP_SERVER_SIDE_FRAMES
                        || side_frame_bytes > MAX_APP_SERVER_SIDE_FRAME_BYTES
                    {
                        self.terminate();
                        return Err(AgentError::new(
                            "app_server_side_frames_exceeded",
                            "app-server emitted too many frames before a response",
                        ));
                    }
                    side_frames.push(frame);
                }
                Ok(ReaderMessage::Fatal(error)) => {
                    self.terminate();
                    return Err(error);
                }
                Ok(ReaderMessage::Eof) | Err(RecvTimeoutError::Disconnected) => {
                    self.terminate();
                    return Err(AgentError::new(
                        "app_server_exited",
                        "app-server stopped while a request was active",
                    ));
                }
                Err(RecvTimeoutError::Timeout) => {
                    return Err(AgentError::new(
                        "app_server_timeout",
                        "timed out waiting for app-server response",
                    ));
                }
            }
        }
    }

    fn write_json(&mut self, value: &Value) -> AgentResult<()> {
        let mut bytes = serde_json::to_vec(value)?;
        if bytes.len() > MAX_APP_SERVER_REQUEST_BYTES {
            return Err(AgentError::new(
                "app_server_request_too_large",
                format!("request exceeds {MAX_APP_SERVER_REQUEST_BYTES} bytes"),
            ));
        }
        bytes.push(b'\n');
        let process = self.process.as_mut().ok_or_else(|| {
            AgentError::new("app_server_unavailable", "app-server is not running")
        })?;
        process
            .stdin
            .write_all(&bytes)
            .and_then(|_| process.stdin.flush())
            .map_err(|error| AgentError::io("app_server_write_failed", error))
    }

    fn check_pinned_version(&self) -> AgentResult<()> {
        if let Some(expected_sha256) = &self.config.expected_sha256 {
            let executable = resolve_executable(&self.config.binary)?;
            verify_binary_hash(&executable, expected_sha256)?;
        }
        let Some(expected_version) = &self.config.expected_version else {
            return Ok(());
        };
        let mut child = Command::new(&self.config.binary)
            .arg("--version")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| AgentError::io("codex_version_check_failed", error))?;
        let output = {
            let stdout = child.stdout.as_mut().ok_or_else(|| {
                AgentError::new("codex_version_check_failed", "stdout unavailable")
            })?;
            read_bounded_to_end(stdout, 4096)
        };
        if output.is_err() {
            let _ = child.kill();
        }
        let status = child
            .wait()
            .map_err(|error| AgentError::io("codex_version_check_failed", error))?;
        let output = output?;
        let version_text = String::from_utf8(output)
            .map_err(|_| AgentError::new("codex_version_mismatch", "version is not UTF-8"))?;
        let actual = version_text.split_whitespace().last().unwrap_or_default();
        if !status.success() || actual != expected_version {
            return Err(AgentError::new(
                "codex_version_mismatch",
                format!("required {expected_version}, found a different version"),
            ));
        }
        Ok(())
    }

    fn terminate(&mut self) {
        if let Some(mut process) = self.process.take() {
            let _ = process.child.kill();
            let _ = process.child.wait();
        }
    }
}

fn resolve_executable(binary: &Path) -> AgentResult<PathBuf> {
    if binary.components().count() > 1 || binary.is_absolute() {
        return fs_canonicalize_executable(binary);
    }
    let path = std::env::var_os("PATH")
        .ok_or_else(|| AgentError::new("codex_binary_not_found", "PATH is unavailable"))?;
    for directory in std::env::split_paths(&path) {
        let candidate = directory.join(binary);
        if candidate.is_file() {
            return fs_canonicalize_executable(&candidate);
        }
    }
    Err(AgentError::new(
        "codex_binary_not_found",
        "configured Codex executable was not found",
    ))
}

fn fs_canonicalize_executable(path: &Path) -> AgentResult<PathBuf> {
    let canonical = std::fs::canonicalize(path)
        .map_err(|error| AgentError::io("codex_binary_not_found", error))?;
    if !canonical.is_file() {
        return Err(AgentError::new(
            "codex_binary_not_found",
            "configured Codex executable is not a regular file",
        ));
    }
    Ok(canonical)
}

fn verify_binary_hash(path: &Path, expected_sha256: &str) -> AgentResult<()> {
    if expected_sha256.len() != 64
        || !expected_sha256
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
    {
        return Err(AgentError::new(
            "invalid_codex_pin",
            "configured Codex SHA-256 pin is invalid",
        ));
    }
    let mut file =
        std::fs::File::open(path).map_err(|error| AgentError::io("codex_hash_failed", error))?;
    let mut hasher = Sha256::new();
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let read = file
            .read(&mut buffer)
            .map_err(|error| AgentError::io("codex_hash_failed", error))?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    let actual = format!("{:x}", hasher.finalize());
    if actual != expected_sha256 {
        return Err(AgentError::new(
            "codex_hash_mismatch",
            "configured Codex executable does not match the pinned SHA-256",
        ));
    }
    Ok(())
}

impl Drop for AppServerSupervisor {
    fn drop(&mut self) {
        self.terminate();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::TrySendError;

    #[test]
    fn pinned_configuration_can_only_use_stdio() {
        let config = AppServerConfig::pinned("codex");
        assert_eq!(config.arguments, ["app-server", "--listen", "stdio://"]);
        assert!(
            !config
                .arguments
                .iter()
                .any(|argument| argument.starts_with("ws"))
        );
    }

    #[test]
    fn generic_rpc_surface_is_not_allowlisted() {
        assert!(!ALLOWED_CLIENT_METHODS.contains(&"command/exec"));
        assert!(!ALLOWED_CLIENT_METHODS.contains(&"fs/readFile"));
        assert!(!ALLOWED_CLIENT_METHODS.contains(&"thread/shellCommand"));
    }

    #[test]
    fn executable_hash_mismatch_is_rejected() {
        let path = std::env::temp_dir().join(format!("mellon-wrong-codex-{}", std::process::id()));
        std::fs::write(&path, b"not the pinned codex binary").unwrap();
        let error = verify_binary_hash(&path, PINNED_CODEX_SHA256).unwrap_err();
        assert_eq!(error.category(), "codex_hash_mismatch");
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn app_server_frame_queue_applies_bounded_backpressure() {
        let (sender, _receiver) = mpsc::sync_channel(APP_SERVER_FRAME_QUEUE_CAPACITY);
        for value in 0..APP_SERVER_FRAME_QUEUE_CAPACITY {
            sender.try_send(value).expect("queue has declared capacity");
        }
        assert!(matches!(sender.try_send(999), Err(TrySendError::Full(999))));
    }
}
