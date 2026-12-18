use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};

#[cfg(test)]
use concord_common::mesh::NameClaim;
use concord_common::mesh::{
    MeshClaims, NameClaimOutcome, Refused, TAILSCALE, resolve_name_claim, same_name,
};
use concord_common::query_trail::traced;
use concord_common::scripts::RuleScriptRequest;
use concord_common::{
    Address, ConnStep, CoreError, FindProcessMode, FlowMeta, Initiator, IpVersion, LookupIps,
    Network, Outbound, RouteState, TunnelMode,
};
use concord_group::{Resolved, Touch};
use concord_rules::{MatchCtx, RouteProgram, RuleRef, Run, Step};
use rand::seq::IndexedRandom;
use tokio::time::timeout;

use crate::flow::FlowState;
use crate::runtime::{LiveOptions, Runtime};

const DNS_TIMEOUT: Duration = Duration::from_secs(5);

/// A script's own requests go out as the core's, which are not asked, so no rule script
/// waits on a run of itself.
async fn ask_script(flow: &FlowState, state: &RouteState, runtime: &Runtime, name: &str) -> bool {
    if flow.is_inner() {
        return false;
    }
    runtime.scripts.rule(name, &rule_request(flow, state)).await
}

fn rule_request(flow: &FlowState, state: &RouteState) -> RuleScriptRequest {
    let meta = &flow.meta;
    let http = state.http.as_deref();
    let protocol = match (http, meta.network) {
        (Some(http), _) if http.url.starts_with("https:") => "HTTPS",
        (Some(_), _) => "HTTP",
        (None, Network::Udp) => "UDP",
        (None, Network::Tcp) => "TCP",
    };
    let user_agent = http
        .and_then(|http| http.user_agent.as_deref())
        .or(meta.inbound.user_agent.as_deref());
    RuleScriptRequest {
        hostname: state
            .host
            .as_ref()
            .map(ToString::to_string)
            .or_else(|| state.ip.map(|ip| ip.to_string())),
        dest_port: meta.dst.port(),
        protocol,
        source_ip: Some(meta.src.ip()),
        source_port: Some(meta.src.port()),
        listen_port: meta.inbound.addr.map(|addr| addr.port()),
        process_path: state.process.as_ref().map(|process| process.path.clone()),
        user_agent: user_agent.map(str::to_string),
        url: http.map(|http| http.url.to_string()),
        dns_result: state.ip_resolved.then(|| match flow.resolved.is_empty() {
            true => state.ip.into_iter().collect(),
            false => flow.resolved.clone(),
        }),
    }
}

pub(crate) struct MatchedRule {
    pub type_name: Arc<str>,
    pub payload: Arc<str>,
    pub index: Option<u32>,
}

/// What the joined network took the flow for.
pub(crate) enum MeshClaim {
    /// The address dialed and reported.
    Addr(IpAddr),
    /// The name, which only the network may answer.
    Name(Arc<str>),
}

pub(crate) struct Decision {
    pub target: String,
    pub leaf: Arc<dyn Outbound>,
    pub chain: Box<[Arc<str>]>,
    pub provider_chain: Box<[Arc<str>]>,
    pub exit_group: Option<Arc<str>>,
    pub rule: Option<MatchedRule>,
    /// A rule ahead of the deciding one waited for an HTTP request the flow does not carry.
    pub http_pending: bool,
    /// Whether the chain passes through a smart group, worked out once when the flow is routed.
    pub smart: bool,
    pub claim: Option<MeshClaim>,
    pub packet_sig: Option<String>,
}

impl Decision {
    /// Where an attempt for `flow` is aimed once the lookups it already holds are applied.
    pub(crate) fn aim(&self, flow: &FlowState) -> Address {
        self.claimed_target(flow)
            .unwrap_or_else(|| flow.pure_address())
    }

    /// The target the network's claim fixes: the address it took, or the flow's own name when
    /// that is the name it took, kept a name so that only the network answers it.
    pub(crate) fn claimed_target(&self, flow: &FlowState) -> Option<Address> {
        match &self.claim {
            Some(MeshClaim::Addr(ip)) => Some(Address::Socket(SocketAddr::new(*ip, flow.port))),
            Some(MeshClaim::Name(name)) => {
                let host = flow.host.as_ref().filter(|host| same_name(host, name))?;
                Some(Address::Domain(host.clone(), flow.port))
            }
            None => None,
        }
    }

    pub(crate) fn claimed_ip(&self) -> Option<IpAddr> {
        match self.claim {
            Some(MeshClaim::Addr(ip)) => Some(ip),
            _ => None,
        }
    }

    pub(crate) fn claimed_name(&self) -> Option<&str> {
        match &self.claim {
            Some(MeshClaim::Name(name)) => Some(name),
            _ => None,
        }
    }

    fn of(
        runtime: &Runtime,
        flow: &FlowMeta,
        target: &str,
        resolved: Resolved,
        rule: Option<MatchedRule>,
    ) -> io::Result<Self> {
        let host_ips = |addr: &str| {
            let host = crate::tcp::server_host(addr);
            if host.is_empty() || host.parse::<IpAddr>().is_ok() {
                return String::new();
            }
            match runtime.dns.hosts().search(&host, false) {
                (Some(hv), _) if !hv.is_domain => format!("{:?}", hv.ips),
                (Some(hv), _) => format!("domain:{:?}", hv.domain),
                _ => String::new(),
            }
        };
        match resolved {
            Resolved::Route {
                leaf,
                chain,
                provider_chain,
                exit_group,
                ..
            } => {
                let packet_sig = Some(runtime.outbounds.resolved_signature(
                    leaf.info(),
                    exit_group.as_deref(),
                    flow,
                    &host_ips,
                ));
                Ok(Decision {
                    target: target.to_string(),
                    smart: runtime.outbounds.has_smart(&chain),
                    leaf,
                    chain,
                    provider_chain,
                    exit_group,
                    rule,
                    http_pending: false,
                    claim: None,
                    packet_sig,
                })
            }
            Resolved::Rematch(leaf) => {
                let info = leaf.info();
                let provider = info.provider.clone().unwrap_or_else(|| Arc::from(""));
                let chain: Box<[Arc<str>]> = Box::new([info.name.clone()]);
                let packet_sig =
                    Some(runtime.outbounds.resolved_signature(info, None, flow, &host_ips));
                Ok(Decision {
                    target: target.to_string(),
                    provider_chain: Box::new([provider]),
                    leaf,
                    chain,
                    exit_group: None,
                    rule,
                    http_pending: false,
                    smart: false,
                    claim: None,
                    packet_sig,
                })
            }
            Resolved::Rejected(reason) => Err(CoreError::Rejected(reason.to_string()).into()),
            Resolved::Pass | Resolved::PassRule | Resolved::Unknown => {
                Err(CoreError::UnknownNode(target.to_string()).into())
            }
        }
    }

    pub(crate) fn pending(mut self, http_pending: bool) -> Self {
        self.http_pending = http_pending;
        self
    }

    /// `exitName`: a load balancer is the exit, since it spreads connections without
    /// the route moving.
    pub fn exit_name(&self) -> String {
        match &self.exit_group {
            Some(group) => concord_group::load_balancer_exit(group),
            None => concord_group::node_exit(self.leaf.info()),
        }
    }

    pub fn packet_signature(&self) -> String {
        if let Some(sig) = &self.packet_sig {
            return sig.clone();
        }
        let exit = self.exit_name();
        match &self.exit_group {
            Some(_) => exit,
            None => {
                let info = self.leaf.info();
                format!("{exit}\0{:?}\0{}", info.kind, info.addr)
            }
        }
    }

    /// Mihomo's `Chains.String`: the outermost name with the exit in brackets.
    pub fn chain_text(&self) -> String {
        match (self.chain.first(), self.chain.last()) {
            (None, _) | (_, None) => String::new(),
            (Some(exit), Some(_)) if self.chain.len() == 1 => exit.to_string(),
            (Some(exit), Some(outer)) => format!("{outer}[{exit}]"),
        }
    }

    pub fn dial_label(&self) -> String {
        match &self.rule {
            Some(rule) => format!(
                "{} (match {}/{})",
                self.target, rule.type_name, rule.payload
            ),
            None => self.target.clone(),
        }
    }

    pub fn match_text(&self, flow: &FlowState, live: &LiveOptions) -> String {
        let source = flow.source_detail();
        let remote = flow.remote_text();
        let network = flow.network_name();
        let chain = self.chain_text();
        if flow.special_proxy.is_some() {
            return format!("[{network}] {source} --> {remote} using {chain}");
        }
        match (&self.rule, live.mode) {
            (Some(rule), _) if rule.payload.is_empty() => {
                format!(
                    "[{network}] {source} --> {remote} match {} using {chain}",
                    rule.type_name
                )
            }
            (Some(rule), _) => format!(
                "[{network}] {source} --> {remote} match {}({}) using {chain}",
                rule.type_name, rule.payload
            ),
            (None, TunnelMode::Global) => {
                format!("[{network}] {source} --> {remote} using GLOBAL")
            }
            (None, TunnelMode::Direct) => {
                format!("[{network}] {source} --> {remote} using DIRECT")
            }
            (None, TunnelMode::Rule) => {
                format!("[{network}] {source} --> {remote} doesn't match any rule using {chain}")
            }
        }
    }
}

pub(crate) async fn lookup_process(flow: &mut FlowState, runtime: &Runtime) {
    if flow.process_looked_up {
        return;
    }
    flow.process_looked_up = true;
    let key = flow.owner_key();
    if let Some(known) = runtime.owner_cache.get(&key, Instant::now()) {
        flow.process = known;
        return;
    }
    flow.process = runtime.platform.find_owner(&key).await.map(Arc::new);
    runtime
        .owner_cache
        .put(key, flow.process.clone(), Instant::now());
}

/// True when `ip` targets loopback, link-local/metadata, multicast, unspecified,
/// Fake-IP benchmarking space, the host's own network interfaces, or an IPv6
/// transition address (NAT64, 6to4, Teredo, ISATAP, IPv4-mapped) wrapping a
/// forbidden or private IPv4 address.
pub(crate) fn unwrap_transition_v4(v6: std::net::Ipv6Addr) -> Option<(std::net::Ipv4Addr, bool)> {
    use std::net::Ipv4Addr;
    if let Some(v4) = v6.to_ipv4_mapped() {
        return Some((v4, false));
    }
    let [s0, s1, s2, s3, s4, s5, s6, s7] = v6.segments();
    if [s0, s1, s2, s3, s4, s5] == [0, 0, 0, 0, 0xffff, 0] {
        return Some((Ipv4Addr::from((u32::from(s6) << 16) | u32::from(s7)), true));
    }
    if [s0, s1, s2, s3, s4, s5] == [0; 6] && (s6 != 0 || s7 > 1) {
        return Some((Ipv4Addr::from((u32::from(s6) << 16) | u32::from(s7)), true));
    }
    if s0 == 0x0064 && s1 == 0xff9b && [s2, s3, s4, s5] == [0; 4] {
        return Some((Ipv4Addr::from((u32::from(s6) << 16) | u32::from(s7)), true));
    }
    if s0 == 0x2002 {
        return Some((Ipv4Addr::from((u32::from(s1) << 16) | u32::from(s2)), true));
    }
    if s0 == 0x2001 && s1 == 0x0000 {
        let raw = ((u32::from(s6) << 16) | u32::from(s7)) ^ 0xffff_ffff;
        return Some((Ipv4Addr::from(raw), true));
    }
    if (s4 & 0xfdff) == 0 && s5 == 0x5efe {
        return Some((Ipv4Addr::from((u32::from(s6) << 16) | u32::from(s7)), true));
    }
    None
}

pub(crate) fn unwrap_ip4p_v4(v6: std::net::Ipv6Addr) -> Option<std::net::Ipv4Addr> {
    let [s0, s1, _, _, _, _, s6, s7] = v6.segments();
    (s0 == 0x2001 && s1 == 0x0000)
        .then(|| std::net::Ipv4Addr::from((u32::from(s6) << 16) | u32::from(s7)))
}

pub(crate) fn is_https_resolver_ip(policy: & crate::PacketPolicy, ip: std::net::IpAddr) -> bool {
    let canonical = ip.to_canonical();
    if policy.https_resolvers.contains(&canonical.to_string()) {
        return true;
    }
    if let std::net::IpAddr::V6(v6) = canonical {
        if let Some((v4, _)) = unwrap_transition_v4(v6)
            && policy.https_resolvers.contains(&v4.to_string())
        {
            return true;
        }
        if let Some(v4) = unwrap_ip4p_v4(v6)
            && policy.https_resolvers.contains(&v4.to_string())
        {
            return true;
        }
    }
    false
}

pub fn is_forbidden_direct_ip(ip: std::net::IpAddr) -> bool {
    is_forbidden_direct_ip_with(ip, false)
}

pub(crate) fn is_forbidden_direct_ip_with(ip: std::net::IpAddr, allow_loopback: bool) -> bool {
    use std::net::{IpAddr, Ipv4Addr};
    fn forbidden_v4(v4: Ipv4Addr, allow_loopback: bool) -> bool {
        let [o0, o1, _, _] = v4.octets();
        (!allow_loopback && v4.is_loopback())
            || v4.is_unspecified()
            || v4.is_broadcast()
            || v4.is_multicast()
            || v4.is_link_local()
            || o0 == 0
            || o0 >= 240
            || (o0 == 198 && (o1 & 0xfe) == 18)
    }
    fn private_or_cgnat_v4(v4: Ipv4Addr) -> bool {
        let [o0, o1, _, _] = v4.octets();
        v4.is_private() || (o0 == 100 && (o1 & 0xc0) == 64)
    }
    let own_addrs = concord_platform::interface_addrs();
    let is_own_ip = |candidate: IpAddr| {
        own_addrs
            .iter()
            .any(|own| own.to_canonical() == candidate)
    };
    let canonical = match ip {
        IpAddr::V6(v6) => {
            let [s0, s1, s2, s3, s4, s5, _, _] = v6.segments();
            // RFC 8215 local-use NAT64 (64:ff9b:1::/48) and non-/96 RFC 6052 layouts.
            if s0 == 0x0064 && s1 == 0xff9b && [s2, s3, s4, s5] != [0; 4] {
                return true;
            }
            if let Some(ip4p_v4) = unwrap_ip4p_v4(v6)
                && (forbidden_v4(ip4p_v4, false)
                    || private_or_cgnat_v4(ip4p_v4)
                    || is_own_ip(IpAddr::V4(ip4p_v4)))
            {
                return true;
            }
            match unwrap_transition_v4(v6) {
                Some((v4, tunnelled)) => {
                    if forbidden_v4(v4, allow_loopback && !tunnelled)
                        || (tunnelled && private_or_cgnat_v4(v4))
                    {
                        return true;
                    }
                    IpAddr::V4(v4)
                }
                None => {
                    if (!allow_loopback && v6.is_loopback())
                        || v6.is_unspecified()
                        || v6.is_multicast()
                        || v6.is_unicast_link_local()
                    {
                        return true;
                    }
                    IpAddr::V6(v6)
                }
            }
        }
        IpAddr::V4(v4) => {
            if forbidden_v4(v4, allow_loopback) {
                return true;
            }
            IpAddr::V4(v4)
        }
    };
    if allow_loopback && canonical.is_loopback() {
        return false;
    }
    is_own_ip(canonical)
}

fn is_explicit_direct(decision: &Decision) -> bool {
    decision.rule.is_some()
        && decision.target == "DIRECT"
        && decision.chain.len() == 1
        && decision.provider_chain.iter().all(|p| p.is_empty())
        && decision.exit_group.is_none()
        && decision.leaf.info().name.as_ref() == "DIRECT"
}

/// Evaluate the resolved outbound, including nested groups, aliases and Smart
/// retries. Only VM packets and the protected resolver are subject to this veto.
pub(crate) fn enforce_packet_policy(
    runtime: &Runtime,
    flow: &FlowState,
    decision: &Decision,
) -> io::Result<()> {
    let policy = &runtime.upstreams.policy;
    if !decision.leaf.info().kind.is_direct() {
        return Ok(());
    }
    let protected = match flow.meta.inbound.kind {
        concord_common::InboundKind::Tun => {
            let explicit_direct = is_explicit_direct(decision);
            let port = flow.meta.dst.port();
            let unpacked_fake = flow.meta.dst.ip().is_some_and(|ip| {
                matches!(
                    flow.dns_mode,
                    Some(concord_common::DnsMode::FakeIp | concord_common::DnsMode::Hosts)
                ) && runtime.dns.is_fake_ip(ip)
            });
            let raw_ip = (!unpacked_fake).then(|| flow.meta.dst.ip()).flatten();
            let resolver = |name: &str| {
                let host = name.trim_end_matches('.').to_ascii_lowercase();
                if policy.https_resolvers.contains(&host) {
                    return true;
                }
                if host.parse::<std::net::IpAddr>().is_err() {
                    let mut rest = host.as_str();
                    while let Some((_, parent)) = rest.split_once('.') {
                        if policy.https_resolvers.contains(parent) {
                            return true;
                        }
                        rest = parent;
                    }
                }
                false
            };
            let doh = port == 443
                && policy.guard_dns
                && (flow.meta.dst.domain().is_some_and(resolver)
                    || flow.host.as_deref().is_some_and(resolver)
                    || flow.revoked_reverse_host.as_deref().is_some_and(resolver)
                    || flow.sniff_host.as_deref().is_some_and(resolver)
                    || raw_ip.is_some_and(|ip| is_https_resolver_ip(policy, ip))
                    || (flow.dst_ip != raw_ip
                        && flow
                            .dst_ip
                            .is_some_and(|ip| is_https_resolver_ip(policy, ip))));
            let bad_direct_ip = |ip: std::net::IpAddr| {
                is_forbidden_direct_ip_with(ip, policy.allow_loopback_direct)
                    || runtime.dns.is_fake_ip(ip)
            };
            (policy.guard_direct_host && !explicit_direct)
                || (policy.guard_webrtc
                    && (flow.meta.network == Network::Udp
                        || matches!(port, 3478 | 5349 | 19302..=19309)))
                || (policy.guard_dns && matches!(port, 53 | 853 | 784 | 8853))
                || doh
                || (policy.guard_direct_host
                    && (raw_ip.is_some_and(bad_direct_ip)
                        || (flow.dst_ip != raw_ip && flow.dst_ip.is_some_and(bad_direct_ip))))
        }
        concord_common::InboundKind::Inner => flow.special_proxy.as_deref().is_some_and(|name| {
            policy.dns_proxy.as_deref() == Some(name) || policy.dns_routes.contains(name)
        }),
        _ => false,
    };
    if protected {
        return Err(CoreError::Rejected("direct egress blocked by packet policy".into()).into());
    }
    Ok(())
}

pub(crate) async fn route(
    flow: &mut FlowState,
    runtime: &Runtime,
    live: &LiveOptions,
    touch: Touch,
) -> io::Result<Decision> {
    let mut precomputed = None;
    if flow.reverse_host_direct_revoked
        && flow.meta.inbound.kind == concord_common::InboundKind::Tun
        && runtime.upstreams.policy.guard_direct_host
        && flow.sniff_host.is_none()
        && flow.meta.dst.domain().is_none()
    {
        // Unexpired reverse mappings retain protective restrictions (PROXY, REJECT, group->DIRECT
        // fail-closed, and DoH guards) across node switches and DNS cache flushes, while revoking
        // any domain-based explicit DIRECT whitelist grant until the domain is resolved again.
        let mut probe = flow.clone();
        let probed = decide(&mut probe, runtime, live, Touch::No).await;
        if probed.as_ref().is_ok_and(is_explicit_direct) {
            flow.revoked_reverse_host = flow.host.take();
            flow.reverse_host_direct_revoked = false;
            flow.dns_mode = None;
            flow.ip_resolved = false;
            flow.dns_queries.clear();
            flow.dst_ip = match &flow.meta.dst {
                concord_common::Address::Socket(addr) => {
                    Some(concord_common::addr::unmap(addr.ip()))
                }
                concord_common::Address::Domain(text, _) => text
                    .split_once('%')
                    .map_or(text.as_str(), |(ip, _)| ip)
                    .parse()
                    .ok()
                    .map(concord_common::addr::unmap),
            };
        } else if touch == Touch::No {
            *flow = probe;
            precomputed = Some(probed);
        }
    }
    let decided = match precomputed {
        Some(result) => result,
        None => decide(flow, runtime, live, touch).await,
    };
    if let Ok(decision) = &decided {
        // Port zero is also used by the host's read-only echo route check.
        // All real dials, including port zero, are checked again by prepare.
        if touch == Touch::Yes || flow.meta.dst.port() != 0 {
            enforce_packet_policy(runtime, flow, decision)?;
        }
        flow.timing.mark(ConnStep::Routed);
    }
    decided
}

/// `resolveMetadata` and `match`, with the walk through groups and rules made an
/// explicit loop.
async fn decide(
    flow: &mut FlowState,
    runtime: &Runtime,
    live: &LiveOptions,
    touch: Touch,
) -> io::Result<Decision> {
    let host_key = flow.host.clone();
    let host_key = host_key.as_deref();
    if let Some(name) = flow.special_proxy.clone() {
        return resolve_named(runtime, flow, host_key, touch, &name);
    }

    if let Some(host) = host_key
        && let (Some(node), true) = runtime.dns.hosts().search(host, false)
    {
        flow.dst_ip = node.rand_ip();
        flow.ip_resolved = true;
    }

    match live.find_process_mode {
        FindProcessMode::Always => lookup_process(flow, runtime).await,
        FindProcessMode::Strict => {}
        FindProcessMode::Off => flow.process_looked_up = true,
    }

    if let Some(mesh) = runtime.mesh_for(flow) {
        if let Some(host) = flow.rule_host()
            && let Some(owner) = route_mesh_name(host, mesh).await?
        {
            let mut decision = mesh_decision(flow, runtime, host_key, touch, owner.clone())?;
            decision.claim = Some(MeshClaim::Name(owner));
            return Ok(decision);
        }
        if let Some((ip, owner)) = held_ip(flow, mesh) {
            return take_ip(flow, runtime, host_key, touch, ip, owner);
        }
    }

    match live.mode {
        TunnelMode::Direct => return resolve_named(runtime, flow, host_key, touch, "DIRECT"),
        TunnelMode::Global => return resolve_named(runtime, flow, host_key, touch, "GLOBAL"),
        TunnelMode::Rule => {}
    }

    match_rules(flow, runtime, touch, host_key).await
}

async fn route_mesh_name(host: &str, mesh: &dyn MeshClaims) -> io::Result<Option<Arc<str>>> {
    match resolve_name_claim(mesh, host, DNS_TIMEOUT).await {
        // T4 (§13.7 ⑨): a tailnet name that stays Unsettled/Guarded past DNS_TIMEOUT routes to
        // TAILSCALE (fail-closed) rather than leaking to DIRECT/MATCH.
        NameClaimOutcome::Claimed | NameClaimOutcome::TimedOut => Ok(Some(Arc::from(host))),
        NameClaimOutcome::Withdrawn => Err(Refused::error(
            io::ErrorKind::NotConnected,
            "tailnet claim was withdrawn during handover",
        )),
        NameClaimOutcome::NotMine => Ok(None),
    }
}

/// The peer or route that holds the flow's address. A flow with only a name outside the
/// network is not looked up for it: the rules' lookup, or the answer a DIRECT attempt is sent
/// to (`target::prepare`), is judged instead.
fn held_ip(flow: &FlowState, mesh: &dyn MeshClaims) -> Option<(IpAddr, Arc<str>)> {
    let ip = flow.dst_ip?;
    Some((ip, mesh.addr(ip)?))
}

/// The accepted subnet route that holds the address the rules looked up; a peer's stays theirs.
fn routed_ip(flow: &FlowState, mesh: &dyn MeshClaims) -> Option<(IpAddr, Arc<str>)> {
    let ip = flow.dst_ip?;
    Some((ip, mesh.subnet(ip)?))
}

/// The joined network takes the flow for `ip`, which `owner` holds: the flow keeps its name,
/// and the decision's claim is the address dialed and reported.
pub(crate) fn take_ip(
    flow: &FlowState,
    runtime: &Runtime,
    host_key: Option<&str>,
    touch: Touch,
    ip: IpAddr,
    owner: Arc<str>,
) -> io::Result<Decision> {
    let mut decision = mesh_decision(flow, runtime, host_key, touch, owner)?;
    decision.claim = Some(MeshClaim::Addr(ip));
    Ok(decision)
}

fn mesh_decision(
    flow: &FlowState,
    runtime: &Runtime,
    host_key: Option<&str>,
    touch: Touch,
    owner: Arc<str>,
) -> io::Result<Decision> {
    let resolved = runtime
        .outbounds
        .resolve(TAILSCALE, &flow.meta, host_key, touch);
    let rule = MatchedRule {
        type_name: Arc::from("Tailscale"),
        payload: owner,
        index: None,
    };
    Decision::of(runtime, &flow.meta, TAILSCALE, resolved, Some(rule))
}

fn resolve_named(
    runtime: &Runtime,
    flow: &FlowState,
    host_key: Option<&str>,
    touch: Touch,
    name: &str,
) -> io::Result<Decision> {
    let resolved = runtime.outbounds.resolve(name, &flow.meta, host_key, touch);
    Decision::of(runtime, &flow.meta, name, resolved, None)
}

async fn match_rules(
    flow: &mut FlowState,
    runtime: &Runtime,
    touch: Touch,
    host_key: Option<&str>,
) -> io::Result<Decision> {
    let mut run = if touch == Touch::Yes {
        runtime.program.start()
    } else {
        runtime.program.start_uncounted()
    };
    let decision = walk_rules(&mut run, flow, runtime, touch, host_key).await;
    let (observed, http_pending) = run.finish();
    flow.observed = observed;
    decision.map(|decision| decision.pending(http_pending))
}

async fn walk_rules<'a>(
    run: &mut Run<'a>,
    flow: &mut FlowState,
    runtime: &'a Runtime,
    touch: Touch,
    host_key: Option<&str>,
) -> io::Result<Decision> {
    let ctx = MatchCtx {
        geo: &runtime.geo,
        dscp: flow.dscp,
    };
    let mut state = flow.route_state();
    if state.special_rules.is_some() {
        run.restart(state.special_rules.as_deref());
    }
    let mut rematch_chain = Vec::new();
    loop {
        match run.step(&flow.meta, &state, &ctx) {
            Step::Done => {
                return resolve_named(runtime, flow, host_key, touch, "DIRECT");
            }
            Step::NeedIp => {
                resolve_rule_ip(flow, runtime).await;
                state.ip = flow.dst_ip;
                state.ip_resolved = true;
                let mesh = runtime.mesh_for(flow);
                if let Some((ip, owner)) = mesh.and_then(|mesh| routed_ip(flow, mesh)) {
                    return take_ip(flow, runtime, host_key, touch, ip, owner);
                }
            }
            Step::NeedProcess => {
                lookup_process(flow, runtime).await;
                state.process = flow.process.clone();
                state.process_looked_up = true;
            }
            Step::NeedScript { id, name } => {
                let matched = ask_script(flow, &state, runtime, name).await;
                state.scripts.push((id, matched));
            }
            Step::Candidate { target, rule } => {
                // A route that is taken is walked again below when the walk counts, so the
                // chains of this one would be dropped.
                let look = |name: &str| match touch {
                    Touch::Yes => runtime.outbounds.preview(name, &flow.meta, host_key),
                    Touch::No => runtime
                        .outbounds
                        .resolve(name, &flow.meta, host_key, Touch::No),
                };
                let (target, candidate) = match look(target) {
                    Resolved::Rematch(leaf) => {
                        if rematch(flow, &mut state, leaf.as_ref(), &mut rematch_chain) {
                            run.restart(state.special_rules.as_deref());
                            continue;
                        }
                        let name = leaf.info().name.clone();
                        let matched = matched_rule(&runtime.program, rule);
                        return Decision::of(
                            runtime,
                            &flow.meta,
                            &name,
                            Resolved::Rematch(leaf),
                            Some(matched),
                        );
                    }
                    Resolved::Unknown | Resolved::Pass => {
                        run.skip();
                        continue;
                    }
                    Resolved::PassRule if run.in_sub_rule() => {
                        run.skip_pass_rule();
                        continue;
                    }
                    Resolved::PassRule => ("REJECT", look("REJECT")),
                    Resolved::Route { udp: false, .. } if flow.meta.network == Network::Udp => {
                        if runtime.upstreams.policy.guard_webrtc
                            && flow.meta.inbound.kind == concord_common::InboundKind::Tun
                        {
                            return Err(
                                CoreError::Rejected("selected route lacks UDP".into()).into()
                            );
                        }
                        run.skip();
                        continue;
                    }
                    candidate => (target, candidate),
                };
                let resolved = if touch == Touch::Yes && matches!(candidate, Resolved::Route { .. })
                {
                    runtime
                        .outbounds
                        .resolve(target, &flow.meta, host_key, touch)
                } else {
                    candidate
                };
                let matched = matched_rule(&runtime.program, rule);
                return Decision::of(runtime, &flow.meta, target, resolved, Some(matched));
            }
        }
    }
}

fn matched_rule(program: &RouteProgram, rule: RuleRef) -> MatchedRule {
    MatchedRule {
        type_name: program.shared_type_name(rule),
        payload: Arc::from(program.rule_at(rule).payload),
        index: rule.main_index(),
    }
}

fn rematch(
    flow: &mut FlowState,
    state: &mut concord_common::RouteState,
    leaf: &dyn Outbound,
    chain: &mut Vec<Arc<str>>,
) -> bool {
    let Some(update) = leaf.rematch() else {
        return false;
    };
    let cycle = chain.contains(&leaf.info().name);
    if let Some(name) = &update.name {
        state.rematch_name = Some(name.clone());
        flow.rematch_name = Some(name.clone());
    }
    if let Some(sub_rule) = &update.sub_rule {
        state.special_rules = Some(sub_rule.clone());
        flow.special_rules = Some(sub_rule.clone());
    }
    if cycle {
        tracing::warn!("[Rule] rematch cycle detected on {}", leaf.info().name);
        false
    } else {
        chain.push(leaf.info().name.clone());
        true
    }
}

fn pick_ip(ips: &LookupIps) -> Option<IpAddr> {
    let pool = if ips.v4.is_empty() { &ips.v6 } else { &ips.v4 };
    pool.choose(&mut rand::rng()).copied()
}

fn every(ips: &LookupIps) -> impl Iterator<Item = IpAddr> + '_ {
    ips.v4.iter().chain(&ips.v6).copied()
}

async fn resolve_rule_ip(flow: &mut FlowState, runtime: &Runtime) {
    flow.ip_resolved = true;
    let Some(host) = flow.host.clone() else {
        return;
    };
    flow.timing.mark(ConnStep::DnsStart);
    let lookup = runtime.dns_lookup(flow, &host, IpVersion::Dual, Initiator::Rule);
    let (found, queries) = traced(timeout(DNS_TIMEOUT, lookup)).await;
    flow.timing.mark(ConnStep::DnsEnd);
    flow.note_queries(queries);
    match found {
        Ok(Ok(ips)) => {
            flow.dst_ip = pick_ip(&ips);
            flow.resolved = every(&ips).collect();
        }
        Ok(Err(err)) => tracing::debug!("[DNS] resolve {host} error: {err}"),
        Err(_) => tracing::debug!("[DNS] resolve {host} error: timeout"),
    }
    if let Some(ip) = flow.dst_ip {
        tracing::debug!("[DNS] {host} --> {ip}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn forwarded_udp_rule_lookup_preserves_a_subnet_claim() {
        use crate::udp::tests::{
            inner,
            lifecycle::{joined_runtime, named_state},
        };
        let (tunnel, inner) = inner();
        let runtime = joined_runtime(
            &tunnel,
            &inner,
            true,
            "hosts: {sub.test: 100.64.0.9}\nrules: ['IP-CIDR,100.64.0.0/10,DIRECT']",
        );
        let mut flow = named_state();
        let mut decision = match_rules(&mut flow, &runtime, Touch::No, Some("sub.test"))
            .await
            .unwrap();
        assert!(flow.ip_resolved);
        assert_eq!(decision.claimed_ip(), Some("100.64.0.9".parse().unwrap()));
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(10);
        let (target, _) = crate::target::datagram_target(&runtime, &flow, &mut decision, deadline)
            .await
            .unwrap();
        assert!(!target.exit);
    }

    #[test]
    fn a_rule_script_reads_every_address_the_rules_resolved() {
        let meta = concord_common::FlowMeta {
            dscp: 0,
            network: Network::Tcp,
            inbound: concord_common::InboundInfo::new(concord_common::InboundKind::Socks5),
            src: "10.0.0.1:1000".parse().unwrap(),
            dst: concord_common::Address::new("a.example", 443),
        };
        let mut flow = FlowState::new(meta);
        flow.ip_resolved = true;
        flow.dst_ip = Some("1.1.1.1".parse().unwrap());
        let only = rule_request(&flow, &flow.route_state());
        assert_eq!(only.dns_result, Some(vec!["1.1.1.1".parse().unwrap()]));
        flow.resolved = ["2.2.2.2", "1.1.1.1", "2001:db8::1"]
            .map(|ip| ip.parse().unwrap())
            .to_vec();
        let every = rule_request(&flow, &flow.route_state());
        assert_eq!(every.dns_result.as_deref(), Some(&flow.resolved[..]));
    }

    #[test]
    fn a_v4_answer_wins_over_v6_and_v6_is_the_fallback() {
        let v4: Vec<IpAddr> = ["1.1.1.1", "2.2.2.2"]
            .map(|ip| ip.parse().unwrap())
            .to_vec();
        let v6: Vec<IpAddr> = vec!["2001:db8::1".parse().unwrap()];
        let both = LookupIps {
            v4: v4.clone(),
            v6: v6.clone(),
        };
        let mut seen = std::collections::HashSet::new();
        for _ in 0..200 {
            let ip = pick_ip(&both).unwrap();
            assert!(v4.contains(&ip));
            seen.insert(ip);
        }
        assert_eq!(seen.len(), 2);
        let only_v6 = LookupIps { v4: Vec::new(), v6 };
        assert_eq!(pick_ip(&only_v6), Some("2001:db8::1".parse().unwrap()));
        assert_eq!(pick_ip(&LookupIps::default()), None);
    }

    struct StuckUnsettledMesh;

    #[async_trait::async_trait]
    impl MeshClaims for StuckUnsettledMesh {
        fn name(&self, host: &str) -> NameClaim {
            if host.ends_with(".corp.example") {
                NameClaim::Unsettled
            } else {
                NameClaim::No
            }
        }

        fn addr(&self, _ip: IpAddr) -> Option<Arc<str>> {
            None
        }

        fn subnet(&self, _ip: IpAddr) -> Option<Arc<str>> {
            None
        }

        fn has_subnets(&self) -> bool {
            false
        }

        async fn settled(&self) {
            std::future::pending::<()>().await;
        }

        async fn answer(&self, _host: &str, _query: &[u8]) -> io::Result<Vec<u8>> {
            Err(io::Error::from(io::ErrorKind::NotConnected))
        }
    }

    #[tokio::test(start_paused = true)]
    async fn unsettled_name_past_dns_timeout_remains_claimed_t4() {
        let mesh = StuckUnsettledMesh;
        assert_eq!(
            route_mesh_name("db.corp.example", &mesh).await.unwrap(),
            Some(Arc::from("db.corp.example")),
            "T4: name still Unsettled after DNS_TIMEOUT must remain claimed for TAILSCALE"
        );
        assert_eq!(
            route_mesh_name("public.example", &mesh).await.unwrap(),
            None
        );
    }
}
