//! `programa mission`: summarize one Engine v1 mission snapshot read from stdin, as
//! CLI/CLI+Mission.swift does on macOS. It opens no pipe, starts no workers and never
//! echoes the input. `programa mission-status` sends the same validated snapshot, as one
//! plain-text line with the phase's icon and color, to the `engine.mission` status of one named workspace.

use std::io::{IsTerminal, Read};

use serde_json::{json, Map, Value};

use crate::transport::{self, TransportError, ENDPOINT_KIND};

const LIMIT: usize = 4096;

pub(crate) const USAGE: &str = "Usage: programa [--json] mission < mission.json

Read one Engine mission snapshot from standard input. Show progress,
available worker slots and the next step without launching any agents.
Use --json to emit the validated counts and phase.
";

pub(crate) const STATUS_USAGE: &str =
    "Usage: programa mission-status --workspace <ID> < mission.json

Read one Engine mission snapshot from standard input and show its progress
as the engine.mission status of the named workspace. The workspace is never
inferred from focus or the environment: pass its id from list-workspaces.
Nothing is sent when the id or the snapshot is invalid.
";

pub(crate) const STATUS_TARGET_ERROR: &str =
    "mission-status: --workspace must be a workspace id from list-workspaces";

/// A workspace id as Windows issues it: a UUID. Windows has no `workspace:N` refs, so a
/// ref or any other text is rejected before anything is sent.
pub(crate) fn is_workspace_id(text: &str) -> bool {
    let bytes = text.as_bytes();
    bytes.len() == 36
        && bytes.iter().enumerate().all(|(index, byte)| match index {
            8 | 13 | 18 | 23 => *byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Phase {
    Ready,
    Running,
    Approval,
    Blocked,
    Completed,
    Retry,
    Capacity,
}

impl Phase {
    const ALL: [Phase; 7] = [
        Phase::Ready,
        Phase::Running,
        Phase::Approval,
        Phase::Blocked,
        Phase::Completed,
        Phase::Retry,
        Phase::Capacity,
    ];

    fn name(self) -> &'static str {
        match self {
            Phase::Ready => "ready",
            Phase::Running => "running",
            Phase::Approval => "approval",
            Phase::Blocked => "blocked",
            Phase::Completed => "completed",
            Phase::Retry => "retry",
            Phase::Capacity => "capacity",
        }
    }

    /// The sidebar icon and color, matching `sidebarIndicator` in CLI/CLI+Mission.swift: gray
    /// waits by itself, orange needs a person, red is blocked. The other phases use the defaults.
    fn sidebar_indicator(self) -> Option<(&'static str, &'static str)> {
        match self {
            Phase::Capacity => Some(("clock", "#8E8E93")),
            Phase::Approval => Some(("hand.raised", "#FF9500")),
            Phase::Retry => Some(("arrow.clockwise", "#FF9500")),
            Phase::Blocked => Some(("exclamationmark.triangle", "#FF3B30")),
            Phase::Ready | Phase::Running | Phase::Completed => None,
        }
    }
}

const COUNTS: [&str; 7] = [
    "version",
    "total",
    "completed",
    "running",
    "ready",
    "slots",
    "recommended",
];

/// The eight snapshot fields. Any other key, a missing key or a non-integer count is rejected.
#[derive(Debug, PartialEq)]
struct Mission {
    version: i64,
    phase: Phase,
    total: i64,
    completed: i64,
    running: i64,
    ready: i64,
    slots: i64,
    recommended: i64,
}

fn parse(object: &Map<String, Value>) -> Option<Mission> {
    if object.len() != COUNTS.len() + 1 {
        return None;
    }
    let count = |key: &str| object.get(key).and_then(Value::as_i64);
    let phase = object.get("phase").and_then(Value::as_str)?;
    Some(Mission {
        version: count("version")?,
        phase: Phase::ALL.into_iter().find(|p| p.name() == phase)?,
        total: count("total")?,
        completed: count("completed")?,
        running: count("running")?,
        ready: count("ready")?,
        slots: count("slots")?,
        recommended: count("recommended")?,
    })
}

impl Mission {
    fn is_consistent(&self) -> bool {
        if self.version != 1
            || self.total <= 0
            || !(0..=self.total).contains(&self.completed)
            || !(0..=self.total - self.completed).contains(&self.running)
            || !(0..=self.total - self.completed - self.running).contains(&self.ready)
            || !(0..=100).contains(&self.slots)
            || !(0..=self.slots.min(self.ready)).contains(&self.recommended)
            || matches!(self.phase, Phase::Ready | Phase::Capacity) != (self.ready > 0)
            || (self.phase == Phase::Ready) != (self.recommended > 0)
        {
            return false;
        }
        match self.phase {
            Phase::Ready => self.running == 0,
            Phase::Running => self.running > 0,
            Phase::Capacity => self.running == 0 && self.slots == 0,
            Phase::Blocked | Phase::Approval => self.running < self.total - self.completed,
            Phase::Retry => self.running == 0 && self.completed < self.total,
            Phase::Completed => self.completed == self.total,
        }
    }

    fn next_step(&self) -> String {
        match self.phase {
            Phase::Ready => format!("Ready. Recommended workers: {}.", self.recommended),
            Phase::Running => {
                "Work is running. Check again after the active stages finish.".to_owned()
            }
            Phase::Approval => {
                "Decide in Engine whether to approve this step. This report grants no access."
                    .to_owned()
            }
            Phase::Blocked => "Blocked. Check the run status in Engine to see why.".to_owned(),
            Phase::Completed => "Mission complete.".to_owned(),
            Phase::Retry => {
                "In Engine, check what the failed step already did before retrying.".to_owned()
            }
            Phase::Capacity => "Waiting for a free worker slot.".to_owned(),
        }
    }

    /// The sidebar line, matching `sidebarStatus` in CLI/CLI+Mission.swift.
    fn sidebar_status(&self) -> String {
        let status = match self.phase {
            Phase::Ready => format!("Recommended workers: {}", self.recommended),
            Phase::Running => format!("{} running", self.running),
            Phase::Approval => "Approval needed in Engine".to_owned(),
            Phase::Blocked => "Blocked in Engine".to_owned(),
            Phase::Completed => "Mission complete".to_owned(),
            Phase::Retry => "Review retry in Engine".to_owned(),
            Phase::Capacity => "Waiting for a worker slot".to_owned(),
        };
        format!("{}/{} · {status}", self.completed, self.total)
    }
}

const INVALID: &str = "Expected an Engine v1 mission snapshot. Use blueprints mission --json.";

/// One snapshot, or `None` when it is not a valid Engine v1 snapshot.
fn validate(input: &[u8]) -> Option<Mission> {
    if input.len() > LIMIT {
        return None;
    }
    let value: Value = serde_json::from_slice(input).ok()?;
    parse(value.as_object()?).filter(Mission::is_consistent)
}

/// Reads one snapshot from piped standard input. On failure the error is already reported
/// and the exit code is returned.
fn read_snapshot(json: bool, command: &str) -> Result<Mission, i32> {
    let stdin = std::io::stdin();
    if stdin.is_terminal() {
        let message = format!("Pipe an Engine mission snapshot into programa {command}.");
        return Err(report_error(json, &message));
    }
    let mut input = Vec::new();
    let read = stdin.lock().take(LIMIT as u64 + 1).read_to_end(&mut input);
    read.ok()
        .and_then(|_| validate(&input))
        .ok_or_else(|| report_error(json, INVALID))
}

fn render(mission: &Mission, json: bool) -> String {
    if json {
        let output = json!({
            "version": mission.version, "phase": mission.phase.name(), "total": mission.total,
            "completed": mission.completed, "running": mission.running, "ready": mission.ready,
            "slots": mission.slots, "recommended": mission.recommended,
        });
        return format!("{output}\n");
    }
    format!(
        "{}/{} complete · {} running · {} ready · {} free slots\n{}\n",
        mission.completed,
        mission.total,
        mission.running,
        mission.ready,
        mission.slots,
        mission.next_step()
    )
}

fn report_error(json: bool, message: &str) -> i32 {
    if json {
        let failure = json!({"ok": false, "error": message});
        crate::emit(&format!("{failure}\n"));
    }
    eprintln!("Error: {message}");
    1
}

pub(crate) fn run(json: bool, help: bool) -> i32 {
    if help {
        crate::emit(USAGE);
        return 0;
    }
    match read_snapshot(json, "mission") {
        Ok(mission) => {
            crate::emit(&render(&mission, json));
            0
        }
        Err(code) => code,
    }
}

/// Sends one `workspace.set_status` for `workspace` after the snapshot validates. The id is
/// always sent, so the app answers `not_found` for a closed workspace instead of writing to
/// the selected one.
pub(crate) fn run_status(path: &str, workspace: &str, json: bool, help: bool) -> i32 {
    if help {
        crate::emit(STATUS_USAGE);
        return 0;
    }
    let mission = match read_snapshot(json, "mission-status") {
        Ok(mission) => mission,
        Err(code) => return code,
    };
    let mut params = json!({
        "workspace_id": workspace, "key": "engine.mission",
        "value": mission.sidebar_status(), "format": "plain",
    });
    if let Some((icon, color)) = mission.phase.sidebar_indicator() {
        params["icon"] = json!(icon);
        params["color"] = json!(color);
    }
    let request = json!({"id": 1, "method": "workspace.set_status", "params": params});
    let failure = match transport::round_trip(path, &request.to_string()) {
        Ok(line) => crate::parse_response(&line).err(),
        Err(TransportError::NotRunning) => Some(format!(
            "Programa is not running (no {ENDPOINT_KIND} at {path})"
        )),
        Err(TransportError::Io(err)) => {
            Some(format!("lost connection to Programa at {path}: {err}"))
        }
    };
    match failure {
        Some(message) => report_error(json, &message),
        None => {
            crate::emit(if json { "{\"ok\":true}\n" } else { "OK\n" });
            0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn summarize(input: &[u8], json: bool) -> Option<String> {
        validate(input).map(|mission| render(&mission, json))
    }

    fn snapshot() -> Value {
        json!({"version": 1, "phase": "ready", "total": 5, "completed": 2, "running": 0,
               "ready": 3, "slots": 2, "recommended": 2})
    }

    fn with(changes: Value) -> Value {
        let mut value = snapshot();
        for (key, change) in changes.as_object().into_iter().flatten() {
            value[key] = change.clone();
        }
        value
    }

    fn text(value: &Value) -> Option<String> {
        summarize(value.to_string().as_bytes(), false)
    }

    #[test]
    fn every_phase_names_its_next_step() {
        let base = json!({"ready": 0, "recommended": 0});
        for (phase, counts, expected) in [
            (
                "ready",
                json!({"ready": 3, "recommended": 2}),
                "Recommended workers: 2",
            ),
            ("running", json!({"running": 2}), "2 running"),
            ("approval", json!({}), "Decide in Engine whether to approve"),
            ("retry", json!({}), "before retrying"),
            (
                "capacity",
                json!({"ready": 3, "slots": 0}),
                "free worker slot",
            ),
            ("blocked", json!({}), "Blocked"),
            ("completed", json!({"completed": 5}), "Mission complete"),
        ] {
            let mut record = with(base.clone());
            record["phase"] = json!(phase);
            for (key, value) in counts.as_object().into_iter().flatten() {
                record[key] = value.clone();
            }
            let output = text(&record).unwrap_or_else(|| panic!("{phase} rejected"));
            assert!(output.contains(expected), "{phase}: {output}");
        }
    }

    #[test]
    fn text_shows_counts_then_the_next_step() {
        assert_eq!(
            text(&snapshot()).as_deref(),
            Some("2/5 complete · 0 running · 3 ready · 2 free slots\nReady. Recommended workers: 2.\n")
        );
    }

    #[test]
    fn json_returns_exactly_the_validated_snapshot() {
        let output = summarize(snapshot().to_string().as_bytes(), true).expect("valid");
        assert_eq!(
            serde_json::from_str::<Value>(&output).ok(),
            Some(snapshot())
        );
    }

    #[test]
    fn rejects_malformed_oversized_or_inconsistent_input() {
        let padded = format!("{}{}", snapshot(), " ".repeat(LIMIT));
        for raw in ["", "private-text", "{}", padded.as_str()] {
            assert_eq!(summarize(raw.as_bytes(), true), None, "{raw:.40}");
        }
        let max = i64::MAX;
        for change in [
            json!({"version": 2}),
            json!({"phase": "other"}),
            json!({"phase": "approval"}),
            json!({"total": true}),
            json!({"total": 5.5}),
            json!({"ready": 4}),
            json!({"running": -1}),
            json!({"slots": 101}),
            json!({"recommended": 3}),
            json!({"total": max, "completed": max}),
            json!({"prompt": "private-text"}),
            json!({"phase": "blocked", "ready": 0, "recommended": 0, "running": 3}),
            json!({"phase": "approval", "recommended": 0}),
            json!({"total": 6, "running": 1}),
            json!({"phase": "retry", "ready": 0, "recommended": 0, "running": 1}),
            json!({"phase": "capacity", "recommended": 0, "slots": 2}),
        ] {
            assert_eq!(
                summarize(with(change.clone()).to_string().as_bytes(), true),
                None,
                "{change}"
            );
        }
        let mut missing = snapshot();
        missing.as_object_mut().map(|object| object.remove("slots"));
        assert_eq!(text(&missing), None);
    }

    #[test]
    fn sidebar_status_matches_the_mac_line_for_every_phase() {
        let idle = json!({"ready": 0, "recommended": 0});
        for (changes, expected) in [
            (json!({}), "2/5 · Recommended workers: 2"),
            (json!({"phase": "running", "running": 1}), "2/5 · 1 running"),
            (
                json!({"phase": "approval"}),
                "2/5 · Approval needed in Engine",
            ),
            (json!({"phase": "blocked"}), "2/5 · Blocked in Engine"),
            (
                json!({"phase": "completed", "completed": 5}),
                "5/5 · Mission complete",
            ),
            (json!({"phase": "retry"}), "2/5 · Review retry in Engine"),
            (
                json!({"phase": "capacity", "ready": 3, "slots": 0}),
                "2/5 · Waiting for a worker slot",
            ),
        ] {
            let mut record = snapshot();
            if changes.get("phase").is_some() {
                record = with(idle.clone());
            }
            for (key, value) in changes.as_object().into_iter().flatten() {
                record[key] = value.clone();
            }
            let mission = validate(record.to_string().as_bytes()).expect("valid");
            assert_eq!(mission.sidebar_status(), expected);
        }
    }

    #[test]
    fn workspace_ids_are_uuids_and_refs_are_rejected() {
        assert!(is_workspace_id("22222222-2222-2222-2222-222222222222"));
        assert!(is_workspace_id("A1B2C3D4-0000-4000-8000-00000000000F"));
        for text in [
            "",
            " ",
            "workspace:1",
            "pane:1",
            "1",
            "22222222222222222222222222222222",
            "22222222-2222-2222-2222-22222222222",
            "22222222-2222-2222-2222-2222222222222",
            "2222222g-2222-2222-2222-222222222222",
            " 22222222-2222-2222-2222-22222222222",
        ] {
            assert!(!is_workspace_id(text), "{text:?}");
        }
    }
}
