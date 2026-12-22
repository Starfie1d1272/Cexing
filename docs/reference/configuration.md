# 配置与 Smart 托管参考

## 存储与导入

`ProfileStore` 使用独立目录 `filesDir/profiles-v2/`：`index.json` 保存索引、当前激活项、每项来源与 Smart 路由偏好，`items/<file>.yaml` 保存当前快照，`items/<file>.yaml.lkg` 保存上一份可用快照（LKG）。目录内的临时文件经 fsync 后原子替换，不读取、不迁移、也不删除旧版 `filesDir/profiles/` 或 `filesDir/profile-versions/` 残留数据。UI 层零 `libentry.so` 依赖；完整解析与配置校验由扩展内 Go 在启动或已认证热加载时完成。

导入入口为 URL、本地 `.yaml/.yml` 文件、剪贴板、扫码以及系统外部分享。URL 导入与来源更新统一使用 `ClashMeta/1.0 Cexing/<应用版本>` 请求头，下载响应按字符串读取并受 15 MiB 源文件上限约束；自动命名不取自 URL 令牌。文件导入通过 `BoundedFileReader` 读取，写入使用有界异步短写循环。新来源先以唯一名称写入临时文件、fsync、关闭并登记元数据，再同步 rename 发布；提交前取消或失败只清理本次创建的临时文件与索引条目，不触碰旧来源或其他并发导入。进程崩溃时多文件不保证原子提交，残留临时文件不覆盖既有名称，重试选择新后缀。导入错误只展示固定类别和合法 HTTP 状态码，日志不含原异常、URL、正文或路径。

### 启动快照与 LKG 语义

- 启动时 `CexingVpnAbility` 读取当前激活订阅快照；当前快照缺失或损坏时回退同一订阅的 LKG；无激活订阅时依次使用内置 `override.yaml` 和最小默认配置。启动成功后用 `ProfileStore.markVerifiedContent` 记录实际送交内核的验证快照：LKG 更新为该快照，只有当当前文件仍等于该快照时才标记 `verified=true`。
- `ProfileStore.commitDownloaded` 只用于离线提交或非激活订阅更新：当前已验证内容转入 LKG，新内容作为未验证当前快照保存。
- `ProfileStore.commitVerifiedCandidate` 仅在内核确认候选已应用且当前文件仍等于提交前基线时，才一起更新当前快照、LKG、元数据与验证标记；迟到的验证结果不能覆盖后来写入的新内容。

## Smart 托管渲染

导入任何 Clash/Mihomo 订阅后，内核 `renderSmartConfig` 从原文只保留 `proxies` 与 `proxy-providers`，丢弃上游的 `rules`、`proxy-groups`、`dns`、`sniffer`、`listeners`、顶层代理端口、独立服务端、`tunnels` 与 `tun` 设置，再生成统一托管配置：

- **日常代理组**：`国外流量` 为 `select` 组，包含 `自动优选`（`type: smart` 统计权重，`interval: 600`、`empty-fallback: REJECT`）和普通节点；代理节点少于两个时直接列出节点。`tcp-concurrent: false`、`disable-keep-alive: true`、`unified-delay: true`。Smart 组固定 `uselightgbm: false`、`collectdata: false`、`lgbm-auto-update: false`，保持统计权重策略；不分发 `Model.bin`，provider 路径检查拒绝 `Model.bin` 等保留文件名，HAP 打包排除模型文件。
- **独立 AI 出口**：通用 `AI 出口` 覆盖 OpenAI/ChatGPT、Claude、Gemini 与 Copilot 等 AI 服务规则，可选 `自动优选`、固定节点或暂停（`REJECT`）。`OpenAI`、`Claude`、`Gemini` 可分别单独固定节点、返回自动优选或暂停；单项固定节点在订阅更新后不存在时只将该组降级为 `REJECT` 并标记 `needs_selection`，不阻断 VPN 启动或日常连接。默认自动从非香港地区节点候选，排除明确标注为信息条目的订阅元数据节点。已删除旧的 `manualOnlyProxies` 持久化字段与渲染字段，旧索引中的该字段会被忽略。
- **离线规则**：`core/rulecatalog/data/domains.json` 编译内置为 `managed-rules/*.mrs`（OpenAI、Claude、Gemini、AI 分类、Google CN、YouTube、国内分类与本地私网 CIDR），运行时写入 `home/managed-rules/` 并记录 manifest 摘要；常规 `.mrs` 损坏或目录升级时自动重建，符号链接或非普通文件拒绝加载。规则按本地与私网直连、AI 服务、Google CN 直连、YouTube、国内直连、可选的 `GEOIP,CN,DIRECT,no-resolve`（存在固定 `geoip.metadb` 时）到 `MATCH,国外流量` 排序；AI 规则附带 UDP 拒绝兜底，末尾统一 `NETWORK,UDP,REJECT`，防止节点失效时静默回落直连。
- **DNS 与连接默认值**：固定 `fake-ip`、`respect-rules`，默认 DoH 经 `国外流量` 发出；直连 DoH 与代理节点解析走内置国内默认值或设置中的自定义 `directDns`；AI 与普通域名按规则命中侧生成有序 `nameserver-policy`。Smart 渲染器生成启用状态的 `sniffer` 块，平台投影补齐 TLS/HTTP/QUIC 端口、`override-destination` 与私网跳过段。
- **节点校验**：没有任何可用节点或 provider 的导入不能启动内核；导入阶段先做轻量文本校验，完整 Mihomo 解析与 provider 检查由 Go 完成。

`ManagedOptions` 还接受升级前索引遗留的 `strategy` 字段，但一律忽略，全部订阅均按 Smart 托管渲染。输入 `listeners[].type=tun` 在渲染前明确拒绝；其他订阅 inbound/tunnels 被 Smart 渲染丢弃，不再进入运行配置。

## 订阅服务额度与到期

`subscription-userinfo` 头名不区分大小写，字段按非负安全整数的字节数和 Unix 秒解析；NaN、Infinity、空值、负数、超范围及冲突重复字段不当作 0。原四字段继续兼容，可选 `sub.validity` 保存每字段是否有效、头的 present/missing/invalid 状态和成功获取信息的 `fetchedAt`。旧缓存没有该记录时，只采用可确认的正值，0 与来源时间标未知；不会清空配置，后续正常更新补齐。

列表和详情共用状态计算。仅在总量、上传、下载均有效时显示剩余量；用尽与超额显式区分。只有正的有效到期秒数显示本地日期，过期显示“已过期”；0 和缺失不推断无限量或永久有效。单位使用 MiB/GiB，字段未知显示“未提供”，不以文件大小或修改时间代替。

订阅信息时间随来源元数据保存；界面刷新和前台重入不刷新它。成功更新缺头或无效头时使用本次未知状态，不复用旧值冒充新信息；下载或发布失败保持旧值、旧时间及当前快照。前台重入只重新计算时间状态，不增加后台轮询。

## 激活、更新与热重载

所有订阅激活、手动/自动更新、AI 出口修改与热重载由 `ManagedRouting` 串行队列提交，页面只发起操作并展示结果。启动与重载共用 `mode`、`logLevel`、`logToFile`、`aiPolicy`、`directDns` 字段；启动专属 payload 另带宿主确认的 `mixedPort`、`allowLan` 与 `ipv6`，重载 payload 刻意省略 `mixedPort` 与 `allowLan`，由 Go 保持本次原生启动已确认的凭据/授权值。

- **在线应用**：`ManagedRouting` 先读取受认证 `/ohos/session` 的 active 会话，计算 `configurationIdentity(content, overrides)`（`SHA-256(content + "\n--cexing-overrides--\n" + overrides)`），调用 `CoreApi.applyConfigText(content, expectedSession, overrides)` 发送仅含 `payload`、`expectedSession` 与可选 `overrides` 的 `PUT /configs`。2xx 为 `applied`，非 2xx 为 `rejected`；凭据不可用或传输失败为 `unknown`。
- **超时核实**：`unknown` 时再次读取 `/ohos/session`；若仍是同一 active 会话且 `configDigest` 等于本次计算的身份则视为 `applied`，同会话但摘要不同视为 `rejected`，会话已变/不可达保留 `unknown`。Go 在成功应用配置、日志策略与托管状态后以客户端原始 `overrides` 字符串计算并发布同一摘要。
- **激活订阅**（`activateProfile`）：已连接时目标快照必须由 Go 确认应用后才写入激活选择、验证快照与状态代次；失败保持原激活项。未连接且不在 Connecting/Disconnecting 时只记录选择；连接过渡期返回拒绝。
- **修改 AI 出口**（`updateAiPolicy`）：已连接时先以候选偏好重载，只有 `applied` 才写入偏好并刷新验证快照，失败保持旧偏好和旧运行配置；未连接时只保存偏好，下次连接生效。连接过渡期拒绝。
- **更新订阅**（`updateProfileFromOrigin`）：先下载候选。激活订阅在线时必须应用成功且当前文件仍等于提交前基线（`commitVerifiedCandidate`）才提交当前快照/LKG；`rejected`/`unknown` 或迟到结果不覆盖当前内容。非激活订阅或离线允许提交时走 `commitDownloaded`。`AutoUpdater` 传入 `allowOfflineCommit=false`，断开时不会提交未验证下载。
- **自动更新**：`AutoUpdater` 仅在 VPN 会话 active 期间做检查，固定每 60 分钟检查一次；默认关闭，开启后间隔可选 12/24/48/72 小时。仅对激活且有来源 URL 的订阅生效；只有 `applied` 记录 `succeededAt`，`rejected`/`unknown` 记录失败并保留当前运行配置，列表提供手动重试。自动更新关闭或 VPN 停止后定时器停止。

Go 返回 `applied` 只表示解析通过并执行 `ApplyConfig`；provider 加载或真实网络转发仍需独立验证。Controller 会话、payload/session 校验及错误码见 [Controller 契约](controller.md#配置重载接口)。

## 平台强约束与设置

Controller 固定为 `127.0.0.1:9090`、运行态注入应用 Secret、CORS 仅允许同源，`external-ui` 固定为宿主管理的 `ui` 且禁用上游自动下载；Controller TLS/Unix/pipe 等替代入口关闭。内核自动建 TUN、`iptables` 与系统时间写入关闭。订阅 `listeners[].type=tun` 明确拒绝。系统 fd 的 TUN 参数固定为 gVisor、`172.19.0.1/30`、MTU 1400；开启宿主 IPv6 时另加 `fdfe:dcba:9876::1/126` 与 `[::]:53`，关闭时两者均不设置。运行中 IPv6 服从已建立系统 TUN 的会话快照。

局域网代理首次安装默认关闭。旧版本 `allowLan=true` 没有独立授权记录 `allowLanConfirmed`，升级后按关闭读取；用户须在“网络设置”确认共享风险，开启或关闭立即保存授权，下次启动 VPN 生效。关闭保存失败时保留“原授权仍可能有效”的提示并阻止未确认状态下的新连接，用户须再次关闭重试；当前会话不会自动停止共享。其他设置保存不授予局域网权限，订阅与托管渲染也不能覆盖宿主 LAN 决策。已认证 REST 重载继承本次原生启动的 LAN 与 mixed 端口，请求不得更改这两项。

订阅、托管渲染或用户设置都不能绕过平台投影；用户设置经宿主确认后仅覆盖 `mode`、`log-level`、`mixed-port`、`allow-lan`、`ipv6`、Smart 路由偏好与 `logToFile` 等允许字段。`Log-level` 的默认 warning、PATCH 更新和日志落盘边界见[诊断参考](diagnostics.md)。

### 设置保存与连接快照

普通设置使用 `Settings.save(context, settings, fields)`，只提交明确修改的字段；同进程所有偏好写入（包括 LAN 独立授权流程）串行等待异步 flush，确认完成后才反馈成功。等待中的 Preferences 缓存不作为已保存值；失败恢复缓存并回滚写入，跨页进入先等待队列并读回确认快照。每次启动的系统配置和 `HOST_SETTINGS` 来自同一份主进程已确认快照；VPN Extension 不跨进程重用 Preferences 缓存。

修改 IPv6、按应用范围、mixed 端口、LAN、日志级别、`logToFile` 或自定义直连 DoH 后，界面显示“重连应用”入口；`Settings.restartKey` 只比较这些需要新系统 TUN/内核启动的字段。保活、自动更新、自动恢复和首页即时代理模式不产生重连提示。取消重连不修改已保存偏好，也不重启当前连接。

新建、更新或下载的配置上限为 15 MiB 原文，生成与传输 YAML 上限为 16 MiB；Controller JSON 传输限额独立计入包装与最坏转义，解码后仍严格限制 YAML 字节，不静默截断。

## 验收

合成回归覆盖导入/更新/重命名/删除与 LKG、订阅额度解析、Smart 渲染分组与规则排序、AI 固定节点降级、串行配置事务、超时摘要核实、LKG 竞态与回退、离线 `.mrs` 自愈、平台字段投影和网络范围。云端构建与 mock 回归不替代真机上的启动、热重载、停止确认与实际转发验收，按 [设备指南](../how-to/device.md) 执行。
