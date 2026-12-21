# 系统 VPN 与内核网络契约

连接时由宿主读取应用名单与 IPv6 偏好。应用范围必须是 `all`、`white` 或 `black`；`white` 只下发 `trustedApplications`，`all`/`black` 只下发 `blockedApplications`。`white` 去除自身后为空则拒绝启动；`black` 将自身加入排除。名单去重、包名验证，按最低 API 22 的 64 项限制计算（`black` 为自身预留一项）。本应用 VPN 进程在内核创建任何出站 socket 前完成 `protectProcessNet` 与 `OH_NetConn_BindSocket` 物理网口绑定；不可用或失败时拒绝启动并回收已创建的 TUN。

## SDK、MTU 与设备范围

`cexing/build-profile.json5` 声明最低 HarmonyOS 6.0.2 / API 22，目标 API 26（API 21 不在支持声明内）。官方 CLT 26.0.0.851 的 Release SDK 26.0.0.105 中 `ets/api/@ohos.net.vpnExtension.d.ts` 将 `protectProcessNet` 标注为 since 22，`trusted`/`blocked` 标明互斥，API 23 之前最大 64 项。运行时同时检查 API 和方法存在性。

系统 TUN 与 Go gVisor TUN 两端已统一收敛为 **MTU 1400**（符合 SDK 声明的 576–1500 范围，避免蜂窝与双栈路径分片黑洞）。任何 MTU 调整必须同时修改系统侧与 Go 侧，并按[设备指南](../how-to/device.md)完成大小包、UDP、DNS 与 TCP/HTTPS 真机对照。

## 双栈与关闭态

| 参数 | IPv6 关闭 | IPv6 开启 |
|---|---|---|
| 系统/Go IPv4 地址 | `172.19.0.1/30` | `172.19.0.1/30` |
| 系统/Go IPv6 地址 | 无 | `fdfe:dcba:9876::1/126` |
| 系统/Go MTU | `1400` | `1400` |
| 系统默认路由 | `0.0.0.0/0` | `0.0.0.0/0`、`::/0` |
| 系统 DNS | 既有 IPv4 DNS | 另加隧道内 `fdfe:dcba:9876::2` |
| TUN DNS 劫持 | IPv4 53 | IPv4/IPv6 53 |
| Mihomo/DNS IPv6 | `false` | `true` |

IPv4 始终保留；IPv6-only 接入网络不是删除系统 IPv4 地址的理由。本次系统 VpnConfig 的 IPv6 偏好进入 Extension 的 `UserOverrides`；Go 在统一平台约束入口施加顶层与 DNS IPv6，并构造同一 gVisor TUN 的 `Inet6Address`。成功启动后使用原子只读快照，热重载不改变已有系统隧道的地址族；停止释放快照，下一次连接读取新设置。

## 系统路由策略

当前系统 TUN 不再保留历史硬编码的 HTTPDNS `/16` 绕过路由例外表，默认全流量进入 TUN 并由 Mihomo Smart 托管规则与 `fake-ip-filter`（含华为/Apple/MIUI 门户检测、`+.home.arpa` 与 STUN 域名）统一处理直连与代理分流。任何未来需要引入的系统级路由例外均须经独立真机对比验收。
