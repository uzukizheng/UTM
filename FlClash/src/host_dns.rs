// SPDX-License-Identifier: GPL-3.0-or-later
//! Per-VM domain routing. macOS chooses the default resolver and interface for DIRECT.
//! No configured or public resolver is tried after a host query.
use concord_common::cidr::parse_prefix;
use concord_config::{
    Cond, RawConfig,
    domain::wildcard_match,
    filter::{Matcher, compile_pattern},
    parse_rule,
    rule::parse_entry,
};
use concord_rules::domain_set::{DomainSet, DomainSetBuilder};
use concord_tunnel::HostDns;
use hickory_proto::op::Message;
use std::collections::{HashMap, HashSet};
use std::io;
use std::sync::Arc;
use tokio::sync::Semaphore;

#[derive(Debug, Clone, PartialEq, Eq)]
enum Route {
    Host,
    DirectProtected,
    Reject,
    Proxy(Arc<str>),
    Protected,
}

#[derive(Debug, Clone)]
struct CompiledRegex {
    pattern: String,
    matcher: Matcher,
}

impl PartialEq for CompiledRegex {
    fn eq(&self, other: &Self) -> bool {
        self.pattern == other.pattern
    }
}

impl Eq for CompiledRegex {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Tri {
    True,
    False,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ExtraCond {
    Domain(String),
    Suffix(String),
    Keyword(String),
    Wildcard(Vec<u8>),
    Regex(CompiledRegex),
    DomainSet(Arc<DomainSet>),
    And(Vec<ExtraCond>),
    Or(Vec<ExtraCond>),
    Not(Box<ExtraCond>),
    Never,
    NonDomain,
    OpaqueDomain,
}

impl ExtraCond {
    fn eval(&self, name: &str) -> Tri {
        match self {
            Self::Domain(exact) => {
                if name == exact {
                    Tri::True
                } else {
                    Tri::False
                }
            }
            Self::Suffix(suffix) => {
                let matched = name == suffix
                    || (name.len() > suffix.len()
                        && name.ends_with(suffix.as_str())
                        && name.as_bytes()[name.len() - suffix.len() - 1] == b'.');
                if matched { Tri::True } else { Tri::False }
            }
            Self::Keyword(kw) => {
                if name.contains(kw.as_str()) {
                    Tri::True
                } else {
                    Tri::False
                }
            }
            Self::Wildcard(pattern) => {
                if wildcard_match(pattern, name.as_bytes(), false) {
                    Tri::True
                } else {
                    Tri::False
                }
            }
            Self::Regex(re) => match &re.matcher {
                Matcher::Plain(r) => {
                    if r.is_match(name) {
                        Tri::True
                    } else {
                        Tri::False
                    }
                }
                Matcher::Fancy(r) => match r.is_match(name) {
                    Ok(true) => Tri::True,
                    Ok(false) => Tri::False,
                    Err(_) => Tri::Unknown,
                },
            },
            Self::DomainSet(set) => {
                if set.has(name) {
                    Tri::True
                } else {
                    Tri::False
                }
            }
            Self::And(items) => {
                let mut unknown = false;
                for item in items {
                    match item.eval(name) {
                        Tri::False => return Tri::False,
                        Tri::Unknown => unknown = true,
                        Tri::True => {}
                    }
                }
                if unknown { Tri::Unknown } else { Tri::True }
            }
            Self::Or(items) => {
                let mut unknown = false;
                for item in items {
                    match item.eval(name) {
                        Tri::True => return Tri::True,
                        Tri::Unknown => unknown = true,
                        Tri::False => {}
                    }
                }
                if unknown { Tri::Unknown } else { Tri::False }
            }
            Self::Not(inner) => match inner.eval(name) {
                Tri::True => Tri::False,
                Tri::False => Tri::True,
                Tri::Unknown => Tri::Unknown,
            },
            Self::Never => Tri::False,
            Self::NonDomain | Self::OpaqueDomain => Tri::Unknown,
        }
    }
}

#[derive(Clone)]
enum CompiledRuleSet {
    Domain(Option<Arc<DomainSet>>),
    Mixed(Option<Arc<DomainSet>>),
    Classical(Vec<ExtraCond>),
    IpOnly,
    OpaqueDomain,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Domains {
    // First-match order must hold across exact, suffix, keyword, wildcard,
    // regex, rule-set and logic rules so a broad DIRECT suffix never steals
    // queries from an earlier PROXY or REJECT rule.
    by_name: HashMap<String, (usize, Route)>,
    by_suffix: HashMap<String, (usize, Route)>,
    extra: Vec<(usize, ExtraCond, Route)>,
    pub match_proxy: Option<Arc<str>>,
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

fn compile_rule_sets(raw: &RawConfig) -> HashMap<String, CompiledRuleSet> {
    let mut raw_sets = HashMap::new();
    for (name, map) in &raw.rule_providers {
        let kind_owned = crate::lenient_str(map, "type");
        let kind = kind_owned.as_deref().unwrap_or("http").trim();
        let behavior_owned = crate::lenient_str(map, "behavior");
        let behavior = behavior_owned
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if behavior.is_some_and(|b| b.eq_ignore_ascii_case("ipcidr")) {
            raw_sets.insert(name.clone(), CompiledRuleSet::IpOnly);
            continue;
        }
        if !kind.eq_ignore_ascii_case("inline") {
            raw_sets.insert(name.clone(), CompiledRuleSet::OpaqueDomain);
            continue;
        }
        let entries_owned = crate::lenient_strings(map, "payload").unwrap_or_default();
        let entries: Vec<&str> = entries_owned.iter().map(String::as_str).collect();
        match behavior {
            Some(b) if b.eq_ignore_ascii_case("domain") => {
                let mut builder = DomainSetBuilder::new();
                for entry in entries {
                    if !entry.contains('/') {
                        let _ = builder.insert(entry);
                    }
                }
                raw_sets.insert(
                    name.clone(),
                    CompiledRuleSet::Domain(builder.build().map(Arc::new)),
                );
            }
            None if !entries.iter().any(|entry| entry.contains(',')) => {
                let mut builder = DomainSetBuilder::new();
                let (mut has_domains, mut has_ips) = (false, false);
                for entry in entries {
                    if parse_prefix(entry).is_some() || entry.parse::<std::net::IpAddr>().is_ok() {
                        has_ips = true;
                    } else {
                        has_domains = true;
                        if !entry.contains('/') {
                            let _ = builder.insert(entry);
                        }
                    }
                }
                let compiled = match (has_domains, has_ips) {
                    (false, false) => CompiledRuleSet::Domain(None),
                    (true, false) => CompiledRuleSet::Domain(builder.build().map(Arc::new)),
                    (false, true) => CompiledRuleSet::IpOnly,
                    (true, true) => CompiledRuleSet::Mixed(builder.build().map(Arc::new)),
                };
                raw_sets.insert(name.clone(), compiled);
            }
            _ => {}
        }
    }
    // Compile inline classical rule-sets in a second pass so nested RULE-SET
    // references to domain/ipcidr sets resolve cleanly without cycles.
    let snapshot = raw_sets.clone();
    for (name, map) in &raw.rule_providers {
        if raw_sets.contains_key(name) {
            continue;
        }
        let behavior_owned = crate::lenient_str(map, "behavior");
        let behavior = behavior_owned
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        if behavior.is_some_and(|b| !b.eq_ignore_ascii_case("classical")) {
            raw_sets.insert(name.clone(), CompiledRuleSet::OpaqueDomain);
            continue;
        }
        let entries_owned = crate::lenient_strings(map, "payload").unwrap_or_default();
        let entries: Vec<&str> = entries_owned.iter().map(String::as_str).collect();
        let mut compiled = Vec::new();
        let mut has_non_domain = false;
        for entry in entries {
            if let Ok(rule) = parse_entry(entry) {
                match compile_cond(&rule.cond, &snapshot) {
                    ExtraCond::Never => {}
                    ExtraCond::NonDomain => has_non_domain = true,
                    cond => compiled.push(cond),
                }
            }
        }
        if has_non_domain {
            compiled.push(ExtraCond::NonDomain);
        }
        raw_sets.insert(name.clone(), CompiledRuleSet::Classical(compiled));
    }
    raw_sets
}

fn compile_cond(cond: &Cond, sets: &HashMap<String, CompiledRuleSet>) -> ExtraCond {
    match cond {
        Cond::Domain(name) => normalized(name).map_or(ExtraCond::Never, ExtraCond::Domain),
        Cond::DomainSuffix(name) => normalized(name).map_or(ExtraCond::Never, ExtraCond::Suffix),
        Cond::DomainKeyword(kw) => {
            let kw = kw.to_ascii_lowercase();
            if kw.is_empty() {
                ExtraCond::Never
            } else {
                ExtraCond::Keyword(kw)
            }
        }
        Cond::DomainWildcard(pat) => {
            let pat = pat.trim_end_matches('.').to_ascii_lowercase();
            if pat.is_empty() {
                ExtraCond::Never
            } else {
                ExtraCond::Wildcard(pat.into_bytes())
            }
        }
        Cond::DomainRegex(pat) => compile_pattern(pat, true).map_or(ExtraCond::OpaqueDomain, |m| {
            ExtraCond::Regex(CompiledRegex {
                pattern: pat.clone(),
                matcher: m,
            })
        }),
        Cond::RuleSet(name) => match sets.get(name) {
            Some(CompiledRuleSet::Domain(Some(set))) => ExtraCond::DomainSet(set.clone()),
            Some(CompiledRuleSet::Domain(None)) => ExtraCond::Never,
            Some(CompiledRuleSet::IpOnly) => ExtraCond::NonDomain,
            Some(CompiledRuleSet::Mixed(Some(set))) => {
                ExtraCond::Or(vec![ExtraCond::DomainSet(set.clone()), ExtraCond::NonDomain])
            }
            Some(CompiledRuleSet::Mixed(None)) => ExtraCond::NonDomain,
            Some(CompiledRuleSet::Classical(items)) => match items.as_slice() {
                [] => ExtraCond::Never,
                [ExtraCond::NonDomain] => ExtraCond::NonDomain,
                _ => ExtraCond::Or(items.clone()),
            },
            Some(CompiledRuleSet::OpaqueDomain) | None => ExtraCond::OpaqueDomain,
        },
        Cond::GeoSite(_)
        | Cond::SubRule(_)
        | Cond::UrlRegex(_)
        | Cond::UserAgent(_)
        | Cond::Script { .. } => ExtraCond::OpaqueDomain,
        Cond::And(children) => {
            let items: Vec<_> = children.iter().map(|c| compile_cond(c, sets)).collect();
            if items.contains(&ExtraCond::Never) {
                ExtraCond::Never
            } else if items.iter().all(|c| *c == ExtraCond::NonDomain) {
                ExtraCond::NonDomain
            } else {
                ExtraCond::And(items)
            }
        }
        Cond::Or(children) => {
            let items: Vec<_> = children
                .iter()
                .map(|c| compile_cond(c, sets))
                .filter(|c| *c != ExtraCond::Never)
                .collect();
            if items.is_empty() {
                ExtraCond::Never
            } else if items.iter().all(|c| *c == ExtraCond::NonDomain) {
                ExtraCond::NonDomain
            } else {
                ExtraCond::Or(items)
            }
        }
        Cond::Not(inner) => match compile_cond(inner, sets) {
            ExtraCond::NonDomain => ExtraCond::NonDomain,
            compiled => ExtraCond::Not(Box::new(compiled)),
        },
        Cond::Flagged { cond, .. } => compile_cond(cond, sets),
        _ => ExtraCond::NonDomain,
    }
}

impl Domains {
    pub fn is_empty(&self) -> bool {
        self.by_name.is_empty() && self.by_suffix.is_empty() && self.extra.is_empty()
    }

    /// Compile domain conditions up to the first MATCH in source order.
    /// Only trusted DOMAIN and multi-label DOMAIN-SUFFIX rules may grant Mac DNS;
    /// every other domain or opaque rule still participates in first-match order
    /// so it can route to a proxy, reject, or shadow later DIRECT suffixes.
    pub fn compile(
        raw: &RawConfig,
        trusted: usize,
        declared: &HashSet<&str>,
    ) -> (Self, HashSet<String>) {
        let mut domains = Self::default();
        let mut exits = HashSet::new();
        let sets = compile_rule_sets(raw);
        for (index, line) in raw.rules.iter().enumerate() {
            let kind = line.split(',').next().unwrap_or_default().trim();
            if kind.eq_ignore_ascii_case("MATCH") {
                if let Ok(rule) = parse_rule(line)
                    && declared.contains(rule.target.as_str())
                {
                    domains.match_proxy = Some(Arc::from(rule.target));
                }
                break;
            }
            let Ok(rule) = parse_rule(line) else {
                // Fail closed if an unparseable non-empty line precedes a host rule.
                if !line.trim().is_empty() {
                    domains
                        .extra
                        .push((index, ExtraCond::OpaqueDomain, Route::Protected));
                }
                continue;
            };
            if matches!(rule.cond, Cond::Domain(_) | Cond::DomainSuffix(_)) {
                let (table, raw_name) = match &rule.cond {
                    Cond::Domain(name) => (&mut domains.by_name, name.as_str()),
                    Cond::DomainSuffix(name) => (&mut domains.by_suffix, name.as_str()),
                    _ => unreachable!(),
                };
                let Some(key) = normalized(raw_name) else {
                    continue;
                };
                let route = match rule.target.as_str() {
                    "REJECT" | "REJECT-DROP" => Route::Reject,
                    "DIRECT"
                        if index < trusted
                            && (matches!(rule.cond, Cond::Domain(_)) || key.contains('.')) =>
                    {
                        Route::Host
                    }
                    "DIRECT" => Route::DirectProtected,
                    target if declared.contains(target) => {
                        exits.insert(target.to_owned());
                        Route::Proxy(Arc::from(target))
                    }
                    _ => Route::Protected,
                };
                table.entry(key).or_insert((index, route));
                continue;
            }
            let compiled = compile_cond(&rule.cond, &sets);
            if matches!(compiled, ExtraCond::NonDomain | ExtraCond::Never) {
                continue;
            }
            let route = match rule.target.as_str() {
                "REJECT" | "REJECT-DROP" => Route::Reject,
                "DIRECT" => Route::DirectProtected,
                target if declared.contains(target) => {
                    exits.insert(target.to_owned());
                    Route::Proxy(Arc::from(target))
                }
                _ => Route::Protected,
            };
            domains.extra.push((index, compiled, route));
        }
        (domains, exits)
    }

    fn route(&self, domain: &str) -> &Route {
        let name = domain.trim_end_matches('.').to_ascii_lowercase();
        let mut selected = self.by_name.get(&name);
        let mut tail = name.as_str();
        loop {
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
        let cutoff = selected.map_or(usize::MAX, |(index, _)| *index);
        let mut host_shadowed = false;
        for (index, cond, route) in &self.extra {
            if *index >= cutoff {
                break;
            }
            match cond.eval(&name) {
                Tri::True => {
                    return if *route == Route::DirectProtected
                        || (host_shadowed && *route == Route::Host)
                    {
                        &Route::Protected
                    } else {
                        route
                    };
                }
                Tri::Unknown => {
                    if !matches!(route, Route::Host | Route::DirectProtected) {
                        host_shadowed = true;
                    }
                }
                Tri::False => {}
            }
        }
        match selected {
            Some((_, Route::Host)) if host_shadowed => &Route::Protected,
            Some((_, Route::DirectProtected)) => &Route::Protected,
            Some((_, route)) => route,
            None => &Route::Protected,
        }
    }

    fn matches(&self, domain: &str) -> bool {
        matches!(self.route(domain), Route::Host | Route::Reject)
    }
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
            slots: Arc::new(Semaphore::new(32)),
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
        let slot = tokio::time::timeout(
            std::time::Duration::from_secs(2),
            self.slots.clone().acquire_owned(),
        )
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "host DNS busy"))?
        .map_err(|_| io::Error::other("host DNS closed"))?;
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
    fn default_fakeip_split_dns_reverse_mapping_expires_and_flushes_without_losing_fake_ips() {
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(|| {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap()
                    .block_on(async {
                        use concord_common::{Address, FlowMeta, InboundInfo, InboundKind, Network};
                        use std::sync::atomic::{AtomicU8, Ordering};

                        static LAST: AtomicU8 = AtomicU8::new(44);
                        static TTL: AtomicU8 = AtomicU8::new(1);
                        fn mocked_resolver(
                            name: &str,
                            _class: u16,
                            kind: u16,
                        ) -> io::Result<Message> {
                            assert_eq!(name, "app.corp.test");
                            assert_eq!(kind, 1);
                            let mut answer = question(name, RecordType::A);
                            answer.metadata.message_type = MessageType::Response;
                            answer.add_answer(Record::from_rdata(
                                answer.queries[0].name.clone(),
                                u32::from(TTL.load(Ordering::SeqCst)),
                                hickory_proto::rr::RData::A(A::new(
                                    192,
                                    0,
                                    2,
                                    LAST.load(Ordering::SeqCst),
                                )),
                            ));
                            Ok(answer)
                        }

                        LAST.store(44, Ordering::SeqCst);
                        TTL.store(1, Ordering::SeqCst);

                        let profile = "proxies:\n  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}\nrules:\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - DOMAIN,proxied.example,Exit\n  - MATCH,Exit";
                        let engine = Engine::new(EngineConfig {
                            platform: Arc::new(NativePlatform::new()),
                            android: false,
                            sink: Arc::new(NullSink),
                        });
                        let home = tempfile::tempdir().unwrap();
                        let mut settings = crate::protection::Protection::default();
                        settings.source.trusted_rules = usize::MAX;
                        let (raw, policy) = settings.prepare(profile.as_bytes()).unwrap();
                        let tunnel = engine.packet_tunnel();
                        let mut host = Resolver::new(policy.domains);
                        host.lookup = mocked_resolver;
                        tunnel.stage_packet_policy(policy.packet, Some(Arc::new(host)));
                        engine
                            .init_async(home.path().to_str().unwrap(), 0)
                            .await
                            .unwrap();
                        crate::install(&engine, raw, Default::default())
                            .await
                            .unwrap();

                        let runtime = tunnel.runtime().unwrap();
                        let dns = &runtime.dns;
                        assert!(dns.fake_ip_enabled());

                        // Allocate a Fake-IP for a proxied domain and verify it survives DNS cache flush.
                        let fake_q = question("proxied.example", RecordType::A).to_vec().unwrap();
                        let fake_msg = Message::from_vec(
                            &dns.handle_query_udp(&fake_q, Initiator::App).await.unwrap(),
                        )
                        .unwrap();
                        let fake_ip: std::net::IpAddr =
                            fake_msg.answers[0].data.to_string().parse().unwrap();
                        assert!(dns.is_fake_ip(fake_ip));

                        let route = |target: &str| {
                            let mut inbound = InboundInfo::new(InboundKind::Tun);
                            inbound.name = Arc::from("UTM");
                            tunnel.explain_flow(concord_tunnel::ExplainFlow {
                                meta: FlowMeta {
                                    network: Network::Tcp,
                                    inbound,
                                    src: "192.168.127.2:40102".parse().unwrap(),
                                    dst: Address::new(target, 443),
                                    dscp: 0,
                                },
                                dst_ip: None,
                                sniff_host: None,
                                dscp: 0,
                                process: None,
                            })
                        };

                        // 1. Before querying app.corp.test, raw 192.0.2.44 falls through to MATCH,Exit.
                        assert_eq!(route("192.0.2.44").await.unwrap().target, "Exit");

                        // 2. Split-DNS returns 192.0.2.44 with TTL = 1 -> reverse mapping authorizes DIRECT.
                        let q = question("app.corp.test", RecordType::A).to_vec().unwrap();
                        let r1 = Message::from_vec(
                            &dns.handle_query_udp(&q, Initiator::App).await.unwrap(),
                        )
                        .unwrap();
                        assert_eq!(r1.answers[0].data.to_string(), "192.0.2.44");
                        assert_eq!(r1.answers[0].ttl, 1);
                        assert_eq!(route("192.0.2.44").await.unwrap().target, "DIRECT");

                        // 3. Once the 1s TTL expires, hot-reloading the profile must NOT migrate
                        //    expired reverse mappings via patch_from, while preserving Fake-IP pools.
                        tokio::time::sleep(std::time::Duration::from_millis(1150)).await;
                        let (reloaded_raw, reloaded_policy) =
                            settings.prepare(profile.as_bytes()).unwrap();
                        let mut reloaded_host = Resolver::new(reloaded_policy.domains);
                        reloaded_host.lookup = mocked_resolver;
                        tunnel.stage_packet_policy(
                            reloaded_policy.packet,
                            Some(Arc::new(reloaded_host)),
                        );
                        crate::install(&engine, reloaded_raw, Default::default())
                            .await
                            .unwrap();
                        assert_eq!(route("192.0.2.44").await.unwrap().target, "Exit");

                        // 4. Re-query with long TTL (60s) on a new address 192.0.2.77 -> DIRECT, then
                        //    clear_dns_cache() immediately invalidates 192.0.2.77 while preserving Fake-IPs.
                        let runtime = tunnel.runtime().unwrap();
                        let dns = &runtime.dns;
                        LAST.store(77, Ordering::SeqCst);
                        TTL.store(60, Ordering::SeqCst);
                        let r2 = Message::from_vec(
                            &dns.handle_query_udp(&q, Initiator::App).await.unwrap(),
                        )
                        .unwrap();
                        assert_eq!(r2.answers[0].data.to_string(), "192.0.2.77");
                        assert_eq!(route("192.0.2.77").await.unwrap().target, "DIRECT");
                        assert_eq!(route("192.0.2.44").await.unwrap().target, "Exit");

                        engine.clear_dns_cache();
                        assert_eq!(route("192.0.2.77").await.unwrap().target, "Exit");
                        assert_eq!(
                            dns.fake_ip_reverse(fake_ip).as_deref(),
                            Some("proxied.example"),
                            "Fake-IP pool must remain usable for guest sockets across reloads and DNS cache flushes"
                        );

                        engine.shutdown().await;
                    });
            })
            .unwrap()
            .join()
            .unwrap();
    }

    #[test]
    fn boundaries_and_exact_names_are_explicit() {
        let yaml = b"rules:\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - DOMAIN,service.other.test,DIRECT\n  - DOMAIN-SUFFIX,dev.test,DIRECT\n  - MATCH,DIRECT";
        let (list, _) =
            Domains::compile(&crate::profile(yaml).unwrap(), usize::MAX, &HashSet::new());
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
    }

    #[test]
    fn untrusted_rules_do_not_grant_system_dns() {
        let input = b"rules:\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - DOMAIN,app.other.test,DIRECT\n  - DOMAIN-SUFFIX,external.test,REJECT\n  - IP-CIDR,10.0.0.0/8,DIRECT\n  - DOMAIN-KEYWORD,corp,DIRECT\n  - MATCH,DIRECT";
        let (_, policy) = crate::protection::Protection::default()
            .prepare(input)
            .unwrap();
        assert!(!policy.domains.matches("corp.test"));
        assert!(!policy.domains.matches("app.other.test"));
        assert_eq!(policy.domains.route("external.test"), &Route::Reject);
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
            "proxies:\n  - {{name: PROXY, type: socks5, server: 127.0.0.1, port: {}}}\nhosts:\n  app.corp.test: 192.0.2.1\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n  nameserver: [tcp://127.0.0.1:{1}]\n  nameserver-policy:\n    '+.corp.test': tcp://127.0.0.1:{1}\n  fallback: [tcp://127.0.0.1:{1}]\nrules:\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - MATCH,PROXY",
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
                source: crate::sources::Source {
                    trusted_rules: usize::MAX,
                    ..Default::default()
                },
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
    fn non_suffix_domain_rules_precede_and_shadow_later_direct_suffixes() {
        let yaml = br#"
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
  - {name: Alt, type: socks5, server: 127.0.0.1, port: 2}
rule-providers:
  blocked_set:
    type: inline
    behavior: domain
    payload: ['+.secret.corp.test', 'exact-deny.cn']
  proxy_classical:
    type: inline
    behavior: classical
    payload: ['DOMAIN-KEYWORD,claude', 'DOMAIN-SUFFIX,special.cn']
rules:
  - DOMAIN-KEYWORD,google,Exit
  - DOMAIN-WILDCARD,*.ext.corp.test,Alt
  - DOMAIN-REGEX,^dev-[0-9]+\.corp\.test$,REJECT
  - RULE-SET,blocked_set,REJECT
  - RULE-SET,proxy_classical,Alt
  - AND,((DOMAIN-KEYWORD,admin),(DST-PORT,443)),Exit
  - DOMAIN-SUFFIX,corp.test,DIRECT
  - DOMAIN-SUFFIX,com.cn,DIRECT
  - DOMAIN-SUFFIX,cn,DIRECT
  - MATCH,Exit
"#;
        let (_, policy) = crate::protection::Protection {
            source: crate::sources::Source {
                trusted_rules: usize::MAX,
                ..Default::default()
            },
            ..Default::default()
        }
        .prepare(yaml)
        .unwrap();
        let names = &policy.domains;
        assert!(policy.packet.dns_routes.contains("Exit"));
        assert!(policy.packet.dns_routes.contains("Alt"));
        assert_eq!(
            names.route("www.google.com.cn"),
            &Route::Proxy(Arc::from("Exit"))
        );
        assert_eq!(
            names.route("www.google.cn"),
            &Route::Proxy(Arc::from("Exit"))
        );
        assert_eq!(
            names.route("api.ext.corp.test"),
            &Route::Proxy(Arc::from("Alt"))
        );
        assert_eq!(names.route("dev-42.corp.test"), &Route::Reject);
        assert_eq!(names.route("api.secret.corp.test"), &Route::Reject);
        assert_eq!(names.route("exact-deny.cn"), &Route::Reject);
        assert_eq!(
            names.route("api.claude.cn"),
            &Route::Proxy(Arc::from("Alt"))
        );
        assert_eq!(
            names.route("app.special.cn"),
            &Route::Proxy(Arc::from("Alt"))
        );
        // Port-qualified logic rule cannot be proven true at DNS time, so it
        // shadows Mac DNS for matching names without breaking unrelated hosts.
        assert_eq!(names.route("admin.corp.test"), &Route::Protected);
        assert_eq!(names.route("git.corp.test"), &Route::Host);
        assert_eq!(names.route("oa.com.cn"), &Route::Host);
        assert_eq!(names.route("oa.cn"), &Route::Protected);

        let opaque = br#"
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
rules:
  - DOMAIN-SUFFIX,early.corp.test,DIRECT
  - GEOSITE,google,Exit
  - DOMAIN-SUFFIX,late.corp.test,DIRECT
  - MATCH,Exit
"#;
        let (raw, _) = crate::read_profile(opaque).unwrap();
        let declared = HashSet::from(["Exit"]);
        let (opaque_domains, _) = Domains::compile(&raw, usize::MAX, &declared);
        assert_eq!(opaque_domains.route("git.early.corp.test"), &Route::Host);
        assert_eq!(
            opaque_domains.route("git.late.corp.test"),
            &Route::Protected
        );
    }

    #[test]
    fn host_dns_matches_concord_for_omitted_behavior_negation_src_and_leading_dot() {
        let yaml = br#"
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
rule-providers:
  auto_classical:
    TYPE: inline
    PAYLOAD: ['DOMAIN-KEYWORD,secret']
  empty_set:
    type: inline
    behavior: domain
    payload: []
  mixed_classical:
    type: inline
    payload: ['DOMAIN,only-a.corp.test', 'DST-PORT,8443']
rules:
  - RULE-SET,auto_classical,REJECT
  - DOMAIN-KEYWORD,src-tagged,Exit,src
  - DOMAIN-SUFFIX,.leading-dot.test,DIRECT
  - GEOSITE,apple,DIRECT
  - DOMAIN-SUFFIX,corp.test,DIRECT
  - NOT,((RULE-SET,mixed_classical)),Exit
  - DOMAIN-SUFFIX,after-mixed.test,DIRECT
  - MATCH,Exit
"#;
        let (raw, _) = crate::read_profile(yaml).unwrap();
        let declared = HashSet::from(["Exit"]);
        let (domains, _) = Domains::compile(&raw, usize::MAX, &declared);
        // Omitted behavior with rule lines auto-detects as classical and blocks Route::Host.
        assert_eq!(domains.route("api.secret.corp.test"), &Route::Reject);
        // `,src` on a domain rule still matches target hostnames in Concord.
        assert_eq!(
            domains.route("api.src-tagged.corp.test"),
            &Route::Proxy(Arc::from("Exit"))
        );
        // Leading dot `.leading-dot.test` never matches in Concord, so must not grant Mac DNS.
        assert_eq!(domains.route("a.leading-dot.test"), &Route::Protected);
        // Earlier unknown DIRECT rule (GEOSITE,apple,DIRECT) must not strip Mac DNS from corp.test.
        assert_eq!(domains.route("git.corp.test"), &Route::Host);
        // Negating a classical set with a port rule is Unknown (shadows Host, not false True).
        assert_eq!(domains.route("git.after-mixed.test"), &Route::Protected);

        // Negating an impossible domain condition or empty rule-set matches everything in Concord.
        for all_match_rule in ["NOT,((DOMAIN,1.2.3.4)),Exit", "NOT,((RULE-SET,empty_set)),Exit"] {
            let text = format!(
                "proxies:\n  - {{name: Exit, type: socks5, server: 127.0.0.1, port: 1}}\nrule-providers:\n  empty_set: {{type: inline, behavior: domain, payload: []}}\nrules:\n  - {all_match_rule}\n  - DOMAIN-SUFFIX,corp.test,DIRECT\n  - MATCH,Exit\n"
            );
            let (raw, _) = crate::read_profile(text.as_bytes()).unwrap();
            let (compiled, _) = Domains::compile(&raw, usize::MAX, &declared);
            assert_eq!(
                compiled.route("git.corp.test"),
                &Route::Proxy(Arc::from("Exit")),
                "{all_match_rule}"
            );
        }
    }

    #[test]
    fn host_dns_honors_scalar_rule_provider_payload_and_first_key_folding() {
        let yaml = br#"
proxies:
  - {name: Exit, type: socks5, server: 127.0.0.1, port: 1}
rule-providers:
  scalar_domain:
    TYPE: inline
    type: http
    behavior: domain
    payload: "+.secret.corp.test"
  scalar_classical:
    type: inline
    payload: "DOMAIN-KEYWORD,blocked"
rules:
  - RULE-SET,scalar_domain,Exit
  - RULE-SET,scalar_classical,REJECT
  - DOMAIN-SUFFIX,corp.test,DIRECT
  - MATCH,Exit
"#;
        let (raw, _) = crate::read_profile(yaml).unwrap();
        let declared = HashSet::from(["Exit"]);
        let (domains, _) = Domains::compile(&raw, usize::MAX, &declared);
        assert_eq!(
            domains.route("api.secret.corp.test"),
            &Route::Proxy(Arc::from("Exit"))
        );
        assert_eq!(domains.route("blocked.corp.test"), &Route::Reject);
        assert_eq!(domains.route("git.corp.test"), &Route::Host);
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
