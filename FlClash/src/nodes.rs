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
    Select(String, String, bool),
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

pub(super) async fn control(
    engine: &std::sync::Arc<Engine>,
    receiver: &mut channel::UnboundedReceiver<Message>,
    link: &crate::Link,
    ipv6: &tokio::sync::watch::Sender<bool>,
    policy: &concord_tunnel::PacketPolicy,
) -> Option<(crate::Worker, mpsc::SyncSender<Option<Value>>)> {
    let monitor = &link.monitor;
    while let Some((request, reply)) = receiver.recv().await {
        let answer = match request {
            Request::List => Some(snapshot(engine)),
            Request::Connections => Some(crate::management::connections(engine)),
            Request::Disconnect(seq) => Some(crate::management::disconnect(engine, seq).into()),
            Request::Reload(bytes, picks, protection) => {
                let result = match protection.prepare(&bytes) {
                    Ok((raw, next)) if &next != policy => {
                        match link.prepare(raw, picks, next).await {
                            Ok(worker) => return Some((worker, reply)),
                            Err(code) => Err(code),
                        }
                    }
                    Ok((raw, _)) => {
                        let enabled = raw.general["ipv6"] == true;
                        let level = crate::monitor::Monitor::profile_level(&raw);
                        let result = crate::install(engine, raw, picks).await;
                        if result.is_ok() {
                            monitor.update_level(level);
                        }
                        if result.is_ok() && *ipv6.borrow() != enabled {
                            ipv6.send_replace(enabled);
                        }
                        result
                    }
                    Err(error) => Err(error),
                };
                Some(result.err().unwrap_or(0).into())
            }
            Request::Select(group, node, reconnect) => {
                // Capture only pre-switch flows using this group. A connection established
                // while a fallback probe runs may already be on the new node.
                let old = if reconnect {
                    engine
                        .connections()
                        .iter()
                        .filter(|c| c.chains.iter().any(|n| n.as_ref() == group))
                        .map(|c| c.seq)
                        .collect::<Vec<_>>()
                } else {
                    Vec::new()
                };
                engine.select(&group, &node).await.ok().map(|result| {
                    if result.changed {
                        if !old.is_empty() {
                            engine.close_connections_by_seq(&old);
                        }
                        engine.reset_resolver_connections();
                        engine.clear_dns_cache();
                    }
                    snapshot(engine)
                })
            }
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
                        monitor.inspect(&engine, &command),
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
    None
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
    reconnect: bool,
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
                Request::Select(group, node, reconnect)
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
    if !result.is_null() {
        // SAFETY: response allocated this string with CString::into_raw.
        drop(unsafe { CString::from_raw(result) });
    }
}
