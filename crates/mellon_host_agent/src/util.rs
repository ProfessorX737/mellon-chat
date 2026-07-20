use crate::{AgentError, AgentResult};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::io::{BufRead, Read};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .try_into()
        .unwrap_or(u64::MAX)
}

/// Formats a non-negative Unix millisecond timestamp as UTC RFC 3339 without a date/time crate.
pub fn iso8601_millis(timestamp_ms: u64) -> String {
    let seconds = timestamp_ms / 1000;
    let milliseconds = timestamp_ms % 1000;
    let days = (seconds / 86_400) as i64;
    let seconds_in_day = seconds % 86_400;
    let hour = seconds_in_day / 3600;
    let minute = (seconds_in_day % 3600) / 60;
    let second = seconds_in_day % 60;

    // Howard Hinnant's civil_from_days algorithm, offset from 1970-01-01.
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let day_of_era = z - era * 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let mut year = year_of_era + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_prime = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_prime + 2) / 5 + 1;
    let month = month_prime + if month_prime < 10 { 3 } else { -9 };
    year += i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{milliseconds:03}Z")
}

pub fn sha256_hex(bytes: impl AsRef<[u8]>) -> String {
    let digest = Sha256::digest(bytes.as_ref());
    let mut output = String::with_capacity(digest.len() * 2);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(output, "{byte:02x}");
    }
    output
}

pub fn canonical_json(value: &Value) -> AgentResult<Vec<u8>> {
    fn sort(value: &Value) -> Value {
        match value {
            Value::Object(object) => {
                let mut keys: Vec<_> = object.keys().collect();
                keys.sort_unstable();
                let mut sorted = Map::new();
                for key in keys {
                    sorted.insert(key.clone(), sort(&object[key]));
                }
                Value::Object(sorted)
            }
            Value::Array(values) => Value::Array(values.iter().map(sort).collect()),
            _ => value.clone(),
        }
    }

    serde_json::to_vec(&sort(value)).map_err(Into::into)
}

/// Reads one newline-delimited frame without allowing `BufRead::read_line` to grow unbounded.
/// Returns `Ok(None)` only for clean EOF before any bytes were read.
pub fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    max_bytes: usize,
) -> AgentResult<Option<Vec<u8>>> {
    let mut output = Vec::with_capacity(max_bytes.min(8 * 1024));
    loop {
        let available = reader
            .fill_buf()
            .map_err(|error| AgentError::io("frame_read_failed", error))?;
        if available.is_empty() {
            return if output.is_empty() {
                Ok(None)
            } else {
                Ok(Some(output))
            };
        }

        let newline = available.iter().position(|byte| *byte == b'\n');
        let take = newline.map_or(available.len(), |position| position + 1);
        if output.len().saturating_add(take) > max_bytes {
            reader.consume(take);
            while newline.is_none() {
                let available = reader
                    .fill_buf()
                    .map_err(|error| AgentError::io("frame_read_failed", error))?;
                if available.is_empty() {
                    break;
                }
                let next_newline = available.iter().position(|byte| *byte == b'\n');
                let discard = next_newline.map_or(available.len(), |position| position + 1);
                reader.consume(discard);
                if next_newline.is_some() {
                    break;
                }
            }
            return Err(AgentError::new(
                "frame_too_large",
                format!("line exceeded {max_bytes} bytes"),
            ));
        }

        output.extend_from_slice(&available[..take]);
        reader.consume(take);
        if newline.is_some() {
            if output.last() == Some(&b'\n') {
                output.pop();
            }
            if output.last() == Some(&b'\r') {
                output.pop();
            }
            return Ok(Some(output));
        }
    }
}

pub fn read_bounded_to_end<R: Read>(reader: &mut R, max_bytes: usize) -> AgentResult<Vec<u8>> {
    let mut output = Vec::with_capacity(max_bytes.min(16 * 1024));
    let mut chunk = [0_u8; 8192];
    loop {
        let read = reader
            .read(&mut chunk)
            .map_err(|error| AgentError::io("response_read_failed", error))?;
        if read == 0 {
            return Ok(output);
        }
        if output.len().saturating_add(read) > max_bytes {
            return Err(AgentError::new(
                "response_too_large",
                format!("response exceeded {max_bytes} bytes"),
            ));
        }
        output.extend_from_slice(&chunk[..read]);
    }
}

pub fn is_safe_identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 160
        && value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b':'))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufReader;

    #[test]
    fn bounded_line_rejects_and_recovers_after_oversized_frame() {
        let input = format!("{}\nok\n", "x".repeat(17));
        let mut reader = BufReader::new(input.as_bytes());
        let error = read_bounded_line(&mut reader, 16).expect_err("oversized frame must fail");
        assert_eq!(error.category(), "frame_too_large");
        assert_eq!(
            read_bounded_line(&mut reader, 16).expect("second read"),
            Some(b"ok".to_vec())
        );
    }

    #[test]
    fn canonical_json_sorts_nested_objects() {
        let first = serde_json::json!({"z": 1, "a": {"y": 2, "b": 3}});
        let second = serde_json::json!({"a": {"b": 3, "y": 2}, "z": 1});
        assert_eq!(
            canonical_json(&first).unwrap(),
            canonical_json(&second).unwrap()
        );
    }

    #[test]
    fn unix_milliseconds_format_as_rfc3339_utc() {
        assert_eq!(iso8601_millis(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(
            iso8601_millis(1_782_824_496_789),
            "2026-06-30T13:01:36.789Z"
        );
    }
}
