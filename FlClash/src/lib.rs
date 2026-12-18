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

pub(crate) fn field<'a>(map: &'a concord_config::Map, key: &str) -> Option<&'a serde_json::Value> {
    map.iter()
        .find(|(k, _)| k.eq_ignore_ascii_case(key))
        .map(|(_, v)| v)
}

pub(crate) fn remove_ci(map: &mut concord_config::Map, key: &str) {
    map.retain(|k, _| !k.eq_ignore_ascii_case(key));
}

fn proxy_key_eq(actual: &str, canonical: &str) -> bool {
    actual.len() == canonical.len()
        && actual.bytes().zip(canonical.bytes()).all(|(a, b)| {
            let folded = if a == b'_' {
                b'-'
            } else {
                a.to_ascii_lowercase()
            };
            folded == b
        })
}

pub(crate) fn proxy_field<'a>(
    map: &'a concord_config::Map,
    key: &str,
) -> Option<&'a serde_json::Value> {
    map.iter()
        .find(|(k, _)| proxy_key_eq(k, key))
        .map(|(_, v)| v)
}

fn remove_proxy_field(map: &mut concord_config::Map, key: &str) {
    map.retain(|k, _| !proxy_key_eq(k, key));
}

pub(crate) fn lenient_bool(map: &concord_config::Map, key: &str) -> bool {
    field(map, key)
        .and_then(concord_config::lenient::to_bool)
        .unwrap_or(false)
}

pub(crate) fn lenient_str(map: &concord_config::Map, key: &str) -> Option<String> {
    field(map, key).and_then(concord_config::lenient::scalar_text)
}

pub(crate) fn proxy_str(map: &concord_config::Map, key: &str) -> Option<String> {
    proxy_field(map, key).and_then(concord_config::lenient::scalar_text)
}

pub(crate) fn lenient_strings(map: &concord_config::Map, key: &str) -> Option<Vec<String>> {
    match field(map, key)? {
        serde_json::Value::Null => Some(Vec::new()),
        serde_json::Value::Array(items) => items
            .iter()
            .map(|item| match item {
                serde_json::Value::Null => Some(String::new()),
                other => concord_config::lenient::scalar_text(other),
            })
            .collect(),
        other => concord_config::lenient::scalar_text(other).map(|s| vec![s]),
    }
}

fn group_uses_providers(group: &concord_config::Map) -> bool {
    lenient_strings(group, "use").is_some_and(|u| u.iter().any(|s| !s.is_empty()))
        || lenient_bool(group, "include-all")
        || lenient_bool(group, "include-all-proxies")
        || lenient_bool(group, "include-all-providers")
}

fn excludes_proxy_type(group: &concord_config::Map, target: &str) -> bool {
    lenient_str(group, "exclude-type").is_some_and(|s| {
        s.split('|')
            .any(|item| item.trim().eq_ignore_ascii_case(target))
    })
}

fn excludes_unsafe_auto_types(group: &concord_config::Map) -> bool {
    excludes_proxy_type(group, "direct") && excludes_proxy_type(group, "rematch")
}

fn ensure_excludes_unsafe_types(map: &mut concord_config::Map) {
    if excludes_unsafe_auto_types(map) {
        return;
    }
    let mut excluded = lenient_str(map, "exclude-type").unwrap_or_default();
    for kind in ["direct", "rematch"] {
        if !excludes_proxy_type(map, kind) {
            if excluded.trim().is_empty() {
                excluded = kind.to_owned();
            } else {
                excluded = format!("{excluded}|{kind}");
            }
        }
    }
    remove_ci(map, "exclude-type");
    map.insert("exclude-type".into(), excluded.into());
}

fn profile(bytes: &[u8]) -> Result<RawConfig, i32> {
    read_profile(bytes).map(|(raw, _)| raw)
}

fn read_profile(bytes: &[u8]) -> Result<(RawConfig, bool), i32> {
    let plain = concord_config::crypt::decrypt_config(bytes, &[]).map_err(|_| INVALID_PROFILE)?;
    let text = std::str::from_utf8(&plain).map_err(|_| INVALID_PROFILE)?;
    let doc = concord_config::yaml::parse_document(text.trim_start_matches('\u{feff}'))
        .map_err(|_| INVALID_PROFILE)?;
    let has_dns = field(&doc.root, "dns").is_some();
    let ipv6 = lenient_bool(&doc.root, "ipv6");
    let mut raw = RawConfig::from_document(doc).map_err(|_| INVALID_PROFILE)?;
    if raw.rules.is_empty()
        || !lenient_str(&raw.general, "mode")
            .is_some_and(|m| m.eq_ignore_ascii_case("rule"))
    {
        return Err(INVALID_PROFILE);
    }
    // Concord otherwise selects DIRECT when no rule accepts a flow, including UDP
    // sent to a proxy that only handles TCP, or when a rematch sub-rule finishes.
    raw.rules.push("MATCH,REJECT");
    for sub in raw.sub_rules.values_mut() {
        sub.push("MATCH,REJECT".to_owned());
    }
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
        remove_ci(&mut raw.general, key);
        if let Some(default) = defaults.general.get(key) {
            raw.general.insert(key.into(), default.clone());
        }
    }
    remove_ci(&mut raw.general, "find-process-mode");
    raw.general.insert("find-process-mode".into(), "off".into());
    remove_ci(&mut raw.general, "ipv6");
    raw.general.insert("ipv6".into(), ipv6.into());
    if !ipv6 {
        remove_ci(&mut raw.dns, "ipv6");
        raw.dns.insert("ipv6".into(), false.into());
    }
    remove_ci(&mut raw.dns, "listen");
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
        remove_proxy_field(proxy, "interface-name");
        remove_proxy_field(proxy, "routing-mark");
    }
    let is_unsafe_auto_kind =
        |kind: &str| kind.eq_ignore_ascii_case("direct") || kind.eq_ignore_ascii_case("rematch");
    let mut direct_nodes: std::collections::HashSet<String> = raw
        .proxies
        .iter()
        .filter_map(|p| {
            let kind = proxy_str(p, "type")?;
            is_unsafe_auto_kind(&kind)
                .then(|| proxy_str(p, "name"))
                .flatten()
        })
        .collect();
    for provider in raw.proxy_providers.values_mut() {
        let prefix = field(provider, "override")
            .and_then(|v| v.as_object())
            .and_then(|o| lenient_str(o, "additional-prefix"))
            .unwrap_or_default();
        let suffix = field(provider, "override")
            .and_then(|v| v.as_object())
            .and_then(|o| lenient_str(o, "additional-suffix"))
            .unwrap_or_default();
        for (key, value) in provider.iter_mut() {
            if key.eq_ignore_ascii_case("payload")
                && let Some(items) = value.as_array_mut()
            {
                items.retain(|v| {
                    let Some(p) = v.as_object() else {
                        return true;
                    };
                    let unsafe_item =
                        proxy_str(p, "type").is_some_and(|k| is_unsafe_auto_kind(&k));
                    if unsafe_item && let Some(name) = proxy_str(p, "name") {
                        if !prefix.is_empty() || !suffix.is_empty() {
                            direct_nodes.insert(format!("{prefix}{name}{suffix}"));
                        }
                        direct_nodes.insert(name);
                    }
                    !unsafe_item
                });
                for proxy in items.iter_mut().filter_map(|v| v.as_object_mut()) {
                    remove_proxy_field(proxy, "interface-name");
                    remove_proxy_field(proxy, "routing-mark");
                }
            }
        }
        ensure_excludes_unsafe_types(provider);
        let next_override = match field(provider, "override") {
            None | Some(serde_json::Value::Null) => Some(concord_config::Map::new()),
            Some(serde_json::Value::Object(existing)) => Some(existing.clone()),
            Some(_) => None,
        };
        if let Some(mut over) = next_override {
            remove_proxy_field(&mut over, "interface-name");
            remove_proxy_field(&mut over, "routing-mark");
            over.insert("interface-name".into(), "".into());
            over.insert("routing-mark".into(), serde_json::json!(0));
            remove_ci(provider, "override");
            provider.insert("override".into(), serde_json::Value::Object(over));
        }
    }
    let is_direct_target = |name: &str| {
        name.eq_ignore_ascii_case("DIRECT")
            || name.eq_ignore_ascii_case("COMPATIBLE")
            || direct_nodes.contains(name)
    };
    for group in &mut raw.proxy_groups {
        let replace_fb = match field(group, "empty-fallback") {
            None | Some(serde_json::Value::Null) => true,
            Some(other) => concord_config::lenient::scalar_text(other)
                .is_some_and(|s| s.trim().is_empty() || is_direct_target(s.trim())),
        };
        if replace_fb {
            remove_ci(group, "empty-fallback");
            group.insert("empty-fallback".into(), "REJECT".into());
        }
    }
    let mut direct_selects = std::collections::HashSet::new();
    loop {
        let mut changed = false;
        for group in &raw.proxy_groups {
            let Some(name) = lenient_str(group, "name") else {
                continue;
            };
            if direct_selects.contains(&name) {
                continue;
            }
            let is_select = lenient_str(group, "type")
                .is_some_and(|kind| kind.eq_ignore_ascii_case("select"));
            let is_hidden = lenient_bool(group, "hidden");
            if !is_select || is_hidden {
                continue;
            }
            let listed_direct = lenient_strings(group, "proxies").is_some_and(|list| {
                list.iter()
                    .any(|entry| is_direct_target(entry) || direct_selects.contains(entry))
            });
            let provider_direct =
                group_uses_providers(group) && !excludes_unsafe_auto_types(group);
            if listed_direct || provider_direct {
                direct_selects.insert(name);
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    for group in &mut raw.proxy_groups {
        let is_hidden = lenient_bool(group, "hidden");
        let auto = lenient_str(group, "type")
            .is_some_and(|kind| !kind.eq_ignore_ascii_case("select") || is_hidden);
        if !auto {
            continue;
        }
        let uses_providers = group_uses_providers(group);
        if let Some(mut list) = lenient_strings(group, "proxies")
            && !list.is_empty()
        {
            list.retain(|name| !is_direct_target(name) && !direct_selects.contains(name));
            if list.is_empty() && !uses_providers {
                list.push("REJECT".into());
            }
            let sanitized =
                serde_json::Value::Array(list.into_iter().map(serde_json::Value::String).collect());
            if let Some((_, slot)) = group
                .iter_mut()
                .find(|(k, _)| k.eq_ignore_ascii_case("proxies"))
            {
                *slot = sanitized;
            } else {
                group.insert("proxies".into(), sanitized);
            }
        }
        if uses_providers {
            ensure_excludes_unsafe_types(group);
        }
    }
    raw.tun = defaults.tun;
    raw.mesh.clear();
    raw.mitm = defaults.mitm;
    raw.ntp = defaults.ntp;
    raw.experimental = defaults.experimental;
    for key in [
        "listeners",
        "tunnels",
        "ss-config",
        "vmess-config",
        "tuic-server",
    ] {
        remove_ci(&mut raw.extra, key);
        remove_ci(&mut raw.general, key);
    }
    Ok((raw, has_dns))
}

fn bootstrap_profile(
    raw: &RawConfig,
    selected: &nodes::Picks,
) -> Option<(RawConfig, nodes::Picks)> {
    if raw.proxies.is_empty() {
        return None;
    }
    let mut dns = raw.dns.clone();
    for key in [
        "nameserver-policy",
        "proxy-server-nameserver-policy",
        "fake-ip-filter",
        "fallback",
        "fallback-filter",
    ] {
        remove_ci(&mut dns, key);
    }
    let mut boot = RawConfig {
        general: raw.general.clone(),
        dns,
        hosts: raw.hosts.clone(),
        tls: raw.tls.clone(),
        proxies: raw.proxies.clone(),
        proxy_groups: raw.proxy_groups.clone(),
        ..RawConfig::default()
    };
    for group in &mut boot.proxy_groups {
        remove_ci(group, "use");
        remove_ci(group, "include-all-providers");
        let has_all =
            lenient_bool(group, "include-all") || lenient_bool(group, "include-all-proxies");
        let empty = lenient_strings(group, "proxies")
            .is_none_or(|list| list.iter().all(String::is_empty));
        if empty && !has_all {
            remove_ci(group, "proxies");
            group.insert("proxies".into(), serde_json::json!(["REJECT"]));
        }
    }
    let static_proxies: std::collections::HashSet<String> = boot
        .proxies
        .iter()
        .filter_map(|p| proxy_str(p, "name"))
        .collect();
    let boot_selected: nodes::Picks = selected
        .iter()
        .filter(|(group_name, chosen)| {
            let Some(group) = boot
                .proxy_groups
                .iter()
                .find(|g| lenient_str(g, "name").as_deref() == Some(group_name.as_str()))
            else {
                return false;
            };
            let in_list = lenient_strings(group, "proxies")
                .is_some_and(|list| list.iter().any(|entry| entry == chosen.as_str()));
            let has_all =
                lenient_bool(group, "include-all") || lenient_bool(group, "include-all-proxies");
            in_list
                || (has_all
                    && !excludes_proxy_type(group, "direct")
                    && !excludes_proxy_type(group, "rematch")
                    && static_proxies.contains(chosen.as_str()))
                || (has_all
                    && static_proxies.contains(chosen.as_str())
                    && boot.proxies.iter().any(|p| {
                        proxy_str(p, "name").as_deref() == Some(chosen.as_str())
                            && !proxy_str(p, "type").is_some_and(|t| {
                                t.eq_ignore_ascii_case("direct")
                                    || t.eq_ignore_ascii_case("rematch")
                            })
                    }))
        })
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    boot.rules.push("MATCH,REJECT");
    Some((boot, boot_selected))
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
                && let Some((boot, boot_selected)) = bootstrap_profile(&raw, &selected)
            {
                let fallback = (!boot_selected.is_empty()).then(|| boot.clone());
                if install(&engine, boot, boot_selected).await.is_err()
                    && let Some(boot) = fallback
                {
                    let _ = install(&engine, boot, nodes::Picks::new()).await;
                }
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
