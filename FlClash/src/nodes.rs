// SPDX-License-Identifier: GPL-3.0-or-later
//! A VM's control channel never leaves its process or its Concord runtime.
use crate::{Session, profile};
use concord_engine::{Engine, ProxyView, StatusRanges};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::ffi::{CStr, CString, c_char};
use std::ptr;
use std::sync::mpsc;
use std::time::Duration;
use tokio::sync::mpsc as channel;

pub type Picks = BTreeMap<String, String>;

pub enum Request {
    List,
    Monitor(Value),
    Reload(Vec<u8>, Picks, crate::protection::Protection),
    Connections,
    Disconnect(u64),
    Select(String, String),
    Delay(String, String),
}

pub type Message = (Request, mpsc::SyncSender<Option<Value>>);

fn members<'a>(names: impl Iterator<Item = &'a str>, kinds: &HashMap<&str, &str>) -> Vec<Value> {
    names
        .map(|name| json!({"name": name, "kind": kinds.get(name).copied().unwrap_or(name)}))
        .collect()
}

// Offline editing must not start an engine, fetch providers or make health probes.
pub fn preview(bytes: &[u8]) -> Option<Value> {
    let parsed = concord_config::load_raw(profile(bytes).ok()?, &Default::default()).ok()?;
    let mut kinds = HashMap::new();
    for node in &parsed.proxies {
        kinds.insert(node.name.as_str(), node.kind.type_name());
    }
    for group in &parsed.groups {
        kinds.insert(group.name.as_str(), group.kind.display_name());
    }
    let groups = parsed
        .groups
        .iter()
        .filter(|g| !g.hidden && !g.builtin_global)
        .map(|g| {
            let first = if g.default_selected.is_empty() {
                g.proxies.first()
            } else {
                Some(&g.default_selected)
            };
            json!({
                "name": g.name, "kind": g.kind.display_name(),
                "current": first.filter(|_| g.kind == concord_config::group::GroupKind::Select),
                "providers": !g.use_providers.is_empty(),
                "nodes": members(g.proxies.iter().map(String::as_str), &kinds)
            })
        })
        .collect::<Vec<_>>();
    Some(Value::Array(groups))
}

pub fn snapshot(engine: &Engine) -> Value {
    let views = engine.proxy_views();
    let kinds = views
        .proxies
        .iter()
        .map(|(name, view)| {
            (
                name.as_ref(),
                match view {
                    ProxyView::Node(node) => node.kind,
                    ProxyView::Group(group) => group.kind,
                },
            )
        })
        .collect();
    let groups = views
        .proxies
        .iter()
        .filter_map(|(_, view)| {
            let ProxyView::Group(g) = view else {
                return None;
            };
            if g.hidden {
                return None;
            }
            Some(json!({
                "name": g.name.as_ref(), "kind": g.kind, "current": g.now,
                "fixed": g.fixed.as_deref().filter(|s| !s.is_empty()), "providers": false,
                "nodes": members(g.all.iter().flatten().map(|s| s.as_ref()), &kinds)
            }))
        })
        .collect::<Vec<_>>();
    Value::Array(groups)
}

// Selectors can also move during a subscription refresh or a health check.
// Compare the actual picks, excluding per-flow load balancers and the built-in
// GLOBAL group (the VM always runs in rule mode).
fn exits(engine: &Engine, subnet: crate::Subnet) -> Picks {
    use concord_common::{Address, FlowMeta, InboundInfo, InboundKind, Network};
    let Some(runtime) = engine.packet_tunnel().runtime() else {
        return Picks::new();
    };
    let flow = FlowMeta {
        network: Network::Tcp,
        inbound: InboundInfo::new(InboundKind::Tun),
        src: (subnet.client, 0).into(),
        dst: Address::new("", 0),
        dscp: 0,
    };
    let out = &runtime.outbounds;
    let host_ips = |addr: &str| {
        let host = concord_common::addr::split_host_port(addr)
            .map(|(h, _)| h)
            .unwrap_or("");
        if host.is_empty() || host.parse::<std::net::IpAddr>().is_ok() {
            return String::new();
        }
        match runtime.dns.hosts().search(host, false) {
            (Some(hv), _) if !hv.is_domain => format!("{:?}", hv.ips),
            (Some(hv), _) => format!("domain:{:?}", hv.domain),
            _ => String::new(),
        }
    };
    out.groups()
        .iter()
        .filter(|g| g.name().as_ref() != "GLOBAL")
        .map(|g| {
            if g.is_load_balance() {
                let resolved = out.preview(g.name(), &flow, None);
                let exit = out
                    .exit_signature(&resolved, &flow, &host_ips)
                    .unwrap_or_else(|| g.name().to_string());
                return (g.name().to_string(), exit);
            }
            let pick = g.now(&flow);
            let exit = out
                .exit_signature(&out.preview(&pick, &flow, None), &flow, &host_ips)
                .unwrap_or(pick);
            (g.name().to_string(), exit)
        })
        .collect()
}

fn switched(engine: &Engine) {
    // This engine belongs to just one VM. Include DIRECT, other groups,
    // pooled transports and pending handshakes in the same cutover.
    engine.close_all_connections();
    engine.reset_resolver_connections();
    engine.clear_dns_cache();
    if let Some(runtime) = engine.packet_tunnel().runtime() {
        runtime.outbounds.reset_sessions();
    }
}

enum RouteUpdate {
    Installed,
    Selected,
    ProviderOrHealth,
}

fn refresh_routes(engine: &Engine, subnet: crate::Subnet, last: &mut Picks, update: RouteUpdate) {
    let current = exits(engine, subnet);
    if matches!(update, RouteUpdate::Selected)
        || current
            .iter()
            .any(|(name, exit)| last.get(name).is_some_and(|old| old != exit))
    {
        switched(engine);
    } else if matches!(update, RouteUpdate::ProviderOrHealth) {
        // A provider can update the rules in place without installing a runtime.
        engine.packet_tunnel().revalidate_packets();
    }
    *last = current;
}

pub(super) async fn control(
    engine: &std::sync::Arc<Engine>,
    receiver: &mut channel::UnboundedReceiver<Message>,
    link: &crate::Link,
    ipv6: &tokio::sync::watch::Sender<bool>,
    policy: &mut crate::protection::Policy,
) -> Option<(crate::Worker, mpsc::SyncSender<Option<Value>>)> {
    let monitor = &link.monitor;
    let subnet = link.subnet;
    let mut stamp = engine.watch_route(true).stamp;
    let mut last = exits(engine, subnet);
    loop {
        let (request, reply) = tokio::select! {
            biased;
            _ = monitor.route_changed() => {
                let current = engine.route_view().stamp;
                if current != stamp {
                    stamp = current;
                    refresh_routes(engine, subnet, &mut last, RouteUpdate::ProviderOrHealth);
                }
                continue;
            }
            message = receiver.recv() => message?,
        };
        let answer = match request {
            Request::List => Some(snapshot(engine)),
            Request::Connections => Some(crate::management::connections(engine)),
            Request::Disconnect(seq) => Some(crate::management::disconnect(engine, seq).into()),
            Request::Reload(bytes, picks, protection) => {
                let result = match protection.prepare(&bytes) {
                    Ok((raw, next)) if next.requires_restart(policy) => {
                        match link.prepare(raw, picks, next).await {
                            Ok(worker) => return Some((worker, reply)),
                            Err(code) => Err(code),
                        }
                    }
                    Ok((raw, next)) => {
                        next.stage(&engine.packet_tunnel());
                        let enabled = raw.general["ipv6"] == true;
                        let level = crate::monitor::Monitor::profile_level(&raw);
                        let result = tokio::time::timeout(
                            Duration::from_secs(45),
                            crate::install(engine, raw, picks),
                        )
                        .await
                        .unwrap_or(Err(crate::START_FAILED));
                        if result.is_ok() {
                            stamp = engine.route_view().stamp;
                            refresh_routes(engine, subnet, &mut last, RouteUpdate::Installed);
                            *policy = next;
                            monitor.update_level(level);
                        } else {
                            policy.stage(&engine.packet_tunnel());
                        }
                        if result.is_ok() && *ipv6.borrow() != enabled {
                            if !enabled {
                                switched(engine);
                            }
                            ipv6.send_replace(enabled);
                        }
                        result
                    }
                    Err(error) => Err(error),
                };
                Some(result.err().unwrap_or(0).into())
            }
            Request::Select(group, node) => engine.select(&group, &node).await.ok().map(|result| {
                if result.changed {
                    stamp = engine.route_view().stamp;
                    refresh_routes(engine, subnet, &mut last, RouteUpdate::Selected);
                }
                snapshot(engine)
            }),
            Request::Delay(group, node) => {
                let engine = engine.clone();
                tokio::spawn(async move {
                    let _ = reply.send(measure(&engine, &group, &node).await.map(Value::from));
                });
                continue;
            }
            Request::Monitor(command) => {
                let engine = engine.clone();
                let monitor = monitor.clone();
                tokio::spawn(async move {
                    let result = tokio::time::timeout(
                        Duration::from_secs(45),
                        monitor.inspect(&engine, subnet, &command),
                    )
                    .await
                    .ok()
                    .flatten();
                    let _ = reply.send(result);
                });
                continue;
            }
        };
        let _ = reply.send(answer);
    }
}

async fn measure(engine: &Engine, group: &str, node: &str) -> Option<i32> {
    let view = engine
        .proxy_views()
        .proxies
        .into_iter()
        .find_map(|(_, view)| match view {
            ProxyView::Group(g) if g.name.as_ref() == group && !g.hidden => Some(g),
            _ => None,
        })?;
    let (_, target) = engine
        .group_targets(group)
        .into_iter()
        .find(|(name, _)| name == node)?;
    let expected = StatusRanges::parse(view.expected_status.as_deref().unwrap_or_default())
        .unwrap_or_default();
    let test = engine.prepare_delay(&view.test_url, expected, 5000);
    Some(
        tokio::time::timeout(Duration::from_secs(6), test.run(&target, node))
            .await
            .map_or(-1, |r| r.value),
    )
}

impl Session {
    pub(crate) fn request(&self, request: Request) -> Option<Value> {
        let (tx, rx) = mpsc::sync_channel(1);
        self.commands.send((request, tx)).ok()?;
        rx.recv().ok()?
    }
}

pub(crate) fn response(
    call: impl FnOnce() -> Option<Value> + std::panic::UnwindSafe,
) -> *mut c_char {
    std::panic::catch_unwind(call)
        .ok()
        .flatten()
        .and_then(|v| CString::new(v.to_string()).ok())
        .map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// The caller supplies a readable profile buffer of the specified size.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_preview(bytes: *const u8, size: usize) -> *mut c_char {
    if bytes.is_null() || size == 0 {
        return ptr::null_mut();
    }
    response(|| {
        // SAFETY: only the copied profile is passed to the parser's larger stack.
        let owned = unsafe { std::slice::from_raw_parts(bytes, size) }.to_vec();
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(move || preview(&owned))
            .ok()?
            .join()
            .ok()?
    })
}

/// # Safety
/// Swift retains the session and NUL-terminated strings for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_nodes(
    session: *const Session,
    group: *const c_char,
    node: *const c_char,
    delay: bool,
) -> *mut c_char {
    if session.is_null() {
        return ptr::null_mut();
    }
    response(std::panic::AssertUnwindSafe(|| {
        let request = if group.is_null() && node.is_null() && !delay {
            Request::List
        } else if !group.is_null() && !node.is_null() {
            // SAFETY: both pointers are valid C strings borrowed from Swift.
            let (group, node) = unsafe { (CStr::from_ptr(group), CStr::from_ptr(node)) };
            let (group, node) = (
                group.to_str().ok()?.to_owned(),
                node.to_str().ok()?.to_owned(),
            );
            if delay {
                Request::Delay(group, node)
            } else {
                Request::Select(group, node)
            }
        } else {
            return None;
        };
        // SAFETY: the owning Swift object cannot deinitialize while its method runs.
        unsafe { &*session }.request(request)
    }))
}

/// # Safety
/// The caller returns an owned JSON string from the two functions above exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_free(result: *mut c_char) {
    let _ = std::panic::catch_unwind(|| {
        if !result.is_null() {
            // SAFETY: response allocated this string with CString::into_raw.
            drop(unsafe { CString::from_raw(result) });
        }
    });
}
