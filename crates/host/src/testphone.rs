//! A phone for tests: a local endpoint that hands the requests needing the user
//! to the test. It never reports a push endpoint, as the host would save that in
//! the user's config.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use iroh::address_lookup::memory::MemoryLookup;
use iroh::endpoint::{presets, Connection, SendStream};
use iroh::Endpoint;
use tokio::sync::mpsc;

use crate::proto::{self, KeyInfo, Request, Response};
use crate::transport::Phone;

pub struct TestPhone {
    asked: mpsc::UnboundedReceiver<Asked>,
    /// What it answers to `ListKeys`.
    pub keys: Arc<Mutex<Vec<KeyInfo>>>,
}

/// A request waiting for the user.
pub struct Asked {
    pub request: Request,
    pub conn: Connection,
    send: SendStream,
}

impl TestPhone {
    /// The phone, and the host's side of it.
    pub async fn start() -> (Self, Phone) {
        let ep = Endpoint::builder(presets::Minimal).alpns(vec![proto::ALPN.to_vec()]).bind().await.unwrap();
        let lookup = MemoryLookup::from_endpoint_info([ep.addr()]);
        let host = Endpoint::builder(presets::Minimal).address_lookup(lookup).bind().await.unwrap();
        let phone = Phone::new(host, ep.id());
        let (tx, asked) = mpsc::unbounded_channel();
        let keys = Arc::new(Mutex::new(Vec::new()));
        let listed = keys.clone();
        tokio::spawn(async move {
            while let Some(incoming) = ep.accept().await {
                let (tx, listed) = (tx.clone(), listed.clone());
                tokio::spawn(async move {
                    let conn = incoming.await.unwrap();
                    while let Ok((send, mut recv)) = conn.accept_bi().await {
                        let Ok(frame) = recv.read_to_end(proto::MAX_FRAME).await else { continue };
                        let request = proto::decode(&frame[4..]).unwrap();
                        let asked = Asked { request, conn: conn.clone(), send };
                        match asked.request {
                            Request::PushEndpoint => {}
                            Request::ListKeys => {
                                let keys = Response::Keys(listed.lock().unwrap().clone());
                                asked.answer(&keys).await;
                            }
                            _ => drop(tx.send(asked)),
                        }
                    }
                });
            }
        });
        (TestPhone { asked, keys }, phone)
    }

    pub async fn next(&mut self) -> Asked {
        tokio::time::timeout(Duration::from_secs(10), self.asked.recv()).await.expect("no request came").unwrap()
    }

    /// Checks that nothing else is asked for a while.
    pub async fn expect_quiet(&mut self) {
        let more = tokio::time::timeout(Duration::from_millis(1500), self.asked.recv()).await;
        assert!(more.is_err(), "asked again");
    }
}

impl Asked {
    /// Waits for the host to take the request back.
    pub async fn given_up(&mut self) {
        let stopped = tokio::time::timeout(Duration::from_secs(5), self.send.stopped()).await;
        assert!(matches!(stopped, Ok(Ok(Some(_)))), "the request is still up: {stopped:?}");
    }

    pub async fn answer(mut self, resp: &Response) {
        self.send.write_all(&proto::encode(resp).unwrap()).await.unwrap();
        self.send.finish().unwrap();
        let _ = self.send.stopped().await;
    }
}
