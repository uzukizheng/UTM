// SPDX-License-Identifier: GPL-3.0-or-later
//! Per-VM domain routing. macOS chooses the default resolver and interface for DIRECT.
//! No configured or public resolver is tried after a host query.
use crate::INVALID_PROFILE;
use concord_config::{Cond, RawConfig, parse_rule};
use concord_tunnel::HostDns;
use hickory_proto::op::Message;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::io;
use std::sync::Arc;
use tokio::sync::Semaphore;

#[derive(Debug, Clone, PartialEq, Eq)]
enum Route {
    Host,
    Reject,
    Proxy(Arc<str>),
    Protected,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Domains {
    // First-match order must also hold across overlapping exact and suffix rules.
    by_name: HashMap<String, (usize, Route)>,
    by_suffix: HashMap<String, (usize, Route)>,
    suffixes: HashSet<String>,
    exact: HashSet<String>,
}

fn normalized(value: &str) -> Option<String> {
    let text = value.strip_suffix('.').unwrap_or(value);
    if text.len() > 253
        || text.parse::<std::net::IpAddr>().is_ok()
        || text.split('.').any(|part| {
            part.is_empty()
                || part.len() > 63
                || part.starts_with('-')
                || part.ends_with('-')
                || !part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
    {
        return None;
    }
    Some(text.to_ascii_lowercase())
}

impl Domains {
    pub fn parse(text: &str) -> Result<Self, i32> {
        let mut result = Self::default();
        for item in text
            .split(|c: char| c.is_whitespace() || c == ',' || c == '，')
            .filter(|s| !s.is_empty())
        {
            if let Some(exact) = item.strip_prefix('=') {
                result
                    .exact
                    .insert(normalized(exact).ok_or(INVALID_PROFILE)?);
            } else {
                let suffix = item
                    .strip_prefix("+.")
                    .or_else(|| item.strip_prefix("*."))
                    .unwrap_or(item);
                let suffix = normalized(suffix).ok_or(INVALID_PROFILE)?;
                if !suffix.contains('.') {
                    return Err(INVALID_PROFILE);
                }
                result.suffixes.insert(suffix);
            }
        }
        Ok(result)
    }

    pub fn same_exceptions(&self, other: &Self) -> bool {
        self.exact == other.exact && self.suffixes == other.suffixes
    }

    pub fn is_empty(&self) -> bool {
        self.suffixes.is_empty()
            && self.exact.is_empty()
            && self.by_name.is_empty()
            && self.by_suffix.is_empty()
    }

    /// Compile only conditions that can be decided from the question alone.
    /// The host grants DIRECT to local rules. An untrusted rule still shadows
    /// those behind it, but cannot grant access to the Mac's DNS.
    pub fn compile(&mut self, raw: &RawConfig, trusted: usize) -> HashSet<String> {
        let declared = raw
            .proxy_groups
            .iter()
            .chain(&raw.proxies)
            .filter_map(|item| item.get("name")?.as_str())
            .collect::<HashSet<_>>();
        let mut exits = HashSet::new();
        for (index, line) in raw.rules.iter().enumerate() {
            let kind = line.split(',').next().unwrap_or_default().trim();
            if kind.eq_ignore_ascii_case("MATCH") {
                break;
            }
            if !kind.eq_ignore_ascii_case("DOMAIN") && !kind.eq_ignore_ascii_case("DOMAIN-SUFFIX") {
                continue;
            }
            let Ok(rule) = parse_rule(line) else { continue };
            if rule.src {
                continue;
            }
            let (table, name) = match rule.cond {
                Cond::Domain(name) => (&mut self.by_name, name),
                Cond::DomainSuffix(name) => (&mut self.by_suffix, name),
                _ => continue,
            };
            let Some(key) = normalized(&name) else {
                continue;
            };
            let route = match rule.target.as_str() {
                "REJECT" | "REJECT-DROP" => Route::Reject,
                "DIRECT"
                    if index < trusted
                        && (kind.eq_ignore_ascii_case("DOMAIN") || key.contains('.')) =>
                {
                    Route::Host
                }
                target if declared.contains(target) && target != "RULES" => {
                    exits.insert(target.to_owned());
                    Route::Proxy(Arc::from(target))
                }
                _ => Route::Protected,
            };
            table.entry(key).or_insert((index, route));
        }
        exits
    }

    fn route(&self, domain: &str) -> &Route {
        let name = domain.trim_end_matches('.').to_ascii_lowercase();
        let mut selected = self.by_name.get(&name);
        let mut legacy = self.exact.contains(&name);
        let mut tail = name.as_str();
        loop {
            legacy |= self.suffixes.contains(tail);
            if let Some(candidate) = self.by_suffix.get(tail)
                && selected.is_none_or(|earlier| candidate.0 < earlier.0)
            {
                selected = Some(candidate);
            }
            let Some((_, rest)) = tail.split_once('.') else {
                break;
            };
            tail = rest;
        }
        match selected {
            Some((_, Route::Reject)) => &Route::Reject,
            _ if legacy => &Route::Host,
            Some((_, route)) => route,
            None => &Route::Protected,
        }
    }

    fn matches(&self, domain: &str) -> bool {
        matches!(self.route(domain), Route::Host | Route::Reject)
    }

    /// Suggestions only. A downloaded YAML file never writes the host whitelist.
    pub fn suggestions(raw: &RawConfig) -> BTreeSet<String> {
        raw.rules
            .iter()
            .filter_map(|line| {
                let kind = line.split(',').next()?.trim();
                if !kind.eq_ignore_ascii_case("DOMAIN")
                    && !kind.eq_ignore_ascii_case("DOMAIN-SUFFIX")
                {
                    return None;
                }
                let rule = parse_rule(line).ok()?;
                if rule.target != "DIRECT" || rule.src {
                    return None;
                }
                match rule.cond {
                    Cond::Domain(name) => Some(format!("={}", normalized(&name)?)),
                    Cond::DomainSuffix(name) => normalized(&name).filter(|s| s.contains('.')),
                    _ => None,
                }
            })
            .collect()
    }
}

/// # Safety
/// The host lends a NUL-terminated whitelist string until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_valid_host_domains(domains: *const std::ffi::c_char) -> bool {
    if domains.is_null() {
        return false;
    }
    // SAFETY: the host retains the UTF-8 string for this call.
    let text = unsafe { std::ffi::CStr::from_ptr(domains) };
    text.to_str()
        .is_ok_and(|value| Domains::parse(value).is_ok())
}

type Lookup = fn(&str, u16, u16) -> io::Result<Message>;

pub struct Resolver {
    domains: Domains,
    slots: Arc<Semaphore>,
    lookup: Lookup,
}

impl Resolver {
    pub fn new(domains: Domains) -> Self {
        Self {
            domains,
            slots: Arc::new(Semaphore::new(16)),
            lookup: system_query,
        }
    }
}

#[async_trait::async_trait]
impl HostDns for Resolver {
    fn matches(&self, domain: &str) -> bool {
        self.domains.matches(domain)
    }

    fn proxy_for(&self, domain: &str) -> Option<&str> {
        match self.domains.route(domain) {
            Route::Proxy(target) => Some(target),
            _ => None,
        }
    }

    fn rejected(&self, domain: &str) -> bool {
        self.domains.route(domain) == &Route::Reject
    }

    async fn query(&self, request: &Message) -> io::Result<Message> {
        let [q] = request.queries.as_slice() else {
            return Err(io::ErrorKind::InvalidInput.into());
        };
        let name = normalized(&q.name.to_ascii())
            .filter(|s| self.domains.route(s) == &Route::Host)
            .ok_or_else(|| io::Error::other("invalid host DNS question"))?;
        let class = u16::from(q.query_class);
        let kind = u16::from(q.query_type);
        let lookup = self.lookup;
        // Keep the permit until the blocking system call actually returns, even
        // when its caller has already reached Concord's DNS deadline.
        let slot = self
            .slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| io::Error::other("host DNS busy"))?;
        tokio::task::spawn_blocking(move || {
            let _slot = slot;
            lookup(&name, class, kind)
        })
        .await
        .map_err(io::Error::other)?
    }
}

#[cfg(target_os = "macos")]
fn system_query(name: &str, class: u16, kind: u16) -> io::Result<Message> {
    use std::ffi::{CString, c_char, c_void};
    use std::ptr;
    // Darwin <dns.h>. dns_query treats the name as fully qualified. Each
    // blocking call owns a new client so changes to the Mac's VPN take effect.
    #[link(name = "resolv")]
    unsafe extern "C" {
        fn dns_open(name: *const c_char) -> *mut c_void;
        fn dns_free(dns: *mut c_void);
        fn dns_query(
            dns: *mut c_void,
            name: *const c_char,
            class: u32,
            kind: u32,
            buf: *mut u8,
            length: u32,
            from: *mut c_void,
            from_len: *mut u32,
        ) -> i32;
    }
    let host = CString::new(name).map_err(|_| io::ErrorKind::InvalidInput)?;
    let mut buf = vec![0u8; u16::MAX as usize];
    let mut from = [0u64; 16];
    let mut from_len = std::mem::size_of_val(&from) as u32;
    // SAFETY: NULL chooses the system's configuration. The handle is used
    // only on this thread. Both output buffers live through the call.
    let length = unsafe {
        let dns = dns_open(ptr::null());
        if dns.is_null() {
            return Err(io::Error::other("system DNS unavailable"));
        }
        let n = dns_query(
            dns,
            host.as_ptr(),
            class.into(),
            kind.into(),
            buf.as_mut_ptr(),
            buf.len() as u32,
            from.as_mut_ptr().cast(),
            &mut from_len,
        );
        dns_free(dns);
        n
    };
    let bytes = buf
        .get(..length as usize)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| io::Error::other("system DNS failed"))?;
    let mut reply = Message::from_vec(bytes).map_err(|_| io::ErrorKind::InvalidData)?;
    // Darwin can synthesize records in the original question packet (e.g.
    // localhost), leaving QR unset. Normalize only for that local API.
    // Concord still checks the echoed name, type and class against the request.
    if !reply.answers.is_empty() {
        reply.metadata.message_type = hickory_proto::op::MessageType::Response;
    }
    Ok(reply)
}

#[cfg(not(target_os = "macos"))]
fn system_query(_: &str, _: u16, _: u16) -> io::Result<Message> {
    Err(io::ErrorKind::Unsupported.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use concord_common::{HostResolver, Initiator, IpVersion, NullSink};
    use concord_engine::{Engine, EngineConfig};
    use concord_platform::NativePlatform;
    use hickory_proto::op::{MessageType, Query, ResponseCode};
    use hickory_proto::rr::{Name, Record, RecordType, rdata::A};
    use std::net::TcpListener;

    #[test]
    fn boundaries_and_exact_names_are_explicit() {
        let list = Domains::parse("Corp.Test.\n=service.other.test, +.dev.test").unwrap();
        for name in [
            "corp.test",
            "git.corp.test",
            "a.b.CORP.test.",
            "service.other.test",
            "dev.test",
            "a.dev.test",
        ] {
            assert!(list.matches(name), "{name}");
        }
        for name in [
            "evilcorp.test",
            "corp.test.invalid",
            "sub.service.other.test",
            "other.test",
            "test",
            "",
        ] {
            assert!(!list.matches(name), "{name}");
        }
        for value in [
            "*",
            "+.com",
            "*.",
            "a..example",
            "http://server.test",
            "192.0.2.1",
            "name.test:53",
            "bad#DIRECT",
        ] {
            assert!(Domains::parse(value).is_err(), "{value}");
        }
    }

    #[test]
    fn untrusted_rules_do_not_grant_system_dns() {
        let input = b"rules:\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - DOMAIN,app.other.test,DIRECT\n  - DOMAIN-SUFFIX,external.test,REJECT\n  - IP-CIDR,10.0.0.0/8,DIRECT\n  - DOMAIN-KEYWORD,corp,DIRECT\n  - MATCH,DIRECT";
        let (raw, policy) = crate::protection::Protection::default()
            .prepare(input)
            .unwrap();
        assert_eq!(
            Domains::suggestions(&raw).into_iter().collect::<Vec<_>>(),
            ["=app.other.test", "corp.test"]
        );
        assert!(!policy.domains.matches("corp.test"));
        assert!(!policy.domains.matches("app.other.test"));
        assert_eq!(policy.domains.route("external.test"), &Route::Reject);
        assert!(
            crate::protection::Protection::parse(
                br#"{"dns":true,"webRTC":true,"proxy":"","hostDomains":"*" }"#
            )
            .is_err()
        );
    }

    #[test]
    fn domain_dns_uses_first_match_and_only_trusted_direct_rules() {
        let yaml = b"proxies:\n  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}\nrules:\n  - DOMAIN,deny.corp.test,REJECT\n  - DOMAIN,proxy.corp.test,Exit\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - DOMAIN,later.corp.test,Exit\n  - DOMAIN,download.test,DIRECT\n  - MATCH,DIRECT\n  - DOMAIN,never.test,Exit";
        let (_, policy) = crate::protection::Protection {
            source: crate::sources::Source {
                trusted_rules: 3,
                ..Default::default()
            },
            ..Default::default()
        }
        .prepare(yaml)
        .unwrap();
        let names = policy.domains;
        assert_eq!(names.route("deny.corp.test"), &Route::Reject);
        assert_eq!(
            names.route("PROXY.corp.test."),
            &Route::Proxy(Arc::from("Exit"))
        );
        for host in ["corp.test", "a.b.corp.test", "later.corp.test"] {
            assert_eq!(names.route(host), &Route::Host);
        }
        for host in [
            "download.test",
            "notcorp.test",
            "unmatched.test",
            "never.test",
        ] {
            assert_eq!(names.route(host), &Route::Protected);
        }
    }

    fn question(host: &str, kind: RecordType) -> Message {
        let mut q = Message::query();
        q.metadata.id = 4711;
        q.add_query(Query::query(
            Name::from_ascii(format!("{host}.")).unwrap(),
            kind,
        ));
        q
    }

    fn fake_host(name: &str, class: u16, kind: u16) -> io::Result<Message> {
        assert_eq!(class, 1);
        if name == "timeout.corp.test" {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let mut msg = question(name, RecordType::from(kind));
        msg.metadata.id = 99;
        msg.metadata.message_type = MessageType::Response;
        if name == "missing.corp.test" {
            msg.metadata.response_code = ResponseCode::NXDomain;
        } else if kind == 1 {
            msg.add_answer(Record::from_rdata(
                msg.queries[0].name.clone(),
                60,
                hickory_proto::rr::RData::A(A::new(10, 11, 12, 13)),
            ));
        }
        Ok(msg)
    }

    #[test]
    fn host_precedes_fake_ip_hosts_and_fallback_for_guest_and_core_queries() {
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(|| {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap();
                runtime.block_on(exercise_host_dns());
            })
            .unwrap()
            .join()
            .unwrap();
    }

    async fn exercise_host_dns() {
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let upstream = TcpListener::bind("127.0.0.1:0").unwrap();
        proxy.set_nonblocking(true).unwrap();
        upstream.set_nonblocking(true).unwrap();
        let profile = format!(
            "proxies:\n  - {{name: PROXY, type: socks5, server: 127.0.0.1, port: {}}}\nhosts:\n  app.corp.test: 192.0.2.1\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n  nameserver: [tcp://127.0.0.1:{1}]\n  nameserver-policy:\n    '+.corp.test': tcp://127.0.0.1:{1}\n  fallback: [tcp://127.0.0.1:{1}]\nrules:\n  - MATCH,DIRECT",
            proxy.local_addr().unwrap().port(),
            upstream.local_addr().unwrap().port()
        );
        for (enabled, mode) in [(true, "fake-ip"), (false, "fake-ip"), (true, "normal")] {
            let profile =
                profile.replace("enhanced-mode: fake-ip", &format!("enhanced-mode: {mode}"));
            let engine = Engine::new(EngineConfig {
                platform: Arc::new(NativePlatform::new()),
                android: false,
                sink: Arc::new(NullSink),
            });
            let home = tempfile::tempdir().unwrap();
            let settings = crate::protection::Protection {
                domains: Domains::parse("corp.test").unwrap(),
                dns: enabled,
                ..Default::default()
            };
            let (raw, policy) = settings.prepare(profile.as_bytes()).unwrap();
            let tunnel = engine.packet_tunnel();
            let mut host = Resolver::new(policy.domains);
            host.lookup = fake_host;
            tunnel.stage_packet_policy(policy.packet, Some(Arc::new(host)));
            engine
                .init_async(home.path().to_str().unwrap(), 0)
                .await
                .unwrap();
            crate::install(&engine, raw, Default::default())
                .await
                .unwrap();
            let active = tunnel.runtime().unwrap();
            let dns = &active.dns;
            for (name, rcode) in [
                ("corp.test", ResponseCode::NoError),
                ("APP.corp.test", ResponseCode::NoError),
                ("timeout.corp.test", ResponseCode::ServFail),
                ("missing.corp.test", ResponseCode::NXDomain),
            ] {
                let request = question(name, RecordType::A).to_vec().unwrap();
                for reply in [
                    dns.handle_query(&request, Initiator::App).await,
                    dns.handle_query_udp(&request, Initiator::App).await,
                ] {
                    let msg = Message::from_vec(&reply.unwrap()).unwrap();
                    assert_eq!(msg.metadata.id, 4711);
                    assert_eq!(msg.metadata.response_code, rcode, "{name}");
                    if rcode == ResponseCode::NoError {
                        assert_eq!(msg.answers[0].data.to_string(), "10.11.12.13");
                    }
                }
            }
            assert!(dns.mapping_enabled());
            assert_eq!(
                dns.find_host_by_ip("10.11.12.13".parse().unwrap())
                    .unwrap()
                    .to_ascii_lowercase(),
                "app.corp.test"
            );
            for initiator in [Initiator::Rule, Initiator::Direct, Initiator::Proxy] {
                let answer = dns
                    .lookup("app.corp.test", IpVersion::Ipv4, initiator)
                    .await
                    .unwrap();
                assert_eq!(answer.v4[0].to_string(), "10.11.12.13");
            }
            let query = question("app.corp.test", RecordType::TXT).to_vec().unwrap();
            let data = dns.handle_query(&query, Initiator::App).await.unwrap();
            assert_eq!(
                Message::from_vec(&data).unwrap().metadata.response_code,
                ResponseCode::NoError
            );
            assert!(proxy.accept().is_err() && upstream.accept().is_err());
            engine.shutdown().await;
        }
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn macos_handles_localhost_without_a_public_test_name() {
        let result = system_query("localhost", 1, 1).unwrap();
        assert_eq!(
            result.metadata.message_type,
            MessageType::Response,
            "{result:?}"
        );
        assert_eq!(
            result.queries,
            question("localhost", RecordType::A).queries,
            "{result:?}"
        );
        assert!(
            result
                .answers
                .iter()
                .any(|a| a.data.to_string() == "127.0.0.1")
        );
    }
}
