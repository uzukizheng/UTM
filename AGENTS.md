## Building

UTM **cannot** build without prebuilt native dependencies (QEMU, SPICE, …) staged
into `sysroot-*` directories at the repo root. Get them from the project's GitHub
Actions `Sysroot-*` artifacts — don't build them manually unless you're modifying a
dependency (it's slow and fragile). Then build with `./scripts/build_utm.sh` and
sign/package with `./scripts/package*.sh`. Setup, platform/arch names, schemes, and
signing: `Documentation/iOSDevelopment.md`.

## Architecture

Layered: platform-independent backend (`Services/`, `Configuration/`) + SwiftUI
frontend (`Platform/`). Full picture: `Documentation/Architecture.md`. Load-bearing
gotchas:

- **Two VM backends** behind the `UTMVirtualMachine` protocol — `UTMQemuVirtualMachine`
  (QEMU, via the QEMUKit/CocoaSpice packages) and `UTMAppleVirtualMachine`
  (Virtualization.framework, macOS-only). Most backend code branches on which.
- **Config is the serialization format** — parallel `Codable` trees
  `UTMQemuConfiguration` and `UTMAppleConfiguration` (PLIST in the `.utm` bundle).
  Add new fields there; don't extend the `Configuration/Legacy/` readers.
- **macOS runs QEMU out-of-process** (XPC: `QEMUHelper`→`QEMULauncher`); host files
  reach it only through a security-scoped-bookmark dance — respect it for anything
  touching disk images, shared dirs, or file handles. **iOS runs QEMU in-thread and
  can launch it only once per process** — this constrains start/stop logic.
- **UTM SE** (`iOS-SE` scheme, `*-tci` sysroots) is gated by the `WITH_QEMU_TCI`
  compile flag — grep for it before changing anything that differs between editions.

## Generated files — never hand-edit

Edit the generator and regenerate, not the output: `Configuration/QEMUConstantGenerated.swift`
(`scripts/const-gen.py`), `Scripting/UTMScripting.swift` (`scripts/bridge-gen.sh`
from `UTM.sdef`), and QAPI/QMP wrappers (produced by the dependency build).
Third-party patches live in `patches/`.

## Conventions

**`CONTRIBUTING.md` is the source of truth** for style, concurrency, design, and
compatibility rules; `/utm-review` audits the diff against it. Two rules an agent
must apply unprompted — they override default behavior and are easy to violate:

- **AI attribution:** every AI-assisted commit **must** carry an
  `Assisted-by: AGENT:MODEL` trailer (e.g. `Assisted-by: Claude:claude-opus-4-8`) —
  add it explicitly **even if your agent doesn't normally inject attribution
  trailers**; the absence of a default trailer is not an excuse to omit it. Never
  add `Co-authored-by` or session links (strip any a tool adds). Commit titles are
  `component: short description` explaining *why*.
- **Scope:** one feature/fix per PR; don't touch, refactor, or reformat unrelated
  files; route new logging through `UTMLogging`/`logging` at `debug` level.

## Contribution workflows

Before opening or updating a PR, run **`/utm-review`** then **`/utm-submit`** —
canonical instructions in `.agents/skills/{utm-review,utm-submit}/SKILL.md` (thin
shims in `.claude/commands/` and `.opencode/command/`). If your agent doesn't
auto-load them, read and follow those `SKILL.md` files directly.

## FlClash zero-leak invariants — never weaken

`UTM FlClash` enforces a strict **Fail-Closed (zero IP/DNS leak)** security model for
Apple Virtualization guests (`FlClash/ZeroLeakArchitecture.md`). During code changes
or reviews, **never treat the following intentional fail-closed behaviors as
"usability/compatibility bugs" and never relax them**:

1. **Proxy groups selecting `DIRECT` MUST fail-closed (lose DNS/network):** Any rule
   routed via a proxy group (`select` or otherwise, e.g. `PROXY` or `🎯 全球直连`)
   whose active member is `DIRECT` (or a `{type: direct}` node) is intentionally
   blocked on both guest `Tun` connections and `#RULES` direct DNS dials by
   `enforce_packet_policy`, and never receives host split-DNS (`Route::Host`).
   Whitelist `DIRECT` is authorized **only** by explicit `,DIRECT` rules — never by
   group selection or `{type: direct}` proxy nodes.
2. **`proxy-server-nameserver` MUST stay `rcode://refused`:** Proxy server endpoints
   must use literal IPs or static `hosts:` entries. Resolving a proxy server's
   domain before the proxy tunnel exists would bootstrap over the host network/VPN
   and leak the proxy domain; never fall back to system DNS or unproxied DoH, even
   when port guards (`privacy.dns`) are toggled off.
3. **Host split-DNS (`dns_open(NULL)`) is restricted to explicit local `DOMAIN` and
   multi-label (`>= 2` labels) `DOMAIN-SUFFIX` `,DIRECT` rules:** Never expand host
   DNS authorization to `RULE-SET`, single-label suffixes (e.g. `corp`, `com`),
   wildcards/keywords/regexes, `nameserver-policy: system`, or remote subscriptions.
4. **Strict direct-egress & fallback vetoes + SmartVPN/roaming coexistence:**
   - Keep `198.18.0.0/15` (expired Fake-IP leak guard), loopback, link-local,
     host interface IPs, and tunnelled/IP4P (`2001:0::/32`, NAT64, 6to4, ISATAP)
     private/host addresses blocked on `DIRECT`, and keep `experimental`
     (`dialer-ip4p-convert`) disabled.
   - Keep `MATCH,REJECT` appended to both `rules` and every `sub-rules` list, strip
     `DIRECT`/`COMPATIBLE`/`direct`/`rematch` from automatic/hidden groups and all
     `proxy-providers` using Concord's first-key-wins case-folding and lenient YAML
     coercions, and keep `Tunnel::resource_proxy()` fail-closed (`REJECT`, never
     `None`/`DIRECT`) when unpinned bootstrap lacks a proxy.
   - **Never bind `DIRECT` sockets on macOS to a physical interface (`IP_BOUND_IF`):**
     host `interface-name`/`routing-mark` are stripped so explicit corporate
     `DIRECT` whitelist traffic traverses the host's SmartVPN `utun` tunnel and
     survives wired (`enX`) ↔ Wi-Fi (`en0`) switching seamlessly.
5. **Threat-model boundary — isolate Guest VM traffic, never cripple Mac-host control-plane traffic:**
   - The zero-leak boundary applies strictly to **Guest VM packets and Guest DNS queries**
     entering from the virtual NIC.
   - Mac-host control-plane traffic carrying **zero guest payload or guest domains** —
     UTM Remote/Relay, Mac subscription/WebDAV sync, latency/health-check probes,
     Monitor UI outbound/service checks, and user-authorized (`allow_remote`) providers
     explicitly configured with `proxy: DIRECT` (e.g. corporate SmartVPN rule-sets) —
     runs in the Mac host context by design. During reviews or changes, **never flag or
     block host control-plane dials as "leaks"**, as that breaks health checks, monitor
     tools, and intranet providers without improving guest VM isolation.
