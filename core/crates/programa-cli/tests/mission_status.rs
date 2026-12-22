//! `programa mission-status` and `workspace-parent` against a recorder that stands in for the Windows app: it
//! keeps each workspace's sidebar status keys, applies `workspace.set_status` the way
//! SidebarMetadata.cs does and answers `not_found` for an unknown workspace, as
//! MainWindow.Control.cs does. Fixtures are synthetic.

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

const TARGET: &str = "22222222-2222-2222-2222-222222222222";
const FOCUSED: &str = "55555555-5555-5555-5555-555555555555";
const CLOSED: &str = "99999999-9999-9999-9999-999999999999";
const INVALID: &str = "Expected an Engine v1 mission snapshot. Use blueprints mission --json.";
const TARGET_ERROR: &str =
    "Error: mission-status: --workspace must be a workspace id from list-workspaces";

type Store = BTreeMap<String, BTreeMap<String, String>>;

/// Two open workspaces. The focused one already shows an older mission line and the target
/// has an unrelated key, so a write to the wrong workspace or key shows up as a diff.
fn seeded() -> Store {
    let keys = |pairs: &[(&str, &str)]| {
        pairs
            .iter()
            .map(|(key, value)| (key.to_string(), value.to_string()))
            .collect::<BTreeMap<_, _>>()
    };
    Store::from([
        (TARGET.to_owned(), keys(&[("build", "green")])),
        (
            FOCUSED.to_owned(),
            keys(&[("engine.mission", "1/5 · 1 running"), ("build", "red")]),
        ),
    ])
}

struct Recorder {
    path: String,
    accepts: Arc<AtomicUsize>,
    frames: Arc<Mutex<Vec<Value>>>,
    store: Arc<Mutex<Store>>,
}

/// A Unix socket file outlives its listener; a pipe name goes away with its handles.
impl Drop for Recorder {
    fn drop(&mut self) {
        #[cfg(unix)]
        let _ = std::fs::remove_file(&self.path);
    }
}

impl Recorder {
    fn start() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let name = format!(
            "pm-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::SeqCst)
        );
        let recorder = Recorder {
            path: endpoint::path(&name),
            accepts: Arc::default(),
            frames: Arc::default(),
            store: Arc::new(Mutex::new(seeded())),
        };
        let (accepts, frames, store) = (
            recorder.accepts.clone(),
            recorder.frames.clone(),
            recorder.store.clone(),
        );
        endpoint::serve(&recorder.path, move |stream| {
            accepts.fetch_add(1, Ordering::SeqCst);
            answer(stream, &frames, &store);
        });
        recorder
    }

    fn accepts(&self) -> usize {
        self.accepts.load(Ordering::SeqCst)
    }

    fn methods(&self) -> Vec<String> {
        let frames = self.frames.lock().unwrap();
        frames
            .iter()
            .map(|frame| frame["method"].as_str().unwrap_or("").to_owned())
            .collect()
    }

    fn store(&self) -> Store {
        self.store.lock().unwrap().clone()
    }

    fn run(&self, args: &[&str], input: &[u8], focused: &str) -> Output {
        let mut child = Command::new(env!("CARGO_BIN_EXE_programa"))
            .args(["--socket", &self.path])
            .args(args)
            .env_remove("PROGRAMA_SOCKET_PASSWORD")
            .env_remove("PROGRAMA_SOCKET_PATH")
            .env_remove("PROGRAMA_SOCKET")
            .env("PROGRAMA_WORKSPACE_ID", focused)
            .env(
                "PROGRAMA_SURFACE_ID",
                "66666666-6666-6666-6666-666666666666",
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        // The CLI may stop reading at its limit; a closed pipe here is expected.
        let _ = child.stdin.take().unwrap().write_all(input);
        child.wait_with_output().unwrap()
    }
}

/// Reads one request, records it, applies it and answers, then waits for the client to
/// close so the answer is never discarded with the connection.
fn answer<S: Read + Write>(stream: S, frames: &Mutex<Vec<Value>>, store: &Mutex<Store>) {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    if reader.read_line(&mut line).unwrap_or(0) == 0 {
        return;
    }
    let frame: Value = serde_json::from_str(&line).unwrap_or(Value::Null);
    frames.lock().unwrap().push(frame.clone());
    let params = &frame["params"];
    let reply = match (frame["method"].as_str(), params["workspace_id"].as_str()) {
        (Some("workspace.set_status"), Some(id)) => {
            let mut store = store.lock().unwrap();
            match store.get_mut(id) {
                Some(keys) => {
                    let key = params["key"].as_str().unwrap_or("").to_owned();
                    let value = params["value"].as_str().unwrap_or("").to_owned();
                    keys.insert(key, value);
                    json!({"id": frame["id"], "ok": true, "result": {}})
                }
                None => json!({"id": frame["id"], "ok": false, "error": {
                    "code": "not_found", "message": format!("workspace '{id}' was not found."),
                }}),
            }
        }
        (Some("workspace.set_parent"), Some(id)) if store.lock().unwrap().contains_key(id) => {
            json!({"id": frame["id"], "ok": true, "result": {
                "ok": true, "workspace_id": id, "parent_workspace_id": params["parent_workspace_id"],
            }})
        }
        (Some("workspace.set_parent"), Some(id)) => {
            json!({"id": frame["id"], "ok": false, "error": {
                "code": "not_found", "message": format!("workspace '{id}' was not found."),
            }})
        }
        _ => json!({"id": frame["id"], "ok": false, "error": {
            "code": "invalid_params", "message": "unexpected request",
        }}),
    };
    let stream = reader.get_mut();
    let _ = stream.write_all(format!("{reply}\n").as_bytes());
    let _ = stream.flush();
    let _ = reader.read_to_end(&mut Vec::new());
}

#[cfg(unix)]
mod endpoint {
    use std::os::unix::net::{UnixListener, UnixStream};

    pub fn path(name: &str) -> String {
        std::env::temp_dir()
            .join(format!("{name}.sock"))
            .to_string_lossy()
            .into_owned()
    }

    pub fn serve(path: &str, handle: impl Fn(UnixStream) + Send + 'static) {
        let _ = std::fs::remove_file(path);
        let listener = UnixListener::bind(path).unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                handle(stream);
            }
        });
    }
}

#[cfg(windows)]
mod endpoint {
    use std::ffi::c_void;
    use std::fs::File;
    use std::os::windows::io::FromRawHandle;

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateNamedPipeW(
            name: *const u16,
            open_mode: u32,
            pipe_mode: u32,
            max_instances: u32,
            out_buffer: u32,
            in_buffer: u32,
            timeout: u32,
            security: *mut c_void,
        ) -> *mut c_void;
        fn ConnectNamedPipe(pipe: *mut c_void, overlapped: *mut c_void) -> i32;
    }

    const PIPE_ACCESS_DUPLEX: u32 = 3;
    const PIPE_UNLIMITED_INSTANCES: u32 = 255;
    const ERROR_PIPE_CONNECTED: i32 = 535;

    pub fn path(name: &str) -> String {
        format!(r"\\.\pipe\programa-{name}")
    }

    fn instance(path: &str) -> File {
        let wide: Vec<u16> = path.encode_utf16().chain(Some(0)).collect();
        // SAFETY: `wide` is a NUL-terminated name that outlives the call; the null security
        // pointer asks for the default descriptor.
        let pipe = unsafe {
            CreateNamedPipeW(
                wide.as_ptr(),
                PIPE_ACCESS_DUPLEX,
                0,
                PIPE_UNLIMITED_INSTANCES,
                4096,
                4096,
                0,
                std::ptr::null_mut(),
            )
        };
        assert_ne!(pipe as isize, -1, "{}", std::io::Error::last_os_error());
        // SAFETY: `pipe` is a valid handle this function owns and hands to the File.
        unsafe { File::from_raw_handle(pipe) }
    }

    /// Each connection takes one instance, so the next is created before the current one
    /// is answered and a client never finds the name missing.
    pub fn serve(path: &str, handle: impl Fn(File) + Send + 'static) {
        let path = path.to_owned();
        let mut next = instance(&path);
        std::thread::spawn(move || loop {
            use std::os::windows::io::AsRawHandle;
            // SAFETY: `next` holds an open pipe handle; a null overlapped pointer blocks.
            let connected = unsafe { ConnectNamedPipe(next.as_raw_handle(), std::ptr::null_mut()) };
            let ready = connected != 0
                || std::io::Error::last_os_error().raw_os_error() == Some(ERROR_PIPE_CONNECTED);
            let current = std::mem::replace(&mut next, instance(&path));
            if ready {
                handle(current);
            }
        });
    }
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

/// The seven Engine phases with the line CLI/CLI+Mission.swift shows for each.
fn phases() -> [(Value, &'static str); 7] {
    [
        (
            snapshot("ready", 2, 0, 3, 2, 2),
            "2/5 · Recommended workers: 2",
        ),
        (snapshot("running", 2, 1, 0, 2, 0), "2/5 · 1 running"),
        (
            snapshot("approval", 2, 0, 0, 2, 0),
            "2/5 · Approval needed in Engine",
        ),
        (
            snapshot("blocked", 2, 0, 0, 2, 0),
            "2/5 · Blocked in Engine",
        ),
        (
            snapshot("completed", 5, 0, 0, 2, 0),
            "5/5 · Mission complete",
        ),
        (
            snapshot("retry", 2, 0, 0, 2, 0),
            "2/5 · Review retry in Engine",
        ),
        (
            snapshot("capacity", 2, 0, 3, 0, 0),
            "2/5 · Waiting for a worker slot",
        ),
    ]
}

/// The sidebar icon and color each phase sends, as CLI/CLI+Mission.swift sends them.
fn indicator(phase: &str) -> Option<(&'static str, &'static str)> {
    match phase {
        "capacity" => Some(("clock", "#8E8E93")),
        "approval" => Some(("hand.raised", "#FF9500")),
        "retry" => Some(("arrow.clockwise", "#FF9500")),
        "blocked" => Some(("exclamationmark.triangle", "#FF3B30")),
        _ => None,
    }
}

fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

#[test]
fn every_phase_writes_only_engine_mission_on_the_named_workspace() {
    for (record, expected) in phases() {
        let recorder = Recorder::start();
        let output = recorder.run(
            &["mission-status", "--workspace", TARGET],
            record.to_string().as_bytes(),
            FOCUSED,
        );
        assert!(output.status.success(), "{record}: {}", stderr(&output));
        assert_eq!(stdout(&output), "OK\n");
        assert_eq!(recorder.methods(), ["workspace.set_status"]);
        let frames = recorder.frames.lock().unwrap();
        let mut params = json!({"workspace_id": TARGET, "key": "engine.mission", "value": expected, "format": "plain"});
        if let Some((icon, color)) = indicator(record["phase"].as_str().unwrap()) {
            params["icon"] = json!(icon);
            params["color"] = json!(color);
        }
        assert_eq!(frames[0]["params"], params, "{record}");
        let mut want = seeded();
        want.get_mut(TARGET)
            .unwrap()
            .insert("engine.mission".into(), expected.into());
        assert_eq!(recorder.store(), want, "{record}");
    }
}

#[test]
fn switching_focus_never_moves_the_write() {
    let recorder = Recorder::start();
    let (first, _) = &phases()[1];
    let (second, expected) = &phases()[4];
    for (record, focused) in [(first, FOCUSED), (second, TARGET)] {
        let flag = format!("--workspace={TARGET}");
        let output = recorder.run(
            &["mission-status", &flag],
            record.to_string().as_bytes(),
            focused,
        );
        assert!(output.status.success(), "{}", stderr(&output));
    }
    assert_eq!(recorder.accepts(), 2);
    let store = recorder.store();
    assert_eq!(store[TARGET]["engine.mission"], *expected);
    assert_eq!(store[FOCUSED], seeded()[FOCUSED]);
}

#[test]
fn a_missing_or_invalid_target_connects_nowhere() {
    let recorder = Recorder::start();
    let (record, _) = &phases()[0];
    let input = record.to_string();
    for args in [
        &["mission-status"][..],
        &["mission-status", "--workspace"][..],
        &["mission-status", "--workspace", ""][..],
        &["mission-status", "--workspace", " "][..],
        &["mission-status", "--workspace", "workspace:1"][..],
        &["mission-status", "--workspace", "pane:1"][..],
        &["mission-status", "--workspace", "1"][..],
        &["mission-status", "--workspace", "private-text"][..],
        &["mission-status", "--workspace", TARGET, "--key", "build"][..],
    ] {
        let output = recorder.run(args, input.as_bytes(), FOCUSED);
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(stderr(&output).starts_with(TARGET_ERROR), "{args:?}");
        assert!(!stderr(&output).contains("private-text"));
    }
    assert_eq!(recorder.accepts(), 0);
    assert_eq!(recorder.store(), seeded());
}

#[test]
fn malformed_or_overlong_input_connects_nowhere() {
    let recorder = Recorder::start();
    let mut overlong = phases()[0].0.to_string().into_bytes();
    overlong.resize(4097, b' ');
    let mut extra = phases()[0].0.clone();
    extra["prompt"] = json!("private-text");
    let inputs: Vec<Vec<u8>> = vec![
        Vec::new(),
        b"private-text".to_vec(),
        b"{}".to_vec(),
        overlong,
        extra.to_string().into_bytes(),
        snapshot("ready", 2, 0, 3, 2, 3).to_string().into_bytes(),
        snapshot("approval", 2, 0, 3, 2, 0).to_string().into_bytes(),
    ];
    for input in &inputs {
        let output = recorder.run(
            &["--json", "mission-status", "--workspace", TARGET],
            input,
            FOCUSED,
        );
        assert_eq!(output.status.code(), Some(1));
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stdout).unwrap(),
            json!({"ok": false, "error": INVALID})
        );
        assert!(
            !stdout(&output).contains("private-text") && !stderr(&output).contains("private-text")
        );
    }
    assert_eq!(recorder.accepts(), 0);
    assert_eq!(recorder.store(), seeded());
}

#[test]
fn a_closed_workspace_from_a_stale_snapshot_changes_nothing() {
    let recorder = Recorder::start();
    let (record, _) = &phases()[1];
    let output = recorder.run(
        &["mission-status", "--workspace", CLOSED],
        record.to_string().as_bytes(),
        FOCUSED,
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    assert_eq!(
        stderr(&output).trim(),
        format!("Error: workspace '{CLOSED}' was not found.")
    );
    assert_eq!(recorder.methods(), ["workspace.set_status"]);
    assert_eq!(recorder.store(), seeded());
}

#[test]
fn json_success_and_help_are_machine_readable() {
    let recorder = Recorder::start();
    let (record, _) = &phases()[3];
    let output = recorder.run(
        &["--json", "mission-status", "--workspace", TARGET],
        record.to_string().as_bytes(),
        FOCUSED,
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&output.stdout).unwrap(),
        json!({"ok": true})
    );
    let help = recorder.run(&["mission-status", "--help"], b"", FOCUSED);
    assert!(help.status.success());
    assert!(stdout(&help).contains("engine.mission"));
    assert_eq!(recorder.accepts(), 1);
}

#[test]
fn a_missing_app_is_reported_without_a_write() {
    let (record, _) = &phases()[0];
    let missing = Recorder {
        path: endpoint::path(&format!("pm-missing-{}", std::process::id())),
        accepts: Arc::default(),
        frames: Arc::default(),
        store: Arc::default(),
    };
    let output = missing.run(
        &["mission-status", "--workspace", TARGET],
        record.to_string().as_bytes(),
        FOCUSED,
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr(&output).contains("Programa is not running"));
}

#[test]
fn the_preview_stays_offline_with_an_app_listening() {
    let recorder = Recorder::start();
    for (record, _) in phases() {
        for args in [&["mission"][..], &["--json", "mission"][..]] {
            let output = recorder.run(args, record.to_string().as_bytes(), FOCUSED);
            assert!(output.status.success(), "{record}");
        }
    }
    assert_eq!(recorder.accepts(), 0);
    assert_eq!(recorder.store(), seeded());
}

#[test]
fn workspace_parent_groups_and_ungroups_only_the_named_workspaces() {
    for (flags, parent) in [
        (&["--parent", FOCUSED][..], json!(FOCUSED)),
        (&["--clear"][..], Value::Null),
    ] {
        let recorder = Recorder::start();
        let args = [&["workspace-parent", "--workspace", TARGET], flags].concat();
        let output = recorder.run(&args, b"", FOCUSED);
        assert!(output.status.success(), "{}", stderr(&output));
        assert_eq!(stdout(&output), "OK\n");
        let json_args = [&["--json"], &args[..]].concat();
        let output = recorder.run(&json_args, b"", FOCUSED);
        assert_eq!(
            serde_json::from_slice::<Value>(&output.stdout).unwrap(),
            json!({"ok": true, "workspace_id": TARGET, "parent_workspace_id": parent})
        );
        assert_eq!(
            recorder.methods(),
            ["workspace.set_parent", "workspace.set_parent"]
        );
        for frame in recorder.frames.lock().unwrap().iter() {
            assert_eq!(
                frame["params"],
                json!({"workspace_id": TARGET, "parent_workspace_id": parent})
            );
        }
        assert_eq!(recorder.store(), seeded());
    }
}

#[test]
fn workspace_parent_without_two_explicit_choices_connects_nowhere() {
    let recorder = Recorder::start();
    for args in [
        &["workspace-parent"][..],
        &["workspace-parent", "--parent", FOCUSED][..],
        &["workspace-parent", "--clear"][..],
        &["workspace-parent", "--workspace", TARGET][..],
        &["workspace-parent", "--workspace", TARGET, "--parent"][..],
        &["workspace-parent", "--workspace", TARGET, "--parent", ""][..],
        &[
            "workspace-parent",
            "--workspace",
            TARGET,
            "--parent",
            "workspace:1",
        ][..],
        &[
            "workspace-parent",
            "--workspace",
            TARGET,
            "--parent",
            FOCUSED,
            "--clear",
        ][..],
        &[
            "workspace-parent",
            "--workspace",
            "workspace:1",
            "--parent",
            FOCUSED,
        ][..],
        &[
            "workspace-parent",
            "--workspace",
            TARGET,
            "--clear",
            "extra",
        ][..],
    ] {
        let output = recorder.run(args, b"", FOCUSED);
        assert_eq!(output.status.code(), Some(2), "{args:?}");
        assert!(stderr(&output).contains("workspace-parent"), "{args:?}");
    }
    assert_eq!(recorder.accepts(), 0);
}

#[test]
fn workspace_parent_reports_a_closed_workspace() {
    let recorder = Recorder::start();
    let args = [
        "workspace-parent",
        "--workspace",
        CLOSED,
        "--parent",
        TARGET,
    ];
    let output = recorder.run(&args, b"", FOCUSED);
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr(&output).contains("was not found"));
}
