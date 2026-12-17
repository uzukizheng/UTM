// SPDX-License-Identifier: GPL-3.0-or-later
//! Profile provenance is supplied by the VM host, never by configuration data.
use concord_config::{Cond, RawConfig, parse_rule, rule::parse_entry};
use serde_json::Value;

use crate::{INVALID_PROFILE, LOCAL_ONLY};

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
#[repr(C)]
pub struct Source {
    pub trusted_rules: usize,
    pub allow_remote: bool,
    pub subscription: bool,
}

fn needs_database(condition: &Cond) -> bool {
    let mut needs = false;
    condition.walk(&mut |item| {
        needs |= match item {
            Cond::GeoSite(_) | Cond::IpAsn(_) | Cond::SrcIpAsn(_) => true,
            // LAN uses the core's built-in address ranges.
            Cond::GeoIp(name) | Cond::SrcGeoIp(name) => !name
                .strip_prefix('!')
                .unwrap_or(name)
                .eq_ignore_ascii_case("lan"),
            _ => false,
        }
    });
    needs
}

fn uses_geosite(text: &str) -> bool {
    text.trim()
        .get(..8)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("geosite:"))
}

impl Source {
    pub fn validate(&self, raw: &RawConfig) -> Result<(), i32> {
        if self.allow_remote {
            return Ok(());
        }
        if self.subscription
            || raw
                .proxy_providers
                .values()
                .chain(raw.rule_providers.values())
                .any(|p| crate::field(p, "type").and_then(Value::as_str) != Some("inline"))
        {
            return Err(LOCAL_ONLY);
        }
        // Geo rules can start an implicit first-use download even when periodic
        // updates are off. Check the parsed conditions, including logical rules.
        for line in raw
            .rules
            .iter()
            .chain(raw.sub_rules.values().flatten().map(String::as_str))
        {
            let rule = parse_rule(line).map_err(|_| INVALID_PROFILE)?;
            if needs_database(&rule.cond) {
                return Err(LOCAL_ONLY);
            }
        }
        for provider in raw.rule_providers.values() {
            let behavior = crate::field(provider, "behavior")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim();
            if (behavior.is_empty() || behavior.eq_ignore_ascii_case("classical"))
                && let Some(lines) = crate::field(provider, "payload").and_then(Value::as_array)
            {
                for line in lines.iter().filter_map(Value::as_str) {
                    if parse_entry(line).is_ok_and(|rule| needs_database(&rule.cond)) {
                        return Err(LOCAL_ONLY);
                    }
                }
            }
        }
        let dns = &raw.dns;
        for key in ["nameserver-policy", "proxy-server-nameserver-policy"] {
            if crate::field(dns, key)
                .and_then(Value::as_object)
                .is_some_and(|map| map.keys().any(|name| uses_geosite(name)))
            {
                return Err(LOCAL_ONLY);
            }
        }
        if let Some(filter) = crate::field(dns, "fake-ip-filter").and_then(Value::as_array)
            && filter.iter().filter_map(Value::as_str).any(|s| {
                uses_geosite(s) || parse_rule(s).is_ok_and(|rule| needs_database(&rule.cond))
            })
        {
            return Err(LOCAL_ONLY);
        }
        if let Some(filter) = crate::field(dns, "fallback-filter").and_then(Value::as_object)
            && (crate::field(filter, "geoip") == Some(&Value::Bool(true))
                || crate::field(filter, "geosite")
                    .and_then(Value::as_array)
                    .is_some_and(|v| !v.is_empty()))
        {
            return Err(LOCAL_ONLY);
        }
        Ok(())
    }
}

/// Check a local editor or backup candidate without starting an engine.
/// # Safety
/// The caller lends a readable profile buffer until this call returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn utm_flclash_check_local(bytes: *const u8, size: usize) -> i32 {
    if bytes.is_null() || size == 0 {
        return INVALID_PROFILE;
    }
    std::panic::catch_unwind(|| {
        // SAFETY: copy the input before handing it to the parser thread.
        let input = unsafe { std::slice::from_raw_parts(bytes, size) }.to_vec();
        std::thread::Builder::new()
            .stack_size(8 * 1024 * 1024)
            .spawn(move || crate::profile(&input).and_then(|raw| Source::default().validate(&raw)))
            .ok()
            .and_then(|thread| thread.join().ok())
            .unwrap_or(Err(INVALID_PROFILE))
            .err()
            .unwrap_or(0)
    })
    .unwrap_or(INVALID_PROFILE)
}
