//! `programa run-job <name> -- <command> [args...]`, as macOS (CLI/CLI+Jobs.swift): runs a build or
//! test in this terminal with its streams passed through, shows it in the workspace's sidebar while it
//! runs, then reports `succeeded` (exit 0), `failed` (any other exit) or `exited` (ended by Ctrl+C or
//! Ctrl+Break), and exits with the command's own status.

use serde_json::{json, Value};

use crate::{resolve_socket_path, transport, Env};

const USAGE: &str = "programa run-job <name> -- <command> [args...]";

/// `STATUS_CONTROL_C_EXIT`: the exit code of a console program ended by Ctrl+C or Ctrl+Break.
const CONTROL_C_EXIT: i32 = 0xC000_013A_u32 as i32;

pub(crate) fn run_job(args: &[String], env: Env) -> i32 {
    let (name, command) = match parse(args) {
        Ok(parsed) => parsed,
        Err(message) => {
            eprintln!("Error: {message}");
            return 2;
        }
    };
    let (Some(workspace), Some(surface)) = (
        env("PROGRAMA_WORKSPACE_ID").filter(|id| !id.is_empty()),
        env("PROGRAMA_SURFACE_ID").filter(|id| !id.is_empty()),
    ) else {
        eprintln!("Error: Run this command from a Programa terminal.");
        return 1;
    };
    let path = resolve_socket_path(None, env);
    let job = new_uuid();
    // The app marks the job exited once this pid is gone, even with no final report.
    let mut params = json!({
        "workspace_id": workspace, "surface_id": surface, "job_id": job, "name": name, "state": "running",
        "pid": std::process::id(),
    });
    if let Err(message) = report(&path, &params) {
        eprintln!("Error: {message}");
        return 1;
    }
    params.as_object_mut().map(|object| object.remove("pid"));

    crate::system::ignore_ctrl_c();
    let (state, code) = match resolve_program(&command[0], env).map(|program| {
        std::process::Command::new(program)
            .args(&command[1..])
            .status()
    }) {
        Some(Ok(status)) => outcome(status.code()),
        Some(Err(err)) => {
            eprintln!("{}: {err}", command[0]);
            ("failed", 126)
        }
        None => {
            eprintln!("{}: not found", command[0]);
            ("failed", 127)
        }
    };
    params.as_object_mut().map(|object| object.remove("name"));
    params["state"] = json!(state);
    if let Err(message) = report(&path, &params) {
        eprintln!("Could not report the job result. {message}");
    }
    code
}

fn parse(args: &[String]) -> Result<(String, Vec<String>), String> {
    match args {
        [name, separator, command @ ..] if separator == "--" && !command.is_empty() => {
            let name = name.trim();
            if name.is_empty() || name.len() > 128 || name.contains(['\n', '\r']) {
                return Err("the job name must be 1 to 128 bytes on one line".to_owned());
            }
            Ok((name.to_owned(), command.to_vec()))
        }
        _ => Err(USAGE.to_owned()),
    }
}

/// The state to report and the code to exit with, for the command's exit code (None: ended by a signal).
fn outcome(code: Option<i32>) -> (&'static str, i32) {
    match code {
        Some(0) => ("succeeded", 0),
        Some(CONTROL_C_EXIT) | None => ("exited", code.unwrap_or(130)),
        Some(code) => ("failed", code),
    }
}

fn report(path: &str, params: &Value) -> Result<(), String> {
    let line = json!({ "id": 1, "method": "surface.report_job", "params": params }).to_string();
    let reply = transport::round_trip(path, &line).map_err(|err| match err {
        transport::TransportError::NotRunning => format!(
            "Programa is not running (no {} at {path})",
            transport::ENDPOINT_KIND
        ),
        transport::TransportError::Io(err) => err.to_string(),
    })?;
    crate::parse_response(&reply).map(|_| ())
}

/// The command as a shell finds it: a path as given, else the first PATH folder holding it with one of
/// PATHEXT's extensions, so `npm` finds `npm.cmd` (which Rust then runs with its batch-file quoting).
fn resolve_program(program: &str, env: Env) -> Option<std::path::PathBuf> {
    let given = std::path::Path::new(program);
    if !cfg!(windows) || given.components().count() > 1 || given.is_absolute() {
        return Some(given.to_path_buf());
    }
    let extensions: Vec<String> = env("PATHEXT")
        .unwrap_or_else(|| ".COM;.EXE;.BAT;.CMD".to_owned())
        .split(';')
        .filter(|ext| !ext.is_empty())
        .map(str::to_owned)
        .collect();
    let names: Vec<String> = if given.extension().is_some() {
        vec![program.to_owned()]
    } else {
        extensions
            .iter()
            .map(|ext| format!("{program}{ext}"))
            .collect()
    };
    let path = env("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .flat_map(|dir| names.iter().map(move |name| dir.join(name)))
        .find(|file| file.is_file())
}

/// A random version 4 UUID, from the standard library's per-process random hash keys and the clock.
fn new_uuid() -> String {
    use std::hash::{BuildHasher, Hasher};
    let half = |salt: u64| {
        let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
        hasher.write_u64(salt);
        hasher.write_u128(
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |time| time.as_nanos()),
        );
        hasher.write_u32(std::process::id());
        hasher.finish()
    };
    let mut bytes = [0u8; 16];
    bytes[..8].copy_from_slice(&half(1).to_le_bytes());
    bytes[8..].copy_from_slice(&half(2).to_le_bytes());
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|byte| format!("{byte:02X}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(args: &[&str]) -> Vec<String> {
        args.iter().map(|arg| (*arg).to_owned()).collect()
    }

    #[test]
    fn parses_a_name_and_a_command() {
        assert_eq!(
            parse(&strings(&["Unit tests", "--", "cargo", "test"])),
            Ok(("Unit tests".to_owned(), strings(&["cargo", "test"])))
        );
        for bad in [
            &["x"][..],
            &["x", "--"],
            &["x", "cargo"],
            &[" ", "--", "a"],
            &["a\nb", "--", "a"],
        ] {
            assert!(parse(&strings(bad)).is_err(), "{bad:?}");
        }
        assert!(parse(&strings(&[&"x".repeat(129), "--", "a"])).is_err());
    }

    #[test]
    fn exit_codes_become_states() {
        assert_eq!(outcome(Some(0)), ("succeeded", 0));
        assert_eq!(outcome(Some(3)), ("failed", 3));
        assert_eq!(outcome(Some(CONTROL_C_EXIT)), ("exited", CONTROL_C_EXIT));
        assert_eq!(outcome(None), ("exited", 130));
    }

    #[test]
    fn job_ids_are_distinct_v4_uuids() {
        let (a, b) = (new_uuid(), new_uuid());
        assert_ne!(a, b);
        assert_eq!(a.len(), 36);
        assert_eq!(&a[14..15], "4");
        assert!("89AB".contains(&a[19..20]));
    }

    #[cfg(windows)]
    #[test]
    fn finds_a_batch_file_through_pathext() {
        let dir = std::env::temp_dir().join(format!("programa-run-job-{}", new_uuid()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("tool.cmd"), "@exit /b 0").unwrap();
        let folder = dir.display().to_string();
        let env = move |key: &str| match key {
            "PATH" => Some(folder.clone()),
            // The file system ignores case, so the found name is the extension as PATHEXT spells it.
            "PATHEXT" => Some(".EXE;.cmd".to_owned()),
            _ => None,
        };
        assert_eq!(resolve_program("tool", &env), Some(dir.join("tool.cmd")));
        assert_eq!(resolve_program("missing", &env), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
