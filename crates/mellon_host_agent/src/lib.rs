#![forbid(unsafe_code)]

pub mod app_server;
pub mod bridge;
pub mod control_plane;
pub mod fixture;
pub mod limits;
pub mod logging;
pub mod protocol;
pub mod store;

mod error;
mod util;

pub use error::{AgentError, AgentResult};

pub const MELLON_PROTOCOL_VERSION: &str = "1.0";
pub const PINNED_CODEX_VERSION: &str = "0.144.6";
pub const PINNED_CODEX_SHA256: &str =
    "80a3933d11a9d13ef806aa24f7bb8afc9169cfe4e9b09d6da6a92922cbde9cff";
pub const AGENT_VERSION: &str = env!("CARGO_PKG_VERSION");
