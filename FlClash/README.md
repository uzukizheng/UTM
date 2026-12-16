# UTM FlClash for macOS

This fork links the Rust core from [FlClash 0.9.6](https://github.com/concord-net/FlClash/tree/dc3f620159197a3bfeb99f6d70185266d314de42) into the macOS UTM executable. Its network settings use SwiftUI. It does not launch the Flutter app, a proxy daemon or a host VPN. The operating system still manages its own virtualization services.

## 使用

1. 使用独立的 **UTM FlClash.app**，应用标识为 `com.utmapp.flclash.UTM`。首次测试请新建 Apple 虚拟机，或使用关机后的虚拟机副本。打开原来的同一个 `.utm` 包会共用它的磁盘和设置。
2. 关机后选择「编辑 → 网络 → 网络模式 → FlClash」，只保留一张网卡。点「选择 YAML…」选择可信的本地配置，保存后启动。客机使用 DHCP，测试时请停用客机内的其他代理。
3. 每台虚拟机独立保存 YAML 的只读书签和节点选择。两台虚拟机可以共用一份 YAML，互相切换不会改变对方的出口，也不会修改 YAML。重新启动时读取文件和本机选择，导出到另一台 Mac 后需要重新选择。配置丢失、解析失败、已选节点失效或多网卡都会阻止启动。
4. 使用 `mode: rule` 和非空 `rules`，未指定模式时默认为 rule。显式 `DIRECT` 和代理组内的直连选项仍然有效。没有匹配规则的连接会被拒绝。代理节点不可用时不会切换到共享网络。切换节点只影响分流规则引用的代理组。
5. 当前支持 Apple Virtualization 的 IPv4 TCP 和 UDP，包括经 Concord 处理的 UDP/TCP 53 端口 DNS。DNS 上游由配置决定，使用域名规则时建议在 YAML 中开启 DNS。外部 ICMP 和 IPv6 不转发。为避免通过 USB 网卡或手机共享绕过规则，此模式禁止 USB 直通。QEMU 及其他模式保留原行为。

## 选择节点

- **关机时**，在「编辑 → 网络 → FlClash → 选择节点…」中按组选择，点「完成」后保存虚拟机设置。「取消」放弃本次选择。「恢复默认选择」清除这台虚拟机的手动选择。更换 YAML 文件也会清除旧选择。
- **运行时**，点击窗口工具栏的地球图标或菜单「虚拟机 → FlClash 节点」。左侧显示代理组，右侧支持按名称或协议搜索。点击节点立即切换并记住选择，无需重启。表盘按钮使用该组的测试 URL 测速，未配置时使用 Concord 默认地址。测速会通过指定节点发起请求。
- 默认仅新连接使用新节点。勾选「切换时断开该组的旧连接」，再选择节点，可以让使用该组的程序重新连接。进行中的传输可能中断。其他组和其他虚拟机不受影响。
- `select` 组直接选择，`url-test`、`fallback` 和 `smart` 可手动固定或点「自动」恢复自动选择，`load-balance` 只展示成员。隐藏组不显示。关机预览只解析本地配置，订阅成员需在运行时加载后选择。若已选成员不再可用，可在关机状态下恢复默认选择。
- 如果 YAML 直接将规则指向单个节点，面板无法改变这条规则。要让流量随选择切换，可在原 YAML 中定义 `select` 组，并让对应规则引用组名。以下片段假定配置中已有 Tokyo 和 Jakarta 两个节点。

```yaml
proxy-groups:
  - name: PROXY
    type: select
    proxies: [Tokyo, Jakarta]
rules:
  - MATCH,PROXY
```

## Integration

The Apple VM receives a single VZFileHandleNetworkDeviceAttachment backed by a private datagram socket pair. Each instance serves ARP and DHCP on its own link, assigning 192.168.127.2/30 with gateway and DNS 192.168.127.1. Ethernet frames become IP packets for Concord's NetStack. The engine receives DNS queries and makes all outbound routing decisions. Sessions have separate runtimes, temporary homes, DNS mappings and connection tables. Local provider paths relative to the original profile are unavailable inside that temporary home. Host listeners, system TUN, Tailscale and MITM are disabled.

The source snapshot under `concord/` comes from [Concord 1a5fa60](https://github.com/concord-net/concord/tree/1a5fa60285bc2a864a5cd539c55a81f13b31eba0), the submodule pinned by that FlClash release. It includes the Cargo workspace, locked dependencies, upstream vendor patches and notices. The small engine patch in [patches/concord-packet-tunnel.patch](../patches/concord-packet-tunnel.patch) is already applied. It exposes the per-engine tunnel and accepts an in-memory profile without persisting the YAML. The host adapter lives in `src/`. The picker uses the same per-session Concord engine for group snapshots, selection and latency checks. No controller port is opened. Only group and node names, kinds and selection state cross the UI bridge. See [Concord's license](concord/LICENSE) and [third-party notices](concord/THIRD_PARTY_NOTICES.md).

## Build and test on Apple Silicon

Use the UTM macOS arm64 sysroot at the repository root, Xcode, Rust 1.100.0 and CMake 3.31. The local clone can use an isolated Rust toolchain under `build-flclash/rust`, a Cargo cache under `build-flclash/cargo` and CMake under `build-flclash/bin`. These directories are excluded from Git. A fresh checkout may use the tools on PATH.

```sh
# In the UTM-FlClash root
export PATH="$PWD/build-flclash/rust/bin:$PWD/build-flclash/bin:$PATH"
if [ -d "$PWD/build-flclash/cargo" ]; then export CARGO_HOME="$PWD/build-flclash/cargo"; fi
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET=12.0
GO=/usr/bin/false cargo test --release --locked --manifest-path FlClash/Cargo.toml
./scripts/test_utm.sh -only-testing:UTMTests/UTMFlClashTests
mkdir -p build-flclash/package
./scripts/build_utm.sh -k macosx -a arm64 -o "$PWD/build-flclash/UTM-FlClash"
./scripts/package_mac.sh unsigned "$PWD/build-flclash/UTM-FlClash.xcarchive" "$PWD/build-flclash/package"
```

The optional Tailscale dynamic library is excluded from this build. Cargo reports that omission. The unsigned packaging mode applies a local ad-hoc signature. The DMG is for local testing and has no Developer ID notarization.
