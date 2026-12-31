//! The iPhone companion transport for the Windows app (programa_companion.dll), as the macOS
//! app's MobileChatHost.swift does it with IrohLib: an Iroh endpoint that accepts requests from
//! the paired iPhone (or from a phone holding a live pairing code), one per stream and up to 8
//! streams per connection, hands each to the app, and writes the app's answer back. The app
//! owns pairing, storage and every answer; this crate owns the network, admission and the size
//! limits.
//!
//! The C ABI: `programa_companion_start` binds the endpoint with the app's 32-byte secret key
//! and a request callback. Each admitted request reaches the callback on a worker thread with a
//! request id, the peer's endpoint id and the request bytes; the app answers it (from any
//! thread) with `programa_companion_respond`, or keeps the stream open and writes
//! length-prefixed frames to it with `programa_companion_push` until it calls
//! `programa_companion_finish` (macOS's push and live terminal streams, which end their
//! connection). `programa_companion_set_policy` says which peer
//! may connect and whether a pairing code is open; a phone it no longer names is disconnected at
//! once and told that it has no access. `programa_companion_ticket` returns a
//! relay-only endpoint ticket for the pairing QR code, `programa_companion_qr` the QR modules
//! of a text, and `programa_companion_close` shuts the endpoint down.

use std::collections::HashMap;
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::slice;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use iroh::endpoint::{presets, Connection, Incoming, QuicTransportConfig, VarInt};
use iroh::{Endpoint, EndpointAddr, RelayMode, SecretKey, TransportAddr};
use iroh_tickets::endpoint::EndpointTicket;
use tokio::runtime::Runtime;
use tokio::sync::mpsc;
use tokio::sync::mpsc::error::TrySendError;
use tokio::time::Instant;

/// The ALPN the iPhone dials (MobileChatWire.alpn).
pub const ALPN: &[u8] = b"programa/agent-companion/1";
/// MobileChatWire.maximumRequestBytes.
pub const MAXIMUM_REQUEST_BYTES: usize = 40 * 1024;
/// MobileChatWire.maximumResponseBytes.
pub const MAXIMUM_RESPONSE_BYTES: usize = 256 * 1024;
/// Connections served at once, as on macOS.
const MAXIMUM_ADMISSIONS: usize = 10;
/// A connection gets this long to open its first stream, as on macOS.
const CONNECTION_DEADLINE: Duration = Duration::from_secs(20);
/// After its first stream, a connection closes once it opens no other for this long.
const IDLE_DEADLINE: Duration = Duration::from_secs(60);
/// How long the app gets to answer a request, or to write a stream's first frame.
const ANSWER_DEADLINE: Duration = Duration::from_secs(60);
/// Streams a phone may open on one connection, one at a time (macOS setMaxConcurrentBiStreams).
const MAXIMUM_STREAMS: u32 = 8;
/// Frames waiting for the network; a push past them is refused, not queued.
const FRAME_BACKLOG: usize = 16;
/// The code and reason a connection closes with when the phone on it isn't the paired one
/// (MobileChatWire.accessRemovedCode and accessRemovedReason). Every other close has code 0 and no
/// reason, which the phone reads as an ordinary lost connection.
const ACCESS_REMOVED_CODE: u32 = 1;
const ACCESS_REMOVED_REASON: &[u8] = b"programa.access-removed";
/// How long a pairing ticket waits for the home relay.
const RELAY_WAIT: Duration = Duration::from_secs(12);

const STATUS_OK: i32 = 0;
const STATUS_ERROR: i32 = 1;
/// A frame the network has not caught up with: it was not queued, and the stream stays open.
const STATUS_BUSY: i32 = 2;

/// What the app writes for a request: one answer, or a stream's next frame.
enum Reply {
    Answer(Vec<u8>),
    Frame(Vec<u8>),
}

/// Called on a worker thread for each admitted request. The bytes are valid only during the
/// call. The app must answer every request id exactly once with programa_companion_respond.
pub type RequestCallback = extern "C" fn(
    context: *mut c_void,
    request: u64,
    peer: *const u8,
    peer_len: usize,
    data: *const u8,
    len: usize,
);

#[repr(C)]
#[derive(Default)]
pub struct CompanionBuffer {
    pub data: *mut u8,
    pub len: usize,
    pub capacity: usize,
}

/// Who may connect: the paired phone, and any phone while a pairing code is open.
#[derive(Default, Clone, Debug, PartialEq, Eq)]
pub struct Policy {
    pub peer: Option<String>,
    pub invitation: bool,
}

impl Policy {
    /// Whether this peer is the paired phone.
    pub fn is_paired(&self, peer: &str) -> bool {
        self.peer.as_deref() == Some(peer)
    }

    /// Whether this peer may send a request.
    pub fn admits(&self, peer: &str) -> bool {
        match &self.peer {
            Some(paired) => paired == peer,
            None => self.invitation,
        }
    }
}

struct Shared {
    policy: Mutex<Policy>,
    pending: Mutex<HashMap<u64, mpsc::Sender<Reply>>>,
    /// Every connection being served, by a number of its own.
    connections: Mutex<HashMap<u64, Connection>>,
    next: AtomicU64,
    admissions: AtomicUsize,
    callback: RequestCallback,
    context: usize,
}

impl Shared {
    /// Changes who may connect. The phone that was paired until now is disconnected at once.
    fn set_policy(&self, policy: Policy) -> bool {
        let Ok(mut current) = self.policy.lock() else {
            return false;
        };
        let previous = std::mem::replace(&mut *current, policy);
        let removed = previous.peer.filter(|peer| !current.is_paired(peer));
        drop(current);
        let (Some(removed), Ok(connections)) = (removed, self.connections.lock()) else {
            return true;
        };
        for connection in connections.values() {
            if connection.remote_id().to_string() == removed {
                self.end(connection);
            }
        }
        true
    }

    /// Counts a connection among those served. A pairing retry replaces the same phone's stalled
    /// attempt, which closes as an ordinary lost connection: the phone did not lose its access.
    fn admit(&self, id: u64, connection: &Connection) {
        let pairing = self
            .policy
            .lock()
            .is_ok_and(|policy| policy.peer.is_none() && policy.invitation);
        let Ok(mut connections) = self.connections.lock() else {
            return;
        };
        if pairing {
            let phone = connection.remote_id();
            connections.retain(|_, previous| {
                let stalled = previous.remote_id() == phone;
                if stalled {
                    previous.close(VarInt::from_u32(0), b"");
                }
                !stalled
            });
        }
        connections.insert(id, connection.clone());
    }

    /// Closes a connection. A phone that isn't the paired one hears that it has no access.
    fn end(&self, connection: &Connection) {
        let peer = connection.remote_id().to_string();
        let paired = self
            .policy
            .lock()
            .map_or(true, |policy| policy.is_paired(&peer));
        if paired {
            connection.close(VarInt::from_u32(0), b"");
        } else {
            connection.close(VarInt::from_u32(ACCESS_REMOVED_CODE), ACCESS_REMOVED_REASON);
        }
    }
}

pub struct Host {
    runtime: Runtime,
    endpoint: Endpoint,
    shared: Arc<Shared>,
}

impl Host {
    fn start(secret: [u8; 32], callback: RequestCallback, context: usize) -> Option<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("programa-companion")
            .enable_all()
            .build()
            .ok()?;
        // Streams open only after the peer is admitted (macOS initialMaxConcurrentBiStreams 0).
        let transport = QuicTransportConfig::builder()
            .max_concurrent_bidi_streams(VarInt::from_u32(0))
            .max_concurrent_uni_streams(VarInt::from_u32(0))
            .build();
        let endpoint = runtime
            .block_on(
                Endpoint::builder(presets::N0)
                    .secret_key(SecretKey::from_bytes(&secret))
                    .alpns(vec![ALPN.to_vec()])
                    .relay_mode(RelayMode::Default)
                    .transport_config(transport)
                    .bind(),
            )
            .ok()?;
        let shared = Arc::new(Shared {
            policy: Mutex::new(Policy::default()),
            pending: Mutex::new(HashMap::new()),
            connections: Mutex::new(HashMap::new()),
            next: AtomicU64::new(1),
            admissions: AtomicUsize::new(0),
            callback,
            context,
        });
        let accepting = endpoint.clone();
        let state = shared.clone();
        runtime.spawn(async move {
            while let Some(incoming) = accepting.accept().await {
                // Which phone is calling is known only after the handshake, and one that was
                // removed must hear so.
                if state.admissions.load(Ordering::SeqCst) >= MAXIMUM_ADMISSIONS {
                    incoming.refuse();
                    continue;
                }
                state.admissions.fetch_add(1, Ordering::SeqCst);
                let state = state.clone();
                tokio::spawn(async move {
                    serve(incoming, &state).await;
                    state.admissions.fetch_sub(1, Ordering::SeqCst);
                });
            }
        });
        Some(Host {
            runtime,
            endpoint,
            shared,
        })
    }

    fn ticket(&self) -> Option<String> {
        let endpoint = self.endpoint.clone();
        self.runtime.block_on(async move {
            let deadline = tokio::time::Instant::now() + RELAY_WAIT;
            loop {
                let address = endpoint.addr();
                if let Some(relay) = address.relay_urls().next().cloned() {
                    // The QR stays usable across networks and carries no LAN addresses.
                    let relay_only =
                        EndpointAddr::from_parts(address.id, [TransportAddr::Relay(relay)]);
                    return Some(EndpointTicket::new(relay_only).to_string());
                }
                if tokio::time::Instant::now() >= deadline {
                    return None;
                }
                tokio::time::sleep(Duration::from_millis(150)).await;
            }
        })
    }

    fn respond(&self, request: u64, bytes: Vec<u8>) -> bool {
        let sender = self
            .shared
            .pending
            .lock()
            .ok()
            .and_then(|mut pending| pending.remove(&request));
        match sender {
            Some(sender) => sender.try_send(Reply::Answer(bytes)).is_ok(),
            None => false,
        }
    }

    /// Queues one frame on a request's open stream: STATUS_OK, STATUS_BUSY when the network is
    /// behind (the frame is dropped), or STATUS_ERROR once the stream is gone.
    fn push(&self, request: u64, bytes: Vec<u8>) -> i32 {
        if bytes.is_empty() || bytes.len() > MAXIMUM_RESPONSE_BYTES {
            return STATUS_ERROR;
        }
        let sender = self
            .shared
            .pending
            .lock()
            .ok()
            .and_then(|pending| pending.get(&request).cloned());
        match sender.map(|sender| sender.try_send(Reply::Frame(bytes))) {
            Some(Ok(())) => STATUS_OK,
            Some(Err(TrySendError::Full(_))) => STATUS_BUSY,
            _ => STATUS_ERROR,
        }
    }

    /// Ends a request's stream once its queued frames are written.
    fn finish(&self, request: u64) -> bool {
        self.shared
            .pending
            .lock()
            .ok()
            .and_then(|mut pending| pending.remove(&request))
            .is_some()
    }

    fn close(self) {
        let endpoint = self.endpoint.clone();
        let _ = self.runtime.block_on(async move {
            tokio::time::timeout(Duration::from_secs(3), endpoint.close()).await
        });
        if let Ok(mut pending) = self.shared.pending.lock() {
            pending.clear();
        }
        self.runtime.shutdown_timeout(Duration::from_secs(1));
    }
}

async fn serve(incoming: Incoming, shared: &Arc<Shared>) {
    let deadline = Instant::now() + CONNECTION_DEADLINE;
    let connected =
        tokio::time::timeout_at(deadline, async { incoming.accept().ok()?.await.ok() }).await;
    let Ok(Some(connection)) = connected else {
        return;
    };
    let id = shared.next.fetch_add(1, Ordering::SeqCst);
    shared.admit(id, &connection);
    // Connection failures can contain dial strings and peer identifiers, so none are kept.
    let _ = streams(&connection, shared, deadline).await;
    if let Ok(mut connections) = shared.connections.lock() {
        connections.remove(&id);
    }
    shared.end(&connection);
}

/// What became of one stream.
enum Outcome {
    /// The request got its one answer; the phone may open another stream.
    Answered,
    /// The stream was the app's to write until it finished, which ends the connection.
    Streamed,
}

/// Serves the connection's streams one at a time, as macOS: the first must open before the
/// connection deadline, each later one within the idle deadline, and a stream the app kept
/// open ends the connection. A phone that is not paired gets the connection deadline in all,
/// however many requests it sends.
async fn streams(connection: &Connection, shared: &Arc<Shared>, deadline: Instant) -> Option<()> {
    if connection.alpn() != ALPN {
        return None;
    }
    let peer = connection.remote_id().to_string();
    connection.set_max_concurrent_bi_streams(VarInt::from_u32(MAXIMUM_STREAMS));
    let mut limit = deadline;
    loop {
        if !shared.policy.lock().ok()?.admits(&peer) {
            return None;
        }
        let (send, mut recv) = tokio::time::timeout_at(limit, connection.accept_bi())
            .await
            .ok()?
            .ok()?;
        let payload = tokio::time::timeout_at(
            Instant::now() + ANSWER_DEADLINE,
            recv.read_to_end(MAXIMUM_REQUEST_BYTES),
        )
        .await
        .ok()?
        .ok()?;
        match exchange(connection, shared, &peer, &payload, send).await? {
            Outcome::Answered if shared.policy.lock().ok()?.is_paired(&peer) => {
                limit = Instant::now() + IDLE_DEADLINE;
            }
            Outcome::Answered => {}
            Outcome::Streamed => return Some(()),
        }
    }
}

async fn exchange(
    connection: &Connection,
    shared: &Arc<Shared>,
    peer: &str,
    payload: &[u8],
    mut send: iroh::endpoint::SendStream,
) -> Option<Outcome> {
    struct PendingGuard<'a> {
        shared: &'a Arc<Shared>,
        id: u64,
    }

    impl Drop for PendingGuard<'_> {
        fn drop(&mut self) {
            if let Ok(mut pending) = self.shared.pending.lock() {
                pending.remove(&self.id);
            }
        }
    }

    let id = shared.next.fetch_add(1, Ordering::SeqCst);
    let (sender, mut receiver) = mpsc::channel(FRAME_BACKLOG);
    shared.pending.lock().ok()?.insert(id, sender);
    let _pending_guard = PendingGuard { shared, id };
    let (callback, context) = (shared.callback, shared.context);
    let delivered = catch_unwind(AssertUnwindSafe(|| {
        callback(
            context as *mut c_void,
            id,
            peer.as_ptr(),
            peer.len(),
            payload.as_ptr(),
            payload.len(),
        )
    }));
    if delivered.is_err() {
        return None;
    }
    let first = tokio::time::timeout(ANSWER_DEADLINE, receiver.recv())
        .await
        .ok()??;
    match first {
        Reply::Answer(answer) => {
            if answer.is_empty() || answer.len() > MAXIMUM_RESPONSE_BYTES {
                return None;
            }
            send.write_all(&answer).await.ok()?;
            send.finish().ok()?;
            // Keep the connection alive until the response's FIN is acknowledged.
            let _ = send.stopped().await;
            Some(Outcome::Answered)
        }
        Reply::Frame(frame) => {
            let mut next = Some(Reply::Frame(frame));
            loop {
                match next {
                    Some(Reply::Frame(frame)) => {
                        send.write_all(&framed(&frame)).await.ok()?;
                    }
                    // A stream ends with finish; a late answer ends it as well.
                    Some(Reply::Answer(_)) | None => {
                        send.finish().ok()?;
                        let _ = send.stopped().await;
                        return Some(Outcome::Streamed);
                    }
                }
                next = tokio::select! {
                    reply = receiver.recv() => reply,
                    _ = connection.closed() => return None,
                };
            }
        }
    }
}

/// A pushed frame: its length as four big-endian bytes, then the bytes (MobileChatWire.frame).
fn framed(body: &[u8]) -> Vec<u8> {
    let mut output = Vec::with_capacity(4 + body.len());
    output.extend_from_slice(&(body.len() as u32).to_be_bytes());
    output.extend_from_slice(body);
    output
}

/// The QR code of a text as its side length followed by one byte (0 or 1, 1 dark) per module,
/// row by row, at error correction level M as on macOS.
pub fn qr_modules(text: &[u8]) -> Option<Vec<u8>> {
    let code = qrcode::QrCode::with_error_correction_level(text, qrcode::EcLevel::M).ok()?;
    let width = code.width();
    let mut output = Vec::with_capacity(4 + width * width);
    output.extend_from_slice(&(width as u32).to_le_bytes());
    output.extend(
        code.to_colors()
            .into_iter()
            .map(|color| u8::from(color == qrcode::Color::Dark)),
    );
    Some(output)
}

unsafe fn input<'a>(data: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if data.is_null() {
        return None;
    }
    Some(slice::from_raw_parts(data, len))
}

fn into_buffer(bytes: Vec<u8>) -> CompanionBuffer {
    let mut bytes = std::mem::ManuallyDrop::new(bytes);
    CompanionBuffer {
        data: bytes.as_mut_ptr(),
        len: bytes.len(),
        capacity: bytes.capacity(),
    }
}

unsafe fn host<'a>(handle: *mut c_void) -> Option<&'a Host> {
    handle.cast::<Host>().as_ref()
}

#[no_mangle]
/// # Safety
///
/// Secret must point to 32 readable bytes. The callback and context must stay valid until
/// programa_companion_close returns.
pub unsafe extern "C" fn programa_companion_start(
    secret: *const u8,
    callback: RequestCallback,
    context: *mut c_void,
) -> *mut c_void {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(bytes) = input(secret, 32).and_then(|b| <[u8; 32]>::try_from(b).ok()) else {
            return std::ptr::null_mut();
        };
        match Host::start(bytes, callback, context as usize) {
            Some(host) => Box::into_raw(Box::new(host)).cast(),
            None => std::ptr::null_mut(),
        }
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
/// # Safety
///
/// Handle must be live. Peer must identify peer_len readable UTF-8 bytes, or be null with a
/// zero length for no paired phone.
pub unsafe extern "C" fn programa_companion_set_policy(
    handle: *mut c_void,
    peer: *const u8,
    peer_len: usize,
    invitation: bool,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(host) = host(handle) else {
            return STATUS_ERROR;
        };
        let Some(bytes) = input(peer, peer_len) else {
            return STATUS_ERROR;
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return STATUS_ERROR;
        };
        let policy = Policy {
            peer: (!text.is_empty()).then(|| text.to_owned()),
            invitation,
        };
        if host.shared.set_policy(policy) {
            STATUS_OK
        } else {
            STATUS_ERROR
        }
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// # Safety
///
/// Handle must be live and data must identify len readable bytes.
pub unsafe extern "C" fn programa_companion_respond(
    handle: *mut c_void,
    request: u64,
    data: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(host), Some(bytes)) = (host(handle), input(data, len)) else {
            return STATUS_ERROR;
        };
        if host.respond(request, bytes.to_vec()) {
            STATUS_OK
        } else {
            STATUS_ERROR
        }
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// Writes one frame to a request's open stream: 0 when queued, 2 when the network is behind and
/// the frame was dropped, 1 once the stream is gone (or the frame is empty or over 256 KB).
///
/// # Safety
///
/// Handle must be live and data must identify len readable bytes.
pub unsafe extern "C" fn programa_companion_push(
    handle: *mut c_void,
    request: u64,
    data: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(host), Some(bytes)) = (host(handle), input(data, len)) else {
            return STATUS_ERROR;
        };
        host.push(request, bytes.to_vec())
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// Ends a request's stream after its queued frames, which closes the connection.
///
/// # Safety
///
/// Handle must be live.
pub unsafe extern "C" fn programa_companion_finish(handle: *mut c_void, request: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| match host(handle) {
        Some(host) if host.finish(request) => STATUS_OK,
        _ => STATUS_ERROR,
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// Blocks up to 12 seconds for the home relay.
///
/// # Safety
///
/// Handle must be live and result must point to writable CompanionBuffer storage.
pub unsafe extern "C" fn programa_companion_ticket(
    handle: *mut c_void,
    result: *mut CompanionBuffer,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(host), Some(result)) = (host(handle), result.as_mut()) else {
            return STATUS_ERROR;
        };
        match host.ticket() {
            Some(ticket) => {
                *result = into_buffer(ticket.into_bytes());
                STATUS_OK
            }
            None => STATUS_ERROR,
        }
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// # Safety
///
/// Text must identify len readable bytes and result must point to writable storage.
pub unsafe extern "C" fn programa_companion_qr(
    text: *const u8,
    len: usize,
    result: *mut CompanionBuffer,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(text), Some(result)) = (input(text, len), result.as_mut()) else {
            return STATUS_ERROR;
        };
        match qr_modules(text) {
            Some(modules) => {
                *result = into_buffer(modules);
                STATUS_OK
            }
            None => STATUS_ERROR,
        }
    }))
    .unwrap_or(STATUS_ERROR)
}

#[no_mangle]
/// # Safety
///
/// Buffer must be zeroed or the exact, not-yet-freed value a call above returned.
pub unsafe extern "C" fn programa_companion_buffer_free(buffer: CompanionBuffer) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !buffer.data.is_null() && buffer.len <= buffer.capacity {
            drop(Vec::from_raw_parts(
                buffer.data,
                buffer.len,
                buffer.capacity,
            ));
        }
    }));
}

#[no_mangle]
/// Closes the endpoint and frees the handle. Requests not yet answered are dropped.
///
/// # Safety
///
/// Handle must be null or live, and no other call may use it after this one begins.
pub unsafe extern "C" fn programa_companion_close(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !handle.is_null() {
            Box::from_raw(handle.cast::<Host>()).close();
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use iroh::endpoint::ConnectionError;

    #[test]
    fn policy_admits_the_paired_phone_or_a_live_invitation() {
        let closed = Policy::default();
        assert!(!closed.admits("a") && !closed.is_paired("a"));
        let inviting = Policy {
            peer: None,
            invitation: true,
        };
        assert!(inviting.admits("a") && !inviting.is_paired("a"));
        let paired = Policy {
            peer: Some("a".into()),
            invitation: false,
        };
        assert!(paired.admits("a") && paired.is_paired("a") && !paired.admits("b"));
        // A paired phone is not replaced by a new invitation.
        let both = Policy {
            peer: Some("a".into()),
            invitation: true,
        };
        assert!(!both.admits("b"));
    }

    #[test]
    fn qr_has_square_modules() {
        let modules = qr_modules(b"programa-pair://pair?v=1").unwrap();
        let width = u32::from_le_bytes(modules[..4].try_into().unwrap()) as usize;
        assert!(width >= 21);
        assert_eq!(modules.len(), 4 + width * width);
        assert!(modules[4..].iter().all(|&m| m <= 1));
    }

    #[test]
    fn ticket_round_trips_a_relay_only_address() {
        let secret = SecretKey::from_bytes(&[7; 32]);
        let relay: iroh::RelayUrl = "https://relay.example/".parse().unwrap();
        let address =
            EndpointAddr::from_parts(secret.public(), [TransportAddr::Relay(relay.clone())]);
        let text = EndpointTicket::new(address).to_string();
        let parsed: EndpointTicket = text.parse().unwrap();
        assert_eq!(parsed.endpoint_addr().id, secret.public());
        assert_eq!(parsed.endpoint_addr().relay_urls().next(), Some(&relay));
        assert_eq!(parsed.endpoint_addr().ip_addrs().count(), 0);
    }

    extern "C" fn echo(
        context: *mut c_void,
        request: u64,
        _: *const u8,
        _: usize,
        data: *const u8,
        len: usize,
    ) {
        let bytes = unsafe { slice::from_raw_parts(data, len) }.to_vec();
        let host = unsafe { &*(context as *const Mutex<usize>) };
        let handle = *host.lock().unwrap() as *mut c_void;
        if bytes == b"stream" {
            for frame in [&b"one"[..], &b"two"[..]] {
                let status = unsafe {
                    programa_companion_push(handle, request, frame.as_ptr(), frame.len())
                };
                assert_eq!(status, STATUS_OK);
            }
            unsafe { programa_companion_finish(handle, request) };
            return;
        }
        unsafe { programa_companion_respond(handle, request, bytes.as_ptr(), bytes.len()) };
    }

    /// A host that echoes each request, and its address on the loopback interface, so a test needs
    /// no relay.
    fn echo_host(secret: u8) -> (*mut c_void, EndpointAddr) {
        let slot: &'static Mutex<usize> = Box::leak(Box::new(Mutex::new(0)));
        let handle = unsafe {
            programa_companion_start([secret; 32].as_ptr(), echo, slot as *const _ as *mut c_void)
        };
        assert!(!handle.is_null());
        *slot.lock().unwrap() = handle as usize;
        let host = unsafe { host(handle) }.unwrap();
        let port = host
            .endpoint
            .bound_sockets()
            .into_iter()
            .find(|socket| socket.is_ipv4())
            .unwrap()
            .port();
        let address = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        let target = EndpointAddr::from_parts(host.endpoint.id(), [TransportAddr::Ip(address)]);
        (handle, target)
    }

    async fn phone_endpoint(key: &SecretKey) -> Endpoint {
        Endpoint::builder(presets::Minimal)
            .secret_key(key.clone())
            .relay_mode(RelayMode::Disabled)
            .bind()
            .await
            .unwrap()
    }

    /// The code and reason the host closed this connection with.
    async fn closed_with(connection: &Connection) -> (u64, Vec<u8>) {
        match tokio::time::timeout(Duration::from_secs(10), connection.closed()).await {
            Ok(ConnectionError::ApplicationClosed(close)) => {
                (close.error_code.into_inner(), close.reason.to_vec())
            }
            other => panic!("the host did not close the connection: {other:?}"),
        }
    }

    #[test]
    fn a_removed_phone_hears_it_at_once_and_when_it_reconnects() {
        let (handle, target) = echo_host(4);
        let key = SecretKey::from_bytes(&[11; 32]);
        let phone = key.public().to_string();
        let set_peer = |peer: &str| unsafe {
            programa_companion_set_policy(handle, peer.as_ptr(), peer.len(), false)
        };
        let removed = (
            u64::from(ACCESS_REMOVED_CODE),
            ACCESS_REMOVED_REASON.to_vec(),
        );
        tokio::runtime::Runtime::new().unwrap().block_on(async {
            let client = phone_endpoint(&key).await;
            set_peer(&phone);
            let connection = client.connect(target.clone(), ALPN).await.unwrap();
            let (mut send, mut recv) = connection.open_bi().await.unwrap();
            send.write_all(b"{}").await.unwrap();
            send.finish().unwrap();
            recv.read_to_end(MAXIMUM_RESPONSE_BYTES).await.unwrap();
            // The same phone again changes nothing for it.
            set_peer(&phone);
            assert!(connection.close_reason().is_none());
            set_peer("");
            assert_eq!(closed_with(&connection).await, removed);
            let again = client.connect(target.clone(), ALPN).await.unwrap();
            assert_eq!(closed_with(&again).await, removed);
            client.close().await;
        });
        unsafe { programa_companion_close(handle) };
    }

    #[test]
    fn a_paired_phone_hears_an_ordinary_close_when_the_host_stops() {
        let (handle, target) = echo_host(5);
        let key = SecretKey::from_bytes(&[12; 32]);
        let phone = key.public().to_string();
        unsafe { programa_companion_set_policy(handle, phone.as_ptr(), phone.len(), false) };
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let (client, connection) = runtime.block_on(async {
            let client = phone_endpoint(&key).await;
            let connection = client.connect(target, ALPN).await.unwrap();
            // Admitted once a stream opens, so the host holds the connection before it stops.
            drop(connection.open_bi().await.unwrap());
            (client, connection)
        });
        unsafe { programa_companion_close(handle) };
        runtime.block_on(async {
            assert_eq!(closed_with(&connection).await, (0, Vec::new()));
            client.close().await;
        });
    }

    #[test]
    fn a_pairing_retry_replaces_the_phones_stalled_attempt() {
        let (handle, target) = echo_host(6);
        unsafe { programa_companion_set_policy(handle, std::ptr::null(), 0, true) };
        tokio::runtime::Runtime::new().unwrap().block_on(async {
            let ask = |connection: Connection| async move {
                let (mut send, mut recv) = connection.open_bi().await.unwrap();
                send.write_all(b"{}").await.unwrap();
                send.finish().unwrap();
                recv.read_to_end(MAXIMUM_RESPONSE_BYTES).await.unwrap()
            };
            let phone = phone_endpoint(&SecretKey::from_bytes(&[13; 32])).await;
            let other = phone_endpoint(&SecretKey::from_bytes(&[14; 32])).await;
            // Streams open only once the host admitted the connection.
            let others = other.connect(target.clone(), ALPN).await.unwrap();
            let _others_pending = others.open_bi().await.unwrap();
            let stalled = phone.connect(target.clone(), ALPN).await.unwrap();
            let _pending = stalled.open_bi().await.unwrap();
            let retry = phone.connect(target.clone(), ALPN).await.unwrap();
            // The phone reads it as a lost connection, not as losing its access.
            assert_eq!(closed_with(&stalled).await, (0, Vec::new()));
            assert_eq!(ask(retry.clone()).await, b"{}");
            // Another phone keeps its own attempt.
            assert!(others.close_reason().is_none());

            // Once paired, the phone may hold several connections.
            let peer = phone.id().to_string();
            unsafe { programa_companion_set_policy(handle, peer.as_ptr(), peer.len(), false) };
            let second = phone.connect(target.clone(), ALPN).await.unwrap();
            assert_eq!(ask(second).await, b"{}");
            assert_eq!(ask(retry).await, b"{}");
            phone.close().await;
            other.close().await;
        });
        unsafe { programa_companion_close(handle) };
    }

    #[test]
    fn a_paired_phone_gets_its_answer_and_others_are_refused() {
        let (handle, target) = echo_host(3);
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let phone_key = SecretKey::from_bytes(&[9; 32]);
        let stranger_key = SecretKey::from_bytes(&[10; 32]);
        let phone = phone_key.public().to_string();
        unsafe { programa_companion_set_policy(handle, phone.as_ptr(), phone.len(), false) };
        let ask = |key: SecretKey| {
            let target = target.clone();
            runtime.block_on(async move {
                let client = phone_endpoint(&key).await;
                let result = tokio::time::timeout(Duration::from_secs(10), async {
                    let connection = client.connect(target, ALPN).await.ok()?;
                    let mut answers = Vec::new();
                    // Two requests on one connection, then a stream that ends it.
                    for request in [&b"{\"list\":{}}"[..], &b"{\"list\":{}}"[..], &b"stream"[..]] {
                        let (mut send, mut recv) = connection.open_bi().await.ok()?;
                        send.write_all(request).await.ok()?;
                        send.finish().ok()?;
                        answers.push(recv.read_to_end(MAXIMUM_RESPONSE_BYTES).await.ok()?);
                    }
                    Some(answers)
                })
                .await
                .ok()
                .flatten();
                client.close().await;
                result
            })
        };
        let answers = ask(phone_key).unwrap();
        assert_eq!(answers[0], b"{\"list\":{}}");
        assert_eq!(answers[1], b"{\"list\":{}}");
        assert_eq!(answers[2], b"\0\0\0\x03one\0\0\0\x03two");
        assert_eq!(ask(stranger_key), None);
        unsafe { programa_companion_close(handle) };
    }
}
