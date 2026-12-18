// SPDX-License-Identifier: GPL-3.0-or-later
//! Compose a VM's private edits with a fresh source document. Never write the source.
use crate::{nodes, profile};
use concord_config::{Map, yaml};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::ffi::{CStr, c_char};
use std::time::{Duration, Instant};

fn document(text: &str) -> Option<Map> {
    let mut doc = yaml::parse_document(text.trim_start_matches('\u{feff}')).ok()?;
    if let Some(lines) = doc.rules {
        doc.root.insert(
            "rules".into(),
            Value::from(lines.iter().collect::<Vec<_>>()),
        );
    }
    Some(doc.root)
}

// User-authored main(config) runs in a fresh interpreter without file, process,
// network, module loading or native bindings. Never load a script from a profile.
fn transform(input: Map, script: &str) -> Option<Map> {
    if script.trim().is_empty() {
        return Some(input);
    }
    let runtime = rquickjs::Runtime::new().ok()?;
    runtime.set_memory_limit(64 * 1024 * 1024);
    runtime.set_max_stack_size(512 * 1024);
    let deadline = Instant::now() + Duration::from_secs(1);
    runtime.set_interrupt_handler(Some(Box::new(move || Instant::now() >= deadline)));
    let context = rquickjs::Context::full(&runtime).ok()?;
    context.with(|ctx| {
        let config = ctx.json_parse(serde_json::to_vec(&input).ok()?).ok()?;
        ctx.eval::<(), _>(script).ok()?;
        let main: rquickjs::Function = ctx.globals().get("main").ok()?;
        let output: rquickjs::Value = main.call((config,)).ok()?;
        let result = ctx.json_stringify(output).ok()??.to_string().ok()?;
        serde_json::from_str(&result).ok()
    })
}

fn merge_map(base: &mut Map, changes: Map) {
    for (key, value) in changes {
        if value.is_null() {
            base.remove(&key);
        } else if let (Some(Value::Object(old)), Value::Object(new)) = (base.get_mut(&key), &value)
        {
            merge_map(old, new.clone());
        } else {
            base.insert(key, value);
        }
    }
}

fn merge_named(base: &mut Map, key: &str, text: &str) -> Option<()> {
    if text.trim().is_empty() {
        return Some(());
    }
    let mut doc = document(text)?;
    if doc.len() != 1 {
        return None;
    }
    let mut items = doc.remove(key)?.as_array()?.clone();
    let mut seen = HashSet::new();
    let item_name = |item: &Value| {
        let map = item.as_object()?;
        if key == "proxies" {
            crate::proxy_str(map, "name")
        } else {
            crate::lenient_str(map, "name")
        }
    };
    for item in &items {
        let name = item_name(item)?;
        if name.trim().is_empty() || !seen.insert(name) {
            return None;
        }
    }
    if let Some(original) = base.remove(key).filter(|v| !v.is_null()) {
        for item in original.as_array()? {
            if !seen.contains(&item_name(item)?) {
                items.push(item.clone());
            }
        }
    }
    items.retain(|item| {
        !item
            .as_object()
            .is_some_and(|map| crate::lenient_bool(map, "remove"))
    });
    base.insert(key.to_string(), Value::Array(items));
    Some(())
}

fn apply(text: &str, edits: &Value) -> Option<Value> {
    let field = |name: &str| edits.get(name).and_then(Value::as_str).unwrap_or("");
    let mut root = transform(document(text)?, field("script"))?;
    if !field("settings").trim().is_empty() {
        let patch = document(field("settings"))?;
        if ["mode", "proxies", "proxy-groups", "rules", "dns"]
            .iter()
            .any(|key| patch.contains_key(*key))
        {
            return None;
        }
        merge_map(&mut root, patch);
    }
    if !field("dns").trim().is_empty() {
        let patch = document(field("dns"))?;
        if patch.len() != 1 || !patch.get("dns")?.is_object() {
            return None;
        }
        merge_map(&mut root, patch);
    }
    merge_named(&mut root, "proxies", field("nodes"))?;
    merge_named(&mut root, "proxy-groups", field("groups"))?;
    let mut rules = edits.get("rules")?.as_array()?.clone();
    for rule in &rules {
        let line = rule.as_str()?;
        if line.contains(['\n', '\r', '\0']) || line.trim().is_empty() {
            return None;
        }
    }
    let original = root.remove("rules")?;
    let original = original.as_array()?;
    if original.is_empty()
        || root
            .get("mode")
            .is_some_and(|m| !m.as_str().is_some_and(|s| s.eq_ignore_ascii_case("rule")))
    {
        return None;
    }
    rules.extend_from_slice(original);
    root.insert("rules".into(), Value::Array(rules));
    let mut yaml = String::new();
    yaml::write_map(&mut yaml, &root);
    let parsed =
        concord_config::load_raw(profile(yaml.as_bytes()).ok()?, &Default::default()).ok()?;
    let targets = parsed
        .groups
        .iter()
        .filter(|g| !g.builtin_global)
        .map(|g| &g.name)
        .chain(parsed.proxies.iter().map(|p| &p.name))
        .collect::<Vec<_>>();
    // A mode change is itself an explicit rule. Never let Concord fall through
    // to a default DIRECT route when a proxy does not support a transport.
    match field("mode") {
        "rule" => {}
        "direct" => {
            root.insert("rules".into(), json!(["MATCH,DIRECT"]));
        }
        "global" => {
            let target = field("target");
            if target.contains([',', '\n', '\r']) || !targets.iter().any(|s| s.as_str() == target) {
                return None;
            }
            root.insert("rules".into(), json!([format!("MATCH,{target}")]));
        }
        _ => return None,
    }
    if field("mode") != "rule" {
        yaml.clear();
        yaml::write_map(&mut yaml, &root);
        nodes::preview(yaml.as_bytes())?;
    }
    // Validate the same post-script DNS policy as startup, without executing any probes.
    let mut settings = match edits.get("protection") {
        Some(value) => {
            crate::protection::Protection::parse(&serde_json::to_vec(value).ok()?).ok()?
        }
        None => Default::default(),
    };
    // This offline transform has no VM identity. The host validates its output
    // under the VM policy, and the live engine checks again before setup.
    settings.source.allow_remote = true;
    let (candidate, policy) = settings.prepare(yaml.as_bytes()).ok()?;
    concord_config::load_raw(candidate, &Default::default()).ok()?;
    Some(json!({
        "text": yaml,
        "targets": targets,
        "dnsTarget": policy.packet.dns_proxy.as_deref(),
        "dnsFollowsMatch": policy.domains.match_proxy.is_some()
    }))
}

/// # Safety
/// Swift supplies readable source bytes and a NUL-terminated JSON object for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_compose(
    bytes: *const u8,
    size: usize,
    edits: *const c_char,
) -> *mut c_char {
    if bytes.is_null() || size == 0 || edits.is_null() {
        return std::ptr::null_mut();
    }
    nodes::response(|| {
        // SAFETY: only owned copies enter the parser thread.
        let (input, options) = unsafe {
            (
                std::slice::from_raw_parts(bytes, size).to_vec(),
                CStr::from_ptr(edits).to_bytes().to_vec(),
            )
        };
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(move || {
                let options = serde_json::from_slice(&options).ok()?;
                apply(std::str::from_utf8(&input).ok()?, &options)
            })
            .ok()?
            .join()
            .ok()?
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    const BASE: &str = "dns:\n  nameserver-policy: {example.org: 127.0.0.1}\nproxies:\n  - {name: A, type: socks5, server: 127.0.0.1, port: 5001}\nrules:\n  - MATCH,A\n";

    #[test]
    fn customizations_preserve_source_policies_and_precede_match() {
        let edits = json!({
            "mode":"rule", "rules":["IP-CIDR,192.0.2.1/32,DIRECT,no-resolve","DOMAIN,example.net,B"],
            "nodes":"proxies:\n  - {name: A, type: socks5, server: 127.0.0.1, port: 5002}",
            "groups":"proxy-groups:\n  - {name: B, type: select, proxies: [A, REJECT]}",
            "dns":"dns:\n  enable: true\n  nameserver: [127.0.0.2]",
            "settings":"sniffer:\n  enable: true",
            "script":"function main(config) { config['unified-delay'] = true; return config }"
        });
        let result = apply(BASE, &edits).unwrap();
        let raw = profile(result["text"].as_str().unwrap().as_bytes()).unwrap();
        assert_eq!(
            raw.rules.iter().collect::<Vec<_>>(),
            [
                "IP-CIDR,192.0.2.1/32,DIRECT,no-resolve",
                "DOMAIN,example.net,B",
                "MATCH,A",
                "MATCH,REJECT"
            ]
        );
        assert_eq!(raw.dns["nameserver-policy"]["example.org"], "127.0.0.1");
        assert_eq!(raw.dns["nameserver"][0], "127.0.0.2");
        assert_eq!(raw.proxies.len(), 1);
        assert_eq!(raw.proxies[0]["port"], 5002);
        assert_eq!(raw.general["unified-delay"], true);
        assert_eq!(raw.sniffer["enable"], true);
        assert_eq!(result["targets"], json!(["B", "A"]));
    }

    #[test]
    fn invalid_edits_are_not_silently_ignored() {
        for change in [
            json!({"rules":["IP-CIDR,bad,DIRECT"]}),
            json!({"rules":["MATCH,missing"]}),
            json!({"mode":"global","target":"missing"}),
            json!({"dns":"rules: []"}),
            json!({"settings":"mode: direct"}),
            json!({"nodes":"proxies: [{name: A, remove: true}]"}),
            json!({"script":"function main(c) { return require('fs') }"}),
            json!({"script":"function main(c) { while (true) {} }"}),
        ] {
            let mut edits = json!({"rules":[],"mode":"rule"});
            edits
                .as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            assert!(apply(BASE, &edits).is_none(), "{edits}");
        }
    }

    #[test]
    fn global_and_direct_are_explicit_rules_with_reject_fallback() {
        for (mode, target) in [("global", "A"), ("direct", "DIRECT")] {
            let out = apply(BASE, &json!({"mode":mode,"target":target,"rules":[]})).unwrap();
            let raw = profile(out["text"].as_str().unwrap().as_bytes()).unwrap();
            assert_eq!(
                raw.rules.iter().collect::<Vec<_>>(),
                [format!("MATCH,{target}"), "MATCH,REJECT".into()]
            );
        }
    }
}
