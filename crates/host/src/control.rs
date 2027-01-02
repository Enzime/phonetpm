//! Local control socket: wire-protocol frames over a unix socket. Clients may
//! send several requests sequentially on one connection; the daemon forwards
//! each to the phone and answers with one response frame. Only `ListKeys`,
//! `Ecdh` and `Unwrap` (the age plugin's needs) are forwarded; anything else
//! could be used by local processes to get uninformed approvals (signatures,
//! pairing).

use std::future::Future;
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tracing::{debug, info, warn};

use crate::config;
use crate::proto::{self, Request, Response};
use crate::transport::Phone;

/// Reads one frame body; `Ok(None)` on clean EOF before any byte.
pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> Result<Option<Vec<u8>>> {
    let mut len = [0u8; 4];
    match r.read_exact(&mut len).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e.into()),
    }
    let len = proto::check_len(u32::from_be_bytes(len))?;
    let mut body = vec![0u8; len];
    r.read_exact(&mut body).await?;
    Ok(Some(body))
}

pub async fn write_frame<W: AsyncWrite + Unpin, T: serde::Serialize>(w: &mut W, msg: &T) -> Result<()> {
    w.write_all(&proto::encode(msg)?).await?;
    Ok(())
}

/// Runs `work` for the client behind `r`, or drops it if the client hangs up
/// first: its request must not stay on the phone for the user to approve.
/// `None` then. Clients keep their side open until they have the answer. What
/// they send early stays in the buffer, but hides that they hang up later.
pub async fn while_connected<R: AsyncBufRead + Unpin, T>(r: &mut R, work: impl Future<Output = T>) -> Option<T> {
    let hung_up = async {
        if let Ok([_, ..]) = r.fill_buf().await {
            std::future::pending::<()>().await;
        }
    };
    tokio::select! {
        done = work => Some(done),
        () = hung_up => {
            info!("client hung up, dropping its request");
            None
        }
    }
}

pub async fn serve(listener: UnixListener, phone: Arc<Phone>) {
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(s) => s,
            Err(e) => {
                warn!("control accept failed: {e}");
                continue;
            }
        };
        let phone = phone.clone();
        tokio::spawn(async move {
            if let Err(e) = handle(stream, phone).await {
                debug!("control client error: {e:#}");
            }
        });
    }
}

async fn handle(stream: tokio::net::UnixStream, phone: Arc<Phone>) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut read = BufReader::new(read);
    while let Some(body) = read_frame(&mut read).await? {
        let req: Request = proto::decode(&body)?;
        let resp = match req {
            Request::ListKeys | Request::Ecdh { .. } | Request::Unwrap { .. } => {
                match while_connected(&mut read, phone.request(&req)).await {
                    Some(Ok(resp)) => resp,
                    Some(Err(e)) => {
                        warn!("forwarding control request failed: {e:#}");
                        Response::Error(format!("{e:#}"))
                    }
                    None => return Ok(()),
                }
            }
            _ => Response::Error("not allowed over the control socket".into()),
        };
        write_frame(&mut write, &resp).await?;
    }
    Ok(())
}

/// Blocking client for the control socket.
pub struct Client {
    stream: UnixStream,
}

impl Client {
    pub fn connect() -> Result<Self> {
        let path = config::control_sock_path()?;
        let stream = UnixStream::connect(&path).map_err(|e| match e.kind() {
            io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused => {
                anyhow!("phonetpm daemon not running (no socket at {})", path.display())
            }
            _ => anyhow!("connecting to {}: {e}", path.display()),
        })?;
        Ok(Self { stream })
    }

    pub fn request(&mut self, req: &Request) -> Result<Response> {
        self.stream.write_all(&proto::encode(req)?).context("writing to daemon")?;
        let mut len = [0u8; 4];
        self.stream.read_exact(&mut len).context("daemon closed the connection")?;
        let len = proto::check_len(u32::from_be_bytes(len))?;
        let mut body = vec![0u8; len];
        self.stream.read_exact(&mut body).context("reading daemon response")?;
        Ok(proto::decode(&body)?)
    }
}

/// Needs sockets, which the macOS build sandbox forbids.
#[cfg(test)]
mod with_phone {
    use super::*;
    use crate::testphone::TestPhone;

    fn ecdh(key_id: &str) -> Request {
        Request::Ecdh { key_id: key_id.into(), peer_public_key: vec![1], description: None }
    }

    #[tokio::test]
    async fn interrupted_age_takes_its_request_back() {
        let (mut user, phone) = TestPhone::start().await;
        let phone = Arc::new(phone);
        let (mut client, server) = tokio::net::UnixStream::pair().unwrap();
        tokio::spawn(handle(server, phone.clone()));
        write_frame(&mut client, &ecdh("k")).await.unwrap();
        let mut asked = user.next().await;
        drop(client);
        asked.given_up().await;
    }

    #[tokio::test]
    async fn requests_sent_at_once_are_answered_in_turn() {
        let (mut user, phone) = TestPhone::start().await;
        let (mut client, server) = tokio::net::UnixStream::pair().unwrap();
        tokio::spawn(handle(server, Arc::new(phone)));
        for id in ["a", "b"] {
            write_frame(&mut client, &ecdh(id)).await.unwrap();
        }
        for (id, secret) in [("a", 1), ("b", 2)] {
            let asked = user.next().await;
            assert_eq!(asked.request, ecdh(id));
            asked.answer(&Response::SharedSecret(vec![secret])).await;
            let body = read_frame(&mut client).await.unwrap().unwrap();
            assert_eq!(proto::decode::<Response>(&body).unwrap(), Response::SharedSecret(vec![secret]));
        }
    }
}
