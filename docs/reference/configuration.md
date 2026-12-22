# 配置与 Smart 托管参考

## 存储与导入

`ProfileStore` 使用独立目录 `filesDir/profiles-v2/`：`index-v3.json` 保存索引 `schema: 3`、当前激活 ID、每项名称、来源/更新元数据、Smart 路由偏好，以及当前快照、已验证快照与 LKG 快照引用；订阅 YAML 原样存入 `snapshots/<UUID>.yaml`，快照不可变。所有变更先写临时文件并 fsync，再通过原子替换 `index-v3.json` 作为唯一发布点；发布成功后清理已退出引用的快照，失败时回收本次候选快照且不改变索引。配置 ID 保持稳定，重命名只更新显示名。不读取、不迁移、也不删除旧版 `filesDir/profiles/`、`filesDir/profile-versions/`、旧 `index.json` 或旧偏好残留数据。UI 层零 `libentry.so` 依赖；完整解析与配置校验由扩展内 Go 在启动或已认证热加载时完成。

导入入口为 URL、本地 `.yaml/.yml` 文件、剪贴板、扫码以及系统外部分享。URL 导入与来源更新统一使用 `ClashMeta/1.0 Cexing/<应用版本>` 请求头，下载响应按字符串读取并受 15 MiB 源文件上限约束；自动命名不取自 URL 令牌。文件导入通过 `BoundedFileReader` 读取，写入使用有界异步短写循环。新来源先写入唯一 UUID 候选快照、fsync、关闭，再登记元数据并原子发布索引；提交前取消或失败只清理本次创建的候选快照与索引条目，不触碰旧来源或其他并发导入。进程崩溃时残留候选快照不会被索引引用，也不会覆盖既有快照或名称。导入错误只展示固定类别和合法 HTTP 状态码，日志不含原异常、URL、正文或路径。

### 启动快照与 LKG 语义

- 启动时 `VpnController` 捕获当前/LKG 快照引用与精确 `HOST_SETTINGS` JSON（含本次 IPv6），扩展只读取 WANT 中的这些引用并把同一设置原文交给 Go；扩展不写索引。没有可用快照时归入既有配置失败类别并引导导入。当前快照解析失败时只重试同一来源 LKG，沿用同一设置与 AI 偏好。启动成功后宿主以 `configurationIdentity(content, HOST_SETTINGS)` 对照 `/ohos/session.configDigest`，确认实际启动的是当前还是 LKG 快照，再按快照 ID 调用 `ProfileStore.markVerifiedContent` 提交验证结果；只有已验证 ID 等于当前快照时列表才显示已验证。
- 首次验证时 LKG 可指向当前快照；后续 LKG 指向上一份已验证快照。`ProfileStore.commitDownloaded` 只用于离线或非激活订阅更新：写入新候选快照并标记未验证，保留原 LKG。
- `ProfileStore.commitVerifiedCandidate` 先写入候选快照，再仅在内核确认应用且当前快照仍等于提交前基线时一次性原子更新索引：提交当前快照、元数据与已验证快照，LKG 指向上一份已验证快照；写索引失败则回收候选快照。旧的当前快照若退出全部引用会在成功后清理，迟到结果不能覆盖后来写入的新内容。

## Smart 托管渲染

导入任何 Clash/Mihomo 订阅后，内核 `renderSmartConfig` 从原文只保留 `proxies` 与 `proxy-providers`，丢弃上游的 `rules`、`proxy-groups`、`dns`、`sniffer`、`listeners`、顶层代理端口、独立服务端、`tunnels` 与 `tun` 设置，再生成统一托管配置：

- **日常代理组**：`国外流量` 为 `select` 组，包含 `自动优选`（`type: smart` 统计权重，`interval: 600`、`empty-fallback: REJECT`）和普通节点；代理节点少于两个但存在 provider 时仍生成自动组。Smart 组可同时写入内联 `proxies` 与 `proxy-providers` 的 `use`；普通自动组覆盖内联与 provider 两类来源，`filter`/`exclude-filter` 由既有地区/信息规则生成并排除信息条目。`tcp-concurrent: false`、`disable-keep-alive: true`、`unified-delay: true`。Smart 组固定 `uselightgbm: false`、`collectdata: false`、`lgbm-auto-update: false`、`prefer-asn: false`，保持统计权重策略；不分发 `Model.bin`，provider 路径检查拒绝 `Model.bin` 等保留文件名，HAP 打包排除模型文件。
- **独立 AI 出口**：通用 `AI 出口` 覆盖 OpenAI/ChatGPT、Claude、Gemini 与 Copilot 等 AI 服务规则，可选 `自动优选`、固定节点或暂停（`REJECT`）。`OpenAI`、`Claude`、`Gemini` 可分别单独固定节点、返回自动优选或暂停；固定节点在全量节点名中匹配内联节点或 provider 节点，订阅更新后不存在时只将该组降级为 `REJECT`。`needs_selection` 在应用配置并由 Go 检查实际分组成员后依据真实成员判断，不阻断 VPN 启动或日常连接。默认自动候选只接受明确识别的非香港节点，并从 provider 过滤规则中排除明确标注的信息条目。已删除旧的 `manualOnlyProxies` 持久化字段与渲染字段，旧索引中的该字段会被忽略。
- **离线规则**：`core/rulecatalog/data/domains.json` 编译内置为 `managed-rules/*.mrs`（OpenAI、Claude、Gemini、AI 分类、Google CN、YouTube、国内分类与本地私网 CIDR），运行时写入 `home/managed-rules/` 并记录 manifest 摘要；常规 `.mrs` 损坏或目录升级时自动重建，符号链接或非普通文件拒绝加载。规则按本地与私网直连、AI 服务、Google CN 直连、YouTube、国内直连、可选的 `GEOIP,CN,DIRECT,no-resolve`（仅存在经 `GeoDataAssets` 播种并校验的非空 `geoip.metadb` 时）到 `MATCH,国外流量` 排序；旧沙箱 GeoData 文件保留不删除；AI 规则附带 UDP 拒绝兜底，末尾统一 `NETWORK,UDP,REJECT`，防止节点失效时静默回落直连。
- **DNS 与连接默认值**：固定 `fake-ip`、`respect-rules`，默认 DoH 经 `国外流量` 发出；直连 DoH 与代理节点解析走内置国内默认值或设置中的自定义 `directDns`；AI 与普通域名按规则命中侧生成有序 `nameserver-policy`。Smart 渲染器生成启用状态的 `sniffer` 块，平台投影补齐 TLS/HTTP/QUIC 端口、`override-destination` 与私网跳过段。
- **节点校验**：没有任何可用节点或 provider 的导入不能启动内核；导入阶段先做轻量文本校验，完整 Mihomo 解析与 provider 检查由 Go 完成。

调用参数只保留 `aiPolicy`；旧索引中的常量 `strategy` 等测试/历史字段被忽略并移除，全部订阅均按 Smart 托管渲染。输入 `listeners[].type=tun` 在渲染前明确拒绝；其他订阅 inbound/tunnels 被 Smart 渲染丢弃，不再进入运行配置。

## 订阅服务额度与到期

`subscription-userinfo` 头名不区分大小写，字段按非负安全整数的字节数和 Unix 秒解析；NaN、Infinity、空值、负数、超范围及冲突重复字段不当作 0。原四字段继续兼容，可选 `sub.validity` 保存每字段是否有效、头的 present/missing/invalid 状态和成功获取信息的 `fetchedAt`。旧缓存没有该记录时，只采用可确认的正值，0 与来源时间标未知；不会清空配置，后续正常更新补齐。

列表和详情共用状态计算。仅在总量、上传、下载均有效时显示剩余量；用尽与超额显式区分。只有正的有效到期秒数显示本地日期，过期显示“已过期”；0 和缺失不推断无限量或永久有效。单位使用 MiB/GiB，字段未知显示“未提供”，不以文件大小或修改时间代替。

订阅信息时间随来源元数据保存；界面刷新和前台重入不刷新它。成功更新缺头或无效头时使用本次未知状态，不复用旧值冒充新信息；下载或发布失败保持旧值、旧时间及当前快照。前台重入只重新计算时间状态，不增加后台轮询。

## 激活、更新与热重载

所有订阅激活、手动/自动更新、AI 出口修改、删除/重命名与热重载由 `ManagedRouting` 串行队列提交，页面只发起操作并展示结果。启动与重载共用 `mode`、`logLevel`、`logToFile`、`aiPolicy`、`directDns` 字段；启动专属 payload 另带宿主确认的 `mixedPort`、`allowLan` 与 `ipv6`，重载 payload 刻意省略 `mixedPort`、`allowLan` 与 `ipv6`，由 Go 保持本次原生启动已确认的凭据/授权值。订阅下载在队列外完成；入队后重新读取来源 ID、激活项、VPN 会话与快照基线，再决定在线或离线提交。

- **在线应用**：`ManagedRouting` 读取受认证 `/ohos/session` 的 active 会话、修订号 `configRevision` 与摘要，计算 `configurationIdentity(content, overrides)`（`SHA-256(content + "\n--cexing-overrides--\n" + overrides)`），调用 `CoreApi.applyConfigText(content, expectedSession, expectedRevision, overrides)` 发送仅含 `payload`、`expectedSession`、`expectedRevision` 与可选 `overrides` 的 `PUT /configs`。Go 在运行锁内核对会话与修订号，应用成功后递增修订号并发布摘要。2xx 为 `applied`，非 2xx 为 `rejected`；凭据不可用或传输失败为 `unknown`。
- **复核与恢复**：成功或传输超时后再次读取 `/ohos/session`；只有同一 active 会话、`configRevision` 等于预期加一且 `configDigest` 等于本次身份才算 `applied`，否则按 `unknown` 处理。落盘失败或结果不明时，用最近已保存的有效快照做一次带当前会话/修订号的恢复 PUT；恢复仍未确认时通过现有启停入口执行一次受控重连。晚到的原请求携带旧修订号，会被 Go 拒绝，不能覆盖恢复结果；上述任一路径均不提交未确认的偏好、激活状态或快照。
- **激活订阅**（`activateProfile`）：已连接时目标快照必须确认应用后才写入激活选择、验证快照与状态代次；失败保持原激活项。未连接且不在 Connecting/Disconnecting 时只记录选择；连接过渡期返回拒绝。
- **修改 AI 出口**（`updateAiPolicy`）：已连接时先以候选偏好重载，只有确认应用才写入偏好并刷新验证快照；未确认时按上述恢复流程处理，保持旧偏好与已保存运行配置。未连接时只保存偏好，下次连接生效。连接过渡期拒绝。
- **更新订阅**（`updateProfileFromOrigin`）：先下载候选。激活订阅在线时必须确认应用且当前快照仍等于提交前基线（`commitVerifiedCandidate`）才提交当前快照并更新 LKG 为上一已验证快照；未确认、迟到结果或提交冲突按恢复流程处理且不覆盖当前内容。非激活订阅或离线允许提交时走 `commitDownloaded`，候选标记未验证并保留原 LKG。`AutoUpdater` 传入 `allowOfflineCommit=false`，断开时不会提交未验证下载。
- **删除与重命名**：与激活/更新共用同一串行队列；删除激活项且 VPN 非断开时拒绝，重命名只更新显示名并保持配置 ID 不变。
- **自动更新**：`AutoUpdater` 仅在 VPN 会话 active 期间做检查，固定每 60 分钟检查一次；默认关闭，开启后间隔可选 12/24/48/72 小时。仅对激活且有来源 URL 的订阅生效；只有确认应用才记录 `succeededAt`，未应用记录失败并保留当前运行配置，列表提供手动重试。自动更新关闭或 VPN 停止后定时器停止。

Go 返回 `applied` 只表示解析通过并执行 `ApplyConfig`；provider 加载或真实网络转发仍需独立验证。Controller 会话、payload/session 校验及错误码见 [Controller 契约](controller.md#配置重载接口)。

## 平台强约束与设置

Controller 固定为 `127.0.0.1:9090`、运行态注入应用 Secret、CORS 仅允许同源，`external-ui` 固定为宿主管理的 `ui` 且禁用上游自动下载；Controller TLS/Unix/pipe 等替代入口关闭。内核自动建 TUN、`iptables` 与系统时间写入关闭。订阅 `listeners[].type=tun` 明确拒绝。系统 fd 的 TUN 参数固定为 gVisor、`172.19.0.1/30`、MTU 1400；开启宿主 IPv6 时另加 `fdfe:dcba:9876::1/126` 与 `[::]:53`，关闭时两者均不设置。运行中 IPv6 服从已建立系统 TUN 的会话快照。

局域网代理首次安装默认关闭。旧版本 `allowLan=true` 没有独立授权记录 `allowLanConfirmed`，升级后按关闭读取；用户须在“网络设置”确认共享风险，开启或关闭立即保存授权，下次启动 VPN 生效。关闭保存失败时保留“原授权仍可能有效”的提示并阻止未确认状态下的新连接，用户须再次关闭重试；当前会话不会自动停止共享。其他设置保存不授予局域网权限，订阅与托管渲染也不能覆盖宿主 LAN 决策。已认证 REST 重载继承本次原生启动的 LAN 与 mixed 端口，请求不得更改这两项。

订阅、托管渲染或用户设置都不能绕过平台投影；用户设置经宿主确认后仅覆盖 `mode`、`log-level`、`mixed-port`、`allow-lan`、`ipv6`、Smart 路由偏好与 `logToFile` 等允许字段。`Log-level` 的默认 warning、PATCH 更新和日志落盘边界见[诊断参考](diagnostics.md)。

### 设置保存与连接快照

偏好保存在独立 `cexing_settings_v1` Preferences 库，保留旧偏好库不迁移、不删除。普通设置使用 `Settings.save(context, settings, fields)`，只提交明确修改的字段；同进程所有偏好写入（包括 LAN 独立授权流程）串行等待异步 flush，确认完成后才反馈成功。等待中的 Preferences 缓存不作为已保存值；失败恢复缓存并回滚写入，跨页进入先等待队列并读回确认快照。每次启动的系统配置和 `HOST_SETTINGS` 来自同一份主进程已确认快照；VPN Extension 不跨进程重用 Preferences 缓存。

修改 IPv6、按应用范围、mixed 端口、LAN、日志级别、`logToFile` 或自定义直连 DoH 后，界面显示“重连应用”入口；`Settings.restartKey` 只比较这些需要新系统 TUN/内核启动的字段。保活、自动更新、自动恢复和首页即时代理模式不产生重连提示。取消重连不修改已保存偏好，也不重启当前连接。

新建、更新或下载的配置上限为 15 MiB 原文，生成与传输 YAML 上限为 16 MiB；Controller JSON 传输限额独立计入包装与最坏转义，解码后仍严格限制 YAML 字节，不静默截断。

## 验收

合成回归覆盖导入/更新/重命名/删除、不可变快照索引与 LKG、离线/在线提交与落盘失败回收、订阅额度解析、Smart 渲染分组/规则排序与 provider 候选、AI 固定节点降级、带修订号的串行配置事务、超时复核与恢复 PUT、连续受控重连、迟到请求拒绝、LKG 竞态与回退、离线 `.mrs` 自愈、平台字段投影和网络范围。云端构建与 mock 回归不替代真机上的启动、热重载、停止确认与实际转发验收，按 [设备指南](../how-to/device.md) 执行。
