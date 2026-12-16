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
        let (handle, guest) = start(yaml.as_bytes().to_vec(), MAC, Default::default()).unwrap();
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

    fn udp(&self, destination: SocketAddr, bytes: &[u8]) {
        let mut packet = [0; 1500];
        let n = build_udp(
            &mut packet,
            (CLIENT, 40101).into(),
            destination,
            bytes,
            L4Checksum::Full,
        )
        .unwrap();
        self.send(GATEWAY, 0x800, &packet[..n]);
    }

    fn tcp(&self, dst: SocketAddr, seq: u32, ack: u32, flags: u8, bytes: &[u8]) {
        let mut packet = [0; 1500];
        let header = TcpHeader {
            src: (CLIENT, 40102).into(),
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
        self.send(GATEWAY, 0x800, &packet[..n]);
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
    let mut arp = [0; 28];
    arp[..8].copy_from_slice(&[0, 1, 8, 0, 6, 4, 0, 1]);
    arp[8..14].copy_from_slice(&MAC);
    arp[14..18].copy_from_slice(&CLIENT);
    arp[24..28].copy_from_slice(&ROUTER);
    guest.send([255; 6], 0x806, &arp);
    let answer = guest.receive();
    assert_eq!(&answer[20..22], &[0, 2]);
    assert_eq!(answer[28..32], ROUTER);
    assert_eq!(answer[38..42], CLIENT);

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
        let payload = &answer[42..];
        assert_eq!(payload[4..8], [1, 2, 3, 4]);
        assert_eq!(payload[242], response);
        assert_eq!(payload[16..20], CLIENT);
        assert_eq!(payload[257..261], ROUTER);
        assert_eq!(payload[263..267], ROUTER);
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
    let guest = Guest::new(&format!(
        "hosts:\n  vm.test: 127.0.0.1\ndns:\n  enable: true\n  use-hosts: false\n  enhanced-mode: fake-ip\n  nameserver: [127.0.0.1:1]\n{rules}"
    ));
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
    let (guest, ip) = local_guest(&format!("rules:\n  - DST-PORT,{},DIRECT", dst.port()));
    let (reject, reject_ip) = local_guest("rules:\n  - DST-PORT,1,DIRECT");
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
        a.0.request(nodes::Request::Select("PROXY".into(), node.into(), true))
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
    let _first = send(8001, &a);
    guest
        .0
        .request(nodes::Request::Select(
            "PROXY".into(),
            "Jakarta".into(),
            false,
        ))
        .unwrap();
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
            .request(nodes::Request::Select(group.into(), node.into(), false))
    };
    assert_eq!(select("PROXY", "Jakarta").unwrap()[0]["fixed"], "Jakarta");
    assert!(select("PROXY", "").unwrap()[0]["fixed"].is_null());
    assert!(select("Video", "REJECT").is_none());
}

#[test]
fn reconnect_only_closes_existing_connections_of_the_switched_group() {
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
    guest
        .0
        .request(nodes::Request::Select(
            "PROXY".into(),
            "Jakarta".into(),
            true,
        ))
        .unwrap();
    let mut byte = [0];
    assert_eq!(affected.read(&mut byte).unwrap(), 0);
    unrelated
        .set_read_timeout(Some(Duration::from_millis(250)))
        .unwrap();
    assert!(matches!(
        unrelated.read(&mut byte).unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
    ));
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
        .request(Select("PROXY".into(), "Jakarta".into(), false))
        .unwrap();
    for invalid in [
        "rules: [",
        "mode: direct\nrules:\n  - MATCH,DIRECT",
        "rules:\n  - MATCH,Removed",
        &GROUPS.replace("Tokyo, Jakarta, DIRECT", "DIRECT"),
    ] {
        let result = guest
            .0
            .request(Reload(invalid.as_bytes().to_vec(), selected.clone()))
            .unwrap();
        assert!(result.as_i64().unwrap() < 0);
        assert_eq!(guest.0.request(List).unwrap()[0]["current"], "Jakarta");
    }
    let valid = GROUPS.replace("Tokyo, Jakarta, DIRECT", "DIRECT, Jakarta, Tokyo");
    assert_eq!(
        guest
            .0
            .request(Reload(valid.as_bytes().to_vec(), selected))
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
    let updated = yaml.replace("MATCH,PROXY", "MATCH,Jakarta");
    assert_eq!(
        first
            .0
            .request(Reload(updated.into_bytes(), nodes::Picks::new()))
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
