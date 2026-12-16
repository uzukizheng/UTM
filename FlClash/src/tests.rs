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
        let (handle, guest) = start(yaml.as_bytes().to_vec(), MAC).unwrap();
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
        let reply = self.receive();
        let ip = parse_ip(&reply[14..]).unwrap();
        let tcp = parse_tcp(ip.l4).unwrap();
        assert!(tcp.has(FLAG_SYN) && tcp.has(FLAG_ACK));
        assert_eq!(tcp.ack, 101);
        self.tcp(dst, 101, tcp.seq.wrapping_add(1), FLAG_ACK, b"hello");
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
            start(bytes.as_bytes().to_vec(), MAC).err(),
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
    let (session, guest) = start(yaml.into_bytes(), MAC).unwrap();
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
