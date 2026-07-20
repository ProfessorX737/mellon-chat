use mellon_host_agent::app_server::{AppServerConfig, AppServerSupervisor};
use mellon_host_agent::bridge::{HostBridge, PathPolicy};
use mellon_host_agent::control_plane::{ControlPlane, CurlTransport, HttpControlPlane};
use mellon_host_agent::fixture::run_fixture_app_server;
use mellon_host_agent::logging::{self, Level, LogContext};
use mellon_host_agent::protocol::{HostStatus, PairRequest, SecretString};
use mellon_host_agent::store::{CredentialStore, StateStore, prepare_secure_dir};
use mellon_host_agent::{AGENT_VERSION, AgentError, AgentResult, PINNED_CODEX_VERSION};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

fn main() {
    if let Err(error) = entrypoint() {
        logging::log(
            Level::Error,
            "host_agent_stopped",
            LogContext {
                error_category: Some(error.category()),
                ..Default::default()
            },
        );
        std::process::exit(1);
    }
}

fn entrypoint() -> AgentResult<()> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    if arguments
        .iter()
        .any(|argument| argument == "--fixture-app-server")
    {
        return run_fixture_app_server();
    }
    if arguments
        .iter()
        .any(|argument| matches!(argument.as_str(), "--help" | "-h"))
    {
        print_help();
        return Ok(());
    }
    let options = Options::parse(&arguments)?;
    run(options)
}

#[derive(Debug)]
struct Options {
    control_plane: String,
    state_dir: PathBuf,
    codex_binary: Option<PathBuf>,
    pair_code_file: Option<PathBuf>,
    workspaces: Vec<(String, PathBuf)>,
    allow_insecure_loopback: bool,
    fixture_codex: bool,
    once: bool,
    poll_interval: Duration,
    stop_file: Option<PathBuf>,
    host_name: String,
}

impl Options {
    fn parse(arguments: &[String]) -> AgentResult<Self> {
        let mut control_plane = None;
        let mut state_dir = None;
        let mut codex_binary = None;
        let mut pair_code_file = None;
        let mut workspaces = Vec::new();
        let mut allow_insecure_loopback = false;
        let mut fixture_codex = false;
        let mut once = false;
        let mut poll_ms = 1_000_u64;
        let mut stop_file = None;
        let mut host_name = "Mellon Codex Host".to_owned();
        let mut index = usize::from(arguments.first().is_some_and(|value| value == "run"));
        while index < arguments.len() {
            let flag = arguments[index].as_str();
            match flag {
                "--allow-insecure-loopback" => allow_insecure_loopback = true,
                "--fixture-codex" => fixture_codex = true,
                "--once" => once = true,
                "--control-plane" | "--state-dir" | "--codex" | "--pair-code-file"
                | "--workspace" | "--poll-ms" | "--stop-file" | "--host-name" => {
                    index += 1;
                    let value = arguments.get(index).ok_or_else(|| {
                        AgentError::new("invalid_argument", format!("{flag} requires a value"))
                    })?;
                    match flag {
                        "--control-plane" => control_plane = Some(value.clone()),
                        "--state-dir" => state_dir = Some(PathBuf::from(value)),
                        "--codex" => codex_binary = Some(PathBuf::from(value)),
                        "--pair-code-file" => pair_code_file = Some(PathBuf::from(value)),
                        "--workspace" => workspaces.push(parse_workspace(value)?),
                        "--poll-ms" => {
                            poll_ms = value.parse::<u64>().map_err(|_| {
                                AgentError::new("invalid_argument", "--poll-ms must be an integer")
                            })?;
                            if !(100..=60_000).contains(&poll_ms) {
                                return Err(AgentError::new(
                                    "invalid_argument",
                                    "--poll-ms must be between 100 and 60000",
                                ));
                            }
                        }
                        "--stop-file" => stop_file = Some(PathBuf::from(value)),
                        "--host-name" => host_name = value.clone(),
                        _ => unreachable!(),
                    }
                }
                _ => {
                    return Err(AgentError::new(
                        "invalid_argument",
                        format!("unsupported option {flag}"),
                    ));
                }
            }
            index += 1;
        }
        if host_name.trim().is_empty()
            || host_name.len() > 120
            || host_name.contains(['\r', '\n', '\0'])
        {
            return Err(AgentError::new("invalid_argument", "host name is invalid"));
        }
        let control_plane = control_plane
            .ok_or_else(|| AgentError::new("invalid_argument", "--control-plane is required"))?;
        let state_dir = state_dir
            .ok_or_else(|| AgentError::new("invalid_argument", "--state-dir is required"))?;
        if workspaces.is_empty() {
            return Err(AgentError::new(
                "invalid_argument",
                "at least one --workspace reference=path is required",
            ));
        }
        if !fixture_codex && codex_binary.is_none() {
            return Err(AgentError::new(
                "invalid_argument",
                "--codex is required unless --fixture-codex is used",
            ));
        }
        if fixture_codex && !allow_insecure_loopback {
            return Err(AgentError::new(
                "invalid_argument",
                "--fixture-codex requires --allow-insecure-loopback",
            ));
        }
        Ok(Self {
            control_plane,
            state_dir,
            codex_binary,
            pair_code_file,
            workspaces,
            allow_insecure_loopback,
            fixture_codex,
            once,
            poll_interval: Duration::from_millis(poll_ms),
            stop_file,
            host_name,
        })
    }
}

fn parse_workspace(value: &str) -> AgentResult<(String, PathBuf)> {
    let (reference, path) = value.split_once('=').ok_or_else(|| {
        AgentError::new(
            "invalid_workspace_ref",
            "workspace must use opaque-reference=local-path",
        )
    })?;
    if reference.len() < 8
        || reference.len() > 160
        || reference.starts_with('.')
        || reference.contains("..")
        || !reference
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b':'))
        || path.is_empty()
    {
        return Err(AgentError::new(
            "invalid_workspace_ref",
            "workspace reference and path are required",
        ));
    }
    Ok((reference.to_owned(), PathBuf::from(path)))
}

fn run(options: Options) -> AgentResult<()> {
    prepare_secure_dir(&options.state_dir)?;
    let private_dir = options.state_dir.join("transport-private");
    let attachment_root = options.state_dir.join("attachments");
    prepare_secure_dir(&private_dir)?;
    prepare_secure_dir(&attachment_root)?;
    let transport = CurlTransport::new(
        &options.control_plane,
        &private_dir,
        options.allow_insecure_loopback,
    )?;
    let credential_store = CredentialStore::new(&options.state_dir)?;
    let mut control_plane = if let Some(credential) = credential_store.load()? {
        HttpControlPlane::with_credential(transport, credential)
    } else {
        let (pairing_code, remove_pair_code_file) = if let Some(path) = &options.pair_code_file {
            (read_pair_code_file(path)?, Some(path.clone()))
        } else if options.fixture_codex {
            (
                std::env::var("MELLON_PAIRING_CODE").map_err(|_| {
                    AgentError::new(
                        "pairing_code_required",
                        "fixture enrollment requires --pair-code-file or MELLON_PAIRING_CODE",
                    )
                })?,
                None,
            )
        } else {
            return Err(AgentError::new(
                "pairing_code_required",
                "first enrollment requires --pair-code-file",
            ));
        };
        let mut client = HttpControlPlane::new(transport);
        let credential = client.pair(&PairRequest {
            code: SecretString::new(pairing_code)?,
            name: options.host_name.clone(),
            agent_version: AGENT_VERSION.into(),
            codex_version: PINNED_CODEX_VERSION.into(),
            platform: std::env::consts::OS.into(),
        })?;
        credential_store.claim(&credential)?;
        if let Some(path) = remove_pair_code_file
            && fs::remove_file(path).is_err()
        {
            logging::log(
                Level::Warn,
                "pair_code_file_cleanup_failed",
                LogContext {
                    host_id: Some(&credential.host_id),
                    error_category: Some("pair_code_file_cleanup_failed"),
                    ..Default::default()
                },
            );
        }
        client
    };
    let credential = credential_store
        .load()?
        .ok_or_else(|| AgentError::new("not_enrolled", "host credential was not persisted"))?;
    for (workspace_ref, _) in &options.workspaces {
        control_plane.register_workspace(workspace_ref, workspace_ref)?;
    }
    let app_config = if options.fixture_codex {
        AppServerConfig::fixture(
            std::env::current_exe()
                .map_err(|error| AgentError::io("current_executable_failed", error))?,
        )
    } else {
        AppServerConfig::pinned(options.codex_binary.ok_or_else(|| {
            AgentError::new("invalid_argument", "production Codex path is missing")
        })?)
    };
    let supervisor = AppServerSupervisor::start(app_config)?;
    let state_store = StateStore::new(&options.state_dir)?;
    let path_policy = PathPolicy::new(options.workspaces, [attachment_root])?;
    let mut bridge = HostBridge::load(
        credential.host_id.clone(),
        supervisor,
        state_store,
        path_policy,
    )?;
    bridge.recover_after_agent_restart()?;
    control_plane.heartbeat(HostStatus::Online)?;
    logging::log(
        Level::Info,
        "host_agent_ready",
        LogContext {
            host_id: Some(&credential.host_id),
            ..Default::default()
        },
    );

    let mut last_heartbeat = Instant::now();
    let mut failure_count = 0_u32;
    let mut artifact_failure_count = 0_u32;
    let mut artifact_retry_after = Instant::now();
    loop {
        if options.stop_file.as_ref().is_some_and(|path| path.exists()) {
            break;
        }
        if Instant::now() >= artifact_retry_after {
            match bridge.retry_pending_artifacts(&mut control_plane) {
                Ok(_) => artifact_failure_count = 0,
                Err(error) => {
                    artifact_failure_count = artifact_failure_count.saturating_add(1);
                    logging::log(
                        Level::Warn,
                        "pending_artifact_retry_failed",
                        LogContext {
                            host_id: Some(&credential.host_id),
                            error_category: Some(error.category()),
                            ..Default::default()
                        },
                    );
                    if options.once {
                        return Err(error);
                    }
                    let backoff = 1_u64
                        .checked_shl(artifact_failure_count.min(5))
                        .unwrap_or(30)
                        .min(30);
                    artifact_retry_after = Instant::now() + Duration::from_secs(backoff);
                }
            }
        }
        let commands = match control_plane.poll_commands() {
            Ok(commands) => {
                failure_count = 0;
                commands
            }
            Err(error) => {
                failure_count = failure_count.saturating_add(1);
                logging::log(
                    Level::Warn,
                    "control_plane_poll_failed",
                    LogContext {
                        host_id: Some(&credential.host_id),
                        error_category: Some(error.category()),
                        ..Default::default()
                    },
                );
                let backoff = 1_u64
                    .checked_shl(failure_count.min(5))
                    .unwrap_or(30)
                    .min(30);
                std::thread::sleep(Duration::from_secs(backoff));
                if options.once {
                    return Err(error);
                }
                continue;
            }
        };
        for command in commands {
            let command_id = command.command_id.clone();
            let project_id = command.project_id.clone();
            let thread_id = command.thread_id.clone();
            let turn_id = command.turn_id.clone();
            let ack = bridge.process_command_with_services(command, &mut control_plane);
            let category = ack.error_category.as_deref();
            control_plane.acknowledge(&ack)?;
            logging::log(
                if category.is_some() {
                    Level::Warn
                } else {
                    Level::Info
                },
                "host_command_acknowledged",
                LogContext {
                    request_id: Some(&command_id),
                    project_id: project_id.as_deref(),
                    thread_id: thread_id.as_deref(),
                    turn_id: turn_id.as_deref(),
                    host_id: Some(&credential.host_id),
                    error_category: category,
                    ..Default::default()
                },
            );
        }
        bridge.expire_approvals()?;
        match bridge.drain_app_server_with_publisher(&mut control_plane) {
            Ok(_) => {}
            Err(error) if error.category() == "app_server_exited" => {}
            Err(error) => return Err(error),
        }
        flush_all(&mut bridge, &mut control_plane)?;
        if last_heartbeat.elapsed() >= Duration::from_secs(15) {
            control_plane.heartbeat(
                if bridge
                    .state()
                    .threads
                    .values()
                    .any(|thread| thread.active_turn_id.is_some())
                {
                    HostStatus::Busy
                } else {
                    HostStatus::Online
                },
            )?;
            last_heartbeat = Instant::now();
        }
        if options.once {
            break;
        }
        std::thread::sleep(options.poll_interval);
    }
    control_plane.heartbeat(HostStatus::Offline)?;
    Ok(())
}

fn flush_all(bridge: &mut HostBridge, control_plane: &mut impl ControlPlane) -> AgentResult<()> {
    while bridge.flush_outbox(control_plane)? != 0 {}
    Ok(())
}

fn read_pair_code_file(path: &std::path::Path) -> AgentResult<String> {
    let metadata = fs::symlink_metadata(path)
        .map_err(|error| AgentError::io("pair_code_file_invalid", error))?;
    if metadata.file_type().is_symlink() || !metadata.is_file() || metadata.len() > 1024 {
        return Err(AgentError::new(
            "pair_code_file_invalid",
            "pair code file must be a small regular file",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if metadata.permissions().mode() & 0o077 != 0 {
            return Err(AgentError::new(
                "pair_code_file_permissions",
                "pair code file must use owner-only permissions",
            ));
        }
    }
    let value = fs::read_to_string(path)
        .map_err(|error| AgentError::io("pair_code_file_invalid", error))?;
    let value = value.trim_end_matches(['\r', '\n']).to_owned();
    SecretString::new(value.clone())?;
    Ok(value)
}

fn print_help() {
    println!(
        "mellon-host-agent run --control-plane URL --state-dir DIR --workspace REF=PATH --codex PATH [options]\n\
         First production enrollment requires --pair-code-file FILE (mode 0600); the file is removed after claim.\n\
         Workspace REF is an opaque identifier (8+ safe characters) and is also its remote display label; PATH never leaves the host.\n\
         Options: --workspace REF=PATH (repeatable), --poll-ms N, --stop-file PATH, --host-name NAME,\n\
         --pair-code-file FILE, --allow-insecure-loopback --fixture-codex --once\n\
         The production Codex executable must be version 0.144.6 with the pinned SHA-256."
    );
}
