use crate::RemoteError;
use crate::remote::{REQUEST_TIMEOUT, RemoteContext, on_runtime};
use std::io::ErrorKind;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::pin::Pin;
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
};
use std::task::{Context, Poll};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, watch};

const MAX_CONCURRENT_STREAMS: usize = 32;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TunnelStats {
    pub active_connections: u32,
    pub total_connections: u64,
    pub bytes_sent: u64,
    pub bytes_received: u64,
    pub is_active: bool,
}

pub fn validate_tunnel_target(remote_host: &str, remote_port: u16) -> Result<(), RemoteError> {
    if remote_host.is_empty()
        || remote_host.len() > 253
        || remote_host
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || c == '/' || c == '@')
        || remote_port == 0
    {
        return Err(RemoteError::InvalidPath);
    }
    Ok(())
}

struct TunnelState {
    cancelled: watch::Sender<bool>,
    active: AtomicBool,
    active_connections: AtomicU32,
    total_connections: AtomicU64,
    bytes_sent: AtomicU64,
    bytes_received: AtomicU64,
}

struct ActiveStreamGuard(Arc<TunnelState>);
impl Drop for ActiveStreamGuard {
    fn drop(&mut self) {
        self.0.active_connections.fetch_sub(1, Ordering::AcqRel);
    }
}

struct CountingTcpStream {
    inner: TcpStream,
    state: Arc<TunnelState>,
}

impl AsyncRead for CountingTcpStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let poll = Pin::new(&mut self.inner).poll_read(cx, buf);
        if let Poll::Ready(Ok(())) = &poll {
            let delta = buf.filled().len().saturating_sub(before);
            if delta > 0 {
                self.state
                    .bytes_sent
                    .fetch_add(delta as u64, Ordering::Relaxed);
            }
        }
        poll
    }
}

impl AsyncWrite for CountingTcpStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        let poll = Pin::new(&mut self.inner).poll_write(cx, buf);
        if let Poll::Ready(Ok(written)) = &poll
            && *written > 0
        {
            self.state
                .bytes_received
                .fetch_add(*written as u64, Ordering::Relaxed);
        }
        poll
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

/// Loopback-only (`127.0.0.1`) SSH local port forwarder (`-L`).
/// Dropping or stopping immediately closes the listening socket and aborts active streams.
pub struct LocalPortForward {
    bound_port: u16,
    state: Arc<TunnelState>,
}

impl LocalPortForward {
    pub fn bound_port(&self) -> u16 {
        self.bound_port
    }

    pub fn stats(&self) -> TunnelStats {
        TunnelStats {
            active_connections: self.state.active_connections.load(Ordering::Acquire),
            total_connections: self.state.total_connections.load(Ordering::Acquire),
            bytes_sent: self.state.bytes_sent.load(Ordering::Acquire),
            bytes_received: self.state.bytes_received.load(Ordering::Acquire),
            is_active: self.state.active.load(Ordering::Acquire),
        }
    }

    pub fn stop(&self) {
        self.state.active.store(false, Ordering::Release);
        self.state.cancelled.send_replace(true);
    }
}

impl Drop for LocalPortForward {
    fn drop(&mut self) {
        self.stop();
    }
}

impl crate::SshSession {
    /// Start a loopback-only local port forward (`127.0.0.1:<local_port>` -> `<remote_host>:<remote_port>`).
    /// Passing `local_port = 0` lets the OS pick an available ephemeral loopback port.
    pub async fn start_local_forward(
        &self,
        local_port: u16,
        remote_host: String,
        remote_port: u16,
    ) -> Result<LocalPortForward, RemoteError> {
        validate_tunnel_target(&remote_host, remote_port)?;
        let context = self.remote_context()?;
        on_runtime(async move {
            let listener = TcpListener::bind(("127.0.0.1", local_port))
                .await
                .map_err(|error| match error.kind() {
                    ErrorKind::AddrInUse => RemoteError::AlreadyExists,
                    ErrorKind::PermissionDenied => RemoteError::PermissionDenied,
                    _ => RemoteError::RemoteFailure,
                })?;
            let bound_port = listener
                .local_addr()
                .map_err(|_| RemoteError::RemoteFailure)?
                .port();
            let (cancel_tx, cancel_rx) = watch::channel(false);
            let state = Arc::new(TunnelState {
                cancelled: cancel_tx,
                active: AtomicBool::new(true),
                active_connections: AtomicU32::new(0),
                total_connections: AtomicU64::new(0),
                bytes_sent: AtomicU64::new(0),
                bytes_received: AtomicU64::new(0),
            });
            let loop_state = Arc::clone(&state);
            tokio::spawn(accept_loop(
                listener,
                context,
                ForwardMode::Local {
                    remote_host,
                    remote_port,
                },
                loop_state,
                cancel_rx,
            ));
            Ok(LocalPortForward { bound_port, state })
        })
        .await
    }

    /// Start a loopback-only SOCKS5 dynamic proxy (`-D <local_port>`, RFC 1928 CONNECT).
    /// Passing `local_port = 0` lets the OS pick an available ephemeral loopback port.
    pub async fn start_socks5_forward(
        &self,
        local_port: u16,
    ) -> Result<LocalPortForward, RemoteError> {
        let context = self.remote_context()?;
        on_runtime(async move {
            let listener = TcpListener::bind(("127.0.0.1", local_port))
                .await
                .map_err(|error| match error.kind() {
                    ErrorKind::AddrInUse => RemoteError::AlreadyExists,
                    ErrorKind::PermissionDenied => RemoteError::PermissionDenied,
                    _ => RemoteError::RemoteFailure,
                })?;
            let bound_port = listener
                .local_addr()
                .map_err(|_| RemoteError::RemoteFailure)?
                .port();
            let (cancel_tx, cancel_rx) = watch::channel(false);
            let state = Arc::new(TunnelState {
                cancelled: cancel_tx,
                active: AtomicBool::new(true),
                active_connections: AtomicU32::new(0),
                total_connections: AtomicU64::new(0),
                bytes_sent: AtomicU64::new(0),
                bytes_received: AtomicU64::new(0),
            });
            let loop_state = Arc::clone(&state);
            tokio::spawn(accept_loop(
                listener,
                context,
                ForwardMode::Socks5,
                loop_state,
                cancel_rx,
            ));
            Ok(LocalPortForward { bound_port, state })
        })
        .await
    }
}

#[derive(Clone)]
enum ForwardMode {
    Local {
        remote_host: String,
        remote_port: u16,
    },
    Socks5,
}

async fn accept_loop(
    listener: TcpListener,
    context: RemoteContext,
    mode: ForwardMode,
    state: Arc<TunnelState>,
    mut tunnel_cancelled: watch::Receiver<bool>,
) {
    let mut session_cancelled = context.cancelled.clone();
    let stream_slots = Arc::new(Semaphore::new(MAX_CONCURRENT_STREAMS));
    loop {
        let accepted = tokio::select! {
            biased;
            _ = session_cancelled.wait_for(|v| *v) => break,
            _ = tunnel_cancelled.wait_for(|v| *v) => break,
            result = listener.accept() => result,
        };
        let (tcp, peer) = match accepted {
            Ok(pair) => pair,
            Err(_) => {
                if *session_cancelled.borrow() || *tunnel_cancelled.borrow() {
                    break;
                }
                continue;
            }
        };
        let Ok(permit) = stream_slots.clone().try_acquire_owned() else {
            drop(tcp);
            continue;
        };
        let _ = tcp.set_nodelay(true);
        let stream_context = context.clone();
        let stream_mode = mode.clone();
        let stream_state = Arc::clone(&state);
        let stream_tunnel_cancel = tunnel_cancelled.clone();
        tokio::spawn(async move {
            let _permit = permit;
            stream_state
                .active_connections
                .fetch_add(1, Ordering::AcqRel);
            stream_state
                .total_connections
                .fetch_add(1, Ordering::AcqRel);
            let _guard = ActiveStreamGuard(Arc::clone(&stream_state));
            match stream_mode {
                ForwardMode::Local {
                    remote_host,
                    remote_port,
                } => {
                    forward_stream(
                        tcp,
                        peer.port(),
                        stream_context,
                        remote_host,
                        remote_port,
                        stream_state,
                        stream_tunnel_cancel,
                    )
                    .await;
                }
                ForwardMode::Socks5 => {
                    forward_socks5_stream(
                        tcp,
                        peer.port(),
                        stream_context,
                        stream_state,
                        stream_tunnel_cancel,
                    )
                    .await;
                }
            }
        });
    }
    state.active.store(false, Ordering::Release);
}

async fn forward_socks5_stream(
    mut tcp: TcpStream,
    peer_port: u16,
    context: RemoteContext,
    state: Arc<TunnelState>,
    mut tunnel_cancelled: watch::Receiver<bool>,
) {
    let mut session_cancelled = context.cancelled.clone();
    let target = tokio::select! {
        biased;
        _ = session_cancelled.wait_for(|v| *v) => return,
        _ = tunnel_cancelled.wait_for(|v| *v) => return,
        result = tokio::time::timeout(REQUEST_TIMEOUT, socks5_handshake(&mut tcp)) => match result {
            Ok(Ok(target)) => target,
            _ => return,
        },
    };
    let (remote_host, remote_port) = target;
    let channel = tokio::select! {
        biased;
        _ = session_cancelled.wait_for(|v| *v) => return,
        _ = tunnel_cancelled.wait_for(|v| *v) => return,
        result = tokio::time::timeout(
            REQUEST_TIMEOUT,
            context.handle.channel_open_direct_tcpip(
                remote_host,
                remote_port.into(),
                "127.0.0.1",
                peer_port.into(),
            ),
        ) => match result {
            Ok(Ok(channel)) => Some(channel),
            _ => None,
        },
    };
    let Some(channel) = channel else {
        let _ = tcp
            .write_all(&[0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            .await;
        return;
    };
    if tcp
        .write_all(&[0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        .await
        .is_err()
    {
        return;
    }
    let mut local = CountingTcpStream { inner: tcp, state };
    let mut remote = channel.into_stream();
    tokio::select! {
        biased;
        _ = session_cancelled.wait_for(|v| *v) => {}
        _ = tunnel_cancelled.wait_for(|v| *v) => {}
        _ = tokio::io::copy_bidirectional(&mut local, &mut remote) => {}
    }
}

async fn socks5_handshake(tcp: &mut TcpStream) -> Result<(String, u16), RemoteError> {
    let mut greeting = [0u8; 2];
    tcp.read_exact(&mut greeting)
        .await
        .map_err(|_| RemoteError::MalformedData)?;
    if greeting[0] != 0x05 {
        return Err(RemoteError::MalformedData);
    }
    let nmethods = greeting[1] as usize;
    if nmethods == 0 {
        return Err(RemoteError::MalformedData);
    }
    let mut methods = vec![0u8; nmethods];
    tcp.read_exact(&mut methods)
        .await
        .map_err(|_| RemoteError::MalformedData)?;
    if !methods.contains(&0x00) {
        let _ = tcp.write_all(&[0x05, 0xFF]).await;
        return Err(RemoteError::Unsupported);
    }
    tcp.write_all(&[0x05, 0x00])
        .await
        .map_err(|_| RemoteError::ConnectionLost)?;

    let mut header = [0u8; 4];
    tcp.read_exact(&mut header)
        .await
        .map_err(|_| RemoteError::MalformedData)?;
    if header[0] != 0x05 || header[2] != 0x00 {
        return Err(RemoteError::MalformedData);
    }
    if header[1] != 0x01 {
        let _ = tcp
            .write_all(&[0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
            .await;
        return Err(RemoteError::Unsupported);
    }
    let host = match header[3] {
        0x01 => {
            let mut octets = [0u8; 4];
            tcp.read_exact(&mut octets)
                .await
                .map_err(|_| RemoteError::MalformedData)?;
            Ipv4Addr::from(octets).to_string()
        }
        0x03 => {
            let mut len = [0u8; 1];
            tcp.read_exact(&mut len)
                .await
                .map_err(|_| RemoteError::MalformedData)?;
            let mut domain = vec![0u8; len[0] as usize];
            tcp.read_exact(&mut domain)
                .await
                .map_err(|_| RemoteError::MalformedData)?;
            String::from_utf8(domain).map_err(|_| RemoteError::MalformedData)?
        }
        0x04 => {
            let mut octets = [0u8; 16];
            tcp.read_exact(&mut octets)
                .await
                .map_err(|_| RemoteError::MalformedData)?;
            Ipv6Addr::from(octets).to_string()
        }
        _ => {
            let _ = tcp
                .write_all(&[0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                .await;
            return Err(RemoteError::Unsupported);
        }
    };
    let mut port_bytes = [0u8; 2];
    tcp.read_exact(&mut port_bytes)
        .await
        .map_err(|_| RemoteError::MalformedData)?;
    let port = u16::from_be_bytes(port_bytes);
    validate_tunnel_target(&host, port)?;
    Ok((host, port))
}

async fn forward_stream(
    tcp: TcpStream,
    peer_port: u16,
    context: RemoteContext,
    remote_host: String,
    remote_port: u16,
    state: Arc<TunnelState>,
    mut tunnel_cancelled: watch::Receiver<bool>,
) {
    let mut session_cancelled = context.cancelled.clone();
    let channel = tokio::select! {
        biased;
        _ = session_cancelled.wait_for(|v| *v) => return,
        _ = tunnel_cancelled.wait_for(|v| *v) => return,
        result = tokio::time::timeout(
            REQUEST_TIMEOUT,
            context.handle.channel_open_direct_tcpip(
                remote_host,
                remote_port.into(),
                "127.0.0.1",
                peer_port.into(),
            ),
        ) => match result {
            Ok(Ok(channel)) => channel,
            _ => return,
        },
    };
    let mut local = CountingTcpStream { inner: tcp, state };
    let mut remote = channel.into_stream();
    tokio::select! {
        biased;
        _ = session_cancelled.wait_for(|v| *v) => {}
        _ = tunnel_cancelled.wait_for(|v| *v) => {}
        _ = tokio::io::copy_bidirectional(&mut local, &mut remote) => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_tunnel_targets() {
        assert!(validate_tunnel_target("127.0.0.1", 5432).is_ok());
        assert!(validate_tunnel_target("db.internal", 3306).is_ok());
        assert_eq!(
            validate_tunnel_target("", 5432),
            Err(RemoteError::InvalidPath)
        );
        assert_eq!(
            validate_tunnel_target("127.0.0.1", 0),
            Err(RemoteError::InvalidPath)
        );
        assert_eq!(
            validate_tunnel_target("bad host", 80),
            Err(RemoteError::InvalidPath)
        );
        assert_eq!(
            validate_tunnel_target("user@host", 80),
            Err(RemoteError::InvalidPath)
        );
        assert_eq!(
            validate_tunnel_target("host/path", 80),
            Err(RemoteError::InvalidPath)
        );
    }
}
