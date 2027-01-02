//! iroh transport to the phone: one bi-stream per request, lazily connected,
//! connection reused. A phone that sleeps between requests is woken via its
//! push endpoint before connecting. If the connection dies before the answer,
//! the request is sent again on a new one until it has one or time runs out.

use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use iroh::endpoint::{presets, Connection, ConnectionError, QuicTransportConfig};
use iroh::{Endpoint, EndpointId, SecretKey};
use tokio::sync::Mutex;
use tracing::{debug, info, warn};

use crate::config;
use crate::keylist::KeyList;
use crate::proto::{self, Request, Response};

/// Upper bound on a request, from waking the phone to the answer. sshd gives a
/// login 120 s by default.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(110);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
/// One attempt to connect to a phone that is waking up. QUIC repeats its first
/// packet after 1, 3, 7 and 15 s, so a longer attempt would miss a phone that
/// comes up in the meantime. Every third one is longer, for slow networks.
const DIAL_TIMEOUT: Duration = Duration::from_secs(5);
const LONG_DIAL_TIMEOUT: Duration = Duration::from_secs(10);
const DIAL_PAUSE: Duration = Duration::from_millis(500);
/// A phone whose app was killed or suspended goes silent without closing the
/// connection, which then counts as dead after this long.
const LINK_TIMEOUT: Duration = Duration::from_secs(10);
const LINK_KEEP_ALIVE: Duration = Duration::from_secs(3);
const PUSH_TIMEOUT: Duration = Duration::from_secs(10);
/// For requests the phone answers without the user.
const REFRESH_TIMEOUT: Duration = Duration::from_secs(10);

pub async fn bind(secret_key: SecretKey) -> Result<Endpoint> {
    let transport = QuicTransportConfig::builder()
        .max_idle_timeout(Some(LINK_TIMEOUT.try_into()?))
        .keep_alive_interval(LINK_KEEP_ALIVE)
        .default_path_keep_alive_interval(LINK_KEEP_ALIVE)
        .build();
    Endpoint::builder(presets::N0)
        .transport_config(transport)
        .secret_key(secret_key)
        .bind()
        .await
        .context("binding iroh endpoint")
}

pub struct Phone {
    endpoint: Endpoint,
    id: EndpointId,
    conn: Mutex<Option<Connection>>,
    last_request: std::sync::Mutex<Instant>,
    push: Option<Arc<Push>>,
    keys: Arc<KeyList>,
}

impl Phone {
    pub fn new(endpoint: Endpoint, id: EndpointId) -> Self {
        Self {
            endpoint,
            id,
            conn: Mutex::new(None),
            last_request: std::sync::Mutex::new(Instant::now()),
            push: None,
            keys: Arc::default(),
        }
    }

    pub fn endpoint(&self) -> &Endpoint {
        &self.endpoint
    }

    /// Time since the last request started or finished (or since creation).
    pub fn idle_for(&self) -> Duration {
        self.last_request.lock().expect("not poisoned").elapsed()
    }

    fn touch(&self) {
        *self.last_request.lock().expect("not poisoned") = Instant::now();
    }

    /// Enables waking the phone via push and keeping its endpoint (and
    /// the config file) up to date. Without this the phone must be listening.
    pub fn with_push(mut self, endpoint: Option<String>) -> Result<Self> {
        self.push = Some(Arc::new(Push::new(endpoint)?));
        Ok(self)
    }

    /// Keeps the phone's SSH keys in `keys`.
    pub fn with_keys(mut self, keys: KeyList) -> Self {
        self.keys = Arc::new(keys);
        self
    }

    /// Kept up to date whenever the phone is connected.
    pub fn keys(&self) -> &KeyList {
        &self.keys
    }

    async fn connect_once(&self, timeout: Duration) -> Result<Connection> {
        tokio::time::timeout(timeout, self.endpoint.connect(self.id, proto::ALPN))
            .await
            .map_err(|_| anyhow!("timed out connecting to phone"))?
            .context("connecting to phone")
    }

    /// Connects, first waking the phone for `wake` if it has a push endpoint.
    /// The phone needs a few seconds to start its endpoint, and the user may
    /// have to open the app first, so this keeps trying until `until`. One
    /// without a push endpoint should be listening already, unless it was just
    /// `lost`.
    async fn connect(&self, until: Instant, wake: Option<&Request>, lost: bool) -> Result<Connection> {
        info!(phone = %self.id.fmt_short(), "connecting to phone");
        let Some(push) = &self.push else { return self.connect_once(CONNECT_TIMEOUT).await };
        let conn = match push.endpoint() {
            None if !lost => self.connect_once(CONNECT_TIMEOUT.min(until - Instant::now())).await?,
            url => {
                let pushed = match (url, wake) {
                    (Some(url), Some(req)) => push.wake(&url, req).await,
                    _ => Ok(()),
                };
                if let Err(e) = &pushed {
                    warn!("wake push failed ({e:#}); trying to connect anyway");
                }
                let mut attempt = 1;
                loop {
                    let timeout = if attempt % 3 == 0 { LONG_DIAL_TIMEOUT } else { DIAL_TIMEOUT };
                    let left = until.saturating_duration_since(Instant::now());
                    match self.connect_once(timeout.min(left)).await {
                        Ok(conn) => break conn,
                        Err(e) if left > timeout => {
                            debug!("phone not up yet: {e:#}");
                            tokio::time::sleep(DIAL_PAUSE).await;
                        }
                        Err(e) => {
                            return Err(match pushed {
                                Ok(()) => e.context("phone did not come up"),
                                Err(p) => e.context(format!(
                                    "wake push failed: {p:#}; phone did not come up"
                                )),
                            })
                        }
                    }
                    attempt += 1;
                }
            }
        };
        let (push, keys, refresh) = (push.clone(), self.keys.clone(), conn.clone());
        tokio::spawn(async move {
            tokio::join!(push.refresh(&refresh), refresh_keys(&keys, &refresh));
        });
        Ok(conn)
    }

    /// Sends one request and waits for the answer. Dropping the future takes
    /// the request back from the phone.
    pub async fn request(&self, req: &Request) -> Result<Response> {
        self.touch();
        let resp = self.request_inner(req).await;
        self.touch();
        match (&resp, req) {
            (Ok(Response::Keys(keys)), _) => self.keys.set(keys),
            (Ok(Response::UnknownKey), Request::Sign { key_id, .. }) => self.keys.forget(key_id),
            _ => {}
        }
        resp
    }

    async fn request_inner(&self, req: &Request) -> Result<Response> {
        let frame = proto::encode(req)?;
        let until = Instant::now() + REQUEST_TIMEOUT;
        // One request at a time, so that one connection is enough.
        let mut guard = tokio::time::timeout_at(until.into(), self.conn.lock())
            .await
            .map_err(|_| anyhow!("timed out waiting for earlier requests"))?;
        let (mut wake, mut lost) = (Some(req), false);
        loop {
            let open = guard.take().filter(|c| c.close_reason().is_none());
            let conn = match open {
                Some(conn) => conn,
                None => {
                    let conn = self.connect(until, wake, lost).await?;
                    wake = None;
                    conn
                }
            };
            let conn = guard.insert(conn);
            let left = until.saturating_duration_since(Instant::now());
            let err = match roundtrip(conn, &frame, left).await {
                Ok(resp) => return Ok(resp),
                Err(e) => e,
            };
            // Ask again only if the connection died: the phone then did
            // nothing, or did it for an answer that is lost, and in both cases
            // the user has to approve (again). On a live connection, whatever
            // went wrong is the phone's last word.
            let Some(closed) = conn.close_reason() else { return Err(err) };
            if self.push.is_none() || refused(&closed) || Instant::now() >= until {
                return Err(err);
            }
            warn!("lost the phone ({err:#}); connecting again");
            lost = true;
            if wake.is_none() {
                tokio::time::sleep(DIAL_PAUSE).await;
            }
        }
    }
}

/// Whether the phone closed the connection because it does not know this host.
fn refused(closed: &ConnectionError) -> bool {
    matches!(closed, ConnectionError::ApplicationClosed(c) if c.error_code == proto::CLOSE_NOT_ACCEPTED.into())
}

/// The phone answers this without the user, and it is connected anyway, so new
/// and deleted keys are noticed without waking it for them.
async fn refresh_keys(keys: &KeyList, conn: &Connection) {
    let resp = match proto::encode(&Request::ListKeys) {
        Ok(frame) => roundtrip(conn, &frame, REFRESH_TIMEOUT).await,
        Err(e) => Err(e.into()),
    };
    match resp {
        Ok(Response::Keys(listed)) => keys.set(&listed),
        Ok(other) => debug!("unexpected response to ListKeys: {}", response_kind(&other)),
        Err(e) => debug!("phone did not list its keys: {e:#}"),
    }
}

/// The phone's push endpoint and the HTTP client to wake it.
struct Push {
    endpoint: std::sync::Mutex<Option<String>>,
    http: reqwest::Client,
}

impl Push {
    fn new(endpoint: Option<String>) -> Result<Self> {
        // reqwest is built without a default provider; iroh already uses aws-lc-rs.
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
        let endpoint = endpoint.and_then(checked_push_url);
        // No redirects: the phone chooses the URL, it must not be able to
        // bounce the host's POST elsewhere. No idle pooled connections: wakes
        // are minutes apart and a pooled connection the server or a NAT
        // dropped silently makes the next POST fail.
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .pool_max_idle_per_host(0)
            .timeout(PUSH_TIMEOUT)
            .build()
            .context("building HTTP client")?;
        Ok(Self { endpoint: std::sync::Mutex::new(endpoint), http })
    }

    fn endpoint(&self) -> Option<String> {
        self.endpoint.lock().expect("not poisoned").clone()
    }

    /// POSTs a wake message to the push endpoint. It says at most whether there
    /// is something to approve. `TTL`/`Urgency` are
    /// the Web Push headers UnifiedPush servers understand. Retried once.
    async fn wake(&self, url: &str, req: &Request) -> Result<()> {
        info!("waking phone via push");
        if let Err(e) = self.post_wake(url, req).await {
            warn!("wake push failed ({e:#}); retrying once");
            self.post_wake(url, req).await?;
        }
        Ok(())
    }

    async fn post_wake(&self, url: &str, req: &Request) -> Result<()> {
        let text = match req {
            Request::ListKeys => "A host is asking for the phone's public keys. Tap to open phonetpm",
            _ => "Tap to approve a phonetpm request",
        };
        let req = self.http.post(url).header("TTL", "60").header("Urgency", "high");
        let req = if needs_tap(url) {
            // Shown by the ntfy app; tapping it opens phonetpm.
            req.header("X-Title", "phonetpm")
                .header("X-Click", "phonetpm://wake")
                .header("X-Priority", "high")
                .header("X-Tags", "key")
                .body(text)
        } else {
            req.body("wake")
        };
        req.send()
            .await
            .and_then(reqwest::Response::error_for_status)
            // Whoever knows the URL can wake the phone.
            .map_err(reqwest::Error::without_url)
            .context("sending push")?;
        Ok(())
    }

    /// Asks the phone for its current endpoint and persists a change. Phones
    /// predating `PushEndpoint` fail the stream; that just keeps the old value.
    async fn refresh(&self, conn: &Connection) {
        let resp = match proto::encode(&Request::PushEndpoint) {
            Ok(frame) => roundtrip(conn, &frame, REFRESH_TIMEOUT).await,
            Err(e) => Err(e.into()),
        };
        let new = match resp {
            Ok(Response::PushEndpoint(new)) => new.and_then(checked_push_url),
            Ok(other) => {
                return debug!("unexpected response to PushEndpoint: {}", response_kind(&other))
            }
            Err(e) => return debug!("phone did not report a push endpoint: {e:#}"),
        };
        {
            let mut cur = self.endpoint.lock().expect("not poisoned");
            if *cur == new {
                return;
            }
            cur.clone_from(&new);
        }
        info!(present = new.is_some(), "phone push endpoint changed");
        let saved = config::load_config().and_then(|mut cfg| {
            cfg.push_endpoint = new;
            config::save_config(&cfg)
        });
        if let Err(e) = saved {
            warn!("saving push endpoint: {e:#}");
        }
    }
}

/// Whether the endpoint is a plain ntfy topic, whose notification the user has
/// to tap. The phone marks those with the fragment `#tap`, which is not sent.
fn needs_tap(url: &str) -> bool {
    reqwest::Url::parse(url).is_ok_and(|u| u.fragment() == Some("tap"))
}

/// Accepts a push endpoint only if it is an `https` URL; anything else is
/// dropped (and never POSTed to). The URL itself is not logged.
pub fn checked_push_url(url: String) -> Option<String> {
    match reqwest::Url::parse(&url) {
        Ok(u) if u.scheme() == "https" && u.host().is_some() => Some(url),
        _ => {
            warn!("ignoring push endpoint from the phone: not an https URL");
            None
        }
    }
}

/// Variant name of a response, for logs and errors that must not carry the
/// payload.
pub fn response_kind(resp: &Response) -> &'static str {
    match resp {
        Response::Paired { .. } => "Paired",
        Response::Keys(_) => "Keys",
        Response::Signature(_) => "Signature",
        Response::SharedSecret(_) => "SharedSecret",
        Response::Denied => "Denied",
        Response::UnknownKey => "UnknownKey",
        Response::Error(_) => "Error",
        Response::PushEndpoint(_) => "PushEndpoint",
        Response::FileKey(_) => "FileKey",
        Response::Undecryptable => "Undecryptable",
    }
}

async fn roundtrip(conn: &Connection, frame: &[u8], timeout: Duration) -> Result<Response> {
    tokio::time::timeout(timeout, async {
        let (mut send, mut recv) = conn.open_bi().await.context("opening stream")?;
        send.write_all(frame).await.context("sending request")?;
        send.finish().context("finishing stream")?;
        let mut len = [0u8; 4];
        recv.read_exact(&mut len).await.context("reading response length")?;
        let len = proto::check_len(u32::from_be_bytes(len))?;
        let mut body = vec![0u8; len];
        recv.read_exact(&mut body).await.context("reading response body")?;
        let resp: Response = proto::decode(&body)?;
        // Never log payloads: they carry signatures, shared secrets, push URLs.
        debug!(response = response_kind(&resp), len, "phone response");
        Ok(resp)
    })
    .await
    .map_err(|_| anyhow!("timed out waiting for phone"))?
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::NamedGroup;

    async fn local_endpoint() -> Endpoint {
        Endpoint::builder(presets::Minimal)
            .alpns(vec![proto::ALPN.to_vec()])
            .bind()
            .await
            .unwrap()
    }

    fn kx_group(conn: &Connection) -> Option<NamedGroup> {
        conn.handshake_data()?
            .downcast::<noq::crypto::rustls::HandshakeData>()
            .ok()?
            .negotiated_key_exchange_group
    }

    /// What `post_wake` sends to `path` for `req`, in lower case.
    async fn wake_request(path: &str, req: &Request) -> String {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}{path}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut req = Vec::new();
            loop {
                let mut chunk = [0u8; 4096];
                let n = sock.read(&mut chunk).await.unwrap();
                assert!(n > 0, "connection closed early");
                req.extend_from_slice(&chunk[..n]);
                let text = String::from_utf8(req.clone()).unwrap().to_ascii_lowercase();
                let Some((head, body)) = text.split_once("\r\n\r\n") else { continue };
                let length = format!("content-length: {}", body.len());
                if head.lines().any(|l| l == length) {
                    sock.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n").await.unwrap();
                    return text;
                }
            }
        });
        Push::new(None).unwrap().post_wake(&url, req).await.unwrap();
        server.await.unwrap()
    }

    #[tokio::test]
    async fn only_tap_endpoints_get_a_notification() {
        let ecdh = Request::Ecdh { key_id: "k".into(), peer_public_key: Vec::new(), description: None };
        let tap = wake_request("/topic#tap", &ecdh).await;
        assert!(tap.starts_with("post /topic http/1.1\r\n"), "{tap}");
        assert!(tap.contains("\r\nx-click: phonetpm://wake\r\n"), "{tap}");
        assert!(tap.ends_with("\r\n\r\ntap to approve a phonetpm request"), "{tap}");
        // Nothing to approve in this one.
        let keys = wake_request("/topic#tap", &Request::ListKeys).await;
        assert!(keys.ends_with("\r\n\r\na host is asking for the phone's public keys. tap to open phonetpm"), "{keys}");
        let plain = wake_request("/up123?up=1", &ecdh).await;
        assert!(!plain.contains("\r\nx-"), "{plain}");
        assert!(plain.ends_with("\r\n\r\nwake"), "{plain}");
    }

    #[tokio::test]
    async fn wake_errors_omit_the_push_url() {
        let push = Push::new(None).unwrap();
        // Nothing listens on port 1.
        let err = push.post_wake("http://127.0.0.1:1/secret-topic", &Request::ListKeys).await.unwrap_err();
        assert!(!format!("{err:#}").contains("secret-topic"), "{err:#}");
    }

    #[tokio::test]
    async fn link_negotiates_x25519mlkem768() {
        let (server, client) = (local_endpoint().await, local_endpoint().await);
        let accept = tokio::spawn({
            let server = server.clone();
            async move { server.accept().await.unwrap().await.unwrap() }
        });
        let conn = client.connect(server.addr(), proto::ALPN).await.unwrap();
        let incoming = accept.await.unwrap();
        assert_eq!(kx_group(&conn), Some(NamedGroup::X25519MLKEM768));
        assert_eq!(kx_group(&incoming), Some(NamedGroup::X25519MLKEM768));
    }

    /// Needs sockets, which the macOS build sandbox forbids.
    mod with_phone {
        use super::*;
        use crate::testphone::TestPhone;
        use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

        fn requests() -> [Request; 2] {
            [
                Request::Sign { key_id: "k".into(), data: vec![1], description: Some("login".into()) },
                Request::Ecdh { key_id: "k".into(), peer_public_key: vec![1], description: None },
            ]
        }

        /// `phone` with a push endpoint, and the number of pushes to it.
        async fn with_counted_pushes(mut phone: Phone) -> (Phone, Arc<AtomicUsize>) {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("http://{}/topic#tap", listener.local_addr().unwrap());
            let count = Arc::new(AtomicUsize::new(0));
            tokio::spawn({
                let count = count.clone();
                async move {
                    while let Ok((mut sock, _)) = listener.accept().await {
                        count.fetch_add(1, SeqCst);
                        use tokio::io::{AsyncReadExt, AsyncWriteExt};
                        let _ = sock.read(&mut [0u8; 4096]).await;
                        let _ = sock.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n").await;
                    }
                }
            });
            let push = Push::new(None).unwrap();
            // Not through `checked_push_url`, which wants https.
            *push.endpoint.lock().unwrap() = Some(url);
            phone.push = Some(Arc::new(push));
            (phone, count)
        }

        #[tokio::test]
        async fn request_is_sent_again_if_the_connection_dies() {
            for req in requests() {
                let (mut user, phone) = TestPhone::start().await;
                let (phone, pushes) = with_counted_pushes(phone).await;
                let answer = async {
                    for _ in 0..3 {
                        let asked = user.next().await;
                        assert_eq!(asked.request, req);
                        asked.conn.close(0u32.into(), b"");
                    }
                    let asked = user.next().await;
                    assert_eq!(asked.request, req);
                    asked.answer(&Response::Signature(vec![7])).await;
                };
                let (resp, ()) = tokio::join!(phone.request(&req), answer);
                assert_eq!(resp.unwrap(), Response::Signature(vec![7]));
                assert_eq!(pushes.load(SeqCst), 1, "pushes for one request");
            }
        }

        #[tokio::test]
        async fn answers_are_final() {
            for resp in [Response::Denied, Response::UnknownKey, Response::Error("no".into())] {
                for req in requests() {
                    let (mut user, phone) = TestPhone::start().await;
                    let (phone, _) = with_counted_pushes(phone).await;
                    let answer = async {
                        let asked = user.next().await;
                        let conn = asked.conn.clone();
                        asked.answer(&resp).await;
                        conn.close(0u32.into(), b"");
                    };
                    let (got, ()) = tokio::join!(phone.request(&req), answer);
                    assert_eq!(got.unwrap(), resp);
                    user.expect_quiet().await;
                }
            }
        }

        /// The phone closes connections from hosts it does not know.
        #[tokio::test]
        async fn unpaired_host_does_not_ask_again() {
            let (mut user, phone) = TestPhone::start().await;
            let (phone, _) = with_counted_pushes(phone).await;
            let refuse = async { user.next().await.conn.close(proto::CLOSE_NOT_ACCEPTED.into(), b"not paired") };
            let [req, _] = requests();
            let (resp, ()) = tokio::join!(phone.request(&req), refuse);
            resp.unwrap_err();
            user.expect_quiet().await;
        }
    }
}
