// SPDX-License-Identifier: GPL-3.0-or-later
use super::{ETHERNET, Ethernet};
use concord_netstack::wire::{emit_ip, finish, pseudo_header, sum_bytes};
use std::net::Ipv6Addr;
use std::time::Duration;

pub(crate) const PREFIX: Ipv6Addr = Ipv6Addr::new(0xfd75, 0x746d, 0x127, 1, 0, 0, 0, 0);
pub(crate) const GATEWAY: Ipv6Addr = Ipv6Addr::new(0xfd75, 0x746d, 0x127, 1, 0, 0, 0, 1);
const ROUTER: Ipv6Addr = Ipv6Addr::new(0xfe80, 0, 0, 0, 0, 0, 0, 1);
const ALL: Ipv6Addr = Ipv6Addr::new(0xff02, 0, 0, 0, 0, 0, 0, 1);

impl Ethernet {
    pub(super) fn input_v6<'a>(&self, frame: &[u8], ip: &'a [u8]) -> Option<&'a [u8]> {
        if !*self.ipv6.borrow() || ip.len() < 40 || ip[0] >> 4 != 6 {
            return None;
        }
        let ip = ip.get(..40 + usize::from(u16::from_be_bytes([ip[4], ip[5]])))?;
        let source = Ipv6Addr::from(<[u8; 16]>::try_from(&ip[8..24]).ok()?);
        let dest = Ipv6Addr::from(<[u8; 16]>::try_from(&ip[24..40]).ok()?);
        let local =
            source.octets()[..8] == PREFIX.octets()[..8] && source != GATEWAY && source != PREFIX;
        if ip[6] == 58
            && ip[7] == 255
            && (local || source.is_unicast_link_local() || source.is_unspecified())
        {
            let msg = ip.get(40..)?;
            let pseudo = pseudo_header(source.into(), dest.into(), 58, msg.len());
            if msg.len() < 8 || msg[1] != 0 || finish(sum_bytes(pseudo, msg)) != 0 {
                return None;
            }
            if msg[0] == 133 {
                self.router_advertisement(true);
                return None;
            }
            if msg[0] == 135 {
                let target = Ipv6Addr::from(<[u8; 16]>::try_from(msg.get(8..24)?).ok()?);
                if target == ROUTER || target == GATEWAY {
                    let mut reply = [0; 32];
                    reply[0] = 136;
                    reply[4] = if source.is_unspecified() { 0xa0 } else { 0xe0 };
                    reply[8..24].copy_from_slice(&target.octets());
                    reply[24..26].copy_from_slice(&[2, 1]);
                    reply[26..].copy_from_slice(&self.router);
                    self.send_nd(
                        target,
                        if source.is_unspecified() { ALL } else { source },
                        &mut reply,
                    );
                }
                return None;
            }
        }
        if !local
            || frame[..6] != self.router
            || dest.is_unicast_link_local()
            || dest.is_multicast()
        {
            return None;
        }
        if ip[6] == 58 {
            self.echo(ip);
        }
        if !matches!(ip[6], 6 | 17) && !(ip[6] == 44 && matches!(ip.get(40), Some(6 | 17))) {
            return None;
        }
        Some(ip)
    }

    pub(crate) async fn advertise(mut self) {
        loop {
            tokio::select! {
                result = self.ipv6.changed() => {
                    if result.is_err() {return}
                    self.router_advertisement(*self.ipv6.borrow());
                },
                _ = tokio::time::sleep(Duration::from_secs(120)) => {
                    if *self.ipv6.borrow() {self.router_advertisement(true);}
                }
            }
        }
    }

    pub(crate) fn router_advertisement(&self, enabled: bool) {
        let mut msg = [0; 80];
        msg[0] = 134;
        msg[4] = 64;
        let lifetime: u16 = if enabled { 900 } else { 0 };
        let seconds = u32::from(lifetime).to_be_bytes();
        msg[6..8].copy_from_slice(&lifetime.to_be_bytes());
        msg[16..18].copy_from_slice(&[1, 1]);
        msg[18..24].copy_from_slice(&self.router);
        msg[24..28].copy_from_slice(&[3, 4, 64, 0xc0]);
        msg[28..32].copy_from_slice(&seconds);
        msg[32..36].copy_from_slice(&seconds);
        msg[40..56].copy_from_slice(&PREFIX.octets());
        msg[56..58].copy_from_slice(&[25, 3]);
        msg[60..64].copy_from_slice(&seconds);
        msg[64..80].copy_from_slice(&GATEWAY.octets());
        self.send_nd(ROUTER, ALL, &mut msg);
    }

    fn send_nd(&self, src: Ipv6Addr, dst: Ipv6Addr, msg: &mut [u8]) {
        let mut frame = [0; ETHERNET + 40 + 80];
        let mac = if dst == ALL {
            [0x33, 0x33, 0, 0, 0, 1]
        } else {
            self.client
        };
        self.header(&mut frame, mac, 0x86dd);
        let ip = &mut frame[ETHERNET..];
        if emit_ip(ip, src.into(), dst.into(), 58, msg.len()).is_none() {
            return;
        }
        ip[7] = 255;
        let checksum = finish(sum_bytes(
            pseudo_header(src.into(), dst.into(), 58, msg.len()),
            msg,
        ));
        msg[2..4].copy_from_slice(&checksum.to_be_bytes());
        ip[40..40 + msg.len()].copy_from_slice(msg);
        let _ = self.socket.try_send(&frame[..ETHERNET + 40 + msg.len()]);
    }
}
