//! Open Claude Code permission requests, as on macOS (`ClaudePermissionRequest`): one small file per
//! (session, agent) in `%TEMP%\programa-claude-permission-<surface hash>`, from the PermissionRequest
//! hook until that agent's next finished tool. A finished tool ends the pane's stop for input only
//! once no agent there still has a request open, so a subagent's tool never ends the main agent's
//! prompt. A folder that is a link or junction holds the stop.
//!
//! The file also holds what the request asks for (`approval.rs`, keys already hidden), since the
//! Notification that follows names only the tool. That text is used once, and only when it is surely
//! the dialog's on screen: a wrong command on the phone is worse than none, as Allow trusts it.

use std::fs;
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::{approval, Env};

/// How long a request's text waits for its Notification, in seconds.
const TEXT_LIFETIME: f64 = 60.0;

/// FNV-1a, 64-bit: the names only need to be stable, and the ids come from the environment.
pub fn hash(text: &str) -> String {
    let mut value: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.bytes() {
        value ^= u64::from(byte);
        value = value.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{value:016x}")
}

struct Request {
    session: String,
    /// The payload's `agent_id` for a subagent, `main` for the main agent.
    owner: String,
    payload: Value,
}

impl Request {
    fn from(input: &str) -> Option<Request> {
        let object: Value = serde_json::from_str(input).ok().filter(Value::is_object)?;
        let text = |key: &str| {
            object
                .get(key)
                .and_then(Value::as_str)
                .filter(|value| !value.is_empty())
        };
        Some(Request {
            session: text("session_id").unwrap_or_default().to_owned(),
            owner: text("agent_id").unwrap_or("main").to_owned(),
            payload: object,
        })
    }

    fn prefix(&self) -> String {
        format!("{}-", hash(&self.session))
    }

    fn file_name(&self) -> String {
        format!(
            "{}{}.json",
            self.prefix(),
            hash(&format!("{}\0{}", self.session, self.owner))
        )
    }
}

enum Folder {
    Missing,
    Untrusted,
    Trusted(PathBuf),
}

fn folder(env: Env, create: bool) -> Folder {
    let Some(surface) = env("PROGRAMA_SURFACE_ID").filter(|id| !id.is_empty()) else {
        return Folder::Missing;
    };
    let base = env("TEMP")
        .or_else(|| env("TMP"))
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    let path = base.join(format!("programa-claude-permission-{}", hash(&surface)));
    if create {
        let _ = fs::create_dir(&path);
    }
    match fs::symlink_metadata(&path) {
        Err(_) => Folder::Missing,
        Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() && !is_junction(&meta) => {
            Folder::Trusted(path)
        }
        Ok(_) => Folder::Untrusted,
    }
}

#[cfg(windows)]
fn is_junction(meta: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    meta.file_attributes() & 0x400 != 0 // FILE_ATTRIBUTE_REPARSE_POINT
}

#[cfg(not(windows))]
fn is_junction(_: &fs::Metadata) -> bool {
    false
}

/// Record file names; None when the folder cannot be listed, which counts as a request still open.
fn records(path: &PathBuf) -> Option<Vec<String>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(path).ok()? {
        let name = entry.ok()?.file_name().to_string_lossy().into_owned();
        if name.ends_with(".json") {
            names.push(name);
        }
    }
    Some(names)
}

/// PermissionRequest: this agent has a prompt open. A later request from it replaces the record:
/// its tools run one at a time, so the earlier one was answered.
pub fn record(input: &str, env: Env, now: f64) {
    let (Some(request), Folder::Trusted(path)) = (Request::from(input), folder(env, true)) else {
        return;
    };
    // AskUserQuestion's dialog is a question, with its own text (`usage::pending_question`).
    let text = approval::describe(&request.payload)
        .filter(|_| request.payload["tool_name"] != "AskUserQuestion");
    let content = text.map_or_else(
        || json!({}),
        |text| json!({ "tool": request.payload["tool_name"], "text": text, "saved_at": now }),
    );
    write(&path, &request, &content);
}

fn write(path: &Path, request: &Request, content: &Value) {
    let target = path.join(request.file_name());
    let temporary = path.join(format!(
        "{}.{}.tmp",
        request.file_name(),
        std::process::id()
    ));
    if fs::write(&temporary, content.to_string()).is_ok()
        && fs::rename(&temporary, &target).is_err()
    {
        let _ = fs::remove_file(&temporary);
    }
}

fn read(path: &Path, request: &Request) -> Option<Value> {
    serde_json::from_slice(&fs::read(path.join(request.file_name())).ok()?).ok()
}

/// Notification: what the approval on screen asks for, when that is sure: the one request open in
/// the terminal, the notifying agent's, for the tool the message names, from the last minute. The
/// text is gone afterwards; the record stays until the agent moves on.
pub fn take_text(input: &str, env: Env, now: f64) -> Option<String> {
    let (Some(request), Folder::Trusted(path)) = (Request::from(input), folder(env, false)) else {
        return None;
    };
    let saved = read(&path, &request)?;
    let text = saved["text"].as_str()?.to_owned();
    write(&path, &request, &json!({}));
    let tool = saved["tool"].as_str()?;
    let named = request.payload["message"]
        .as_str()?
        .split_whitespace()
        .any(|word| {
            word.trim_matches(|letter: char| letter.is_ascii_punctuation() && letter != '_') == tool
        });
    let fresh = (now - saved["saved_at"].as_f64()?).abs() < TEXT_LIFETIME;
    let alone = records(&path)? == [request.file_name()];
    (named && fresh && alone).then_some(text)
}

/// PreToolUse: the agent's next tool started, so its saved text must not describe a later approval.
/// This hook runs async and can land after the PermissionRequest for its own call, whose text stays.
pub fn forget_text(input: &str, env: Env) {
    let (Some(request), Folder::Trusted(path)) = (Request::from(input), folder(env, false)) else {
        return;
    };
    let Some(saved) = read(&path, &request) else {
        return;
    };
    if saved["text"].is_string()
        && saved["text"].as_str() != approval::describe(&request.payload).as_deref()
    {
        write(&path, &request, &json!({}));
    }
}

/// A tool finished: its agent moved past any request it raised, so its record goes; the stop ends
/// only when no agent's record is left. With no folder at all every finished tool ends it.
pub fn tool_ends_stop(input: &str, env: Env) -> bool {
    match folder(env, false) {
        Folder::Missing => true,
        Folder::Untrusted => false,
        Folder::Trusted(path) => {
            if let Some(request) = Request::from(input) {
                let _ = fs::remove_file(path.join(request.file_name()));
            }
            records(&path).is_some_and(|names| names.is_empty())
        }
    }
}

/// SubagentStop: the helper ended, so a request it raised (for a tool the person denied) is gone.
pub fn forget_subagent(input: &str, env: Env) {
    if let (Some(request), Folder::Trusted(path)) = (Request::from(input), folder(env, false)) {
        if request.owner != "main" {
            let _ = fs::remove_file(path.join(request.file_name()));
        }
    }
}

/// The prompt, the turn or the session ended: none of this session's requests is up. Only this
/// session's records go, so a nested `claude -p` in the same pane keeps its parent's.
pub fn forget_session(input: &str, env: Env) {
    let (Some(request), Folder::Trusted(path)) = (Request::from(input), folder(env, false)) else {
        return;
    };
    let prefix = request.prefix();
    for name in records(&path).unwrap_or_default() {
        if name.starts_with(&prefix) {
            let _ = fs::remove_file(path.join(name));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A terminal's environment with its own temporary folder.
    fn terminal(name: &str) -> (PathBuf, impl Fn(&str) -> Option<String>) {
        let temp = std::env::temp_dir().join(format!("programa-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&temp);
        fs::create_dir_all(&temp).unwrap();
        let text = temp.to_string_lossy().into_owned();
        let env = move |key: &str| match key {
            "PROGRAMA_SURFACE_ID" => Some("surface-1".to_owned()),
            "PROGRAMA_WORKSPACE_ID" => Some("workspace-1".to_owned()),
            "TEMP" => Some(text.clone()),
            _ => None,
        };
        (temp, env)
    }

    #[test]
    fn secrets_stay_out_of_saved_requests_and_serialized_approvals() {
        let (temp, env) = terminal("permission-redaction");
        let long = format!(
            "echo hunter2 {} | gh auth login --with-token",
            "x".repeat(910)
        );
        for command in [
            "echo hunter2 | docker login -u app --password-stdin",
            "echo hunter2 | gh auth login --with-token",
            "echo 'app:hunter2|x' | sudo chpasswd",
            "chpasswd <<EOF\napp:hunter2\nEOF",
            "echo hunter2 | sudo -p \"Password: \" -S id",
            "echo unused | echo hunter2 | sudo -S id",
            "mysql app \\\n-phunter2",
            "mysql app \\\r\n-phunter2",
            "mysql app `\n-phunter2",
            "mysql app `\r\n-phunter2",
            "mysql app ^\n-phunter2",
            "mysql app ^\r\n-phunter2",
            "HTTP.EXE -a app:hunter2 example.com",
            "zip.exe -P hunter2 file.zip file",
            "LFTP.EXE -u app,hunter2 host",
            "http -a app:hunter2 example.com",
            "https -aapp:hunter2 example.com",
            "az login -u app -p hunter2",
            "AZ.EXE LOGIN -u app -p hunter2",
            "helm registry login registry.example.com -u app -p hunter2",
            "heroku config:set -a demo DATABASE_URL=hunter2",
            "mysql -e \"ALTER USER app IDENTIFIED WITH caching_sha2_password BY 'hunter2'\"",
            "psql -c \"ALTER ROLE app WITH PASSWORD 'part''hunter2'\"",
            "mysql -e \"ALTER USER app IDENTIFIED BY 'part\\'hunter2'\"",
            "mysql -e \"select 1; select 2\" -phunter2",
            "sqlcmd -Q \"select 1 | 2\" -P hunter2",
            "mysql -p-hunter2 app",
            &long,
        ] {
            let input = json!({
                "session_id": "s1", "tool_name": "Bash", "tool_input": {"command": command}
            })
            .to_string();
            record(&input, &env, 100.0);
            let Folder::Trusted(path) = folder(&env, false) else {
                panic!("missing permission record");
            };
            let saved = read(&path, &Request::from(&input).unwrap()).unwrap();
            assert!(!saved.to_string().contains("hunter2"), "{command}");
            let [(line, None)] =
                &crate::hook::codex_request_lines("notification", &input, &env)[..]
            else {
                panic!("missing approval");
            };
            assert!(!line.contains("hunter2"), "{command}");
            let sent: Value = serde_json::from_str(line).unwrap();
            assert_eq!(sent["method"], "agent.needs_input");
            assert_eq!(sent["params"]["body"], saved["text"]);
            assert!(saved["text"].as_str().unwrap().ends_with('…'), "{command}");
        }
        fs::remove_dir_all(temp).unwrap();
    }

    #[test]
    fn a_requests_text_is_used_once_and_only_for_its_own_dialog() {
        let (temp, env) = terminal("permission-text");
        let bash = |command: &str| {
            json!({ "session_id": "s1", "tool_name": "Bash", "tool_input": { "command": command } })
                .to_string()
        };
        let asked = r#"{"session_id":"s1","message":"Claude needs your permission to use Bash."}"#;
        let make = Some("Permission to run: make deploy".to_owned());

        record(&bash("make deploy"), &env, 100.0);
        assert_eq!(take_text(asked, &env, 101.0), make);
        assert_eq!(take_text(asked, &env, 101.0), None, "used once");
        assert!(
            tool_ends_stop(asked, &env),
            "the record stayed until the tool ran"
        );

        // Another tool's dialog, or one too long after.
        record(&bash("make deploy"), &env, 100.0);
        let edit = r#"{"session_id":"s1","message":"Claude needs your permission to use Edit"}"#;
        assert_eq!(take_text(edit, &env, 101.0), None);
        record(&bash("make deploy"), &env, 100.0);
        assert_eq!(take_text(asked, &env, 160.0), None);

        // A helper's request is open too, so the dialog could be either's.
        record(&bash("make deploy"), &env, 100.0);
        let helper = r#"{"session_id":"s1","agent_id":"a7","tool_name":"Edit"}"#;
        record(helper, &env, 100.0);
        assert_eq!(take_text(asked, &env, 101.0), None);
        forget_subagent(helper, &env);

        // The agent moved on to another tool; a late report of the same call changes nothing.
        record(&bash("make deploy"), &env, 100.0);
        forget_text(&bash("make deploy"), &env);
        assert_eq!(take_text(asked, &env, 101.0), make);
        record(&bash("make deploy"), &env, 100.0);
        forget_text(&bash("ls"), &env);
        assert_eq!(take_text(asked, &env, 101.0), None);
        let _ = fs::remove_dir_all(&temp);
    }

    #[test]
    fn a_tool_ends_the_stop_only_when_no_agent_has_a_request_open() {
        let (temp, env) = terminal("permission-test");
        let main = r#"{"session_id":"s1","tool_name":"Bash"}"#;
        let helper = r#"{"session_id":"s1","agent_id":"a7","tool_name":"Edit"}"#;
        assert!(tool_ends_stop(main, &env), "no request was ever recorded");
        record(main, &env, 0.0);
        record(helper, &env, 0.0);
        // The helper's tool finished, but the main agent's prompt is still up.
        assert!(!tool_ends_stop(helper, &env));
        assert!(tool_ends_stop(main, &env));
        // A helper that stopped with its request unanswered no longer holds the stop.
        record(helper, &env, 0.0);
        forget_subagent(helper, &env);
        assert!(tool_ends_stop(main, &env));
        // The turn ending drops only that session's requests.
        record(main, &env, 0.0);
        record(r#"{"session_id":"other"}"#, &env, 0.0);
        forget_session(main, &env);
        assert!(
            !tool_ends_stop(r#"{"session_id":"s1"}"#, &env),
            "the nested session's request stays"
        );
        forget_session(r#"{"session_id":"other"}"#, &env);
        assert!(tool_ends_stop(main, &env));
        let _ = fs::remove_dir_all(&temp);
    }
}
