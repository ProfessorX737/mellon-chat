use std::fmt::{Display, Formatter};

pub type AgentResult<T> = Result<T, AgentError>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentError {
    category: &'static str,
    detail: String,
}

impl AgentError {
    pub fn new(category: &'static str, detail: impl Into<String>) -> Self {
        Self {
            category,
            detail: detail.into(),
        }
    }

    pub fn category(&self) -> &'static str {
        self.category
    }

    pub fn detail(&self) -> &str {
        &self.detail
    }

    pub fn io(category: &'static str, error: std::io::Error) -> Self {
        Self::new(category, error.kind().to_string())
    }
}

impl Display for AgentError {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.category, self.detail)
    }
}

impl std::error::Error for AgentError {}

impl From<serde_json::Error> for AgentError {
    fn from(error: serde_json::Error) -> Self {
        Self::new("invalid_json", format!("{:?}", error.classify()))
    }
}
