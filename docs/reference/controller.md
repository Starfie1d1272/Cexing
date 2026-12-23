# Controller 与面板宿主参考

当前锁定模块、生产 bridge 与四个 C ABI（`mihomoInit`、`mihomoStartTun`、`mihomoStop`、`mihomoFree`）是控制面事实来源；完整 ABI/线程与补丁契约见 [平台参考](platform.md#abi-与线程)。

## 地址、认证与存储

唯一 Controller 为 `http://127.0.0.1:9090` / `ws://127.0.0.1:9090`。禁用 TLS、Unix、pipe 等替代控制入口、Controller DoH 和未经认证的 debug。

Go 初始化是唯一写入方：使用系统密码学随机源生成 32 字节 Secret，以 64 位小写 hex 写入 `<filesDir>/controller-security/secret`。目录 0700、文件 0600，原子发布；缺失时首次生成，既有文件损坏或权限异常时拒绝启动，不能匿名回退。UI 与 VPN 扩展使用同一 entry 模块 `filesDir`。Secret 不经过配置、设置、ProfileStore、Want 或公开产物。这是应用 UID 沙箱隔离，不能抵御已控制本应用进程的攻击者。

原生 `CoreApi.getControllerAccess(): ControllerAccess | null` 返回内存中的 `{ httpBase, wsBase, secret }`；每次请求、首次 WS 和重连均重新读取。可用 `CoreApi.bindContext(context)` 明确绑定模块上下文；冷恢复自动取得 entry 模块上下文。尚未初始化、读取失败或凭据格式异常时返回 null（fail-closed）。

REST 与原生 WS 使用 `Authorization: Bearer <secret>`。浏览器 WS 只能使用上游支持的 `?token=<secret>`，仅用于 WS 握手；不得作为页面导航、公开配置、日志、持久化 URL、历史或分享链接。面板内存凭据注入与 URL/错误日志屏蔽由面板宿主落实。静态 `/ui/` 可以匿名加载，不能作为 API 探活成功证据。

## 会话权威

`GET /ohos/session` 是唯一的就绪依据，返回 `{ active, session?, configDigest?, configRevision }`：

- `startController()` 只建立 pending 会话；配置解析、`ApplyConfig` 与系统 fd gVisor TUN 全部成功后才 `activateControllerSession`，此时返回 32 位十六进制 `session`、64 位十六进制 `configDigest` 与从 0 开始的 `configRevision`；每次成功重载递增修订号。启动失败或 `mihomoStop` 立即失效并清空修订号。
- 会话激活时记录 `statistic.DefaultManager.Total()` 基线；`GET /ohos/traffic-total` 返回同一 `{ session, uploadTotal, downloadTotal }` 快照，累计值为当前总数减去该基线。`TrafficLedger` 仅在响应 `session` 与请求会话完全一致时记账并保留重置代次，页面/运行时在途回调同样核对同一会话。
- `GET /version` 仅返回构建/版本元数据，不能用于判定内核就绪。
- ArkTS `CoreApi.getSessionState()` 将响应归一为 `active` / `inactive` / `unreachable`；`inactive` 立即让连接状态失效，短暂 `unreachable` 需累计确认才视为断联。验证、恢复与停止核实均核对会话身份，旧会话或迟到结果被拒绝。
- HTTP 状态与配置恢复仍受宿主生命周期约束；会话 active 不代表真实转发健康，真实流量按设备指南验收。

## 配置重载接口

`PUT /configs` 与 `/configs/` 只接受 JSON 对象 `{ payload, expectedSession, expectedRevision, overrides? }`：

- `payload` 为待验证的 YAML 文本（上限 16 MiB），`expectedSession` 与整数 `expectedRevision` 必填；`overrides` 为 ArkTS 传入的 JSON 字符串。`DisallowUnknownFields`，不再接受 `path` 字段或 `force` 查询参数；请求带 query、旧字段、缺少字段或未知字段均返回 400。
- 服务端在运行锁内先检查初始化、Controller 运行状态、会话代次、`expectedSession` 与 `expectedRevision`；缺失、过期、旧修订号或会话未激活返回 409（旧修订返回 `stale configuration revision`）。应用成功后以原始 `identityOverrides` 计算摘要并递增修订号。`overrides` 中若提供 `allowLan` 或 `mixedPort`，必须与本次启动确认值一致，否则返回 400；否则由 Go 注入保持值并重新编码。LAN 授权与代理端口只能由宿主设置确认并重启 VPN 生效。
- `CoreApi.applyConfigText(content, expectedSession, expectedRevision, overrides?)` 发送 `payload`/`expectedSession`/`expectedRevision`/可选 `overrides`：2xx 返回 `applied`，非 2xx 返回 `rejected`，凭据不可用或传输失败返回 `unknown`。`ManagedRouting` 在成功或超时后以同一 active 会话、修订号加一与 `configurationIdentity` 对照 `/ohos/session` 复核；只有确认应用才提交对应偏好、激活状态与已验证快照。落盘失败或结果不明时用最近已保存快照做一次带当前修订号的恢复 PUT，仍未确认则执行一次受控重连；晚到原请求因修订号过期被拒绝。具体事务流程见 [配置参考](configuration.md#激活更新与热重载)。
- 身份摘要为 `SHA-256(payload + "\n--cexing-overrides--\n" + identityOverrides)`，`identityOverrides` 在请求提供 `overrides` 时取客户端原始字符串（即使 Go 为保持宿主值而重编码了应用副本），否则取当前 `activeOverrides`；ArkTS `CoreApi.configurationIdentity` 使用同一算法。
- 返回 204 表示解析通过并执行 Mihomo `ApplyConfig`；400 为无效请求/配置，409 为会话/生命周期不匹配或旧代次。上游 `ApplyConfig` 没有事务失败返回值；此接口不能宣称 provider 加载或网络转发已成功。失败解析在 `ApplyConfig` 前结束；错误不回显任意 YAML 值。重载调用 executor 不重建 Controller 或系统 TUN，既有 REST/WS 认证与 UI 参数保留。

平台最终约束每次启动和重载统一施加：Controller 地址/Secret/CORS、UI 目录与禁止自动下载、禁用内核自动建 TUN/iptables/系统时间写入。订阅 `listeners[].type=tun` 明确拒绝，防止经通用监听器绕过自动 TUN 禁用。系统 fd 的 TUN 使用宿主 gVisor、IPv4 `172.19.0.1/30`、MTU 1400 和 DNS 劫持 `any:53` 与 `tcp://any:53`；开启宿主 IPv6 时另加 `fdfe:dcba:9876::1/126` 与 `[::]:53`，关闭时两者均不设置。运行中 IPv6 服从已建立系统 TUN 的连接快照。

`PATCH /configs` 仅接受 `mode`（rule/global/direct）与 `log-level`（上游枚举）；其他字段一并拒绝，不能通过 PATCH 建 TUN 或更改平台边界。`log-level` 同时更新普通日志并发阈值；`/restart` 与 `/upgrade` 整个路由树在服务器拒绝（405），Geo 更新/规则写入维持上游 embed 限制。需要重启走原生 VPN 生命周期。

## 平台投影与敏感运行态

唯一平台函数拆分为两个用途，共享同一字段约束实现：

- `projectPlatformConfig(map[string]any)` 施加平台默认与最终字段约束，并删除顶层 Controller `secret`。它用于托管配置的非敏感投影、离线诊断快照等，不得包含运行态凭据。
- `enforcePlatformSecurity(map[string]any)` 先调用上述投影，再把应用 Secret 注入内存 map；只允许运行时解析/内核应用使用，严禁写入配置文件、日志、统计快照或验证回执。

启动与重载都直接通过平台投影与凭据注入编译配置，不保留仅供测试的分支或包装层。`compilePlatformConfig` 在投影后校验 provider 路径、解析 Mihomo 配置并清空运行态 `Controller.ExternalUI` 以禁用上游自动下载；其 `yaml.Marshal` 缓冲仅驻留内存，不作为文件输出。订阅原文顶层的 Controller `secret` 不继承到生成配置。

## 面板资源边界

持久化投影 `external-ui=ui` 对应宿主管理的 `<filesDir>/ui` 静态根；运行态 `ExternalUI` 置空以禁用上游下载器。资源线将验过摘要的离线文件原子铺盘到这个实际目录，目录及文件不使用符号链接。启动前检查 root 必须是目录，递归检查符号链接/特殊文件，并按面板版本布局校验当前选择器、manifest 身份、文件全集与文件摘要；资源缺失、损坏或任何检查失败时静态根降级为 404，不联网下载，也不中止认证 API/VPN 初始化。

UI 故障与凭据故障分离：凭据异常仍拒绝启动；UI 异常只将静态访问降级为 404。降级的根是已校验为普通文件的私有 credential 文件下面的不可遍历子路径；该根不可能成为目录。锁定 HTTP Dir 将 ENOTDIR 映射为 404，任何请求都不会读取 credential 文件本身。绝不调用 `SetUIPath("")`，因为锁定 Mihomo 会把它解析为私有 `homeDir`。

受认证 `GET /ohos/ui-status` / `CoreApi.getControllerUiStatus()` 返回初始化时的 `{ available, error }` 快照；error 仅是可恢复提示，不包含路径、原始解析错误或 Secret。404 不意味着 API/VPN 不可用；热重载仍不重建 Controller。磁盘一致性校验使用 ZASHBOARD_SELECTION 入口、`versions/<files摘要>/manifest.json` 以及 path/size/sha256 文件清单。服务运行时，面板资源只能通过既有受校验原子部署路径更新；不允许绕过它写入任意文件。

CORS 仅允许 `http://127.0.0.1:9090`，不开放通配来源或 private-network。使用同源 `/ui/`；原生 REST/WS 不受浏览器 CORS 限制。

## Controller 关闭与日志资源

Controller 使用宿主同步 `net.Listen(tcp4,127.0.0.1:9090)` 和自有 Server 生命周期，停止时先使会话失效、递增代次、关闭 HTTP/全部已接受连接（包含上游 Hijack 的 WS）、等待 Serve 退出，再返回。已升级 WS 使用强制 TCP 终止，避免半关闭后仍能缓冲写入；下一次 start 在同一生命周期锁内先完成前次关闭。排队的 PUT/PATCH 在取得运行锁后再次检查会话代次，旧会话不能在停止后重新应用配置。

为了保留锁定内核原有 REST/WS 路由、认证和扩展路由，宿主只用 `go:linkname` 绑定锁定 Smart fork 的私有 `router(bool,string,string,route.Cors)` 工厂；监听器仍只有宿主这一份。没有复制上游 API 实现或增加第二台 HTTP 服务；保留四个生产 C ABI。内核升级必须通过 [私有 router 升级契约](platform.md#私有-controller-router-升级契约) 的签名/类型/认证结构门禁、完整链接构建及真实启停回归。

`/logs` 由宿主可取消 handler 接管，其余 API 继续使用锁定 router。保持 level、普通/structured JSON、REST 流与 WS 认证语义，复用上游导出的日志记录类型和已锁定 coder/websocket。WS 读循环处理 ping/pong 并检测 peer 关闭；会话停止和 peer 关闭均唤醒 silent 级别的等待。handler 的退出先退订并等待持续排空的 relay 结束，再取消/关闭并等待 WS 读循环，最后交付日志资源完成回执。停止先对日志 handler 注册加关闭栅栏，再关闭 socket/取消会话，等待受控日志 handler 清理完成；已排队配置写入仍靠会话代次拒绝。普通日志在格式化/脱敏前按有效级别并发安全过滤，见[诊断参考](diagnostics.md#普通日志与-stderr)。

`coreStop` 分别通过 `PatchInboundListeners(nil, tunnel, true)`、`PatchTunnel(nil, tunnel)` 和空 `TuicServer` 移除声明式 inbound/静态转发/顶层 TUIC，再关闭固定端口与 DNS；没有把 `listener.Cleanup` 当成全局清理。订阅产生的 generic inbound 已被 Smart 渲染剥离；真实停止回归覆盖 mixed 监听释放与端口重绑定。

锁定 Mihomo 的入站允许 IP、禁止 IP 和跳过认证前缀切片由 `core/patches/inbound-policy-race.patch` 改为原子快照，设置和公开读取均复制切片；Go 回归覆盖补丁行为。默认代理 AuthStore 通过公开接口在 package init 一次性安装同步委托，之后不换 Default 身份，Get/SetAuthenticator 同步，已有 immutable snapshot、nil 和用户认证语义保留；它与 Controller Bearer Secret 分开。上游并发路径与真实转发仍按设备验收。

## Zashboard 宿主边界

资源部署独立于 Controller/VPN；`ZashboardSession` 和 `ZashboardPage` 负责页面授权与展示生命周期。原生连接页提供实际面板入口，只有 Connected、受认证 Controller 会话、可用静态根和当前固定资源全部成立时才创建 WebView。

### 源码身份与集成契约

离线面板源码由 [source.json](../../third_party/zashboard/source.json) 锁定在 `Starfie1d1272/zashboard` 的 `cexing-host` 分支固定提交 SHA，使用对应 `pnpm-lock.yaml` 冻结安装构建。当前宿主精简清理已删除面板内由宿主接管的配置/Geo 操作，面板只保留轻量宿主接口。资源包含本地 Fira Sans 字体、JS/CSS、图标与必要 PWA 文件；记录来源、许可及逐文件摘要，并由跨平台 `Zashboard portability` 工作流验证 Ubuntu 与 macOS 产物一致。

面板保持 `disableUpgradeCore`、`disableTunMode` 等宿主边界；服务端拒绝不适合宿主的 `/restart` 和 `/upgrade` 路由树，不依赖前端隐藏。验收离线资源、REST/WS、无凭据拒绝、正确凭据成功、PWA 缓存更新；关闭/重开 WebView、资源缺失及面板错误不影响 VPN；配置重载保留认证与 UI 参数。现有面板加载失败/离线状态及原生故障恢复是独立保留的链路；ArkWeb 真机行为按[设备指南](../how-to/device.md)验收。

### 会话与授权

- VPN Extension 在初始化内核前调用 `ZashboardAssets.prepare(context)`。失败返回可恢复错误，不能阻止认证 API/VPN 启动；持久化投影的 external-ui 固定为 ui，运行态 ExternalUI 清空以禁用上游下载器；宿主 SetUIPath 只指向验证后的私有根，禁止联网下载。页面不调用 VPN start/stop。
- `CoreApi.getSessionState()` 读取受认证 `/ohos/session`，只有 `active` 才建立会话；`getControllerUiStatus()` 区分静态资源可用性。静态 `/ui/` 的 200 不能建立面板授权。页面只接受当前 `ZASHBOARD_VERSION`，旧版回退资源可保留给宿主，但不接收本版凭据注入。
- `javaScriptOnDocumentStart` 在前端 JS 之前运行；脚本规则限固定 Controller origin，脚本另行检查 top、准确版本路径和无 query。密钥只放入一次性、非枚举 bootstrap；前端模块立即删除该入口并清空 bootstrap 对象，将密钥保留在闭包。没有原生 JS bridge、URL/query/hash 凭据、后端密码编辑器或持久化后端列表。
- 前端 REST 仅对受控相对路径添加 Bearer，固定 base origin；浏览器 WS 按锁定 Controller 的 token 查询契约握手，每次重连从内存读取。定时器和 socket 由宿主适配器持有，撤销后关闭已有 WS、取消重试并中止 HTTP。原生 `TrafficWatcher` 固定订阅 `/traffic`（`start(onTraffic, isVisible)` 不再携带路径状态），使用 Authorization header；连接时显式设置 `pingInterval: 0`，规避锁定内核服务端只写不读心跳控制帧导致的约 60 秒断连。原生流记录脱敏错误类别、关闭原因与页面可见性，5 秒无数据超时与 3 秒重连保留代次/旧 socket 防护。
- 构建后的 HTML 在任何页面脚本前声明 CSP：脚本仅同源、不允许 inline/eval；connect 仅固定 Controller HTTP/WS；禁止 worker/frame/object、远程字体/图片及表单导航，referrer 为 no-referrer。Vue 的动态样式需要 style unsafe-inline；该许可不用于脚本。service worker 不自动注册，worker CSP 也拒绝显式注册。固定构建内的本地字体与资源不依赖外部 CDN。
- ArkWeb 禁止文件、数据库、混合内容、弹窗和外部文档导航；保留本地展示偏好所需的 DOM storage。`onConsole` 消费控制台消息，不将浏览器错误对象或带 token 的 WS 诊断写入宿主日志。浏览器内部开发者诊断可能含 WS token URL；不能打开调试/导出完整网络追踪。手机上此回调和默认关闭的调试行为仍须验收。

### 概览与城市定位

首次默认分离概览，面板根路径进入概览；用户已关闭分离概览时保留原代理组入口。全球连接视图默认星空。沿上游 `useStorage` 默认值与路由实现，已有分离概览/星空偏好不覆盖。

城市定位使用独立固定版本的 2026-10 DB-IP City Lite 数据，固定来源与摘要见 `third_party/city-geoip/source.json`，与内核路由使用的 CN IPv4/IPv6 `.mrs` 无关。面板不内置城市库，也不自动下载：概览页在确认弹窗中由用户显式点击“下载数据库”后，才通过原生 `/ohos/geoip/download`（`confirmDownload: true`）下载并原子落盘；此前可“稍后下载”继续使用全球视图。已有数据时 `/ohos/geoip/status` 返回 `ready`，公网 IP 归属地只通过本机 `/ohos/geoip/lookup` 查询，不向外部接口上报访问记录。下载连接 DB-IP 会暴露当前出口 IP，由用户主动触发。确认弹窗提供中英文与不同根字号自适应布局；离线、下载失败或数据缺失时保持全球连接视图背景与其他连接功能可用，不把失败显示为已就绪。

[DB-IP City Lite](https://db-ip.com/db/download/ip-to-city-lite) 使用 CC BY 4.0，要求数据来源署名及使用结果页面链接；许可与固定身份随包声明。

### 主题与页面生命周期

宿主 Web 显式使用 `WebDarkMode.Auto`，让 ArkWeb 的 `prefers-color-scheme` 与宿主/系统主题一致；加载背景使用原生主题资源。保留锁定上游的自动主题（默认开启）与媒体查询监听，不启用强制网页反色，也不注入脚本或改写本地主题偏好。面板自动主题开启时随系统实时切换；用户在面板设置中关闭自动主题后，以面板选择的主题为准。宿主标题栏继续跟随系统。

关闭、隐藏导航目的地或重新打开时停止页面会话观察、撤销前端资源并释放 Web 组件；不停止 VPN 或后台任务。异步探活按页面代次过滤，关闭后的迟到结果不能重新授权。每三秒串行探测，失联立即撤销，恢复后重新验证资源并创建新 WebView；Controller 换代也重建页面。页面错误和渲染进程退出可手动重开，提示不打印原始 URL/错误。

生产导航使用 Zashboard，已移除没有导航调用的旧原生代理页；面板错误恢复直接由 ZashboardPage 和原生连接/诊断入口承担。不能把 Chromium、SDK 编译或 host mock 当作手机验收。

### 资源事务

从锁定源码和 pnpm lock 构建本地 Fira Sans 字体版，携带许可、图标、PWA 资源和逐文件 SHA-256 清单。资源以内容清单摘要命名私有版本目录；进程内串行，并持有文件独占锁防止跨进程并发铺盘。先写服务目录以外的 staging、逐文件验证，再 rename 到 `ui/versions`，最后原子替换 `ui/index.html`。损坏或缺失保留上个校验通过的版本并返回可恢复错误。路径必须为受限相对路径，无绝对路径、空段、点段、反斜线或编码转义；磁盘内容禁止 symlink。

`external-ui` 路径只来自宿主，不能接受 WebView 或用户提供的路径。已有版本在每次使用前复验。完整文件集合校验防止额外文件混入。旧版本不自动删除，以免旧 WebView 的资源目录消失。同一版本的现有目录损坏时，prepare 重新从固定入包资源在服务根外构建并完整校验；只有新副本可用后才把坏目录 rename 到私有 zashboard-quarantine 目录，再发布新目录；发布失败恢复原目录并尝试旧版本。隔离副本不自动删除。平台不支持非空目录交换，因此修复同一路径的两次 rename 之间可能短暂 404，不会暴露半成品；版本选择入口仍为单文件原子替换。

### Smart 与缓存验收

固定上游 `src/api/clash.ts` 使用 `GET /group/weights`，响应包含 `message` 与 `weights: Record<string, NodeRank[]>`，节点字段 `Name`、`Rank`、`Weight`；清理权重使用无请求体 `POST /cache/smart/flush`。当前锁定 Smart fork 提供相同接口，前后端均通过真实核心 API fixture。策星运行时使用统计权重 Smart（Smart 组配置禁用 LightGBM 与联网模型下载），接口响应不包含模型预测；真实转发与设备表现按设备指南验收。

打包检查须核实清单每个资源在 HAP 中且摘要一致。页面采用禁用 HTTP 缓存并显式阻止 service worker 注册的宿主构建，版本切换使用重新创建 WebView；PWA 文件仍入包。真机仍须验证旧缓存迁移、关闭/重开、离线 REST/WS、无凭据拒绝、正确凭据成功和资源失败不影响 VPN。

### 冷恢复的意图代次

`VpnController.recover(onDone?)` 的探活提交由独立恢复代次保护。新一次 recover、有效 start、所有显式 stop（含仍为 Disconnected 的取消）和 `cancelRecovery()` 都使旧探活失效；过期结果既不提交 Connected，也不触发旧 onDone。恢复代次与启动 IPC 的 startAttempt 分离，取消探活不会破坏正在进行的启动就绪检查。

`AppRuntime.cancelRestore()` 已调用 `VpnController.cancelRecovery()`，同时递增恢复代次并清理恢复定时器；`abilityDestroyed` 仅在销毁的是当前上下文时调用，旧 Ability 的迟到销毁不会撤销新上下文。取消恢复只使在途探活与回调失效，不停止 VPN 或后台任务。Controller 探活仍不能证明系统 VPN 健康。
