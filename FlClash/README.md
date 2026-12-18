# UTM FlClash for macOS

This fork links the Rust core from [FlClash 0.9.6](https://github.com/concord-net/FlClash/tree/dc3f620159197a3bfeb99f6d70185266d314de42) into the macOS UTM executable. Its network settings use SwiftUI. It does not launch the Flutter app, a proxy daemon or a host VPN. The operating system still manages its own virtualization services.

## 网络规则与零泄漏架构

[零泄漏纵深防御架构与红线契约](ZeroLeakArchitecture.md) · [阅读 Markdown 规则说明](NetworkRules.md) · [离线 HTML 版](NetworkRules.html)

`UTM FlClash` 为每台 Apple Virtualization 虚拟机提供**进程内五层 Fail-Closed（宁可断网、绝不漏 IP）纵深防御**：
- **物理与启动零回退**：唯一 `VZFileHandleNetworkDeviceAttachment` 终结于进程内私有 `UnixDatagram` 套接字对，禁多网卡与 USB 透传，配置缺失/节点失效直接阻断开机，绝不回退 `Shared`（`vmnet`）。
- **配置与宽松语法全量清洗**：`rules` 与全部 `sub-rules` 末尾强制追加 `MATCH,REJECT`，`empty-fallback` 强制 `REJECT`，按 Concord 同款首键优先折叠与宽松标量语义剥离全部自动组、隐藏组与 `proxy-providers` 的 `DIRECT` / `COMPATIBLE` / `direct` / `rematch` 出口（杜绝 Provider 节点重名劫持代理组），并清空 `interface-name`、`routing-mark`、`tun`、`listeners` 与 `experimental`（禁用 `ip4p`）。
- **Split-DNS 三值遮蔽与零引导泄漏**：全端口 53 透明劫持；仅本地显式 `DOMAIN` 与多标签 `DOMAIN-SUFFIX` 直连白名单可调用宿主机 `dns_open(NULL)`（无缝走宿主机 SmartVPN 分流 DNS），其余查询强制经代理出口 `#RULES` 连接池承载，`proxy-server-nameserver` 固定 `rcode://refused` 杜绝节点域名引导期泄漏，并封锁直连 `853/784/8853` 及已知 DoH 端点。
- **解析后二次验真与宿主机漫游共存**：Fake-IP / 域名直连解析出真实 IP 后二次拦截宿主机本机接口 IP、回环、链路本地、`198.18.0.0/15` 及 IPv6 过渡/IP4P 封装私网地址（免疫 DNS Rebinding），默认封锁全部客机 UDP 直连与 TCP STUN/TURN 端口；热重载变更节点、`load-balance` 成员、`dialer-proxy` 跳板或静态 `hosts` 时即刻切断旧连接；宿主机 `DIRECT` 套接字不绑死物理网卡，天然沿系统路由进入 SmartVPN `utun` 并在有线/无线切换间无缝漫游。

> **防退化与边界声明（特性而非 Bug，切勿误改）**：
> - **四条客机 Fail-Closed 红线**：① 任何 `select` 代理组选中 `DIRECT` 时受保护 DNS 必定拦截断网（直连白名单只能在本地配置中显式写 `,DIRECT` 规则，不能经代理组中转）；② 代理节点 `server:` 必须填字面量 IP 或静态 `hosts`（防引导期 DNS 泄漏，关掉端口守卫也不会放开域名解析）；③ `RULE-SET`、单标签后缀、通配符或远程订阅不自动授予宿主机 DNS；④ `198.18.0.0/15` 与宿主机自身网卡 IP 永久禁止直连。
> - **防护边界（只严防虚拟机客机流量，不封锁宿主机自身控制面）**：防泄漏边界仅针对**虚拟机虚拟网卡发出的客机数据包与客机 DNS**；宿主机侧不含任何客机业务数据的控制面流量（UTM Remote/Relay、宿主订阅与 WebDAV 下载、节点测速/健康检查、监控面板出口检测，以及开启「允许远程源」后显式配置 `proxy: DIRECT` 走宿主 SmartVPN 拉取的企业内网规则集）按普通宿主机流量正常放行，切勿当作“泄漏”封锁。完整架构解析见 [ZeroLeakArchitecture.md](ZeroLeakArchitecture.md)。

每台 VM 的「仅限本地配置」默认开启，包括没有单独授权的旧 VM。此时只接受本地 YAML、手动覆写和写在同一配置中的 inline 节点或规则。禁止订阅下载、更新、使用订阅缓存、外部提供者和依赖下载的 GeoSite、GeoIP、ASN 数据库。内置的 GEOIP,LAN 不依赖下载。已有订阅保留，启动前请切换到本地 YAML。若某台 VM 确实需要远程来源，可在「配置管理…」或运行中「配置」页面单独关闭限制。授权只保存在这台 Mac 上，不从备份或订阅继承。

## 使用

1. 使用独立的 **UTM FlClash.app**，应用标识为 `com.utmapp.flclash.UTM`。首次测试请新建 Apple 虚拟机，或在原版 `UTM.app` 将存量 Apple 虚拟机**完整关机**后，用 APFS 写时复制秒级克隆到融合版容器（`cp -c -R ~/Library/Containers/com.utmapp.UTM/Data/Documents/你的VM.utm ~/Library/Containers/com.utmapp.flclash.UTM/Data/Documents/`，几乎不占额外磁盘空间且保留原版随时可回退；直接原地打开同一个 `.utm` 包并保存 `FlClash` 模式后，原版 `UTM.app` 将无法识别该配置，且如有共享目录需在融合版重新点选一次授权）。
2. 关机后选择「编辑 → 网络 → 网络模式 → FlClash」，只保留一张网卡。点「选择 YAML…」选择可信的本地配置，或在「配置管理…」里新建 YAML 并点「使用」，保存后启动。客机使用 DHCP，测试时请停用客机内的其他代理。
3. 每台虚拟机独立保存 YAML 的只读书签和节点选择。两台虚拟机可以共用一份 YAML，互相切换不会改变对方的出口，也不会修改 YAML。重新启动时读取文件和本机选择，导出到另一台 Mac 后需要重新选择。配置丢失、解析失败、已选节点失效或多网卡都会阻止启动。
4. 使用 `mode: rule` 和非空 `rules`，未指定模式时默认为 rule。显式 `DIRECT` 和代理组内的直连选项仍受防泄漏开关约束。没有匹配规则的连接会被拒绝。代理节点不可用时不会切换到共享网络。切换节点后，这台虚拟机的所有旧连接会立即断开。应用重连时重新匹配规则。
5. Apple Virtualization 与 QEMU 都使用每台虚拟机独立的引擎，处理 IPv4 TCP、UDP 和端口 53 的 DNS。两种后端都禁用 USB 转发。QEMU 自定义参数只允许一对 `-append` 和 Linux 内核参数，避免另加网络后端。已保存的共享网络、端口转发等参数不会传给 FlClash 网卡。**生产防泄漏与远程连接场景请仅使用 Apple Virtualization 后端**（QEMU 后端已知限制见下节）。
6. 在源配置或高级覆写里明确写入 `ipv6: true` 才会启用 IPv6。客机通过路由通告自动获得 `fd75:746d:127:1::/64` 内的地址，DNS 地址为 `fd75:746d:127:1::1`，IPv6 TCP 和 UDP 同样经过当前核心。返回 IPv6 DNS 结果还受 `dns.ipv6` 控制。关闭 IPv6 时撤回路由通告，立即停止转发 IPv6 数据。
7. 网关只回答本链路的 ping。对于外部 IP，Concord 没有单独的 ICMP 规则类型，因此仅在 TCP、UDP 两种评估都明确命中 IP 或 MATCH 直连规则时，使用 Concord 的 ICMP 套接字等待目标应答。代理组、端口规则、Fake IP 和未匹配目标不会获得模拟成功响应。代理节点的 TCP 连接是否可用请通过节点测速判断。

### QEMU 后端已知限制（建议仅使用 Apple Virtualization）

虽然 QEMU 虚拟机在配置层同样接入了每台 VM 独立的 FlClash 私有数据报套接字，但受限于 QEMU 进程模型与 SPICE 协议架构，存在以下固有坑点与边界，**不建议在防 IP 泄漏敏感场景或移动弱网远程场景中使用 QEMU 后端**：

- **子进程沙盒出站边界不如 Apple Virtualization 封闭**：Apple Virtualization 的客机网卡完全终结于主进程内嵌的 `VZFileHandleNetworkDeviceAttachment` 私有套接字对，不存在额外宿主进程出站面；而 macOS 上的 QEMU 运行在独立的 `QEMULauncher`（`QEMUHelper` XPC）子进程内，因历史 SPICE/辅助组件需要，该子进程沙盒仍保留 `(allow network-outbound)` 权限。尽管界面与启动校验已拦截多网卡、USB 透传及非 `-append` 自定义参数，沙盒层仍无法像 Apple Virtualization 那样对子进程自身的意外联网提供操作系统级兜底封死。
- **远程连接（UTM Remote）能力受限**：QEMU 远程画面依赖独立的 SPICE TCP 端口直连，**不支持走 UTM Remote Relay 中继**，在宿主机或客户端有线/无线网络切换、跨网段及蜂窝弱网环境下容易断连，也无法使用 Apple Virtualization 专属的硬件 H.264/HEVC 自适应码率推流、音频看门狗恢复与鼠标移动流水线优化；iOS 端进入 QEMU 全屏运行画面后工具栏内也不提供 `FlClash…` 快捷切节点入口（仅在库详情页提供）。
- **实践建议**：凡有严格防 IP/DNS 泄漏、宿主机 SmartVPN 共存下有线/无线频繁切换或跨网远程办公需求的虚拟机，请统一使用 **Apple Virtualization** 创建与运行。

## 虚拟机 IPv4 网段

在「编辑 → 网络 → FlClash」选自动或手动。默认从 `192.168.127.0/30` 开始，启动时避开 Mac 已启用网卡及具体 IPv4 路由（自动忽略 `/1`–`/7` VPN 兜底路由；若企业 VPN 下发全量 RFC1918 宽泛汇总路由占满全部私网池，则回退为仅避开本机网卡网段与 `/17`–`/32` 具体窄路由）。手动网段必须是对齐的私有 /30，例如 `172.22.8.4/30`。冲突时提示并拒绝启动。请让客机使用 DHCP。运行中点地球图标的「配置」可查看实际分配的地址。

每台虚拟机的用户态链路独立，没有默认的虚拟机间转发。不同虚拟机既可复用同一段，也可单独指定网段。切换 Wi-Fi 或 VPN 不会给运行中的客机重编号，需完整关机再启动才重新选址。

## DNS 和 WebRTC 防泄漏

在虚拟机的「网络 → FlClash → 虚拟机覆写… → 防泄漏」中设置，运行时也可以从地球图标进入。两个开关按虚拟机 UUID 独立保存，默认开启。旧覆写或旧备份没有保护字段时也默认开启。点「应用」生效。新备份包含开关和 DNS 出口，恢复前请确认备份来源。清空覆写会恢复默认保护。

开关由宿主程序单独传给核心。YAML、订阅、脚本、代理组内的 DIRECT 和直连模式都不能关闭它们。预览展示应用防泄漏策略之前的 YAML。启动、热加载、切换配置和恢复备份都经过相同的保护检查。保护开关或受保护的 HTTPS 解析器集合改变时，核心会先验证新设置，再关闭该虚拟机原有的网络连接和 DNS 会话。原网卡保持不变，应用可能需要重连。验证失败时继续使用原来的设置。

- **DNS 分流**。核心接管客机向任意地址发出的 TCP/UDP 53 请求，按生效的 YAML 规则顺序对首条 `MATCH` 之前的规则做三值评估（前置关键字、通配符、正则、内联规则集与组合规则会严格遮蔽其后的直连后缀），遇到 `MATCH` 停止。仅明确的本地 `DOMAIN` 与多标签 `DOMAIN-SUFFIX` `DIRECT` 规则使用 Mac 默认 DNS，解析失败就返回失败。命中代理组或节点时，通过该出口连接 DNS 上游（若代理组当前选到 `DIRECT`，按防泄漏策略直接拒绝查询）。域名规则指定 `REJECT` 或 `REJECT-DROP` 时拒绝查询。具体限制见下文。
- **默认 DNS 出口**。没有命中域名规则时，优先跟随首条 `MATCH` 指向的代理组或节点。没有这样的代理规则时，防泄漏设置才允许指定默认代理。自动模式优先使用名为 `PROXY` 的组或节点，再选首个声明的代理组或节点。这个顺序只用于加载配置。已选代理故障时，核心不会改用其他默认出口、Mac DNS 或直连公共 DNS。代理组自身可按 YAML 在有效节点间选择。节点地址须使用 IP 或静态 hosts 映射。
- **代理端解析**。没有 `dns` 段且存在代理时，开启 Fake IP。支持传递域名的代理可以在远端解析 TCP 目标。Fake IP 是核心本地合成的地址，收到它不代表代理已连通。指定 `dns` 段时保留其解析模式。需要真实 DNS 记录且未指定上游或 YAML 关闭 DNS 时，默认经代理请求 `https://1.1.1.1/dns-query`。代理断线时不会直连 Cloudflare 或改用 Mac DNS。
- **自定义 DNS**。`nameserver` 和 `nameserver-policy` 选择服务器，分流规则决定出口。可配置 DoH 或 DoT。普通 UDP/TCP 上游不会自动变成加密 DNS。代理 DNS 查询忽略 `#DIRECT`、接口名、附加参数和额外的 fallback，拒绝 system 和 dhcp 上游。不同出口使用独立的 DNS 连接池。保护还会阻止客机直连端口 853、784、8853 及常用或已配置的 DoH 端点（443）。
- **WebRTC 防泄漏**。禁止客机所有 UDP 直连，包括 QUIC、局域网 UDP 和任意端口的 STUN。UDP 节点不支持时立即拒绝，不继续向后寻找直连规则。TCP 3478、5349、19302–19309 同样禁止直连。普通 TCP 仍按分流规则执行。视频通话、游戏等可能需要支持 UDP 的节点。
- **边界**。保护只针对这张虚拟网卡，不更改宿主代理、系统 DNS、系统 TUN、UTM 服务器、中继和宿主发起的订阅下载。核心不解密 HTTPS，无法识别任意网站内的自定义 DoH、任意端口上伪装为普通 TLS 的 TURN，也无法控制浏览器主动上报的本地 ICE 候选地址。严格场景下应限制公网 DIRECT 规则，并在客机浏览器中禁用自定义安全 DNS、限制 WebRTC 地址暴露。

### 让内网域名跟随直连规则

例如，在本地 YAML 或「分流规则」覆写中加入以下规则即可。假定已有名为 `PROXY` 的代理组。

```yaml
rules:
  - DOMAIN-SUFFIX,corp.test,DIRECT
  - DOMAIN,private.example,REJECT
  - MATCH,PROXY
```

`corp.test` 及其子域名使用 Mac 默认 DNS。仅需一个主机名时可改用 `DOMAIN,git.corp.test,DIRECT`。拒绝规则优先于静态 hosts 和 Fake IP。GUI 覆写的规则排在源文件规则之前。删除或更改直连规则后，核心按新规则解析，不再沿用旧版保存的独立域名例外。升级或恢复备份时不会将旧条目转换为直连规则。

仅本地 `DOMAIN` 和包含多个标签的 `DOMAIN-SUFFIX` 直连规则可授权宿主解析。远程订阅中的直连规则、`MATCH,DIRECT`、IP、端口、关键字和规则集不自动授权。实际连接仍由完整规则表决定。

关闭 DNS 防泄漏会解除对客机直连专用端口及已知 DoH 服务的额外拦截。域名分流仍然生效，指定代理的查询仍禁止直连回退。如果配置中没有域名代理规则且 `MATCH` 也未指定代理，关闭保护后普通上游按 YAML 处理，可能使用系统 DNS。

**边界**。系统解析调用使用 macOS `dns_open(NULL)` 和 `dns_query`，每次以完整域名发起请求。没有额外的公网回退路径，但宿主自身如何选择 DNS 由其网络策略决定。VPN 不在时系统可能改用其他 DNS。此功能不检查 VPN 状态。客机应用自带的加密 DNS 可能绕过普通的 53 端口解析，内网站点请使用客机的系统 DNS。

## 给一台虚拟机添加直连 IP

1. 运行中打开地球图标，点「虚拟机覆写…」。关机时在「编辑 → 网络」中也能打开。确认模式为「规则」。
2. 点「添加规则…」，选 `IP-CIDR`，填单个 IP（如 `192.0.2.42`）或带前缀长度的网段，目标选 `DIRECT`，保留 `no-resolve`。单个 IP 会自动补成 `/32`，IPv6 选 `IP-CIDR6` 自动补 `/128`。
3. 点「完成」，按需用上下箭头调整优先级。自定义规则从上往下优先匹配，随后才会使用原配置中的规则。「预览」可查看合并结果，其中可能包含凭据。点「应用」保存到该虚拟机的本机设置。应用后，核心立即断开出口发生变化的旧连接。
4. 在「监控 → 工具」中输入 IP 和端口，点「检查 TCP 路由」查看此刻会命中的规则。规则检查按该 IP 或域名和端口推演，真实连接的嗅探结果和源端口可能不同。实际分流可在「请求」和「连接」核对。

## 覆写和完整编辑

- 覆写保存为每台虚拟机私有的 `Overrides.plist`，权限为 `0600`，不进入虚拟机包。更新订阅或切换配置后仍然生效。关机状态的「应用」也会立即保存覆写。保存前请确认目标节点在新配置中存在。清空覆写后点「应用」可以恢复源配置。
- 「节点」「代理组」可以用表单添加，也可以编辑完整的 `proxies` 或 `proxy-groups` YAML 段。同名条目替换原项，`{name: Tokyo, remove: true}` 移除原项。引用已删除节点的规则和组也需要调整。若旧节点选择失效，勾选「重置节点选择」后重新应用。
- 「DNS」输入以 `dns:` 开头的段。「高级」支持 hosts、sniffer、ipv6、proxy-providers、rule-providers、log-level 等配置。映射按键合并，列表整体替换，`null` 移除原键。未指定的域名专用 DNS 策略会保留。
- 可选的 JavaScript 覆写需要定义同步的 `function main(config) { return config; }`。它首先处理源配置，然后应用 YAML 覆写、优先规则和模式。每次使用新的 QuickJS 环境，限制 64 MiB 和约一秒执行时间，没有文件和网络接口。脚本可改变所有分流行为，请只使用可信代码。订阅内容不会自动当作覆写脚本执行。
- 「全局代理」指定出口节点或组，「直连」确认后写入明确的 `MATCH,DIRECT`。这两种模式会暂时替换规则列表，切回「规则」可恢复。仍由同一虚拟机核心执行，最后保留拒绝兜底。原配置需使用规则模式。
- 「配置 → 编辑副本…」可完整编辑本地 YAML 或订阅缓存，保存为独立本地配置，点「使用」启用。编辑已保存的本地副本会更新该副本。支持「新建 YAML…」。外部文件和原订阅始终保持独立。

## 订阅管理和热加载

以下订阅操作仅在明确允许远程来源后可用。本地文件热加载始终可用。运行中要重新开启限制，请先切换到符合要求的本地配置。切换来源限制会重建这台虚拟机的网络会话。仅限本地时，备份跳过旧订阅，含远程订阅的备份不能恢复。

运行时点击虚拟机工具栏的地球图标，切到「配置」。每台虚拟机有独立的订阅列表和当前配置。

1. 点「添加订阅…」，填写名称和链接，选择更新间隔，点「下载并保存」。在列表里点「使用」切换到该订阅。右侧菜单可以编辑或删除。请先切换并保存其他配置，再删除正在使用的订阅。
2. 支持完整的 Clash 规则配置、仅包含 `proxies` 的 YAML、Concord 支持的节点链接列表及其 Base64 编码。节点列表会生成 `PROXY` 选择组和 `MATCH,PROXY` 规则，不会自动添加直连。订阅响应上限为 16 MiB。
3. 默认每 24 小时更新，也可以选择手动、1、6、12 或 168 小时。仅在虚拟机运行时检查当前订阅，到期后下载并应用。定时更新失败后等待 5 分钟重试。启动时先用已缓存的配置，启动后再检查是否到期。
4. 「更新并应用」会重新下载。「重新加载」会重读本地文件或订阅缓存。使用本地 YAML 时约每 3 秒检查一次文件修改时间、大小和文件标识。新配置验证通过并生效时，核心用现有的域名、IP、端口和协议重新匹配活动 TCP 和 UDP 连接。出口变化、变为拒绝或无法确认旧出口仍可用时，立即断开相应连接。插入无关规则、调整顺序但出口不变时保持连接。UDP 同一源端口访问多个目标时分别判断。
5. 同一来源更新时会保留已选节点。下载失败、配置无效或已选节点消失时，运行中的核心继续使用原配置。需要更换选择时，可先在「节点」中选择仍然存在的节点，或从「配置」的更多菜单清除已选节点并重载，再更新订阅。切换到其他来源时使用新配置的默认节点。

「全部更新」逐个刷新订阅，跳过本地副本。单个失败不妨碍其他订阅更新。服务器返回 Subscription-Userinfo 时，列表可显示已用流量、总量和到期日。

订阅下载由宿主 Mac 发起，使用系统网络。请使用可信的 HTTPS 链接。地址和订阅内容存放在融合版沙盒的 `Application Support/FlClash/Subscriptions/<VM UUID>/`，文件权限为 `0600`，没有额外加密。虚拟机包不包含订阅地址或缓存。订阅库的添加、编辑和删除即时保存在本机，关机设置中的来源选择随虚拟机设置一起保存。

## 连接

运行中的虚拟机使用独立的 FlClash 窗口。点地球图标、虚拟机菜单或菜单栏入口都能回到同一台 VM 的窗口。拖动标题栏可移到另一块屏幕，拖动边缘可调整大小。首次打开会尽量避开虚拟机画面，以后记住窗口位置和大小。点击标题栏的图钉可以置顶，再点一次取消。

切回虚拟机操作时，「连接」和「监控 → 流量」仍按秒刷新。关闭窗口只停止界面刷新，虚拟机及其网络继续运行。暂停、停止或断开虚拟机会关闭对应窗口。Mac 和 iOS 远程端的「连接」也会自动刷新，实际间隔取决于网络响应。

打开「连接」可查看此虚拟机的活动 TCP 和 UDP 连接，每秒刷新一次。可按协议筛选，或搜索域名、IP、节点和规则。选中一行可查看来源、目标、代理链和命中规则。「断开连接」只影响选中项。「全部断开…」确认后会关闭当前虚拟机的所有客机连接，包括筛选隐藏的行。应用可能自动重连。顶部为该核心会话的累计上传和下载量，表格内为单条连接的流量。关闭面板后停止刷新，不持久化连接历史。

## 监控和备份

- 「监控」显示累计流量、代理流量和最近十分钟速率。请求、DNS、日志共保留最近 1,000 条，停止该虚拟机后释放。DNS 记录中 VM 表示返回客机的答案，可能另有上游解析记录。可手动查询、清空缓存，查看规则命中和资源状态、刷新代理和规则提供者。日志遵循 log-level 并过滤常见敏感字段。记录仍可能包含私人域名和 IP。
- 「工具」的出口 IP 检查会访问 ipify，服务测试会访问 Concord 内置服务。两者都只在点击时运行。选「规则」或指定代理组。结果仅代表该次测试。允许远程来源时，地理数据更新异步执行，当前使用每个核心会话的临时目录。
- 在「配置」里点磁盘图标，选择「本地文件」或 WebDAV，输入独立的备份密码。备份包括这台虚拟机的订阅、缓存、本地配置、节点选择和覆写。外部 YAML 会以内容快照保存。不会导出书签、连接历史和 WebDAV 账号。使用融合版自己的 .utmfc 格式，PBKDF2-HMAC-SHA256 600,000 轮和 AES-GCM，最大 64 MiB。密码丢失无法找回。
- WebDAV 需要完整 HTTPS 文件地址，使用 GET 和 PUT，不跟随重定向。请先在服务端建好父目录。恢复需确认信任来源，会导入为新副本并替换该 VM 的覆写和选择，旧配置仍在列表中。恢复的脚本和订阅会影响后续联网。

## 选择节点

- **关机时**，在「编辑 → 网络 → FlClash → 选择节点…」中按组选择，点「完成」后保存虚拟机设置。「取消」放弃本次选择。「恢复默认选择」清除这台虚拟机的手动选择。更换 YAML 文件也会清除旧选择。
- **运行时**，点击窗口工具栏的地球图标或菜单「虚拟机 → FlClash…」，打开「节点」。左侧显示代理组，右侧支持按名称或协议搜索。点击节点立即切换并记住选择，无需重启。表盘按钮使用该组的测试 URL 测速，未配置时使用 Concord 默认地址。测速会通过指定节点发起请求。
- 在 Mac 或远程端成功切换出口节点后，立即断开此虚拟机所有旧连接，包括直连、其他组、UDP 会话和正在建立的连接，并清空 DNS 缓存和连接池。应用需要重新连接，进行中的传输可能中断。重复选择当前节点、无效选择不会触发断连。自动选组切换或重载改变已选出口时也会执行。其他虚拟机和宿主 UTM 服务器、中继不受影响。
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

- 可以按名称、原始顺序或延迟排序。「批量测速」对当前组中搜索匹配的节点分批发起请求，每批最多 4 个。点「停止」不再开始下一批。
- macOS 可使用已有的 UTM 菜单栏图标进入运行中的 VM。可在应用设置开启全局快捷键 ⌃⌥⌘F。多台虚拟机运行时先选择具体虚拟机。默认不会注册快捷键。
- 兼容的 Mac 和 iOS Remote 客户端可通过已配对的服务器连接切换节点、测速、使用或更新已有配置、重载、查看和断开单个连接。iOS 远程显示使用工具栏菜单，远程 QEMU 使用详情工具栏。本地文件编辑、脚本和备份留在服务端。远程控制消息不发送订阅链接或原始配置。需要两端都更新才能使用新入口。

## Integration

The Apple VM receives a single VZFileHandleNetworkDeviceAttachment backed by a private datagram socket pair. Each instance serves ARP and DHCP on its own link, assigning a private /30 at boot. The gateway and DNS use its first usable address and the guest uses the second. QEMU receives the same private socket via NSFileHandle and the existing XPC helper, as its datagram backend's inherited descriptor 0. Ethernet frames become IP packets for Concord's NetStack. The engine receives DNS queries and makes all outbound routing decisions. Sessions have separate runtimes, temporary homes, DNS mappings and connection tables. Local provider paths relative to the original profile are unavailable inside that temporary home. Host listeners, system TUN, Tailscale and MITM are disabled.

The source snapshot under `concord/` comes from [Concord 1a5fa60](https://github.com/concord-net/concord/tree/1a5fa60285bc2a864a5cd539c55a81f13b31eba0), the submodule pinned by that FlClash release. It includes the Cargo workspace, locked dependencies, upstream vendor patches and notices. The small engine patch in [patches/concord-packet-tunnel.patch](../patches/concord-packet-tunnel.patch) is already applied. It exposes the per-engine tunnel and accepts an in-memory profile without persisting the YAML. The host adapter lives in `src/`. The picker uses the same per-session Concord engine for group snapshots, selection and latency checks. No controller port is opened. In-memory reload checks the candidate’s actual group members before installing it. Errors keep the previous runtime in place. Connection snapshots and disconnect requests are limited to guest flows on the current VM’s packet interface. See [Concord's license](concord/LICENSE) and [third-party notices](concord/THIRD_PARTY_NOTICES.md).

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
