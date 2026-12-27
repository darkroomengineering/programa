//! Per-session write-ahead log (WAL) of PTY output.
//!
//! One file per session at `<state_root>/sessions/<id>/wal`, appended to
//! continuously by the session's single PTY reader thread so the WAL is
//! always current, whether or not a client is attached. This is what makes
//! a session survive client death by construction: the daemon, not the
//! client, is the sole reader of the PTY master, so output is captured
//! regardless of who (if anyone) is attached.
//!
//! Offsets are a monotonically increasing byte counter since the session
//! was created (never reset by truncation), matching the "replay from
//! offset" semantics `session.read`/`session.attach` expose. Each WAL file
//! begins with a 16-byte self-describing header (`HEADER_MAGIC` +
//! little-endian `base_offset`), so `total_len` is always `base_offset +
//! payload_len` and offsets stay valid across daemon restarts without a
//! separate metadata sidecar. Compaction writes a complete replacement file
//! (header + tail bytes), syncs it once, atomically renames it over the live
//! WAL, and syncs the parent directory once. Startup also completes any
//! legacy `wal.meta`/`wal.compact-intent` transaction left on disk.
//!
//! **Truncation rule**: when the on-disk file would exceed `max_bytes`
//! (default 8 MiB) after an append, the oldest half of the file is dropped:
//! an atomic replacement keeps only its last `max_bytes / 2` bytes, and
//! `base_offset` advances by however many bytes were dropped. A read for an
//! offset older than `base_offset` is satisfied starting at `base_offset`
//! instead of erroring, with the actual start offset reported back to the
//! caller — the same "best effort tail" contract tmux/screen give when
//! their scrollback has aged content out.
//!
//! **fsync**: debounced, at most once per `fsync_interval` (default 200ms)
//! of wall time. A final fsync
//! always happens on `Drop`/`close` so a clean shutdown never loses the
//! last write.

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

pub const DEFAULT_MAX_BYTES: u64 = 8 * 1024 * 1024;
pub const DEFAULT_FSYNC_INTERVAL: Duration = Duration::from_millis(200);

const HEADER_MAGIC: [u8; 8] = [0x00, b'P', b'W', b'A', b'L', 0x00, 0x01, 0xFE];
const HEADER_LEN: usize = 16;

fn encode_header(base_offset: u64) -> [u8; HEADER_LEN] {
    let mut header = [0u8; HEADER_LEN];
    header[..8].copy_from_slice(&HEADER_MAGIC);
    header[8..16].copy_from_slice(&base_offset.to_le_bytes());
    header
}

fn decode_header(bytes: &[u8]) -> Option<u64> {
    if bytes.len() < HEADER_LEN || bytes[..8] != HEADER_MAGIC {
        return None;
    }
    Some(u64::from_le_bytes(bytes[8..16].try_into().ok()?))
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
struct WalMeta {
    base_offset: u64,
    total_len: u64,
}

pub struct WalStore {
    data_path: PathBuf,
    meta_path: PathBuf,
    compact_data_path: PathBuf,
    file: File,
    header_len: u64,
    meta: WalMeta,
    max_bytes: u64,
    fsync_interval: Duration,
    last_fsync: Instant,
    dirty: bool,
}

impl WalStore {
    pub fn open(path: impl AsRef<Path>) -> io::Result<Self> {
        Self::open_with(path, DEFAULT_MAX_BYTES, DEFAULT_FSYNC_INTERVAL)
    }

    pub fn open_with(
        path: impl AsRef<Path>,
        max_bytes: u64,
        fsync_interval: Duration,
    ) -> io::Result<Self> {
        let data_path = path.as_ref().to_path_buf();
        let meta_path = {
            let mut p = data_path.clone();
            let name = format!(
                "{}.meta",
                p.file_name().and_then(|s| s.to_str()).unwrap_or("wal")
            );
            p.set_file_name(name);
            p
        };
        let compact_data_path = data_path.with_extension("compact-data");
        let compact_intent_path = data_path.with_extension("compact-intent");

        recover_compaction(
            &data_path,
            &meta_path,
            &compact_data_path,
            &compact_intent_path,
        )?;

        let mut file = OpenOptions::new()
            .create(true)
            .read(true)
            .append(true)
            .open(&data_path)?;

        let file_len = file.metadata()?.len();
        let legacy_meta = read_meta(&meta_path)?;
        let (header_len, meta) = if let Some(mut meta) = legacy_meta {
            // Legacy sidecar metadata takes precedence: treat the WAL file
            // unconditionally as raw payload without sniffing HEADER_MAGIC.
            let expected_len = meta.total_len.saturating_sub(meta.base_offset);
            if file_len != expected_len {
                meta.total_len = meta.base_offset.checked_add(file_len).ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "WAL offset overflow")
                })?;
            }
            (0, meta)
        } else if file_len >= HEADER_LEN as u64 {
            let mut header_buf = [0u8; HEADER_LEN];
            file.seek(SeekFrom::Start(0))?;
            file.read_exact(&mut header_buf)?;
            if let Some(base_offset) = decode_header(&header_buf) {
                let payload_len = file_len - HEADER_LEN as u64;
                let total_len = base_offset.checked_add(payload_len).ok_or_else(|| {
                    io::Error::new(io::ErrorKind::InvalidData, "WAL header offset overflow")
                })?;
                (
                    HEADER_LEN as u64,
                    WalMeta {
                        base_offset,
                        total_len,
                    },
                )
            } else {
                (
                    0,
                    WalMeta {
                        base_offset: 0,
                        total_len: file_len,
                    },
                )
            }
        } else if file_len == 0 {
            file.write_all(&encode_header(0))?;
            (HEADER_LEN as u64, WalMeta::default())
        } else {
            (
                0,
                WalMeta {
                    base_offset: 0,
                    total_len: file_len,
                },
            )
        };

        Ok(WalStore {
            data_path,
            meta_path,
            compact_data_path,
            file,
            header_len,
            meta,
            max_bytes: max_bytes.max(4096),
            fsync_interval,
            last_fsync: Instant::now() - fsync_interval,
            dirty: false,
        })
    }

    /// Monotonic byte offset of the next byte that will be appended.
    pub fn tail_offset(&self) -> u64 {
        self.meta.total_len
    }

    /// Oldest offset still readable (bytes before this were truncated).
    pub fn base_offset(&self) -> u64 {
        self.meta.base_offset
    }

    pub fn append(&mut self, data: &[u8]) -> io::Result<()> {
        if data.is_empty() {
            return Ok(());
        }
        self.file.write_all(data)?;
        self.meta.total_len += data.len() as u64;
        self.dirty = true;

        let file_len = self.meta.total_len - self.meta.base_offset;
        if file_len > self.max_bytes {
            self.truncate_head(file_len)?;
        }

        if self.dirty && self.last_fsync.elapsed() >= self.fsync_interval {
            self.flush()?;
        }
        Ok(())
    }

    /// Force a flush + fsync regardless of the debounce window. Called on
    /// clean shutdown.
    pub fn flush(&mut self) -> io::Result<()> {
        self.file.flush()?;
        self.file.sync_data()?;
        if self.header_len == 0 {
            write_json_atomic(&self.meta_path, &self.meta)?;
        }
        self.last_fsync = Instant::now();
        self.dirty = false;
        Ok(())
    }

    pub fn flush_due_in(&self) -> Option<Duration> {
        self.dirty.then(|| {
            self.fsync_interval
                .saturating_sub(self.last_fsync.elapsed())
        })
    }

    pub fn flush_if_due(&mut self) -> io::Result<bool> {
        if self.dirty && self.last_fsync.elapsed() >= self.fsync_interval {
            self.flush()?;
            Ok(true)
        } else {
            Ok(false)
        }
    }

    fn truncate_head(&mut self, file_len: u64) -> io::Result<()> {
        use std::os::unix::fs::OpenOptionsExt;

        let keep = self.max_bytes / 2;
        let drop_bytes = file_len - keep;
        let new_meta = WalMeta {
            base_offset: self.meta.base_offset + drop_bytes,
            total_len: self.meta.total_len,
        };

        let mut buf = Vec::with_capacity(keep as usize);
        self.file.flush()?;
        self.file
            .seek(SeekFrom::Start(self.header_len + drop_bytes))?;
        self.file.read_to_end(&mut buf)?;

        // Never truncate the live WAL in place. Open the replacement in
        // read+append mode before renaming so the live handle can be installed
        // immediately after rename without any fallible reopen step.
        let _ = std::fs::remove_file(&self.compact_data_path);
        let mut new_file = OpenOptions::new()
            .create_new(true)
            .read(true)
            .append(true)
            .mode(0o600)
            .open(&self.compact_data_path)?;
        new_file.write_all(&encode_header(new_meta.base_offset))?;
        new_file.write_all(&buf)?;
        new_file.flush()?;
        new_file.sync_all()?;

        std::fs::rename(&self.compact_data_path, &self.data_path)?;

        // Install the replacement handle and metadata immediately once rename
        // succeeds, before any fallible directory sync, so subsequent appends
        // never target the replaced unlinked inode.
        let was_legacy = self.header_len == 0;
        self.file = new_file;
        self.header_len = HEADER_LEN as u64;
        self.meta = new_meta;
        self.last_fsync = Instant::now();
        self.dirty = false;

        if was_legacy {
            let _ = std::fs::remove_file(&self.meta_path);
        }
        sync_parent(&self.data_path)?;
        Ok(())
    }

    /// Read up to `max_len` bytes starting at `offset` (clamped to
    /// `base_offset` if the requested offset has already aged out).
    /// Returns `(actual_start_offset, bytes)`.
    pub fn read_from(&self, offset: u64, max_len: usize) -> io::Result<(u64, Vec<u8>)> {
        let start = offset.max(self.meta.base_offset);
        if start >= self.meta.total_len {
            return Ok((start, Vec::new()));
        }
        let file_off = self.header_len + (start - self.meta.base_offset);
        let avail = (self.meta.total_len - start) as usize;
        let want = avail.min(max_len.max(1));

        let mut f = File::open(&self.data_path)?;
        f.seek(SeekFrom::Start(file_off))?;
        let mut buf = vec![0u8; want];
        let n = f.read(&mut buf)?;
        buf.truncate(n);
        Ok((start, buf))
    }
}

impl Drop for WalStore {
    fn drop(&mut self) {
        if self.dirty {
            let _ = self.flush();
        }
    }
}

fn read_meta(path: &Path) -> io::Result<Option<WalMeta>> {
    let data = match std::fs::read(path) {
        Ok(data) => data,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    };
    serde_json::from_slice(&data).map(Some).map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid WAL metadata at {}: {error}", path.display()),
        )
    })
}

fn write_json_atomic(path: &Path, meta: &WalMeta) -> io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let temp = path.with_extension("new");
    let _ = std::fs::remove_file(&temp);
    let data = serde_json::to_vec(meta)?;
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&temp)?;
    file.write_all(&data)?;
    file.flush()?;
    file.sync_all()?;
    std::fs::rename(&temp, path)?;
    sync_parent(path)
}

fn recover_compaction(
    data_path: &Path,
    meta_path: &Path,
    compact_data_path: &Path,
    compact_intent_path: &Path,
) -> io::Result<()> {
    let Some(meta) = read_meta(compact_intent_path)? else {
        // A replacement without a synced intent was never eligible to commit.
        let _ = std::fs::remove_file(compact_data_path);
        return Ok(());
    };
    let expected_len = meta
        .total_len
        .checked_sub(meta.base_offset)
        .ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "invalid WAL compaction offsets")
        })?;

    if compact_data_path.exists() {
        if compact_data_path.metadata()?.len() != expected_len {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "incomplete WAL compaction replacement",
            ));
        }
        std::fs::rename(compact_data_path, data_path)?;
        sync_parent(data_path)?;
    } else if data_path.metadata().map(|m| m.len()).unwrap_or(u64::MAX) != expected_len {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "WAL compaction intent does not match stored data",
        ));
    }

    write_json_atomic(meta_path, &meta)?;
    std::fs::remove_file(compact_intent_path)?;
    sync_parent(data_path)
}

fn sync_parent(path: &Path) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "WAL path has no parent"))?;
    File::open(parent)?.sync_all()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn append_and_read_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let mut wal = WalStore::open(dir.path().join("wal")).unwrap();
        wal.append(b"hello ").unwrap();
        wal.append(b"world").unwrap();
        assert_eq!(wal.tail_offset(), 11);
        let (start, data) = wal.read_from(0, 1024).unwrap();
        assert_eq!(start, 0);
        assert_eq!(data, b"hello world");
    }

    #[test]
    fn read_from_middle_offset() {
        let dir = tempfile::tempdir().unwrap();
        let mut wal = WalStore::open(dir.path().join("wal")).unwrap();
        wal.append(b"0123456789").unwrap();
        let (start, data) = wal.read_from(5, 1024).unwrap();
        assert_eq!(start, 5);
        assert_eq!(data, b"56789");
    }

    #[test]
    fn truncation_advances_base_offset_and_keeps_tail_readable() {
        let dir = tempfile::tempdir().unwrap();
        // Tiny max so a handful of appends forces truncation.
        let mut wal =
            WalStore::open_with(dir.path().join("wal"), 4096, Duration::from_secs(3600)).unwrap();
        let chunk = vec![b'a'; 1024];
        for _ in 0..10 {
            wal.append(&chunk).unwrap();
        }
        assert!(wal.base_offset() > 0, "expected truncation to have run");
        assert_eq!(wal.tail_offset(), 10 * 1024);

        // A read for an offset older than base_offset clamps forward
        // instead of erroring.
        let (start, data) = wal.read_from(0, 8192).unwrap();
        assert_eq!(start, wal.base_offset());
        assert_eq!(data.len() as u64, wal.tail_offset() - wal.base_offset());
    }

    #[test]
    fn meta_survives_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        {
            let mut wal = WalStore::open(&path).unwrap();
            wal.append(b"persisted").unwrap();
            wal.flush().unwrap();
        }
        let wal2 = WalStore::open(&path).unwrap();
        assert_eq!(wal2.tail_offset(), 9);
        let (start, data) = wal2.read_from(0, 100).unwrap();
        assert_eq!(start, 0);
        assert_eq!(data, b"persisted");
    }

    #[test]
    fn open_completes_interrupted_compaction_transaction() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let meta_path = dir.path().join("wal.meta");
        let compact_data = dir.path().join("wal.compact-data");
        let compact_intent = dir.path().join("wal.compact-intent");
        {
            let mut wal = WalStore::open(&path).unwrap();
            wal.append(b"0123456789").unwrap();
            wal.flush().unwrap();
        }

        std::fs::write(&compact_data, b"56789").unwrap();
        write_json_atomic(
            &compact_intent,
            &WalMeta {
                base_offset: 5,
                total_len: 10,
            },
        )
        .unwrap();

        let wal = WalStore::open(&path).unwrap();
        assert_eq!(wal.base_offset(), 5);
        assert_eq!(wal.tail_offset(), 10);
        assert_eq!(wal.read_from(0, 100).unwrap(), (5, b"56789".to_vec()));
        assert!(!compact_data.exists());
        assert!(!compact_intent.exists());
        assert!(meta_path.exists());
    }

    #[test]
    fn quiet_dirty_wal_becomes_due_without_another_append() {
        let dir = tempfile::tempdir().unwrap();
        let interval = Duration::from_secs(60);
        let mut wal = WalStore::open_with(dir.path().join("wal"), 4096, interval).unwrap();
        wal.append(b"seed").unwrap();
        wal.append(b"quiet tail").unwrap();
        assert!(!wal.flush_if_due().unwrap());
        assert!(wal.flush_due_in().is_some());
        // Backdate the last fsync instead of sleeping: a real sleep races the
        // second append, which flushes on its own once the interval has passed.
        wal.last_fsync -= interval;
        assert!(wal.flush_if_due().unwrap());
        assert_eq!(wal.flush_due_in(), None);
    }

    #[test]
    fn compaction_is_self_describing_and_survives_reopen_without_sidecars() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let meta_path = dir.path().join("wal.meta");
        let compact_data = dir.path().join("wal.compact-data");
        let compact_intent = dir.path().join("wal.compact-intent");

        let mut expected_tail = Vec::new();
        let base_after_compaction;
        let total_after_compaction;
        {
            let mut wal = WalStore::open_with(&path, 4096, Duration::from_secs(3600)).unwrap();
            for chunk_idx in 0u8..12 {
                let chunk = vec![b'a' + chunk_idx; 1024];
                wal.append(&chunk).unwrap();
                expected_tail.extend_from_slice(&chunk);
            }
            assert!(wal.base_offset() > 0);
            assert_eq!(wal.tail_offset(), 12 * 1024);
            // Compaction already synced the replacement file; appending a fresh
            // chunk should not leave a redundant immediate flush pending when
            // the last write triggered compaction.
            assert!(!meta_path.exists());
            assert!(!compact_data.exists());
            assert!(!compact_intent.exists());

            base_after_compaction = wal.base_offset();
            total_after_compaction = wal.tail_offset();
        }

        let reopened = WalStore::open_with(&path, 4096, Duration::from_secs(3600)).unwrap();
        assert_eq!(reopened.base_offset(), base_after_compaction);
        assert_eq!(reopened.tail_offset(), total_after_compaction);
        let (start, data) = reopened.read_from(0, 16 * 1024).unwrap();
        assert_eq!(start, base_after_compaction);
        assert_eq!(
            data,
            &expected_tail[base_after_compaction as usize..total_after_compaction as usize]
        );
    }

    #[test]
    fn compaction_clears_dirty_flag_so_append_does_not_immediately_reflush() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let mut wal = WalStore::open_with(&path, 4096, Duration::from_secs(60)).unwrap();
        // Append exactly enough bytes to trigger truncation on the final write.
        wal.append(&vec![b'x'; 4096]).unwrap();
        wal.append(b"trigger").unwrap();
        assert!(wal.base_offset() > 0);
        assert_eq!(wal.flush_due_in(), None);
        assert!(!wal.flush_if_due().unwrap());
    }

    #[test]
    fn open_discards_uncommitted_compact_data_and_keeps_live_wal() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let compact_data = dir.path().join("wal.compact-data");
        {
            let mut wal = WalStore::open(&path).unwrap();
            wal.append(b"live-wal-bytes").unwrap();
            wal.flush().unwrap();
        }

        // Simulate a crash after writing a partial temp file before rename.
        std::fs::write(&compact_data, b"truncated-temp").unwrap();

        let wal = WalStore::open(&path).unwrap();
        assert!(!compact_data.exists());
        assert_eq!(wal.base_offset(), 0);
        assert_eq!(wal.tail_offset(), 14);
        assert_eq!(
            wal.read_from(0, 100).unwrap(),
            (0, b"live-wal-bytes".to_vec())
        );
    }

    #[test]
    fn legacy_sidecar_wal_opens_and_upgrades_on_compaction() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let meta_path = dir.path().join("wal.meta");

        let initial = vec![b'L'; 3072];
        std::fs::write(&path, &initial).unwrap();
        write_json_atomic(
            &meta_path,
            &WalMeta {
                base_offset: 100,
                total_len: 3172,
            },
        )
        .unwrap();

        let expected_base;
        let expected_tail;
        let expected_data;
        {
            let mut wal = WalStore::open_with(&path, 4096, Duration::from_secs(3600)).unwrap();
            assert_eq!(wal.base_offset(), 100);
            assert_eq!(wal.tail_offset(), 3172);
            assert_eq!(wal.read_from(100, 4).unwrap(), (100, b"LLLL".to_vec()));

            wal.append(&vec![b'N'; 2048]).unwrap();
            assert!(!meta_path.exists());
            expected_base = wal.base_offset();
            expected_tail = wal.tail_offset();
            assert_eq!(expected_tail, 5220);
            assert_eq!(expected_base, 5220 - 2048);
            expected_data = wal.read_from(0, 4096).unwrap().1;
            assert_eq!(expected_data, vec![b'N'; 2048]);
        }

        let reopened = WalStore::open_with(&path, 4096, Duration::from_secs(3600)).unwrap();
        assert_eq!(reopened.base_offset(), expected_base);
        assert_eq!(reopened.tail_offset(), expected_tail);
        assert_eq!(
            reopened.read_from(0, 4096).unwrap(),
            (expected_base, expected_data)
        );
    }

    #[test]
    fn legacy_sidecar_wal_with_magic_prefix_is_not_misread_as_header() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");
        let meta_path = dir.path().join("wal.meta");

        // Payload literally begins with HEADER_MAGIC + u64::MAX, which would
        // drop 16 payload bytes and overflow total_len if sniffed as a header.
        let mut payload = encode_header(u64::MAX).to_vec();
        payload.extend_from_slice(b"legacy-tail");
        std::fs::write(&path, &payload).unwrap();
        write_json_atomic(
            &meta_path,
            &WalMeta {
                base_offset: 42,
                total_len: 42 + payload.len() as u64,
            },
        )
        .unwrap();

        let wal = WalStore::open(&path).unwrap();
        assert_eq!(wal.base_offset(), 42);
        assert_eq!(wal.tail_offset(), 42 + payload.len() as u64);
        assert_eq!(wal.read_from(42, 1024).unwrap(), (42, payload));
    }

    #[test]
    fn header_offset_overflow_returns_invalid_data() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wal");

        let mut raw = encode_header(u64::MAX).to_vec();
        raw.extend_from_slice(b"overflow");
        std::fs::write(&path, &raw).unwrap();

        let err = WalStore::open(&path)
            .err()
            .expect("expected overflow error");
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }
}
