// SPDX-License-Identifier: GPL-3.0-or-later
//! Bounded, per-engine diagnostics. No disk, URL credentials or host process records.
use crate::{Session, nodes};
use concord_common::LogLevel;
use concord_common::{CoreEvent, EventSink, InboundKind, ResourcePhase};
use concord_engine::Engine;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::ffi::{CStr, c_char};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

#[derive(Default)]
struct History {
    number: u64,
    events: VecDeque<Value>,
    samples: VecDeque<Value>,
}

pub struct Monitor(Mutex<History>, AtomicU8, tokio::sync::Notify);

impl Default for Monitor {
    fn default() -> Self {
        Self(
            Mutex::default(),
            AtomicU8::new(LogLevel::Info as u8),
            Default::default(),
        )
    }
}

fn scrub(text: &str) -> String {
    // The engine may include provider URLs or authorization fields in diagnostics.
    let lower = text.to_ascii_lowercase();
    if [
        "://",
        "authorization",
        "password",
        "token",
        "secret",
        "private-key",
        "bearer ",
        "cookie",
        "@",
    ]
    .iter()
    .any(|s| lower.contains(s))
    {
        return "[redacted]".into();
    }
    text.chars().take(1024).collect()
}

fn timestamp(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

impl EventSink for Monitor {
    fn enabled(&self) -> bool {
        true
    }
    fn wants_connection_counters(&self) -> bool {
        false
    }

    fn publish(&self, event: CoreEvent) {
        let (kind, label, detail, time) = match event {
            CoreEvent::RouteChanged(_) => {
                // Concord publishes under its route lock. Read the new state in
                // the VM control loop only after this callback has returned.
                self.2.notify_one();
                return;
            }
            CoreEvent::Request(r) if r.meta.inbound.kind == InboundKind::Tun => {
                let meta = &r.meta;
                let host = if !meta.host.is_empty() {
                    meta.host.to_string()
                } else if !meta.sniff_host.is_empty() {
                    meta.sniff_host.to_string()
                } else {
                    meta.dst_ip.map(|ip| ip.to_string()).unwrap_or_default()
                };
                let route = r
                    .chains
                    .iter()
                    .rev()
                    .map(|s| s.as_ref())
                    .collect::<Vec<_>>()
                    .join(" → ");
                (
                    "request",
                    format!("{} {}:{}", meta.network.as_str(), host, meta.dst_port),
                    format!(
                        "{} {} · {}{}",
                        r.rule,
                        r.rule_payload,
                        route,
                        if r.failure.get().is_some() {
                            " · ✕"
                        } else {
                            ""
                        }
                    ),
                    r.start,
                )
            }
            CoreEvent::Dns(d) => {
                let result = if d.error.is_empty() {
                    d.answers.join(", ")
                } else {
                    d.error
                };
                (
                    "dns",
                    format!("{} {}", d.qtype, d.domain),
                    format!(
                        "{} · {} ms · {} · {} · {}",
                        d.rcode,
                        d.delay_ms,
                        d.initiator.as_str(),
                        if d.cached {
                            "cache".into()
                        } else {
                            scrub(&d.upstream)
                        },
                        scrub(&result)
                    ),
                    d.time,
                )
            }
            CoreEvent::Log(r) => (
                "log",
                r.level.as_str().to_owned(),
                r.payload,
                SystemTime::now(),
            ),
            CoreEvent::Resource(r) => (
                "log",
                format!("{:?}", r.kind),
                format!(
                    "{} · {}",
                    r.name,
                    match r.phase {
                        ResourcePhase::Updating => "updating",
                        ResourcePhase::Unchanged => "unchanged",
                        ResourcePhase::Updated => "updated",
                        ResourcePhase::Failed(_) => "failed",
                    }
                ),
                SystemTime::now(),
            ),
            _ => return,
        };
        let Ok(mut log) = self.0.lock() else { return };
        log.number += 1;
        let id = log.number;
        if log.events.len() == 1000 {
            log.events.pop_front();
        }
        log.events.push_back(json!({"id":id,"kind":kind,"label":scrub(&label),"detail":scrub(&detail),"time":timestamp(time)}));
    }
}

impl Monitor {
    pub async fn route_changed(&self) {
        self.2.notified().await
    }

    pub fn profile_level(raw: &concord_config::RawConfig) -> LogLevel {
        raw.general
            .get("log-level")
            .and_then(Value::as_str)
            .and_then(LogLevel::parse)
            .unwrap_or_default()
    }

    pub fn set_level(&self, raw: &concord_config::RawConfig) {
        self.update_level(Self::profile_level(raw));
    }

    pub fn update_level(&self, level: LogLevel) {
        self.1.store(level as u8, Ordering::Relaxed);
    }

    pub fn accepts(&self, level: LogLevel) -> bool {
        level as u8 >= self.1.load(Ordering::Relaxed)
    }

    #[cfg(test)]
    pub fn log_text(&self) -> String {
        json!(self.0.lock().unwrap().events).to_string()
    }

    pub async fn sample(&self, engine: &Engine) {
        let mut clock = tokio::time::interval(Duration::from_secs(1));
        clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            clock.tick().await;
            let (up, down) = engine.traffic_total(false);
            if let Ok(mut log) = self.0.lock() {
                if log.samples.len() == 601 {
                    log.samples.pop_front();
                }
                log.samples.push_back(
                    json!({"time":timestamp(SystemTime::now()),"upload":up,"download":down}),
                );
            }
        }
    }

    pub async fn inspect(
        &self,
        engine: &Arc<Engine>,
        subnet: crate::Subnet,
        request: &Value,
    ) -> Option<Value> {
        let name = request.get("name").and_then(Value::as_str).unwrap_or("");
        match request.get("action")?.as_str()? {
            "request" | "dns" | "log" => {
                let log = self.0.lock().ok()?;
                Some(Value::Array(log.events.iter().rev().filter(|r| r["kind"] == request["action"]).cloned().collect()))
            }
            "clear" => {
                let mut log = self.0.lock().ok()?;
                log.events.clear();
                Some(json!(true))
            }
            "stats" => {
                let log = self.0.lock().ok()?;
                let (up,down) = engine.traffic_total(false);
                let (pu,pd) = engine.traffic_total(true);
                Some(json!({"history":log.samples,"upload":up,"download":down,"proxyUpload":pu,"proxyDownload":pd,
                    "active":engine.connections().iter().filter(|c| c.meta.inbound.kind == InboundKind::Tun && !c.is_closed()).count()}))
            }
            "reset" => {
                engine.traffic_reset();
                self.0.lock().ok()?.samples.clear();
                Some(json!(true))
            }
            "rules" => {
                let query = name.to_lowercase();
                let items = engine.rules().into_iter().enumerate().filter_map(|(index,r)| {
                    let line = format!("{} {} → {}",r.kind,r.payload,r.target);
                    if !query.is_empty() && !line.to_lowercase().contains(&query) { return None; }
                    Some(json!({"id":index,"label":line,"detail":format!("✓ {}   × {}",r.hit_count,r.miss_count)}))
                }).collect::<Vec<_>>();
                Some(Value::Array(items))
            }
            "providers" => Some(Value::Array(engine.providers().list().into_iter().enumerate().map(|(i,p)| {
                json!({"id":i,"label":p.name,"kind":p.kind,"detail":format!("{} · {} · {}  {}",p.kind,p.vehicle_type,p.count,p.update_at)})
            }).collect())),
            "update" | "geo" if !engine.packet_tunnel().allows_resource_downloads() => None,
            "update" => {
                if request["kind"] == "Rule" {
                    engine.providers().update_listed_rule(name).await.ok()?;
                } else {
                    engine.providers().update_proxy(name).await.ok()?;
                }
                Some(json!(true))
            }
            "health" => { engine.providers().health_check(name).await.ok()?; Some(json!(true)) }
            "flush" => { engine.clear_dns_cache(); engine.reset_resolver_connections(); Some(json!(true)) }
            "route" => {
                use concord_common::{Address,FlowMeta,InboundInfo,Network};
                let mut inbound = InboundInfo::new(InboundKind::Tun);
                inbound.name = Arc::from("UTM");
                let port = request["kind"].as_str()?.parse::<u16>().ok()?;
                if port == 0 || name.trim().is_empty() {return None;}
                let dst = Address::new(name,port);
                let route = engine.packet_tunnel().explain_flow(concord_tunnel::ExplainFlow {
                    meta:FlowMeta {network:Network::Tcp,inbound,src:(subnet.client,0).into(),dst,dscp:0},
                    dst_ip:None,sniff_host:None,dscp:0,process:None
                }).await.ok()?;
                let chain = route.chain.iter().rev().map(|s|s.as_ref()).collect::<Vec<_>>().join(" → ");
                Some(json!(format!("{} {} → {}   {}",route.rule,route.payload,route.target,chain)))
            }
            "outbound" => {
                let urls = vec!["https://api.ipify.org".to_string(), "https://api64.ipify.org".to_string()];
                let result = engine.probe_outbound_ip(name.to_string(),urls,6000).await;
                if result.error.is_some() {return None;}
                let ip = result.body.trim().parse::<std::net::IpAddr>().ok()?;
                Some(json!(format!("{ip} · {} ms · {}", result.delay, result.chains.join(" → "))))
            }
            "services" => {
                let checks = engine.probe_services(name.to_string(),vec![],6000).await;
                if checks.is_empty() {return None;}
                Some(json!(checks.into_iter().map(|r|format!("{} · {}  {}  {} ms",r.name,r.status,r.region,r.delay)).collect::<Vec<_>>().join("\n")))
            }
            "geo" => { engine.geo_update(name).ok()?; Some(json!(true)) }
            "lookup" => {
                use concord_common::dns_relay::DnsHijack;
                use hickory_proto::op::{Message, Query};
                use hickory_proto::rr::Name;
                let mut query = Message::query();
                query.metadata.recursion_desired = true;
                query.add_query(Query::query(Name::from_utf8(name).ok()?, request["kind"].as_str()?.parse().ok()?));
                let answer = engine.packet_tunnel().live_dns().answer_stream(&query.to_vec().ok()?).await?;
                let q = Message::from_vec(&answer).ok()?;
                let values = q.answers.iter().map(|r| format!("{}   {}   TTL {}", r.name,r.data,r.ttl)).collect::<Vec<_>>();
                Some(json!(format!("RCODE {}   {}",q.metadata.response_code,values.join("\n"))))
            }
            _ => None
        }
    }
}

/// # Safety
/// Both the session and NUL-terminated JSON command must be valid until the call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_monitor(
    session: *const Session,
    command: *const c_char,
) -> *mut c_char {
    if command.is_null() {
        return std::ptr::null_mut();
    }
    nodes::response(std::panic::AssertUnwindSafe(|| {
        // SAFETY: retained by the caller for this call.
        let (session, text) = unsafe { (session.as_ref()?, CStr::from_ptr(command)) };
        session.request(nodes::Request::Monitor(
            serde_json::from_slice(text.to_bytes()).ok()?,
        ))
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use concord_common::{LogLevel, LogRecord};

    #[test]
    fn bounded_log_redacts_provider_secrets() {
        let monitor = Monitor::default();
        for _ in 0..1002 {
            monitor.publish(CoreEvent::Log(LogRecord {
                level: LogLevel::Info,
                payload: "failed fetch https://example.invalid/s/private-id".to_string(),
            }));
        }
        let history = monitor.0.lock().unwrap();
        assert_eq!(history.events.len(), 1000);
        assert_eq!(history.events[0]["id"], 3);
        assert_eq!(history.events[0]["detail"], "[redacted]");
    }
}

// A hosts or fake-IP answer may never visit an upstream resolver. Observe the
// guest-facing answer separately so those queries remain visible too.
pub struct GuestDns {
    pub inner: std::sync::Arc<dyn concord_common::dns_relay::DnsHijack>,
    pub monitor: std::sync::Arc<Monitor>,
}

#[async_trait::async_trait]
impl concord_common::dns_relay::DnsHijack for GuestDns {
    async fn answer(&self, query: &[u8]) -> Option<Vec<u8>> {
        self.resolve(query, false).await
    }
    async fn answer_stream(&self, query: &[u8]) -> Option<Vec<u8>> {
        self.resolve(query, true).await
    }
}

impl GuestDns {
    async fn resolve(&self, query: &[u8], stream: bool) -> Option<Vec<u8>> {
        use hickory_proto::op::Message;
        let start = std::time::Instant::now();
        let result = if stream {
            self.inner.answer_stream(query).await
        } else {
            self.inner.answer(query).await
        };
        if let Ok(request) = Message::from_vec(query)
            && let Some(asked) = request.queries.first()
        {
            let response = result.as_deref().and_then(|b| Message::from_vec(b).ok());
            let answers = response
                .iter()
                .flat_map(|m| m.answers.iter())
                .take(24)
                .map(|r| r.data.to_string())
                .collect();
            self.monitor
                .publish(CoreEvent::Dns(concord_common::DnsRecord {
                    id: 0,
                    domain: asked.name.to_ascii().trim_end_matches('.').to_string(),
                    qtype: asked.query_type.to_string(),
                    initiator: concord_common::Initiator::App,
                    upstream: "VM".to_owned(),
                    cached: false,
                    answers,
                    rcode: response.map_or_else(
                        || "SERVFAIL".to_owned(),
                        |m| m.metadata.response_code.to_string(),
                    ),
                    error: String::new(),
                    delay_ms: start.elapsed().as_millis() as i64,
                    time: SystemTime::now(),
                }));
        }
        result
    }
}
