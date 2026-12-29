//! The terminal host, `programa-host.exe`: the process that owns each terminal's ConPTY and shell,
//! so they keep running when Programa quits or crashes, and the app reattaches to them on its
//! next launch (docs/plans/detached-sessions.md on macOS). It runs a session exactly as the app
//! did, keeps the last 4 MB of its output, and forwards that output to the attached app.
//!
//! Wire protocol, one named pipe (`PROGRAMA_HOST_PIPE`, a random name only the app knows), each
//! connection opening with one JSON line `{"token", "op", ...}` answered by one JSON line
//! `{"ok": true, ...}` or `{"ok": false, "error"}`:
//!
//! - `attach {id}` / `spawn {id, config}`: the output channel. After the answer (`pid`, and
//!   `replay`, how many bytes of past output follow), the host writes the session's output.
//! - `input {id}`: the input channel. After the answer, everything the app writes is typed.
//! - `resize {id, cols, rows, cell_width, cell_height}`, `kill {id}`, `retain {ids}`, `list`.
//!
//! Output and input use separate connections: Windows serializes reads and writes on one
//! synchronous handle, so a blocked read would hold up a write.

// The server is Windows-only; elsewhere only the client half and the replay buffer are used.
#![cfg_attr(not(windows), allow(dead_code))]

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
#[cfg(windows)]
use std::os::windows::fs::OpenOptionsExt;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Past output kept for a reattach.
pub const MAX_REPLAY: usize = 4 * 1024 * 1024;
/// Maximum bytes accepted in a single protocol header line (excluding `\n`).
pub const MAX_LINE_BYTES: usize = 4 * 1024 * 1024;
/// How long the host waits with no session before it exits.
pub const IDLE_EXIT: Duration = Duration::from_secs(60);

/// A named-pipe connection paired with a read buffer so protocol lines can be
/// read in chunks without losing any replay or input bytes that follow `\n`.
pub struct HostStream(BufReader<File>);

impl HostStream {
    pub fn new(file: File) -> Self {
        Self(BufReader::new(file))
    }

    pub fn into_inner(self) -> File {
        self.0.into_inner()
    }
}

impl Read for HostStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf)
    }
}

impl BufRead for HostStream {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        self.0.fill_buf()
    }

    fn consume(&mut self, amt: usize) {
        self.0.consume(amt)
    }
}

impl Write for HostStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.get_mut().write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.get_mut().flush()
    }
}

/// What the app puts in a terminal's config to run it in the host.
#[derive(Deserialize, Serialize, Clone, Debug)]
pub struct HostConfig {
    pub pipe: String,
    pub token: String,
    pub id: String,
}

/// One newline-delimited line from a buffered reader, leaving any bytes after
/// `\n` intact in the reader's buffer. At most `MAX_LINE_BYTES` (4 MiB).
pub fn read_line(reader: &mut impl BufRead) -> io::Result<String> {
    let mut line = Vec::new();
    loop {
        let chunk = match reader.fill_buf() {
            Ok([]) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "the host closed the pipe",
                ));
            }
            Ok(chunk) => chunk,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        };

        if let Some(newline) = chunk.iter().position(|&byte| byte == b'\n') {
            if line.len() + newline > MAX_LINE_BYTES {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "request too long",
                ));
            }
            line.extend_from_slice(&chunk[..newline]);
            reader.consume(newline + 1);
            return String::from_utf8(line)
                .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error));
        }

        if line.len() + chunk.len() > MAX_LINE_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "request too long",
            ));
        }
        let len = chunk.len();
        line.extend_from_slice(chunk);
        reader.consume(len);
    }
}

fn connect(pipe: &str) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true).write(true);
    #[cfg(windows)]
    options.security_qos_flags(0x0001_0000); // SECURITY_IDENTIFICATION

    // Every instance busy (ERROR_PIPE_BUSY): the host makes the next one at once.
    for _ in 0..100 {
        match options.open(pipe) {
            Err(error) if error.raw_os_error() == Some(231) => {
                std::thread::sleep(Duration::from_millis(10))
            }
            other => return other,
        }
    }
    Err(io::Error::new(
        io::ErrorKind::TimedOut,
        "the terminal host is busy",
    ))
}

/// Sends a request; the stream (for `attach`, `spawn` and `input`, the channel) and the answer.
/// A refusal is an error whose kind is NotFound for a session the host does not have.
pub fn request(host: &HostConfig, mut body: Value) -> io::Result<(HostStream, Value)> {
    let mut stream = HostStream::new(connect(&host.pipe)?);
    body["token"] = json!(host.token);
    body["version"] = json!(1);
    stream.write_all(format!("{body}\n").as_bytes())?;
    let answer: Value = serde_json::from_str(&read_line(&mut stream)?)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    if answer["ok"] != true {
        let error = answer["error"].as_str().unwrap_or("refused").to_owned();
        let kind = if error == "not_found" {
            io::ErrorKind::NotFound
        } else {
            io::ErrorKind::Other
        };
        return Err(io::Error::new(kind, error));
    }
    Ok((stream, answer))
}

/// A session's output: the replay buffer and the app receiving it.
#[derive(Default)]
struct Output {
    replay: VecDeque<u8>,
    client: Option<File>,
}

impl Output {
    fn push(&mut self, bytes: &[u8]) {
        // Trim before appending so crossing the limit never doubles a full deque.
        let mut incoming = bytes;
        if self.replay.len() + bytes.len() > MAX_REPLAY {
            let excess = self.replay.len() + bytes.len() - MAX_REPLAY;
            // The first line boundary in the retained window may be in the new chunk.
            let cut = self
                .replay
                .iter()
                .chain(bytes)
                .skip(excess)
                .position(|&byte| byte == b'\n')
                .map_or(excess, |offset| excess + offset + 1);
            let old = cut.min(self.replay.len());
            self.replay.drain(..old);
            incoming = &bytes[cut - old..];
        }
        let needed = self.replay.len() + incoming.len();
        if needed > self.replay.capacity() {
            // Irregular read sizes can otherwise grow the allocation past MAX_REPLAY.
            self.replay
                .reserve_exact(needed.next_power_of_two() - self.replay.len());
        }
        self.replay.extend(incoming);
        if let Some(client) = self.client.as_mut() {
            if client.write_all(bytes).is_err() {
                self.client = None;
            }
        }
    }
}

struct Hosted {
    session: crate::ProgramaTerminalSession,
    output: Arc<Mutex<Output>>,
}

type Sessions = Arc<Mutex<HashMap<String, Arc<Hosted>>>>;

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The host's main loop: a pipe instance per connection, a thread each; exits a minute after its
/// last session ended.
#[cfg(windows)]
pub fn serve(pipe: &str, token: &str, idle_exit: Option<Duration>) -> io::Result<()> {
    use std::os::windows::io::FromRawHandle;
    use windows_sys::Win32::Foundation::{
        CloseHandle, GetLastError, ERROR_PIPE_CONNECTED, INVALID_HANDLE_VALUE,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_ACCESS_DUPLEX,
    };
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS,
        PIPE_TYPE_BYTE, PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
    };

    let sessions: Sessions = Arc::default();
    watch(sessions.clone(), idle_exit);
    let name: Vec<u16> = pipe.encode_utf16().chain(std::iter::once(0)).collect();
    let mut first = true;
    loop {
        // The first instance must be ours: a pipe someone else made already is refused.
        let flags = PIPE_ACCESS_DUPLEX
            | if first {
                FILE_FLAG_FIRST_PIPE_INSTANCE
            } else {
                0
            };
        let handle = unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                flags,
                PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
                PIPE_UNLIMITED_INSTANCES,
                65536,
                65536,
                0,
                std::ptr::null(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            if first {
                return Err(io::Error::last_os_error());
            }
            std::thread::sleep(Duration::from_millis(100));
            continue;
        }
        first = false;
        let connected = unsafe { ConnectNamedPipe(handle, std::ptr::null_mut()) } != 0
            || unsafe { GetLastError() } == ERROR_PIPE_CONNECTED;
        if !connected {
            unsafe { CloseHandle(handle) };
            continue;
        }
        let stream = unsafe { File::from_raw_handle(handle as _) };
        let (sessions, token) = (sessions.clone(), token.to_owned());
        std::thread::spawn(move || {
            let _ = handle_connection(stream, &sessions, &token);
        });
    }
}

/// Drops sessions whose shell exited (closing their app's output channel), and exits the process
/// once there has been no session for a minute.
fn watch(sessions: Sessions, idle_exit: Option<Duration>) {
    std::thread::spawn(move || {
        let mut idle_since = Instant::now();
        loop {
            std::thread::sleep(Duration::from_millis(500));
            let mut map = lock(&sessions);
            map.retain(|_, hosted| !hosted.session.state.terminated.load(Ordering::Acquire));
            if !map.is_empty() {
                idle_since = Instant::now();
            } else if idle_exit.is_some_and(|limit| idle_since.elapsed() > limit) {
                std::process::exit(0);
            }
        }
    });
}

fn answer(stream: &mut impl Write, value: Value) -> io::Result<()> {
    stream.write_all(format!("{value}\n").as_bytes())
}

fn handle_connection(stream: File, sessions: &Sessions, token: &str) -> io::Result<()> {
    let mut stream = HostStream::new(stream);
    let request: Value = serde_json::from_str(&read_line(&mut stream)?).unwrap_or(Value::Null);
    if request["token"].as_str() != Some(token) {
        return answer(&mut stream, json!({ "ok": false, "error": "unauthorized" }));
    }
    if request["version"] != 1 {
        return answer(
            &mut stream,
            json!({ "ok": false, "error": "unsupported version" }),
        );
    }
    let id = request["id"].as_str().unwrap_or_default().to_owned();
    let find = || lock(sessions).get(&id).cloned();
    match request["op"].as_str().unwrap_or_default() {
        "spawn" => {
            if find().is_some() {
                return answer(&mut stream, json!({ "ok": false, "error": "exists" }));
            }
            let output = Arc::new(Mutex::new(Output::default()));
            let tap_output = output.clone();
            let config: crate::CreateConfig =
                match serde_json::from_value(request["config"].clone()) {
                    Ok(config) => config,
                    Err(error) => {
                        return answer(
                            &mut stream,
                            json!({ "ok": false, "error": error.to_string() }),
                        )
                    }
                };
            let tap: crate::Tap = Box::new(move |bytes: &[u8]| lock(&tap_output).push(bytes));
            let session = match crate::ProgramaTerminalSession::spawn_with(config, Some(tap), true)
            {
                Ok(session) => session,
                Err(error) => return answer(&mut stream, json!({ "ok": false, "error": error })),
            };
            let hosted = Arc::new(Hosted { session, output });
            lock(sessions).insert(id, hosted.clone());
            attach(&hosted, stream.into_inner())
        }
        "attach" => match find() {
            Some(hosted) => attach(&hosted, stream.into_inner()),
            None => answer(&mut stream, json!({ "ok": false, "error": "not_found" })),
        },
        "input" => {
            let Some(hosted) = find() else {
                return answer(&mut stream, json!({ "ok": false, "error": "not_found" }));
            };
            answer(&mut stream, json!({ "ok": true }))?;
            let mut buffer = [0u8; 65536];
            loop {
                let read = stream.read(&mut buffer)?;
                if read == 0 {
                    return Ok(());
                }
                hosted.session.type_input(&buffer[..read]);
            }
        }
        "resize" => {
            let Some(hosted) = find() else {
                return answer(&mut stream, json!({ "ok": false, "error": "not_found" }));
            };
            let number = |key: &str, fallback: u16| {
                request[key]
                    .as_u64()
                    .map_or(fallback, |value| value.min(u64::from(u16::MAX)) as u16)
            };
            hosted.session.resize_to(
                number("cols", 80),
                number("rows", 24),
                number("cell_width", 8),
                number("cell_height", 16),
            );
            answer(&mut stream, json!({ "ok": true }))
        }
        "kill" => {
            lock(sessions).remove(&id);
            answer(&mut stream, json!({ "ok": true }))
        }
        "retain" => {
            let keep: HashSet<String> = request["ids"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect();
            let mut map = lock(sessions);
            let before = map.len();
            map.retain(|id, _| keep.contains(id));
            let killed = before - map.len();
            drop(map);
            answer(&mut stream, json!({ "ok": true, "killed": killed }))
        }
        "list" => {
            let listed: Vec<Value> = lock(sessions)
                .iter()
                .map(|(id, hosted)| json!({ "id": id, "pid": hosted.session.shell_pid, "attached": lock(&hosted.output).client.is_some() }))
                .collect();
            answer(&mut stream, json!({ "ok": true, "sessions": listed }))
        }
        _ => answer(&mut stream, json!({ "ok": false, "error": "unknown op" })),
    }
}

/// Makes `stream` the session's output channel: the answer, the past output, then live output,
/// all under the output lock so nothing is missed or sent twice. An earlier app's channel closes.
fn attach(hosted: &Hosted, mut stream: File) -> io::Result<()> {
    let mut output = lock(&hosted.output);
    answer(
        &mut stream,
        json!({ "ok": true, "pid": hosted.session.shell_pid, "replay": output.replay.len() }),
    )?;
    let (first, second) = output.replay.as_slices();
    stream.write_all(first)?;
    stream.write_all(second)?;
    output.client = Some(stream);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    struct CountingReader<R> {
        inner: R,
        reads: usize,
        inject_eintr_once: bool,
    }

    impl<R: Read> Read for CountingReader<R> {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.inject_eintr_once {
                self.inject_eintr_once = false;
                return Err(io::Error::from(io::ErrorKind::Interrupted));
            }
            self.reads += 1;
            self.inner.read(buf)
        }
    }

    #[test]
    fn replay_capacity_stays_bounded_after_wrapping() {
        let mut output = Output::default();
        let block = [b'a'; 65536];
        for _ in 0..MAX_REPLAY / block.len() {
            output.push(&block);
        }
        output.push(b"xyz");
        assert_eq!(output.replay.len(), MAX_REPLAY);
        assert!(output
            .replay
            .iter()
            .take(MAX_REPLAY - 3)
            .all(|&b| b == b'a'));
        assert!(output.replay.iter().rev().copied().take(3).eq(*b"zyx"));
        assert!(
            output.replay.capacity() <= MAX_REPLAY,
            "retained {} bytes for {} replay bytes",
            output.replay.capacity(),
            output.replay.len()
        );
    }

    #[test]
    fn oversized_replay_discards_the_partial_line_in_the_new_chunk() {
        let mut output = Output::default();
        output.push(b"prior output");
        let mut chunk = vec![b'x'; MAX_REPLAY + 1];
        chunk.extend_from_slice(b"\nnext\x00\xff");
        output.push(&chunk);
        assert!(output.replay.iter().copied().eq(*b"next\x00\xff"));
        assert!(output.replay.capacity() <= MAX_REPLAY);
    }

    #[test]
    fn the_replay_keeps_the_newest_output_from_a_line_start() {
        let mut output = Output::default();
        let line = "x".repeat(1023) + "\n";
        for _ in 0..(MAX_REPLAY / 1024 + 10) {
            output.push(line.as_bytes());
        }
        assert!(output.replay.len() <= MAX_REPLAY);
        assert_eq!(output.replay.front(), Some(&b'x'));
        assert_eq!(
            output.replay.len() % 1024,
            0,
            "only whole lines are dropped"
        );
    }

    #[test]
    fn read_line_buffers_large_lines_and_preserves_trailing_payload() {
        let payload = "a".repeat(512 * 1024);
        let trailing: &[u8] = &[0xff, 0x00, 0xfe, b'o', b'k', b'\n'];
        let mut wire = Vec::with_capacity(payload.len() + 1 + trailing.len());
        wire.extend_from_slice(payload.as_bytes());
        wire.push(b'\n');
        wire.extend_from_slice(trailing);

        let reader = CountingReader {
            inner: Cursor::new(wire),
            reads: 0,
            inject_eintr_once: true,
        };
        let mut buffered = BufReader::new(reader);

        let line = read_line(&mut buffered).unwrap();
        assert_eq!(line, payload);
        assert!(
            buffered.get_ref().reads <= 128,
            "expected buffered reads, got {} read() calls",
            buffered.get_ref().reads
        );

        let mut rest = Vec::new();
        buffered.read_to_end(&mut rest).unwrap();
        assert_eq!(rest, trailing);
    }

    #[test]
    fn read_line_accepts_exact_cap_even_with_trailing_bytes_in_same_chunk() {
        let payload = "z".repeat(MAX_LINE_BYTES);
        let trailing = b"replay-tail";
        let mut wire = Vec::with_capacity(payload.len() + 1 + trailing.len());
        wire.extend_from_slice(payload.as_bytes());
        wire.push(b'\n');
        wire.extend_from_slice(trailing);

        let mut buffered = BufReader::new(Cursor::new(wire));
        let line = read_line(&mut buffered).unwrap();
        assert_eq!(line.len(), MAX_LINE_BYTES);

        let mut rest = Vec::new();
        buffered.read_to_end(&mut rest).unwrap();
        assert_eq!(rest, trailing);
    }

    #[test]
    fn read_line_rejects_over_cap_with_or_without_newline() {
        let mut with_newline = vec![b'x'; MAX_LINE_BYTES + 1];
        with_newline.push(b'\n');
        let err = read_line(&mut BufReader::new(Cursor::new(with_newline))).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        assert_eq!(err.to_string(), "request too long");

        let without_newline = vec![b'y'; MAX_LINE_BYTES + 64];
        let err = read_line(&mut BufReader::new(Cursor::new(without_newline))).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
        assert_eq!(err.to_string(), "request too long");
    }

    #[test]
    fn read_line_handles_empty_eof_and_invalid_utf8() {
        let mut empty_line = BufReader::new(Cursor::new(b"\nrest".as_slice()));
        assert_eq!(read_line(&mut empty_line).unwrap(), "");
        let mut rest = Vec::new();
        empty_line.read_to_end(&mut rest).unwrap();
        assert_eq!(rest, b"rest");

        let eof_empty = read_line(&mut BufReader::new(Cursor::new(b"".as_slice()))).unwrap_err();
        assert_eq!(eof_empty.kind(), io::ErrorKind::UnexpectedEof);

        let eof_partial =
            read_line(&mut BufReader::new(Cursor::new(b"unterminated".as_slice()))).unwrap_err();
        assert_eq!(eof_partial.kind(), io::ErrorKind::UnexpectedEof);

        let bad_utf8 = read_line(&mut BufReader::new(Cursor::new(
            [0xff, 0xfe, b'\n'].as_slice(),
        )))
        .unwrap_err();
        assert_eq!(bad_utf8.kind(), io::ErrorKind::InvalidData);
    }
}
