// SPDX-License-Identifier: GPL-3.0-or-later
//! An isolated Concord engine and Ethernet endpoint for each Apple VM.
mod ethernet;
mod host_dns;
mod logs;
mod management;
mod monitor;
mod nodes;
mod overrides;
mod protection;
mod sources;

use concord_common::CoreOptions;
use concord_config::RawConfig;
use concord_engine::{Engine, EngineConfig, ProfileSource, SetupRequest};
use concord_platform::NativePlatform;
use concord_tun::{DnsConfig, DnsMatcher, HandlerSink, IpStack, NetStack, StackOptions};
use ethernet::{Ethernet, Subnet};
use socket2::SockRef;
use std::os::fd::IntoRawFd;
use std::os::unix::net::UnixDatagram;
use std::sync::{Arc, mpsc};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

const INVALID_PROFILE: i32 = -1;
const START_FAILED: i32 = -2;
const STALE_SELECTION: i32 = -3;
const LOCAL_ONLY: i32 = -4;

fn profile(bytes: &[u8]) -> Result<RawConfig, i32> {
    read_profile(bytes).map(|(raw, _)| raw)
}

fn read_profile(bytes: &[u8]) -> Result<(RawConfig, bool), i32> {
    let plain = concord_config::crypt::decrypt_config(bytes, &[]).map_err(|_| INVALID_PROFILE)?;
    let text = std::str::from_utf8(&plain).map_err(|_| INVALID_PROFILE)?;
    let doc = concord_config::yaml::parse_document(text.trim_start_matches('\u{feff}'))
        .map_err(|_| INVALID_PROFILE)?;
    let has_dns = doc.root.contains_key("dns");
    let ipv6 = doc
        .root
        .get("ipv6")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let mut raw = RawConfig::from_document(doc).map_err(|_| INVALID_PROFILE)?;
    if raw.rules.is_empty()
        || !raw
            .general
            .get("mode")
            .and_then(|v| v.as_str())
            .is_some_and(|m| m.eq_ignore_ascii_case("rule"))
    {
        return Err(INVALID_PROFILE);
    }
    // Concord otherwise selects DIRECT when no rule accepts a flow, including UDP
    // sent to a proxy that only handles TCP.
    raw.rules.push("MATCH,REJECT");
    let defaults = RawConfig::default();
    for key in [
        "port",
        "mixed-port",
        "socks-port",
        "redir-port",
        "tproxy-port",
        "external-controller",
        "allow-lan",
        "memory-watchdog",
        "interface-name",
        "routing-mark",
    ] {
        if let Some(default) = defaults.general.get(key) {
            raw.general.insert(key.into(), default.clone());
        } else {
            raw.general.remove(key);
        }
    }
    raw.general.insert("find-process-mode".into(), "off".into());
    raw.general.insert("ipv6".into(), ipv6.into());
    if !ipv6 {
        raw.dns.insert("ipv6".into(), false.into());
    }
    raw.dns.insert("listen".into(), "".into());
    raw.hosts.retain(|_, value| {
        let is_lan = |v: &serde_json::Value| {
            v.as_str()
                .is_some_and(|s| s.trim().eq_ignore_ascii_case("lan"))
        };
        !is_lan(value)
            && !value
                .as_array()
                .is_some_and(|items| items.iter().any(is_lan))
    });
    for proxy in &mut raw.proxies {
        proxy.remove("interface-name");
        proxy.remove("routing-mark");
    }
    for provider in raw.proxy_providers.values_mut() {
        if let Some(over) = provider.get_mut("override").and_then(|v| v.as_object_mut()) {
            over.remove("interface-name");
            over.remove("routing-mark");
        }
    }
    let direct_nodes: std::collections::HashSet<String> = raw
        .proxies
        .iter()
        .filter_map(|p| {
            let kind = p.get("type")?.as_str()?;
            kind.eq_ignore_ascii_case("direct")
                .then(|| p.get("name")?.as_str().map(str::to_owned))
                .flatten()
        })
        .collect();
    for group in &mut raw.proxy_groups {
        let auto = group
            .get("type")
            .and_then(|v| v.as_str())
            .is_some_and(|kind| !kind.eq_ignore_ascii_case("select"));
        if !auto {
            continue;
        }
        let uses_providers = group
            .get("use")
            .and_then(|v| v.as_array())
            .is_some_and(|u| !u.is_empty())
            || group
                .get("include-all")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
            || group
                .get("include-all-proxies")
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
            || group
                .get("include-all-providers")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
        if let Some(list) = group.get_mut("proxies").and_then(|v| v.as_array_mut())
            && !list.is_empty()
        {
            list.retain(|entry| {
                entry.as_str().is_none_or(|name| {
                    !name.eq_ignore_ascii_case("DIRECT") && !direct_nodes.contains(name)
                })
            });
            if list.is_empty() && !uses_providers {
                list.push(serde_json::Value::String("REJECT".into()));
            }
        }
        if uses_providers {
            let excluded = match group.get("exclude-type").and_then(|v| v.as_str()) {
                Some(existing) if !existing.trim().is_empty() => format!("{existing}|direct"),
                _ => "direct".to_owned(),
            };
            group.insert("exclude-type".into(), excluded.into());
        }
    }
    raw.tun = defaults.tun;
    raw.mesh.clear();
    raw.mitm = defaults.mitm;
    raw.ntp = defaults.ntp;
    for key in [
        "listeners",
        "tunnels",
        "ss-config",
        "vmess-config",
        "tuic-server",
    ] {
        raw.extra.remove(key);
        raw.general.remove(key);
    }
    Ok((raw, has_dns))
}

fn bootstrap_profile(raw: &RawConfig) -> Option<RawConfig> {
    if raw.proxies.is_empty() {
        return None;
    }
    let mut boot = RawConfig {
        general: raw.general.clone(),
        dns: raw.dns.clone(),
        hosts: raw.hosts.clone(),
        tls: raw.tls.clone(),
        proxies: raw.proxies.clone(),
        proxy_groups: raw.proxy_groups.clone(),
        ..RawConfig::default()
    };
    for group in &mut boot.proxy_groups {
        group.remove("use");
        group.remove("include-all-providers");
        let has_all = group
            .get("include-all")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
            || group
                .get("include-all-proxies")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
        let empty = group
            .get("proxies")
            .and_then(|v| v.as_array())
            .is_none_or(Vec::is_empty);
        if empty && !has_all {
            group.insert("proxies".into(), serde_json::json!(["REJECT"]));
        }
    }
    boot.rules.push("MATCH,REJECT");
    Some(boot)
}

async fn install(engine: &Arc<Engine>, raw: RawConfig, selected: nodes::Picks) -> Result<(), i32> {
    engine
        .setup(SetupRequest {
            source: ProfileSource::InMemory(Box::new(raw)),
            selected,
            options: CoreOptions {
                memory_watchdog: Some(false),
                ..Default::default()
            },
        })
        .await
        .map_err(|error| match error {
            concord_engine::Failure::InvalidArguments(_) => STALE_SELECTION,
            _ => INVALID_PROFILE,
        })
}

/// The VM end of the socket never moves. A stricter policy must also retire
/// cached UDP associations and queries already using the old resolver.
struct Worker {
    engine: Arc<Engine>,
    _home: tempfile::TempDir,
    policy: protection::Policy,
    ipv6: tokio::sync::watch::Sender<bool>,
    device: Ethernet,
    stop: CancellationToken,
    level: concord_common::LogLevel,
    run: std::pin::Pin<Box<dyn Future<Output = std::io::Result<()>> + Send>>,
}

struct Link {
    mac: [u8; 6],
    subnet: Subnet,
    socket: UnixDatagram,
    monitor: Arc<monitor::Monitor>,
}

impl Link {
    async fn prepare(
        &self,
        raw: RawConfig,
        selected: nodes::Picks,
        policy: protection::Policy,
    ) -> Result<Worker, i32> {
        let home = tempfile::Builder::new()
            .prefix("utm-concord-")
            .tempdir()
            .map_err(|_| START_FAILED)?;
        let path = home.path().to_str().ok_or(START_FAILED)?;
        let engine = Engine::new(EngineConfig {
            platform: Arc::new(NativePlatform::new()),
            android: false,
            sink: self.monitor.clone(),
        });
        let tunnel = engine.packet_tunnel();
        policy.stage(&tunnel);
        let level = monitor::Monitor::profile_level(&raw);
        let (ipv6, enabled) = tokio::sync::watch::channel(raw.general["ipv6"] == true);
        let stop = CancellationToken::new();
        let configure = async {
            engine.init_async(path, 0).await.map_err(|_| START_FAILED)?;
            if !policy.packet.local_only
                && let Some(boot) = bootstrap_profile(&raw)
            {
                let _ = install(&engine, boot, selected.clone()).await;
            }
            install(&engine, raw, selected).await?;
            engine.set_rule_stats_enabled(true);
            // No system TUN or host listeners.
            let mut options = StackOptions::new(engine.tasks());
            options.disable_icmp_forwarding = true;
            options.dns = Some(Arc::new(DnsConfig {
                matcher: DnsMatcher::parse(["any:53"]).map_err(|_| START_FAILED)?,
                handler: Arc::new(monitor::GuestDns {
                    inner: tunnel.live_dns(),
                    monitor: self.monitor.clone(),
                }),
            }));
            let sink = HandlerSink::new(Arc::new(tunnel.clone()), "UTM", options.tasks.clone());
            let socket = self.socket.try_clone().map_err(|_| START_FAILED)?;
            let device = Ethernet::new(socket, self.mac, self.subnet, tunnel, enabled)
                .map_err(|_| START_FAILED)?;
            let run =
                Box::pin(NetStack::new(options).run(device.clone(), Arc::new(sink), stop.clone()));
            Ok((device, run))
        };
        match tokio::time::timeout(Duration::from_secs(45), configure)
            .await
            .unwrap_or(Err(START_FAILED))
        {
            Ok((device, run)) => Ok(Worker {
                engine,
                _home: home,
                policy,
                ipv6,
                device,
                stop,
                level,
                run,
            }),
            Err(code) => {
                engine.shutdown().await;
                Err(code)
            }
        }
    }
}

async fn serve(
    bytes: Vec<u8>,
    mac: [u8; 6],
    subnet: Subnet,
    stop: CancellationToken,
    ready: mpsc::SyncSender<Result<UnixDatagram, i32>>,
    selected: nodes::Picks,
    protection: protection::Protection,
    mut commands: tokio::sync::mpsc::UnboundedReceiver<nodes::Message>,
) {
    let monitor = Arc::new(monitor::Monitor::default());
    let _subscriber = tracing::subscriber::set_default(logs::GuestLog(monitor.clone()));
    let initial = async {
        let (raw, policy) = protection.prepare(&bytes)?;
        monitor.set_level(&raw);
        let (guest, host) = UnixDatagram::pair().map_err(|_| START_FAILED)?;
        for socket in [&guest, &host] {
            let socket = SockRef::from(socket);
            socket
                .set_send_buffer_size(64 * 1024)
                .map_err(|_| START_FAILED)?;
            socket
                .set_recv_buffer_size(256 * 1024)
                .map_err(|_| START_FAILED)?;
        }
        let link = Link {
            mac,
            subnet,
            socket: host,
            monitor: monitor.clone(),
        };
        let worker = link.prepare(raw, selected, policy).await?;
        Ok((guest, link, worker))
    };
    let (guest, link, mut worker) = match initial.await {
        Ok(result) => result,
        Err(code) => {
            let _ = ready.send(Err(code));
            return;
        }
    };
    if ready.send(Ok(guest)).is_err() {
        worker.engine.shutdown().await;
        return;
    }
    loop {
        let replacement = tokio::select! {
            _ = stop.cancelled() => None,
            _ = &mut worker.run => {
                worker.engine.shutdown().await;
                break;
            }
            swap = nodes::control(&worker.engine, &mut commands, &link, &worker.ipv6, &mut worker.policy) => swap,
            _ = worker.device.clone().advertise() => None,
            _ = monitor.sample(&worker.engine) => None,
        };
        worker.stop.cancel();
        worker.engine.close_all_connections();
        let _ = worker.run.await;
        worker.engine.shutdown().await;
        let Some((next, ack)) = replacement else {
            break;
        };
        let changed = *worker.ipv6.borrow() != *next.ipv6.borrow();
        worker = next;
        monitor.update_level(worker.level);
        if changed {
            worker.device.router_advertisement(*worker.ipv6.borrow());
        }
        let _ = ack.send(Some(0.into()));
    }
}

pub struct Session {
    commands: tokio::sync::mpsc::UnboundedSender<nodes::Message>,
    stop: CancellationToken,
    thread: std::thread::JoinHandle<()>,
}

#[cfg(test)]
fn start(
    bytes: Vec<u8>,
    mac: [u8; 6],
    selected: nodes::Picks,
) -> Result<(Session, UnixDatagram), i32> {
    start_protected(bytes, mac, selected, protection::Protection::default())
}

#[cfg(test)]
fn start_protected(
    bytes: Vec<u8>,
    mac: [u8; 6],
    selected: nodes::Picks,
    protection: protection::Protection,
) -> Result<(Session, UnixDatagram), i32> {
    start_on_subnet(
        bytes,
        mac,
        selected,
        protection,
        Subnet::new(u32::from_be_bytes([192, 168, 127, 0])).unwrap(),
    )
}

fn start_on_subnet(
    bytes: Vec<u8>,
    mac: [u8; 6],
    selected: nodes::Picks,
    protection: protection::Protection,
    subnet: Subnet,
) -> Result<(Session, UnixDatagram), i32> {
    let (commands, receiver) = tokio::sync::mpsc::unbounded_channel();
    let stop = CancellationToken::new();
    let token = stop.clone();
    let (send, receive) = mpsc::sync_channel(1);
    let thread = std::thread::Builder::new()
        .name("UTM FlClash".into())
        .stack_size(8 * 1024 * 1024)
        .spawn(move || {
            if let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                runtime.block_on(serve(
                    bytes, mac, subnet, token, send, selected, protection, receiver,
                ));
                runtime.shutdown_timeout(Duration::from_secs(2));
            }
        })
        .map_err(|_| START_FAILED)?;
    let socket = receive.recv().map_err(|_| START_FAILED)??;
    Ok((
        Session {
            commands,
            stop,
            thread,
        },
        socket,
    ))
}

/// # Safety
/// Supply a readable profile, six MAC bytes, an aligned private IPv4 /30 base in host order, optional NUL-terminated JSON picks and privacy settings, and a writable session slot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_start(
    bytes: *const u8,
    size: usize,
    mac: *const u8,
    network: u32,
    selected: *const std::ffi::c_char,
    privacy: *const std::ffi::c_char,
    source: crate::sources::Source,
    session: *mut *mut Session,
) -> i32 {
    if bytes.is_null() || size == 0 || mac.is_null() || session.is_null() {
        return INVALID_PROFILE;
    }
    std::panic::catch_unwind(|| {
        // SAFETY: the Swift buffers remain valid for this call. Only owned copies cross threads.
        let (bytes, mac) = unsafe {
            (
                std::slice::from_raw_parts(bytes, size).to_vec(),
                *mac.cast::<[u8; 6]>(),
            )
        };
        let picks = if selected.is_null() {
            nodes::Picks::new()
        } else {
            // SAFETY: selected is a JSON C string borrowed from Swift for this call.
            let data = unsafe { std::ffi::CStr::from_ptr(selected) };
            serde_json::from_slice(data.to_bytes()).map_err(|_| INVALID_PROFILE)?
        };
        let mut options = unsafe { protection::from_c_string(privacy) }?;
        options.source = source;
        let subnet = Subnet::new(network).ok_or(INVALID_PROFILE)?;
        start_on_subnet(bytes, mac, picks, options, subnet)
    })
    .unwrap_or(Err(START_FAILED))
    .map_or_else(
        |code| code,
        |(handle, socket)| {
            // SAFETY: Swift takes ownership of this box and the VM end of the socket pair.
            unsafe { session.write(Box::into_raw(Box::new(handle))) };
            socket.into_raw_fd()
        },
    )
}

/// # Safety
/// The caller must pass a live handle returned by utm_flclash_start exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_stop(session: *mut Session) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !session.is_null() {
            // SAFETY: exclusive ownership returns to Rust at the end of the VM's lifetime.
            let session = unsafe { Box::from_raw(session) };
            session.stop.cancel();
            let _ = session.thread.join();
        }
    }));
}

#[cfg(test)]
mod tests;
