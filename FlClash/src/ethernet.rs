// SPDX-License-Identifier: GPL-3.0-or-later
//! One point-to-point Ethernet segment with private DHCP and IPv6 neighbor discovery.
mod echo;
mod ipv6;
use concord_netstack::wire::{L4Checksum, build_udp};
use concord_tun::Device;
use concord_tunnel::Tunnel;
use std::io;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use tokio::io::ReadBuf;
use tokio::net::UnixDatagram;
use tokio::sync::{Semaphore, watch};

/// Each VM has a separate /30. The network address comes from the host
/// at boot and stays with the link through every policy and worker change.
#[derive(Clone, Copy, Debug)]
pub(super) struct Subnet {
    pub router: [u8; 4],
    pub client: [u8; 4],
}

impl Subnet {
    pub fn new(network: u32) -> Option<Self> {
        if network & 3 != 0 || !std::net::Ipv4Addr::from(network).is_private() {
            return None;
        }
        Some(Self {
            router: (network + 1).to_be_bytes(),
            client: (network + 2).to_be_bytes(),
        })
    }
}

#[cfg(test)]
pub(super) const ROUTER: [u8; 4] = [192, 168, 127, 1];
#[cfg(test)]
pub(super) const CLIENT: [u8; 4] = [192, 168, 127, 2];
const ETHERNET: usize = 14;
const MTU: usize = 1500;
const BROADCAST: [u8; 6] = [255; 6];

#[derive(Clone)]
pub(super) struct Ethernet {
    socket: Arc<UnixDatagram>,
    tunnel: Tunnel,
    ipv6: watch::Receiver<bool>,
    probes: Arc<Semaphore>,
    subnet: Subnet,
    client: [u8; 6],
    router: [u8; 6],
}

impl Ethernet {
    pub fn new(
        socket: std::os::unix::net::UnixDatagram,
        client: [u8; 6],
        subnet: Subnet,
        tunnel: Tunnel,
        ipv6: watch::Receiver<bool>,
    ) -> io::Result<Self> {
        socket.set_nonblocking(true)?;
        let mut router = client;
        router[0] |= 2;
        router[5] ^= 1;
        Ok(Self {
            socket: Arc::new(UnixDatagram::from_std(socket)?),
            tunnel,
            ipv6,
            probes: Arc::new(Semaphore::new(16)),
            subnet,
            client,
            router,
        })
    }

    fn header(&self, frame: &mut [u8], dest: [u8; 6], protocol: u16) {
        frame[..6].copy_from_slice(&dest);
        frame[6..12].copy_from_slice(&self.router);
        frame[12..14].copy_from_slice(&protocol.to_be_bytes());
    }

    fn arp(&self, request: &[u8]) {
        if request.len() < 28
            || request[..8] != [0, 1, 8, 0, 6, 4, 0, 1]
            || request[24..28] != self.subnet.router
        {
            return;
        }
        let mut frame = [0; 60];
        self.header(&mut frame, self.client, 0x0806);
        let reply = &mut frame[ETHERNET..];
        reply[..7].copy_from_slice(&request[..7]);
        reply[7] = 2;
        reply[8..14].copy_from_slice(&self.router);
        reply[14..18].copy_from_slice(&self.subnet.router);
        reply[18..24].copy_from_slice(&self.client);
        reply[24..28].copy_from_slice(&request[14..18]);
        let _ = self.socket.try_send(&frame);
    }

    // DHCP starts at 0.0.0.0, which the IP stack deliberately rejects.
    fn dhcp(&self, udp: &[u8]) -> Option<()> {
        let size = u16::from_be_bytes(udp.get(4..6)?.try_into().ok()?) as usize;
        let request = udp.get(8..size)?;
        if request.get(..3)? != [1, 1, 6]
            || request.get(28..34)? != self.client
            || request.get(236..240)? != [99, 130, 83, 99]
        {
            return None;
        }
        let mut options = request.get(240..)?;
        let mut message = None;
        let mut requested = None;
        while let Some((&key, rest)) = options.split_first() {
            match key {
                0 => {
                    options = rest;
                    continue;
                }
                255 => break,
                _ => {}
            }
            let (&len, rest) = rest.split_first()?;
            let value = rest.get(..usize::from(len))?;
            options = &rest[value.len()..];
            match key {
                53 if len == 1 => message = Some(value[0]),
                50 if len == 4 => requested = Some(value),
                54 if value != self.subnet.router => return None,
                _ => {}
            }
        }
        let kind = match message? {
            1 => 2,
            3 if requested.is_some_and(|ip| ip != self.subnet.client) => 6,
            3 => 5,
            _ => return None,
        };
        let mut reply = [0; 300];
        reply[..12].copy_from_slice(&request[..12]);
        reply[0] = 2;
        reply[28..34].copy_from_slice(&self.client);
        reply[236..245].copy_from_slice(&[99, 130, 83, 99, 53, 1, kind, 54, 4]);
        reply[245..249].copy_from_slice(&self.subnet.router);
        if kind == 6 {
            reply[249] = 255;
        } else {
            reply[16..20].copy_from_slice(&self.subnet.client);
            reply[249..257].copy_from_slice(&[1, 4, 255, 255, 255, 252, 3, 4]);
            reply[257..261].copy_from_slice(&self.subnet.router);
            reply[261..263].copy_from_slice(&[6, 4]);
            reply[263..267].copy_from_slice(&self.subnet.router);
            reply[267..274].copy_from_slice(&[51, 4, 0, 0, 14, 16, 255]);
        }
        let mut frame = [0; ETHERNET + 28 + 300];
        self.header(&mut frame, BROADCAST, 0x0800);
        build_udp(
            &mut frame[ETHERNET..],
            (self.subnet.router, 67).into(),
            ([255; 4], 68).into(),
            &reply,
            L4Checksum::Full,
        )
        .ok()?;
        let _ = self.socket.try_send(&frame);
        Some(())
    }

    fn input<'a>(&self, frame: &'a [u8]) -> Option<&'a [u8]> {
        if frame.len() < ETHERNET
            || frame.len() > MTU + ETHERNET
            || frame.get(6..12)? != self.client
        {
            return None;
        }
        let ip = frame.get(ETHERNET..)?;
        if frame[12..14] == [0x86, 0xdd] {
            return self.input_v6(frame, ip);
        }
        if frame[..6] != self.router && frame[..6] != BROADCAST {
            return None;
        }
        if frame[12..14] == [8, 6] {
            self.arp(ip);
            return None;
        }
        if frame[12..14] != [8, 0] || ip.len() < 20 || ip[0] >> 4 != 4 {
            return None;
        }
        let header = usize::from(ip[0] & 15) * 4;
        let size = usize::from(u16::from_be_bytes([ip[2], ip[3]]));
        if header < 20 || size < header {
            return None;
        }
        let ip = ip.get(..size)?;
        if ip[9] == 17
            && ip[6] & 0x3f == 0
            && ip[7] == 0
            && ip.get(header..header + 4)? == [0, 68, 0, 67]
        {
            self.dhcp(&ip[header..]);
            return None;
        }
        if frame[..6] != self.router || ip[12..16] != self.subnet.client {
            return None;
        }
        if ip[9] == 1 {
            self.echo(ip);
        }
        if !matches!(ip[9], 6 | 17) {
            return None;
        }
        Some(ip)
    }
}

impl Device for Ethernet {
    fn poll_recv(&self, cx: &mut Context<'_>, buf: &mut [u8]) -> Poll<io::Result<usize>> {
        let mut frame = [0; MTU + ETHERNET + 1];
        loop {
            let mut read = ReadBuf::new(&mut frame);
            ready!(self.socket.poll_recv(cx, &mut read))?;
            if let Some(ip) = self.input(read.filled())
                && ip.len() <= buf.len()
            {
                buf[..ip.len()].copy_from_slice(ip);
                return Poll::Ready(Ok(ip.len()));
            }
        }
    }

    fn poll_send(&self, cx: &mut Context<'_>, packet: &[u8]) -> Poll<io::Result<usize>> {
        if packet.len() > MTU {
            return Poll::Ready(Err(io::ErrorKind::InvalidData.into()));
        }
        let mut frame = [0; MTU + ETHERNET];
        let v6 = packet.first().is_some_and(|v| v >> 4 == 6);
        if v6 && !*self.ipv6.borrow() {
            return Poll::Ready(Ok(packet.len()));
        }
        self.header(&mut frame, self.client, if v6 { 0x86dd } else { 0x0800 });
        let end = ETHERNET + packet.len();
        frame[ETHERNET..end].copy_from_slice(packet);
        ready!(self.socket.poll_send(cx, &frame[..end]))?;
        Poll::Ready(Ok(packet.len()))
    }
}
