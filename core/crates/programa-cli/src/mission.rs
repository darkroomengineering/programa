//! `programa mission`: summarize one Engine v1 mission snapshot read from stdin, as
//! CLI/CLI+Mission.swift does on macOS. It opens no pipe, starts no workers and never
//! echoes the input.

use std::io::{IsTerminal, Read};

use serde_json::{json, Map, Value};

const LIMIT: usize = 4096;

pub(crate) const USAGE: &str = "Usage: programa [--json] mission < mission.json

Read one Engine mission snapshot from standard input. Show progress,
available worker slots and the next step without launching any agents.
Use --json to emit the validated counts and phase.
";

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
            Phase::Approval => "Human approval required. Review the gate in Engine.".to_owned(),
            Phase::Blocked => "Blocked. Check the failed stage in Engine.".to_owned(),
            Phase::Completed => "Mission complete.".to_owned(),
            Phase::Retry => "Review the failed stage before retrying in Engine.".to_owned(),
            Phase::Capacity => "Waiting for a free worker slot.".to_owned(),
        }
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
            ("approval", json!({}), "Human approval"),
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
}
