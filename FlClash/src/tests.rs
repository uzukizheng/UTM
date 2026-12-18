// SPDX-License-Identifier: GPL-3.0-or-later
use super::*;
use crate::ethernet::{CLIENT, ROUTER};
use concord_netstack::wire::*;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::time::Instant;

const MAC: [u8; 6] = [2, 0, 0, 0, 0, 2];
const GATEWAY: [u8; 6] = [2, 0, 0, 0, 0, 3];
const WAIT: Duration = Duration::from_secs(3);

struct Guest(Session, UnixDatagram);
impl Drop for Guest {
    fn drop(&mut self) {
        self.0.stop.cancel();
    }
}

impl Guest {
    fn new(yaml: &str) -> Self {
        Self::with_policy(yaml, Default::default())
    }

    fn with_policy(yaml: &str, protection: protection::Protection) -> Self {
        let (handle, guest) = start_protected(
            yaml.as_bytes().to_vec(),
            MAC,
            Default::default(),
            protection,
        )
        .unwrap();
        guest.set_read_timeout(Some(WAIT)).unwrap();
        Self(handle, guest)
    }

    fn send(&self, dest: [u8; 6], kind: u16, bytes: &[u8]) {
        let mut frame = Vec::from(dest);
        frame.extend(MAC);
        frame.extend(kind.to_be_bytes());
        frame.extend(bytes);
        self.1.send(&frame).unwrap();
    }

    fn receive(&self) -> Vec<u8> {
        let mut frame = vec![0; 1600];
        let len = self.1.recv(&mut frame).unwrap();
        frame.truncate(len);
        assert_eq!(frame[6..12], GATEWAY);
        frame
    }

    fn source(dst: SocketAddr, port: u16) -> SocketAddr {
        if dst.is_ipv4() {
            (CLIENT, port).into()
        } else {
            (
                std::net::Ipv6Addr::new(0xfd75, 0x746d, 0x127, 1, 0, 0, 0, 2),
                port,
            )
                .into()
        }
    }

    fn udp(&self, destination: SocketAddr, bytes: &[u8]) {
        let mut packet = [0; 1500];
        let n = build_udp(
            &mut packet,
            Self::source(destination, 40101),
            destination,
            bytes,
            L4Checksum::Full,
        )
        .unwrap();
        self.send(
            GATEWAY,
            if destination.is_ipv4() { 0x800 } else { 0x86dd },
            &packet[..n],
        );
    }

    fn tcp(&self, dst: SocketAddr, seq: u32, ack: u32, flags: u8, bytes: &[u8]) {
        let mut packet = [0; 1500];
        let header = TcpHeader {
            src: Self::source(dst, 40102),
            dst,
            seq,
            ack,
            flags,
            window: 65535,
        };
        let n = emit_tcp(
            &mut packet,
            &header,
            &TcpOptions::default(),
            bytes.len(),
            L4Checksum::Full,
            |out| {
                out.copy_from_slice(bytes);
                Some(())
            },
        )
        .unwrap();
        self.send(
            GATEWAY,
            if dst.is_ipv4() { 0x800 } else { 0x86dd },
            &packet[..n],
        );
    }

    fn connect(&self, dst: SocketAddr) {
        self.tcp(dst, 100, 0, FLAG_SYN, &[]);
        // Another flow on the same NIC can still deliver ACKs during a node switch.
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(Instant::now() < deadline);
            let reply = self.receive();
            let ip = parse_ip(&reply[14..]).unwrap();
            let tcp = parse_tcp(ip.l4).unwrap();
            if tcp.src_port != dst.port() {
                continue;
            }
            assert!(tcp.has(FLAG_SYN) && tcp.has(FLAG_ACK));
            assert_eq!(tcp.ack, 101);
            self.tcp(dst, 101, tcp.seq.wrapping_add(1), FLAG_ACK, b"hello");
            return;
        }
    }
}

#[test]
fn rejects_missing_rules_direct_mode_and_bad_nodes() {
    for bytes in [
        "",
        "mode: rule",
        "rules: [",
        "mode: direct\nrules:\n  - MATCH,DIRECT",
        "rules:\n  - MATCH,absent",
        "rules:\n  - NOT-A-RULE,foo,DIRECT",
    ] {
        assert_eq!(
            start(bytes.as_bytes().to_vec(), MAC, Default::default()).err(),
            Some(INVALID_PROFILE)
        );
    }
}

#[test]
fn arp_and_dhcp_stay_on_the_link() {
    let guest = Guest::new("rules:\n  - MATCH,REJECT");
    assert_link_addresses(&guest, ROUTER, CLIENT);
}

fn assert_link_addresses(guest: &Guest, router: [u8; 4], client: [u8; 4]) {
    let mut arp = [0; 28];
    arp[..8].copy_from_slice(&[0, 1, 8, 0, 6, 4, 0, 1]);
    arp[8..14].copy_from_slice(&MAC);
    arp[14..18].copy_from_slice(&client);
    arp[24..28].copy_from_slice(&router);
    guest.send([255; 6], 0x806, &arp);
    let answer = guest.receive();
    assert_eq!(&answer[20..22], &[0, 2]);
    assert_eq!(answer[28..32], router);
    assert_eq!(answer[38..42], client);

    let mut dhcp = [0; 300];
    dhcp[..3].copy_from_slice(&[1, 1, 6]);
    dhcp[4..8].copy_from_slice(&[1, 2, 3, 4]);
    dhcp[28..34].copy_from_slice(&MAC);
    for (request, response) in [(1, 2), (3, 5)] {
        dhcp[236..244].copy_from_slice(&[99, 130, 83, 99, 53, 1, request, 255]);
        let mut packet = [0; 400];
        let n = build_udp(
            &mut packet,
            ([0; 4], 68).into(),
            ([255; 4], 67).into(),
            &dhcp,
            L4Checksum::Full,
        )
        .unwrap();
        guest.send([255; 6], 0x800, &packet[..n]);
        let answer = guest.receive();
        assert_eq!(answer[26..30], router);
        let payload = &answer[42..];
        assert_eq!(payload[245..249], router);
        assert_eq!(payload[251..255], [255, 255, 255, 252]);
        assert_eq!(payload[4..8], [1, 2, 3, 4]);
        assert_eq!(payload[242], response);
        assert_eq!(payload[16..20], client);
        assert_eq!(payload[257..261], router);
        assert_eq!(payload[263..267], router);
    }
}

#[test]
fn custom_subnet_is_per_link_and_survives_a_policy_restart() {
    let yaml = "rules:\n  - SRC-IP-CIDR,172.22.8.6/32,DIRECT\n  - MATCH,REJECT";
    let default = Guest::new(yaml);
    let subnet = Subnet::new(u32::from_be_bytes([172, 22, 8, 4])).unwrap();
    let (session, nic) = start_on_subnet(
        yaml.as_bytes().to_vec(),
        MAC,
        Default::default(),
        Default::default(),
        subnet,
    )
    .unwrap();
    nic.set_read_timeout(Some(WAIT)).unwrap();
    let second = Guest(session, nic);
    let route = |guest: &Guest| {
        guest.0.request(nodes::Request::Monitor(
            serde_json::json!({"action":"route","name":"192.0.2.55","kind":"443"}),
        ))
    };
    let check = || {
        assert_link_addresses(&second, [172, 22, 8, 5], [172, 22, 8, 6]);
        assert_link_addresses(&default, ROUTER, CLIENT);
        assert!(route(&second).unwrap().as_str().unwrap().contains("DIRECT"));
        assert!(!route(&default).is_some_and(|r| r.as_str().unwrap().contains("DIRECT")));
    };
    check();
    let changed = protection::Protection {
        webrtc: false,
        ..Default::default()
    };
    assert_eq!(reload_privacy(&second, yaml, changed), 0);
    check();

    let mut ip = [0; 28];
    ip[20] = 8;
    let checksum = finish(sum_bytes(0, &ip[20..]));
    ip[22..24].copy_from_slice(&checksum.to_be_bytes());
    emit_ip(&mut ip, subnet.client.into(), subnet.router.into(), 1, 8).unwrap();
    second.send(GATEWAY, 0x800, &ip);
    let reply = second.receive();
    let response = parse_ip(&reply[14..]).unwrap();
    assert_eq!(response.src, std::net::IpAddr::from(subnet.router));
    assert_eq!(response.dst, std::net::IpAddr::from(subnet.client));
    // Neither the wrong source on this NIC nor traffic on the other NIC gets a reply.
    emit_ip(&mut ip, CLIENT.into(), subnet.router.into(), 1, 8).unwrap();
    second.send(GATEWAY, 0x800, &ip);
    for guest in [&default, &second] {
        guest
            .1
            .set_read_timeout(Some(Duration::from_millis(150)))
            .unwrap();
        assert!(guest.1.recv(&mut [0; 1600]).is_err());
    }
}

#[test]
fn the_core_accepts_only_aligned_private_ipv4_links() {
    for invalid in [
        [0, 0, 0, 0],
        [192, 168, 127, 1],
        [172, 32, 0, 0],
        [192, 0, 2, 0],
        [127, 0, 0, 0],
        [255, 255, 255, 252],
    ] {
        assert!(Subnet::new(u32::from_be_bytes(invalid)).is_none());
    }
    for valid in [[10, 0, 0, 0], [172, 31, 255, 252], [192, 168, 0, 4]] {
        assert!(Subnet::new(u32::from_be_bytes(valid)).is_some());
    }
}

#[test]
fn dns_is_answered_by_each_guests_own_engine() {
    let guests = [7,8].map(|octet| Guest::new(&format!("hosts:\n  vm.test: 192.0.2.{octet}\ndns:\n  enable: true\n  enhanced-mode: redir-host\nrules:\n  - MATCH,REJECT")));
    for (client, octet) in guests.iter().zip([7, 8]) {
        client.udp(
            ([192, 0, 2, 53], 53).into(),
            b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02vm\x04test\x00\x00\x01\x00\x01",
        );
        let frame = client.receive();
        let ip = parse_ip(&frame[14..]).unwrap();
        let dns = parse_udp(&ip).unwrap();
        assert_eq!(dns.src_port, 53);
        assert_eq!(&dns.payload[..2], &[0x12, 0x34]);
        assert!(
            dns.payload.ends_with(&[192, 0, 2, octet]),
            "{:?}",
            dns.payload
        );
    }
}

// A synthetic DNS answer lets the guest target a non-loopback IP while the
// DIRECT route ends at a loopback-only test server, even on a VPN host.
fn local_guest(rules: &str) -> (Guest, std::net::IpAddr) {
    local_guest_with_policy(rules, Default::default())
}

fn local_guest_with_policy(
    rules: &str,
    protection: protection::Protection,
) -> (Guest, std::net::IpAddr) {
    let guest = Guest::with_policy(
        &format!(
            "hosts:\n  vm.test: 127.0.0.1\ndns:\n  enable: true\n  use-hosts: false\n  enhanced-mode: fake-ip\n  nameserver: [127.0.0.1:1]\n{rules}"
        ),
        protection,
    );
    guest.udp(
        (ROUTER, 53).into(),
        b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02vm\x04test\x00\x00\x01\x00\x01",
    );
    let packet = guest.receive();
    let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
    let ip: [u8; 4] = dns.payload[dns.payload.len() - 4..].try_into().unwrap();
    assert_eq!(ip[..2], [198, 18]);
    (guest, ip.into())
}

#[test]
fn udp_explicit_direct_only() {
    let receiver = UdpSocket::bind("127.0.0.1:0").unwrap();
    receiver
        .set_read_timeout(Some(Duration::from_millis(500)))
        .unwrap();
    let dst = receiver.local_addr().unwrap();
    // Explicit UDP DIRECT rules remain available only when the user opts out.
    let unguarded = protection::Protection {
        webrtc: false,
        allow_loopback_direct: true,
        ..Default::default()
    };
    let (guest, ip) = local_guest_with_policy(
        &format!("rules:\n  - DST-PORT,{},DIRECT", dst.port()),
        unguarded.clone(),
    );
    let (reject, reject_ip) = local_guest_with_policy("rules:\n  - DST-PORT,1,DIRECT", unguarded);
    let mut payload = [0; 32];
    guest.udp((ip, dst.port()).into(), b"direct");
    let (n, address) = receiver.recv_from(&mut payload).unwrap();
    assert_eq!(&payload[..n], b"direct");
    receiver.send_to(b"response", address).unwrap();
    let frame = guest.receive();
    assert_eq!(
        parse_udp(&parse_ip(&frame[14..]).unwrap()).unwrap().payload,
        b"response"
    );
    reject.udp((reject_ip, dst.port()).into(), b"unmatched");
    assert!(receiver.recv_from(&mut payload).is_err());
}

fn accept(listener: &TcpListener) -> TcpStream {
    listener.set_nonblocking(true).unwrap();
    let deadline = Instant::now() + WAIT;
    loop {
        if let Ok((stream, _)) = listener.accept() {
            stream.set_nonblocking(false).unwrap();
            stream.set_read_timeout(Some(WAIT)).unwrap();
            return stream;
        }
        assert!(
            Instant::now() < deadline,
            "no connection to the test SOCKS proxy"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn tcp_uses_socks_and_never_retries_direct() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let destination = TcpListener::bind("127.0.0.1:0").unwrap();
    destination.set_nonblocking(true).unwrap();
    let target = destination.local_addr().unwrap();
    let yaml = format!(
        "proxies:\n  - name: Test\n    type: socks5\n    server: 127.0.0.1\n    port: {}\nrules:\n  - MATCH,Test",
        proxy.local_addr().unwrap().port()
    );
    let client = Guest::new(&yaml);
    client.connect(([192, 0, 2, 1], target.port()).into());
    let mut peer = accept(&proxy);
    let mut greeting = [0; 3];
    peer.read_exact(&mut greeting).unwrap();
    assert_eq!(greeting, [5, 1, 0]);
    peer.write_all(&[5, 0]).unwrap();
    let mut connect = [0; 10];
    peer.read_exact(&mut connect).unwrap();
    assert_eq!(connect[..4], [5, 1, 0, 1]);
    assert_eq!(connect[8..], target.port().to_be_bytes());
    peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    let mut data = [0; 5];
    peer.read_exact(&mut data).unwrap();
    assert_eq!(&data, b"hello");
    drop(peer);
    drop(proxy);
    let (offline, dst) = local_guest(&yaml);
    offline.connect((dst, target.port()).into());
    std::thread::sleep(Duration::from_millis(500));
    assert!(destination.accept().is_err());
}

#[test]
fn host_listeners_and_tun_are_disabled() {
    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let yaml = format!(
        "mixed-port: {port}\nallow-lan: true\nexternal-controller: 127.0.0.1:{port}\ntun:\n  enable: true\n  auto-route: true\ndns:\n  enable: true\n  listen: 127.0.0.1:{port}\nrules:\n  - MATCH,REJECT"
    );
    let parsed = profile(yaml.as_bytes()).unwrap();
    assert_eq!(parsed.tun["enable"], false);
    assert_eq!(parsed.general["mixed-port"], 0);
    assert_eq!(parsed.general["external-controller"], "");
    let (session, guest) = start(yaml.into_bytes(), MAC, Default::default()).unwrap();
    let _tcp = TcpListener::bind(("127.0.0.1", port)).unwrap();
    let _udp = UdpSocket::bind(("127.0.0.1", port)).unwrap();
    session.stop.cancel();
    session.thread.join().unwrap();
    assert!(guest.send(b"stopped").is_err());
}

#[test]
fn udp_via_socks_relay() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let relay = UdpSocket::bind("127.0.0.1:0").unwrap();
    relay.set_read_timeout(Some(WAIT)).unwrap();
    let guest = Guest::new(&format!(
        "proxies:\n  - name: Test\n    type: socks5\n    server: 127.0.0.1\n    port: {}\n    udp: true\nrules:\n  - MATCH,Test",
        proxy.local_addr().unwrap().port()
    ));
    guest.udp(([192, 0, 2, 8], 443).into(), b"payload");
    let mut peer = accept(&proxy);
    let mut greeting = [0; 3];
    peer.read_exact(&mut greeting).unwrap();
    peer.write_all(&[5, 0]).unwrap();
    let mut associate = [0; 10];
    peer.read_exact(&mut associate).unwrap();
    assert_eq!(associate[..4], [5, 3, 0, 1]);
    let [a, b] = relay.local_addr().unwrap().port().to_be_bytes();
    peer.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, a, b]).unwrap();
    let mut wire = [0; 64];
    let (n, address) = relay.recv_from(&mut wire).unwrap();
    assert_eq!(wire[..10], [0, 0, 0, 1, 192, 0, 2, 8, 1, 187]);
    assert_eq!(&wire[10..n], b"payload");
    relay.send_to(&wire[..n], address).unwrap();
    let frame = guest.receive();
    let ip = parse_ip(&frame[14..]).unwrap();
    let response = parse_udp(&ip).unwrap();
    assert_eq!(response.src_port, 443);
    assert_eq!(response.payload, b"payload");
}

const GROUPS: &str = r#"
proxies:
  - {name: Tokyo, type: socks5, server: 127.0.0.1, port: 1, password: TOP_SECRET}
  - {name: Jakarta, type: socks5, server: 127.0.0.1, port: 2}
proxy-groups:
  - {name: PROXY, type: select, proxies: [Tokyo, Jakarta, DIRECT]}
  - {name: Video, type: select, proxies: [PROXY, REJECT]}
  - {name: Hidden, type: select, proxies: [DIRECT], hidden: true}
rules:
  - MATCH,PROXY
"#;

#[test]
fn offline_groups_match_live_and_are_redacted() {
    let groups = nodes::preview(GROUPS.as_bytes()).unwrap();
    let guest = Guest::new(GROUPS);
    let live = guest.0.request(nodes::Request::List).unwrap();
    for view in [groups, live] {
        assert!(!view.to_string().contains("TOP_SECRET"));
        assert!(!view.to_string().contains("127.0.0.1"));
        assert_eq!(view.as_array().unwrap().len(), 2);
        assert_eq!(view[0]["name"], "PROXY");
        assert_eq!(view[0]["current"], "Tokyo");
        assert_eq!(view[0]["nodes"][1]["name"], "Jakarta");
        assert_eq!(view[1]["nodes"][0]["name"], "PROXY");
    }
}

#[test]
fn picks_are_local_to_each_session_and_restore_before_the_first_packet() {
    let a = Guest::new(GROUPS);
    let b = Guest::new(GROUPS);
    let select = |node: &str| {
        a.0.request(nodes::Request::Select("PROXY".into(), node.into()))
    };
    assert_eq!(select("Jakarta").unwrap()[0]["current"], "Jakarta");
    assert_eq!(
        b.0.request(nodes::Request::List).unwrap()[0]["current"],
        "Tokyo"
    );
    assert!(select("Missing").is_none());
    assert_eq!(
        a.0.request(nodes::Request::List).unwrap()[0]["current"],
        "Jakarta"
    );
    assert_eq!(select("DIRECT").unwrap()[0]["current"], "DIRECT");
    let saved = nodes::Picks::from([("PROXY".into(), "Jakarta".into())]);
    let (session, _socket) = start(GROUPS.as_bytes().to_vec(), MAC, saved.clone()).unwrap();
    assert_eq!(
        session.request(nodes::Request::List).unwrap()[0]["current"],
        "Jakarta"
    );
    session.stop.cancel();
    session.thread.join().unwrap();
    let removed = GROUPS.replace("Tokyo, Jakarta, DIRECT", "DIRECT");
    assert_eq!(start(removed.into_bytes(), MAC, saved).err(), Some(-3));
}

#[test]
fn live_switch_moves_new_flows_between_two_local_socks_servers() {
    let a = TcpListener::bind("127.0.0.1:0").unwrap();
    let b = TcpListener::bind("127.0.0.1:0").unwrap();
    let yaml = GROUPS
        .replace(
            "port: 1,",
            &format!("port: {},", a.local_addr().unwrap().port()),
        )
        .replace(
            "port: 2}",
            &format!("port: {}}}", b.local_addr().unwrap().port()),
        )
        .replace(", password: TOP_SECRET", "");
    let guest = Guest::new(&yaml);
    let send = |port, listener: &TcpListener| {
        guest.connect(([192, 0, 2, 8], port).into());
        let mut stream = accept(listener);
        let mut buf = [0; 3];
        stream.read_exact(&mut buf).unwrap();
        assert_eq!(buf, [5, 1, 0]);
        stream
    };
    let mut first = send(8001, &a);
    guest
        .0
        .request(nodes::Request::Select("PROXY".into(), "Jakarta".into()))
        .unwrap();
    // A SOCKS handshake that has not finished is not listed as a live flow.
    assert_eq!(first.read(&mut [0]).unwrap(), 0);
    let _second = send(8002, &b);
}

#[test]
fn automatic_groups_can_be_pinned_and_released_but_balancers_cannot() {
    let yaml = GROUPS
        .replace(
            "name: PROXY, type: select",
            "name: PROXY, type: url-test, url: http://127.0.0.1:1, interval: 300",
        )
        .replace(
            "name: Video, type: select",
            "name: Video, type: load-balance, url: http://127.0.0.1:1, interval: 300",
        );
    let guest = Guest::new(&yaml);
    let select = |group: &str, node: &str| {
        guest
            .0
            .request(nodes::Request::Select(group.into(), node.into()))
    };
    assert_eq!(select("PROXY", "Jakarta").unwrap()[0]["fixed"], "Jakarta");
    assert!(select("PROXY", "").unwrap()[0]["fixed"].is_null());
    assert!(select("Video", "REJECT").is_none());
}

#[test]
fn switching_an_exit_closes_every_group_but_only_on_a_real_change() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = proxy.local_addr().unwrap().port();
    let yaml = GROUPS
        .replace("port: 1, password: TOP_SECRET", &format!("port: {port}"))
        .replace("proxies: [PROXY, REJECT]", "proxies: [Tokyo, REJECT]")
        .replace(
            "  - MATCH,PROXY",
            "  - DST-PORT,8002,Video\n  - MATCH,PROXY",
        );
    let guest = Guest::new(&yaml);
    let open = |port| {
        guest.connect(([192, 0, 2, 8], port).into());
        let mut stream = accept(&proxy);
        let mut buf = [0; 10];
        stream.read_exact(&mut buf[..3]).unwrap();
        stream.write_all(&[5, 0]).unwrap();
        stream.read_exact(&mut buf).unwrap();
        stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        stream.read_exact(&mut buf[..5]).unwrap();
        stream
    };
    let mut affected = open(8001);
    let mut unrelated = open(8002);
    let select = |node: &str| {
        guest
            .0
            .request(nodes::Request::Select("PROXY".into(), node.into()))
    };
    assert!(select("Missing").is_none());
    assert!(select("Tokyo").is_some());
    assert_eq!(
        guest.0.request(nodes::Request::Connections).unwrap()["rows"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    assert!(select("Jakarta").is_some());
    assert_eq!(affected.read(&mut [0]).unwrap(), 0);
    assert_eq!(unrelated.read(&mut [0]).unwrap(), 0);
}

fn routed_profile(rules: &str) -> String {
    format!(
        "hosts:\n  vm.test: 127.0.0.1\ndns:\n  enable: true\n  use-hosts: false\n  enhanced-mode: fake-ip\n{}",
        GROUPS.replace("  - MATCH,PROXY", rules)
    )
}

fn guest_ip(guest: &Guest) -> std::net::IpAddr {
    guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
    let packet = guest.receive();
    let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
    let ip: [u8; 4] = dns.payload[dns.payload.len() - 4..].try_into().unwrap();
    assert_eq!(ip[..2], [198, 18]);
    ip.into()
}

fn live_ids(guest: &Guest) -> Vec<u64> {
    guest.0.request(nodes::Request::Connections).unwrap()["rows"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["id"].as_u64().unwrap())
        .collect()
}

fn direct_stream(guest: &Guest, ip: std::net::IpAddr, listener: &TcpListener) -> TcpStream {
    guest.connect((ip, listener.local_addr().unwrap().port()).into());
    let mut stream = accept(listener);
    let mut buf = [0; 5];
    stream.read_exact(&mut buf).unwrap();
    assert_eq!(&buf, b"hello");
    stream
}

#[test]
fn a_domain_route_change_only_retires_affected_tcp_flows() {
    let a = TcpListener::bind("127.0.0.1:0").unwrap();
    let b = TcpListener::bind("127.0.0.1:0").unwrap();
    let initial = format!(
        "  - DST-PORT,{},DIRECT\n  - DOMAIN,vm.test,DIRECT\n  - MATCH,REJECT",
        b.local_addr().unwrap().port()
    );
    let loopback = protection::Protection {
        allow_loopback_direct: true,
        ..Default::default()
    };
    let guest = Guest::with_policy(&routed_profile(&initial), loopback.clone());
    let ip = guest_ip(&guest);
    let mut affected = direct_stream(&guest, ip, &a);
    let mut retained = direct_stream(&guest, ip, &b);
    let ids = live_ids(&guest);
    assert_eq!(ids.len(), 2);
    assert!(reload_privacy(&guest, "rules: [", loopback.clone()) < 0);
    let reordered = format!("  - DOMAIN,unused.test,REJECT\n{initial}");
    assert_eq!(
        reload_privacy(&guest, &routed_profile(&reordered), loopback.clone()),
        0
    );
    assert_eq!(live_ids(&guest), ids);
    let updated = reordered.replace("vm.test,DIRECT", "vm.test,PROXY");
    assert_eq!(
        reload_privacy(&guest, &routed_profile(&updated), loopback.clone()),
        0
    );
    assert_eq!(live_ids(&guest), [ids[0]]);
    assert_eq!(affected.read(&mut [0]).unwrap(), 0);
    retained.write_all(b"still open").unwrap();
    let deadline = Instant::now() + WAIT;
    loop {
        assert!(Instant::now() < deadline);
        let frame = guest.receive();
        if parse_tcp(parse_ip(&frame[14..]).unwrap().l4)
            .unwrap()
            .payload
            == b"still open"
        {
            break;
        }
    }
    // Replacing a selector's actual pick on reload also changes the VM exit.
    let changed =
        routed_profile(&updated).replace("Tokyo, Jakarta, DIRECT", "Jakarta, Tokyo, DIRECT");
    assert_eq!(reload_privacy(&guest, &changed, loopback), 0);
    assert!(live_ids(&guest).is_empty());
    assert_eq!(retained.read(&mut [0]).unwrap(), 0);
}

#[test]
fn udp_targets_are_independent_until_a_node_switch_closes_all_vm_flows() {
    let one = UdpSocket::bind("127.0.0.1:0").unwrap();
    let two = UdpSocket::bind("127.0.0.1:0").unwrap();
    let tcp = TcpListener::bind("127.0.0.1:0").unwrap();
    for socket in [&one, &two] {
        socket
            .set_read_timeout(Some(Duration::from_millis(400)))
            .unwrap();
    }
    let config = routed_profile("  - MATCH,DIRECT");
    let privacy = protection::Protection {
        webrtc: false,
        allow_loopback_direct: true,
        ..Default::default()
    };
    let guest = Guest::with_policy(&config, privacy.clone());
    let other = Guest::with_policy(&config, privacy.clone());
    let ip = guest_ip(&guest);
    let mut peer = direct_stream(&guest, ip, &tcp);
    let _other = direct_stream(&other, guest_ip(&other), &tcp);
    let addr = |sock: &UdpSocket| SocketAddr::new(ip, sock.local_addr().unwrap().port());
    guest.udp(addr(&one), b"a");
    one.recv_from(&mut [0; 5]).unwrap();
    guest.udp(addr(&two), b"b");
    let (_, original) = two.recv_from(&mut [0; 5]).unwrap();
    let ids = live_ids(&guest);
    assert_eq!(ids.len(), 3);
    let changed = config.replace(
        "MATCH,DIRECT",
        &format!("DST-PORT,{},REJECT\n  - MATCH,DIRECT", addr(&one).port()),
    );
    assert_eq!(reload_privacy(&guest, &changed, privacy), 0);
    assert_eq!(live_ids(&guest), [ids[0], ids[2]]);
    guest.udp(addr(&one), b"a");
    guest.udp(addr(&two), b"b");
    assert_eq!(two.recv_from(&mut [0; 5]).unwrap().1, original);
    assert!(one.recv_from(&mut [0; 5]).is_err());
    guest
        .0
        .request(nodes::Request::Select("PROXY".into(), "Jakarta".into()))
        .unwrap();
    assert!(live_ids(&guest).is_empty());
    assert_eq!(peer.read(&mut [0]).unwrap(), 0);
    assert_eq!(live_ids(&other).len(), 1);
}

#[test]
fn subscriptions_preserve_profiles_and_wrap_node_lists_in_a_proxy_only_group() {
    assert_eq!(
        management::subscription(GROUPS.as_bytes()).unwrap(),
        GROUPS.trim()
    );
    for input in [
        "proxies:\n  - {name: Tokyo, type: socks5, server: 127.0.0.1, port: 1080}",
        "socks5://127.0.0.1:1080#Tokyo",
        "c29ja3M1Oi8vMTI3LjAuMC4xOjEwODAjVG9reW8=",
    ] {
        let normalized = management::subscription(input.as_bytes()).unwrap();
        let parsed = profile(normalized.as_bytes()).unwrap();
        assert_eq!(
            parsed.rules.iter().collect::<Vec<_>>(),
            ["MATCH,PROXY", "MATCH,REJECT"]
        );
        let groups = nodes::preview(normalized.as_bytes()).unwrap();
        assert_eq!(groups[0]["current"], "Tokyo");
        assert_eq!(groups[0]["nodes"].as_array().unwrap().len(), 1);
    }
    for invalid in [
        "",
        "bad YAML",
        "proxies: []",
        "rules: [",
        "<html>denied</html>",
        "mode: direct\nrules: [MATCH,DIRECT]",
    ] {
        assert!(management::subscription(invalid.as_bytes()).is_none());
    }
}

#[test]
fn reload_rejects_broken_or_stale_profiles_without_overwriting_the_previous_route() {
    use nodes::Request::*;
    let guest = Guest::new(GROUPS);
    let selected = nodes::Picks::from([("PROXY".into(), "Jakarta".into())]);
    guest
        .0
        .request(Select("PROXY".into(), "Jakarta".into()))
        .unwrap();
    for invalid in [
        "rules: [",
        "mode: direct\nrules:\n  - MATCH,DIRECT",
        "rules:\n  - MATCH,Removed",
        &GROUPS.replace("Tokyo, Jakarta, DIRECT", "DIRECT"),
    ] {
        let result = guest
            .0
            .request(Reload(
                invalid.as_bytes().to_vec(),
                selected.clone(),
                Default::default(),
            ))
            .unwrap();
        assert!(result.as_i64().unwrap() < 0);
        assert_eq!(guest.0.request(List).unwrap()[0]["current"], "Jakarta");
    }
    let valid = GROUPS.replace("Tokyo, Jakarta, DIRECT", "DIRECT, Jakarta, Tokyo");
    assert_eq!(
        guest
            .0
            .request(Reload(
                valid.as_bytes().to_vec(),
                selected,
                Default::default()
            ))
            .unwrap(),
        0
    );
    let groups = guest.0.request(List).unwrap();
    assert_eq!(groups[0]["current"], "Jakarta");
    assert_eq!(groups[0]["nodes"][0]["name"], "DIRECT");
}

#[test]
fn reload_routes_new_tcp_flows_without_replacing_the_nic_and_disconnect_is_vm_local() {
    use nodes::Request::*;
    let a = TcpListener::bind("127.0.0.1:0").unwrap();
    let b = TcpListener::bind("127.0.0.1:0").unwrap();
    let yaml = GROUPS
        .replace(
            "port: 1, password: TOP_SECRET",
            &format!("port: {}", a.local_addr().unwrap().port()),
        )
        .replace(
            "port: 2}",
            &format!("port: {}}}", b.local_addr().unwrap().port()),
        );
    let first = Guest::new(&yaml);
    let other = Guest::new(&yaml);
    let open = |guest: &Guest, port, proxy: &TcpListener| {
        guest.connect(([192, 0, 2, 55], port).into());
        let mut stream = accept(proxy);
        let mut buf = [0; 10];
        stream.read_exact(&mut buf[..3]).unwrap();
        stream.write_all(&[5, 0]).unwrap();
        stream.read_exact(&mut buf).unwrap();
        stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        stream.read_exact(&mut buf[..5]).unwrap();
        stream
    };
    let mut existing = open(&first, 8001, &a);
    let mut unrelated = open(&other, 8001, &a);
    let updated = yaml.replace("MATCH,PROXY", "DST-PORT,8002,Jakarta\n  - MATCH,PROXY");
    assert_eq!(
        first
            .0
            .request(Reload(
                updated.into_bytes(),
                nodes::Picks::new(),
                Default::default()
            ))
            .unwrap(),
        0
    );
    let mut next = open(&first, 8002, &b);
    let list = first.0.request(Connections).unwrap();
    let rows = list["rows"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["network"], "tcp");
    assert_eq!(rows[0]["ip"], "192.0.2.55");
    assert_eq!(rows[0]["port"], 8002);
    assert_eq!(rows[0]["chain"][0], "Jakarta");
    assert_eq!(rows[1]["chain"][0], "PROXY");
    assert!(rows[0]["upload"].as_i64().unwrap() >= 5);
    let id = rows[1]["id"].as_u64().unwrap();
    assert_eq!(other.0.request(Disconnect(id)).unwrap(), 0);
    assert_eq!(first.0.request(Disconnect(id)).unwrap(), 1);
    let mut buf = [0];
    assert_eq!(existing.read(&mut buf).unwrap(), 0);
    assert_eq!(first.0.request(Disconnect(0)).unwrap(), 1);
    assert_eq!(next.read(&mut buf).unwrap(), 0);
    assert_eq!(
        other.0.request(Connections).unwrap()["rows"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    unrelated
        .set_read_timeout(Some(Duration::from_millis(200)))
        .unwrap();
    assert!(matches!(
        unrelated.read(&mut buf).unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
    ));
}

#[test]
fn history_and_rule_hits_are_local_to_one_vm() {
    use serde_json::json;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let (guest, ip) = local_guest_with_policy(
        "rules:\n  - DOMAIN,vm.test,DIRECT",
        protection::Protection {
            allow_loopback_direct: true,
            ..Default::default()
        },
    );
    let other = Guest::new("rules:\n  - MATCH,REJECT");
    let inspect = |g: &Guest, action: &str| {
        g.0.request(nodes::Request::Monitor(json!({"action":action})))
            .unwrap()
    };
    guest.connect((ip, listener.local_addr().unwrap().port()).into());
    let mut client = accept(&listener);
    let mut payload = [0; 5];
    client.read_exact(&mut payload).unwrap();
    assert_eq!(&payload, b"hello");
    assert!(inspect(&guest, "request").to_string().contains("vm.test"));
    assert!(inspect(&guest, "dns").to_string().contains("vm.test"));
    assert_eq!(inspect(&other, "request"), json!([]));
    assert_eq!(inspect(&other, "dns"), json!([]));
    assert!(
        inspect(&guest, "rules")[0]["detail"]
            .as_str()
            .unwrap()
            .starts_with("✓ 1")
    );
    assert_eq!(inspect(&guest, "stats")["active"], 1);
    assert_eq!(inspect(&guest, "clear"), true);
    assert_eq!(inspect(&guest, "request"), json!([]));
    assert_eq!(inspect(&guest, "dns"), json!([]));
    assert_eq!(inspect(&guest, "reset"), true);
    assert!(
        guest
            .0
            .request(nodes::Request::Monitor(json!({"action":"unsupported"})))
            .is_none()
    );
}

#[test]
fn ipv6_advertises_only_on_opt_in_and_uses_the_same_dns_tunnel() {
    use std::net::Ipv6Addr;
    let guest = Guest::new("rules:\n  - MATCH,REJECT");
    let src: Ipv6Addr = "fd75:746d:127:1::90".parse().unwrap();
    let router: Ipv6Addr = "fd75:746d:127:1::1".parse().unwrap();
    let mut query = [0; 1500];
    let length = build_udp(
        &mut query,
        (src, 3456).into(),
        (router, 53).into(),
        b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02vm\x04test\x00\x00\x01\x00\x01",
        L4Checksum::Full,
    )
    .unwrap();
    let no_reply = || {
        guest
            .1
            .set_read_timeout(Some(Duration::from_millis(120)))
            .unwrap();
        guest.send(GATEWAY, 0x86dd, &query[..length]);
        assert!(guest.1.recv(&mut [0; 1600]).is_err());
        guest.1.set_read_timeout(Some(WAIT)).unwrap();
    };
    no_reply();
    let reload = |enabled| {
        let yaml = format!(
            "ipv6: {enabled}\nhosts:\n  vm.test: 192.0.2.7\ndns:\n  enable: true\n  enhanced-mode: redir-host\nrules:\n  - MATCH,REJECT"
        );
        assert_eq!(
            guest.0.request(nodes::Request::Reload(
                yaml.into_bytes(),
                Default::default(),
                Default::default()
            )),
            Some(0.into())
        );
        let frame = guest.receive();
        assert_eq!(frame[12..14], [0x86, 0xdd]);
        assert_eq!(frame[14 + 7], 255);
        let ra = &frame[14 + 40..];
        assert_eq!(ra[0], 134);
        assert_eq!(ra[6..8] != [0, 0], enabled);
        assert_eq!(&ra[64..80], &router.octets());
    };
    reload(true);
    guest.send(GATEWAY, 0x86dd, &query[..length]);
    let frame = guest.receive();
    let ip = parse_ip(&frame[14..]).unwrap();
    assert_eq!(ip.src, router);
    assert_eq!(ip.dst, src);
    let dns = parse_udp(&ip).unwrap();
    assert!(dns.payload.ends_with(&[192, 0, 2, 7]));
    reload(false);
    no_reply();
}

#[test]
fn only_local_gateway_echo_can_succeed_with_reject_all() {
    let guest = Guest::new("rules:\n  - MATCH,REJECT");
    let mut ip = [0; 28];
    ip[20] = 8;
    ip[27] = 1;
    let sum = finish(sum_bytes(0, &ip[20..]));
    ip[22..24].copy_from_slice(&sum.to_be_bytes());
    emit_ip(&mut ip, CLIENT.into(), ROUTER.into(), 1, 8).unwrap();
    guest.send(GATEWAY, 0x800, &ip);
    let frame = guest.receive();
    assert_eq!(parse_ip(&frame[14..]).unwrap().l4[0], 0);
    emit_ip(&mut ip, CLIENT.into(), [192, 0, 2, 1].into(), 1, 8).unwrap();
    guest.send(GATEWAY, 0x800, &ip);
    guest
        .1
        .set_read_timeout(Some(Duration::from_millis(200)))
        .unwrap();
    assert!(guest.1.recv(&mut [0; 1600]).is_err());
}

#[test]
fn ipv6_tcp_and_udp_reach_the_configured_proxy_and_obey_reject() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let endpoint: SocketAddr = "[2001:db8::42]:443".parse().unwrap();
    let guest = Guest::new(&format!(
        "ipv6: true\nproxies:\n  - {{name: V6, type: socks5, server: 127.0.0.1, port: {}, udp: true}}\nrules:\n  - IP-CIDR6,2001:db8::43/128,REJECT,no-resolve\n  - IP-CIDR6,2001:db8::/32,V6,no-resolve",
        listener.local_addr().unwrap().port()
    ));
    let handshake = || {
        let mut peer = accept(&listener);
        let mut greeting = [0; 3];
        peer.read_exact(&mut greeting).unwrap();
        assert_eq!(greeting, [5, 1, 0]);
        peer.write_all(&[5, 0]).unwrap();
        peer
    };
    guest.connect(endpoint);
    let mut tcp = handshake();
    let mut connect = [0; 22];
    tcp.read_exact(&mut connect).unwrap();
    assert_eq!(connect[..4], [5, 1, 0, 4]);
    let expected = "2001:db8::42"
        .parse::<std::net::Ipv6Addr>()
        .unwrap()
        .octets();
    assert_eq!(connect[4..20], expected);
    assert_eq!(connect[20..], 443u16.to_be_bytes());
    tcp.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    let mut data = [0; 5];
    tcp.read_exact(&mut data).unwrap();
    assert_eq!(&data, b"hello");
    let relay = UdpSocket::bind("127.0.0.1:0").unwrap();
    relay.set_read_timeout(Some(WAIT)).unwrap();
    guest.udp(endpoint, b"allowed");
    let mut udp = handshake();
    let mut associate = [0; 10];
    udp.read_exact(&mut associate).unwrap();
    assert_eq!(associate[..4], [5, 3, 0, 1]);
    let [a, b] = relay.local_addr().unwrap().port().to_be_bytes();
    udp.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, a, b]).unwrap();
    let mut buf = [0; 128];
    let (n, sender) = relay.recv_from(&mut buf).unwrap();
    assert_eq!(buf[..4], [0, 0, 0, 4]);
    assert_eq!(buf[4..20], expected);
    assert_eq!(&buf[22..n], b"allowed");
    relay.send_to(&buf[..n], sender).unwrap();
    loop {
        let frame = guest.receive();
        assert_eq!(frame[12..14], [0x86, 0xdd]);
        let response = parse_ip(&frame[14..]).unwrap();
        if let Ok(payload) = parse_udp(&response) {
            assert_eq!(payload.payload, b"allowed");
            break;
        }
    }
    guest.udp("[2001:db8::43]:443".parse().unwrap(), b"rejected");
    relay
        .set_read_timeout(Some(Duration::from_millis(300)))
        .unwrap();
    assert!(relay.recv_from(&mut buf).is_err());
    assert!(listener.accept().is_err());
}

const PRIVACY_QUERY: &[u8] =
    b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02vm\x04test\x00\x00\x01\x00\x01";
const STUN_REQUEST: &[u8] =
    b"\x00\x01\x00\x00\x21\x12\xa4\x42\x01\x02\x03\x04\x05\x06\x07\x08\x09\x10\x11\x12";

fn reload_privacy(guest: &Guest, yaml: &str, settings: protection::Protection) -> i64 {
    guest
        .0
        .request(nodes::Request::Reload(
            yaml.as_bytes().to_vec(),
            Default::default(),
            settings,
        ))
        .unwrap()
        .as_i64()
        .unwrap()
}

#[test]
fn webrtc_blocks_udp_only_for_the_guarded_vm_and_revokes_live_direct_sessions() {
    let target = UdpSocket::bind("127.0.0.1:0").unwrap();
    target
        .set_read_timeout(Some(Duration::from_millis(350)))
        .unwrap();
    let port = target.local_addr().unwrap().port();
    let profile = "hosts:\n  vm.test: 127.0.0.1\ndns:\n  enable: true\n  use-hosts: false\n  enhanced-mode: fake-ip\nrules:\n  - MATCH,DIRECT";
    let guarded = protection::Protection {
        allow_loopback_direct: true,
        ..Default::default()
    };
    let allowed = protection::Protection {
        webrtc: false,
        allow_loopback_direct: true,
        ..Default::default()
    };
    let guests = [
        Guest::with_policy(profile, guarded.clone()),
        Guest::with_policy(profile, allowed.clone()),
    ];
    let send = |guest: &Guest| {
        guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
        let packet = guest.receive();
        let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
        let ip: [u8; 4] = dns.payload[dns.payload.len() - 4..].try_into().unwrap();
        assert_eq!(ip[..2], [198, 18]);
        guest.udp((ip, port).into(), STUN_REQUEST);
    };
    let mut payload = [0; 128];
    send(&guests[0]);
    assert!(target.recv_from(&mut payload).is_err());
    send(&guests[1]);
    let (n, _) = target.recv_from(&mut payload).unwrap();
    assert_eq!(&payload[..n], STUN_REQUEST);
    assert_eq!(reload_privacy(&guests[1], profile, guarded), 0);
    send(&guests[1]);
    assert!(target.recv_from(&mut payload).is_err());
    assert_eq!(reload_privacy(&guests[0], profile, allowed.clone()), 0);
    send(&guests[0]);
    assert!(target.recv_from(&mut payload).is_ok());
    assert!(reload_privacy(&guests[1], "rules: [", allowed) < 0);
    send(&guests[1]);
    assert!(target.recv_from(&mut payload).is_err());
}

#[test]
fn web_rtc_rejects_direct_group_and_unsupported_udp_before_direct_fallback() {
    let target = UdpSocket::bind("127.0.0.1:0").unwrap();
    target
        .set_read_timeout(Some(Duration::from_millis(250)))
        .unwrap();
    let port = target.local_addr().unwrap().port();
    for route in ["Region", "NoUDP"] {
        let (guest, ip) = local_guest(&format!(
            "proxies:\n  - {{name: NoUDP, type: http, server: 127.0.0.1, port: 1}}\nproxy-groups:\n  - {{name: Region, type: select, proxies: [DIRECT, NoUDP]}}\nrules:\n  - NETWORK,UDP,{route}\n  - MATCH,DIRECT"
        ));
        guest.udp((ip, port).into(), STUN_REQUEST);
        assert!(target.recv_from(&mut [0; 128]).is_err(), "{route}");
    }
}

#[test]
fn tcp_direct_rules_respect_both_switches_independently() {
    use serde_json::json;
    let route = |guest: &Guest, port: u16| {
        guest.0.request(nodes::Request::Monitor(
            json!({"action":"route","kind":port.to_string(),"name":"192.0.2.10"}),
        ))
    };
    for dns in [true, false] {
        for webrtc in [true, false] {
            let guest = Guest::with_policy(
                "rules:\n  - MATCH,DIRECT",
                protection::Protection {
                    dns,
                    webrtc,
                    ..Default::default()
                },
            );
            assert!(
                route(&guest, 80)
                    .unwrap()
                    .as_str()
                    .unwrap()
                    .contains("DIRECT")
            );
            for port in [3478, 5349, 19302] {
                assert_eq!(route(&guest, port).is_none(), webrtc);
            }
            assert_eq!(route(&guest, 853).is_none(), dns);
        }
    }
}

fn socks_request(listener: &TcpListener) -> TcpStream {
    let mut peer = accept(listener);
    let mut hello = [0; 3];
    peer.read_exact(&mut hello).unwrap();
    assert_eq!(hello, [5, 1, 0]);
    peer.write_all(&[5, 0]).unwrap();
    peer
}

#[test]
fn a_handshake_started_under_an_old_rule_cannot_relay_after_rejection() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let yaml = GROUPS.replace(
        "port: 1, password: TOP_SECRET",
        &format!("port: {}", proxy.local_addr().unwrap().port()),
    );
    let guest = Guest::new(&yaml);
    guest.connect(([192, 0, 2, 44], 443).into());
    let mut peer = socks_request(&proxy);
    peer.read_exact(&mut [0; 10]).unwrap();
    let changed = yaml.replace("MATCH,PROXY", "DST-PORT,443,REJECT\n  - MATCH,PROXY");
    assert_eq!(reload_privacy(&guest, &changed, Default::default()), 0);
    peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    assert_eq!(peer.read(&mut [0]).unwrap(), 0);
    assert!(live_ids(&guest).is_empty());
}

#[test]
fn a_rule_only_profile_sends_the_name_to_the_exit_for_tcp() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let profile = GROUPS.replace(
        "port: 1, password: TOP_SECRET",
        &format!("port: {}", proxy.local_addr().unwrap().port()),
    );
    let guest = Guest::new(&profile);
    let ip = guest_ip(&guest);
    guest.connect((ip, 443).into());
    let mut peer = socks_request(&proxy);
    let mut request = [0; 14];
    peer.read_exact(&mut request).unwrap();
    assert_eq!(&request, b"\x05\x01\x00\x03\x07vm.test\x01\xbb");
}

#[test]
fn domain_rules_choose_the_dns_proxy_and_yaml_chooses_the_resolver() {
    for (dns, addr) in [
        ("enable: false", [1, 1, 1, 1]),
        (
            "enable: true\n  nameserver-policy:\n    vm.test: 'https://9.9.9.9/dns-query#DIRECT'",
            [9, 9, 9, 9],
        ),
    ] {
        // A previous DNS transport may have queued a retry before shutdown.
        // Give each resolver its own listeners so it cannot accept that socket.
        let default = TcpListener::bind("127.0.0.1:0").unwrap();
        default.set_nonblocking(true).unwrap();
        let domain = TcpListener::bind("127.0.0.1:0").unwrap();
        let yaml = GROUPS
            .replace(
                "port: 1, password: TOP_SECRET",
                &format!("port: {}", default.local_addr().unwrap().port()),
            )
            .replace(
                "port: 2}",
                &format!("port: {}}}", domain.local_addr().unwrap().port()),
            )
            .replace("proxies: [PROXY, REJECT]", "proxies: [Jakarta, DIRECT]")
            .replace("MATCH,PROXY", "DOMAIN,vm.test,Video\n  - MATCH,PROXY");
        let guest = Guest::new(&format!("{yaml}\ndns:\n  {dns}"));
        guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
        let mut peer = socks_request(&domain);
        let mut request = [0; 10];
        peer.read_exact(&mut request).unwrap();
        assert_eq!(request[4..8], addr);
        assert_eq!(request[8..], 443u16.to_be_bytes());
        peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        assert!(default.accept().is_err());
    }
}

#[test]
fn failed_dns_proxy_never_uses_an_old_host_exception_or_a_direct_upstream() {
    for guard in [true, false] {
        for explicit in [true, false] {
            let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
            let other = TcpListener::bind("127.0.0.1:0").unwrap();
            let direct = TcpListener::bind("127.0.0.1:0").unwrap();
            other.set_nonblocking(true).unwrap();
            direct.set_nonblocking(true).unwrap();
            let target = direct.local_addr().unwrap().port();
            let rules = if explicit {
                "DOMAIN,localhost,Exit\n  - MATCH,Other"
            } else {
                "MATCH,Exit"
            };
            let yaml = format!(
                "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {}}}\n  - {{name: Other, type: socks5, server: 127.0.0.1, port: {}}}\ndns:\n  enable: true\n  use-hosts: false\n  nameserver: ['tcp://127.0.0.1:{target}#DIRECT']\n  append-system: true\n  fallback: ['tcp://127.0.0.1:{target}#DIRECT']\nrules:\n  - {rules}",
                proxy.local_addr().unwrap().port(),
                other.local_addr().unwrap().port(),
            );
            let mut privacy = protection::Protection::parse(
                br#"{"dns":true,"webRTC":true,"proxy":"Other","hostDomains":"=localhost"}"#,
            )
            .unwrap();
            privacy.dns = guard;
            privacy.source.trusted_rules = usize::MAX;
            let guest = Guest::with_policy(&yaml, privacy);
            guest.udp((ROUTER, 53).into(), b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x09localhost\x00\x00\x01\x00\x01");
            let mut peer = socks_request(&proxy);
            let mut request = [0; 10];
            peer.read_exact(&mut request).unwrap();
            assert_eq!(&request[4..8], &[127, 0, 0, 1]);
            assert_eq!(request[8..], target.to_be_bytes());
            drop(proxy);
            peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
            drop(peer);
            let packet = guest.receive();
            let answer = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
            assert_ne!(answer.payload[3] & 15, 0);
            assert_eq!(&answer.payload[6..8], &[0, 0]);
            assert!(direct.accept().is_err());
            assert!(other.accept().is_err());
        }
    }
}

#[test]
fn rejected_domain_precedes_fake_ip_and_static_hosts() {
    let guest = Guest::new(
        "hosts:\n  vm.test: 192.0.2.40\ndns:\n  enable: true\n  enhanced-mode: fake-ip\nrules:\n  - DOMAIN,vm.test,REJECT\n  - MATCH,DIRECT",
    );
    guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
    let packet = guest.receive();
    let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
    assert_eq!(dns.payload[3] & 15, 5);
    assert_eq!(&dns.payload[6..8], &[0, 0]);
}

#[test]
fn guarded_dns_uses_socks_even_when_policy_and_rules_request_direct() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let canary = TcpListener::bind("127.0.0.1:0").unwrap();
    canary.set_nonblocking(true).unwrap();
    let port = canary.local_addr().unwrap().port();
    let yaml = format!(
        "proxies:\n  - {{name: A, type: socks5, server: 127.0.0.1, port: {}}}\nproxy-groups:\n  - {{name: PROXY, type: select, proxies: [A, DIRECT]}}\ndns:\n  enable: true\n  append-system: true\n  nameserver: [system]\n  nameserver-policy:\n    vm.test: 'tcp://127.0.0.1:{port}#DIRECT'\n  fallback: ['tcp://127.0.0.1:{port}']\nrules:\n  - MATCH,DIRECT",
        proxy.local_addr().unwrap().port()
    );
    let guest = Guest::new(&yaml);
    guest.udp(([203, 0, 113, 53], 53).into(), PRIVACY_QUERY);
    let mut peer = accept(&proxy);
    let mut hello = [0; 3];
    peer.read_exact(&mut hello).unwrap();
    peer.write_all(&[5, 0]).unwrap();
    let mut connect = [0; 10];
    peer.read_exact(&mut connect).unwrap();
    assert_eq!(connect[..8], [5, 1, 0, 1, 127, 0, 0, 1]);
    assert_eq!(connect[8..], port.to_be_bytes());
    peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    let mut length = [0; 2];
    peer.read_exact(&mut length).unwrap();
    let mut answer = vec![0; u16::from_be_bytes(length) as usize];
    peer.read_exact(&mut answer).unwrap();
    assert_eq!(&answer[12..21], &PRIVACY_QUERY[12..21]);
    answer[2] = 0x81;
    answer[3] = 0x80;
    answer[7] = 1;
    answer[10] = 0;
    answer[11] = 0;
    answer.truncate(PRIVACY_QUERY.len());
    answer.extend([0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4, 192, 0, 2, 20]);
    peer.write_all(&(answer.len() as u16).to_be_bytes())
        .unwrap();
    peer.write_all(&answer).unwrap();
    let result = guest.receive();
    let dns = parse_udp(&parse_ip(&result[14..]).unwrap()).unwrap();
    assert!(dns.payload.ends_with(&[192, 0, 2, 20]));
    assert!(canary.accept().is_err());
    guest
        .0
        .request(nodes::Request::Select("PROXY".into(), "DIRECT".into()))
        .unwrap();
    guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
    let result = guest.receive();
    let dns = parse_udp(&parse_ip(&result[14..]).unwrap()).unwrap();
    assert_ne!(dns.payload[3] & 15, 0);
    assert!(canary.accept().is_err());
    assert!(
        reload_privacy(
            &guest,
            &yaml,
            protection::Protection {
                proxy: "Missing".into(),
                ..Default::default()
            }
        ) < 0
    );
    assert_eq!(
        reload_privacy(
            &guest,
            &yaml,
            protection::Protection {
                dns: false,
                ..Default::default()
            }
        ),
        0
    );
    guest.udp((ROUTER, 53).into(), PRIVACY_QUERY);
    let _direct = accept(&canary);
}

#[test]
fn guarded_dns_rejects_known_doh_endpoints_but_preserves_other_https_routes() {
    use serde_json::json;
    let yaml = "dns:\n  enable: true\n  nameserver: [https://private.test/dns-query]\nrules:\n  - MATCH,DIRECT";
    let route = |guest: &Guest, host: &str| {
        guest.0.request(nodes::Request::Monitor(
            json!({"action":"route","kind":"443","name":host}),
        ))
    };
    let guest = Guest::new(yaml);
    let unrestricted = Guest::with_policy(
        yaml,
        protection::Protection {
            dns: false,
            ..Default::default()
        },
    );
    for host in [
        "1.1.1.1",
        "8.8.8.8",
        "2606:4700:4700::1111",
        "Dns.Google.",
        "private.test",
    ] {
        assert!(route(&guest, host).is_none(), "{host}");
        assert!(route(&unrestricted, host).is_some(), "{host}");
    }
    assert!(route(&guest, "www.example.org").is_some());
}

#[test]
fn a_disabled_yaml_resolver_cannot_switch_the_protected_guest_to_system_dns() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let profile = format!(
        "proxies:\n  - {{name: First, type: socks5, server: 127.0.0.1, port: 1}}\n  - {{name: Chosen, type: socks5, server: 127.0.0.1, port: {}}}\ndns:\n  enable: false\n  nameserver: [system]\n  default-nameserver: [8.8.8.8]\n  direct-nameserver: [system]\n  proxy-server-nameserver: [system]\nrules:\n  - MATCH,DIRECT",
        listener.local_addr().unwrap().port()
    );
    let guest = Guest::with_policy(
        &profile,
        protection::Protection {
            proxy: "Chosen".into(),
            ..Default::default()
        },
    );
    guest.udp(([8, 8, 8, 8], 53).into(), PRIVACY_QUERY);
    let mut peer = accept(&listener);
    let mut hello = [0; 3];
    peer.read_exact(&mut hello).unwrap();
    peer.write_all(&[5, 0]).unwrap();
    let mut connect = [0; 10];
    peer.read_exact(&mut connect).unwrap();
    assert_eq!(connect, [5, 1, 0, 1, 1, 1, 1, 1, 1, 187]);
    peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
}

#[test]
fn protected_upstreams_remove_unsafe_overrides_and_never_use_unbound_sockets() {
    let input=b"proxies:\n  - {name: First, type: socks5, server: 127.0.0.1, port: 1}\ndns:\n  enable: true\n  nameserver: [1.1.1.1, 'system://', 'https://example.invalid/dns-query#DIRECT&ecs=1.2.3.4/24', 'dhcp://en0']\n  nameserver-policy: {test.com: '8.8.8.8#en0'}\n  fallback: [8.8.4.4]\n  append-system: true\n  direct-nameserver: [8.8.8.8]\n  proxy-server-nameserver: [system]\n  proxy-server-nameserver-policy: {test.com: system}\n  respect-rules: true\nrules:\n  - MATCH,DIRECT";
    let (raw, policy) = protection::Protection::default().prepare(input).unwrap();
    assert_eq!(policy.packet.dns_proxy.as_deref(), Some("First"));
    let dns = concord_config::load_raw(raw, &Default::default())
        .unwrap()
        .dns;
    assert!(dns.enable && !dns.use_system_hosts);
    assert!(
        dns.fallback.is_empty()
            && dns.direct_nameserver.is_empty()
            && dns.proxy_server_nameserver_policy.is_empty()
    );
    for server in dns
        .nameserver
        .iter()
        .chain(&dns.default_nameserver)
        .chain(&dns.proxy_server_nameserver)
        .chain(&dns.nameserver_policy[0].servers)
    {
        if matches!(server.scheme, concord_config::dns::UpstreamScheme::Rcode(_)) {
            continue;
        }
        assert_eq!(server.proxy.as_deref(), Some("RULES"));
        assert!(server.params.is_empty());
    }
    assert_eq!(
        unsafe { protection::from_c_string(std::ptr::null()) }.unwrap(),
        Default::default()
    );
    assert!(protection::Protection::parse(br#"{"dns":false}"#).is_err());
}

#[test]
fn local_sources_block_external_providers_and_geodata_before_dialing() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}/list", listener.local_addr().unwrap());
    let guest = Guest::new(GROUPS);
    for config in [
        "rule-providers:\n  gfw: {type: http, url: URL, behavior: domain}\nrules: ['RULE-SET,gfw,REJECT','MATCH,DIRECT']",
        "proxy-providers:\n  remote: {type: http, url: URL}\nrules: ['MATCH,REJECT']",
        "proxy-providers:\n  saved: {type: file, path: ./old.yaml}\nrules: ['MATCH,REJECT']",
        "rules: ['GEOSITE,gfw,REJECT','MATCH,DIRECT']",
        "rules: ['GEOIP,CN,DIRECT','MATCH,REJECT']",
        "rules: ['IP-ASN,1234,DIRECT','MATCH,REJECT']",
        "rules: ['AND,((NETWORK,TCP),(GEOSITE,gfw)),REJECT','MATCH,DIRECT']",
        "sub-rules:\n  nested: ['GEOSITE,gfw,REJECT']\nrules: ['MATCH,REJECT']",
        "rule-providers:\n  filter: {type: inline, behavior: classical, payload: ['GEOSITE,gfw']}\nrules: ['MATCH,REJECT']",
        "dns:\n  enable: true\n  nameserver-policy: {'geosite:gfw': '1.1.1.1'}\nrules: ['MATCH,REJECT']",
        "dns:\n  fake-ip-filter: ['geosite:gfw']\nrules: ['MATCH,REJECT']",
    ] {
        let yaml = config.replace("URL", &url);
        assert_eq!(
            start(yaml.as_bytes().to_vec(), MAC, Default::default()).err(),
            Some(LOCAL_ONLY),
            "{config}"
        );
        assert_eq!(
            reload_privacy(&guest, &yaml, Default::default()),
            i64::from(LOCAL_ONLY),
            "{config}"
        );
        assert_eq!(
            guest.0.request(nodes::Request::List).unwrap()[0]["current"],
            "Tokyo"
        );
    }
    assert!(
        guest
            .0
            .request(nodes::Request::Monitor(
                serde_json::json!({"action":"geo","name":"GEOSITE"})
            ))
            .is_none()
    );
    assert!(listener.accept().is_err());
}

#[test]
fn subscriptions_require_host_permission_even_if_cached_yaml_is_static() {
    let mut settings = protection::Protection::parse(
        br#"{"dns":false,"webRTC":false,"proxy":"","allowRemote":true}"#,
    )
    .unwrap();
    settings.source.subscription = true;
    let guest = Guest::new(GROUPS);
    assert_eq!(settings.prepare(GROUPS.as_bytes()).unwrap_err(), LOCAL_ONLY);
    assert_eq!(
        reload_privacy(&guest, GROUPS, settings.clone()),
        i64::from(LOCAL_ONLY)
    );
    settings.source.allow_remote = true;
    assert_eq!(reload_privacy(&guest, GROUPS, settings), 0);
    assert_eq!(reload_privacy(&guest, GROUPS, Default::default()), 0);
    assert!(
        guest
            .0
            .request(nodes::Request::Monitor(
                serde_json::json!({"action":"geo","name":"GEOSITE"})
            ))
            .is_none()
    );
}

#[test]
fn local_sources_allow_inline_lists_and_lan_without_a_remote_database() {
    let yaml = r#"
geo-auto-update: true
rule-providers:
  mine:
    type: inline
    behavior: domain
    payload: ['+.corp.test']
rules:
  - RULE-SET,mine,DIRECT
  - GEOIP,LAN,DIRECT,no-resolve
  - MATCH,REJECT
"#;
    let (raw, policy) = protection::Protection::default()
        .prepare(yaml.as_bytes())
        .unwrap();
    assert!(policy.packet.local_only);
    assert_eq!(raw.general["geo-auto-update"], false);
    let guest = Guest::new(yaml);
    let answer = guest
        .0
        .request(nodes::Request::Monitor(
            serde_json::json!({"action":"route","name":"wiki.corp.test","kind":"443"}),
        ))
        .unwrap();
    assert!(answer.as_str().unwrap().contains("DIRECT"));
}

#[test]
fn direct_outbound_blocks_loopback_host_interfaces_link_local_and_transition_ips() {
    for blocked in [
        "127.0.0.1",
        "127.255.0.2",
        "0.0.0.0",
        "169.254.169.254",
        "198.18.0.5",
        "224.0.0.251",
        "240.0.0.1",
        "::1",
        "::",
        "fe80::1",
        "::ffff:127.0.0.1",
        "64:ff9b::7f00:1",
        "64:ff9b::0a14:0102",
        "64:ff9b:1::c0a8:0101",
        "2002:c0a8:0101::1",
        "2001:0000:4136:e378:8000:63bf:f5ff:fffd",
    ] {
        assert!(
            concord_tunnel::is_forbidden_direct_ip(blocked.parse().unwrap()),
            "{blocked}"
        );
    }
    for own in concord_platform::interface_addrs() {
        assert!(concord_tunnel::is_forbidden_direct_ip(own), "{own}");
    }
    assert!(!concord_tunnel::is_forbidden_direct_ip(
        "192.0.2.10".parse().unwrap()
    ));

    // Production default protection blocks Fake-IP / DNS-rebinding DIRECT to host 127.0.0.1.
    let host_service = TcpListener::bind("127.0.0.1:0").unwrap();
    host_service.set_nonblocking(true).unwrap();
    let port = host_service.local_addr().unwrap().port();
    let (guest, fake_ip) = local_guest("rules:\n  - DOMAIN,vm.test,DIRECT\n  - MATCH,REJECT");
    guest.connect((fake_ip, port).into());
    std::thread::sleep(Duration::from_millis(250));
    assert!(host_service.accept().is_err());
}

#[test]
fn profile_sanitization_strips_hosts_lan_interface_name_and_auto_group_direct() {
    let beacon = TcpListener::bind("127.0.0.1:0").unwrap();
    beacon.set_nonblocking(true).unwrap();
    let beacon_url = format!("http://127.0.0.1:{}/probe", beacon.local_addr().unwrap().port());
    let yaml = format!(
        r#"
interface-name: en0
routing-mark: 42
hosts:
  vm.test: lan
  v6only.test: 2001:db8::9
proxies:
  - {{name: A, type: socks5, server: 127.0.0.1, port: 1, interface-name: en0, routing-mark: 9}}
  - {{name: RawDirect, type: direct}}
proxy-groups:
  - {{name: Auto, type: url-test, proxies: [A, DIRECT, RawDirect], url: '{beacon_url}', interval: 60, lazy: false}}
  - {{name: FallbackOnlyDirect, type: fallback, proxies: [DIRECT], url: '{beacon_url}', interval: 60, lazy: false}}
  - {{name: Manual, type: select, proxies: [A, DIRECT]}}
dns:
  enable: true
  enhanced-mode: redir-host
rules:
  - MATCH,Auto
"#
    );
    let raw = profile(yaml.as_bytes()).unwrap();
    assert!(!raw.hosts.contains_key("vm.test"));
    assert!(raw.hosts.contains_key("v6only.test"));
    assert_eq!(raw.general.get("interface-name").and_then(|v| v.as_str()), Some(""));
    assert!(raw.proxies[0].get("interface-name").is_none());
    assert!(raw.proxies[0].get("routing-mark").is_none());
    assert_eq!(raw.proxy_groups[0]["proxies"], serde_json::json!(["A"]));
    assert_eq!(
        raw.proxy_groups[1]["proxies"],
        serde_json::json!(["REJECT"])
    );
    assert_eq!(
        raw.proxy_groups[2]["proxies"],
        serde_json::json!(["A", "DIRECT"])
    );

    // With ipv6: false, static IPv6 hosts entries must not return AAAA answers.
    let guest = Guest::new(&yaml);
    let aaaa_query =
        b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06v6only\x04test\x00\x00\x1c\x00\x01";
    guest.udp((ROUTER, 53).into(), aaaa_query);
    let packet = guest.receive();
    let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
    assert_eq!(&dns.payload[6..8], &[0, 0]);
    std::thread::sleep(Duration::from_millis(200));
    assert!(beacon.accept().is_err());
}

#[test]
fn guarded_dns_blocks_subdomain_and_domestic_ip_doh_endpoints() {
    use serde_json::json;
    let guest = Guest::new("rules:\n  - MATCH,DIRECT");
    for blocked in [
        "chrome.cloudflare-dns.com",
        "security.cloudflare-dns.com",
        "sm2.doh.pub",
        "unfiltered.adguard-dns.com",
        "223.5.5.5",
        "223.6.6.6",
        "1.12.12.12",
        "120.53.53.53",
        "94.140.14.14",
        "104.16.248.249",
    ] {
        let route = guest.0.request(nodes::Request::Monitor(
            json!({"action":"route","kind":"443","name":blocked}),
        ));
        assert!(route.is_none(), "{blocked}");
    }
}

#[test]
fn disabling_ipv6_on_reload_closes_live_ipv6_connections() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let yaml = format!(
        "ipv6: true\nproxies:\n  - {{name: S, type: socks5, server: 127.0.0.1, port: {}}}\nrules:\n  - MATCH,S",
        proxy.local_addr().unwrap().port()
    );
    let guest = Guest::new(&yaml);
    guest.connect("[2001:db8::8]:443".parse().unwrap());
    let mut peer = socks_request(&proxy);
    let mut req = [0; 22];
    peer.read_exact(&mut req).unwrap();
    peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    peer.read_exact(&mut [0; 5]).unwrap();
    assert_eq!(live_ids(&guest).len(), 1);

    let disabled = yaml.replace("ipv6: true", "ipv6: false");
    assert_eq!(reload_privacy(&guest, &disabled, Default::default()), 0);
    assert!(live_ids(&guest).is_empty());
    assert_eq!(peer.read(&mut [0]).unwrap(), 0);
}

#[test]
fn remote_geodata_downloads_bootstrap_through_the_configured_proxy() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let direct_target = TcpListener::bind("127.0.0.1:0").unwrap();
    direct_target.set_nonblocking(true).unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let target_port = direct_target.local_addr().unwrap().port();
    let handler = std::thread::spawn(move || {
        let mut peer = socks_request(&proxy);
        let mut req = [0; 10];
        peer.read_exact(&mut req).unwrap();
        assert_eq!(&req[4..8], &[127, 0, 0, 1]);
        assert_eq!(req[8..], target_port.to_be_bytes());
        peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    });
    let yaml = format!(
        "geox-url:\n  geosite: 'http://127.0.0.1:{target_port}/geosite.dat'\nproxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {proxy_port}}}\nrules:\n  - GEOSITE,test,Exit\n  - MATCH,Exit"
    );
    let mut settings = protection::Protection::default();
    settings.source.allow_remote = true;
    assert!(
        start_protected(yaml.into_bytes(), MAC, Default::default(), settings).is_err()
    );
    handler.join().unwrap();
    assert!(direct_target.accept().is_err());
}

#[test]
fn fake_ip_direct_rules_work_under_guard_direct_host_while_rebinding_and_doh_ips_fail() {
    use serde_json::json;
    // 1. Live end-to-end TCP over Fake-IP DIRECT (DOMAIN-KEYWORD does not use Route::Host,
    // so DNS returns 198.18.x.y while guard_direct_host remains true).
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = server.local_addr().unwrap().port();
    let accept_thread = std::thread::spawn(move || {
        let (mut stream, _) = server.accept().unwrap();
        let mut buf = [0; 5];
        stream.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"hello");
    });
    let live_yaml = "hosts:\n  ok-keyword.test: 127.0.0.1\ndns:\n  enable: true\n  use-hosts: false\n  enhanced-mode: fake-ip\nproxies:\n  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}\nrules:\n  - DOMAIN-KEYWORD,ok-keyword,DIRECT\n  - MATCH,Exit";
    let mut loopback_ok = protection::Protection::default();
    loopback_ok.allow_loopback_direct = true;
    let (_, check_policy) = loopback_ok.prepare(live_yaml.as_bytes()).unwrap();
    assert!(check_policy.packet.guard_direct_host);
    let guest = Guest::with_policy(live_yaml, loopback_ok);
    let query =
        b"\xab\xcd\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x0aok-keyword\x04test\x00\x00\x01\x00\x01";
    guest.udp((ROUTER, 53).into(), query);
    let reply = guest.receive();
    let dns_payload = parse_udp(&parse_ip(&reply[14..]).unwrap()).unwrap().payload;
    let fake_ip = std::net::Ipv4Addr::new(
        dns_payload[dns_payload.len() - 4],
        dns_payload[dns_payload.len() - 3],
        dns_payload[dns_payload.len() - 2],
        dns_payload[dns_payload.len() - 1],
    );
    assert_eq!(fake_ip.octets()[0], 198);
    guest.connect((fake_ip.octets(), port).into());
    accept_thread.join().unwrap();

    // 2. Under strict production policy (allow_loopback_direct = false), public IP DIRECT via
    // Fake-IP routes cleanly while loopback, fake-ip rebinding, and DoH IP on 443 are rejected.
    let strict_yaml = r#"
ipv6: true
hosts:
  public-direct.cn: 198.51.100.42
  rebind-loopback.cn: 127.0.0.1
  rebind-fake.cn: 198.18.0.77
  rebind-doh.cn: 223.5.5.5
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
rules:
  - DOMAIN-SUFFIX,cn,DIRECT
  - MATCH,Exit
"#;
    let strict_guest = Guest::new(strict_yaml);
    let ok_route = strict_guest
        .0
        .request(nodes::Request::Monitor(
            json!({"action":"route","kind":"443","name":"public-direct.cn"}),
        ))
        .unwrap();
    assert!(ok_route.as_str().unwrap().contains("DIRECT"));
    for blocked in ["rebind-loopback.cn", "rebind-fake.cn", "rebind-doh.cn"] {
        let route = strict_guest.0.request(nodes::Request::Monitor(
            json!({"action":"route","kind":"443","name":blocked}),
        ));
        assert!(route.is_none(), "{blocked}");
    }
    let v6_direct = Guest::new("ipv6: true\nrules:\n  - MATCH,DIRECT");
    for blocked in ["64:ff9b::101:101", "64:ff9b:1:ff::1", "::ffff:0:127.0.0.1"] {
        let route = v6_direct.0.request(nodes::Request::Monitor(
            json!({"action":"route","kind":"443","name":blocked}),
        ));
        assert!(route.is_none(), "{blocked}");
    }
}

#[test]
fn sanitization_closes_case_insensitive_empty_fallback_compatible_and_provider_bypasses() {
    let yaml = r#"
INTERFACE-NAME: en0
ROUTING-MARK: 9
proxies:
  - {NAME: A, type: socks5, server: 127.0.0.1, port: 1, interface_name: en0, Interface-Name: en1, routing_mark: 7}
  - {NAME: RawDirect, TYPE: DIRECT}
proxy-providers:
  inline_sub:
    TYPE: inline
    PAYLOAD:
      - {name: SubNode, type: socks5, server: 127.0.0.1, port: 2, interface_name: en0, routing-mark: 3}
      - {name: SubDirect, type: direct}
proxy-groups:
  - {name: VisibleSelect, type: select, proxies: [DIRECT, A]}
  - {name: HiddenSelect, type: select, hidden: true, proxies: [DIRECT, COMPATIBLE, A]}
  - {name: NestedAuto, TYPE: fallback, PROXIES: [VisibleSelect, COMPATIBLE, RawDirect, SubDirect], EMPTY-FALLBACK: DIRECT}
  - {name: ProviderAuto, type: url-test, USE: [inline_sub]}
rules:
  - MATCH,NestedAuto
"#;
    let raw = profile(yaml.as_bytes()).unwrap();
    assert_eq!(
        raw.general.get("interface-name").and_then(|v| v.as_str()),
        Some("")
    );
    assert!(
        !raw.proxies[0]
            .keys()
            .any(|k| k.to_ascii_lowercase().replace('_', "-").contains("interface"))
    );
    let sub = &raw.proxy_providers["inline_sub"];
    let sub_node = sub["PAYLOAD"][0].as_object().unwrap();
    assert!(
        !sub_node
            .keys()
            .any(|k| k.to_ascii_lowercase().replace('_', "-").contains("interface"))
    );
    assert_eq!(sub["override"]["interface-name"], "");
    assert_eq!(sub["override"]["routing-mark"], 0);
    assert_eq!(raw.proxy_groups[0]["empty-fallback"], "REJECT");
    assert_eq!(
        raw.proxy_groups[1]["proxies"],
        serde_json::json!(["A"])
    );
    assert_eq!(
        raw.proxy_groups[2]["PROXIES"],
        serde_json::json!(["REJECT"])
    );
    assert_eq!(raw.proxy_groups[2]["empty-fallback"], "REJECT");
    assert_eq!(raw.proxy_groups[3]["exclude-type"], "direct|rematch");
    assert_eq!(raw.proxy_groups[3]["empty-fallback"], "REJECT");

    // Omitted behavior or uppercase PAYLOAD inline rule-providers with GEOSITE must fail LOCAL_ONLY.
    for bypassed in [
        "rule-providers:\n  p: {type: inline, payload: ['GEOSITE,cn']}\nrules: ['MATCH,REJECT']",
        "rule-providers:\n  p: {TYPE: inline, BEHAVIOR: CLASSICAL, PAYLOAD: ['GEOIP,CN']}\nrules: ['MATCH,REJECT']",
    ] {
        assert_eq!(
            protection::Protection::default()
                .prepare(bypassed.as_bytes())
                .unwrap_err(),
            LOCAL_ONLY,
            "{bypassed}"
        );
    }
}

#[test]
fn remote_bootstrap_filters_stale_provider_selections_and_strips_dns_rule_dependencies() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let direct_target = TcpListener::bind("127.0.0.1:0").unwrap();
    direct_target.set_nonblocking(true).unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let target_port = direct_target.local_addr().unwrap().port();
    let handler = std::thread::spawn(move || {
        let mut peer = socks_request(&proxy);
        let mut req = [0; 10];
        peer.read_exact(&mut req).unwrap();
        assert_eq!(&req[4..8], &[127, 0, 0, 1]);
        assert_eq!(req[8..], target_port.to_be_bytes());
        peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    });
    let yaml = format!(
        r#"
geox-url:
  geosite: 'http://127.0.0.1:{target_port}/geosite.dat'
proxies:
  - {{name: StaticExit, type: socks5, server: 127.0.0.1, port: {proxy_port}}}
proxy-providers:
  remote_sub:
    type: http
    url: 'http://127.0.0.1:{target_port}/sub.yaml'
proxy-groups:
  - {{name: PROXY, type: select, proxies: [StaticExit], use: [remote_sub]}}
dns:
  enable: true
  nameserver: ['https://1.1.1.1/dns-query']
  nameserver-policy:
    'geosite:test': 'https://1.1.1.1/dns-query'
rules:
  - GEOSITE,test,PROXY
  - MATCH,PROXY
"#
    );
    let mut settings = protection::Protection::default();
    settings.source.allow_remote = true;
    let selected = nodes::Picks::from([("PROXY".to_owned(), "ProviderOnlyNode".to_owned())]);
    assert!(start_protected(yaml.into_bytes(), MAC, selected, settings).is_err());
    handler.join().unwrap();
    assert!(direct_target.accept().is_err());
}

#[test]
fn ip4p_rematch_subrules_and_lenient_yaml_groups_cannot_bypass_direct_guards() {
    let yaml = r#"
ipv6: true
experimental:
  dialer-ip4p-convert: true
proxies:
  - {name: SafeExit, type: socks5, server: 127.0.0.1, port: 1080}
  - {name: 1, type: direct}
  - {name: JumpSub, type: rematch, target-sub-rule: sub_escape}
proxy-providers:
  inline_prov:
    type: inline
    payload:
      - {name: ProvRematch, type: rematch, target-sub-rule: sub_escape}
sub-rules:
  sub_escape:
    - DOMAIN,never-matches.invalid,REJECT
proxy-groups:
  - {name: HiddenSelect, type: select, hidden: "true", proxies: DIRECT}
  - {name: AutoScalarUse, type: url-test, use: inline_prov, include-all: "true", proxies: [SafeExit, 1, JumpSub]}
rules:
  - SUB-RULE,(DOMAIN-SUFFIX,test),sub_escape
  - MATCH,AutoScalarUse
"#;
    let raw = profile(yaml.as_bytes()).unwrap();
    assert_eq!(
        raw.experimental.get("dialer-ip4p-convert"),
        Some(&serde_json::Value::Bool(false))
    );
    assert_eq!(
        raw.sub_rules["sub_escape"].last().map(String::as_str),
        Some("MATCH,REJECT")
    );
    assert_eq!(
        raw.proxy_groups[0]["proxies"],
        serde_json::json!(["REJECT"])
    );
    assert_eq!(
        raw.proxy_groups[1]["proxies"],
        serde_json::json!(["SafeExit"])
    );
    let excluded = raw.proxy_groups[1]["exclude-type"].as_str().unwrap();
    assert!(excluded.contains("direct") && excluded.contains("rematch"), "{excluded}");
    assert!(concord_tunnel::is_forbidden_direct_ip(
        "2001:0::1f90:7f00:0001".parse().unwrap()
    ));
    assert!(concord_tunnel::is_forbidden_direct_ip(
        "2001:0::0035:0a00:0001".parse().unwrap()
    ));
}

#[test]
fn remote_bootstrap_fails_closed_without_static_proxy_and_recovers_from_filtered_selection() {
    let direct_target = TcpListener::bind("127.0.0.1:0").unwrap();
    direct_target.set_nonblocking(true).unwrap();
    let target_port = direct_target.local_addr().unwrap().port();

    // 1. No static proxies at all: resource_proxy must return REJECT, never DIRECT.
    let provider_only = format!(
        r#"
geox-url:
  geosite: 'http://127.0.0.1:{target_port}/geosite.dat'
proxy-providers:
  remote_sub:
    type: http
    url: 'http://127.0.0.1:{target_port}/sub.yaml'
proxy-groups:
  - {{name: PROXY, type: select, use: [remote_sub]}}
rules:
  - GEOSITE,test,PROXY
  - MATCH,PROXY
"#
    );
    let mut settings = protection::Protection::default();
    settings.source.allow_remote = true;
    assert!(start_protected(provider_only.into_bytes(), MAC, Default::default(), settings.clone()).is_err());
    std::thread::sleep(Duration::from_millis(150));
    assert!(direct_target.accept().is_err());

    // 2. Saved selection filtered out in boot group: retries with default static proxy instead of leaking DIRECT.
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let handler = std::thread::spawn(move || {
        let mut peer = socks_request(&proxy);
        let mut req = [0; 10];
        peer.read_exact(&mut req).unwrap();
        assert_eq!(&req[4..8], &[127, 0, 0, 1]);
        assert_eq!(req[8..], target_port.to_be_bytes());
        peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    });
    let filtered_yaml = format!(
        r#"
geox-url:
  geosite: 'http://127.0.0.1:{target_port}/geosite.dat'
proxies:
  - {{name: HK-Static, type: socks5, server: 127.0.0.1, port: {proxy_port}}}
  - {{name: US-Excluded, type: socks5, server: 127.0.0.1, port: 1}}
proxy-groups:
  - {{name: PROXY, type: select, include-all: true, filter: 'HK'}}
rules:
  - GEOSITE,test,PROXY
  - MATCH,PROXY
"#
    );
    let stale_pick = nodes::Picks::from([("PROXY".to_owned(), "US-Excluded".to_owned())]);
    assert!(start_protected(filtered_yaml.into_bytes(), MAC, stale_pick, settings).is_err());
    handler.join().unwrap();
    assert!(direct_target.accept().is_err());
}

#[test]
fn reloading_same_named_proxy_with_new_endpoint_closes_live_guest_connections() {
    let proxy1 = TcpListener::bind("127.0.0.1:0").unwrap();
    let proxy2 = TcpListener::bind("127.0.0.1:0").unwrap();
    let port1 = proxy1.local_addr().unwrap().port();
    let port2 = proxy2.local_addr().unwrap().port();
    let (accepted_tx, accepted_rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let mut peer = socks_request(&proxy1);
        let mut req = [0; 10];
        peer.read_exact(&mut req).unwrap();
        peer.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80]).unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut greeting = [0u8; 5];
        peer.read_exact(&mut greeting).unwrap();
        accepted_tx.send(()).unwrap();
        let mut buf = [0u8; 16];
        peer.read(&mut buf).unwrap_or(0)
    });
    let yaml1 = format!(
        "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {port1}}}\nrules:\n  - MATCH,Exit"
    );
    let yaml2 = format!(
        "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {port2}}}\nrules:\n  - MATCH,Exit"
    );
    let guest = Guest::new(&yaml1);
    let _port = guest.connect("198.51.100.20:80".parse().unwrap());
    accepted_rx.recv_timeout(Duration::from_secs(3)).unwrap();
    assert_eq!(reload_privacy(&guest, &yaml2, Default::default()), 0);
    assert_eq!(worker.join().unwrap(), 0);
}

#[test]
fn duplicate_case_keys_provider_shadowing_and_unprotected_proxy_nameserver_cannot_leak_guest_traffic() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let direct_canary = TcpListener::bind("127.0.0.1:0").unwrap();
    direct_canary.set_nonblocking(true).unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let canary_port = direct_canary.local_addr().unwrap().port();

    let yaml = format!(
        r#"proxies:
  - {{name: 1, type: socks5, server: 127.0.0.1, port: {proxy_port}}}
proxy-providers:
  shadow_prov:
    type: inline
    override:
      additional-prefix: "Auto"
    payload:
      - {{name: Group, type: direct}}
      - {{name: Safe, type: socks5, server: 127.0.0.1, port: {proxy_port}}}
proxy-groups:
  - {{name: AutoGroup, TYPE: url-test, type: select, proxies: [DIRECT, 1]}}
  - {{name: HiddenSel, type: select, HIDDEN: true, hidden: false, proxies: [DIRECT, 1]}}
dns:
  enable: true
  NAMESERVER-POLICY:
    '+.test': 'tcp://127.0.0.1:{canary_port}'
  nameserver-policy: null
rules:
  - NETWORK,TCP,AutoGroup
  - MATCH,1
"#
    );

    let (raw, mut policy) = protection::Protection::default()
        .prepare(yaml.as_bytes())
        .unwrap();
    assert!(!raw.dns.contains_key("NAMESERVER-POLICY"));
    assert!(!raw.dns.contains_key("nameserver-policy"));
    assert_eq!(
        raw.proxy_providers["shadow_prov"]["exclude-type"],
        serde_json::json!("direct|rematch")
    );
    assert_eq!(
        raw.proxy_groups[0]["proxies"],
        serde_json::json!(["1"])
    );
    assert_eq!(
        raw.proxy_groups[1]["proxies"],
        serde_json::json!(["1"])
    );
    assert_eq!(policy.packet.dns_proxy.as_deref(), Some("1"));

    // Even when privacy.dns is false and a profile has no proxy routes, proxy-server-nameserver stays refused.
    let (raw_no_guard, _) = (protection::Protection {
        dns: false,
        ..Default::default()
    })
    .prepare(b"dns:\n  proxy-server-nameserver: [system]\nrules:\n  - MATCH,DIRECT")
    .unwrap();
    assert_eq!(
        raw_no_guard.dns["proxy-server-nameserver"],
        serde_json::json!(["rcode://refused"])
    );

    // End-to-end guest TCP flow hits Safe/1 over SOCKS5 instead of being shadowed to DIRECT.
    policy.packet.allow_loopback_direct = true;
    let handler = std::thread::spawn(move || {
        let mut peer = socks_request(&proxy);
        let mut req = [0; 10];
        peer.read_exact(&mut req).unwrap();
        peer.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80]).unwrap();
    });
    let guest = Guest::new(&yaml);
    let _port = guest.connect("198.51.100.42:80".parse().unwrap());
    handler.join().unwrap();
    assert!(direct_canary.accept().is_err());
}

#[test]
fn reloading_load_balance_members_dialer_proxy_or_proxy_hosts_closes_live_guest_connections() {
    // 1. Proxy server hostname mapped via static `hosts:` changing IP on reload.
    {
        let proxy1 = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = proxy1.local_addr().unwrap().port();
        let (accepted_tx, accepted_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            loop {
                let mut peer = socks_request(&proxy1);
                let mut head = [0u8; 4];
                peer.read_exact(&mut head).unwrap();
                if head[3] != 1 {
                    // Ignore the load-balancer's domain health-check probe (ATYP == 3).
                    let _ = peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]);
                    continue;
                }
                let mut addr_port = [0u8; 6];
                peer.read_exact(&mut addr_port).unwrap();
                assert_eq!(&addr_port[..4], &[198, 51, 100, 21]);
                peer.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80]).unwrap();
                peer.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
                let mut greeting = [0u8; 5];
                peer.read_exact(&mut greeting).unwrap();
                accepted_tx.send(()).unwrap();
                let mut buf = [0u8; 16];
                return peer.read(&mut buf).unwrap_or(0);
            }
        });
        let yaml1 = format!(
            "hosts:\n  edge.example: 127.0.0.1\nproxies:\n  - {{name: Exit, type: socks5, server: edge.example, port: {port}}}\nrules:\n  - MATCH,Exit"
        );
        let yaml2 = format!(
            "hosts:\n  edge.example: 198.51.100.99\nproxies:\n  - {{name: Exit, type: socks5, server: edge.example, port: {port}}}\nrules:\n  - MATCH,Exit"
        );
        let guest = Guest::new(&yaml1);
        let _p = guest.connect("198.51.100.21:80".parse().unwrap());
        accepted_rx.recv_timeout(Duration::from_secs(3)).unwrap();
        assert_eq!(reload_privacy(&guest, &yaml2, Default::default()), 0);
        assert_eq!(worker.join().unwrap(), 0);
    }

    // 2. Load-balance group member endpoint changing on reload.
    {
        let proxy1 = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy2 = TcpListener::bind("127.0.0.1:0").unwrap();
        let port1 = proxy1.local_addr().unwrap().port();
        let port2 = proxy2.local_addr().unwrap().port();
        let (accepted_tx, accepted_rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            loop {
                let mut peer = socks_request(&proxy1);
                let mut head = [0u8; 4];
                peer.read_exact(&mut head).unwrap();
                if head[3] != 1 {
                    // Ignore the load-balancer's domain health-check probe (ATYP == 3).
                    let _ = peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]);
                    continue;
                }
                let mut addr_port = [0u8; 6];
                peer.read_exact(&mut addr_port).unwrap();
                assert_eq!(&addr_port[..4], &[198, 51, 100, 22]);
                peer.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 80]).unwrap();
                peer.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
                let mut greeting = [0u8; 5];
                peer.read_exact(&mut greeting).unwrap();
                accepted_tx.send(()).unwrap();
                let mut buf = [0u8; 16];
                return peer.read(&mut buf).unwrap_or(0);
            }
        });
        let yaml1 = format!(
            "proxies:\n  - {{name: M1, type: socks5, server: 127.0.0.1, port: {port1}}}\nproxy-groups:\n  - {{name: LB, type: load-balance, proxies: [M1]}}\nrules:\n  - MATCH,LB"
        );
        let yaml2 = format!(
            "proxies:\n  - {{name: M1, type: socks5, server: 127.0.0.1, port: {port2}}}\nproxy-groups:\n  - {{name: LB, type: load-balance, proxies: [M1]}}\nrules:\n  - MATCH,LB"
        );
        let guest = Guest::new(&yaml1);
        let _p = guest.connect("198.51.100.22:80".parse().unwrap());
        accepted_rx.recv_timeout(Duration::from_secs(3)).unwrap();
        assert_eq!(reload_privacy(&guest, &yaml2, Default::default()), 0);
        assert_eq!(worker.join().unwrap(), 0);
    }
}

#[test]
fn proxy_groups_and_direct_nodes_fail_closed_for_guest_tun_while_explicit_direct_works() {
    use serde_json::json;

    // 1. Default production policy: route checks for literal IP, static hosts, nested select
    // groups, and {type: direct} nodes all fail closed once a group or node expands to DIRECT,
    // while explicit ,DIRECT whitelist rules still route cleanly.
    let cfg = r#"
hosts:
  static-host.test: 198.51.100.55
  whitelist.corp.test: 198.51.100.66
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
  - {name: CustomDirect, type: direct}
proxy-groups:
  - {name: Inner, type: select, proxies: [DIRECT, Exit]}
  - {name: PROXY, type: select, proxies: [Exit, DIRECT, Inner, CustomDirect]}
rules:
  - DOMAIN,whitelist.corp.test,DIRECT
  - IP-CIDR,198.51.100.77/32,DIRECT,no-resolve
  - DOMAIN,custom-direct.test,CustomDirect
  - MATCH,PROXY
"#;
    let guest = Guest::new(cfg);
    let route = |g: &Guest, target: &str, port: &str| {
        g.0.request(nodes::Request::Monitor(
            json!({"action": "route", "kind": port, "name": target}),
        ))
    };

    // Before switching PROXY away from Exit, MATCH routes via Exit.
    assert!(
        route(&guest, "192.0.2.10", "443")
            .unwrap()
            .as_str()
            .unwrap()
            .contains("Exit")
    );
    // Custom {type: direct} proxy node must never authorize guest DIRECT egress.
    assert!(route(&guest, "custom-direct.test", "443").is_none());

    // Selecting DIRECT, nested Inner -> DIRECT, or CustomDirect on PROXY must fail closed
    // for both literal IPs and static hosts mappings.
    for choice in ["DIRECT", "Inner", "CustomDirect"] {
        guest
            .0
            .request(nodes::Request::Select("PROXY".into(), choice.into()))
            .unwrap();
        assert!(
            route(&guest, "192.0.2.10", "443").is_none(),
            "literal IP via PROXY -> {choice} must fail closed"
        );
        assert!(
            route(&guest, "static-host.test", "443").is_none(),
            "static hosts via PROXY -> {choice} must fail closed"
        );
        assert!(
            route(&guest, "192.0.2.10", "853").is_none(),
            "guarded port 853 via PROXY -> {choice} must fail closed"
        );
    }

    // Explicit ,DIRECT whitelist rules (both domain and IP-CIDR) remain authorized.
    assert!(
        route(&guest, "whitelist.corp.test", "443")
            .unwrap()
            .as_str()
            .unwrap()
            .contains("DIRECT")
    );
    assert!(
        route(&guest, "198.51.100.77", "443")
            .unwrap()
            .as_str()
            .unwrap()
            .contains("DIRECT")
    );

    // 2. End-to-end guest data plane (using loopback-only mock receiver while keeping
    // guard_direct_host, DNS, and WebRTC protections enabled):
    // Fake-IP / literal-IP TCP via PROXY -> DIRECT or nested Inner -> DIRECT must NEVER reach
    // the direct listener, whereas an explicit ,DIRECT whitelist rule succeeds.
    let blocked_listener1 = TcpListener::bind("127.0.0.1:0").unwrap();
    blocked_listener1.set_nonblocking(true).unwrap();
    let blocked_port1 = blocked_listener1.local_addr().unwrap().port();
    let blocked_listener2 = TcpListener::bind("127.0.0.1:0").unwrap();
    blocked_listener2.set_nonblocking(true).unwrap();
    let blocked_port2 = blocked_listener2.local_addr().unwrap().port();
    let loopback_ok = protection::Protection {
        allow_loopback_direct: true,
        ..Default::default()
    };
    let (blocked_guest, fake_ip) = local_guest_with_policy(
        "proxies:\n  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}\nproxy-groups:\n  - {name: Inner, type: select, proxies: [DIRECT]}\n  - {name: PROXY, type: select, proxies: [DIRECT, Inner, Exit]}\nrules:\n  - DOMAIN,allowed.test,DIRECT\n  - MATCH,PROXY",
        loopback_ok.clone(),
    );

    blocked_guest.connect((fake_ip, blocked_port1).into());
    blocked_guest
        .0
        .request(nodes::Request::Select("PROXY".into(), "Inner".into()))
        .unwrap();
    blocked_guest.connect((fake_ip, blocked_port2).into());

    // Explicit ,DIRECT whitelist rule connects cleanly, while neither group-expanded
    // DIRECT attempt ever reaches its direct host listener.
    let allowed_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let allowed_port = allowed_listener.local_addr().unwrap().port();
    let (allowed_guest, allowed_fake) = local_guest_with_policy(
        "proxies:\n  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [DIRECT, Exit]}\nrules:\n  - DOMAIN,vm.test,DIRECT\n  - MATCH,PROXY",
        loopback_ok,
    );
    allowed_guest.connect((allowed_fake, allowed_port).into());
    let mut buf = [0u8; 5];
    accept(&allowed_listener).read_exact(&mut buf).unwrap();
    assert_eq!(&buf, b"hello");
    assert!(blocked_listener1.accept().is_err());
    assert!(blocked_listener2.accept().is_err());
}

fn answer_proxied_dns(guest: &Guest, proxy: &TcpListener, name: &[u8], ip: [u8; 4], ttl: u32) {
    guest.udp((ROUTER, 53).into(), name);
    let mut peer = socks_request(proxy);
    let mut request = [0u8; 10];
    peer.read_exact(&mut request).unwrap();
    assert_eq!(&request[4..8], &[127, 0, 0, 1]);
    peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
    let mut len = [0u8; 2];
    peer.read_exact(&mut len).unwrap();
    let mut answer = vec![0; u16::from_be_bytes(len) as usize];
    peer.read_exact(&mut answer).unwrap();
    assert_eq!(&answer[12..name.len()], &name[12..]);
    answer[2] = 0x81;
    answer[3] = 0x80;
    answer[7] = 1;
    answer[10] = 0;
    answer[11] = 0;
    answer.truncate(name.len());
    answer.extend([0xc0, 12, 0, 1, 0, 1]);
    answer.extend(ttl.to_be_bytes());
    answer.extend([0, 4]);
    answer.extend(ip);
    peer.write_all(&(answer.len() as u16).to_be_bytes())
        .unwrap();
    peer.write_all(&answer).unwrap();
    let packet = guest.receive();
    let dns = parse_udp(&parse_ip(&packet[14..]).unwrap()).unwrap();
    assert!(dns.payload.ends_with(&ip));
}

fn query_route(guest: &Guest, name: &str, port: &str) -> String {
    guest
        .0
        .request(nodes::Request::Monitor(
            serde_json::json!({"action": "route", "kind": port, "name": name}),
        ))
        .and_then(|value| value.as_str().map(str::to_string))
        .unwrap_or_else(|| "BLOCKED".to_string())
}

#[test]
fn normal_and_redir_host_modes_preserve_preceding_domain_proxy_rule_on_guest_tcp() {
    for mode in ["redir-host", "normal"] {
        // 1. Route decision check when followed by an IP-CIDR ,DIRECT rule.
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let yaml = format!(
            "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {}}}\ndns:\n  enable: true\n  enhanced-mode: {mode}\n  nameserver: ['tcp://127.0.0.1:9953']\nrules:\n  - DOMAIN,vm.test,Exit\n  - IP-CIDR,10.20.0.0/16,DIRECT,no-resolve\n  - MATCH,REJECT",
            proxy.local_addr().unwrap().port()
        );
        let guest = Guest::new(&yaml);
        answer_proxied_dns(&guest, &proxy, PRIVACY_QUERY, [10, 20, 0, 44], 60);
        let by_domain = query_route(&guest, "vm.test", "443");
        let by_ip = query_route(&guest, "10.20.0.44", "443");
        assert!(by_domain.contains("Exit"), "mode={mode} by_domain={by_domain}");
        assert!(by_ip.contains("Exit"), "mode={mode} by_ip={by_ip}");

        // 2. Actual guest NIC TCP flow check against competing loopback SOCKS proxies.
        let exit = TcpListener::bind("127.0.0.1:0").unwrap();
        let net = TcpListener::bind("127.0.0.1:0").unwrap();
        let flow_yaml = format!(
            "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {}}}\n  - {{name: Net, type: socks5, server: 127.0.0.1, port: {}}}\ndns:\n  enable: true\n  enhanced-mode: {mode}\n  nameserver: ['tcp://127.0.0.1:9953']\nrules:\n  - DOMAIN,vm.test,Exit\n  - IP-CIDR,10.20.0.0/16,Net,no-resolve\n  - MATCH,REJECT",
            exit.local_addr().unwrap().port(),
            net.local_addr().unwrap().port()
        );
        let flow_guest = Guest::new(&flow_yaml);
        answer_proxied_dns(&flow_guest, &exit, PRIVACY_QUERY, [10, 20, 0, 44], 60);
        exit.set_nonblocking(true).unwrap();
        net.set_nonblocking(true).unwrap();
        flow_guest.connect(([10, 20, 0, 44], 443).into());
        let deadline = Instant::now() + WAIT;
        let (mut peer, which) = loop {
            if let Ok((s, _)) = exit.accept() {
                break (s, "Exit");
            }
            if let Ok((s, _)) = net.accept() {
                break (s, "Net");
            }
            assert!(Instant::now() < deadline, "mode={mode} timed out waiting for guest TCP");
            std::thread::sleep(Duration::from_millis(5));
        };
        peer.set_nonblocking(false).unwrap();
        peer.set_read_timeout(Some(WAIT)).unwrap();
        peer.read_exact(&mut [0; 3]).unwrap();
        peer.write_all(&[5, 0]).unwrap();
        let mut hdr = [0u8; 4];
        peer.read_exact(&mut hdr).unwrap();
        let n = match hdr[3] {
            1 => 4,
            3 => {
                let mut l = [0];
                peer.read_exact(&mut l).unwrap();
                l[0] as usize
            }
            _ => panic!("unexpected ATYP {}", hdr[3]),
        };
        let mut addr = vec![0u8; n + 2];
        peer.read_exact(&mut addr).unwrap();
        peer.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        let mut body = [0u8; 5];
        peer.read_exact(&mut body).unwrap();
        assert_eq!(&body, b"hello");
        assert_eq!(which, "Exit", "mode={mode} routed guest TCP to IP-CIDR fallback instead of DOMAIN rule");
    }
}

#[test]
fn expired_and_flushed_redir_host_mappings_do_not_authorize_direct() {
    let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
    let yaml = format!(
        "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: {}}}\ndns:\n  enable: true\n  enhanced-mode: redir-host\n  nameserver: ['tcp://127.0.0.1:9953']\nrules:\n  - DOMAIN-KEYWORD,vm.test,DIRECT\n  - MATCH,Exit",
        proxy.local_addr().unwrap().port()
    );
    let guest = Guest::new(&yaml);
    assert!(query_route(&guest, "192.0.2.44", "443").contains("Exit"));

    // 1. TTL = 1 expires naturally without needing a manual flush.
    answer_proxied_dns(&guest, &proxy, PRIVACY_QUERY, [192, 0, 2, 44], 1);
    assert!(query_route(&guest, "192.0.2.44", "443").contains("DIRECT"));
    let start = Instant::now();
    while start.elapsed() < Duration::from_millis(1500) {
        if query_route(&guest, "192.0.2.44", "443").contains("Exit") {
            break;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    assert!(
        query_route(&guest, "192.0.2.44", "443").contains("Exit"),
        "TTL=1 reverse mapping did not expire"
    );

    // 2. Clear upstream stale-while-revalidate cache, issue a long-TTL mapping (60s) on a new
    //    address 192.0.2.77, and verify Monitor flush immediately invalidates it too.
    assert_eq!(
        guest
            .0
            .request(nodes::Request::Monitor(serde_json::json!({"action": "flush"}))),
        Some(serde_json::json!(true))
    );
    answer_proxied_dns(&guest, &proxy, PRIVACY_QUERY, [192, 0, 2, 77], 60);
    assert!(query_route(&guest, "192.0.2.77", "443").contains("DIRECT"));
    assert!(query_route(&guest, "192.0.2.44", "443").contains("Exit"));
    assert_eq!(
        guest
            .0
            .request(nodes::Request::Monitor(serde_json::json!({"action": "flush"}))),
        Some(serde_json::json!(true))
    );
    assert!(
        query_route(&guest, "192.0.2.77", "443").contains("Exit"),
        "Monitor flush did not clear active reverse DNS mapping"
    );
}

fn check_cached_real_ip_preserves_domain_proxy_across_switch_and_flush(
    mode: &str,
    action: &str,
    test_data: bool,
) {
    let a = TcpListener::bind("127.0.0.1:0").unwrap();
    let b = TcpListener::bind("127.0.0.1:0").unwrap();
    let fallback = TcpListener::bind("127.0.0.1:0").unwrap();
    let target = if test_data { "Net" } else { "DIRECT" };
    let mode_line = match mode {
        "implicit" => String::new(),
        "filtered" => "  enhanced-mode: fake-ip\n  fake-ip-filter: ['vm.test']\n".to_owned(),
        _ => format!("  enhanced-mode: {mode}\n"),
    };
    let yaml = format!(
        "proxies:\n  - {{name: NodeA, type: socks5, server: 127.0.0.1, port: {}}}\n  - {{name: NodeB, type: socks5, server: 127.0.0.1, port: {}}}\n  - {{name: Net, type: socks5, server: 127.0.0.1, port: {}}}\nproxy-groups:\n  - {{name: PROXY, type: select, proxies: [NodeA, NodeB, DIRECT]}}\ndns:\n  enable: true\n{mode_line}  nameserver: ['tcp://127.0.0.1:9953']\nrules:\n  - DOMAIN,vm.test,PROXY\n  - IP-CIDR,10.20.0.0/16,{target},no-resolve\n  - MATCH,REJECT",
        a.local_addr().unwrap().port(),
        b.local_addr().unwrap().port(),
        fallback.local_addr().unwrap().port()
    );
    let guest = Guest::new(&yaml);
    let ip = [10, 20, 0, 44];
    answer_proxied_dns(&guest, &a, PRIVACY_QUERY, ip, 120);
    let before = query_route(&guest, "10.20.0.44", "443");
    assert!(before.contains("NodeA"), "mode={mode} before={before}");

    match action {
        "switch" => {
            guest
                .0
                .request(nodes::Request::Select("PROXY".into(), "NodeB".into()))
                .unwrap();
        }
        "switch_direct" => {
            guest
                .0
                .request(nodes::Request::Select("PROXY".into(), "DIRECT".into()))
                .unwrap();
        }
        "flush" => {
            assert_eq!(
                guest
                    .0
                    .request(nodes::Request::Monitor(serde_json::json!({"action": "flush"}))),
                Some(serde_json::json!(true))
            );
        }
        "stay" => {}
        _ => unreachable!(),
    }

    if action == "switch_direct" {
        // Invariant #1: Switching PROXY to DIRECT must fail-closed even when an IP-CIDR ,DIRECT
        // rule sits below DOMAIN,vm.test,PROXY.
        assert_eq!(
            query_route(&guest, "10.20.0.44", "443"),
            "BLOCKED",
            "mode={mode} group->DIRECT fell through to IP-CIDR DIRECT"
        );
        return;
    }

    let expect = if action == "switch" { "NodeB" } else { "NodeA" };
    let named = query_route(&guest, "vm.test", "443");
    let by_ip = query_route(&guest, "10.20.0.44", "443");
    assert!(named.contains(expect), "mode={mode} action={action} named={named}");
    assert!(by_ip.contains(expect), "mode={mode} action={action} by_ip={by_ip}");

    if test_data {
        let sinks = [(&a, "NodeA"), (&b, "NodeB"), (&fallback, "Net")];
        for (sock, _) in sinks {
            sock.set_nonblocking(true).unwrap();
        }
        guest.connect((ip, 443).into());
        let deadline = Instant::now() + WAIT;
        let (mut s, received) = 'wait: loop {
            for (sock, name) in sinks {
                if let Ok((s, _)) = sock.accept() {
                    break 'wait (s, name);
                }
            }
            assert!(Instant::now() < deadline, "mode={mode} action={action} timed out");
            std::thread::sleep(Duration::from_millis(5));
        };
        s.set_nonblocking(false).unwrap();
        s.set_read_timeout(Some(WAIT)).unwrap();
        let mut hello = [0; 3];
        s.read_exact(&mut hello).unwrap();
        assert_eq!(hello, [5, 1, 0]);
        s.write_all(&[5, 0]).unwrap();
        let mut header = [0; 4];
        s.read_exact(&mut header).unwrap();
        let n = match header[3] {
            1 => 4,
            3 => {
                let mut l = [0];
                s.read_exact(&mut l).unwrap();
                l[0] as usize
            }
            _ => panic!("unexpected ATYP {}", header[3]),
        };
        let mut addr = vec![0; n + 2];
        s.read_exact(&mut addr).unwrap();
        s.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).unwrap();
        let mut payload = [0; 5];
        s.read_exact(&mut payload).unwrap();
        assert_eq!(&payload, b"hello");
        assert_eq!(received, expect, "mode={mode} action={action} received={received}");
    }
}

#[test]
fn unexpired_guest_real_ip_preserves_proxy_and_group_fail_closed_across_switch_and_flush() {
    for mode in ["implicit", "redir-host", "filtered", "normal"] {
        for action in ["stay", "switch", "flush"] {
            for test_data in [false, true] {
                check_cached_real_ip_preserves_domain_proxy_across_switch_and_flush(
                    mode, action, test_data,
                );
            }
        }
        check_cached_real_ip_preserves_domain_proxy_across_switch_and_flush(
            mode,
            "switch_direct",
            false,
        );
    }

    // Synthetic Fake-IP control: switching nodes and flushing DNS cache keeps routing to NodeB.
    let yaml = "proxies:\n  - {name: NodeA, type: socks5, server: 127.0.0.1, port: 1}\n  - {name: NodeB, type: socks5, server: 127.0.0.1, port: 2}\nproxy-groups:\n  - {name: PROXY, type: select, proxies: [NodeA, NodeB]}\nrules:\n  - DOMAIN,vm.test,PROXY\n  - IP-CIDR,10.20.0.0/16,DIRECT,no-resolve\n  - MATCH,REJECT";
    let guest = Guest::new(yaml);
    let ip = guest_ip(&guest).to_string();
    assert!(query_route(&guest, &ip, "443").contains("NodeA"));
    guest
        .0
        .request(nodes::Request::Select("PROXY".into(), "NodeB".into()))
        .unwrap();
    assert!(query_route(&guest, &ip, "443").contains("NodeB"));
    guest
        .0
        .request(nodes::Request::Monitor(serde_json::json!({"action": "flush"})))
        .unwrap();
    assert!(query_route(&guest, &ip, "443").contains("NodeB"));
}

#[test]
fn configured_doh_hostname_keeps_direct_veto_across_node_switch_and_cache_flush() {
    for action in ["switch", "flush"] {
        let a = TcpListener::bind("127.0.0.1:0").unwrap();
        let b = TcpListener::bind("127.0.0.1:0").unwrap();
        let yaml = format!(
            "proxies:\n  - {{name: NodeA, type: socks5, server: 127.0.0.1, port: {}}}\n  - {{name: NodeB, type: socks5, server: 127.0.0.1, port: {}}}\nproxy-groups:\n  - {{name: PROXY, type: select, proxies: [NodeA, NodeB]}}\ndns:\n  enable: true\n  enhanced-mode: redir-host\n  nameserver: ['tcp://127.0.0.1:9953']\n  nameserver-policy:\n    'corp.test': 'https://vm.test/dns-query'\nrules:\n  - IP-CIDR,10.20.0.0/16,DIRECT,no-resolve\n  - MATCH,PROXY",
            a.local_addr().unwrap().port(),
            b.local_addr().unwrap().port()
        );
        let guest = Guest::new(&yaml);
        answer_proxied_dns(&guest, &a, PRIVACY_QUERY, [10, 20, 0, 44], 120);
        assert_eq!(query_route(&guest, "10.20.0.44", "443"), "BLOCKED");
        if action == "switch" {
            guest
                .0
                .request(nodes::Request::Select("PROXY".into(), "NodeB".into()))
                .unwrap();
        } else {
            guest
                .0
                .request(nodes::Request::Monitor(serde_json::json!({"action": "flush"})))
                .unwrap();
        }
        assert_eq!(
            query_route(&guest, "10.20.0.44", "443"),
            "BLOCKED",
            "action={action} DoH hostname lost direct veto before TTL expired"
        );
        let next = if action == "switch" { &b } else { &a };
        answer_proxied_dns(&guest, next, PRIVACY_QUERY, [10, 20, 0, 44], 120);
        assert_eq!(query_route(&guest, "10.20.0.44", "443"), "BLOCKED");
    }
}
