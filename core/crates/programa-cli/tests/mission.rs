use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Output, Stdio};

fn cli(args: &[&str], input: &[u8]) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_programa"))
        .args(["--socket", "unavailable-mission-test-endpoint"])
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if !input.is_empty() {
        child.stdin.take().unwrap().write_all(input).unwrap();
    }
    child.wait_with_output().unwrap()
}

fn snapshot(
    phase: &str,
    completed: u64,
    running: u64,
    ready: u64,
    slots: u64,
    recommended: u64,
) -> Value {
    json!({
        "version": 1, "phase": phase, "total": 5, "completed": completed,
        "running": running, "ready": ready, "slots": slots, "recommended": recommended
    })
}

#[test]
fn reports_every_engine_phase_without_a_running_app() {
    for (record, expected) in [
        (snapshot("ready", 2, 0, 3, 2, 1), "Recommended workers: 1"),
        (snapshot("running", 2, 2, 0, 2, 0), "2 running"),
        (
            snapshot("approval", 2, 1, 0, 2, 0),
            "Decide in Engine whether to approve this step. This report grants no access.",
        ),
        (
            snapshot("blocked", 2, 0, 0, 2, 0),
            "Blocked. Check the run status in Engine to see why.",
        ),
        (
            snapshot("retry", 2, 0, 0, 2, 0),
            "In Engine, check what the failed step already did before retrying.",
        ),
        (snapshot("capacity", 2, 0, 3, 0, 0), "free worker slot"),
        (snapshot("completed", 5, 0, 0, 2, 0), "Mission complete"),
    ] {
        let output = cli(&["mission"], record.to_string().as_bytes());
        assert!(output.status.success(), "{record}");
        assert!(String::from_utf8(output.stdout).unwrap().contains(expected));
    }
    assert!(cli(&["mission", "--help"], b"").status.success());
    assert!(!cli(&["mission", "extra"], b"").status.success());
}

const INVALID: &str = "Expected an Engine v1 mission snapshot. Use blueprints mission --json.";

#[test]
fn plain_text_errors_stay_on_stderr() {
    let output = cli(&["mission"], b"private-text");
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        format!("Error: {INVALID}")
    );
}

fn rejected(input: &[u8]) {
    let output = cli(&["--json", "mission"], input);
    assert_eq!(output.status.code(), Some(1));
    assert_eq!(
        String::from_utf8_lossy(&output.stderr).trim(),
        format!("Error: {INVALID}")
    );
    let error: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(error, json!({"ok": false, "error": INVALID}));
}

#[test]
fn json_round_trips_only_a_bounded_consistent_snapshot() {
    let record = snapshot("ready", 2, 0, 3, 2, 2);
    let mut input = record.to_string().into_bytes();
    input.resize(4096, b' ');
    let output = cli(&["--json", "mission"], &input);
    assert!(output.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap(),
        record
    );
    input.push(b' ');
    rejected(&input);
    rejected(b"");
    rejected(b"private-text");
    rejected(b"{}");
    for (key, value) in [
        ("prompt", json!("private-text")),
        ("version", json!(2)),
        ("phase", json!("private-text")),
        ("total", json!(true)),
        ("running", json!(-1)),
        ("completed", json!(i64::MAX)),
        ("ready", json!(4)),
        ("slots", json!(101)),
        ("recommended", json!(3)),
    ] {
        let mut invalid = record.clone();
        invalid[key] = value;
        rejected(invalid.to_string().as_bytes());
    }
    for invalid in [
        snapshot("approval", 2, 0, 3, 2, 0),
        snapshot("blocked", 2, 3, 0, 2, 0),
        snapshot("capacity", 2, 0, 3, 2, 0),
        snapshot("completed", 3, 0, 0, 2, 0),
        snapshot("retry", 2, 1, 0, 2, 0),
        snapshot("running", 2, 0, 0, 2, 0),
        snapshot("ready", 2, 1, 2, 2, 2),
        snapshot("ready", 2, 0, 2, 2, 0),
    ] {
        rejected(invalid.to_string().as_bytes());
    }
}
