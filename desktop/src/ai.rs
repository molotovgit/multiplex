//! `multiplex ai …`: the AI tools' side of Multiplex, through this one
//! command.
//!
//! The companion's agent looks after AI coding tools here (memory sync,
//! questions on the phone, running AIs, root by fingerprint). The phone
//! installs it over SSH when this computer is added on the app's AI tab,
//! at `~/.local/share/multiplex/multiplex-agent`; `multiplex ai` hands
//! everything to it, and `multiplex doctor` says how it stands.

use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;

use anyhow::bail;
use serde_json::Value;

const NOT_SET_UP: &str = "AI tools are not set up on this computer yet: in the Multiplex app, add it on the AI tab";

/// Where the phone installs the companion's agent.
pub fn agent_path() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share/multiplex/multiplex-agent"))
}

/// Runs the agent with these arguments in this process's place.
pub fn run(args: &[&str]) -> anyhow::Result<()> {
    let Some(agent) = agent_path().filter(|p| p.is_file()) else { bail!(NOT_SET_UP) };
    let err = Command::new(agent).args(args).exec();
    bail!("could not start the AI agent: {err}")
}

/// The doctor's line: whether the agent is there and how its memory sync
/// stands. `None` for ok when it is not set up (it is optional).
pub fn check() -> (Option<bool>, String) {
    let Some(agent) = agent_path().filter(|p| p.is_file()) else { return (Some(false), format!("{NOT_SET_UP}.")) };
    let status = Command::new(agent)
        .arg("status")
        .output()
        .ok()
        .filter(|out| out.status.success())
        .and_then(|out| serde_json::from_slice::<Value>(&out.stdout).ok());
    match status {
        Some(status) => describe(&status),
        None => (Some(false), "the AI agent is installed but did not answer: add this computer again on the app's AI tab".into()),
    }
}

/// Words for `multiplex-agent status`.
fn describe(status: &Value) -> (Option<bool>, String) {
    let config = &status["config"];
    let tools: Vec<&str> = config["tools"].as_array().map(|t| t.iter().filter_map(Value::as_str).collect()).unwrap_or_default();
    let tools = if tools.is_empty() { "no AI tools found".to_owned() } else { tools.join(", ") };
    let synced = config["sync"].as_bool().unwrap_or(false) && config["remote"].as_str().is_some_and(|r| !r.is_empty());
    if let Some(error) = status["last_sync_error"].as_str().filter(|e| !e.is_empty()) {
        return (Some(false), format!("{tools}; memory sync failed: {error}"));
    }
    let memory = match (synced, status["last_sync"].as_str()) {
        (false, _) => "memory sync is off".to_owned(),
        (true, Some(when)) => format!("memory synced {when}"),
        (true, None) => "memory sync is on, not synced yet".to_owned(),
    };
    (Some(true), format!("{tools}; {memory}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn says_what_is_looked_after_and_how_memory_stands() {
        let on = json!({"config": {"tools": ["claude", "codex"], "sync": true, "remote": "git@github.com:me/memory.git"}, "last_sync": "2026-12-08T10:00:00Z"});
        assert_eq!(describe(&on), (Some(true), "claude, codex; memory synced 2026-12-08T10:00:00Z".to_owned()));

        let off = json!({"config": {"tools": ["claude"], "sync": false, "remote": ""}});
        assert_eq!(describe(&off), (Some(true), "claude; memory sync is off".to_owned()));

        let fresh = json!({"config": {"tools": [], "sync": true, "remote": "vps:memory.git"}, "last_sync": null});
        assert_eq!(describe(&fresh), (Some(true), "no AI tools found; memory sync is on, not synced yet".to_owned()));
    }

    #[test]
    fn a_failed_sync_is_a_problem() {
        let failed = json!({"config": {"tools": ["claude"], "sync": true, "remote": "vps:memory.git"}, "last_sync_error": "could not reach the hub"});
        assert_eq!(describe(&failed), (Some(false), "claude; memory sync failed: could not reach the hub".to_owned()));
    }
}
