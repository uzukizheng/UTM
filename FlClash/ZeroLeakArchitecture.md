# UTM FlClash 零泄漏（Fail-Closed）纵深防御架构与红线契约

本文档系统阐述 `UTM FlClash`（macOS Apple Virtualization 生产形态）的**零 IP / DNS / WebRTC 泄漏纵深防御架构**，并明确界定**四条绝不可因「兼容性便利」而退让的 Fail-Closed 安全红线**，供后续迭代、安全审计与 AI 辅助评审（见仓库根 [AGENTS.md](../AGENTS.md)）作为唯一事实依据。

关联文档：[快速上手与使用说明](README.md) · [从域名查询到出站连接](NetworkRules.md) · [离线 HTML 规则手册](NetworkRules.html)

---

## 一、核心设计目标与生产威胁模型

`UTM FlClash` 面向如下典型高敏生产环境设计：

1. **虚拟化后端**：**Apple Virtualization**（`UTMAppleVirtualMachine` + `VZFileHandleNetworkDeviceAttachment`），不启动任何宿主系统级 TUN、宿主监听端口或全局代理守护进程。
2. **业务路由模型**：**默认 `MATCH` 全量走代理，仅显式白名单走 `DIRECT`**（如企业内网办公域名与内网网段）。
3. **宿主机网络环境**：宿主机 Mac 常驻企业级 **SmartVPN / iOA（`utun` 虚拟网卡 + `SCDynamicStore` 分流 DNS）**，并在办公过程中**频繁热插拔切换有线网卡（`enX`）与无线 Wi-Fi（`en0`）**。

在此模型下，防泄漏的核心铁律是 **Fail-Closed（故障闭锁）**：

> **任何客机（Guest VM）未匹配规则、代理节点故障、配置语法歧义、代理组误选 `DIRECT`、未固定出口的引导资源异常或 Fake-IP 缓存失配，唯一合法的结果都是「拒绝客机连接 / 客机断网」，在任何条件下都绝不允许将客机流量静默降级为宿主机公网直连或向非授权上游泄漏客机 DNS 查询。**

### 威胁边界澄清：严防「客机流量」，不折腾「宿主机控制面流量」（防过度设计踩坑）

在安全设计与代码审查时，必须严格区分**客机数据面（Guest Data/DNS Plane）**与**宿主机控制面（Mac Host Control Plane）**：

- **必须 100% 严防的对象（客机数据面）**：从虚拟机唯一虚拟网卡进入的一切 TCP / UDP / ICMP / DNS 报文。它们携带客机内的会话凭据、API Key、浏览器指纹与访问目标，即使面对第三方订阅转换器生成的怪异 YAML（如重复大小写键、单行标量 `payload`、`proxy-providers` 混入 `direct` 节点与自动组重名），也绝不能误走 `DIRECT` 或误入宿主机 `dns_open(NULL)`。
- **按宿主机常规应用处理的对象（宿主机控制面，同 UTM Remote）**：宿主机 Mac 本身已常驻 SmartVPN、UTM Remote Server/Relay、订阅下载器与 WebDAV 备份。FlClash 在宿主机侧发起的**不含任何客机业务载荷或客机查询域名**的控制面请求——包括节点延迟测速 / 健康检查（`generate_204`）、监控面板「出口 IP / 服务连通性」手动检测，以及用户在开启「允许远程源」后显式为企业内网规则集配置 `proxy: DIRECT`（经宿主机 SmartVPN 拉取内网 `rule-provider`）——均属于宿主机自身合法控制流量。**切勿在后续迭代或审查中一刀切封死引擎 `Initiator::Other` 测速或显式 `provider.proxy: DIRECT` 拉取**，否则会破坏延迟测速、监控诊断与企业内网规则集拉取，却对客机防泄漏毫无增益。

---

## 二、五层纵深防御体系（Defense-in-Depth）

```text
[Apple VM 唯一 VirtIO 网卡]
        │  进程内私有 UnixDatagram 套接字对（无 vmnet / 无桥接 / 无多网卡 / 禁 USB 透传）
        ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ L0 虚拟硬件封闭层：单网卡硬门禁，核心启动或校验失败直接阻断开机，零 Shared 回退 │
├────────────────────────────────────────────────────────────────────────────┤
│ L1 配置清洗与来源封锁层：                                                    │
│    • 默认开启「仅限本地配置」封死远程订阅 / 外部 Provider / 隐式 Geo 数据库下载   │
│    • rules 与全部 sub-rules 强制追加 MATCH,REJECT；empty-fallback 强制 REJECT │
│    • 对齐 Concord 宽松标量转型，剥离自动组/隐藏组内 DIRECT/COMPATIBLE/rematch   │
│    • 剥离全部 interface-name / routing-mark / tun / listeners / experimental │
├────────────────────────────────────────────────────────────────────────────┤
│ L2 Split-DNS 三值遮蔽与零引导泄漏层：                                        │
│    • any:53 全端口透明劫持（客机手写 8.8.8.8 同样强制接管）                    │
│    • Kleene 三值逻辑顺序评估首条 MATCH 前全部规则，前置代理/组合规则严格遮蔽直连 │
│    • 仅本地显式 DOMAIN 与多标签 DOMAIN-SUFFIX 直连规则授权调用宿主 dns_open    │
│    • 外部 DNS 强制绑定代理出口 (#RULES)，proxy-server-nameserver 强制 refused │
│    • 拦截直连 853/784/8853 与主流及已配置 DoH 端点（443 域名/子域/IP）          │
├────────────────────────────────────────────────────────────────────────────┤
│ L3 解析后二次验真与出站否决层（Post-DNS & Egress Veto）：                     │
│    • Fake-IP / 域名在 DIRECT 解析出真实 IP 后，二次核验全部候选 IP              │
│    • 封锁本机全部接口 IP、回环、链路本地、组播、198.18.0.0/15 及 IPv6 过渡/IP4P │
│    • WebRTC 保护默认封锁客机全部 UDP 直连（含 QUIC/STUN）及 TCP STUN/TURN 端口  │
│    • 外部 ICMP Echo 须通过 TCP+UDP 双重显式 IP/MATCH DIRECT 校验并限流 16 并发  │
├────────────────────────────────────────────────────────────────────────────┤
│ L4 运行时热切清洗与 SmartVPN / 有线↔无线漫游层：                              │
│    • 切节点 / 同名节点改 IP:Port / 改静态 hosts 即刻掐断旧连接并重置池与缓存    │
│    • DoH HTTP/2 超时取消即刻剔除死连接；host_dns 有界排队防切网瞬时 SERVFAIL    │
│    • DIRECT 套接字不绑死物理网卡，天然沿系统路由进入 SmartVPN utun 并跨网卡漫游 │
└────────────────────────────────────────────────────────────────────────────┘
```

### L0：虚拟硬件封闭与无回退门禁
- **私有内存级二层链路**：每台 Apple VM 仅挂载一张基于进程内 `socketpair(AF_UNIX, SOCK_DGRAM)` 的 `VZFileHandleNetworkDeviceAttachment`（[UTMFlClashNetwork.swift](../Services/UTMFlClashNetwork.swift)、[lib.rs](src/lib.rs)），每台 VM 拥有完全独立的 Rust `concord_netstack` 用户态协议栈、连接表与临时目录，两台 VM 之间不存在二层交换机。
- **单网卡与外设封锁**：开启 FlClash 时保存或启动均强制校验 `networks.count == 1`，同时禁用 USB 设备重定向（防止客机直插 USB 网卡绕过虚拟网关）。
- **零降级启动**：YAML 缺失、语法错误、节点选择失效或违反「仅限本地配置」时直接报错拒绝开机，绝不回退到 macOS `Shared`（`vmnet`）或桥接网络。

### L1：配置清洗、宽松语法对齐与外部资源封锁
- **默认「仅限本地配置」**（[sources.rs](src/sources.rs)）：每台 VM 按 UUID 独立保存授权，新 VM 与存量迁移 VM 默认开启。开启期间拒绝远程订阅、HTTP/File `proxy-providers` 与 `rule-providers`，并递归扫描顶层 `rules`、`sub-rules`、`nameserver-policy`、`fake-ip-filter`、`fallback-filter`，凡引用 `GEOSITE`、`IP-ASN` 或非 `LAN` 的 `GEOIP` 一律在建连前拦截（`LOCAL_ONLY`），杜绝引擎后台首次触发式下载数据库泄漏宿主机请求。
- **全路径 `MATCH,REJECT` 兜底**（[lib.rs](src/lib.rs)）：强制要求 `mode: rule` 且 `rules` 非空，并在顶层 `rules` 及每一条 `sub-rules` 子规则列表末尾强制追加 `MATCH,REJECT`，堵死 Concord 在规则表或 `rematch` 子规则走完（`Step::Done`）时默认回退 `DIRECT` 的行为。
- **零解析差异的自动组/隐藏组与 Provider 直连剥离**（[lib.rs](src/lib.rs)）：完全对齐 Concord 的首键优先大小写/下划线折叠顺序（`Fields::build`）与宽松标量解析规则（`to_bool` / `scalar_text`，兼容重复大小写键、`hidden: "true"`、标量 `proxies`/`use`/`payload`、`include-all: "true"`、数字节点名等 YAML 变体），将所有代理组的默认/直连型 `empty-fallback` 改写为 `REJECT`，从所有自动选组（`url-test` / `fallback` / `smart` / `load-balance`）、`hidden: true` 组及全部 `proxy-providers` 中剥离 `DIRECT`、`COMPATIBLE`、`type: direct`、`type: rematch` 节点（统一强制注入 `exclude-type: direct|rematch`，杜绝 Provider 同名节点遮蔽自动代理组）。
- **出站绑定与实验特性清零**（[lib.rs](src/lib.rs)）：大小写及下划线不敏感地清空 `general`、`proxies`、内联及远程 `proxy-providers`（强制写入 `override`）中的 `interface-name` 与 `routing-mark`，清空 `hosts: lan`、`tun`、`mesh`、`mitm`、`ntp`、`listeners` 及 `experimental`（永久关闭 `dialer-ip4p-convert`）。
- **引导期（Bootstrap）Fail-Closed**（[lib.rs](src/lib.rs)、[runtime.rs](concord/crates/tunnel/src/runtime.rs)）：当用户显式允许远程来源时，外部规则集与地理数据库仅允许经静态引导代理下载；若配置缺少可用静态引导代理，则 `Tunnel::resource_proxy()` 强制返回 `REJECT`（绝不返回 `None` 退回宿主机直连）。

### L2：Split-DNS 三值遮蔽与零引导泄漏
- **全端口 53 劫持与防缓存污染**：用户态网关匹配 `any:53` 拦截客机发往任意 IP 的 TCP/UDP 53 查询；宿主机分流 DNS 应答在核心侧设置 `cache: false`，切网或重连 VPN 后立即反映宿主机最新解析状态。
- **Kleene 三值逻辑规则遮蔽**（[host_dns.rs](src/host_dns.rs)）：对首条 `MATCH` 之前的所有规则按顺序做三值评估（`True` / `False` / `Unknown`）。排在前面的 `DOMAIN-KEYWORD`、`DOMAIN-WILDCARD`、`DOMAIN-REGEX`、内联 `RULE-SET` 或含端口/源条件的 `AND`/`OR`/`NOT` 代理规则若对某域名评估为 `True` 或 `Unknown`，会严格遮蔽排在后面的 `DOMAIN-SUFFIX,corp.test,DIRECT`，绝不越权提前交给宿主机 DNS。
- **最小权限宿主机分流 DNS**：唯有本地可信规则中显式声明的 `DOMAIN,<主机>,DIRECT` 与双标签以上 `DOMAIN-SUFFIX,<企业域>,DIRECT`（如 `woa.com`、`oa.com`）才会进入 `Route::Host`，每次新建独立句柄调用 macOS `dns_open(NULL)`（自动命中 SmartVPN 在 `SCDynamicStore` 注册的内网分流 DNS），超时或 `NXDOMAIN` 原样返回，绝不回退查询公网 DNS。
- **受保护上游与加密 DNS 防绕过**（[protection.rs](src/protection.rs)）：非内网白名单域名在需要真实解析时，全部经由匹配到的代理出口（`#RULES` 独立连接池，默认 `https://1.1.1.1/dns-query#RULES`）承载，剥离 `#DIRECT`、网卡后缀与 `fallback`，将 `system`/`dhcp` 改写为 `rcode://refused`，并将 `proxy-server-nameserver` 固定为 `rcode://refused`。同时默认拦截客机直连 `853/784/8853`（DoT/DoQ）与 `443` 上的主流及已配置 DoH 域名、子域名及解析器 IP。

### L3：解析后二次验真与出站否决（Post-DNS & Egress Veto）
- **抗 DNS Rebinding 与 Fake-IP 直连二次校验**（[route.rs](concord/crates/tunnel/src/route.rs)、[target.rs](concord/crates/tunnel/src/target.rs)）：即便某域名命中了 `DIRECT`（含 Fake-IP 模式下由 `pre_handle` 还原出域名的直连流），在完成真实 DNS 解析拿到全部候选 IPv4/IPv6 地址后，`target::judge` 与 `datagram_target` 会对每一个目标 IP 重新执行策略否决：
  - 封锁回环（`127.0.0.0/8`、`::1`）、未指定地址、广播、组播、链路本地与云元数据段（`169.254.0.0/16`、`fe80::/10`）、保留段（`0.0.0.0/8`、`240.0.0.0/4`）、Fake-IP 基准段（`198.18.0.0/15`）及当前活跃 Fake-IP 池；
  - 实时枚举宿主机 `interface_addrs()`，封锁宿主机所有物理与虚拟网卡自身的本机 IP（防止客机通过 DNS 重绑定或直连规则探测宿主机本地服务，同时放行发往企业内网远端 `10/8`、`100.64/10`、`9/8`、`30/8` 的合法业务流量）；
  - 解包并封锁伪装在 IPv6 过渡前缀中的私网/CGNAT/本机/受控地址：覆盖 IPv4-mapped（`::ffff:0:0/96`）、IPv4-compatible、RFC 6052/8215 NAT64（`64:ff9b::/96` 与 `64:ff9b:1::/48`）、6to4（`2002::/16`）、Teredo 与 IP4P（`2001:0::/32` 异或与非异或双形态）及 ISATAP（`*:5efe:*`）；
  - 对目标端口 `443` 的直连二次核验解析出的 IP 是否命中已知 DoH 解析器 IP 列表。
- **WebRTC 全协议栈封锁**：开启 WebRTC 防泄漏（默认开启）时，无条件禁止客机一切 UDP 直连（含 QUIC HTTP/3、局域网 UDP、任意非标端口 STUN/TURN），若命中的代理节点不支持 UDP 立即拒绝，绝不向后顺延匹配直连规则；同时拦截 TCP `3478`、`5349`、`19302–19309`。

### L4：运行时热切换清洗与 SmartVPN / 有线↔无线漫游
- **零残留连接切断**（[nodes.rs](src/nodes.rs)、[runtime.rs](concord/crates/tunnel/src/runtime.rs)）：手动或远程切换节点、自动组健康检查切流、热重载修改了同名节点 / `load-balance` 成员 / `dialer-proxy` 链式跳板的 `server:port` 或协议类型，或修改了直连域名及代理服务器域名的静态 `hosts` 映射时，立即关闭受影响（或整台 VM）的活动连接、重置多路复用会话池并清空 DNS 连接池与缓存。
- **有线 `enX` ↔ 无线 `en0` 切换与 SmartVPN 天然兼容**：
  - `DIRECT` 出站套接字不绑定特定物理接口（不调用 `IP_BOUND_IF`），因此白名单企业内网流量由 macOS 内核路由表自然送入 SmartVPN `utun` 隧道，有线与 Wi-Fi 反复切换时无需重启 VM；
  - `DohClient` 在 5s 查询截止时间取消时通过 `Drop` 守卫即时剔除绑定在旧网卡上的失效 HTTP/2 连接，避免长达 45s 的连接池假死（[doh.rs](concord/crates/dns/src/doh.rs)）；
  - `host_dns` 采用 32 槽位有界超时排队替代 0ms 瞬时拒绝，吸收切网与 VPN 重握手瞬间的内网 DNS 并发毛刺（[host_dns.rs](src/host_dns.rs)）；
  - `UTMFlClashSubnet` 自动忽略 `/1`..`/7` TUN 兜底路由，并在企业 VPN 下发全量 RFC1918（`10/8`、`172.16/12`、`192.168/16`）宽泛汇总路由时回退避让本机网卡子网与具体窄路由（`/17`..`/32`），确保进程内虚拟 `/30` 始终顺利开机（[UTMFlClashSubnet.swift](../Services/UTMFlClashSubnet.swift)）。

---

## 三、四大不可退让红线（特性而非 Bug —— 严禁在迭代中放宽）

在日常排障或代码审查中，以下四项表现**全部是刻意设计的零泄漏闸门**，绝不可将其当作「兼容性问题」修改放行：

| 现象 | 为什么这是必须保留的防泄漏特性（而非 Bug） | 正确配置方式 |
|---|---|---|
| **1. `select` 代理组（如 `PROXY` 或 `🎯 全球直连` 组）选中 `DIRECT` 时，走该组的流量与 DNS 100% 断网** | 代理组可被订阅默认项、配置模板或面板误触切到 `DIRECT`。一旦代理组选 `DIRECT` 也能放行直连数据流或外部/宿主 DNS，一次误点就会让全量 `MATCH,PROXY`（含字面量 IP、静态 `hosts` 与已缓存 Fake-IP）裸奔漏出宿主真实 IP。`enforce_packet_policy` 必须在客机 `Tun` 数据连接与内部 `#RULES` DNS 落到非显式 `,DIRECT` 规则（如代理组展开或 `type: direct` 节点）时统一硬拦截断网。 | 内网白名单必须在本地 YAML 或「虚拟机覆写 → 分流规则」中**直接写目标为 `DIRECT` 的显式规则**（如 `DOMAIN-SUFFIX,woa.com,DIRECT`、`IP-CIDR,10.0.0.0/8,DIRECT`），不要通过 `select` 代理组或 `type: direct` 节点中转直连。 |
| **2. 代理节点 `server:` 填域名（未配静态 `hosts`）时解析报 `Refused` / `IpNotFound`，即使关闭「DNS 防泄漏」开关也一样** | 建立代理隧道之前去解析代理服务器域名，请求必然先从宿主机真实网络/SmartVPN 裸发出去，直接向宿主网络暴露代理节点域名（Bootstrap 泄漏）。因此 `proxy-server-nameserver` 固定为 `rcode://refused`。 | 将代理节点的 `server:` 填写为字面量 IP 地址，或在配置 `hosts:` 段为该节点域名提供静态 IP 映射。 |
| **3. `RULE-SET,corp,DIRECT`、单标签后缀 `DOMAIN-SUFFIX,corp,DIRECT`、通配符或订阅中的 `DIRECT` 不会查询宿主机 SmartVPN DNS** | 若对规则集、通配符或单标签顶级域（如误写 `com` / `cn`）开放 `dns_open(NULL)`，一条宽泛规则就会把大量外部访问记录泄漏给宿主机/企业 DNS。 | 宿主机分流 DNS 严格遵循最小权限，请在本地 YAML 或 VM 覆写中使用 `DOMAIN,git.corp.com,DIRECT` 或**至少含两个标签**的 `DOMAIN-SUFFIX,corp.com,DIRECT`。 |
| **4. 宿主机侧返回 `198.18.0.0/15` 地址时无法按 `DIRECT` 直连** | `198.18.0.0/15` 是默认 Fake-IP 合成地址池；硬封锁该网段直连可彻底防止客机缓存的过期 Fake-IP 在核心重载/重启失配后裸发到宿主机物理网卡上暴露特征。 | 企业内网使用标准私网/内网段（如 `10/8`、`172.16/12`、`192.168/16`、`100.64/10`、`9/8`、`30/8`）均可正常直连。 |

---

## 四、存量原版 Apple Virtualization 虚拟机无损迁移清单

已有原版 `UTM.app` 创建的 Apple Virtualization 虚拟机（`.utm` 包）与 `UTM FlClash.app` **底层 100% 原生兼容**——虚拟磁盘、macOS 客机 `HardwareModel` / `MachineIdentifier` / `AuxiliaryStorage`（Apple ID 与登录态）、EFI 变量与网卡 `MacAddress` 均完整无损保留。按以下 5 步迁移即可零坑切换：

1. **先彻底关机并用 APFS 写时复制克隆进独立容器（< 0.1s、不额外占空间）**
   - 原版 `UTM.app` 容器位于 `~/Library/Containers/com.utmapp.UTM/Data/Documents/`，`UTM FlClash.app` 独立容器位于 `~/Library/Containers/com.utmapp.flclash.UTM/Data/Documents/`。
   - 切勿两个 App 同时打开同一个 `.utm` 包（macOS 上直接双击/拖入外部 `.utm` 默认是原地快捷引用；一旦保存为 `Mode = "FlClash"`，原版 `UTM.app` 因无此枚举将无法再打开该包）。先在原版 UTM 中将客机**完整关机**（不要保留暂停/休眠快照 `.vzvmsave`）并退出原版 UTM，执行：
     ```sh
     mkdir -p ~/Library/Containers/com.utmapp.flclash.UTM/Data/Documents
     cp -c -R ~/Library/Containers/com.utmapp.UTM/Data/Documents/你的虚拟机.utm \
              ~/Library/Containers/com.utmapp.flclash.UTM/Data/Documents/
     ```
2. **仅保留 1 张网卡并切换为 `FlClash`**：打开 `UTM FlClash.app` → 右键虚拟机「编辑 → 网络」，若旧 VM 有多张网卡先删至只剩 1 张，将网络模式改为 `FlClash`。
3. **选择本地可信 YAML**：存量 VM 默认开启「仅限本地配置」，点击「选择 YAML…」指定含有效 `rules` 的本地配置（代理节点 `server` 使用 IP 或静态 `hosts`）。
4. **重选一次 VirtioFS 共享目录（如有）**：共享目录与外置光驱的安全书签存储在旧 App 沙盒注册表内，不在 `.utm` 包里；若原 VM 配过共享文件夹，到「编辑 → 共享」重新点选一次即可。
5. **保持客机内自动 DHCP / 系统 DNS**：启动后客机网段会由原版 `192.168.64.x/24` 自动切换为 `192.168.127.2/30`（网关兼 DNS `192.168.127.1`）。确认客机网络为自动获取 IP/DNS，并关闭客机内部安装的二次代理或浏览器自定义加密 DoH。
