//! Requests waiting for the user. Hosts send a request again if the connection
//! dies before the answer, so a request is not tied to the stream it came on:
//! the same one from the same host on a new connection takes over the first,
//! which the user may still be looking at, instead of becoming a second one.
//!
//! The answer goes to the latest stream only, once, and to nobody if that
//! stream is gone by then. So no approval is ever used for a later request.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use iroh::EndpointId;
use parking_lot::Mutex;
use phonetpm_proto as proto;
use tokio::sync::{mpsc, oneshot, Semaphore};

use crate::{Handler, RequestEvent, Response};

/// Concurrent handler calls, each occupying a blocking-pool thread.
const MAX_HANDLER_CALLS: usize = 8;
/// How often to offer the handler an event for a request it does not know yet.
const EVENT_RETRY: Duration = Duration::from_millis(50);
/// How long `Calls::stop` waits for the handler calls to return.
const STOP_TIMEOUT: Duration = Duration::from_secs(2);
/// How long a request can be taken over after its connection was lost. Hosts
/// take about 10 s to notice a dead one, then dial again every 5 to 10 s.
pub(crate) const RESUME_TIMEOUT: Duration = Duration::from_secs(30);

/// Never repeats within the process, not even across nodes.
pub(crate) fn next_id() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// Whether the user has to approve `req`. Everything else is answered at once.
pub(crate) fn needs_user(req: &proto::Request) -> bool {
    !matches!(req, proto::Request::ListKeys | proto::Request::PushEndpoint)
}

type Error = Box<dyn std::error::Error + Send + Sync>;

/// A request the handler is working on.
struct Call {
    id: u64,
    peer: EndpointId,
    request: proto::Request,
    /// The connection and the stream the request last came on.
    conn: u64,
    stream: u64,
    /// `None` once that stream was lost.
    answer: Option<oneshot::Sender<Response>>,
    events: mpsc::UnboundedSender<RequestEvent>,
    /// How often it was taken over without the handler knowing yet.
    unseen: u32,
}

/// A stream waiting for the answer to a call.
pub(crate) struct Ticket {
    stream: u64,
    /// Fails if the request ends without an answer, or came again elsewhere.
    pub(crate) answer: oneshot::Receiver<Response>,
}

/// How a stream ended before the answer.
pub(crate) enum Left {
    /// The host no longer wants the answer.
    Cancelled,
    /// The connection is gone; the host may ask again on a new one.
    Lost,
}

pub(crate) struct Calls {
    handler: Arc<dyn Handler>,
    permits: Semaphore,
    resume_timeout: Duration,
    /// Calls that can still be answered or taken over.
    open: Mutex<Vec<Call>>,
}

impl Calls {
    pub(crate) fn new(handler: Arc<dyn Handler>, resume_timeout: Duration) -> Arc<Self> {
        let permits = Semaphore::new(MAX_HANDLER_CALLS);
        Arc::new(Calls { handler, permits, resume_timeout, open: Mutex::default() })
    }

    pub(crate) fn handler(&self) -> &Arc<dyn Handler> {
        &self.handler
    }

    /// Answers a request the user does not get to see.
    pub(crate) async fn answer_now(&self, peer: EndpointId, request: proto::Request) -> Result<Response, Error> {
        let _permit = self.permits.acquire().await?;
        let handler = self.handler.clone();
        Ok(tokio::task::spawn_blocking(move || handler.handle(next_id(), peer.to_string(), request.into())).await?)
    }

    /// Hands the request to the handler, or takes over the open call it was
    /// sent for before.
    pub(crate) fn submit(self: &Arc<Self>, peer: EndpointId, conn: u64, request: proto::Request) -> Ticket {
        let (tx, answer) = oneshot::channel();
        let stream = next_id();
        let mut open = self.open.lock();
        // The same request twice on one connection is two requests: hosts only
        // send one again after losing the connection. They never do so for a
        // pairing.
        let resent = open.iter_mut().find(|c| {
            c.peer == peer && c.conn != conn && c.request == request && !matches!(request, proto::Request::Pair { .. })
        });
        match resent {
            Some(c) => {
                (c.conn, c.stream, c.answer) = (conn, stream, Some(tx));
                c.unseen += 1;
                let _ = c.events.send(RequestEvent::Resumed);
            }
            None => {
                let id = next_id();
                let (events, changes) = mpsc::unbounded_channel();
                open.push(Call { id, peer, request: request.clone(), conn, stream, answer: Some(tx), events, unseen: 0 });
                tokio::spawn(self.clone().run(id, peer, request, changes));
            }
        }
        Ticket { stream, answer }
    }

    async fn run(
        self: Arc<Self>,
        mut id: u64,
        peer: EndpointId,
        request: proto::Request,
        mut changes: mpsc::UnboundedReceiver<RequestEvent>,
    ) {
        // Held until the blocking handler call returns.
        let Ok(_permit) = self.permits.acquire().await else {
            self.open.lock().retain(|c| c.id != id);
            return;
        };
        loop {
            if !self.open.lock().iter().any(|c| c.id == id) {
                // Over before its turn came.
                return;
            }
            let (handler, request) = (self.handler.clone(), request.clone());
            let call = tokio::task::spawn_blocking(move || handler.handle(id, peer.to_string(), request.into()));
            let report = async {
                while let Some(event) = changes.recv().await {
                    self.report(id, event).await;
                }
                std::future::pending().await
            };
            let answer = tokio::select! {
                answer = call => answer,
                never = report => never,
            };
            let mut open = self.open.lock();
            let Some(at) = open.iter().position(|c| c.id == id) else { return };
            // Approved before the handler knew that the host had asked again.
            // That may be for another command, so the user is asked again too.
            if open[at].unseen > 0 && !matches!(answer, Ok(Response::Denied)) {
                id = next_id();
                (open[at].id, open[at].unseen) = (id, 0);
                // The new call starts from how things are now.
                while changes.try_recv().is_ok() {}
                if open[at].answer.is_none() {
                    let _ = open[at].events.send(RequestEvent::Disconnected);
                }
                continue;
            }
            let stream = open.swap_remove(at).answer;
            if let (Ok(answer), Some(stream)) = (answer, stream) {
                // Nobody to tell if the stream ended just now.
                let _ = stream.send(answer);
            }
            return;
        }
    }

    async fn report(&self, id: u64, event: RequestEvent) {
        loop {
            let handler = self.handler.clone();
            let known = tokio::task::spawn_blocking(move || handler.request_changed(id, event)).await;
            if known.unwrap_or(true) {
                if event == RequestEvent::Resumed {
                    if let Some(call) = self.open.lock().iter_mut().find(|c| c.id == id) {
                        call.unseen -= 1;
                    }
                }
                return;
            }
            tokio::time::sleep(EVENT_RETRY).await;
        }
    }

    /// The stream of `ticket` ended before the answer. Does nothing if the
    /// request came again on another one.
    pub(crate) fn leave(self: &Arc<Self>, ticket: &Ticket, left: Left) {
        let stream = ticket.stream;
        let mut open = self.open.lock();
        let Some(at) = open.iter().position(|c| c.stream == stream) else { return };
        match left {
            Left::Cancelled => end(open.swap_remove(at), RequestEvent::Cancelled),
            Left::Lost if matches!(open[at].request, proto::Request::Pair { .. }) => {
                end(open.swap_remove(at), RequestEvent::HostLost)
            }
            Left::Lost => {
                open[at].answer = None;
                let _ = open[at].events.send(RequestEvent::Disconnected);
                let calls = self.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(calls.resume_timeout).await;
                    let mut open = calls.open.lock();
                    if let Some(at) = open.iter().position(|c| c.stream == stream) {
                        end(open.swap_remove(at), RequestEvent::HostLost);
                    }
                });
            }
        }
    }

    /// Ends every request without an answer, refuses new ones and waits for
    /// the handler to return from those it is working on.
    pub(crate) async fn stop(&self) {
        let all_returned = async {
            loop {
                for call in std::mem::take(&mut *self.open.lock()) {
                    end(call, RequestEvent::Stopped);
                }
                // Again if a request slipped in just before.
                let all = self.permits.acquire_many(MAX_HANDLER_CALLS as u32);
                if let Ok(all) = tokio::time::timeout(EVENT_RETRY, all).await {
                    return all;
                }
            }
        };
        // Held until the semaphore is closed, so that nothing starts in between.
        let all = tokio::time::timeout(STOP_TIMEOUT, all_returned).await;
        if all.is_err() {
            tracing::warn!("requests still running after the node stopped");
        }
        self.permits.close();
    }
}

/// Tells the handler that `call` is over. Its stream, if any, ends without an
/// answer.
fn end(call: Call, event: RequestEvent) {
    let _ = call.events.send(event);
}
