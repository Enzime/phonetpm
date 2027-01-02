//! Phone-side transport: an iroh endpoint that accepts `phonetpm/1`
//! connections and hands every request to a foreign [`Handler`] (the Kotlin
//! app), which owns the Keystore and biometric UI.
//!
//! The Rust side is deliberately dumb: it does not know which peers are
//! paired, that is the handler's job (it gets the authenticated peer id).
//! Rust only asks [`Handler::accepts_peer`] right after the handshake so that
//! peers the app would refuse anyway cannot hold connection slots.

use std::collections::HashMap;
use std::hash::Hash;
use std::sync::Arc;
use std::time::Duration;

use iroh::endpoint::{presets, Connection, Incoming, QuicTransportConfig, RecvStream, SendStream, VarInt};
use iroh::{Endpoint, EndpointId, SecretKey};
use phonetpm_proto as proto;
use parking_lot::Mutex;
use tokio::sync::Semaphore;
use tokio::task::JoinSet;
use tokio::time::Instant;

use crate::calls::{Calls, Left, RESUME_TIMEOUT};

uniffi::setup_scaffolding!();

mod calls;
pub mod tagpq;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum KeyKind {
    Ssh,
    Age,
    AgeTagPq,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct KeyInfo {
    pub id: String,
    pub label: String,
    pub kind: KeyKind,
    /// See `phonetpm_proto::KeyInfo::public_key`.
    pub public_key: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum Request {
    Pair { host_name: String },
    ListKeys,
    Sign { key_id: String, data: Vec<u8>, description: Option<String> },
    Ecdh { key_id: String, peer_public_key: Vec<u8>, description: Option<String> },
    PushEndpoint,
    Unwrap { key_id: String, stanzas: Vec<Stanza>, description: Option<String> },
}

/// An age recipient stanza.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Stanza {
    pub tag: String,
    pub args: Vec<String>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, uniffi::Enum)]
pub enum Response {
    Paired { push_endpoint: Option<String> },
    Keys { keys: Vec<KeyInfo> },
    /// ASN.1 DER ECDSA signature.
    Signature { der: Vec<u8> },
    /// 32-byte x-coordinate of the shared point.
    SharedSecret { secret: Vec<u8> },
    Denied,
    UnknownKey,
    Error { message: String },
    /// UnifiedPush endpoint URL, `None` without a push distributor.
    PushEndpoint { endpoint: Option<String> },
    /// 16-byte age file key.
    FileKey { file_key: Vec<u8> },
    /// Approved, but no stanza decrypted.
    Undecryptable,
}

impl From<proto::Request> for Request {
    fn from(r: proto::Request) -> Self {
        match r {
            proto::Request::Pair { host_name } => Request::Pair { host_name },
            proto::Request::ListKeys => Request::ListKeys,
            proto::Request::Sign { key_id, data, description } => {
                Request::Sign { key_id, data, description }
            }
            proto::Request::Ecdh { key_id, peer_public_key, description } => {
                Request::Ecdh { key_id, peer_public_key, description }
            }
            proto::Request::PushEndpoint => Request::PushEndpoint,
            proto::Request::Unwrap { key_id, stanzas, description } => Request::Unwrap {
                key_id,
                stanzas: stanzas
                    .into_iter()
                    .map(|s| Stanza { tag: s.tag, args: s.args, body: s.body })
                    .collect(),
                description,
            },
        }
    }
}

impl From<Response> for proto::Response {
    fn from(r: Response) -> Self {
        match r {
            Response::Paired { push_endpoint } => proto::Response::Paired { push_endpoint },
            Response::Keys { keys } => proto::Response::Keys(
                keys.into_iter()
                    .map(|k| proto::KeyInfo {
                        id: k.id,
                        label: k.label,
                        kind: match k.kind {
                            KeyKind::Ssh => proto::KeyKind::Ssh,
                            KeyKind::Age => proto::KeyKind::Age,
                            KeyKind::AgeTagPq => proto::KeyKind::AgeTagPq,
                        },
                        public_key: k.public_key,
                    })
                    .collect(),
            ),
            Response::Signature { der } => proto::Response::Signature(der),
            Response::SharedSecret { secret } => proto::Response::SharedSecret(secret),
            Response::Denied => proto::Response::Denied,
            Response::UnknownKey => proto::Response::UnknownKey,
            Response::Error { message } => proto::Response::Error(message),
            Response::PushEndpoint { endpoint } => proto::Response::PushEndpoint(endpoint),
            Response::FileKey { file_key } => proto::Response::FileKey(file_key),
            Response::Undecryptable => proto::Response::Undecryptable,
        }
    }
}

/// What happened to a request while `Handler::handle` is running for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RequestEvent {
    /// The connection was lost, so an answer would reach nobody right now. The
    /// host may ask again.
    Disconnected,
    /// The host asked again on a new connection, which gets the answer.
    Resumed,
    /// The host no longer wants an answer: its user interrupted the command,
    /// or it has waited long enough.
    Cancelled,
    /// The host did not ask again after the connection was lost.
    HostLost,
    /// `Node::stop` was called.
    Stopped,
}

impl RequestEvent {
    /// Whether the request is over: whatever `handle` returns goes nowhere.
    pub fn is_final(self) -> bool {
        !matches!(self, Self::Disconnected | Self::Resumed)
    }
}

/// Implemented by the app. `handle` is invoked on a blocking thread and may
/// take as long as the biometric prompt needs; requests are handled
/// concurrently, so the implementation must serialise UI itself.
#[uniffi::export(callback_interface)]
pub trait Handler: Send + Sync {
    /// `request_id` is unique within the process.
    fn handle(&self, request_id: u64, peer_id: String, request: Request) -> Response;
    /// Called in order for each request that needs the user. After `Cancelled`,
    /// `HostLost` or `Stopped` it cannot be answered any more and must leave the
    /// screen. Returns false if `handle` does not know `request_id` yet, or has
    /// its answer already; the event then comes again. An approval given before
    /// `Resumed` was accepted does not count, and `handle` is called once more.
    fn request_changed(&self, request_id: u64, event: RequestEvent) -> bool;
    /// Whether connections from `peer_id` should be served at all: true iff
    /// the peer is paired or the pairing window is open. Called once per
    /// connection right after the handshake; must be cheap and never show UI.
    fn accepts_peer(&self, peer_id: String) -> bool;
}

#[derive(Debug, uniffi::Error)]
#[uniffi(flat_error)]
pub enum NodeError {
    InvalidSecretKey,
    Bind(String),
}

impl std::fmt::Display for NodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NodeError::InvalidSecretKey => write!(f, "secret key must be 32 bytes"),
            NodeError::Bind(e) => write!(f, "bind: {e}"),
        }
    }
}

impl std::error::Error for NodeError {}

/// Random 32-byte iroh secret key; persist it so the endpoint id is stable.
#[uniffi::export]
pub fn generate_secret_key() -> Vec<u8> {
    SecretKey::generate().to_bytes().to_vec()
}

/// Endpoint id (hex) for a stored secret key, without binding.
#[uniffi::export]
pub fn endpoint_id_for(secret_key: Vec<u8>) -> Result<String, NodeError> {
    Ok(parse_secret(&secret_key)?.public().to_string())
}

fn parse_secret(bytes: &[u8]) -> Result<SecretKey, NodeError> {
    let arr: [u8; 32] = bytes.try_into().map_err(|_| NodeError::InvalidSecretKey)?;
    Ok(SecretKey::from_bytes(&arr))
}

#[derive(uniffi::Object)]
pub struct Node {
    rt: tokio::runtime::Runtime,
    ep: Endpoint,
    calls: Arc<Calls>,
}

#[uniffi::export]
impl Node {
    /// Bind the endpoint and start accepting connections. Blocks until bound.
    #[uniffi::constructor]
    pub fn start(secret_key: Vec<u8>, handler: Box<dyn Handler>) -> Result<Arc<Self>, NodeError> {
        init_logging();
        let secret = parse_secret(&secret_key)?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .map_err(|e| NodeError::Bind(e.to_string()))?;
        // Remote peers are unauthenticated until the handler checks pairing,
        // so bound what any of them can make us hold: few streams per
        // connection, no uni streams (the protocol never uses them).
        let transport = QuicTransportConfig::builder()
            .max_concurrent_bidi_streams(VarInt::from_u32(MAX_STREAMS_PER_CONN))
            .max_concurrent_uni_streams(VarInt::from_u32(0))
            .build();
        let ep = rt
            .block_on(
                Endpoint::builder(presets::N0)
                    .secret_key(secret)
                    .alpns(vec![proto::ALPN.to_vec()])
                    .transport_config(transport)
                    .bind(),
            )
            .map_err(|e| NodeError::Bind(e.to_string()))?;
        let calls = Calls::new(Arc::from(handler), RESUME_TIMEOUT);
        rt.spawn(accept_loop(ep.clone(), calls.clone()));
        tracing::info!(id = %ep.id(), "phonetpm node started");
        Ok(Arc::new(Node { rt, ep, calls }))
    }

    pub fn endpoint_id(&self) -> String {
        self.ep.id().to_string()
    }

    /// Call after connectivity changes (wifi <-> cellular) to re-probe paths.
    pub fn network_changed(&self) {
        self.rt.block_on(self.ep.network_change());
    }

    /// Close the endpoint, then end the requests still waiting for the user.
    /// In this order the hosts see a lost connection, which they may ask again
    /// after, and not an answer. The object is unusable afterwards.
    pub fn stop(&self) {
        self.rt.block_on(async {
            self.ep.close().await;
            self.calls.stop().await;
        });
    }
}

/// Concurrent in-flight handshakes; further incoming connections are refused.
const MAX_HANDSHAKES: usize = 32;
/// Concurrent accepted connections from all peers.
const MAX_CONNECTIONS: usize = 64;
/// Concurrent accepted connections from a single peer.
const MAX_CONNECTIONS_PER_PEER: usize = 4;
/// Concurrent bidi streams (requests) a single peer may open.
const MAX_STREAMS_PER_CONN: u32 = 4;
/// Deadline for a peer to deliver its complete request frame.
const REQUEST_READ_TIMEOUT: Duration = Duration::from_secs(10);
/// Deadline for the host to read an answer.
const ANSWER_READ_TIMEOUT: Duration = Duration::from_secs(10);
/// A connection with no request in flight is closed after this long without
/// opening a stream (counted from the handshake or the last finished request).
const IDLE_TIMEOUT: Duration = Duration::from_secs(15);

/// Application close codes sent to the peer, besides `proto::CLOSE_NOT_ACCEPTED`.
const CLOSE_TOO_MANY: u32 = 2;
const CLOSE_IDLE: u32 = 3;

/// Counts live connections per peer and in total; a slot is released when its
/// [`ConnSlot`] is dropped.
struct ConnLimits<K: Eq + Hash> {
    per_peer: usize,
    total: usize,
    state: Mutex<ConnCounts<K>>,
}

struct ConnCounts<K> {
    total: usize,
    by_peer: HashMap<K, usize>,
}

struct ConnSlot<K: Eq + Hash + Clone> {
    limits: Arc<ConnLimits<K>>,
    peer: K,
}

impl<K: Eq + Hash + Clone> ConnLimits<K> {
    fn new(per_peer: usize, total: usize) -> Arc<Self> {
        Arc::new(ConnLimits {
            per_peer,
            total,
            state: Mutex::new(ConnCounts { total: 0, by_peer: HashMap::new() }),
        })
    }

    /// Take a slot for `peer`, or `None` if it or everyone is at the cap.
    fn try_acquire(self: &Arc<Self>, peer: K) -> Option<ConnSlot<K>> {
        let mut s = self.state.lock();
        if s.total >= self.total {
            return None;
        }
        let n = s.by_peer.entry(peer.clone()).or_insert(0);
        if *n >= self.per_peer {
            return None;
        }
        *n += 1;
        s.total += 1;
        Some(ConnSlot { limits: self.clone(), peer })
    }
}

impl<K: Eq + Hash + Clone> Drop for ConnSlot<K> {
    fn drop(&mut self) {
        let mut s = self.limits.state.lock();
        s.total -= 1;
        if let Some(n) = s.by_peer.get_mut(&self.peer) {
            *n -= 1;
            if *n == 0 {
                s.by_peer.remove(&self.peer);
            }
        }
    }
}

async fn accept_loop(ep: Endpoint, calls: Arc<Calls>) {
    let handshakes = Arc::new(Semaphore::new(MAX_HANDSHAKES));
    let limits = ConnLimits::<EndpointId>::new(MAX_CONNECTIONS_PER_PEER, MAX_CONNECTIONS);
    while let Some(incoming) = ep.accept().await {
        let Ok(permit) = handshakes.clone().try_acquire_owned() else {
            tracing::warn!("handshake limit reached, refusing incoming connection");
            incoming.refuse();
            continue;
        };
        let limits = limits.clone();
        let calls = calls.clone();
        tokio::spawn(async move {
            // The handshake permit covers only the handshake and the cheap
            // admission check, never the lifetime of the connection.
            let admitted = admit(incoming, calls.handler(), &limits).await;
            drop(permit);
            if let Some((conn, slot)) = admitted {
                serve_connection(conn, calls).await;
                drop(slot);
            }
        });
    }
}

/// Complete the handshake and decide whether to serve the connection: the
/// handler must accept the peer, and the peer must be within its connection
/// cap. Rejected connections are closed before any stream is accepted.
async fn admit(
    incoming: Incoming,
    handler: &Arc<dyn Handler>,
    limits: &Arc<ConnLimits<EndpointId>>,
) -> Option<(Connection, ConnSlot<EndpointId>)> {
    let conn = match incoming.await {
        Ok(c) => c,
        Err(e) => {
            tracing::warn!("incoming connection failed: {e}");
            return None;
        }
    };
    let remote = conn.remote_id();
    let peer = remote.to_string();
    let h = handler.clone();
    let p = peer.clone();
    let accepted = tokio::task::spawn_blocking(move || h.accepts_peer(p))
        .await
        .unwrap_or(false);
    if !accepted {
        tracing::info!(%peer, "peer not accepted, closing connection");
        conn.close(VarInt::from_u32(proto::CLOSE_NOT_ACCEPTED), b"not paired");
        return None;
    }
    let Some(slot) = limits.try_acquire(remote) else {
        tracing::warn!(%peer, "connection limit reached, closing connection");
        conn.close(VarInt::from_u32(CLOSE_TOO_MANY), b"too many connections");
        return None;
    };
    Some((conn, slot))
}

async fn serve_connection(conn: Connection, calls: Arc<Calls>) {
    let peer = conn.remote_id();
    let conn_id = calls::next_id();
    tracing::info!(%peer, "connection accepted");
    let mut streams = JoinSet::new();
    let mut idle_deadline = Instant::now() + IDLE_TIMEOUT;
    loop {
        tokio::select! {
            accepted = conn.accept_bi() => {
                let (send, recv) = match accepted {
                    Ok(s) => s,
                    Err(e) => {
                        tracing::info!(%peer, "connection closed: {e}");
                        break;
                    }
                };
                let calls = calls.clone();
                streams.spawn(async move {
                    if let Err(e) = serve_stream(peer, conn_id, send, recv, calls).await {
                        tracing::warn!(%peer, "request failed: {e}");
                    }
                });
            }
            Some(_) = streams.join_next(), if !streams.is_empty() => {
                if streams.is_empty() {
                    idle_deadline = Instant::now() + IDLE_TIMEOUT;
                }
            }
            // Paused while any request is in flight.
            () = tokio::time::sleep_until(idle_deadline), if streams.is_empty() => {
                tracing::info!(%peer, "connection idle, closing");
                conn.close(VarInt::from_u32(CLOSE_IDLE), b"idle");
                break;
            }
        }
    }
    // A request still running must keep its handler permit until the
    // blocking handler call returns, so let the tasks finish on their own.
    streams.detach_all();
}

async fn read_request(recv: &mut RecvStream) -> Result<proto::Request, Box<dyn std::error::Error + Send + Sync>> {
    let mut len = [0u8; 4];
    recv.read_exact(&mut len).await?;
    let len = proto::check_len(u32::from_be_bytes(len))?;
    let mut body = vec![0u8; len];
    recv.read_exact(&mut body).await?;
    Ok(proto::decode(&body)?)
}

async fn serve_stream(
    peer: EndpointId,
    conn_id: u64,
    mut send: SendStream,
    mut recv: RecvStream,
    calls: Arc<Calls>,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let req = tokio::time::timeout(REQUEST_READ_TIMEOUT, read_request(&mut recv))
        .await
        .map_err(|_| "timed out reading request")??;
    let resp = if calls::needs_user(&req) {
        let mut ticket = calls.submit(peer, conn_id, req);
        tokio::select! {
            answer = &mut ticket.answer => answer.map_err(|_| "ended without an answer, or sent again")?,
            stopped = send.stopped() => {
                let left = if stopped.is_ok() { Left::Cancelled } else { Left::Lost };
                calls.leave(&ticket, left);
                return Err("the host is gone".into());
            }
        }
    } else {
        calls.answer_now(peer, req).await?
    };
    let frame = proto::encode(&proto::Response::from(resp))?;
    send.write_all(&frame).await?;
    send.finish()?;
    // Keep the stream alive until the peer has read the response.
    let _ = tokio::time::timeout(ANSWER_READ_TIMEOUT, send.stopped()).await;
    Ok(())
}

#[cfg(target_os = "android")]
fn init_logging() {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        android_logger::init_once(
            android_logger::Config::default()
                .with_max_level(log::LevelFilter::Info)
                .with_tag("phonetpm"),
        );
    });
}

#[cfg(not(target_os = "android"))]
fn init_logging() {}

/// Registers the JVM and application context with iroh so its DNS resolver
/// can read the system nameservers. Kotlin side:
/// `external fun nativeInit(ctx: Context)` in class `dev.phonetpm.app.Native`.
#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_dev_phonetpm_app_Native_nativeInit(
    env: jni::JNIEnv,
    _class: jni::objects::JClass,
    ctx: jni::objects::JObject,
) {
    let vm = match env.get_java_vm() {
        Ok(vm) => vm.get_java_vm_pointer() as *mut std::ffi::c_void,
        Err(_) => return,
    };
    let Ok(global) = env.new_global_ref(ctx) else { return };
    let ctx_ptr = global.as_raw() as *mut std::ffi::c_void;
    std::mem::forget(global);
    unsafe { iroh::dns::install_android_jni_context(vm, ctx_ptr) };
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering::SeqCst;

    #[test]
    fn conn_limits_per_peer_and_total() {
        let limits = ConnLimits::<u8>::new(2, 3);
        let a1 = limits.try_acquire(1).unwrap();
        let a2 = limits.try_acquire(1).unwrap();
        assert!(limits.try_acquire(1).is_none(), "per-peer cap");
        let b1 = limits.try_acquire(2).unwrap();
        assert!(limits.try_acquire(3).is_none(), "total cap");
        drop(a1);
        assert!(limits.try_acquire(2).is_some(), "slot freed on drop");
        drop((a2, b1));
        let s = limits.state.lock();
        assert_eq!(s.total, 0);
        assert!(s.by_peer.is_empty());
    }

    /// The phone's side of a request: counts calls, and answers each only
    /// once the test has approved it, or the request is over.
    struct TestHandler {
        calls: std::sync::atomic::AtomicU32,
        approvals: Mutex<std::sync::mpsc::Receiver<()>>,
        approve: std::sync::mpsc::Sender<()>,
        events: Mutex<Vec<RequestEvent>>,
        /// How many events to turn down, as if `handle` had only just begun.
        unready: std::sync::atomic::AtomicI32,
    }

    impl Handler for Arc<TestHandler> {
        fn handle(&self, _request_id: u64, _peer_id: String, _request: Request) -> Response {
            let n = self.calls.fetch_add(1, SeqCst) + 1;
            match self.approvals.lock().recv_timeout(Duration::from_secs(10)) {
                Ok(()) => Response::Signature { der: vec![n as u8] },
                Err(_) => Response::Denied,
            }
        }

        fn request_changed(&self, _request_id: u64, event: RequestEvent) -> bool {
            if self.unready.fetch_sub(1, SeqCst) > 0 {
                return false;
            }
            self.events.lock().push(event);
            if event.is_final() {
                self.approve.send(()).unwrap();
            }
            true
        }

        fn accepts_peer(&self, _peer_id: String) -> bool {
            true
        }
    }

    struct TestPhone {
        ep: Endpoint,
        calls: Arc<Calls>,
        handler: Arc<TestHandler>,
        approve: std::sync::mpsc::Sender<()>,
    }

    impl TestPhone {
        async fn start() -> Self {
            Self::with_resume_timeout(RESUME_TIMEOUT).await
        }

        async fn with_resume_timeout(resume_timeout: Duration) -> Self {
            let ep = endpoint().await;
            let (approve, approvals) = std::sync::mpsc::channel();
            let handler = Arc::new(TestHandler {
                calls: Default::default(),
                approvals: Mutex::new(approvals),
                approve: approve.clone(),
                events: Default::default(),
                unready: Default::default(),
            });
            let calls = Calls::new(Arc::new(handler.clone()), resume_timeout);
            tokio::spawn(accept_loop(ep.clone(), calls.clone()));
            TestPhone { ep, calls, handler, approve }
        }

        /// Waits for the next event, and checks that it is the only one.
        async fn expect_event(&self, event: RequestEvent) {
            for _ in 0..100 {
                if !self.handler.events.lock().is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(std::mem::take(&mut *self.handler.events.lock()), [event]);
        }

        async fn connect(&self, host: &Endpoint) -> Connection {
            host.connect(self.ep.addr(), proto::ALPN).await.unwrap()
        }

        /// Waits until `n` requests in all have reached the handler, and a
        /// little longer for any that should not.
        async fn expect_calls(&self, n: u32) {
            for _ in 0..100 {
                if self.handler.calls.load(SeqCst) >= n {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
            assert_eq!(self.handler.calls.load(SeqCst), n, "requests shown to the user");
        }
    }

    async fn endpoint() -> Endpoint {
        Endpoint::builder(presets::Minimal).alpns(vec![proto::ALPN.to_vec()]).bind().await.unwrap()
    }

    fn sign(description: &str) -> proto::Request {
        proto::Request::Sign { key_id: "k".into(), data: vec![1, 2, 3], description: Some(description.into()) }
    }

    fn ecdh() -> proto::Request {
        proto::Request::Ecdh { key_id: "k".into(), peer_public_key: vec![1, 2, 3], description: None }
    }

    /// Sends `req` as the host does; the stream then delivers the answer.
    async fn ask(conn: &Connection, req: &proto::Request) -> RecvStream {
        let (mut send, recv) = conn.open_bi().await.unwrap();
        send.write_all(&proto::encode(req).unwrap()).await.unwrap();
        send.finish().unwrap();
        recv
    }

    /// The number of the call that was approved, or `None` without an answer.
    async fn answer(mut recv: RecvStream) -> Option<u8> {
        let frame = tokio::time::timeout(Duration::from_secs(5), recv.read_to_end(1000)).await.ok()?.ok()?;
        match proto::decode(frame.get(4..)?).unwrap() {
            proto::Response::Signature(der) => Some(der[0]),
            other => panic!("{other:?}"),
        }
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn resent_request_is_shown_and_answered_once() {
        for req in [sign("login"), ecdh()] {
            let (phone, host) = (TestPhone::start().await, endpoint().await);
            let first = phone.connect(&host).await;
            let lost = ask(&first, &req).await;
            phone.expect_calls(1).await;
            first.close(0u32.into(), b"");

            let second = phone.connect(&host).await;
            let resent = ask(&second, &req).await;
            phone.expect_calls(1).await;
            phone.approve.send(()).unwrap();
            assert_eq!(answer(resent).await, Some(1));
            assert_eq!(answer(lost).await, None);

            // The approval is used up.
            let again = ask(&phone.connect(&host).await, &req).await;
            phone.expect_calls(2).await;
            drop(again);
        }
    }

    /// The host may notice a dead connection before the phone does.
    #[tokio::test(flavor = "multi_thread")]
    async fn only_the_latest_connection_gets_the_answer() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let (first, second) = (phone.connect(&host).await, phone.connect(&host).await);
        let old = ask(&first, &sign("login")).await;
        phone.expect_calls(1).await;
        let new = ask(&second, &sign("login")).await;
        phone.expect_calls(1).await;
        phone.approve.send(()).unwrap();
        assert_eq!(answer(new).await, Some(1));
        assert_eq!(answer(old).await, None);
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn other_requests_need_their_own_approval() {
        let (phone, host, other_host) = (TestPhone::start().await, endpoint().await, endpoint().await);
        let first = phone.connect(&host).await;
        let _a = ask(&first, &sign("login")).await;
        phone.expect_calls(1).await;
        // Nothing was lost, so this is another client asking for the same.
        let _b = ask(&first, &sign("login")).await;
        phone.expect_calls(2).await;
        first.close(0u32.into(), b"");

        let second = phone.connect(&host).await;
        let _c = ask(&second, &sign("another description")).await;
        phone.expect_calls(3).await;
        let stranger = phone.connect(&other_host).await;
        let _d = ask(&stranger, &sign("login")).await;
        phone.expect_calls(4).await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn approval_without_a_connection_is_not_kept() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let first = phone.connect(&host).await;
        let _lost = ask(&first, &ecdh()).await;
        phone.expect_calls(1).await;
        first.close(0u32.into(), b"");
        tokio::time::sleep(Duration::from_millis(200)).await;
        phone.approve.send(()).unwrap();
        tokio::time::sleep(Duration::from_millis(200)).await;

        let second = phone.connect(&host).await;
        let again = ask(&second, &ecdh()).await;
        phone.expect_calls(2).await;
        phone.approve.send(()).unwrap();
        assert_eq!(answer(again).await, Some(2));
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn cancelled_request_is_taken_back() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let first = phone.connect(&host).await;
        let unwanted = ask(&first, &ecdh()).await;
        phone.expect_calls(1).await;
        // Events may come before the app knows the request.
        phone.handler.unready.store(2, SeqCst);
        drop(unwanted);
        phone.expect_event(RequestEvent::Cancelled).await;

        // The same file decrypted again is a new request.
        let second = phone.connect(&host).await;
        let _again = ask(&second, &ecdh()).await;
        phone.expect_calls(2).await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn lost_connection_is_reported_until_the_host_returns_or_not() {
        let phone = TestPhone::with_resume_timeout(Duration::from_millis(1500)).await;
        let host = endpoint().await;
        let first = phone.connect(&host).await;
        let _lost = ask(&first, &sign("login")).await;
        phone.expect_calls(1).await;
        first.close(0u32.into(), b"");
        phone.expect_event(RequestEvent::Disconnected).await;

        let second = phone.connect(&host).await;
        let _resent = ask(&second, &sign("login")).await;
        phone.expect_event(RequestEvent::Resumed).await;
        // The time the first loss left is over, but the host is back.
        tokio::time::sleep(Duration::from_millis(1600)).await;
        second.close(0u32.into(), b"");
        phone.expect_event(RequestEvent::Disconnected).await;
        phone.expect_event(RequestEvent::HostLost).await;

        // Too late to take it over.
        let _late = ask(&phone.connect(&host).await, &sign("login")).await;
        phone.expect_calls(2).await;
    }

    /// Hosts never send a pairing again.
    #[tokio::test(flavor = "multi_thread")]
    async fn pairing_ends_with_its_connection() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let first = phone.connect(&host).await;
        let _lost = ask(&first, &proto::Request::Pair { host_name: "h".into() }).await;
        phone.expect_calls(1).await;
        first.close(0u32.into(), b"");
        phone.expect_event(RequestEvent::HostLost).await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn stop_ends_every_request() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let conn = phone.connect(&host).await;
        let unanswered = ask(&conn, &sign("login")).await;
        phone.expect_calls(1).await;
        phone.calls.stop().await;
        phone.expect_event(RequestEvent::Stopped).await;
        // No answer, not even a refusal: that would be final for the host.
        assert_eq!(answer(unanswered).await, None);
        let _late = ask(&conn, &sign("another")).await;
        phone.expect_calls(1).await;
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn approval_from_before_the_host_returned_does_not_count() {
        let (phone, host) = (TestPhone::start().await, endpoint().await);
        let first = phone.connect(&host).await;
        let _lost = ask(&first, &ecdh()).await;
        phone.expect_calls(1).await;
        // Busy with the answer.
        phone.handler.unready.store(i32::MAX, SeqCst);
        let second = phone.connect(&host).await;
        let again = ask(&second, &ecdh()).await;
        phone.expect_calls(1).await;
        phone.approve.send(()).unwrap();
        phone.expect_calls(2).await;
        phone.approve.send(()).unwrap();
        assert_eq!(answer(again).await, Some(2));
    }
}
