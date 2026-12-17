// SPDX-License-Identifier: GPL-3.0-or-later
use super::{ETHERNET, Ethernet, MTU, ipv6};
use concord_common::{Address, FlowMeta, InboundInfo, InboundKind, Network, SockOpts};
use concord_net::Sockets;
use concord_netstack::wire::{build_echo_reply, parse_ip};
use concord_tunnel::{ExplainFlow, Tunnel};
use std::net::IpAddr;
use std::sync::Arc;
use std::time::Duration;

// Concord has TCP/UDP rule evaluation but no ICMP policy type. Require both
// evaluations to select an explicit IP or catch-all DIRECT rule, never infer
// permission from a port, transport, default, or proxy group.
pub(crate) async fn permits_echo(tunnel: &Tunnel, source: IpAddr, dest: IpAddr) -> bool {
    if concord_tunnel::is_forbidden_direct_ip(dest) {
        return false;
    }
    for network in [Network::Tcp, Network::Udp] {
        let mut inbound = InboundInfo::new(InboundKind::Tun);
        inbound.name = Arc::from("UTM");
        let flow = ExplainFlow {
            meta: FlowMeta {
                network,
                inbound,
                src: (source, 0).into(),
                dst: Address::Socket((dest, 0).into()),
                dscp: 0,
            },
            dst_ip: Some(dest),
            sniff_host: None,
            dscp: 0,
            process: None,
        };
        let Ok(route) = tunnel.explain_flow(flow).await else {
            return false;
        };
        if route.target != "DIRECT" || !matches!(route.rule.as_str(), "IPCIDR" | "GeoIP" | "Match")
        {
            return false;
        }
    }
    true
}

impl Ethernet {
    pub(super) fn echo(&self, packet: &[u8]) -> Option<()> {
        let ip = parse_ip(packet).ok()?;
        let mut frame = [0; ETHERNET + MTU];
        let size = build_echo_reply(&mut frame[ETHERNET..], &ip)?;
        if ip.l4.len() < 8 {
            return None;
        }
        let (src, dst) = (ip.src, ip.dst);
        self.header(
            &mut frame,
            self.client,
            if dst.is_ipv4() { 0x0800 } else { 0x86dd },
        );
        let reply = frame[..ETHERNET + size].to_vec();
        if dst == IpAddr::from(self.subnet.router) || dst == IpAddr::from(ipv6::GATEWAY) {
            let _ = self.socket.try_send(&reply);
            return None;
        }
        let runtime = self.tunnel.runtime()?;
        if runtime.dns.is_fake_ip(dst) || concord_tunnel::is_forbidden_direct_ip(dst) {
            return None;
        }
        let permit = self.probes.clone().try_acquire_owned().ok()?;
        let msg = ip.l4.to_vec();
        let nic = self.clone();
        tokio::spawn(async move {
            let _permit = permit;
            if !permits_echo(&nic.tunnel, src, dst).await
                || !nic
                    .tunnel
                    .runtime()
                    .is_some_and(|r| Arc::ptr_eq(&r, &runtime))
            {
                return;
            }
            let sockets = Sockets::new(runtime.platform.clone());
            if sockets
                .ping(dst, &msg, &SockOpts::default(), Duration::from_secs(3))
                .await
                .is_ok()
            {
                let _ = nic.socket.try_send(&reply);
            }
        });
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use concord_engine::{Engine, EngineConfig};

    #[test]
    fn echo_requires_an_explicit_transport_independent_direct_rule() {
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(|| {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                runtime.block_on(async {
                    let engine = Engine::new(EngineConfig {
                        platform: Arc::new(concord_platform::NativePlatform::new()),
                        sink: Arc::new(concord_common::NullSink),
                        android: false,
                    });
                    engine.packet_tunnel().stage_packet_policy(
                        concord_tunnel::PacketPolicy {
                            guard_webrtc: true,
                            ..Default::default()
                        },
                        None,
                    );
                    let home = tempfile::tempdir().unwrap();
                    engine
                        .init_async(home.path().to_str().unwrap(), 0)
                        .await
                        .unwrap();
                    for (rule, expected) in [
                        ("MATCH,REJECT", false),
                        ("IP-CIDR,192.0.2.42/32,DIRECT", true),
                        ("IP-CIDR,192.0.2.43/32,DIRECT", false),
                        ("NETWORK,TCP,DIRECT", false),
                        ("MATCH,DIRECT", true),
                    ] {
                        let raw = crate::profile(format!("rules:\n  - {rule}").as_bytes()).unwrap();
                        crate::install(&engine, raw, Default::default())
                            .await
                            .unwrap();
                        assert_eq!(
                            permits_echo(
                                &engine.packet_tunnel(),
                                IpAddr::from(super::super::CLIENT),
                                IpAddr::from([192, 0, 2, 42])
                            )
                            .await,
                            expected,
                            "{rule}"
                        );
                    }
                    engine.shutdown().await;
                });
            })
            .unwrap()
            .join()
            .unwrap();
    }
}
