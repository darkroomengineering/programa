//! The iPhone companion transport for the Windows app (programa_companion.dll), as the macOS
//! app's MobileChatHost.swift does it with IrohLib: an Iroh endpoint that accepts one request
//! per connection from the paired iPhone (or from a phone holding a live pairing code), hands
//! it to the app, and writes the app's answer back. The app owns pairing, storage and every
//! answer; this crate owns the network, admission and the size limits.
//!
//! The C ABI: `programa_companion_start` binds the endpoint with the app's 32-byte secret key
//! and a request callback. Each admitted request reaches the callback on a worker thread with a
//! request id, the peer's endpoint id and the request bytes; the app answers it (from any
//! thread) with `programa_companion_respond`. `programa_companion_set_policy` says which peer
//! may connect and whether a pairing code is open. `programa_companion_ticket` returns a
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
use tokio::sync::oneshot;

/// The ALPN the iPhone dials (MobileChatWire.alpn).
pub const ALPN: &[u8] = b"programa/agent-companion/1";
/// MobileChatWire.maximumRequestBytes.
pub const MAXIMUM_REQUEST_BYTES: usize = 40 * 1024;
/// MobileChatWire.maximumResponseBytes.
pub const MAXIMUM_RESPONSE_BYTES: usize = 256 * 1024;
/// Connections served at once, as on macOS.
const MAXIMUM_ADMISSIONS: usize = 10;
/// A connection gets this long to send its request and receive the answer.
const CONNECTION_DEADLINE: Duration = Duration::from_secs(20);
/// How long a pairing ticket waits for the home relay.
const RELAY_WAIT: Duration = Duration::from_secs(12);

const STATUS_OK: i32 = 0;
const STATUS_ERROR: i32 = 1;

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
    /// Whether to start a handshake at all (macOS refuses before it knows the peer).
    pub fn admits_any(&self) -> bool {
        self.peer.is_some() || self.invitation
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
    pending: Mutex<HashMap<u64, oneshot::Sender<Vec<u8>>>>,
    next: AtomicU64,
    admissions: AtomicUsize,
    callback: RequestCallback,
    context: usize,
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
            next: AtomicU64::new(1),
            admissions: AtomicUsize::new(0),
            callback,
            context,
        });
        let accepting = endpoint.clone();
        let state = shared.clone();
        runtime.spawn(async move {
            while let Some(incoming) = accepting.accept().await {
                let policy = state.policy.lock().map(|p| p.clone()).unwrap_or_default();
                let admitted = state.admissions.load(Ordering::SeqCst);
                if !policy.admits_any() || admitted >= MAXIMUM_ADMISSIONS {
                    incoming.refuse();
                    continue;
                }
                state.admissions.fetch_add(1, Ordering::SeqCst);
                let state = state.clone();
                tokio::spawn(async move {
                    let _ =
                        tokio::time::timeout(CONNECTION_DEADLINE, serve(incoming, &state)).await;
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
            Some(sender) => sender.send(bytes).is_ok(),
            None => false,
        }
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
    let Ok(accepting) = incoming.accept() else {
        return;
    };
    let Ok(connection) = accepting.await else {
        return;
    };
    let _ = exchange(&connection, shared).await;
    // Connection failures can contain dial strings and peer identifiers, so none are kept.
    connection.close(VarInt::from_u32(0), b"");
}

async fn exchange(connection: &Connection, shared: &Arc<Shared>) -> Option<()> {
    if connection.alpn() != ALPN {
        return None;
    }
    let peer = connection.remote_id().to_string();
    let admitted = shared.policy.lock().ok()?.admits(&peer);
    if !admitted {
        return None;
    }
    connection.set_max_concurrent_bi_streams(VarInt::from_u32(1));
    let (mut send, mut recv) = connection.accept_bi().await.ok()?;
    let payload = recv.read_to_end(MAXIMUM_REQUEST_BYTES).await.ok()?;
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
    let (sender, receiver) = oneshot::channel();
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
    let answer = receiver.await;
    drop(_pending_guard);
    let answer = answer.ok()?;
    if answer.is_empty() || answer.len() > MAXIMUM_RESPONSE_BYTES {
        return None;
    }
    send.write_all(&answer).await.ok()?;
    send.finish().ok()?;
    // Keep the connection alive until the response's FIN is acknowledged.
    let _ = send.stopped().await;
    Some(())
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
        let Ok(mut policy) = host.shared.policy.lock() else {
            return STATUS_ERROR;
        };
        *policy = Policy {
            peer: (!text.is_empty()).then(|| text.to_owned()),
            invitation,
        };
        STATUS_OK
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

    #[test]
    fn policy_admits_the_paired_phone_or_a_live_invitation() {
        let closed = Policy::default();
        assert!(!closed.admits_any());
        assert!(!closed.admits("a"));
        let inviting = Policy {
            peer: None,
            invitation: true,
        };
        assert!(inviting.admits_any() && inviting.admits("a"));
        let paired = Policy {
            peer: Some("a".into()),
            invitation: false,
        };
        assert!(paired.admits("a") && !paired.admits("b"));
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
        unsafe { programa_companion_respond(handle, request, bytes.as_ptr(), bytes.len()) };
    }

    #[test]
    fn a_paired_phone_gets_its_answer_and_others_are_refused() {
        let slot: &'static Mutex<usize> = Box::leak(Box::new(Mutex::new(0)));
        let handle = unsafe {
            programa_companion_start([3u8; 32].as_ptr(), echo, slot as *const _ as *mut c_void)
        };
        assert!(!handle.is_null());
        *slot.lock().unwrap() = handle as usize;
        let host = unsafe { host(handle) }.unwrap();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let phone_key = SecretKey::from_bytes(&[9; 32]);
        let stranger_key = SecretKey::from_bytes(&[10; 32]);
        let phone = phone_key.public().to_string();
        unsafe { programa_companion_set_policy(handle, phone.as_ptr(), phone.len(), false) };
        // Dial over the loopback address, so the test needs no relay.
        let port = host
            .endpoint
            .bound_sockets()
            .into_iter()
            .find(|socket| socket.is_ipv4())
            .unwrap()
            .port();
        let target = EndpointAddr::from_parts(
            host.endpoint.id(),
            [TransportAddr::Ip(std::net::SocketAddr::from((
                [127, 0, 0, 1],
                port,
            )))],
        );
        let ask = |key: SecretKey| {
            let target = target.clone();
            runtime.block_on(async move {
                let client = Endpoint::builder(presets::Minimal)
                    .secret_key(key)
                    .relay_mode(RelayMode::Disabled)
                    .bind()
                    .await
                    .unwrap();
                let result = tokio::time::timeout(Duration::from_secs(10), async {
                    let connection = client.connect(target, ALPN).await.ok()?;
                    let (mut send, mut recv) = connection.open_bi().await.ok()?;
                    send.write_all(b"{\"list\":{}}").await.ok()?;
                    send.finish().ok()?;
                    recv.read_to_end(MAXIMUM_RESPONSE_BYTES).await.ok()
                })
                .await
                .ok()
                .flatten();
                client.close().await;
                result
            })
        };
        assert_eq!(ask(phone_key).as_deref(), Some(&b"{\"list\":{}}"[..]));
        assert_eq!(ask(stranger_key), None);
        unsafe { programa_companion_close(handle) };
    }
}
