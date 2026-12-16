// SPDX-License-Identifier: GPL-3.0-or-later
//! An isolated Concord engine and Ethernet endpoint for each Apple VM.
mod ethernet;
mod nodes;

use concord_common::{CoreOptions, NullSink};
use concord_config::RawConfig;
use concord_engine::{Engine, EngineConfig, ProfileSource, SetupRequest};
use concord_platform::NativePlatform;
use concord_tun::{DnsConfig, DnsMatcher, HandlerSink, IpStack, NetStack, StackOptions};
use ethernet::Ethernet;
use socket2::SockRef;
use std::os::fd::IntoRawFd;
use std::os::unix::net::UnixDatagram;
use std::sync::{Arc, mpsc};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

const INVALID_PROFILE: i32 = -1;
const START_FAILED: i32 = -2;
const STALE_SELECTION: i32 = -3;

fn profile(bytes: &[u8]) -> Result<RawConfig, i32> {
    let mut raw = concord_config::parse_raw(bytes).map_err(|_| INVALID_PROFILE)?;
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
    ] {
        raw.general
            .insert(key.into(), defaults.general[key].clone());
    }
    raw.general.insert("find-process-mode".into(), "off".into());
    raw.general.insert("ipv6".into(), false.into());
    raw.dns.insert("ipv6".into(), false.into());
    raw.dns.insert("listen".into(), "".into());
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
    Ok(raw)
}

async fn serve(
    bytes: Vec<u8>,
    mac: [u8; 6],
    stop: CancellationToken,
    ready: mpsc::SyncSender<Result<UnixDatagram, i32>>,
    selected: nodes::Picks,
    commands: tokio::sync::mpsc::UnboundedReceiver<nodes::Message>,
) {
    let Ok(raw) = profile(&bytes) else {
        let _ = ready.send(Err(INVALID_PROFILE));
        return;
    };
    let Ok(home) = tempfile::Builder::new().prefix("utm-concord-").tempdir() else {
        return;
    };
    let Some(path) = home.path().to_str() else {
        return;
    };
    let engine = Engine::new(EngineConfig {
        platform: Arc::new(NativePlatform::new()),
        android: false,
        sink: Arc::new(NullSink),
    });
    let configure = async {
        engine.init_async(path, 0).await.map_err(|_| START_FAILED)?;
        engine
            .setup(SetupRequest {
                source: ProfileSource::InMemory(Box::new(raw)),
                selected: selected.clone(),
                options: CoreOptions {
                    memory_watchdog: Some(false),
                    ..Default::default()
                },
            })
            .await
            .map_err(|_| INVALID_PROFILE)?;
        // A previously saved choice must never silently turn into the first
        // node of a rewritten profile (which might be DIRECT).
        if !selected.is_empty() {
            let views = engine.proxy_views();
            for (name, node) in &selected {
                let valid = views.proxies.iter().any(|(_, view)| {
                    matches!(view, concord_engine::ProxyView::Group(g) if !g.hidden && g.name.as_ref() == name
                        && g.all.as_ref().is_some_and(|list| list.iter().any(|item| item.as_ref() == node))
                        && (g.fixed.as_ref().or(g.now.as_ref()) == Some(node)))
                });
                if !valid {
                    return Err(STALE_SELECTION);
                }
            }
        }
        // Setup installs the tunnel. Do not call start_listeners, which would also
        // enable the host's network services and OS TUN.
        let tunnel = engine.packet_tunnel();
        let mut options = StackOptions::new(engine.tasks());
        options.disable_icmp_forwarding = true;
        options.dns = Some(Arc::new(DnsConfig {
            matcher: DnsMatcher::parse(["any:53"]).map_err(|_| START_FAILED)?,
            handler: tunnel.live_dns(),
        }));
        let sink = HandlerSink::new(Arc::new(tunnel), "UTM", options.tasks.clone());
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
        let device = Ethernet::new(host, mac).map_err(|_| START_FAILED)?;
        Ok((
            guest,
            NetStack::new(options).run(device, Arc::new(sink), stop.clone()),
        ))
    };
    match tokio::time::timeout(Duration::from_secs(45), configure).await {
        Ok(Ok((guest, run))) => {
            if ready.send(Ok(guest)).is_ok() {
                tokio::select! {
                    _ = run => {}
                    _ = nodes::control(&engine, commands) => {}
                }
            }
        }
        Ok(Err(code)) => {
            let _ = ready.send(Err(code));
        }
        Err(_) => {
            let _ = ready.send(Err(START_FAILED));
        }
    }
    engine.shutdown().await;
}

pub struct Session {
    commands: tokio::sync::mpsc::UnboundedSender<nodes::Message>,
    stop: CancellationToken,
    thread: std::thread::JoinHandle<()>,
}

fn start(
    bytes: Vec<u8>,
    mac: [u8; 6],
    selected: nodes::Picks,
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
                runtime.block_on(serve(bytes, mac, token, send, selected, receiver));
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
/// Supply a readable profile, six MAC bytes, optional NUL-terminated JSON picks and a writable session slot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_start(
    bytes: *const u8,
    size: usize,
    mac: *const u8,
    selected: *const std::ffi::c_char,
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
        start(bytes, mac, picks)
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
    if !session.is_null() {
        // SAFETY: exclusive ownership returns to Rust at the end of the VM's lifetime.
        let session = unsafe { Box::from_raw(session) };
        session.stop.cancel();
        let _ = session.thread.join();
    }
}

#[cfg(test)]
mod tests;
