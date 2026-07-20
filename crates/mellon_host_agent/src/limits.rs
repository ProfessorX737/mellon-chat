//! Central transport limits. Every boundary is checked before allocating or forwarding.

pub const MAX_APP_SERVER_FRAME_BYTES: usize = 1024 * 1024;
pub const MAX_APP_SERVER_REQUEST_BYTES: usize = 256 * 1024;
pub const APP_SERVER_FRAME_QUEUE_CAPACITY: usize = 256;
pub const MAX_APP_SERVER_SIDE_FRAMES: usize = 256;
pub const MAX_APP_SERVER_SIDE_FRAME_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_APP_SERVER_DRAIN_FRAMES: usize = 64;
pub const MAX_CONTROL_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_CONTROL_REQUEST_BYTES: usize = 1024 * 1024;
pub const MAX_COMMANDS_PER_POLL: usize = 128;
pub const MAX_COMMAND_RECORDS: usize = 2048;
pub const MAX_OUTBOX_EVENTS: usize = 4096;
pub const MAX_OUTBOX_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_EVENT_PAYLOAD_BYTES: usize = 256 * 1024;
pub const MAX_DELTA_BYTES: usize = 64 * 1024;
pub const MAX_PROMPT_BYTES: usize = 128 * 1024;
pub const MAX_LOCAL_IMAGES: usize = 8;
pub const MAX_LOCAL_IMAGE_BYTES: u64 = 20 * 1024 * 1024;
pub const MAX_ATTACHMENT_BYTES: u64 = 50 * 1024 * 1024;
// Generated images are JSON/base64 encoded on the host route. Four MiB remains below the
// control plane's six MiB default request bound after base64 and envelope overhead.
pub const MAX_ARTIFACT_BYTES: u64 = 4 * 1024 * 1024;
pub const MAX_PENDING_ARTIFACTS: usize = 32;
pub const MAX_PENDING_ARTIFACT_BYTES: u64 = 128 * 1024 * 1024;
pub const MAX_COMPLETED_ARTIFACT_RECORDS: usize = 4096;
pub const MAX_ARTIFACT_UPLOAD_REQUEST_BYTES: usize =
    (MAX_ARTIFACT_BYTES as usize).div_ceil(3) * 4 + 64 * 1024;
pub const MAX_CREDENTIAL_FILE_BYTES: usize = 64 * 1024;
pub const MAX_STATE_FILE_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_STDERR_BYTES: usize = 64 * 1024;
