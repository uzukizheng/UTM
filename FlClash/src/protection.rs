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
    #[cfg(test)]
    pub allow_loopback_direct: bool,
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
            || self.packet.guard_dns != previous.packet.guard_dns
            || self.packet.guard_direct_host != previous.packet.guard_direct_host
            || self.packet.https_resolvers != previous.packet.https_resolvers
    }
}

impl Default for Protection {
    fn default() -> Self {
        Self {
            dns: true,
            webrtc: true,
            proxy: String::new(),
            source: Default::default(),
            #[cfg(test)]
            allow_loopback_direct: false,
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
        let policy = self.policy(&raw)?;
        // Preserve the configured resolver mode, including real-IP mode.
        if self.dns && !has_dns && policy.packet.dns_proxy.as_deref() != Some("REJECT") {
            raw.dns.insert("enhanced-mode".into(), "fake-ip".into());
        }
        enforce(&mut raw, &policy.packet)?;
        Ok((raw, policy))
    }

    pub fn parse(bytes: &[u8]) -> Result<Self, i32> {
        let settings: Value = serde_json::from_slice(bytes).map_err(|_| INVALID_PROFILE)?;
        Ok(Self {
            // Source trust comes only from the host call, never a document.
            source: Default::default(),
            dns: settings["dns"].as_bool().ok_or(INVALID_PROFILE)?,
            webrtc: settings["webRTC"].as_bool().ok_or(INVALID_PROFILE)?,
            proxy: settings["proxy"]
                .as_str()
                .ok_or(INVALID_PROFILE)?
                .to_owned(),
            #[cfg(test)]
            allow_loopback_direct: false,
        })
    }

    fn policy(&self, raw: &RawConfig) -> Result<Policy, i32> {
        let declared_list: Vec<String> = raw
            .proxy_groups
            .iter()
            .filter_map(|item| crate::lenient_str(item, "name"))
            .chain(
                raw.proxies
                    .iter()
                    .filter_map(|item| crate::proxy_str(item, "name")),
            )
            .filter(|name| {
                !matches!(
                    name.as_str(),
                    "" | "DIRECT"
                        | "REJECT"
                        | "REJECT-DROP"
                        | "PASS"
                        | "COMPATIBLE"
                        | "GLOBAL"
                        | "DNS"
                        | "RULES"
                )
            })
            .collect();
        let first = declared_list.first().map(String::as_str);
        let declared: HashSet<&str> = declared_list.iter().map(String::as_str).collect();
        let (domains, mut exits) = Domains::compile(raw, self.source.trusted_rules, &declared);
        for line in raw.sub_rules.values().flatten() {
            if let Ok(rule) = concord_config::parse_rule(line)
                && declared.contains(rule.target.as_str())
            {
                exits.insert(rule.target);
            }
        }
        // A YAML proxy route is binding even when the user disables the
        // separate port guard. Select a default once, never on a dial failure.
        let proxy = if let Some(name) = &domains.match_proxy {
            Some(name.clone())
        } else if self.dns || !exits.is_empty() {
            let name = if self.dns && !self.proxy.is_empty() {
                if !declared.contains(self.proxy.as_str()) {
                    return Err(INVALID_PROFILE);
                }
                self.proxy.as_str()
            } else if declared.contains("PROXY") {
                "PROXY"
            } else {
                first.unwrap_or("REJECT")
            };
            Some(Arc::from(name))
        } else {
            None
        };
        #[cfg(test)]
        let allow_loopback_direct = self.allow_loopback_direct;
        #[cfg(not(test))]
        let allow_loopback_direct = false;
        Ok(Policy {
            domains,
            packet: PacketPolicy {
                local_only: !self.source.allow_remote,
                guard_dns: self.dns,
                guard_webrtc: self.webrtc,
                guard_direct_host: true,
                allow_loopback_direct,
                https_resolvers: Arc::new(if self.dns {
                    https_resolvers(raw)
                } else {
                    HashSet::new()
                }),
                dns_proxy: proxy,
                dns_routes: Arc::new(exits),
            },
        })
    }
}

// Dedicated resolver hosts can be recognized without reading TLS payloads.
// HTTPS to arbitrary sites can carry application-specific DNS and is opaque.
fn https_resolvers(raw: &RawConfig) -> HashSet<String> {
    let mut hosts: HashSet<String> = [
        "cloudflare-dns.com",
        "mozilla.cloudflare-dns.com",
        "chrome.cloudflare-dns.com",
        "one.one.one.one",
        "1.1.1.1",
        "1.0.0.1",
        "1.1.1.2",
        "1.0.0.2",
        "1.1.1.3",
        "1.0.0.3",
        "104.16.248.249",
        "104.16.249.249",
        "2606:4700:4700::1111",
        "2606:4700:4700::1001",
        "2606:4700:4700::1112",
        "2606:4700:4700::1002",
        "2606:4700:4700::1113",
        "2606:4700:4700::1003",
        "dns.google",
        "dns.google.com",
        "8888.google",
        "8.8.8.8",
        "8.8.4.4",
        "2001:4860:4860::8888",
        "2001:4860:4860::8844",
        "quad9.net",
        "dns.quad9.net",
        "9.9.9.9",
        "9.9.9.10",
        "9.9.9.11",
        "149.112.112.112",
        "149.112.112.10",
        "149.112.112.11",
        "2620:fe::fe",
        "2620:fe::9",
        "2620:fe::10",
        "2620:fe::11",
        "alidns.com",
        "dns.alidns.com",
        "223.5.5.5",
        "223.6.6.6",
        "2400:3200::1",
        "2400:3200:baba::1",
        "doh.pub",
        "sm2.doh.pub",
        "1.12.12.12",
        "120.53.53.53",
        "adguard-dns.com",
        "dns.adguard-dns.com",
        "94.140.14.14",
        "94.140.15.15",
        "2a10:50c0::ad1:ff",
        "2a10:50c0::ad2:ff",
        "doh.opendns.com",
        "208.67.222.222",
        "208.67.220.220",
        "nextdns.io",
        "dns.nextdns.io",
        "doh.360.cn",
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
                            .map_or(name, |ip| ip.to_canonical().to_string()),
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
        if let Some(value) = crate::field(&raw.dns, key) {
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
    let dns = &mut raw.dns;
    let Some(proxy) = &policy.dns_proxy else {
        crate::remove_ci(dns, "proxy-server-nameserver-policy");
        crate::remove_ci(dns, "proxy-server-nameserver");
        dns.insert("proxy-server-nameserver".into(), json!([REFUSE]));
        return Ok(());
    };
    let defaults = RawConfig::default();
    let blocked = &**proxy == "REJECT";
    let enabled = crate::lenient_bool(dns, "enable");
    let configured_ns = crate::field(dns, "nameserver");
    let main = if blocked {
        json!([REFUSE])
    } else if !enabled || configured_ns == defaults.dns.get("nameserver") {
        json!([SECURE_DEFAULT])
    } else if let Some(ns) = configured_ns {
        protected_list(ns)?
    } else {
        json!([SECURE_DEFAULT])
    };
    let next_policy = match crate::field(dns, "nameserver-policy") {
        None | Some(Value::Null) => None,
        Some(Value::Object(entries)) => {
            let mut updated = entries.clone();
            for servers in updated.values_mut() {
                *servers = if blocked {
                    json!([REFUSE])
                } else {
                    protected_list(servers)?
                };
            }
            Some(Value::Object(updated))
        }
        Some(_) => return Err(INVALID_PROFILE),
    };
    crate::remove_ci(dns, "nameserver-policy");
    if let Some(updated) = next_policy {
        dns.insert("nameserver-policy".into(), updated);
    }
    for key in [
        "fallback",
        "fallback-filter",
        "direct-nameserver",
        "proxy-server-nameserver-policy",
    ] {
        crate::remove_ci(dns, key);
        dns.insert(key.into(), defaults.dns[key].clone());
    }
    for key in [
        "append-system",
        "respect-rules",
        "use-system-hosts",
        "direct-nameserver-follow-policy",
        "prefer-h3",
    ] {
        crate::remove_ci(dns, key);
        dns.insert(key.into(), false.into());
    }
    for key in [
        "enable",
        "nameserver",
        "proxy-server-nameserver",
        "default-nameserver",
    ] {
        crate::remove_ci(dns, key);
    }
    dns.insert("enable".into(), true.into());
    dns.insert("nameserver".into(), main);
    // The proxy itself must have a literal address or a static hosts mapping.
    // Trying to resolve it through itself could otherwise bootstrap via the host.
    dns.insert("proxy-server-nameserver".into(), json!([REFUSE]));
    dns.insert("default-nameserver".into(), json!([SECURE_DEFAULT]));
    Ok(())
}
