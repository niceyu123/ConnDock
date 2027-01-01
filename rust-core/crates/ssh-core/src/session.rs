use russh::keys::PublicKeyOrCertificate;
use russh::{ChannelMsg, client, keys};
use std::net::Shutdown;
use std::pin::Pin;
use std::sync::{
    Arc, Mutex, MutexGuard, OnceLock, Weak,
    atomic::{AtomicBool, Ordering},
};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::{Notify, Semaphore, mpsc, oneshot, watch};
use zeroize::Zeroizing;

const OUTPUT_CAPACITY: usize = 64;
const INPUT_CAPACITY: usize = 64;
pub const MAX_INPUT_BYTES: usize = 16 * 1024;
const MAX_OUTPUT_BYTES: usize = 32 * 1024;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorCode {
    InvalidConfiguration,
    ConnectionFailed,
    Timeout,
    HostKeyRejected,
    HostKeyChanged,
    UnsupportedHostKey,
    AuthenticationFailed,
    AgentUnavailable,
    AgentAccessDenied,
    InvalidPrivateKey,
    UnsupportedPrivateKey,
    PtyFailed,
    ConnectionLost,
    NotConnected,
    InputBackpressure,
    Internal,
}

impl std::fmt::Display for ErrorCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for ErrorCode {}
impl From<russh::Error> for ErrorCode {
    fn from(_: russh::Error) -> Self {
        Self::ConnectionLost
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionState {
    Connecting,
    VerifyingHostKey,
    Authenticating,
    Connected,
    Disconnecting,
    Disconnected,
    Failed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EndReason {
    User,
    Remote,
    Failure,
}

#[derive(Clone, PartialEq, Eq)]
pub enum SessionEvent {
    State(ConnectionState),
    HostKey {
        algorithm: String,
        fingerprint: String,
    },
    Output(Vec<u8>),
    AuthenticationChallenge {
        id: u64,
        name: String,
        instructions: String,
        prompts: Vec<AuthenticationPrompt>,
    },
    Ended {
        reason: EndReason,
        error: Option<ErrorCode>,
        exit_status: Option<u32>,
    },
}

impl std::fmt::Debug for SessionEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::State(state) => f.debug_tuple("State").field(state).finish(),
            Self::HostKey { .. } => f.write_str("HostKey(..)"),
            Self::Output(bytes) => write!(f, "Output({} bytes)", bytes.len()),
            Self::AuthenticationChallenge { id, prompts, .. } => f
                .debug_struct("AuthenticationChallenge")
                .field("id", id)
                .field("prompt_count", &prompts.len())
                .finish(),
            Self::Ended {
                reason,
                error,
                exit_status,
            } => f
                .debug_struct("Ended")
                .field("reason", reason)
                .field("error", error)
                .field("exit_status", exit_status)
                .finish(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AuthenticationPrompt {
    pub prompt: String,
    pub echo: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SessionMode {
    Terminal,
    Transport,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TerminalSize {
    pub columns: u32,
    pub rows: u32,
}
impl TerminalSize {
    pub fn new(columns: u32, rows: u32) -> Result<Self, ErrorCode> {
        if !(1..=1000).contains(&columns) || !(1..=1000).contains(&rows) {
            return Err(ErrorCode::InvalidConfiguration);
        }
        Ok(Self { columns, rows })
    }
}

#[derive(Clone, Debug)]
pub struct ConnectionOptions {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub trusted_fingerprint: Option<String>,
    pub size: TerminalSize,
    pub timeout: Duration,
    pub trust_timeout: Duration,
    pub keepalive: Option<Duration>,
    pub mode: SessionMode,
    pub allow_interactive: bool,
}
impl ConnectionOptions {
    pub fn new(host: String, port: u16, username: String) -> Self {
        Self {
            host,
            port,
            username,
            trusted_fingerprint: None,
            size: TerminalSize {
                columns: 80,
                rows: 24,
            },
            timeout: Duration::from_secs(20),
            trust_timeout: Duration::from_secs(120),
            keepalive: Some(Duration::from_secs(15)),
            mode: SessionMode::Terminal,
            allow_interactive: false,
        }
    }
    pub fn validate(&self) -> Result<(), ErrorCode> {
        if self.host.is_empty()
            || self.host.len() > 253
            || self
                .host
                .chars()
                .any(|c| c.is_whitespace() || c.is_control() || c == '/' || c == '@')
            || self.port == 0
            || self.username.is_empty()
            || self.username.len() > 256
            || self.username.chars().any(char::is_control)
            || self.timeout.is_zero()
            || self.timeout > Duration::from_secs(120)
            || self.trust_timeout.is_zero()
            || self.trust_timeout > Duration::from_secs(300)
        {
            return Err(ErrorCode::InvalidConfiguration);
        }
        TerminalSize::new(self.size.columns, self.size.rows)?;
        if let Some(fp) = &self.trusted_fingerprint {
            HostKeyPolicy::validate_fingerprint(fp)?;
        }
        Ok(())
    }
}

pub struct HostKeyPolicy;
impl HostKeyPolicy {
    fn validate_fingerprint(fp: &str) -> Result<(), ErrorCode> {
        let hash = fp
            .strip_prefix("SHA256:")
            .ok_or(ErrorCode::InvalidConfiguration)?;
        if hash.len() != 43
            || !hash
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'+' || c == b'/')
        {
            return Err(ErrorCode::InvalidConfiguration);
        }
        Ok(())
    }
    /// false means an explicit user decision is still required, never accept-all.
    pub fn evaluate(trusted: Option<&str>, received: &str) -> Result<bool, ErrorCode> {
        Self::validate_fingerprint(received)?;
        match trusted {
            Some(fp) => {
                Self::validate_fingerprint(fp)?;
                if fp == received {
                    Ok(true)
                } else {
                    Err(ErrorCode::HostKeyChanged)
                }
            }
            None => Ok(false),
        }
    }
}

// Deliberately no Debug or Clone: credentials must never enter diagnostics.
pub enum Authentication {
    Password(Zeroizing<String>),
    Ed25519 {
        private_key: Zeroizing<String>,
        passphrase: Option<Zeroizing<String>>,
    },
    KeyboardInteractive,
    Agent {
        socket_path: String,
        fingerprint: String,
    },
}

struct InputGate(watch::Sender<(u64, bool)>);
impl Default for InputGate {
    fn default() -> Self {
        Self(watch::channel((0, false)).0)
    }
}
impl InputGate {
    fn epoch(&self) -> Option<u64> {
        let state = self.0.borrow();
        if state.1 { None } else { Some(state.0) }
    }
    fn set_suspended(&self, suspended: bool) {
        self.0.send_modify(|state| {
            state.0 = state.0.wrapping_add(1);
            state.1 = suspended;
        });
    }
    fn accepts(&self, epoch: u64) -> bool {
        self.epoch() == Some(epoch)
    }
    async fn run_if_current<F: std::future::Future>(
        &self,
        epoch: u64,
        sending: F,
    ) -> Option<F::Output> {
        let mut changes = self.0.subscribe();
        tokio::select! {
            biased;
            _ = changes.wait_for(|state| state.1 || state.0 != epoch) => None,
            result = sending => Some(result),
        }
    }
}
struct InputPacket {
    bytes: Vec<u8>,
    epoch: u64,
}

#[derive(Clone)]
struct EventSender {
    tx: mpsc::Sender<SessionEvent>,
    notify: Arc<Notify>,
}

impl EventSender {
    async fn send(&self, event: SessionEvent) -> Result<(), mpsc::error::SendError<SessionEvent>> {
        self.tx.send(event).await?;
        self.notify.notify_one();
        Ok(())
    }
}

impl Drop for EventSender {
    fn drop(&mut self) {
        self.notify.notify_waiters();
    }
}

// A live PTY worker owns the transport. Neither a closed tab, the russh
// handler nor a retained service object can keep its TCP socket alive.
struct Transport {
    handle: Arc<client::Handle<Handler>>,
    socket: Option<std::net::TcpStream>,
    options: ConnectionOptions,
    shareable: Option<std::mem::Discriminant<Authentication>>,
    terminals: Arc<Semaphore>,
    browser: crate::sftp::BrowserCache,
}

impl Drop for Transport {
    fn drop(&mut self) {
        if let Some(socket) = self.socket.take() {
            let _ = socket.shutdown(Shutdown::Both);
        }
    }
}

enum Route {
    Direct,
    Jump(Arc<SshSession>),
    Reuse(Arc<Transport>),
}

impl ConnectionOptions {
    fn matches_transport(&self, other: &Self) -> bool {
        self.mode == SessionMode::Terminal
            && other.mode == self.mode
            && self.trusted_fingerprint.is_some()
            && self.trusted_fingerprint == other.trusted_fingerprint
            && self.host == other.host
            && self.port == other.port
            && self.username == other.username
            && self.keepalive == other.keepalive
            && self.allow_interactive == other.allow_interactive
    }
}

struct Control {
    auth_elapsed: OnceLock<Duration>,
    cancelled: watch::Sender<bool>,
    trust_waiting: watch::Sender<bool>,
    decision: watch::Sender<Option<bool>>,
    pending_fingerprint: Mutex<Option<String>>,
    socket: Mutex<Option<std::net::TcpStream>>,
    connected: AtomicBool,
    finished: AtomicBool,
    final_event: Mutex<Option<SessionEvent>>,
    event_notify: Arc<Notify>,
    client: Mutex<Option<Weak<Transport>>>,
    auxiliary_slots: Arc<Semaphore>,
    input_gate: Arc<InputGate>,
    terminal: bool,
    auth_reply: Mutex<Option<PendingAuthentication>>,
}
struct PendingAuthentication {
    id: u64,
    count: usize,
    reply: oneshot::Sender<Zeroizing<Vec<String>>>,
}
impl Control {
    fn close_socket(&self) {
        self.cancelled.send_replace(true);
        if let Some(socket) = lock(&self.socket).take() {
            let _ = socket.shutdown(Shutdown::Both);
        }
    }
    fn cancel(&self) {
        self.close_socket();
        lock(&self.auth_reply).take();
    }
}

// Count original packets, not merged events, so tiny writes cannot monopolize a poll.
fn drain_events(receiver: &mut mpsc::Receiver<SessionEvent>) -> Vec<SessionEvent> {
    let mut events = Vec::new();
    let mut bytes = 0;
    for _ in 0..64 {
        let Ok(event) = receiver.try_recv() else {
            break;
        };
        if let SessionEvent::Output(data) = event {
            bytes += data.len();
            if let Some(SessionEvent::Output(previous)) = events.last_mut() {
                previous.extend_from_slice(&data);
            } else {
                events.push(SessionEvent::Output(data));
            }
            if bytes >= 64 * 1024 {
                break;
            }
        } else {
            events.push(event);
        }
    }
    events
}

/// Owned by the Apple session. The worker owns Control, not this object, so Drop
/// cancels even when nobody is polling; it cannot create a self-retaining task.
pub struct SshSession {
    control: Arc<Control>,
    events: Mutex<mpsc::Receiver<SessionEvent>>,
    input: mpsc::Sender<InputPacket>,
    size: watch::Sender<TerminalSize>,
}
impl Drop for SshSession {
    fn drop(&mut self) {
        self.control.cancel();
    }
}

pub(crate) fn runtime() -> Result<&'static tokio::runtime::Runtime, ErrorCode> {
    static RUNTIME: OnceLock<Result<tokio::runtime::Runtime, ErrorCode>> = OnceLock::new();
    RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(4)
                .enable_all()
                .thread_name("conndock-io")
                .build()
                .map_err(|_| ErrorCode::Internal)
        })
        .as_ref()
        .map_err(|e| *e)
}

impl SshSession {
    pub fn start(options: ConnectionOptions, auth: Authentication) -> Result<Self, ErrorCode> {
        Self::start_routed(options, auth, Route::Direct)
    }
    pub fn start_via(
        options: ConnectionOptions,
        auth: Authentication,
        jump: Arc<SshSession>,
    ) -> Result<Self, ErrorCode> {
        jump.remote_context().map_err(|_| ErrorCode::NotConnected)?;
        Self::start_routed(options, auth, Route::Jump(jump))
    }
    fn live_transport(&self) -> Option<Arc<Transport>> {
        let transport = lock(&self.control.client).as_ref()?.upgrade()?;
        (self.control.connected.load(Ordering::Acquire)
            && !*self.control.cancelled.borrow()
            && !transport.handle.is_closed())
        .then_some(transport)
    }

    pub(crate) fn browser_cache(&self) -> Result<crate::sftp::BrowserCache, crate::RemoteError> {
        self.live_transport()
            .map(|t| t.browser.clone())
            .ok_or(crate::RemoteError::NotConnected)
    }

    pub fn start_reusing(
        &self,
        options: ConnectionOptions,
        auth: Authentication,
    ) -> Result<Self, ErrorCode> {
        let route = self
            .live_transport()
            .filter(|t| {
                t.shareable == Some(std::mem::discriminant(&auth))
                    && options.matches_transport(&t.options)
            })
            .map_or(Route::Direct, Route::Reuse);
        Self::start_routed(options, auth, route)
    }

    fn start_routed(
        options: ConnectionOptions,
        auth: Authentication,
        route: Route,
    ) -> Result<Self, ErrorCode> {
        options.validate()?;
        if let Authentication::Agent {
            socket_path,
            fingerprint,
        } = &auth
        {
            if !cfg!(target_os = "macos")
                || !socket_path.starts_with('/')
                || socket_path.len() > 1024
                || socket_path.split('/').any(|part| part == "..")
                || socket_path.chars().any(|c| {
                    c.is_control()
                        || matches!(c,
                    '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' |
                    '\u{2060}'..='\u{206f}' | '\u{feff}')
                })
            {
                return Err(ErrorCode::InvalidConfiguration);
            }
            HostKeyPolicy::validate_fingerprint(fingerprint)?;
        }
        let runtime = runtime()?;
        let (events_tx, events_rx) = mpsc::channel(OUTPUT_CAPACITY);
        let (input_tx, input_rx) = mpsc::channel(INPUT_CAPACITY);
        let (size_tx, size_rx) = watch::channel(options.size);
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let (trust_waiting, _) = watch::channel(false);
        let (decision, _) = watch::channel(None);
        let event_notify = Arc::new(Notify::new());
        let events_sender = EventSender {
            tx: events_tx,
            notify: event_notify.clone(),
        };
        let control = Arc::new(Control {
            auth_elapsed: OnceLock::new(),
            cancelled: cancel_tx,
            trust_waiting,
            decision,
            pending_fingerprint: Mutex::new(None),
            socket: Mutex::new(None),
            connected: AtomicBool::new(false),
            finished: AtomicBool::new(false),
            final_event: Mutex::new(None),
            event_notify,
            client: Mutex::new(None),
            auxiliary_slots: Arc::new(Semaphore::new(8)),
            input_gate: Arc::new(InputGate::default()),
            terminal: options.mode == SessionMode::Terminal,
            auth_reply: Mutex::new(None),
        });
        runtime.spawn(worker(
            options,
            auth,
            control.clone(),
            events_sender,
            input_rx,
            size_rx,
            cancel_rx,
            route,
        ));
        Ok(Self {
            control,
            events: Mutex::new(events_rx),
            input: input_tx,
            size: size_tx,
        })
    }
    /// Non-blocking; at most 64 KiB plus one SSH packet per UI frame.
    pub fn poll_events(&self) -> Vec<SessionEvent> {
        let mut receiver = lock(&self.events);
        let mut events = drain_events(&mut receiver);
        if receiver.is_empty()
            && let Some(event) = lock(&self.control.final_event).take()
        {
            events.push(event);
        }
        events
    }
    /// Event-driven wait: drains queued events immediately, or suspends on the
    /// Tokio runtime with zero CPU wakeups until an event arrives or the session ends.
    pub async fn wait_events(self: &Arc<Self>) -> Vec<SessionEvent> {
        let immediate = self.poll_events();
        if !immediate.is_empty() || self.control.finished.load(Ordering::Acquire) {
            return immediate;
        }
        let session = Arc::clone(self);
        crate::remote::on_runtime(async move {
            loop {
                let notified = session.control.event_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                let events = session.poll_events();
                if !events.is_empty() || session.control.finished.load(Ordering::Acquire) {
                    return Ok(events);
                }
                notified.await;
            }
        })
        .await
        .unwrap_or_default()
    }
    pub fn confirm_host_key(&self, fingerprint: &str, accept: bool) -> Result<(), ErrorCode> {
        let mut pending = lock(&self.control.pending_fingerprint);
        if pending.as_deref() != Some(fingerprint) {
            return Err(ErrorCode::HostKeyRejected);
        }
        pending.take();
        self.control.decision.send_replace(Some(accept));
        Ok(())
    }
    pub fn send_input(&self, bytes: Vec<u8>) -> Result<(), ErrorCode> {
        if !self.control.terminal || !self.control.connected.load(Ordering::Acquire) {
            return Err(ErrorCode::NotConnected);
        }
        if bytes.is_empty() {
            return Ok(());
        }
        if bytes.len() > MAX_INPUT_BYTES {
            return Err(ErrorCode::InputBackpressure);
        }
        let epoch = self
            .control
            .input_gate
            .epoch()
            .ok_or(ErrorCode::NotConnected)?;
        self.input
            .try_send(InputPacket { bytes, epoch })
            .map_err(|e| match e {
                mpsc::error::TrySendError::Full(_) => ErrorCode::InputBackpressure,
                mpsc::error::TrySendError::Closed(_) => ErrorCode::NotConnected,
            })
    }
    pub fn respond_authentication(&self, id: u64, responses: Vec<String>) -> Result<(), ErrorCode> {
        let responses = Zeroizing::new(responses);
        let mut pending = lock(&self.control.auth_reply);
        let current = pending.as_ref().ok_or(ErrorCode::AuthenticationFailed)?;
        if current.id != id
            || current.count != responses.len()
            || responses.iter().any(|r| r.len() > 8192)
            || self.is_finished()
        {
            return Err(ErrorCode::AuthenticationFailed);
        }
        pending
            .take()
            .unwrap()
            .reply
            .send(responses)
            .map_err(|_| ErrorCode::AuthenticationFailed)
    }
    pub fn set_input_suspended(&self, suspended: bool) {
        self.control.input_gate.set_suspended(suspended);
    }
    pub fn resize(&self, columns: u32, rows: u32) -> Result<(), ErrorCode> {
        self.size.send_replace(TerminalSize::new(columns, rows)?);
        Ok(())
    }
    pub fn disconnect(&self) {
        self.control.cancel();
    }
    /// Successful SSH authentication only, including any interactive challenge.
    /// Excludes TCP, key exchange, PTY negotiation and the remote shell.
    pub fn authentication_millis(&self) -> Option<u64> {
        self.control
            .auth_elapsed
            .get()
            .map(|d| d.as_millis() as u64)
    }
    pub fn is_finished(&self) -> bool {
        self.control.finished.load(Ordering::Acquire)
    }
    pub(crate) fn remote_context(
        &self,
    ) -> Result<crate::remote::RemoteContext, crate::RemoteError> {
        if !self.control.connected.load(Ordering::Acquire) {
            return Err(crate::RemoteError::NotConnected);
        }
        let transport = self
            .live_transport()
            .ok_or(crate::RemoteError::NotConnected)?;
        Ok(crate::remote::RemoteContext {
            handle: transport.handle.clone(),
            cancelled: self.control.cancelled.subscribe(),
            slots: self.control.auxiliary_slots.clone(),
            disconnect: self.control.cancelled.clone(),
        })
    }
}

// Only Handler owns the sender. Dropping it also wakes waiters if russh
// exits without invoking disconnected (including a failed connection task).
async fn wait_transport_end(mut disconnected: watch::Receiver<bool>) -> ErrorCode {
    let _ = disconnected.wait_for(|ended| *ended).await;
    ErrorCode::ConnectionLost
}

pub(crate) struct Handler {
    disconnected: watch::Sender<bool>,
    control: Arc<Control>,
    events: EventSender,
    trusted: Option<String>,
    timeout: Duration,
}
struct TrustWaitGuard(watch::Sender<bool>);
impl Drop for TrustWaitGuard {
    fn drop(&mut self) {
        self.0.send_replace(false);
    }
}
impl client::Handler for Handler {
    type Error = ErrorCode;
    async fn disconnected(
        &mut self,
        reason: client::DisconnectReason<Self::Error>,
    ) -> Result<(), Self::Error> {
        self.disconnected.send_replace(true);
        match reason {
            client::DisconnectReason::ReceivedDisconnect(_) => Ok(()),
            client::DisconnectReason::Error(error) => Err(error),
        }
    }

    async fn check_server_key(
        &mut self,
        received: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        // Certificate authorities are outside Phase 1; do not accidentally trust
        // an uncertified certificate by hashing only its embedded public key.
        if received.certificate().is_some() {
            return Err(ErrorCode::UnsupportedHostKey);
        }
        let key = received.public_key();
        let fingerprint = key.fingerprint(keys::HashAlg::Sha256).to_string();
        if HostKeyPolicy::evaluate(self.trusted.as_deref(), &fingerprint)? {
            return Ok(true);
        }
        let mut decision = self.control.decision.subscribe();
        self.control.trust_waiting.send_replace(true);
        let _trust_wait = TrustWaitGuard(self.control.trust_waiting.clone());
        *lock(&self.control.pending_fingerprint) = Some(fingerprint.clone());
        self.events
            .send(SessionEvent::State(ConnectionState::VerifyingHostKey))
            .await
            .map_err(|_| ErrorCode::HostKeyRejected)?;
        self.events
            .send(SessionEvent::HostKey {
                algorithm: key.algorithm().to_string(),
                fingerprint: fingerprint.clone(),
            })
            .await
            .map_err(|_| ErrorCode::HostKeyRejected)?;
        let mut cancelled = self.control.cancelled.subscribe();
        let accepted = tokio::select! {
            biased;
            _ = cancelled.wait_for(|v| *v) => false,
            result = tokio::time::timeout(self.timeout, decision.wait_for(|v| v.is_some())) => {
                match result { Ok(Ok(value)) => *value == Some(true), _ => return Err(ErrorCode::Timeout) }
            }
        };
        lock(&self.control.pending_fingerprint).take();
        if !accepted {
            return Err(ErrorCode::HostKeyRejected);
        }
        self.trusted = Some(fingerprint);
        Ok(true)
    }
}

async fn timed<T>(
    duration: Duration,
    future: impl std::future::Future<Output = Result<T, ErrorCode>>,
) -> Result<T, ErrorCode> {
    tokio::time::timeout(duration, future)
        .await
        .map_err(|_| ErrorCode::Timeout)?
}

#[allow(clippy::too_many_arguments)] // Every receiver is independently owned by this session worker.
async fn worker(
    options: ConnectionOptions,
    auth: Authentication,
    control: Arc<Control>,
    events: EventSender,
    input: mpsc::Receiver<InputPacket>,
    size: watch::Receiver<TerminalSize>,
    mut cancelled: watch::Receiver<bool>,
    route: Route,
) {
    let result = tokio::select! {
        biased;
        _ = cancelled.wait_for(|v| *v) => Ok((EndReason::User, None)),
        result = run(options, auth, control.clone(), events.clone(), input, size, route) => result,
    };
    // The run branch can observe the socket shutdown in the same poll that
    // cancel() sets this flag, after select already polled its cancel branch.
    // Preserve cancellation precedence before publishing the final outcome.
    let result = if *cancelled.borrow() {
        Ok((EndReason::User, None))
    } else {
        result
    };
    control.connected.store(false, Ordering::Release);
    lock(&control.client).take();
    control.close_socket();
    lock(&control.pending_fingerprint).take();
    lock(&control.auth_reply).take();
    let event = match result {
        Ok((reason, exit_status)) => SessionEvent::Ended {
            reason,
            error: None,
            exit_status,
        },
        Err(error) => SessionEvent::Ended {
            reason: EndReason::Failure,
            error: Some(error),
            exit_status: None,
        },
    };
    // A full output queue must not keep a disconnected task alive.
    *lock(&control.final_event) = Some(event);
    drop(events);
    control.finished.store(true, Ordering::Release);
    control.event_notify.notify_waiters();
}

async fn run(
    options: ConnectionOptions,
    auth: Authentication,
    control: Arc<Control>,
    events: EventSender,
    input: mpsc::Receiver<InputPacket>,
    size: watch::Receiver<TerminalSize>,
    route: Route,
) -> Result<(EndReason, Option<u32>), ErrorCode> {
    // Only fall back before a PTY/shell request. Never retry user input,
    // an authorization failure or a shell which may already have started.
    let jump = match route {
        Route::Jump(parent) => Some(parent),
        Route::Direct => None,
        Route::Reuse(transport) => {
            if let Ok(permit) = transport.terminals.clone().try_acquire_owned() {
                // A delayed channel confirmation must not cancel an independent
                // connection started by the fallback after the three-second budget.
                let handle = transport.handle.clone();
                let opened =
                    crate::remote::RemoteContext::confirm_channel(None, permit, async move {
                        handle.channel_open_session().await
                    });
                if let Ok(Ok(lease)) = tokio::time::timeout(Duration::from_secs(3), opened).await {
                    drop(auth);
                    return run_terminal(transport, lease, control, events, input, size).await;
                }
            }
            None
        }
    };
    enum PreparedAuth {
        Password(Zeroizing<String>),
        SecretKey(crate::remote::AbortOnDrop<Result<keys::PrivateKey, ErrorCode>>),
        KeyboardInteractive,
        Agent {
            socket_path: String,
            fingerprint: String,
        },
    }

    // Overlap CPU-intensive private key decryption (e.g. bcrypt-pbkdf) with
    // DNS lookup, TCP connect, and SSH key exchange.
    let method = std::mem::discriminant(&auth);
    let can_share = jump.is_none()
        && options.mode == SessionMode::Terminal
        && options.trusted_fingerprint.is_some()
        && !options.allow_interactive
        && matches!(
            auth,
            Authentication::Password(_) | Authentication::Ed25519 { .. }
        );
    let prepared_auth = match auth {
        Authentication::Password(password) => PreparedAuth::Password(password),
        Authentication::Ed25519 {
            private_key,
            passphrase,
        } => {
            static DECRYPT_SLOTS: Semaphore = Semaphore::const_new(4);
            let mut cancelled = control.cancelled.subscribe();
            PreparedAuth::SecretKey(crate::remote::AbortOnDrop(tokio::spawn(async move {
                let permit = decrypt_permit(&DECRYPT_SLOTS, &mut cancelled).await?;
                tokio::task::spawn_blocking(move || {
                    let _permit = permit;
                    if *cancelled.borrow() {
                        return Err(ErrorCode::NotConnected);
                    }
                    keys::decode_secret_key(&private_key, passphrase.as_ref().map(|p| p.as_str()))
                        .map_err(|_| ErrorCode::InvalidPrivateKey)
                })
                .await
                .map_err(|_| ErrorCode::Internal)?
            })))
        }
        Authentication::KeyboardInteractive => PreparedAuth::KeyboardInteractive,
        Authentication::Agent {
            socket_path,
            fingerprint,
        } => PreparedAuth::Agent {
            socket_path,
            fingerprint,
        },
    };
    events
        .send(SessionEvent::State(ConnectionState::Connecting))
        .await
        .map_err(|_| ErrorCode::Internal)?;
    let stream: Box<dyn SshStream> = if let Some(parent) = &jump {
        let context = parent
            .remote_context()
            .map_err(|_| ErrorCode::NotConnected)?;
        let mut lease = timed(options.timeout, async {
            let permit = context
                .slots
                .clone()
                .acquire_owned()
                .await
                .map_err(|_| ErrorCode::NotConnected)?;
            context
                .open_direct_tcpip(options.host.clone(), options.port, 0, permit)
                .await
                .map_err(|_| ErrorCode::ConnectionFailed)
        })
        .await?;
        let channel = lease.channel.take().ok_or(ErrorCode::ConnectionFailed)?;
        Box::new(JumpStream::new(
            channel.into_stream(),
            control.cancelled.subscribe(),
            lease,
        ))
    } else {
        let tcp = timed(
            options.timeout,
            connect_tcp_happy_eyeballs(options.host.as_str(), options.port),
        )
        .await?;
        tcp.set_nodelay(true)
            .map_err(|_| ErrorCode::ConnectionFailed)?;
        let socket = tcp.into_std().map_err(|_| ErrorCode::ConnectionFailed)?;
        *lock(&control.socket) = Some(socket.try_clone().map_err(|_| ErrorCode::Internal)?);
        let tcp = tokio::net::TcpStream::from_std(socket).map_err(|_| ErrorCode::Internal)?;
        Box::new(tcp)
    };
    let config = client::Config {
        keepalive_interval: options.keepalive,
        keepalive_max: 3,
        channel_buffer_size: 256,
        window_size: 4 * 1024 * 1024,
        maximum_packet_size: MAX_OUTPUT_BYTES as u32,
        nodelay: true,
        preferred: fast_preferred_algorithms(),
        ..Default::default()
    };
    let (disconnected, ended) = watch::channel(false);
    let handler = Handler {
        disconnected,
        control: control.clone(),
        events: events.clone(),
        trusted: options.trusted_fingerprint.clone(),
        timeout: options.trust_timeout,
    };
    // Pause only the network handshake budget while a real user trust decision
    // is pending. A silent peer never receives the longer human decision window.
    let mut handle = connect_ssh(
        Arc::new(config),
        stream,
        handler,
        options.timeout,
        control.trust_waiting.subscribe(),
    )
    .await?;
    events
        .send(SessionEvent::State(ConnectionState::Authenticating))
        .await
        .map_err(|_| ErrorCode::Internal)?;
    let auth_started = std::time::Instant::now();
    let result = timed(options.timeout, async {
        match prepared_auth {
            PreparedAuth::Password(password) => handle
                .authenticate_password(&options.username, password.as_str())
                .await
                .map_err(|_| ErrorCode::ConnectionLost),
            PreparedAuth::SecretKey(mut decode_task) => {
                let key = (&mut decode_task.0)
                    .await
                    .map_err(|_| ErrorCode::Internal)??;
                let hash = match key.algorithm() {
                    keys::Algorithm::Ed25519 | keys::Algorithm::Ecdsa { .. } => None,
                    keys::Algorithm::Rsa { .. } => {
                        Some(rsa_hash(handle.best_supported_rsa_hash().await)?)
                    }
                    _ => return Err(ErrorCode::UnsupportedPrivateKey),
                };
                handle
                    .authenticate_publickey(
                        &options.username,
                        keys::PrivateKeyWithHashAlg::new(Arc::new(key), hash),
                    )
                    .await
                    .map_err(|_| ErrorCode::ConnectionLost)
            }
            PreparedAuth::KeyboardInteractive => Ok(client::AuthResult::Failure {
                remaining_methods: russh::MethodSet::from(
                    &[russh::MethodKind::KeyboardInteractive][..],
                ),
                partial_success: true,
            }),
            PreparedAuth::Agent {
                socket_path,
                fingerprint,
            } => {
                authenticate_agent(&mut handle, &options.username, &socket_path, &fingerprint).await
            }
        }
    })
    .await?;
    let shareable = (can_share && result.success()).then_some(method);
    let authenticated = if result.success() {
        true
    } else if options.allow_interactive
        && matches!(result, client::AuthResult::Failure { ref remaining_methods, .. } if remaining_methods.contains(&russh::MethodKind::KeyboardInteractive))
    {
        authenticate_interactive(&mut handle, &options, &control, &events).await?
    } else {
        false
    };
    if !authenticated {
        return Err(ErrorCode::AuthenticationFailed);
    }
    let _ = control.auth_elapsed.set(auth_started.elapsed());
    let transport = Arc::new(Transport {
        handle: Arc::new(handle),
        socket: lock(&control.socket).take(),
        options: options.clone(),
        shareable,
        terminals: Arc::new(Semaphore::new(3)),
        browser: Default::default(),
    });
    if options.mode == SessionMode::Transport {
        *lock(&control.client) = Some(Arc::downgrade(&transport));
        control.connected.store(true, Ordering::Release);
        events
            .send(SessionEvent::State(ConnectionState::Connected))
            .await
            .map_err(|_| ErrorCode::Internal)?;
        // Retain the authenticated handle and its owned jump until disconnected.
        // worker selects control.cancelled concurrently, even with a full event queue.
        return Err(wait_transport_end(ended).await);
    }
    let channel = timed(options.timeout, async {
        transport
            .handle
            .channel_open_session()
            .await
            .map_err(|_| ErrorCode::PtyFailed)
    })
    .await?;
    let lease = crate::remote::RemoteChannel {
        channel: Some(channel),
        permit: None,
    };
    run_terminal(transport, lease, control, events, input, size).await
}

struct CloseTerminal(Option<russh::ChannelWriteHalf<client::Msg>>);
impl Drop for CloseTerminal {
    fn drop(&mut self) {
        if let Some(writer) = self.0.take()
            && let Ok(rt) = runtime()
        {
            rt.spawn(async move {
                let _ = tokio::time::timeout(Duration::from_secs(2), writer.close()).await;
            });
        }
    }
}

async fn run_terminal(
    transport: Arc<Transport>,
    mut lease: crate::remote::RemoteChannel,
    control: Arc<Control>,
    events: EventSender,
    input: mpsc::Receiver<InputPacket>,
    mut size: watch::Receiver<TerminalSize>,
) -> Result<(EndReason, Option<u32>), ErrorCode> {
    let options = &transport.options;
    let channel = lease.channel.as_mut().ok_or(ErrorCode::PtyFailed)?;
    let initial = *size.borrow_and_update();
    timed(options.timeout, async {
        // Pipeline PTY and shell requests into a single round-trip while still
        // requiring both SSH_MSG_CHANNEL_SUCCESS replies.
        channel
            .request_pty(
                true,
                "xterm-256color",
                initial.columns,
                initial.rows,
                0,
                0,
                &[],
            )
            .await
            .map_err(|_| ErrorCode::PtyFailed)?;
        channel
            .request_shell(true)
            .await
            .map_err(|_| ErrorCode::PtyFailed)?;
        expect_success(channel, &events).await?;
        expect_success(channel, &events).await
    })
    .await?;
    *lock(&control.client) = Some(Arc::downgrade(&transport));
    control.connected.store(true, Ordering::Release);
    events
        .send(SessionEvent::State(ConnectionState::Connected))
        .await
        .map_err(|_| ErrorCode::Internal)?;
    let (mut reader, writer) = lease.channel.take().ok_or(ErrorCode::Internal)?.split();
    let closer = CloseTerminal(Some(writer));
    let writing = write_input(
        closer.0.as_ref().ok_or(ErrorCode::Internal)?,
        input,
        size,
        options.timeout,
        control.input_gate.clone(),
    );
    // Backpressure suspends only this reader. Keep polling the writer even
    // while a full bounded queue prevents forwarding the next output packet.
    let reading = async {
        let mut exit_status = None;
        let mut channel_closed = false;
        let mut exit_signal = false;
        while let Some(incoming) = reader.wait().await {
            match incoming {
                ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. } => {
                    for chunk in data.chunks(MAX_OUTPUT_BYTES) {
                        events
                            .send(SessionEvent::Output(chunk.to_vec()))
                            .await
                            .map_err(|_| ErrorCode::Internal)?;
                    }
                }
                ChannelMsg::ExitStatus { exit_status: code } => exit_status = Some(code),
                ChannelMsg::ExitSignal { .. } => exit_signal = true,
                ChannelMsg::Close => {
                    channel_closed = true;
                    control.connected.store(false, Ordering::Release);
                }
                _ => {}
            }
        }
        if channel_closed && !exit_signal {
            Ok((EndReason::Remote, exit_status))
        } else {
            Err(ErrorCode::ConnectionLost)
        }
    };
    tokio::pin!(reading);
    tokio::select! {
        result = &mut reading => result,
        result = writing => {
            if transport.handle.is_closed() || !control.connected.load(Ordering::Acquire) {
                // Preserve queued data and the peer's final exit status.
                reading.await
            } else {
                Err(result.err().unwrap_or(ErrorCode::ConnectionLost))
            }
        }
    }
}

async fn write_input(
    writer: &russh::ChannelWriteHalf<client::Msg>,
    mut input: mpsc::Receiver<InputPacket>,
    mut size: watch::Receiver<TerminalSize>,
    timeout: Duration,
    input_gate: Arc<InputGate>,
) -> Result<(), ErrorCode> {
    loop {
        tokio::select! {
            data = input.recv() => {
                let Some(packet) = data else { return Ok(()); };
                if !input_gate.accepts(packet.epoch) { continue; }
                if let Some(result) = input_gate.run_if_current(packet.epoch,
                    timed(timeout, async { writer.data_bytes(packet.bytes).await.map_err(|_| ErrorCode::ConnectionLost) })).await {
                    result?;
                }
            },
            changed = size.changed() => {
                changed.map_err(|_| ErrorCode::ConnectionLost)?;
                let new_size = *size.borrow_and_update();
                timed(timeout, async { writer.window_change(new_size.columns, new_size.rows, 0, 0).await.map_err(|_| ErrorCode::ConnectionLost) }).await?;
            }
        }
    }
}

trait SshStream: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send {}
impl<T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send> SshStream for T {}

async fn decrypt_permit<'a>(
    slots: &'a Semaphore,
    cancelled: &mut watch::Receiver<bool>,
) -> Result<tokio::sync::SemaphorePermit<'a>, ErrorCode> {
    tokio::select! {
        biased;
        _ = cancelled.wait_for(|v| *v) => Err(ErrorCode::NotConnected),
        permit = slots.acquire() => permit.map_err(|_| ErrorCode::Internal),
    }
}

fn rsa_hash(
    negotiated: Result<Option<Option<keys::HashAlg>>, russh::Error>,
) -> Result<keys::HashAlg, ErrorCode> {
    match negotiated {
        Ok(Some(Some(hash))) => Ok(hash),
        // An explicit legacy-only ssh-rsa offer must not enable SHA-1.
        Ok(Some(None)) => Err(ErrorCode::UnsupportedPrivateKey),
        Ok(None) => Ok(keys::HashAlg::Sha512),
        Err(_) => Err(ErrorCode::ConnectionLost),
    }
}

// russh may split the stream. Each direction must register its own waker.
type CancelWait = Option<Pin<Box<dyn Future<Output = ()> + Send>>>;
fn cancel_wait(mut signal: watch::Receiver<bool>) -> CancelWait {
    Some(Box::pin(async move {
        let _ = signal.wait_for(|v| *v).await;
    }))
}
fn check_stream(wait: &mut CancelWait, cx: &mut Context<'_>) -> std::io::Result<()> {
    if let Some(future) = wait
        && future.as_mut().poll(cx).is_pending()
    {
        return Ok(());
    }
    *wait = None;
    Err(std::io::ErrorKind::ConnectionAborted.into())
}

struct JumpStream<S> {
    inner: S,
    read_cancel: CancelWait,
    write_cancel: CancelWait,
    _lease: crate::remote::RemoteChannel,
}
impl<S> JumpStream<S> {
    fn new(
        inner: S,
        cancelled: watch::Receiver<bool>,
        lease: crate::remote::RemoteChannel,
    ) -> Self {
        Self {
            inner,
            read_cancel: cancel_wait(cancelled.clone()),
            write_cancel: cancel_wait(cancelled),
            _lease: lease,
        }
    }
}
impl<S: AsyncRead + Unpin> AsyncRead for JumpStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        check_stream(&mut self.read_cancel, cx)?;
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}
impl<S: AsyncWrite + Unpin> AsyncWrite for JumpStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        check_stream(&mut self.write_cancel, cx)?;
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        check_stream(&mut self.write_cancel, cx)?;
        Pin::new(&mut self.inner).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        check_stream(&mut self.write_cancel, cx)?;
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

async fn authenticate_agent(
    handle: &mut client::Handle<Handler>,
    username: &str,
    socket_path: &str,
    fingerprint: &str,
) -> Result<client::AuthResult, ErrorCode> {
    #[cfg(target_os = "macos")]
    {
        use keys::agent::{AgentIdentity, client::AgentClient};
        let mut agent =
            AgentClient::connect_uds(socket_path)
                .await
                .map_err(|error| match error {
                    keys::Error::IO(error)
                        if error.kind() == std::io::ErrorKind::PermissionDenied =>
                    {
                        ErrorCode::AgentAccessDenied
                    }
                    _ => ErrorCode::AgentUnavailable,
                })?;
        let identities = agent
            .request_identities()
            .await
            .map_err(|_| ErrorCode::AgentUnavailable)?;
        if identities.len() > 64 {
            return Err(ErrorCode::AuthenticationFailed);
        }
        let selected = identities
            .into_iter()
            .find_map(|identity| match identity {
                AgentIdentity::PublicKey { key, .. }
                    if key.fingerprint(keys::HashAlg::Sha256).to_string() == fingerprint =>
                {
                    Some(key)
                }
                _ => None,
            })
            .ok_or(ErrorCode::AuthenticationFailed)?;
        let hash = if matches!(selected.algorithm(), keys::Algorithm::Rsa { .. }) {
            Some(rsa_hash(handle.best_supported_rsa_hash().await)?)
        } else {
            None
        };
        handle
            .authenticate_publickey_with(username, selected, hash, &mut agent)
            .await
            .map_err(|error| match error {
                russh::AgentAuthError::Send(_) => ErrorCode::ConnectionLost,
                russh::AgentAuthError::Key(_) => ErrorCode::AgentUnavailable,
            })
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (handle, username, socket_path, fingerprint);
        Err(ErrorCode::InvalidConfiguration)
    }
}

async fn authenticate_interactive(
    handle: &mut client::Handle<Handler>,
    options: &ConnectionOptions,
    control: &Control,
    events: &EventSender,
) -> Result<bool, ErrorCode> {
    let mut response = timed(options.timeout, async {
        handle
            .authenticate_keyboard_interactive_start(&options.username, None::<String>)
            .await
            .map_err(|_| ErrorCode::ConnectionLost)
    })
    .await?;
    for id in 1..=16 {
        match response {
            client::KeyboardInteractiveAuthResponse::Success => return Ok(true),
            client::KeyboardInteractiveAuthResponse::Failure { .. } => return Ok(false),
            client::KeyboardInteractiveAuthResponse::InfoRequest {
                name,
                instructions,
                prompts,
            } => {
                if prompts.len() > 8
                    || name.len() > 4096
                    || instructions.len() > 8192
                    || prompts.iter().any(|p| p.prompt.len() > 4096)
                {
                    return Err(ErrorCode::AuthenticationFailed);
                }
                if prompts.is_empty() && name.trim().is_empty() && instructions.trim().is_empty() {
                    response = timed(options.timeout, async {
                        handle
                            .authenticate_keyboard_interactive_respond(Vec::new())
                            .await
                            .map_err(|_| ErrorCode::ConnectionLost)
                    })
                    .await?;
                    continue;
                }
                let (tx, rx) = oneshot::channel();
                *lock(&control.auth_reply) = Some(PendingAuthentication {
                    id,
                    count: prompts.len(),
                    reply: tx,
                });
                events
                    .send(SessionEvent::AuthenticationChallenge {
                        id,
                        name,
                        instructions,
                        prompts: prompts
                            .into_iter()
                            .map(|p| AuthenticationPrompt {
                                prompt: p.prompt,
                                echo: p.echo,
                            })
                            .collect(),
                    })
                    .await
                    .map_err(|_| ErrorCode::Internal)?;
                let answers = tokio::time::timeout(options.trust_timeout, rx)
                    .await
                    .map_err(|_| ErrorCode::Timeout)?
                    .map_err(|_| ErrorCode::AuthenticationFailed)?;
                response = timed(options.timeout, async {
                    handle
                        .authenticate_keyboard_interactive_respond(
                            answers.iter().cloned().collect(),
                        )
                        .await
                        .map_err(|_| ErrorCode::ConnectionLost)
                })
                .await?;
            }
        }
    }
    // The last permitted answer may already have produced a terminal response.
    // Do not require a seventeenth iteration merely to observe that success.
    Ok(matches!(
        response,
        client::KeyboardInteractiveAuthResponse::Success
    ))
}

async fn connect_tcp_happy_eyeballs(
    host: &str,
    port: u16,
) -> Result<tokio::net::TcpStream, ErrorCode> {
    let stream = connect_tcp_happy_eyeballs_inner(host, port).await?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

async fn connect_tcp_happy_eyeballs_inner(
    host: &str,
    port: u16,
) -> Result<tokio::net::TcpStream, ErrorCode> {
    if let Ok(ip) = host.parse::<std::net::IpAddr>() {
        return tokio::net::TcpStream::connect(std::net::SocketAddr::new(ip, port))
            .await
            .map_err(|_| ErrorCode::ConnectionFailed);
    }

    let resolved: Vec<std::net::SocketAddr> = tokio::net::lookup_host((host, port))
        .await
        .map_err(|_| ErrorCode::ConnectionFailed)?
        .collect();
    if resolved.is_empty() {
        return Err(ErrorCode::ConnectionFailed);
    }
    if resolved.len() == 1 {
        return tokio::net::TcpStream::connect(resolved[0])
            .await
            .map_err(|_| ErrorCode::ConnectionFailed);
    }

    // Interleave IPv4 and IPv6 addresses so an unreachable IPv6 route never
    // stalls connection before trying IPv4 (RFC 8305 Happy Eyeballs).
    let mut v4: Vec<std::net::SocketAddr> =
        resolved.iter().copied().filter(|a| a.is_ipv4()).collect();
    let mut v6: Vec<std::net::SocketAddr> =
        resolved.iter().copied().filter(|a| a.is_ipv6()).collect();
    let mut ordered = Vec::with_capacity(resolved.len());
    while !v4.is_empty() || !v6.is_empty() {
        if !v4.is_empty() {
            ordered.push(v4.remove(0));
        }
        if !v6.is_empty() {
            ordered.push(v6.remove(0));
        }
    }
    ordered.truncate(8);

    let mut attempts = tokio::task::JoinSet::new();
    let mut next_index = 0usize;
    let stagger = Duration::from_millis(100);

    loop {
        if next_index < ordered.len() {
            let addr = ordered[next_index];
            next_index += 1;
            attempts.spawn(async move { tokio::net::TcpStream::connect(addr).await });
        }

        if next_index < ordered.len() {
            tokio::select! {
                biased;
                joined = attempts.join_next() => {
                    match joined {
                        Some(Ok(Ok(stream))) => {
                            attempts.abort_all();
                            return Ok(stream);
                        }
                        Some(_) => continue,
                        None => return Err(ErrorCode::ConnectionFailed),
                    }
                }
                _ = tokio::time::sleep(stagger) => continue,
            }
        } else {
            while let Some(joined) = attempts.join_next().await {
                if let Ok(Ok(stream)) = joined {
                    attempts.abort_all();
                    return Ok(stream);
                }
            }
            return Err(ErrorCode::ConnectionFailed);
        }
    }
}

fn fast_preferred_algorithms() -> russh::Preferred {
    use russh::{cipher, kex};
    use std::borrow::Cow;
    russh::Preferred {
        kex: Cow::Borrowed(&[
            kex::MLKEM768X25519_SHA256,
            kex::CURVE25519,
            kex::CURVE25519_PRE_RFC_8731,
            kex::DH_GEX_SHA256,
            kex::DH_G18_SHA512,
            kex::DH_G17_SHA512,
            kex::DH_G16_SHA512,
            kex::DH_G15_SHA512,
            kex::DH_G14_SHA256,
            kex::EXTENSION_SUPPORT_AS_CLIENT,
            kex::EXTENSION_OPENSSH_STRICT_KEX_AS_CLIENT,
        ]),
        cipher: Cow::Borrowed(&[
            cipher::AES_256_GCM,
            cipher::CHACHA20_POLY1305,
            cipher::AES_256_CTR,
            cipher::AES_192_CTR,
            cipher::AES_128_CTR,
        ]),
        ..Default::default()
    }
}

async fn connect_ssh(
    config: Arc<client::Config>,
    tcp: Box<dyn SshStream>,
    handler: Handler,
    timeout: Duration,
    mut trust_waiting: watch::Receiver<bool>,
) -> Result<client::Handle<Handler>, ErrorCode> {
    let connecting = client::connect_stream(config, tcp, handler);
    tokio::pin!(connecting);
    let mut remaining = timeout;
    let mut started = tokio::time::Instant::now();
    let mut waiting = false;
    loop {
        tokio::select! {
            biased;
            result = &mut connecting => return result,
            _ = tokio::time::sleep(remaining), if !waiting => return Err(ErrorCode::Timeout),
            changed = trust_waiting.changed() => {
                changed.map_err(|_| ErrorCode::ConnectionLost)?;
                if !waiting { remaining = remaining.saturating_sub(started.elapsed()); }
                waiting = *trust_waiting.borrow_and_update();
                started = tokio::time::Instant::now();
            }
        }
    }
}

async fn expect_success(
    channel: &mut russh::Channel<client::Msg>,
    events: &EventSender,
) -> Result<(), ErrorCode> {
    loop {
        match channel.wait().await {
            Some(ChannelMsg::Success) => return Ok(()),
            Some(ChannelMsg::WindowAdjusted { .. } | ChannelMsg::XonXoff { .. }) => {}
            Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                for chunk in data.chunks(MAX_OUTPUT_BYTES) {
                    events
                        .send(SessionEvent::Output(chunk.to_vec()))
                        .await
                        .map_err(|_| ErrorCode::Internal)?;
                }
            }
            _ => return Err(ErrorCode::PtyFailed),
        }
    }
}

#[cfg(test)]
mod input_lifecycle_tests {
    use super::*;

    #[test]
    fn transport_requires_same_pinned_identity_and_session_policy() {
        let mut a =
            ConnectionOptions::new("gateway.example".into(), 2222, "user@reader@asset".into());
        assert!(!a.matches_transport(&a));
        a.trusted_fingerprint = Some("pinned".into());
        let mut b = a.clone();
        b.size = TerminalSize::new(120, 40).unwrap();
        assert!(a.matches_transport(&b));
        for changed in [
            ConnectionOptions {
                username: "user@other@asset".into(),
                ..b.clone()
            },
            ConnectionOptions {
                host: "other.example".into(),
                ..b.clone()
            },
            ConnectionOptions {
                trusted_fingerprint: None,
                ..b.clone()
            },
            ConnectionOptions {
                trusted_fingerprint: Some("changed".into()),
                ..b.clone()
            },
            ConnectionOptions {
                port: 2223,
                ..b.clone()
            },
            ConnectionOptions {
                mode: SessionMode::Transport,
                ..b.clone()
            },
            ConnectionOptions {
                allow_interactive: true,
                ..b.clone()
            },
            ConnectionOptions {
                keepalive: None,
                ..b.clone()
            },
        ] {
            assert!(!a.matches_transport(&changed));
        }
    }

    #[test]
    fn preferred_algorithms_keep_hybrid_kex_and_aes_gcm_first() {
        let preferred = fast_preferred_algorithms();
        assert_eq!(preferred.kex[0], russh::kex::MLKEM768X25519_SHA256);
        assert_eq!(preferred.cipher[0], russh::cipher::AES_256_GCM);
    }

    #[test]
    fn debug_redacts_remote_content() {
        assert_eq!(
            format!("{:?}", SessionEvent::Output(b"secret".to_vec())),
            "Output(6 bytes)"
        );
        let event = SessionEvent::AuthenticationChallenge {
            id: 1,
            name: "secret name".into(),
            instructions: "secret instructions".into(),
            prompts: vec![AuthenticationPrompt {
                prompt: "secret question".into(),
                echo: false,
            }],
        };
        assert!(!format!("{event:#?}").contains("secret"));
    }

    #[tokio::test]
    async fn transport_waits_without_a_timer_and_wakes_on_signal_or_drop() {
        for signal in [false, true] {
            let (tx, rx) = watch::channel(false);
            let waiting = wait_transport_end(rx);
            tokio::pin!(waiting);
            tokio::select! {
                biased;
                _ = &mut waiting => panic!("transport ended early"),
                _ = tokio::task::yield_now() => {}
            }
            if signal {
                tx.send_replace(true);
            } else {
                drop(tx);
            }
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(1), waiting)
                    .await
                    .unwrap(),
                ErrorCode::ConnectionLost
            );
        }
        let (tx, rx) = watch::channel(false);
        tx.send_replace(true);
        assert_eq!(wait_transport_end(rx).await, ErrorCode::ConnectionLost);
    }

    #[test]
    fn rejects_unsafe_agent_paths_before_connecting() {
        for path in ["/tmp/../agent", "/tmp/a\nb", "/tmp/a\u{202e}b"] {
            let auth = Authentication::Agent {
                socket_path: path.into(),
                fingerprint: format!("SHA256:{}", "a".repeat(43)),
            };
            assert_eq!(
                SshSession::start(
                    ConnectionOptions::new("localhost".into(), 22, "user".into()),
                    auth
                )
                .err(),
                Some(ErrorCode::InvalidConfiguration)
            );
        }
    }

    #[test]
    fn rsa_negotiation_distinguishes_legacy_absent_and_transport_error() {
        use keys::HashAlg::{Sha256, Sha512};
        assert_eq!(rsa_hash(Ok(Some(Some(Sha256)))), Ok(Sha256));
        assert_eq!(
            rsa_hash(Ok(Some(None))),
            Err(ErrorCode::UnsupportedPrivateKey)
        );
        assert_eq!(rsa_hash(Ok(None)), Ok(Sha512));
        assert_eq!(
            rsa_hash(Err(russh::Error::SendError)),
            Err(ErrorCode::ConnectionLost)
        );
    }

    #[tokio::test]
    async fn cancellation_interrupts_queued_decryption() {
        let slots = Semaphore::new(0);
        let (tx, mut rx) = watch::channel(false);
        let wait = decrypt_permit(&slots, &mut rx);
        tokio::pin!(wait);
        tokio::select! {
            biased;
            _ = &mut wait => panic!("unavailable slot"),
            _ = tokio::task::yield_now() => {}
        }
        tx.send_replace(true);
        assert_eq!(wait.await.unwrap_err(), ErrorCode::NotConnected);
    }

    #[tokio::test]
    async fn jump_cancellation_wakes_blocked_reader_and_writer() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (stream, _peer) = tokio::io::duplex(1);
        let (tx, rx) = watch::channel(false);
        let lease = crate::remote::RemoteChannel {
            channel: None,
            permit: None,
        };
        let (mut reader, mut writer) = tokio::io::split(JumpStream::new(stream, rx, lease));
        writer.write_u8(0).await.unwrap();
        let result = tokio::time::timeout(Duration::from_secs(1), async {
            tokio::join!(reader.read_u8(), writer.write_u8(1), async {
                tokio::task::yield_now().await;
                tx.send_replace(true);
            })
        })
        .await
        .unwrap();
        assert_eq!(
            result.0.unwrap_err().kind(),
            std::io::ErrorKind::ConnectionAborted
        );
        assert_eq!(
            result.1.unwrap_err().kind(),
            std::io::ErrorKind::ConnectionAborted
        );
    }

    #[test]
    fn coalescing_preserves_boundaries_and_both_poll_limits() {
        use SessionEvent::{Output, State};
        let (tx, mut rx) = mpsc::channel(70);
        let state = State(ConnectionState::Connected);
        for event in [
            Output(vec![1]),
            Output(vec![2]),
            state.clone(),
            Output(vec![3]),
        ] {
            tx.try_send(event).unwrap();
        }
        assert_eq!(
            drain_events(&mut rx),
            [Output(vec![1, 2]), state, Output(vec![3])]
        );
        for _ in 0..65 {
            tx.try_send(Output(vec![4])).unwrap();
        }
        assert_eq!(drain_events(&mut rx), [Output(vec![4; 64])]);
        assert_eq!(drain_events(&mut rx), [Output(vec![4])]);
        for _ in 0..3 {
            tx.try_send(Output(vec![5; 32768])).unwrap();
        }
        assert_eq!(drain_events(&mut rx), [Output(vec![5; 65536])]);
        assert_eq!(rx.len(), 1);
    }

    #[tokio::test]
    async fn suspension_cancels_a_write_waiting_for_the_remote_window() {
        let gate = Arc::new(InputGate::default());
        let epoch = gate.epoch().unwrap();
        let sent = Arc::new(AtomicBool::new(false));
        let (started, waiting) = tokio::sync::oneshot::channel();
        let (window_adjusted, window) = tokio::sync::oneshot::channel::<()>();
        let writer = {
            let gate = gate.clone();
            let sent = sent.clone();
            tokio::spawn(async move {
                gate.run_if_current(epoch, async move {
                    let _ = started.send(());
                    let _ = window.await;
                    sent.store(true, Ordering::Release);
                })
                .await
            })
        };
        waiting.await.unwrap();
        // A rapid background/foreground pair must still invalidate the old
        // waiting write, even when the window opens before it is polled again.
        gate.set_suspended(true);
        gate.set_suspended(false);
        let _ = window_adjusted.send(());
        let result = tokio::time::timeout(Duration::from_secs(1), writer)
            .await
            .unwrap()
            .unwrap();
        assert!(result.is_none());
        assert!(!sent.load(Ordering::Acquire));
    }

    #[test]
    fn suspension_rejects_already_queued_bytes_after_resume() {
        let gate = InputGate::default();
        let old = gate.epoch().unwrap();
        assert!(gate.accepts(old));
        gate.set_suspended(true);
        assert!(gate.epoch().is_none());
        assert!(!gate.accepts(old));
        gate.set_suspended(false);
        assert!(
            !gate.accepts(old),
            "pre-background bytes must never be replayed"
        );
        assert!(gate.accepts(gate.epoch().unwrap()));
    }

    #[tokio::test]
    async fn happy_eyeballs_connects_directly_to_ip_and_localhost() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let ip_stream = connect_tcp_happy_eyeballs("127.0.0.1", port).await.unwrap();
        assert_eq!(ip_stream.peer_addr().unwrap().port(), port);
        drop(ip_stream);

        let host_stream = connect_tcp_happy_eyeballs("localhost", port).await.unwrap();
        assert_eq!(host_stream.peer_addr().unwrap().port(), port);
    }
}
