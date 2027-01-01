use conndock_core as core;
use std::sync::Arc;
use std::time::Duration;
use zeroize::Zeroizing;

macro_rules! mapped_enum {
    ($name:ident, $source:ty, $($variant:ident),+ $(,)?) => {
        #[derive(Clone, Copy, Debug, uniffi::Enum)]
        pub enum $name { $($variant),+ }
        impl From<$source> for $name {
            fn from(value: $source) -> Self { match value { $(<$source>::$variant => Self::$variant),+ } }
        }
    }
}
mapped_enum!(
    FailureCode,
    core::ErrorCode,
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
    Internal
);
mapped_enum!(
    SessionState,
    core::ConnectionState,
    Connecting,
    VerifyingHostKey,
    Authenticating,
    Connected,
    Disconnecting,
    Disconnected,
    Failed
);
mapped_enum!(DisconnectReason, core::EndReason, User, Remote, Failure);

#[derive(Debug, uniffi::Error)]
pub enum SshError {
    Failure { code: FailureCode },
}
impl std::fmt::Display for SshError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for SshError {}
impl From<core::ErrorCode> for SshError {
    fn from(value: core::ErrorCode) -> Self {
        Self::Failure { code: value.into() }
    }
}

#[derive(uniffi::Record)]
pub struct ConnectionRequest {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub trusted_fingerprint: Option<String>,
    pub columns: u32,
    pub rows: u32,
    pub timeout_seconds: u32,
}

// No Debug: these values contain secrets and are not metadata.
#[derive(uniffi::Enum)]
pub enum AuthenticationRequest {
    Password {
        password: String,
    },
    Ed25519 {
        private_key: String,
        passphrase: Option<String>,
    },
    KeyboardInteractive,
    Agent {
        socket_path: String,
        fingerprint: String,
    },
}

#[derive(uniffi::Record)]
pub struct AuthenticationPrompt {
    pub prompt: String,
    pub echo: bool,
}

#[derive(uniffi::Enum)]
pub enum SshEvent {
    AuthenticationChallenge {
        id: u64,
        name: String,
        instructions: String,
        prompts: Vec<AuthenticationPrompt>,
    },
    StateChanged {
        state: SessionState,
    },
    HostKey {
        algorithm: String,
        fingerprint: String,
    },
    Output {
        data: Vec<u8>,
    },
    Ended {
        reason: DisconnectReason,
        error: Option<FailureCode>,
        exit_status: Option<u32>,
    },
}
impl From<core::SessionEvent> for SshEvent {
    fn from(value: core::SessionEvent) -> Self {
        match value {
            core::SessionEvent::AuthenticationChallenge {
                id,
                name,
                instructions,
                prompts,
            } => Self::AuthenticationChallenge {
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
            },
            core::SessionEvent::State(state) => Self::StateChanged {
                state: state.into(),
            },
            core::SessionEvent::HostKey {
                algorithm,
                fingerprint,
            } => Self::HostKey {
                algorithm,
                fingerprint,
            },
            core::SessionEvent::Output(data) => Self::Output { data },
            core::SessionEvent::Ended {
                reason,
                error,
                exit_status,
            } => Self::Ended {
                reason: reason.into(),
                error: error.map(Into::into),
                exit_status,
            },
        }
    }
}

#[derive(uniffi::Object)]
pub struct SshConnection {
    inner: Arc<core::SshSession>,
}

#[uniffi::export]
impl SshConnection {
    #[uniffi::constructor]
    pub fn new(
        request: ConnectionRequest,
        authentication: AuthenticationRequest,
    ) -> Result<Arc<Self>, SshError> {
        connect_advanced(request, authentication, false, false, None)
    }
    pub fn respond_authentication(&self, id: u64, responses: Vec<String>) -> Result<(), SshError> {
        self.inner
            .respond_authentication(id, responses)
            .map_err(Into::into)
    }
    pub fn poll_events(&self) -> Vec<SshEvent> {
        self.inner
            .poll_events()
            .into_iter()
            .map(Into::into)
            .collect()
    }
    pub async fn wait_events(&self) -> Vec<SshEvent> {
        self.inner
            .wait_events()
            .await
            .into_iter()
            .map(Into::into)
            .collect()
    }
    pub fn confirm_host_key(&self, fingerprint: String, accept: bool) -> Result<(), SshError> {
        self.inner
            .confirm_host_key(&fingerprint, accept)
            .map_err(Into::into)
    }
    pub fn send_input(&self, bytes: Vec<u8>) -> Result<(), SshError> {
        self.inner.send_input(bytes).map_err(Into::into)
    }
    pub fn set_input_suspended(&self, suspended: bool) {
        self.inner.set_input_suspended(suspended);
    }
    pub fn resize(&self, columns: u32, rows: u32) -> Result<(), SshError> {
        self.inner.resize(columns, rows).map_err(Into::into)
    }
    pub fn disconnect(&self) {
        self.inner.disconnect();
    }
    pub fn authentication_millis(&self) -> Option<u64> {
        self.inner.authentication_millis()
    }
    pub fn is_finished(&self) -> bool {
        self.inner.is_finished()
    }
    pub async fn check_connection(
        &self,
        operation: Arc<crate::RemoteOperation>,
    ) -> Result<(), crate::RemoteFailure> {
        self.inner
            .check_connection(operation.inner.clone())
            .await
            .map_err(Into::into)
    }
    pub async fn execute_command(
        &self,
        command: String,
        timeout_seconds: u32,
        operation: Arc<crate::RemoteOperation>,
    ) -> Result<crate::CommandOutput, crate::RemoteFailure> {
        Ok(self
            .inner
            .execute_command(command, timeout_seconds, operation.inner.clone())
            .await?
            .into())
    }
    pub async fn service_status(
        &self,
        service_name: String,
        operation: Arc<crate::RemoteOperation>,
    ) -> Result<crate::ServiceStatus, crate::RemoteFailure> {
        Ok(self
            .inner
            .service_status(service_name, operation.inner.clone())
            .await?
            .into())
    }
    pub async fn open_asset_browser(
        &self,
        operation: Arc<crate::RemoteOperation>,
    ) -> Result<Arc<crate::RemoteFiles>, crate::RemoteFailure> {
        Ok(crate::RemoteFiles::wrap(
            self.inner
                .open_asset_browser(operation.inner.clone())
                .await?,
        ))
    }

    pub async fn open_files(&self) -> Result<Arc<crate::RemoteFiles>, crate::RemoteFailure> {
        Ok(crate::RemoteFiles::wrap(self.inner.open_sftp().await?))
    }
    pub async fn open_files_cancellable(
        &self,
        operation: Arc<crate::RemoteOperation>,
    ) -> Result<Arc<crate::RemoteFiles>, crate::RemoteFailure> {
        Ok(crate::RemoteFiles::wrap(
            self.inner
                .open_sftp_cancellable(operation.inner.clone())
                .await?,
        ))
    }
    pub fn start_asset_monitor(&self) -> Result<Arc<crate::RemoteMonitor>, crate::RemoteFailure> {
        Ok(crate::RemoteMonitor::wrap(self.inner.asset_monitor()?))
    }

    pub fn start_linux_monitor(&self) -> Result<Arc<crate::RemoteMonitor>, crate::RemoteFailure> {
        Ok(crate::RemoteMonitor::wrap(self.inner.linux_monitor()?))
    }
    pub async fn start_local_forward(
        &self,
        local_port: u16,
        remote_host: String,
        remote_port: u16,
    ) -> Result<Arc<crate::LocalTunnel>, crate::RemoteFailure> {
        Ok(Arc::new(crate::LocalTunnel {
            inner: self
                .inner
                .start_local_forward(local_port, remote_host, remote_port)
                .await?,
        }))
    }
    pub async fn start_socks5_forward(
        &self,
        local_port: u16,
    ) -> Result<Arc<crate::LocalTunnel>, crate::RemoteFailure> {
        Ok(Arc::new(crate::LocalTunnel {
            inner: self.inner.start_socks5_forward(local_port).await?,
        }))
    }
}

#[uniffi::export]
pub fn connect_advanced(
    request: ConnectionRequest,
    authentication: AuthenticationRequest,
    transport_only: bool,
    allow_interactive: bool,
    jump: Option<Arc<SshConnection>>,
) -> Result<Arc<SshConnection>, SshError> {
    connect_with_keepalive(
        request,
        authentication,
        transport_only,
        allow_interactive,
        jump,
        15,
    )
}

#[uniffi::export]
pub fn connect_with_keepalive(
    request: ConnectionRequest,
    authentication: AuthenticationRequest,
    transport_only: bool,
    allow_interactive: bool,
    jump: Option<Arc<SshConnection>>,
    keepalive_seconds: u32,
) -> Result<Arc<SshConnection>, SshError> {
    connect_internal(
        request,
        authentication,
        transport_only,
        allow_interactive,
        jump,
        keepalive_seconds,
        None,
    )
}

#[uniffi::export]
impl SshConnection {
    pub fn open_sibling(
        &self,
        request: ConnectionRequest,
        authentication: AuthenticationRequest,
        allow_interactive: bool,
        keepalive_seconds: u32,
    ) -> Result<Arc<Self>, SshError> {
        connect_internal(
            request,
            authentication,
            false,
            allow_interactive,
            None,
            keepalive_seconds,
            Some(&self.inner),
        )
    }
}

fn connect_internal(
    request: ConnectionRequest,
    authentication: AuthenticationRequest,
    transport_only: bool,
    allow_interactive: bool,
    jump: Option<Arc<SshConnection>>,
    keepalive_seconds: u32,
    sibling: Option<&core::SshSession>,
) -> Result<Arc<SshConnection>, SshError> {
    let auth = match authentication {
        AuthenticationRequest::KeyboardInteractive => core::Authentication::KeyboardInteractive,
        AuthenticationRequest::Agent {
            socket_path,
            fingerprint,
        } => core::Authentication::Agent {
            socket_path,
            fingerprint,
        },
        AuthenticationRequest::Password { password } => {
            core::Authentication::Password(Zeroizing::new(password))
        }
        AuthenticationRequest::Ed25519 {
            private_key,
            passphrase,
        } => core::Authentication::Ed25519 {
            private_key: Zeroizing::new(private_key),
            passphrase: passphrase.map(Zeroizing::new),
        },
    };
    let mut options = core::ConnectionOptions::new(request.host, request.port, request.username);
    options.trusted_fingerprint = request.trusted_fingerprint;
    options.size = core::TerminalSize::new(request.columns, request.rows)?;
    options.timeout = Duration::from_secs(request.timeout_seconds.into());
    options.mode = if transport_only {
        core::SessionMode::Transport
    } else {
        core::SessionMode::Terminal
    };
    options.allow_interactive = allow_interactive;
    options.keepalive = match keepalive_seconds {
        0 => None,
        15 | 30 | 60 | 120 => Some(Duration::from_secs(keepalive_seconds.into())),
        _ => Some(Duration::from_secs(15)),
    };
    let session = match (jump, sibling) {
        (Some(parent), _) => core::SshSession::start_via(options, auth, parent.inner.clone())?,
        (None, Some(source)) => source.start_reusing(options, auth)?,
        (None, None) => core::SshSession::start(options, auth)?,
    };
    Ok(Arc::new(SshConnection {
        inner: Arc::new(session),
    }))
}
