use crate::RemoteError;
use crate::remote::{RemoteChannel, RemoteContext, checked, on_runtime};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::{Mutex, watch};

// No host, path, interface, or command supplied by a caller is interpolated.
// Limit /proc/net/dev at source too: two headings, loopback and 1024 interfaces.
const COLLECT_COMMAND: &str = r#"LC_ALL=C; export LC_ALL
if [ "$(uname -s)" != Linux ]; then exit 72; fi
printf '__CONNDOCK_SYSTEM__\n'; uname -sr || exit 73
printf '__CONNDOCK_STAT__\n'; cat /proc/stat || exit 73
printf '__CONNDOCK_MEMORY__\n'; cat /proc/meminfo || exit 73
printf '__CONNDOCK_NETWORK__\n'; head -n 1027 /proc/net/dev || exit 73
printf '__CONNDOCK_UPTIME__\n'; cat /proc/uptime || exit 73
printf '__CONNDOCK_LOAD__\n'; cat /proc/loadavg 2>/dev/null
printf '__CONNDOCK_DISK__\n'; df -Pk / || exit 73
printf '__CONNDOCK_MOUNTS__\n'
df -Plk 2>/dev/null | awk '/^\/dev\// && $6 != "/" && length($0) <= 512 && ++n <= 32 {print}'
printf '__CONNDOCK_END__\n'
"#;

#[derive(Clone, Debug, PartialEq)]
pub struct LinuxSample {
    pub logical_cpus: u32,
    pub load_average: Option<[f64; 3]>,
    pub swap: Option<(u64, u64)>,
    pub mounts: Vec<MountUsage>,
    pub system: String,
    pub uptime_seconds: f64,
    pub memory_total: u64,
    pub memory_available: u64,
    pub disk_total: u64,
    pub disk_used: u64,
    pub disk_available: u64,
    pub disk_percent: f64,
    pub cpu: [u64; 8],
    pub interfaces: BTreeMap<String, (u64, u64)>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MountUsage {
    pub path: String,
    pub total: u64,
    pub used: u64,
    pub percent: u64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct LinuxMetrics {
    pub interface_rates: BTreeMap<String, (f64, f64)>,
    pub logical_cpus: u32,
    pub load_average: Option<[f64; 3]>,
    pub swap: Option<(u64, u64)>,
    pub mounts: Vec<MountUsage>,
    pub system: String,
    pub uptime_seconds: f64,
    pub cpu_percent: Option<f64>,
    pub memory_total: u64,
    pub memory_used: u64,
    pub disk_total: u64,
    pub disk_used: u64,
    pub disk_percent: f64,
    pub receive_bytes_per_second: Option<f64>,
    pub transmit_bytes_per_second: Option<f64>,
}

#[derive(Clone)]
pub struct LinuxMonitor {
    context: RemoteContext,
    cancelled: watch::Sender<bool>,
    sampling: Arc<Mutex<Sampling>>,
    previous: Arc<Mutex<Option<(Instant, LinuxSample)>>>,
}
#[derive(Default)]
enum Sampling {
    #[default]
    Once,
    Start,
    Ready(RemoteChannel),
}

impl crate::SshSession {
    /// The foreground asset inspector requests exactly one frame at a time.
    /// No timer runs on the host. EOF also ends the remote read loop.
    pub fn asset_monitor(&self) -> Result<LinuxMonitor, RemoteError> {
        let mut monitor = self.linux_monitor()?;
        monitor.sampling = Arc::new(Mutex::new(Sampling::Start));
        let mut stopped = monitor.cancelled.subscribe();
        let mut disconnected = monitor.context.cancelled.clone();
        let sampling = Arc::downgrade(&monitor.sampling);
        crate::session::runtime()
            .map_err(|_| RemoteError::RemoteFailure)?
            .spawn(async move {
                tokio::select! {
                    _ = stopped.wait_for(|x| *x) => {},
                    _ = disconnected.wait_for(|x| *x) => {},
                }
                if let Some(sampling) = sampling.upgrade() {
                    *sampling.lock().await = Sampling::Once;
                }
            });
        Ok(monitor)
    }

    pub fn linux_monitor(&self) -> Result<LinuxMonitor, RemoteError> {
        let (cancelled, _) = watch::channel(false);
        Ok(LinuxMonitor {
            context: self.remote_context()?,
            cancelled,
            sampling: Arc::new(Mutex::new(Sampling::Once)),
            previous: Arc::new(Mutex::new(None)),
        })
    }
}
impl LinuxMonitor {
    async fn collect(&self, sampling: &mut Sampling) -> Result<LinuxSample, RemoteError> {
        // Take the channel out while a response is in flight. Cancellation,
        // truncation or timeout must never leave a partial frame for the next call.
        let mode = std::mem::take(sampling);
        if !matches!(mode, Sampling::Once) {
            let seconds = if matches!(mode, Sampling::Start) {
                8
            } else {
                3
            };
            let result = tokio::time::timeout(
                std::time::Duration::from_secs(seconds),
                self.collect_frame(mode),
            )
            .await;
            match result {
                Ok(Ok((frame, lease))) => {
                    *sampling = Sampling::Ready(lease);
                    return Ok(frame);
                }
                Ok(Err(
                    error @ (RemoteError::PermissionDenied
                    | RemoteError::OutputLimit
                    | RemoteError::Cancelled),
                )) => return Err(error),
                // Some gateways close stdin or only support one-shot exec.
                // Fall back once and keep subsequent samples on the legacy path.
                _ => {}
            }
        }
        self.collect_once().await
    }

    async fn collect_frame(
        &self,
        mode: Sampling,
    ) -> Result<(LinuxSample, RemoteChannel), RemoteError> {
        let mut lease = match mode {
            Sampling::Ready(lease) => lease,
            _ => {
                let mut lease = self.context.open_channel().await?;
                let channel = lease.channel.as_mut().ok_or(RemoteError::ConnectionLost)?;
                let command = format!(
                    "while IFS= read -r request && [ \"$request\" = sample ]; do\n{COLLECT_COMMAND}done"
                );
                channel
                    .exec(true, command)
                    .await
                    .map_err(|_| RemoteError::Unsupported)?;
                loop {
                    match channel.wait().await {
                        Some(russh::ChannelMsg::Success) => break,
                        Some(russh::ChannelMsg::WindowAdjusted { .. }) => {}
                        _ => return Err(RemoteError::Unsupported),
                    }
                }
                lease
            }
        };
        let channel = lease.channel.as_mut().ok_or(RemoteError::ConnectionLost)?;
        channel
            .data_bytes(b"sample\n".to_vec())
            .await
            .map_err(|_| RemoteError::ConnectionLost)?;
        let mut output = Vec::new();
        loop {
            match channel.wait().await {
                Some(russh::ChannelMsg::Data { data }) => {
                    if output.len() + data.len() > 256 * 1024 {
                        return Err(RemoteError::OutputLimit);
                    }
                    output.extend_from_slice(&data);
                    if output.ends_with(b"\n__CONNDOCK_END__\n") {
                        return Ok((parse_output(&output)?, lease));
                    }
                }
                Some(russh::ChannelMsg::ExitStatus { exit_status: 73 }) => {
                    return Err(RemoteError::PermissionDenied);
                }
                Some(
                    russh::ChannelMsg::WindowAdjusted { .. }
                    | russh::ChannelMsg::ExtendedData { .. },
                ) => {}
                _ => return Err(RemoteError::ConnectionLost),
            }
        }
    }

    async fn collect_once(&self) -> Result<LinuxSample, RemoteError> {
        let mut lease = self.context.open_channel().await?;
        let channel = lease.channel.as_mut().ok_or(RemoteError::ConnectionLost)?;
        channel
            .exec(true, COLLECT_COMMAND)
            .await
            .map_err(|_| RemoteError::ConnectionLost)?;
        let mut output = Vec::new();
        let mut exit_status = None;
        let mut accepted = false;
        loop {
            match channel.wait().await {
                Some(russh::ChannelMsg::Success) => accepted = true,
                Some(russh::ChannelMsg::Failure) => {
                    return Err(RemoteError::Unsupported);
                }
                Some(russh::ChannelMsg::Data { data }) => {
                    if output.len() + data.len() > 256 * 1024 {
                        return Err(RemoteError::OutputLimit);
                    }
                    output.extend_from_slice(&data);
                }
                Some(russh::ChannelMsg::ExitStatus {
                    exit_status: status,
                }) => exit_status = Some(status),
                Some(russh::ChannelMsg::ExitSignal { .. }) => {
                    return Err(RemoteError::RemoteFailure);
                }
                Some(russh::ChannelMsg::Close) | None => break,
                _ => {}
            }
        }
        match exit_status {
            Some(72) => return Err(RemoteError::Unsupported),
            Some(73) => return Err(RemoteError::PermissionDenied),
            Some(0) if accepted => {}
            Some(_) => return Err(RemoteError::RemoteFailure),
            None => return Err(RemoteError::ConnectionLost),
        }
        parse_output(&output)
    }

    pub fn stop(&self) {
        self.cancelled.send_replace(true);
    }
    pub async fn sample(&self) -> Result<LinuxMetrics, RemoteError> {
        let monitor = self.clone();
        on_runtime(async move {
            checked(
                monitor.context.cancelled.clone(),
                monitor.cancelled.subscribe(),
                async {
                    let mut sampling = monitor.sampling.lock().await;
                    let current = monitor.collect(&mut sampling).await?;
                    let mut previous = monitor.previous.lock().await;
                    let now = Instant::now();
                    let metrics =
                        current.metrics(previous.as_ref().map(|(time, sample)| {
                            (sample, now.duration_since(*time).as_secs_f64())
                        }));
                    *previous = Some((now, current));
                    Ok(metrics)
                },
            )
            .await
        })
        .await
    }
}

// Linux mount paths need not be UTF-8. Drop only malformed optional rows;
// keep strict decoding for the mandatory metrics and framing.
fn parse_output(output: &[u8]) -> Result<LinuxSample, RemoteError> {
    if let Ok(text) = std::str::from_utf8(output) {
        return parse_linux_sample(text);
    }
    let mut mounts = false;
    let mut cleaned = String::with_capacity(output.len());
    for line in output.split_inclusive(|byte| *byte == b'\n') {
        match std::str::from_utf8(line) {
            Ok(text) => {
                match text.trim_end() {
                    "__CONNDOCK_MOUNTS__" => mounts = true,
                    "__CONNDOCK_END__" => mounts = false,
                    _ => {}
                }
                cleaned.push_str(text);
            }
            Err(_) if mounts => continue,
            Err(_) => return Err(RemoteError::MalformedData),
        }
    }
    parse_linux_sample(&cleaned)
}

pub fn parse_linux_sample(input: &str) -> Result<LinuxSample, RemoteError> {
    if input.len() > 256 * 1024 {
        return Err(RemoteError::OutputLimit);
    }
    let normalized: std::borrow::Cow<'_, str> = if input.contains('\r') {
        std::borrow::Cow::Owned(input.replace("\r\n", "\n").replace('\r', "\n"))
    } else {
        std::borrow::Cow::Borrowed(input)
    };
    let labels = [
        "SYSTEM", "STAT", "MEMORY", "NETWORK", "UPTIME", "DISK", "END",
    ];
    let start_marker = "__CONNDOCK_SYSTEM__\n";
    let mut remainder = if let Some(rest) = normalized.strip_prefix(start_marker) {
        rest
    } else if let Some((_, rest)) = normalized.split_once("\n__CONNDOCK_SYSTEM__\n") {
        rest
    } else {
        return Err(RemoteError::MalformedData);
    };
    let mut sections = Vec::with_capacity(6);
    for label in &labels[1..] {
        let marker = format!("\n__CONNDOCK_{label}__\n");
        let (value, rest) = remainder
            .split_once(&marker)
            .ok_or(RemoteError::MalformedData)?;
        sections.push(value.trim());
        remainder = rest;
    }
    if !sections[0].starts_with("Linux ") || sections[0].len() > 256 {
        return Err(RemoteError::MalformedData);
    }
    let cpu_line = sections[1]
        .lines()
        .find(|line| line.starts_with("cpu "))
        .ok_or(RemoteError::MalformedData)?;
    let ticks = cpu_line
        .split_whitespace()
        .skip(1)
        .take(8)
        .map(number)
        .collect::<Result<Vec<_>, _>>()?;
    let cpu: [u64; 8] = ticks.try_into().map_err(|_| RemoteError::MalformedData)?;
    let mut memory = BTreeMap::new();
    for line in sections[2].lines() {
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        let mut parts = value.split_whitespace();
        if let (Some(value), Some("kB")) = (parts.next(), parts.next()) {
            memory.insert(
                key,
                number(value)?
                    .checked_mul(1024)
                    .ok_or(RemoteError::MalformedData)?,
            );
        }
    }
    let memory_total = *memory.get("MemTotal").ok_or(RemoteError::MalformedData)?;
    let memory_available = if let Some(value) = memory.get("MemAvailable") {
        *value
    } else {
        ["MemFree", "Buffers", "Cached", "SReclaimable"]
            .iter()
            .try_fold(0_u64, |sum, key| {
                sum.checked_add(*memory.get(key).unwrap_or(&0))
            })
            .ok_or(RemoteError::MalformedData)?
            .saturating_sub(*memory.get("Shmem").unwrap_or(&0))
            .min(memory_total)
    };
    if memory_total == 0 || memory_available > memory_total {
        return Err(RemoteError::MalformedData);
    }
    let logical_cpus = sections[1]
        .lines()
        .filter_map(|line| {
            line.split_whitespace()
                .next()?
                .strip_prefix("cpu")?
                .parse::<u32>()
                .ok()
        })
        .count() as u32;
    let swap = memory
        .get("SwapTotal")
        .zip(memory.get("SwapFree"))
        .and_then(|(&total, &free)| Some((total, total.checked_sub(free)?)));
    let load_average = sections[4]
        .split_once("__CONNDOCK_LOAD__\n")
        .and_then(|(_, load)| {
            let mut values = load.split_whitespace();
            let mut next = || {
                values
                    .next()?
                    .parse::<f64>()
                    .ok()
                    .filter(|v| v.is_finite() && *v >= 0.0)
            };
            Some([next()?, next()?, next()?])
        });
    let uptime_seconds = sections[4]
        .split_whitespace()
        .next()
        .ok_or(RemoteError::MalformedData)?
        .parse::<f64>()
        .map_err(|_| RemoteError::MalformedData)?;
    if !uptime_seconds.is_finite() || uptime_seconds < 0.0 {
        return Err(RemoteError::MalformedData);
    }
    let (root, extra) = sections[5]
        .split_once("__CONNDOCK_MOUNTS__")
        .unwrap_or((sections[5], ""));
    let mounts = extra.lines().filter_map(parse_mount).take(32).collect();
    let disk = root
        .trim()
        .lines()
        .last()
        .ok_or(RemoteError::MalformedData)?
        .split_whitespace()
        .collect::<Vec<_>>();
    if disk.len() < 6 {
        return Err(RemoteError::MalformedData);
    }
    let bytes = |s| {
        number(s)?
            .checked_mul(1024)
            .ok_or(RemoteError::MalformedData)
    };
    let (disk_total, disk_used) = (bytes(disk[1])?, bytes(disk[2])?);
    // df may report negative available blocks when reserved space is in use.
    let disk_available = if let Some(deficit) = disk[3].strip_prefix('-') {
        number(deficit)?;
        0
    } else {
        bytes(disk[3])?
    };
    let disk_percent = disk[4]
        .strip_suffix('%')
        .ok_or(RemoteError::MalformedData)?
        .parse::<i64>()
        .map_err(|_| RemoteError::MalformedData)?
        .clamp(0, 100) as f64;
    if disk_total == 0 || disk_used > disk_total || disk_available > disk_total {
        return Err(RemoteError::MalformedData);
    }
    let mut interfaces = BTreeMap::new();
    for line in sections[3].lines() {
        if interfaces.len() >= 1024 {
            break;
        }
        let Some((name, data)) = line.split_once(':') else {
            continue;
        };
        let name = name.trim();
        if name.is_empty() || name.len() > 128 || name.chars().any(char::is_control) {
            return Err(RemoteError::MalformedData);
        }
        let fields = data.split_whitespace().collect::<Vec<_>>();
        if fields.len() < 16 {
            return Err(RemoteError::MalformedData);
        }
        if name != "lo"
            && interfaces
                .insert(name.to_owned(), (number(fields[0])?, number(fields[8])?))
                .is_some()
        {
            return Err(RemoteError::MalformedData);
        }
    }
    Ok(LinuxSample {
        logical_cpus,
        load_average,
        swap,
        mounts,
        system: sections[0].to_owned(),
        uptime_seconds,
        memory_total,
        memory_available,
        disk_total,
        disk_used,
        disk_available,
        disk_percent,
        cpu,
        interfaces,
    })
}

fn parse_mount(line: &str) -> Option<MountUsage> {
    let mut fields = line.split_whitespace();
    fields.next()?.strip_prefix("/dev/")?;
    let total = fields.next()?.parse::<u64>().ok()?.checked_mul(1024)?;
    let used = fields.next()?.parse::<u64>().ok()?.checked_mul(1024)?;
    fields.next()?;
    let percent = fields.next()?.strip_suffix('%')?.parse::<u64>().ok()?;
    let path = line.split_once('%')?.1.trim();
    if total == 0
        || used > total
        || percent > 100
        || !path.starts_with('/')
        || path == "/"
        || path.len() > 512
        || path.chars().any(char::is_control)
    {
        return None;
    }
    Some(MountUsage {
        path: path.to_owned(),
        total,
        used,
        percent,
    })
}

fn number(text: &str) -> Result<u64, RemoteError> {
    text.parse().map_err(|_| RemoteError::MalformedData)
}

impl LinuxSample {
    pub fn metrics(&self, previous: Option<(&Self, f64)>) -> LinuxMetrics {
        let mut metrics = LinuxMetrics {
            logical_cpus: self.logical_cpus,
            load_average: self.load_average,
            swap: self.swap,
            mounts: self.mounts.clone(),
            interface_rates: BTreeMap::new(),
            system: self.system.clone(),
            uptime_seconds: self.uptime_seconds,
            cpu_percent: None,
            memory_total: self.memory_total,
            memory_used: self.memory_total.saturating_sub(self.memory_available),
            disk_total: self.disk_total,
            disk_used: self.disk_used,
            disk_percent: self.disk_percent,
            receive_bytes_per_second: None,
            transmit_bytes_per_second: None,
        };
        if let Some((before, seconds)) =
            previous.filter(|(_, secs)| secs.is_finite() && *secs > 0.0 && *secs <= 300.0)
        {
            let deltas = self
                .cpu
                .iter()
                .zip(before.cpu)
                .map(|(new, old)| new.checked_sub(old))
                .collect::<Option<Vec<_>>>();
            if let Some(deltas) = deltas {
                let total: u128 = deltas.iter().map(|v| *v as u128).sum();
                let idle = deltas[3] as u128 + deltas[4] as u128;
                if total > 0 {
                    metrics.cpu_percent =
                        Some(((total - idle) as f64 / total as f64 * 100.0).clamp(0.0, 100.0));
                }
            }
            let mut network = Vec::new();
            for (name, (rx, tx)) in &self.interfaces {
                if let Some((old_rx, old_tx)) = before.interfaces.get(name)
                    && let (Some(rx), Some(tx)) = (rx.checked_sub(*old_rx), tx.checked_sub(*old_tx))
                {
                    metrics
                        .interface_rates
                        .insert(name.clone(), (rx as f64 / seconds, tx as f64 / seconds));
                    network.push((rx, tx));
                }
            }
            if !network.is_empty() {
                metrics.receive_bytes_per_second =
                    Some(network.iter().map(|(rx, _)| *rx as f64).sum::<f64>() / seconds);
                metrics.transmit_bytes_per_second =
                    Some(network.iter().map(|(_, tx)| *tx as f64).sum::<f64>() / seconds);
            }
        }
        metrics
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounds_many_interfaces_and_overfull_disk() {
        let extra: String = (0..1100)
            .map(|n| format!("veth{n}: 1 0 0 0 0 0 0 0 2 0 0 0 0 0 0 0\n"))
            .collect();
        let text = fixture("100 10 20 400 10 2 3 5", 1, 2)
            .replace("__CONNDOCK_UPTIME__", &(extra + "__CONNDOCK_UPTIME__"))
            .replace("550 43%", "-10 104%");
        let sample = parse_linux_sample(&text).unwrap();
        assert_eq!(sample.interfaces.len(), 1024);
        assert!(sample.interfaces.contains_key("eth0"));
        assert_eq!(sample.disk_percent, 100.0);
        assert_eq!(sample.disk_available, 0);
        assert_eq!(
            parse_linux_sample(&text.replace("104%", "-1%"))
                .unwrap()
                .disk_percent,
            0.0
        );
    }

    fn fixture(cpu: &str, rx: u64, tx: u64) -> String {
        format!(
            "__CONNDOCK_SYSTEM__\nLinux 6.8.0\n__CONNDOCK_STAT__\ncpu {cpu}\ncpu0 0 0 0 0 0 0 0 0\n__CONNDOCK_MEMORY__\nMemTotal: 8192 kB\nMemFree: 1024 kB\nMemAvailable: 3072 kB\nBuffers: 128 kB\nCached: 512 kB\n__CONNDOCK_NETWORK__\nInter-| Receive | Transmit\n face |bytes packets errs drop fifo frame compressed multicast|bytes packets errs drop fifo colls carrier compressed\nlo: 50 0 0 0 0 0 0 0 50 0 0 0 0 0 0 0\neth0: {rx} 0 0 0 0 0 0 0 {tx} 0 0 0 0 0 0 0\n__CONNDOCK_UPTIME__\n123.5 33.0\n__CONNDOCK_DISK__\nFilesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda 1000 400 550 43% /\n__CONNDOCK_END__\n"
        )
    }

    #[test]
    fn parses_real_proc_shapes_and_defers_rates_until_a_second_sample() {
        let sample = parse_linux_sample(&fixture("100 10 20 400 10 2 3 5 90 0", 100, 200)).unwrap();
        let metrics = sample.metrics(None);
        assert_eq!(metrics.system, "Linux 6.8.0");
        assert_eq!(metrics.memory_total, 8192 * 1024);
        assert_eq!(metrics.memory_used, 5120 * 1024);
        assert_eq!(metrics.disk_percent, 43.0);
        assert_eq!(metrics.uptime_seconds, 123.5);
        assert_eq!(metrics.cpu_percent, None);
        assert_eq!(metrics.receive_bytes_per_second, None);
        assert!(!sample.interfaces.contains_key("lo"));
    }

    #[test]
    fn cpu_excludes_guest_and_rates_use_elapsed_time() {
        let before = parse_linux_sample(&fixture("100 10 20 400 10 2 3 5 90 0", 100, 200)).unwrap();
        let after =
            parse_linux_sample(&fixture("130 10 30 450 20 2 3 5 120 0", 1124, 712)).unwrap();
        let metrics = after.metrics(Some((&before, 2.0)));
        assert_eq!(metrics.cpu_percent, Some(40.0));
        assert_eq!(metrics.receive_bytes_per_second, Some(512.0));
        assert_eq!(metrics.transmit_bytes_per_second, Some(256.0));
    }

    #[test]
    fn counter_reset_and_new_interfaces_do_not_create_spikes() {
        let before = parse_linux_sample(&fixture("100 10 20 400 10 2 3 5", 100, 200)).unwrap();
        let mut after = parse_linux_sample(&fixture("1 0 0 4 0 0 0 0", 2, 3)).unwrap();
        after.interfaces.insert("new0".into(), (u64::MAX, u64::MAX));
        let metrics = after.metrics(Some((&before, 5.0)));
        assert_eq!(metrics.cpu_percent, None);
        assert_eq!(metrics.receive_bytes_per_second, None);
    }

    #[test]
    fn tolerates_banner_crlf_and_trailing_output() {
        let wrapped = format!(
            "Welcome to JumpServer KoKo\r\nConnecting to target...\r\n{}\r\nConnection closed.\r\n",
            fixture("100 10 20 400 10 2 3 5 90 0", 100, 200).replace('\n', "\r\n")
        );
        let sample = parse_linux_sample(&wrapped).unwrap();
        assert_eq!(sample.system, "Linux 6.8.0");
        assert_eq!(sample.memory_total, 8192 * 1024);
        assert_eq!(sample.disk_percent, 43.0);
    }

    #[test]
    fn rejects_incomplete_invalid_and_oversized_samples() {
        for text in [
            String::new(),
            fixture("100 10 20 400 10 2 3 5", 1, 2).replace("8192", "bad"),
            fixture("100 10 20 400 10 2 3 5", 1, 2).replace("__CONNDOCK_END__", ""),
            "x".repeat(256 * 1024 + 1),
        ] {
            assert!(parse_linux_sample(&text).is_err());
        }
    }
}
