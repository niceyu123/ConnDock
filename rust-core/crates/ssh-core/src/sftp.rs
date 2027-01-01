use crate::RemoteError;
use crate::remote::{AbortOnDrop, REQUEST_TIMEOUT, RemoteContext, checked, on_runtime};
use russh_sftp::client::{Config, RawSftpSession, error::Error as SftpError, rawsession::Limits};
use russh_sftp::protocol::{FileAttributes, FileType, OpenFlags, Packet, StatusCode};
use std::collections::VecDeque;
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::{Mutex, OwnedSemaphorePermit, watch};

pub const TRANSFER_CHUNK_BYTES: usize = 256 * 1024;
const DEFAULT_SFTP_PACKET_BYTES: usize = 64 * 1024;
const PIPELINE_WINDOW_BYTES: usize = 2 * 1024 * 1024;
const MAX_PIPELINE_REQUESTS: usize = 16;
const LOCAL_MAX_PACKET_LEN: u32 = 256 * 1024;

fn read_payload_size(read_len: Option<u64>, packet_len: Option<u64>) -> usize {
    // DATA contains type, request id and string length. Only the server's
    // whole-packet limit also counts the four-byte length prefix.
    let unlimited_if_zero = |limit: Option<u64>| limit.filter(|n| *n != 0).unwrap_or(u64::MAX);
    (TRANSFER_CHUNK_BYTES as u64)
        .min(u64::from(LOCAL_MAX_PACKET_LEN.saturating_sub(9)))
        .min(unlimited_if_zero(read_len))
        .min(unlimited_if_zero(packet_len).saturating_sub(13)) as usize
}

fn transfer_sizes(
    limits: Option<Limits>,
    handle_len: usize,
) -> Result<(usize, usize), RemoteError> {
    let Some(limits) = limits else {
        return Ok((DEFAULT_SFTP_PACKET_BYTES, DEFAULT_SFTP_PACKET_BYTES));
    };
    let read_size = read_payload_size(limits.read_len, limits.packet_len);
    if read_size == 0 {
        return Err(RemoteError::Unsupported);
    }
    // SSH_FXP_WRITE: length, type, id, handle string, offset, data length.
    let overhead = 4 + 1 + 4 + 4 + handle_len as u64 + 8 + 4;
    let write_size = (TRANSFER_CHUNK_BYTES as u64)
        .min(limits.write_len.unwrap_or(u64::MAX))
        .min(
            limits
                .packet_len
                .unwrap_or(u64::MAX)
                .saturating_sub(overhead),
        ) as usize;
    Ok((read_size, write_size))
}

fn pipeline_depth(chunk_size: usize) -> usize {
    (PIPELINE_WINDOW_BYTES / chunk_size.max(1)).clamp(4, MAX_PIPELINE_REQUESTS)
}
pub const MAX_DIRECTORY_ENTRIES: usize = 10_000;
const MAX_AUTHORIZED_DIRECTORY_ENTRIES: usize = 512;
const MAX_AUTHORIZED_PATH_BYTES: usize = 4096;
const MAX_AUTHORIZED_ROOTS: usize = 32;

fn sensitive_segment(segment: &str) -> bool {
    let lower = segment.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        ".ssh"
            | ".aws"
            | ".gnupg"
            | ".kube"
            | ".azure"
            | ".credentials"
            | ".docker"
            | ".netrc"
            | ".npmrc"
            | ".pypirc"
            | ".git-credentials"
            | "credentials"
            | "credentials.json"
            | "application_default_credentials.json"
            | "id_rsa"
            | "id_ed25519"
            | "authorized_keys"
    ) || lower == ".env"
        || lower.starts_with(".env.")
}

fn normalize_authorized_path(path: &str) -> Result<String, RemoteError> {
    if !path.starts_with('/')
        || path.len() > MAX_AUTHORIZED_PATH_BYTES
        || crate::exec::has_hidden_control(path, false)
    {
        return Err(RemoteError::InvalidPath);
    }
    let mut parts = Vec::new();
    for part in path.split('/') {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." || part.len() > 1024 || sensitive_segment(part) {
            return Err(RemoteError::InvalidPath);
        }
        parts.push(part);
    }
    let normalized = format!("/{}", parts.join("/"));
    if [
        "/proc",
        "/sys",
        "/dev",
        "/etc/ssh",
        "/private/etc/ssh",
        "/etc/ssl/private",
        "/private/etc/ssl/private",
    ]
    .iter()
    .any(|root| path_within(&normalized, root))
        || parts.windows(2).any(|pair| {
            pair[0].eq_ignore_ascii_case(".config") && pair[1].eq_ignore_ascii_case("gcloud")
        })
    {
        return Err(RemoteError::InvalidPath);
    }
    Ok(normalized)
}

fn path_within(path: &str, root: &str) -> bool {
    root == "/"
        || path == root
        || path
            .strip_prefix(root)
            .is_some_and(|tail| tail.starts_with('/'))
}

fn is_authorized_directory(path: &str, canonical: &str, roots: &[(String, String)]) -> bool {
    roots.iter().any(|(lexical_root, canonical_root)| {
        lexical_root == canonical_root
            && path_within(path, lexical_root)
            && path_within(canonical, canonical_root)
    })
}

pub fn validate_remote_path(path: &str) -> Result<(), RemoteError> {
    if path.is_empty() || path.len() > 16_384 || path.contains('\0') {
        return Err(RemoteError::InvalidPath);
    }
    Ok(())
}

pub fn join_remote_name(directory: &str, name: &str) -> Result<String, RemoteError> {
    validate_remote_path(directory)?;
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.len() > 1024
        || name.contains(['/', '\0'])
    {
        return Err(RemoteError::InvalidPath);
    }
    let joined = format!("{}/{}", directory.trim_end_matches('/'), name);
    validate_remote_path(&joined)?;
    Ok(joined)
}

fn advance_offset(offset: u64, count: usize) -> Result<u64, RemoteError> {
    if count > TRANSFER_CHUNK_BYTES {
        return Err(RemoteError::InvalidTransfer);
    }
    offset
        .checked_add(count as u64)
        .ok_or(RemoteError::InvalidTransfer)
}

fn mapped(error: SftpError) -> RemoteError {
    match error {
        SftpError::Status(status) => match status.status_code {
            StatusCode::NoSuchFile => RemoteError::NotFound,
            StatusCode::PermissionDenied => RemoteError::PermissionDenied,
            StatusCode::OpUnsupported => RemoteError::Unsupported,
            StatusCode::NoConnection | StatusCode::ConnectionLost => RemoteError::ConnectionLost,
            _ => RemoteError::RemoteFailure,
        },
        SftpError::Timeout => RemoteError::Timeout,
        SftpError::IO(_) | SftpError::UnexpectedBehavior(_) => RemoteError::ConnectionLost,
        _ => RemoteError::RemoteFailure,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RemoteFileKind {
    Directory,
    Regular,
    Symlink,
    Other,
}
#[derive(Clone, Debug)]
pub struct RemoteEntry {
    pub name: String,
    pub kind: RemoteFileKind,
    pub size: Option<u64>,
    pub modified_seconds: Option<u32>,
    pub permissions: Option<u32>,
    pub uid: Option<u32>,
    pub gid: Option<u32>,
    pub owner_name: Option<String>,
    pub group_name: Option<String>,
}
// Some SFTP v3 servers include display names in a Unix-style longname.
fn directory_owner_names(longname: &str) -> (Option<String>, Option<String>) {
    let mut fields = longname.split_whitespace();
    let Some(mode) = fields.next() else {
        return (None, None);
    };
    let mode = mode.as_bytes();
    if mode.len() != 10
        || !b"-dlbcps".contains(&mode[0])
        || !mode[1..].iter().all(|byte| b"rwxstST-".contains(byte))
        || fields
            .next()
            .and_then(|field| field.parse::<u64>().ok())
            .is_none()
    {
        return (None, None);
    }
    let user = fields.next();
    let group = fields.next();
    if fields
        .next()
        .and_then(|field| field.parse::<u64>().ok())
        .is_none()
    {
        return (None, None);
    }
    let display_name = |field: &str| {
        (field.len() <= 128
            && !field.chars().any(char::is_control)
            && !field.bytes().all(|byte| byte.is_ascii_digit()))
        .then(|| field.to_owned())
    };
    (user.and_then(display_name), group.and_then(display_name))
}

#[derive(Clone, Debug)]
pub struct RemoteDirectory {
    pub path: String,
    pub entries: Vec<RemoteEntry>,
}

// Only direct-asset directory browsers opt into this per-transport cache.
// Transfers, tree navigation and MCP use their own negotiated channels.
pub(crate) type BrowserCache = Arc<Mutex<std::sync::Weak<BrowserWire>>>;

pub(crate) struct BrowserWire {
    raw: Arc<RawSftpSession>,
    posix_rename: bool,
    read_size: usize,
    limits: Option<Limits>,
    healthy: AtomicBool,
    _permit: Option<OwnedSemaphorePermit>,
}

impl Drop for BrowserWire {
    fn drop(&mut self) {
        let _ = self.raw.close_session();
    }
}

struct ClientInner {
    raw: Arc<RawSftpSession>,
    context: RemoteContext,
    cancelled: watch::Sender<bool>,
    posix_rename: bool,
    read_size: usize,
    limits: Option<Limits>,
    wire: std::sync::Mutex<Option<Arc<BrowserWire>>>,
}
impl ClientInner {
    fn close(&self) {
        self.cancelled.send_replace(true);
        self.wire.lock().unwrap_or_else(|e| e.into_inner()).take();
    }
}
impl Drop for ClientInner {
    fn drop(&mut self) {
        self.close();
    }
}

#[derive(Clone)]
pub struct SftpClient(Arc<ClientInner>);

struct HandleLease {
    raw: Arc<RawSftpSession>,
    handle: Option<String>,
}
impl HandleLease {
    fn new(raw: Arc<RawSftpSession>, handle: String) -> Self {
        Self {
            raw,
            handle: Some(handle),
        }
    }
}
impl Drop for HandleLease {
    fn drop(&mut self) {
        if let Some(handle) = self.handle.take() {
            let raw = self.raw.clone();
            if let Ok(runtime) = crate::session::runtime() {
                runtime.spawn(async move {
                    let _ = tokio::time::timeout(Duration::from_secs(5), raw.close(handle)).await;
                });
            }
        }
    }
}

// An aborted operation invalidates this browser, not the other tabs' leases.
struct CloseBrowserOnAbort(Option<SftpClient>);
impl Drop for CloseBrowserOnAbort {
    fn drop(&mut self) {
        if let Some(client) = self.0.take() {
            client.close();
        }
    }
}

impl crate::SshSession {
    pub async fn open_asset_browser(
        &self,
        cancellation: crate::RemoteCancellation,
    ) -> Result<SftpClient, RemoteError> {
        let context = self.remote_context()?;
        let cache = self.browser_cache()?;
        cancellation
            .run(async move {
                let mut slot = cache.lock().await;
                if *context.cancelled.borrow() {
                    return Err(RemoteError::ConnectionLost);
                }
                let wire = match slot
                    .upgrade()
                    .filter(|wire| wire.healthy.load(Ordering::Acquire))
                {
                    Some(wire) => wire,
                    None => {
                        let wire = SftpClient::open_wire(&context, false).await?;
                        *slot = Arc::downgrade(&wire);
                        wire
                    }
                };
                SftpClient::bind(context, wire)
            })
            .await
    }

    pub async fn open_sftp(&self) -> Result<SftpClient, RemoteError> {
        let context = self.remote_context()?;
        on_runtime(async move { SftpClient::open_with_limits(context, false).await }).await
    }
    pub async fn open_sftp_cancellable(
        &self,
        cancellation: crate::RemoteCancellation,
    ) -> Result<SftpClient, RemoteError> {
        let context = self.remote_context()?;
        cancellation
            .run(async move { SftpClient::open_with_limits(context, false).await })
            .await
    }
}

impl SftpClient {
    async fn open_with_limits(
        context: RemoteContext,
        fetch_limits: bool,
    ) -> Result<Self, RemoteError> {
        let wire = Self::open_wire(&context, fetch_limits).await?;
        Self::bind(context, wire)
    }

    async fn open_wire(
        context: &RemoteContext,
        fetch_limits: bool,
    ) -> Result<Arc<BrowserWire>, RemoteError> {
        let (_cancelled, local) = watch::channel(false);
        let mut lease = checked(
            context.cancelled.clone(),
            local.clone(),
            context.open_channel(),
        )
        .await?;
        let channel = lease.channel.as_mut().ok_or(RemoteError::RemoteFailure)?;
        checked(context.cancelled.clone(), local.clone(), async {
            channel
                .request_subsystem(true, "sftp")
                .await
                .map_err(|_| RemoteError::Unsupported)?;
            loop {
                match channel.wait().await {
                    Some(russh::ChannelMsg::Success) => return Ok(()),
                    Some(russh::ChannelMsg::WindowAdjusted { .. }) => {}
                    _ => return Err(RemoteError::Unsupported),
                }
            }
        })
        .await?;
        let stream = lease
            .channel
            .take()
            .ok_or(RemoteError::RemoteFailure)?
            .into_stream();
        let mut raw = RawSftpSession::new_with_config(
            stream,
            Config {
                max_packet_len: LOCAL_MAX_PACKET_LEN,
                max_concurrent_reads: MAX_PIPELINE_REQUESTS,
                max_concurrent_writes: MAX_PIPELINE_REQUESTS,
                request_timeout_secs: 30,
                ..Default::default()
            },
        );
        let version = checked(context.cancelled.clone(), local.clone(), async {
            raw.init().await.map_err(mapped)
        })
        .await?;
        if version.version != 3 {
            return Err(RemoteError::Unsupported);
        }
        let posix_rename = version
            .extensions
            .get("posix-rename@openssh.com")
            .is_some_and(|v| v == "1");
        let limits = if fetch_limits
            && version
                .extensions
                .get("limits@openssh.com")
                .is_some_and(|v| v == "1")
        {
            match checked(context.cancelled.clone(), local.clone(), async {
                raw.limits().await.map(Limits::from).map_err(mapped)
            })
            .await
            {
                Ok(limits) => Some(limits),
                Err(RemoteError::Unsupported) => None,
                Err(error) => return Err(error),
            }
        } else {
            None
        };
        let (read_size, _) = transfer_sizes(limits, 0)?;
        if let Some(limits) = limits {
            raw.set_limits(limits);
        }
        Ok(Arc::new(BrowserWire {
            raw: Arc::new(raw),
            posix_rename,
            read_size,
            limits,
            healthy: AtomicBool::new(true),
            _permit: lease.permit.take(),
        }))
    }

    fn bind(context: RemoteContext, wire: Arc<BrowserWire>) -> Result<Self, RemoteError> {
        let (cancelled, local) = watch::channel(false);
        let inner = Arc::new(ClientInner {
            raw: wire.raw.clone(),
            context: context.clone(),
            cancelled,
            posix_rename: wire.posix_rename,
            read_size: wire.read_size,
            limits: wire.limits,
            wire: std::sync::Mutex::new(Some(wire)),
        });
        let weak = Arc::downgrade(&inner);
        let mut connection_end = context.cancelled;
        let mut local_end = local;
        crate::session::runtime().map_err(|_| RemoteError::RemoteFailure)?.spawn(async move {
            tokio::select! { _ = connection_end.wait_for(|v| *v) => {}, _ = local_end.wait_for(|v| *v) => {} }
            if let Some(client) = weak.upgrade() { client.close(); }
        });
        Ok(Self(inner))
    }

    async fn request<T>(
        &self,
        future: impl std::future::Future<Output = Result<T, SftpError>>,
    ) -> Result<T, RemoteError> {
        checked(
            self.0.context.cancelled.clone(),
            self.0.cancelled.subscribe(),
            async { future.await.map_err(mapped) },
        )
        .await
    }

    pub fn close(&self) {
        self.0.close();
    }

    /// MCP browsing uses an explicit path whitelist and a separate cancellation
    /// handle. The server's REALPATH response is checked before opening a handle.
    /// Callers must grant canonical absolute directories: a root or any of its
    /// components resolving through a symlink to a different path is denied.
    pub async fn list_authorized_directory(
        &self,
        path: String,
        allowed_roots: Vec<String>,
        operation: crate::RemoteCancellation,
    ) -> Result<RemoteDirectory, RemoteError> {
        let path = normalize_authorized_path(&path)?;
        if allowed_roots.is_empty() || allowed_roots.len() > MAX_AUTHORIZED_ROOTS {
            return Err(RemoteError::PermissionDenied);
        }
        let roots = allowed_roots
            .iter()
            .map(|root| normalize_authorized_path(root))
            .collect::<Result<Vec<_>, _>>()?;
        if !roots.iter().any(|root| path_within(&path, root)) {
            return Err(RemoteError::PermissionDenied);
        }
        let client = self.clone();
        operation
            .run(async move {
                tokio::time::timeout(REQUEST_TIMEOUT, async {
                    let mut abort = CloseBrowserOnAbort(Some(client.clone()));
                    let result = async {
                        let mut resolved = Vec::with_capacity(roots.len());
                        for root in roots {
                            if path_within(&path, &root) {
                                let canonical = client.canonical_authorized_path(&root).await?;
                                if canonical != root {
                                    return Err(RemoteError::PermissionDenied);
                                }
                                resolved.push((root, canonical));
                            }
                        }
                        client
                            .list_directory_inner(
                                path,
                                MAX_AUTHORIZED_DIRECTORY_ENTRIES,
                                Some(resolved),
                            )
                            .await
                    }
                    .await;
                    if !matches!(
                        result,
                        Err(RemoteError::Timeout
                            | RemoteError::Cancelled
                            | RemoteError::ConnectionLost)
                    ) {
                        abort.0.take();
                    }
                    result
                })
                .await
                .map_err(|_| RemoteError::Timeout)?
            })
            .await
    }

    async fn canonical_authorized_path(&self, path: &str) -> Result<String, RemoteError> {
        let names = self.request(self.0.raw.realpath(path)).await?;
        if names.files.len() != 1 {
            return Err(RemoteError::MalformedData);
        }
        let canonical = normalize_authorized_path(&names.files[0].filename)?;
        if canonical != names.files[0].filename {
            return Err(RemoteError::MalformedData);
        }
        Ok(canonical)
    }

    pub async fn list_directory(&self, path: String) -> Result<RemoteDirectory, RemoteError> {
        validate_remote_path(&path)?;
        let client = self.clone();
        on_runtime(async move {
            client
                .list_directory_inner(path, MAX_DIRECTORY_ENTRIES, None)
                .await
        })
        .await
    }

    async fn open_directory_handle(&self, path: String) -> Result<HandleLease, RemoteError> {
        let raw = self.0.raw.clone();
        checked(
            self.0.context.cancelled.clone(),
            self.0.cancelled.subscribe(),
            async move {
                tokio::spawn(async move {
                    let handle = raw.opendir(path).await.map_err(mapped)?.handle;
                    Ok(HandleLease::new(raw, handle))
                })
                .await
                .map_err(|_| RemoteError::Cancelled)?
            },
        )
        .await
    }

    async fn list_directory_inner(
        &self,
        requested_path: String,
        limit: usize,
        authorization: Option<Vec<(String, String)>>,
    ) -> Result<RemoteDirectory, RemoteError> {
        let client = self.clone();
        let mut abort = CloseBrowserOnAbort(Some(client.clone()));
        let result = async {
            let raw = &client.0.raw;
            let names = client.request(raw.realpath(requested_path.clone())).await?;
            if names.files.len() != 1 {
                return Err(RemoteError::MalformedData);
            }
            let path = names
                .files
                .first()
                .ok_or(RemoteError::MalformedData)?
                .filename
                .clone();
            validate_remote_path(&path)?;
            if let Some(roots) = &authorization {
                let canonical = normalize_authorized_path(&path)?;
                if canonical != path || !is_authorized_directory(&requested_path, &canonical, roots)
                {
                    return Err(RemoteError::PermissionDenied);
                }
            }
            // A cancelled tab must still drain an in-flight OPENDIR reply:
            // the wire may remain open in another tab. A detached late
            // HandleLease sends CLOSE even if its original caller is gone.
            let mut lease = client.open_directory_handle(path.clone()).await?;
            let handle = lease.handle.clone().ok_or(RemoteError::MalformedData)?;
            let result = async {
                if authorization.is_some() && client.canonical_authorized_path(&path).await? != path
                {
                    return Err(RemoteError::PermissionDenied);
                }
                let mut entries = Vec::new();
                // A typical directory fits in one NAME reply followed by EOF.
                // Queue the next READDIR on the same handle, bounded to two
                // requests. Consume in request order and drain both before CLOSE.
                // The separately authorized MCP reader stays strictly serial.
                let read = || async {
                    match raw.readdir(handle.clone()).await {
                        Ok(names) => Ok(Some(names)),
                        Err(SftpError::Status(status)) if status.status_code == StatusCode::Eof => {
                            Ok(None)
                        }
                        Err(error) => Err(mapped(error)),
                    }
                };
                let mut pending = None;
                loop {
                    let batch = if let Some(next) = pending.take() {
                        next
                    } else {
                        checked(
                            client.0.context.cancelled.clone(),
                            client.0.cancelled.subscribe(),
                            async {
                                if authorization.is_some() {
                                    return read().await;
                                }
                                let (first, second) = tokio::join!(biased; read(), read());
                                let first = first?;
                                let second = second?;
                                if first.is_none() && second.is_some() {
                                    return Err(RemoteError::MalformedData);
                                }
                                pending = Some(second);
                                Ok(first)
                            },
                        )
                        .await?
                    };
                    match batch {
                        Some(names) => {
                            if names.files.is_empty() {
                                return Err(RemoteError::MalformedData);
                            }
                            for file in names.files {
                                if file.filename == "." || file.filename == ".." {
                                    continue;
                                }
                                let joined = join_remote_name(&path, &file.filename)?;
                                // Metadata for sensitive/hidden-control paths is omitted;
                                // following any returned symlink still needs full authorization.
                                if authorization.is_some()
                                    && normalize_authorized_path(&joined).is_err()
                                {
                                    continue;
                                }
                                if entries.len() >= limit {
                                    return Err(RemoteError::DirectoryTooLarge);
                                }
                                let kind = match file.attrs.file_type() {
                                    FileType::Dir => RemoteFileKind::Directory,
                                    FileType::File => RemoteFileKind::Regular,
                                    FileType::Symlink => RemoteFileKind::Symlink,
                                    FileType::Other => RemoteFileKind::Other,
                                };
                                let (owner_name, group_name) =
                                    directory_owner_names(&file.longname);
                                entries.push(RemoteEntry {
                                    name: file.filename,
                                    kind,
                                    size: file.attrs.size,
                                    modified_seconds: file.attrs.mtime,
                                    permissions: file.attrs.permissions,
                                    uid: file.attrs.uid,
                                    gid: file.attrs.gid,
                                    owner_name,
                                    group_name,
                                });
                            }
                        }
                        None => break,
                    }
                }
                if authorization.is_some() && client.canonical_authorized_path(&path).await? != path
                {
                    return Err(RemoteError::PermissionDenied);
                }
                Ok::<_, RemoteError>(entries)
            }
            .await;
            let close = client.request(raw.close(handle)).await;
            if close.is_ok() {
                lease.handle.take();
            }
            let mut entries = result?;
            close?;
            // The browser applies localized sorting. Keep deterministic ordering for MCP.
            if authorization.is_some() {
                entries.sort_by_cached_key(|entry| {
                    (
                        entry.kind != RemoteFileKind::Directory,
                        entry.name.to_lowercase(),
                    )
                });
            }
            Ok(RemoteDirectory { path, entries })
        }
        .await;
        if matches!(
            result,
            Err(RemoteError::ConnectionLost | RemoteError::Timeout | RemoteError::NotConnected)
        ) && let Some(wire) = client
            .0
            .wire
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
        {
            wire.healthy.store(false, Ordering::Release);
        }
        if matches!(
            result,
            Ok(_)
                | Err(RemoteError::PermissionDenied
                    | RemoteError::InvalidPath
                    | RemoteError::NotFound
                    | RemoteError::DirectoryTooLarge)
        ) {
            abort.0.take();
        }
        result
    }

    pub async fn create_directory(&self, path: String) -> Result<(), RemoteError> {
        validate_remote_path(&path)?;
        let client = self.clone();
        on_runtime(async move {
            client.ensure_absent(&path).await?;
            client
                .request(client.0.raw.mkdir(
                    path,
                    FileAttributes {
                        permissions: Some(0o755),
                        ..Default::default()
                    },
                ))
                .await
                .map(|_| ())
        })
        .await
    }
    async fn ensure_absent(&self, path: &str) -> Result<(), RemoteError> {
        match self.request(self.0.raw.lstat(path)).await {
            Ok(_) => Err(RemoteError::AlreadyExists),
            Err(RemoteError::NotFound) => Ok(()),
            Err(error) => Err(error),
        }
    }
    pub async fn rename(&self, source: String, destination: String) -> Result<(), RemoteError> {
        validate_remote_path(&source)?;
        validate_remote_path(&destination)?;
        let client = self.clone();
        on_runtime(async move {
            client.ensure_absent(&destination).await?;
            client
                .request(client.0.raw.rename(source, destination))
                .await
                .map(|_| ())
        })
        .await
    }
    pub async fn remove(&self, path: String) -> Result<(), RemoteError> {
        validate_remote_path(&path)?;
        if path == "/" || path == "." || path == ".." {
            return Err(RemoteError::InvalidPath);
        }
        let client = self.clone();
        on_runtime(async move {
            let attrs = client
                .request(client.0.raw.lstat(path.clone()))
                .await?
                .attrs;
            if attrs.file_type().is_dir() {
                client.request(client.0.raw.rmdir(path)).await?;
            } else {
                client.request(client.0.raw.remove(path)).await?;
            }
            Ok(())
        })
        .await
    }
    pub async fn set_permissions(&self, path: String, permissions: u32) -> Result<(), RemoteError> {
        validate_remote_path(&path)?;
        let mode = permissions & 0o7777;
        let client = self.clone();
        on_runtime(async move {
            client
                .request(client.0.raw.setstat(
                    path,
                    FileAttributes {
                        permissions: Some(mode),
                        ..Default::default()
                    },
                ))
                .await
                .map(|_| ())
        })
        .await
    }

    pub async fn open_reader(&self, path: String) -> Result<SftpFile, RemoteError> {
        validate_remote_path(&path)?;
        let context = self.0.context.clone();
        on_runtime(async move {
            let client = Self::open_with_limits(context, true).await?;
            let handle = client
                .request(
                    client
                        .0
                        .raw
                        .open(path.clone(), OpenFlags::READ, FileAttributes::empty()),
                )
                .await?
                .handle;
            let attrs = client
                .request(client.0.raw.fstat(handle.clone()))
                .await?
                .attrs;
            if attrs.permissions.is_some() && attrs.file_type() != FileType::File {
                return Err(RemoteError::InvalidTransfer);
            }
            Ok(SftpFile::new(client, handle, path, None, false, attrs.size))
        })
        .await
    }
    pub async fn open_writer(
        &self,
        path: String,
        size: u64,
        overwrite: bool,
    ) -> Result<SftpFile, RemoteError> {
        validate_remote_path(&path)?;
        let context = self.0.context.clone();
        on_runtime(async move {
            let client = Self::open_with_limits(context, true).await?;
            if transfer_sizes(client.0.limits, 0)?.1 == 0 {
                return Err(RemoteError::Unsupported);
            }
            let preserved = match client.request(client.0.raw.lstat(path.clone())).await {
                Ok(attrs) => {
                    if !overwrite {
                        return Err(RemoteError::AlreadyExists);
                    }
                    if attrs.attrs.file_type() != FileType::File {
                        return Err(RemoteError::InvalidTransfer);
                    }
                    if attrs.attrs.permissions.is_none()
                        || attrs.attrs.uid.is_none()
                        || attrs.attrs.gid.is_none()
                    {
                        return Err(RemoteError::Unsupported);
                    }
                    Some(FileAttributes {
                        permissions: attrs.attrs.permissions.map(|mode| mode & 0o777),
                        uid: attrs.attrs.uid,
                        gid: attrs.attrs.gid,
                        ..Default::default()
                    })
                }
                Err(RemoteError::NotFound) => None,
                Err(error) => return Err(error),
            };
            if overwrite && !client.0.posix_rename {
                return Err(RemoteError::Unsupported);
            }
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let nonce = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|_| RemoteError::RemoteFailure)?
                .as_nanos();
            let parent = path
                .rsplit_once('/')
                .map(|(parent, _)| if parent.is_empty() { "/" } else { parent })
                .unwrap_or(".");
            let temporary = join_remote_name(
                parent,
                &format!(
                    ".conndock-{nonce:x}-{:x}.part",
                    NEXT.fetch_add(1, Ordering::Relaxed)
                ),
            )?;
            let handle = client
                .request(client.0.raw.open(
                    temporary.clone(),
                    OpenFlags::CREATE | OpenFlags::EXCLUDE | OpenFlags::WRITE,
                    FileAttributes {
                        permissions: Some(0o600),
                        ..Default::default()
                    },
                ))
                .await?
                .handle;
            let mut file =
                SftpFile::new(client, handle, path, Some(temporary), overwrite, Some(size));
            if let Some(inner) = Arc::get_mut(&mut file.0) {
                inner.preserved = preserved;
            }
            Ok(file)
        })
        .await
    }
}

struct PendingRead {
    requested_len: usize,
    task: tokio::task::JoinHandle<Result<Vec<u8>, RemoteError>>,
}

struct TransferState {
    offset: u64,
    next_read_offset: u64,
    read_chunk_size: usize,
    read_eof_issued: bool,
    in_flight_reads: VecDeque<PendingRead>,
    write_tail: Vec<u8>,
    in_flight_writes: VecDeque<tokio::task::JoinHandle<Result<(), RemoteError>>>,
}

impl TransferState {
    fn new(read_chunk_size: usize) -> Self {
        Self {
            offset: 0,
            next_read_offset: 0,
            read_chunk_size: read_chunk_size.max(1),
            read_eof_issued: false,
            in_flight_reads: VecDeque::new(),
            write_tail: Vec::new(),
            in_flight_writes: VecDeque::new(),
        }
    }

    fn reset_after_short_read(&mut self, next: u64, received: usize) {
        self.abort_reads();
        self.next_read_offset = next;
        self.read_eof_issued = false;
        self.read_chunk_size = self.read_chunk_size.min(received.max(16 * 1024));
    }

    fn abort_reads(&mut self) {
        while let Some(pending) = self.in_flight_reads.pop_front() {
            pending.task.abort();
        }
    }

    // Keep a short non-final remainder for the next call instead of sending
    // an extra tiny WRITE per 256 KiB input. offset counts accepted bytes.
    fn write_payloads(
        &mut self,
        mut bytes: Vec<u8>,
        size: usize,
        last: bool,
    ) -> impl Iterator<Item = Vec<u8>> + use<> {
        if !self.write_tail.is_empty() {
            let mut combined = std::mem::take(&mut self.write_tail);
            combined.extend_from_slice(&bytes);
            bytes = combined;
        }
        let remainder = bytes.len() % size;
        if !last && bytes.len() > size && remainder != 0 {
            self.write_tail = bytes.split_off(bytes.len() - remainder);
        }
        let mut offset = 0;
        std::iter::from_fn(move || {
            if offset == bytes.len() {
                return None;
            }
            if bytes.len() <= size {
                return Some(std::mem::take(&mut bytes));
            }
            let start = offset;
            offset = (offset + size).min(bytes.len());
            Some(bytes[start..offset].to_vec())
        })
    }

    fn abort_writes(&mut self) {
        while let Some(task) = self.in_flight_writes.pop_front() {
            task.abort();
        }
    }
}

struct FileInner {
    client: SftpClient,
    handle: String,
    destination: String,
    temporary: Option<String>,
    overwrite: bool,
    size: Option<u64>,
    state: Arc<Mutex<TransferState>>,
    closed: AtomicBool,
    committed: AtomicBool,
    committing: AtomicBool,
    preserved: Option<FileAttributes>,
    cancelled: watch::Sender<bool>,
}
impl Drop for FileInner {
    fn drop(&mut self) {
        self.cancelled.send_replace(true);
        if let Ok(mut guard) = self.state.try_lock() {
            guard.abort_reads();
            guard.abort_writes();
        }
        let state = self.state.clone();
        let client = self.client.clone();
        let handle = (!self.closed.load(Ordering::Acquire)).then(|| self.handle.clone());
        let temporary = if self.committed.load(Ordering::Acquire) {
            None
        } else {
            self.temporary.clone()
        };
        if let Ok(runtime) = crate::session::runtime() {
            runtime.spawn(async move {
                {
                    let mut guard = state.lock().await;
                    guard.abort_reads();
                    guard.abort_writes();
                }
                let _ = tokio::time::timeout(Duration::from_secs(5), async {
                    if let Some(handle) = handle {
                        let _ = client.0.raw.close(handle).await;
                    }
                    if let Some(path) = temporary {
                        let _ = client.0.raw.remove(path).await;
                    }
                })
                .await;
                client.close();
            });
        }
    }
}
#[derive(Clone)]
pub struct SftpFile(Arc<FileInner>);
// Keep this guard on the caller side of on_runtime: the caller can disappear
// even after the worker advanced the offset but before it received the result.
struct CancelIncomplete<'a>(Option<&'a SftpFile>);
impl Drop for CancelIncomplete<'_> {
    fn drop(&mut self) {
        if let Some(file) = self.0 {
            file.cancel();
        }
    }
}
impl SftpFile {
    async fn run_transfer<T: Send + 'static>(
        &self,
        operation: impl Future<Output = Result<T, RemoteError>> + Send + 'static,
    ) -> Result<T, RemoteError> {
        let mut guard = CancelIncomplete(Some(self));
        let result = on_runtime(operation).await;
        if result.is_ok() {
            guard.0 = None;
        }
        result
    }

    fn new(
        client: SftpClient,
        handle: String,
        destination: String,
        temporary: Option<String>,
        overwrite: bool,
        size: Option<u64>,
    ) -> Self {
        let (cancelled, _) = watch::channel(false);
        let read_chunk_size = client.0.read_size;
        Self(Arc::new(FileInner {
            client,
            handle,
            destination,
            temporary,
            overwrite,
            size,
            state: Arc::new(Mutex::new(TransferState::new(read_chunk_size))),
            closed: AtomicBool::new(false),
            committed: AtomicBool::new(false),
            committing: AtomicBool::new(false),
            preserved: None,
            cancelled,
        }))
    }
    pub fn size(&self) -> Option<u64> {
        self.0.size
    }
    pub fn cancel(&self) {
        if self.0.committing.load(Ordering::Acquire) {
            return;
        }
        self.0.cancelled.send_replace(true);
        if let Ok(mut guard) = self.0.state.try_lock() {
            guard.abort_reads();
            guard.abort_writes();
        }
    }
    fn check_not_cancelled(&self) -> Result<(), RemoteError> {
        if *self.0.client.0.context.cancelled.borrow() {
            return Err(RemoteError::ConnectionLost);
        }
        if *self.0.cancelled.borrow() {
            return Err(RemoteError::Cancelled);
        }
        Ok(())
    }
    async fn request<T>(
        &self,
        future: impl std::future::Future<Output = Result<T, SftpError>>,
    ) -> Result<T, RemoteError> {
        checked(
            self.0.client.0.context.cancelled.clone(),
            self.0.cancelled.subscribe(),
            async { future.await.map_err(mapped) },
        )
        .await
    }
    fn spawn_read(&self, offset: u64, len: usize) -> PendingRead {
        let raw = self.0.client.0.raw.clone();
        let handle = self.0.handle.clone();
        let session_cancelled = self.0.client.0.context.cancelled.clone();
        let local_cancelled = self.0.cancelled.subscribe();
        let task = tokio::spawn(async move {
            checked(session_cancelled, local_cancelled, async {
                match raw.read(handle, offset, len as u32).await {
                    Ok(data) => Ok(data.data),
                    Err(SftpError::Status(status)) if status.status_code == StatusCode::Eof => {
                        Ok(Vec::new())
                    }
                    Err(error) => Err(mapped(error)),
                }
            })
            .await
        });
        PendingRead {
            requested_len: len,
            task,
        }
    }
    fn refill_reads(&self, state: &mut TransferState) {
        let depth = if self.0.size.is_some() {
            pipeline_depth(state.read_chunk_size)
        } else {
            1
        };
        while !state.read_eof_issued && state.in_flight_reads.len() < depth {
            if let Some(total) = self.0.size {
                if state.next_read_offset >= total {
                    state.read_eof_issued = true;
                    break;
                }
                let remaining = (total - state.next_read_offset).min(state.read_chunk_size as u64);
                let len = remaining as usize;
                let offset = state.next_read_offset;
                state.next_read_offset += remaining;
                state
                    .in_flight_reads
                    .push_back(self.spawn_read(offset, len));
            } else {
                let offset = state.next_read_offset;
                let len = state.read_chunk_size;
                state
                    .in_flight_reads
                    .push_back(self.spawn_read(offset, len));
                break;
            }
        }
    }
    async fn await_task<T>(
        &self,
        task: tokio::task::JoinHandle<Result<T, RemoteError>>,
    ) -> Result<T, RemoteError> {
        let mut task = AbortOnDrop(task);
        let mut guard = CancelIncomplete(Some(self));
        let result = checked(
            self.0.client.0.context.cancelled.clone(),
            self.0.cancelled.subscribe(),
            async {
                (&mut task.0).await.unwrap_or_else(|_| {
                    if *self.0.cancelled.borrow() {
                        Err(RemoteError::Cancelled)
                    } else {
                        Err(RemoteError::ConnectionLost)
                    }
                })
            },
        )
        .await;
        if result.is_ok() {
            guard.0 = None;
        }
        result
    }
    pub async fn read_chunk(&self) -> Result<Vec<u8>, RemoteError> {
        let file = self.clone();
        self.run_transfer(async move {
            let mut state = file.0.state.lock().await;
            if file.0.closed.load(Ordering::Acquire) || file.0.temporary.is_some() {
                return Err(RemoteError::InvalidTransfer);
            }
            file.check_not_cancelled()?;
            file.refill_reads(&mut state);
            let Some(pending) = state.in_flight_reads.pop_front() else {
                return Ok(Vec::new());
            };
            let result = match file.await_task(pending.task).await {
                Ok(data) => data,
                Err(error) => {
                    state.abort_reads();
                    return Err(error);
                }
            };
            if result.len() > pending.requested_len {
                state.abort_reads();
                return Err(RemoteError::OutputLimit);
            }
            let next = advance_offset(state.offset, result.len())?;
            if file
                .0
                .size
                .is_some_and(|size| next > size || (result.is_empty() && next != size))
            {
                state.abort_reads();
                return Err(RemoteError::InvalidTransfer);
            }
            if !result.is_empty()
                && result.len() < pending.requested_len
                && file.0.size.is_none_or(|size| next < size)
            {
                // Server returned a smaller chunk than requested; reset speculative
                // offsets and adapt pipeline chunk size to match the server reply.
                state.reset_after_short_read(next, result.len());
            } else if file.0.size.is_none() {
                state.next_read_offset = next;
                if result.is_empty() {
                    state.read_eof_issued = true;
                }
            }
            state.offset = next;
            if !result.is_empty() {
                file.refill_reads(&mut state);
            }
            Ok(result)
        })
        .await
    }
    pub async fn write_chunk(&self, bytes: Vec<u8>) -> Result<(), RemoteError> {
        if bytes.is_empty() || bytes.len() > TRANSFER_CHUNK_BYTES {
            return Err(RemoteError::InvalidTransfer);
        }
        let file = self.clone();
        self.run_transfer(async move {
            let mut state = file.0.state.lock().await;
            if file.0.closed.load(Ordering::Acquire) || file.0.temporary.is_none() {
                return Err(RemoteError::InvalidTransfer);
            }
            file.check_not_cancelled()?;
            let next = advance_offset(state.offset, bytes.len())?;
            if file.0.size.is_some_and(|size| next > size) {
                return Err(RemoteError::InvalidTransfer);
            }
            // Surface any already-completed write failure promptly.
            while state
                .in_flight_writes
                .front()
                .is_some_and(tokio::task::JoinHandle::is_finished)
            {
                let finished = state.in_flight_writes.pop_front().unwrap();
                if let Err(error) = file.await_task(finished).await {
                    state.abort_writes();
                    return Err(error);
                }
            }
            let (_, write_size) = transfer_sizes(file.0.client.0.limits, file.0.handle.len())?;
            if write_size == 0 {
                return Err(RemoteError::Unsupported);
            }
            let depth = pipeline_depth(write_size);
            let mut offset = state.offset - state.write_tail.len() as u64;
            let last = file.0.size.is_none_or(|size| next == size);
            for payload in state.write_payloads(bytes, write_size, last) {
                while state.in_flight_writes.len() >= depth {
                    let oldest = state.in_flight_writes.pop_front().unwrap();
                    if let Err(error) = file.await_task(oldest).await {
                        state.abort_writes();
                        return Err(error);
                    }
                }
                file.check_not_cancelled()?;
                let raw = file.0.client.0.raw.clone();
                let handle = file.0.handle.clone();
                let session_cancelled = file.0.client.0.context.cancelled.clone();
                let local_cancelled = file.0.cancelled.subscribe();
                let chunk_offset = offset;
                offset += payload.len() as u64;
                let task = tokio::spawn(async move {
                    checked(session_cancelled, local_cancelled, async {
                        raw.write(handle, chunk_offset, payload)
                            .await
                            .map(|_| ())
                            .map_err(mapped)
                    })
                    .await
                });
                state.in_flight_writes.push_back(task);
            }
            state.offset = next;
            Ok(())
        })
        .await
    }
    pub async fn finish(&self) -> Result<(), RemoteError> {
        let file = self.clone();
        self.run_transfer(async move {
            let mut state = file.0.state.lock().await;
            file.check_not_cancelled()?;
            if file.0.closed.load(Ordering::Acquire)
                || !state.write_tail.is_empty()
                || file.0.size.is_some_and(|size| state.offset != size)
            {
                state.abort_reads();
                state.abort_writes();
                return Err(RemoteError::InvalidTransfer);
            }
            state.abort_reads();
            while let Some(pending) = state.in_flight_writes.pop_front() {
                if let Err(error) = file.await_task(pending).await {
                    state.abort_writes();
                    return Err(error);
                }
            }
            if let Some(attrs) = &file.0.preserved {
                file.request(
                    file.0
                        .client
                        .0
                        .raw
                        .fsetstat(file.0.handle.clone(), attrs.clone()),
                )
                .await?;
            }
            file.request(file.0.client.0.raw.close(file.0.handle.clone()))
                .await?;
            file.0.closed.store(true, Ordering::Release);
            if let Some(temporary) = &file.0.temporary {
                file.check_not_cancelled()?;
                if !file.0.overwrite {
                    let mut cancelled = file.0.cancelled.subscribe();
                    tokio::select! {
                        biased;
                        _ = cancelled.wait_for(|v| *v) => return Err(RemoteError::Cancelled),
                        result = file.0.client.ensure_absent(&file.0.destination) => result?,
                    }
                }
                file.0.committing.store(true, Ordering::Release);
                file.check_not_cancelled()?;
                let commit = async {
                    if file.0.overwrite {
                        let mut data = Vec::new();
                        for path in [temporary, &file.0.destination] {
                            data.extend_from_slice(&(path.len() as u32).to_be_bytes());
                            data.extend_from_slice(path.as_bytes());
                        }
                        let packet = file
                            .commit_request(
                                file.0
                                    .client
                                    .0
                                    .raw
                                    .extended("posix-rename@openssh.com", data),
                            )
                            .await?;
                        match packet {
                            Packet::Status(status) if status.status_code == StatusCode::Ok => {}
                            Packet::Status(status) => {
                                return Err(mapped(SftpError::Status(status)));
                            }
                            _ => return Err(RemoteError::MalformedData),
                        }
                    } else {
                        file.commit_request(
                            file.0
                                .client
                                .0
                                .raw
                                .rename(temporary.clone(), file.0.destination.clone()),
                        )
                        .await?;
                    }
                    Ok::<_, RemoteError>(())
                }
                .await;
                commit.map_err(|error| match error {
                    RemoteError::ConnectionLost | RemoteError::Timeout | RemoteError::Cancelled => {
                        RemoteError::CommitUnknown
                    }
                    other => other,
                })?;
            }
            file.0.committed.store(true, Ordering::Release);
            file.0.client.close();
            Ok(())
        })
        .await
    }

    async fn commit_request<T>(
        &self,
        future: impl std::future::Future<Output = Result<T, SftpError>>,
    ) -> Result<T, RemoteError> {
        let (_uncancellable, local) = watch::channel(false);
        checked(self.0.client.0.context.cancelled.clone(), local, async {
            future.await.map_err(mapped)
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn authorization_paths_reject_parent_traversal_sensitive_segments_and_controls() {
        assert_eq!(
            normalize_authorized_path("/srv//app/./logs/"),
            Ok("/srv/app/logs".into())
        );
        for path in [
            "",
            "relative",
            "/srv/../etc",
            "/srv/a\0b",
            "/srv/a\nb",
            "/srv/a\u{202e}",
            "/home/u/.ssh",
            "/home/u/.aws/keys",
            "/home/u/.env",
            "/home/u/.env.production",
            "/home/u/.config/GCloud",
            "/home/u/.Docker",
            "/home/u/credentials.json",
            "/etc/ssl/private",
            "/private/etc/ssl/private",
            "/home/u/ID_RSA",
            "/home/u/authorized_keys",
            "/home/u/\u{2028}",
            "/proc/1",
            "/sys",
            "/dev/fd",
            "/etc/ssh",
            "/private/etc/ssh",
        ] {
            assert_eq!(
                normalize_authorized_path(path),
                Err(RemoteError::InvalidPath)
            );
        }
    }

    #[test]
    fn authorized_directory_requires_a_literal_canonical_root() {
        let roots = vec![("/srv/allowed".into(), "/srv/allowed".into())];
        assert!(is_authorized_directory(
            "/srv/allowed/logs",
            "/srv/allowed/logs",
            &roots
        ));
        assert!(is_authorized_directory(
            "/srv/allowed",
            "/srv/allowed",
            &roots
        ));
        assert!(!is_authorized_directory(
            "/srv/allowed-other",
            "/srv/allowed",
            &roots
        ));
        assert!(!is_authorized_directory(
            "/srv/allowed/link",
            "/private/data",
            &roots
        ));
        assert!(!is_authorized_directory(
            "/srv/allowed/link",
            "/srv/allowed-other",
            &roots
        ));
        assert!(!is_authorized_directory(
            "/srv/other",
            "/srv/allowed",
            &roots
        ));
        let redirected_roots = vec![("/srv/allowed".into(), "/srv/outside".into())];
        assert!(!is_authorized_directory(
            "/srv/allowed",
            "/srv/outside",
            &redirected_roots
        ));
    }

    #[tokio::test]
    async fn directory_handle_drop_sends_remote_close() {
        use tokio::io::AsyncReadExt;
        let (stream, mut server) = tokio::io::duplex(4096);
        let raw = Arc::new(RawSftpSession::new(stream));
        let lease = HandleLease::new(raw.clone(), "directory-handle".into());
        drop(lease);
        let length = tokio::time::timeout(Duration::from_secs(1), server.read_u32())
            .await
            .expect("Dropping an opened directory must send CLOSE without its cancelled caller")
            .unwrap();
        assert!(length < 4096);
        let mut packet = vec![0; length as usize];
        server.read_exact(&mut packet).await.unwrap();
        assert_eq!(packet[0], 4, "SSH_FXP_CLOSE");
        assert_eq!(&packet[9..], b"directory-handle");
        raw.close_session().unwrap();
    }

    #[test]
    fn validates_names_without_interpreting_shell_characters() {
        assert_eq!(
            join_remote_name("/tmp", "中文 ' ; $(id).txt").unwrap(),
            "/tmp/中文 ' ; $(id).txt"
        );
        assert_eq!(join_remote_name("/", "file").unwrap(), "/file");
        for name in ["", ".", "..", "a/b", "a\0b"] {
            assert_eq!(
                join_remote_name("/tmp", name),
                Err(RemoteError::InvalidPath)
            );
        }
        for path in ["", "a\0b", &"a".repeat(16_385)] {
            assert_eq!(validate_remote_path(path), Err(RemoteError::InvalidPath));
        }
    }

    #[test]
    fn offsets_remain_64_bit_and_chunks_are_bounded() {
        assert_eq!(
            advance_offset(2 * 1024 * 1024 * 1024, TRANSFER_CHUNK_BYTES).unwrap(),
            2 * 1024 * 1024 * 1024 + TRANSFER_CHUNK_BYTES as u64
        );
        assert_eq!(
            advance_offset(u64::MAX, 1),
            Err(RemoteError::InvalidTransfer)
        );
        assert_eq!(
            advance_offset(0, TRANSFER_CHUNK_BYTES + 1),
            Err(RemoteError::InvalidTransfer)
        );
    }

    #[test]
    fn data_payload_respects_length_field_and_whole_packet_limits() {
        for size in [0, 262135, 262136, 262144] {
            assert_eq!(read_payload_size(Some(size), Some(0)), 262135);
        }
        assert_eq!(read_payload_size(None, None), 262135);
        assert_eq!(read_payload_size(Some(1024), Some(4096)), 1024);
        assert_eq!(read_payload_size(Some(0), Some(262144)), 262131);
        assert_eq!(read_payload_size(Some(262144), Some(4096)), 4083);
        assert_eq!(read_payload_size(None, Some(12)), 0);
    }

    #[test]
    fn writes_move_single_payload_and_coalesce_packet_overflow() {
        let mut state = TransferState::new(1);
        let bytes = vec![1; TRANSFER_CHUNK_BYTES];
        let original = bytes.as_ptr();
        let payload = state
            .write_payloads(bytes, TRANSFER_CHUNK_BYTES, false)
            .next()
            .unwrap();
        assert_eq!(payload.as_ptr(), original);
        let limits = Limits {
            packet_len: Some(262144),
            ..Default::default()
        };
        let (_, size) = transfer_sizes(Some(limits), 4).unwrap();
        assert_eq!(size, 262144 - 29);
        let first = state
            .write_payloads(vec![1; 262144], size, false)
            .collect::<Vec<_>>();
        assert_eq!(first.len(), 1);
        assert_eq!(first[0].len(), size);
        let rest = state
            .write_payloads(vec![2; 12], size, true)
            .flatten()
            .collect::<Vec<_>>();
        assert_eq!(rest, [vec![1; 29], vec![2; 12]].concat());
        assert!(state.write_tail.is_empty());
    }

    #[test]
    fn write_boundaries_preserve_every_byte_across_variable_input_sizes() {
        let expected: Vec<u8> = (0..=255).cycle().take(4099).collect();
        for size in [1, 73, 255, 256, 257, 4096] {
            let mut state = TransferState::new(1);
            let mut received = Vec::new();
            for chunk in expected.chunks(256) {
                let last = received.len() + state.write_tail.len() + chunk.len() == expected.len();
                for payload in state.write_payloads(chunk.to_vec(), size, last) {
                    assert!(!payload.is_empty() && payload.len() <= size);
                    received.extend(payload);
                }
                assert!(state.write_tail.len() < size);
            }
            assert_eq!(received, expected);
            assert!(state.write_tail.is_empty());
        }
    }

    #[test]
    fn defaults_and_small_packet_servers_have_independent_read_and_write_limits() {
        assert_eq!(transfer_sizes(None, 4), Ok((65536, 65536)));
        let limits = Limits {
            packet_len: Some(4096),
            ..Default::default()
        };
        assert_eq!(transfer_sizes(Some(limits), 4), Ok((4083, 4067)));
        let tiny = Limits {
            packet_len: Some(13),
            ..Default::default()
        };
        assert_eq!(transfer_sizes(Some(tiny), 4), Err(RemoteError::Unsupported));
    }

    #[tokio::test]
    async fn maximum_data_response_fits_the_raw_decoder() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (stream, mut server) = tokio::io::duplex(4096);
        let raw = RawSftpSession::new_with_config(
            stream,
            Config {
                max_packet_len: LOCAL_MAX_PACKET_LEN,
                ..Default::default()
            },
        );
        let payload = read_payload_size(Some(262144), None) as u32;
        let reply = async {
            let mut init = [0; 9];
            server.read_exact(&mut init).await.unwrap();
            assert_eq!(init, [0, 0, 0, 5, 1, 0, 0, 0, 3]); // INIT
            server
                .write_all(&[0, 0, 0, 5, 2, 0, 0, 0, 3])
                .await
                .unwrap(); // VERSION
            let length = server.read_u32().await.unwrap();
            let mut request = vec![0; length as usize];
            server.read_exact(&mut request).await.unwrap();
            assert_eq!(request[0], 5); // SSH_FXP_READ
            server.write_u32(payload + 9).await.unwrap();
            server.write_u8(103).await.unwrap(); // SSH_FXP_DATA
            server.write_all(&request[1..5]).await.unwrap();
            server.write_u32(payload).await.unwrap();
            server.write_all(&vec![0; payload as usize]).await.unwrap();
        };
        let (data, ()) = tokio::time::timeout(Duration::from_secs(2), async {
            tokio::join!(
                async {
                    raw.init().await.unwrap();
                    raw.read("h", 0, payload).await
                },
                reply
            )
        })
        .await
        .unwrap();
        assert_eq!(data.unwrap().data.len(), payload as usize);
        raw.close_session().unwrap();
    }

    #[test]
    fn short_read_rewinds_prefetch_without_exceeding_negotiated_limit() {
        for (initial, expected) in [(262135, 16384), (4096, 4096)] {
            let mut state = TransferState::new(initial);
            state.next_read_offset = 90000;
            state.read_eof_issued = true;
            state.reset_after_short_read(7, 7);
            assert_eq!(state.next_read_offset, 7);
            assert!(!state.read_eof_issued);
            assert_eq!(state.read_chunk_size, expected);
        }
    }

    #[test]
    fn pipeline_depth_scales_bounded_in_flight_window() {
        assert_eq!(pipeline_depth(TRANSFER_CHUNK_BYTES), 8);
        assert_eq!(pipeline_depth(DEFAULT_SFTP_PACKET_BYTES), 16);
        assert_eq!(pipeline_depth(16 * 1024), 16);
        assert_eq!(pipeline_depth(1024 * 1024), 4);
    }
}
