# 平台参考

## ABI 与线程

`core/main.go` 仅保留四个 C ABI 导出，生产 bridge 精确加载并校验全部四项；缺少任一个均不可用。

| ABI | 职责 |
|---|---|
| `mihomoInit(homeDir)` | 初始化私有工作目录，返回错误串或空 |
| `mihomoStartTun(fd, config, overrides)` | 使用宿主复制的系统 TUN fd 启动 |
| `mihomoStop()` | 停止业务监听与 TUN，保留 Go runtime |
| `mihomoFree(p)` | 释放 Go 返回的 C 字符串 |

以 Go 声明、生成头文件和 `bridge.cpp` 函数指针为接口事实来源。`scripts/ci/abi_contract.py` 检查生产符号集与 bridge 类型，Full 检查全部四个生成头文件原型及 ELF 导出。返回的非空 C 字符串统一由 `mihomoFree` 释放；扩展不绕过 worker，UI 层零 `libentry.so` 依赖。

鸿蒙 musl 的主线程 TLS 与 pthread 不同。Go c-shared 调用必须通过 `cpp/bridge.cpp` 单 worker 串行化，NAPI 用 async work，不在主线程直调，不 `dlclose` Go runtime。停止函数只停止业务监听及 TUN。

系统创建 TUN fd，C++ 复制给 Go 使用；停止/失败分别回收各自所有权。扩展启动在初始化中取消时仍需回收迟到启动。listener 部分开启后失败的完整清理要独立覆盖。

## 私有 Controller router 升级契约

当前模块图将 `github.com/metacubex/mihomo` 替换为 Smart fork `github.com/vernesong/mihomo` 的固定 Alpha 版本；路径、版本与模块摘要以 `core/go.mod` / `core/go.sum` 为唯一来源。`controller_listener.go` 通过 `go:linkname` 绑定未导出的 `router(bool, string, string, route.Cors) *chi.Mux`，由宿主拥有唯一的 Controller listener、HTTP 连接和升级后的 WS。没有复制上游路由实现。

`scripts/ci/check-controller-contract.py` 在补丁应用后、编译前核对模块路径、版本、模块摘要、`hub/route/server.go` 的真实 `router` 签名、`Cors` 类型、认证结构、embed 守卫与挂载路由，以及 wrapper 声明；不再要求整份 `server.go` 哈希。Quick/Full 的 `test-smart.sh` 和 `build-core.sh` 都调用此门禁；版本、私有签名、Cors 布局或补丁漂移会阻断。升级需重新审查并更新契约，不能只改版本锁。`test-controller-contract.py` 用固定源码的变异验证拒绝路径；`TestControllerSecurity` 使用真实路由验证 REST/WS 认证、停止回收、端口重绑和旧会话隔离。生成头文件与包内 ABI 仍由 Full 检查。这些结果不替代[设备指南](../how-to/device.md)的真机验收。

依据：[Go 编译器的 linkname 约束](https://pkg.go.dev/cmd/compile#hdr-Compiler_Directives)。

## 构建适配与固定补丁

- `netgo` 避免 musl/cgo DNS 类型冲突；`ohos` 选择平台实现；`cmfa` 避免 Android PackageManager/binder 路径；`with_gvisor` 包含所需栈。
- Android 日志头和空 `liblog.a` 由脚本生成，映射到 OHOS hilog。
- `scripts/ci/prepare-core-patches.py` 是构建与 `scripts/test-smart.sh` 共用的唯一补丁准备/记录/恢复入口。它在专用模块缓存中校验 `core/go.mod` / `go.sum` 对应的原始归档后应用三份已审查补丁：
  - `core/patches/mihomo-alpha-compat.patch`：适配锁定 Alpha 的 `tls.BuildWebsocketHandshakeState` 签名。
  - `core/patches/inbound-policy-race.patch`：将入站允许 IP、禁止 IP 与跳过认证前缀改为原子快照，并复制公开读取切片。
  - `core/patches/gvisor-fstat-eperm.patch`：仅当 gVisor 对 VPN fd 的 `Fstat` 返回 `EPERM` 或 `EACCES` 时回退非 socket 的 readv 路径，不泛化到其他错误或其他 fd。
- 补丁匹配或源文件摘要漂移会阻断构建；构建后核对补丁与源文件身份并记录到 `core-build.json`（schemaVersion 2），再还原源码复验模块完整性。旧 Smart 离线补丁、旧 gVisor 脚本及其缓存兼容已删除。
- wrapper 在构造 Controller 前设置 `route.SetEmbedMode(true)`，保留上游 embed 限制；宿主注册受认证的安全 PUT/PATCH，危险操作仍拒绝。

## 配置与网络

`projectPlatformConfig` 用于托管配置快照与离线诊断的非敏感平台投影；运行副本再由 `enforcePlatformSecurity` 注入应用凭据。Controller 回环/端口/CORS、UI 根、非特权 DNS 监听、宿主 LAN 同意和代理监听范围、关闭 Mihomo 自动建 TUN 等均为最终强约束，订阅、托管渲染或用户设置均不能绕过。系统 fd 的栈由 OHOS `enforceStack` 强制 gVisor。

Smart 渲染器总是生成带固定端口与跳过清单的 sniffer 基础块；`applySnifferDefaults` 补齐 TLS/HTTP/QUIC 端口、`override-destination` 与私网 `skip-dst-address`。`find-process-mode: off` 与平台嗅探默认值由约束投影施加。具体字段与订阅渲染边界见[配置参考](configuration.md)。

`VpnController` 设置 IPv4/可选 IPv6 地址、默认路由与应用名单（排除自身）。系统侧与 Go 侧统一使用 MTU 1400，不再保留历史 HTTPDNS `/16` 系统路由例外。

### 手机网络访问范围

宿主 LAN 授权仅开放设置中的 mixed 代理端口。mixed 绑定地址由宿主强制与授权匹配；订阅不能覆盖 `bind-address`。Smart 渲染从订阅只保留 `proxies` 与 `proxy-providers`，丢弃订阅的 `listeners`、顶层代理端口、独立服务端与 `tunnels`；输入 `listeners[].type=tun` 仍明确拒绝，防止绕过自动 TUN 禁用。独立 DNS 监听固定为 `127.0.0.1:1053`，订阅 `dns.listen` 不生效，开启 LAN 代理也不开放 LAN DNS。系统 TUN 的 DNS 劫持固定为 `any:53` 与 `tcp://any:53`，开启 IPv6 时另加 `[::]:53`。

### 系统 VPN 与内核网络契约

连接时由宿主读取应用名单与 IPv6 偏好。应用范围必须是 `all`、`white` 或 `black`；`white` 只下发 `trustedApplications`，`all`/`black` 只下发 `blockedApplications`。`white` 去除自身后为空则拒绝启动；`black` 将自身加入排除。名单去重、包名验证，按最低 API 22 的 64 项限制计算（`black` 为自身预留一项）。本应用 VPN 进程在内核创建任何出站 socket 前完成 `protectProcessNet` 与 `OH_NetConn_BindSocket` 物理网口绑定；不可用或失败时拒绝启动并回收已创建的 TUN。

`cexing/build-profile.json5` 声明最低 HarmonyOS 6.0.2 / API 22，目标 API 26（API 21 不在支持声明内）。CLT 26.0.1.450 的 Release SDK 26.0.1.130 中 `ets/api/@ohos.net.vpnExtension.d.ts` 将 `protectProcessNet` 标注为 since 22，`trusted`/`blocked` 标明互斥，API 23 之前最大 64 项。运行时同时检查 API 和方法存在性。

系统 TUN 与 Go gVisor TUN 两端统一为 **MTU 1400**（符合 SDK 声明的 576–1500 范围，避免蜂窝与双栈路径分片黑洞）。任何 MTU 调整必须同时修改系统侧与 Go 侧，并按[设备指南](../how-to/device.md)完成大小包、UDP、DNS 与 TCP/HTTPS 真机对照。

| 参数 | IPv6 关闭 | IPv6 开启 |
|---|---|---|
| 系统/Go IPv4 地址 | `172.19.0.1/30` | `172.19.0.1/30` |
| 系统/Go IPv6 地址 | 无 | `fdfe:dcba:9876::1/126` |
| 系统/Go MTU | `1400` | `1400` |
| 系统默认路由 | `0.0.0.0/0` | `0.0.0.0/0`、`::/0` |
| 系统 DNS | 既有 IPv4 DNS | 另加隧道内 `fdfe:dcba:9876::2` |
| TUN DNS 劫持 | IPv4 53 | IPv4/IPv6 53 |
| Mihomo/DNS IPv6 | `false` | `true` |

IPv4 始终保留；IPv6-only 接入网络不是删除系统 IPv4 地址的理由。本次系统 VpnConfig 的 IPv6 偏好进入 Extension 的 `HOST_SETTINGS`，Go 在统一平台约束入口施加顶层与 DNS IPv6，并构造同一 gVisor TUN 的 `Inet6Address`。成功启动后使用原子只读快照，热重载不改变已有系统隧道的地址族；停止释放快照，下一次连接读取新设置。IPv6 开关与默认路由不等于完整双栈实现；系统和 Go 的 IPv6 地址、DNS 和真实出口必须一致验证。Controller 可达不等于系统 VPN 健康。

## 禁用与诊断边界

Mihomo `/restart` 使用进程 exec 语义，不适合鸿蒙扩展宿主；整个 `/restart`、`/upgrade` 路由树在受认证组内由宿主返回 405；未认证请求先返回 401。需要重启应经原生 VPN 生命周期；配置应用遵循 [配置契约](configuration.md)，控制面遵循 [Controller 契约](controller.md)。

不要通过 HDC 写应用沙箱或以平台权限假设替代验证。`/version` 不能单独证明发行身份；以构建记录、Go 模块元数据、源码及包内库摘要共同确认。后台 dataTransfer 的可用性由系统、通知及签名权限共同决定，源码存在不证明长时间保活。
