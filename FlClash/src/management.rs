// SPDX-License-Identifier: GPL-3.0-or-later
use crate::nodes::{self, Request};
use crate::{INVALID_PROFILE, START_FAILED, Session};
use concord_common::InboundKind;
use concord_engine::Engine;
use serde_json::{Value, json};
use std::ffi::{CStr, c_char};
use std::panic::AssertUnwindSafe;
use std::sync::atomic::Ordering;
use std::time::UNIX_EPOCH;

fn guest_connections(
    engine: &Engine,
) -> impl Iterator<Item = std::sync::Arc<concord_common::ConnRecord>> {
    engine
        .connections()
        .into_iter()
        .filter(|c| c.meta.inbound.kind == InboundKind::Tun && !c.is_closed())
}

pub fn connections(engine: &Engine) -> Value {
    let mut records: Vec<_> = guest_connections(engine).collect();
    records.sort_unstable_by_key(|c| std::cmp::Reverse(c.seq));
    let (up, down) = engine.traffic_total(false);
    let rows = records.iter().map(|c| {
        let meta = &c.meta;
        let host = if meta.host.is_empty() { &meta.sniff_host } else { &meta.host };
        json!({
            "id": c.seq, "network": meta.network.as_str(), "source": meta.src.to_string(),
            "host": host.as_str(), "ip": meta.dst_ip.map(|ip| ip.to_string()), "port": meta.dst_port,
            "rule": c.rule.as_ref(), "payload": c.rule_payload.as_ref(),
            "chain": c.chains.iter().rev().map(|s| s.as_ref()).collect::<Vec<_>>(),
            "started": c.start.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs(),
            "upload": c.upload.load(Ordering::Relaxed), "download": c.download.load(Ordering::Relaxed),
        })
    }).collect::<Vec<_>>();
    json!({"upload": up, "download": down, "rows": rows})
}

// Sequence numbers begin at 1. Never close the engine's own provider or health-check traffic.
pub fn disconnect(engine: &Engine, seq: u64) -> usize {
    let ids = guest_connections(engine)
        .filter(|c| seq == 0 || c.seq == seq)
        .map(|c| c.seq)
        .collect::<Vec<_>>();
    engine.close_connections_by_seq(&ids);
    ids.len()
}

// Preserve full rule profiles. Only plain node lists receive an implicit proxy-only route.
pub fn subscription(bytes: &[u8]) -> Option<String> {
    let text = std::str::from_utf8(bytes)
        .ok()?
        .trim_start_matches('\u{feff}')
        .trim();
    let proxies = match concord_config::yaml::parse_document(text) {
        Ok(doc) if doc.rules.is_some() || doc.root.contains_key("rules") => {
            nodes::preview(bytes)?;
            return Some(text.to_owned());
        }
        Ok(doc)
            if doc.root.contains_key("proxies")
                && !doc.root.contains_key("proxy-groups")
                && !doc.root.contains_key("mode") =>
        {
            concord_config::parse_provider_content_bounded(bytes, None, 16 * 1024 * 1024).ok()?
        }
        Ok(_) => return None,
        Err(_) => concord_config::share_link::decode_subscription_bytes(text.as_bytes()).ok()?,
    };
    let mut names = Vec::new();
    for proxy in &proxies {
        let name = crate::proxy_str(proxy, "name")?;
        if name.is_empty()
            || matches!(
                name.as_str(),
                "DIRECT" | "REJECT" | "GLOBAL" | "PROXY" | "COMPATIBLE" | "PASS"
            )
        {
            return None;
        }
        names.push(name);
    }
    if names.is_empty() {
        return None;
    }
    let value = json!({"mode":"rule", "proxies": proxies,
        "proxy-groups":[{"name":"PROXY","type":"select","proxies":names}],
        "rules":["MATCH,PROXY"]});
    let normalized = value.to_string();
    let groups = nodes::preview(normalized.as_bytes())?;
    if groups.get(0)?.get("nodes")?.as_array()?.is_empty() {
        return None;
    }
    Some(normalized)
}

/// # Safety
/// The caller borrows a readable buffer for the duration of the operation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_subscription(bytes: *const u8, size: usize) -> *mut c_char {
    if bytes.is_null() || size == 0 || size > 16 * 1024 * 1024 {
        return std::ptr::null_mut();
    }
    nodes::response(|| {
        // SAFETY: the data is copied before the parser thread starts.
        let data = unsafe { std::slice::from_raw_parts(bytes, size) }.to_vec();
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(move || subscription(&data))
            .ok()?
            .join()
            .ok()?
            .map(Value::String)
    })
}

/// # Safety
/// Swift retains the session, profile buffer and NUL-terminated JSON picks and privacy settings until return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_reload(
    session: *const Session,
    bytes: *const u8,
    size: usize,
    selected: *const c_char,
    privacy: *const c_char,
    source: crate::sources::Source,
) -> i32 {
    if session.is_null() || bytes.is_null() || size == 0 || selected.is_null() {
        return INVALID_PROFILE;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: all arguments are borrowed for this call and the channel receives owned copies.
        let (session, data, json) = unsafe {
            (
                &*session,
                std::slice::from_raw_parts(bytes, size),
                CStr::from_ptr(selected),
            )
        };
        let Ok(picks) = serde_json::from_slice(json.to_bytes()) else {
            return INVALID_PROFILE;
        };
        let Ok(mut protection) = (unsafe { crate::protection::from_c_string(privacy) }) else {
            return INVALID_PROFILE;
        };
        protection.source = source;
        session
            .request(Request::Reload(data.to_vec(), picks, protection))
            .and_then(|v| v.as_i64())
            .map_or(START_FAILED, |n| n as i32)
    }))
    .unwrap_or(START_FAILED)
}

/// # Safety
/// The session must be retained until return. Free the JSON with utm_flclash_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_connections(session: *const Session) -> *mut c_char {
    nodes::response(AssertUnwindSafe(|| {
        // SAFETY: Swift owns the session while the request is processed.
        unsafe { session.as_ref() }?.request(Request::Connections)
    }))
}

/// # Safety
/// The session must be retained until return. Zero selects all active guest flows.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_disconnect(session: *const Session, seq: u64) -> i64 {
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Swift owns the session while the request is processed.
        unsafe { session.as_ref() }?
            .request(Request::Disconnect(seq))?
            .as_i64()
    }))
    .ok()
    .flatten()
    .unwrap_or(-1)
}
