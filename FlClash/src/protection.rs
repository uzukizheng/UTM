// SPDX-License-Identifier: GPL-3.0-or-later
//! Host preferences are passed separately from untrusted YAML and scripts.
use crate::{INVALID_PROFILE, host_dns::Domains};
use concord_config::{
    RawConfig,
    dns::{UpstreamScheme, parse_upstream},
};
use concord_tunnel::PacketPolicy;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;

const REFUSE: &str = "rcode://refused";
const SECURE_DEFAULT: &str = "https://1.1.1.1/dns-query#RULES";

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Protection {
    pub dns: bool,
    pub webrtc: bool,
    pub proxy: String,
    pub source: crate::sources::Source,
    pub domains: Domains,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Policy {
    pub packet: PacketPolicy,
    pub domains: Domains,
}

impl Policy {
    pub fn stage(&self, tunnel: &concord_tunnel::Tunnel) {
        let resolver = (!self.domains.is_empty()).then(|| {
            Arc::new(crate::host_dns::Resolver::new(self.domains.clone()))
                as Arc<dyn concord_tunnel::HostDns>
        });
        tunnel.stage_packet_policy(self.packet.clone(), resolver);
    }

    pub fn requires_restart(&self, previous: &Self) -> bool {
        self.packet.local_only != previous.packet.local_only
            || self.packet.guard_webrtc != previous.packet.guard_webrtc
            || self.packet.dns_proxy.is_some() != previous.packet.dns_proxy.is_some()
            || self.packet.https_resolvers != previous.packet.https_resolvers
            || !self.domains.same_exceptions(&previous.domains)
    }
}

impl Default for Protection {
    fn default() -> Self {
        Self {
            dns: true,
            webrtc: true,
            proxy: String::new(),
            source: Default::default(),
            domains: Domains::default(),
        }
    }
}

pub unsafe fn from_c_string(pointer: *const std::ffi::c_char) -> Result<Protection, i32> {
    if pointer.is_null() {
        return Ok(Protection::default());
    }
    // SAFETY: the host keeps the JSON string alive for this call.
    Protection::parse(unsafe { std::ffi::CStr::from_ptr(pointer) }.to_bytes())
}

impl Protection {
    pub fn prepare(&self, bytes: &[u8]) -> Result<(RawConfig, Policy), i32> {
        let (mut raw, has_dns) = crate::read_profile(bytes)?;
        self.source.validate(&raw)?;
        if !self.source.allow_remote {
            raw.general.insert("geo-auto-update".into(), false.into());
        }
        let mut policy = self.policy(&raw)?;
        let mut domains = self.domains.clone();
        if self.dns {
            policy.dns_routes = Arc::new(domains.compile(&raw, self.source.trusted_rules));
            // A proxy that accepts hostnames can resolve its own TCP targets.
            // Preserve an explicit DNS section, including real-IP mode.
            if !has_dns && policy.dns_proxy.as_deref() != Some("REJECT") {
                raw.dns.insert("enhanced-mode".into(), "fake-ip".into());
            }
        }
        enforce(&mut raw, &policy)?;
        Ok((
            raw,
            Policy {
                packet: policy,
                domains,
            },
        ))
    }
    pub fn parse(bytes: &[u8]) -> Result<Self, i32> {
        let settings: Value = serde_json::from_slice(bytes).map_err(|_| INVALID_PROFILE)?;
        Ok(Self {
            // Source trust comes only from the host call, never a document.
            source: Default::default(),
            domains: match settings.get("hostDomains") {
                Some(value) => Domains::parse(value.as_str().ok_or(INVALID_PROFILE)?)?,
                None => Domains::default(),
            },
            dns: settings["dns"].as_bool().ok_or(INVALID_PROFILE)?,
            webrtc: settings["webRTC"].as_bool().ok_or(INVALID_PROFILE)?,
            proxy: settings["proxy"]
                .as_str()
                .ok_or(INVALID_PROFILE)?
                .to_owned(),
        })
    }

    pub fn policy(&self, raw: &RawConfig) -> Result<PacketPolicy, i32> {
        let proxy = if self.dns {
            let declared = |name: &str| {
                !matches!(
                    name,
                    "" | "DIRECT"
                        | "REJECT"
                        | "REJECT-DROP"
                        | "PASS"
                        | "COMPATIBLE"
                        | "GLOBAL"
                        | "DNS"
                ) && raw
                    .proxy_groups
                    .iter()
                    .chain(&raw.proxies)
                    .any(|item| item.get("name").and_then(Value::as_str) == Some(name))
            };
            let target = if !self.proxy.is_empty() {
                if !declared(&self.proxy) {
                    return Err(INVALID_PROFILE);
                }
                self.proxy.as_str()
            } else {
                raw.rules
                    .iter()
                    .filter_map(|line| {
                        let mut fields = line.split(',').map(str::trim);
                        if !fields.next()?.eq_ignore_ascii_case("MATCH") {
                            return None;
                        }
                        fields.next().filter(|name| declared(name))
                    })
                    .next()
                    .or_else(|| declared("PROXY").then_some("PROXY"))
                    .or_else(|| {
                        raw.proxy_groups
                            .iter()
                            .chain(&raw.proxies)
                            .filter_map(|item| item.get("name")?.as_str())
                            .find(|name| declared(name))
                    })
                    .unwrap_or("REJECT")
            };
            Some(Arc::from(target))
        } else {
            None
        };
        Ok(PacketPolicy {
            local_only: !self.source.allow_remote,
            https_resolvers: Arc::new(if self.dns {
                https_resolvers(raw)
            } else {
                HashSet::new()
            }),
            dns_proxy: proxy,
            dns_routes: Default::default(),
            guard_webrtc: self.webrtc,
        })
    }
}

// Dedicated resolver hosts can be recognized without reading TLS payloads.
// HTTPS to arbitrary sites can carry application-specific DNS and is opaque.
fn https_resolvers(raw: &RawConfig) -> HashSet<String> {
    let mut hosts: HashSet<String> = [
        "cloudflare-dns.com",
        "mozilla.cloudflare-dns.com",
        "one.one.one.one",
        "1.1.1.1",
        "1.0.0.1",
        "2606:4700:4700::1111",
        "2606:4700:4700::1001",
        "dns.google",
        "8.8.8.8",
        "8.8.4.4",
        "2001:4860:4860::8888",
        "2001:4860:4860::8844",
        "dns.quad9.net",
        "9.9.9.9",
        "149.112.112.112",
        "2620:fe::fe",
        "2620:fe::9",
        "dns.alidns.com",
        "doh.pub",
        "dns.adguard-dns.com",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    fn add(hosts: &mut HashSet<String>, value: &Value) {
        match value {
            Value::String(s) => {
                if let Ok(up) = parse_upstream(s)
                    && up.scheme == UpstreamScheme::Https
                    && up.port == 443
                {
                    let name = up.host.trim_end_matches('.').to_ascii_lowercase();
                    hosts.insert(
                        name.parse::<std::net::IpAddr>()
                            .map_or(name, |ip| ip.to_string()),
                    );
                }
            }
            Value::Array(entries) => {
                for e in entries {
                    add(hosts, e)
                }
            }
            Value::Object(entries) => {
                for e in entries.values() {
                    add(hosts, e)
                }
            }
            _ => {}
        }
    }
    for key in [
        "nameserver",
        "default-nameserver",
        "nameserver-policy",
        "proxy-server-nameserver",
        "proxy-server-nameserver-policy",
        "direct-nameserver",
        "fallback",
    ] {
        if let Some(value) = raw.dns.get(key) {
            add(&mut hosts, value);
        }
    }
    hosts
}

// Every network resolver goes through Concord's tunnel dialer. A protected tunnel
// pins that dialer to its own proxy before evaluating the actual outbound. Never
// interpret a missing proxy as the name of a host network interface.
fn protected_server(value: &Value) -> Result<Value, i32> {
    let text = value.as_str().ok_or(INVALID_PROFILE)?.trim();
    let base = text.split('#').next().unwrap_or_default();
    let server = parse_upstream(base).map_err(|_| INVALID_PROFILE)?;
    match server.scheme {
        UpstreamScheme::System | UpstreamScheme::Dhcp(_) => Ok(json!(REFUSE)),
        UpstreamScheme::Rcode(_) => Ok(json!(base)),
        _ => {
            let address = if base.contains("://") {
                base.to_owned()
            } else if base.parse::<std::net::Ipv6Addr>().is_ok() {
                format!("udp://[{base}]")
            } else {
                format!("udp://{base}")
            };
            Ok(json!(format!("{address}#RULES")))
        }
    }
}

fn protected_list(value: &Value) -> Result<Value, i32> {
    match value {
        Value::Array(list) => Ok(Value::Array(
            list.iter()
                .map(protected_server)
                .collect::<Result<_, _>>()?,
        )),
        Value::String(_) => Ok(json!([protected_server(value)?])),
        _ => Err(INVALID_PROFILE),
    }
}

pub fn enforce(raw: &mut RawConfig, policy: &PacketPolicy) -> Result<(), i32> {
    let Some(proxy) = &policy.dns_proxy else {
        return Ok(());
    };
    let dns = &mut raw.dns;
    let defaults = RawConfig::default();
    let blocked = &**proxy == "REJECT";
    let main = if blocked {
        json!([REFUSE])
    } else if dns["enable"] != true || dns["nameserver"] == defaults.dns["nameserver"] {
        json!([SECURE_DEFAULT])
    } else {
        protected_list(&dns["nameserver"])?
    };
    if let Some(entries) = dns
        .get_mut("nameserver-policy")
        .and_then(Value::as_object_mut)
    {
        for servers in entries.values_mut() {
            *servers = if blocked {
                json!([REFUSE])
            } else {
                protected_list(servers)?
            };
        }
    }
    for key in [
        "fallback",
        "fallback-filter",
        "direct-nameserver",
        "proxy-server-nameserver-policy",
    ] {
        dns.insert(key.into(), defaults.dns[key].clone());
    }
    for key in [
        "append-system",
        "respect-rules",
        "use-system-hosts",
        "direct-nameserver-follow-policy",
        "prefer-h3",
    ] {
        dns.insert(key.into(), false.into());
    }
    dns.insert("enable".into(), true.into());
    dns.insert("nameserver".into(), main);
    // The proxy itself must have a literal address or a static hosts mapping.
    // Trying to resolve it through itself could otherwise bootstrap via the host.
    dns.insert("proxy-server-nameserver".into(), json!([REFUSE]));
    dns.insert("default-nameserver".into(), json!([SECURE_DEFAULT]));
    Ok(())
}
