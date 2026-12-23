# 架构与职责

## 运行边界

```mermaid
flowchart TD
  UI[ArkUI 页面] --> VC[VpnController]
  UI --> Profiles[ProfileStore / Settings]
  Entry[EntryAbility] --> Runtime[AppRuntime]
  Runtime --> VC
  Runtime --> Background[LiveViewKeeper / AutoUpdater]
  Runtime --> Routing[ManagedRouting]
  VC -->|系统授权与启动状态 IPC| VPN[CexingVpnAbility]
  VPN -->|系统 TUN fd| NAPI[NAPI async work]
  NAPI --> Worker[C++ 单 pthread worker]
  Worker --> Go[Go wrapper / Mihomo / gVisor]
  UI -->|REST / WebSocket| Go
```

VPN Extension 持有系统 VPN 连接；NAPI worker 将 Go 调用移到专用线程。系统与 Go 侧分别管理原 fd 和复制 fd。ArkUI 不拥有 TUN 或 Go runtime。

| 模块 | 单一职责 |
|---|---|
| `EntryAbility` | 应用启动、加载窗口、通知运行时前台事件 |
| `AppRuntime` | 进程级状态监听、后台任务、订阅调度与自动恢复 |
| `VpnController` | 系统授权、路由与应用名单、扩展连接、启动/停止会话核实 |
| `CexingVpnAbility` | TUN 创建、进程网络保护、资源铺盘、内核启动与清理 |
| `ProfileStore` / `Settings` | 应用私有配置文件、来源元数据、激活选择及偏好 |
| `ManagedRouting` | 激活、订阅更新、AI 偏好与配置重载的串行事务 |
| `CoreApi` | 原生 HTTP/WS 控制面客户端、会话与配置身份计算 |
| `LiveViewKeeper` | 长时任务、后台常驻通知更新、任务事件及有界重申请 |
| `AutoUpdater` | 按设置检查激活订阅来源并更新 |
| `core/` / `cpp/` | 内核配置、平台适配、C ABI 和调用线程 |

原生入口为连接、订阅、设置，路径见[界面契约](reference/ui.md)。订阅支持 URL/文件/剪贴板/扫码/外部分享导入，以及启用、更新、重命名、导出与删除；不提供原生配置编辑器。网络与内核设置保留实际平台能力。Zashboard 是运行节点、策略组、连接与规则的控制面板入口，使用同一受认证 REST/WS；原生故障恢复、LKG 回退与 Smart 热重载独立运行。

## 生命周期约束

页面的流量 WS 与状态监听随页面释放；后台保活和订阅调度随 VPN 状态运行。关闭页面不能隐式调用 VPN stop。Connecting/Disconnecting 期间保留后台运行资源，Disconnected 才释放。后台任务启动、停止和取消清理串行执行，迟到的旧任务事件按任务身份过滤，避免旧停止清理新会话。

扩展 `onConnect` 及时返回 IPC 对象，异步初始化完成后报告就绪。取消启动要先撤销系统 VPN，再回收迟到的内核启动：`onDestroy` 先标记取消并销毁已取得的 TUN，等待在途初始化/启动结算，回收迟到 TUN，再调用一次内核停止，清理 Promise 覆盖整个流程并保留看门狗。认证 `/ohos/session` 是唯一会话权威：配置应用且 gVisor TUN 建立后才进入 active，启动失败或停止立即失效；会话附带 `configRevision`，每次成功重载递增，`/version` 只查版本。普通启动与冷恢复都以 active 会话作为就绪依据；启动时宿主捕获当前/LKG 快照引用与精确 `HOST_SETTINGS`（含本次 IPv6），扩展只读取这些引用并原样传给 Go，绝不写索引；宿主校对实际启动快照与 `/ohos/session.configDigest` 后提交验证结果。`recover` 只读绑定现有扩展并核对同一会话，不重新创建 TUN。运行时验证区分短暂失联、内核退出（inactive）与会话替换；短暂 `unreachable` 需累计确认才断开。停止失败时 `VpnController` 核实会话并提供重试，未确认停止阻止新启动，首页、断开按钮、卡片与订阅入口统一反馈。实际转发仍需真机流量验证。

Ability 重建时为后台服务重新绑定上下文，订阅定时器读取最新上下文，不重复创建定时器。显式用户启停和 VPN 状态变化使待执行的自动恢复失效；超时前再次检查最新恢复偏好。`VpnController.cancelRecovery()` 使在途恢复结果与回调失效；`AppRuntime.cancelRestore()` 同时取消定时恢复。显式启停、当前 Ability 销毁及新恢复意图都须拒绝旧结果，旧 Ability 销毁不能撤销新上下文。页面销毁不能停止已建立的 VPN。

## 配置与数据边界

`ManagedRouting` 串行处理激活、手动/自动更新、AI 出口修改、删除/重命名与热重载；启动与重载合并公共 overrides，启动专属网络授权只在原生启动消费。页面只发起操作并展示结果。在线 `PUT /configs` 使用 `{payload, expectedSession, expectedRevision, overrides?}`，Go 在运行锁内核对会话与修订号；只有复核会话、修订号递增与配置摘要一致才提交对应偏好、激活状态与已验证快照，明确失败维持原状态。结果不明或落盘失败时用最近已保存快照做一次带修订号的恢复 PUT，仍未确认则通过现有启停入口执行一次受控重连；晚到原请求受同一修订号约束，不能覆盖恢复后的快照。启动与重载均让 `ProfileStore` 按验证过的快照 ID 保存验证结果。`ProfileStore` 使用独立 `filesDir/profiles-v2/` 下的 `index-v3.json` 与 `snapshots/<UUID>.yaml`，原子索引替换是唯一发布点，成功后清理退出引用的快照、失败回收候选；保留稳定配置 ID，重命名只更新显示名；不读取、不迁移、不删除旧目录或旧沙箱数据；UI 层零 `libentry.so` 依赖。详见[配置参考](reference/configuration.md)。

日志与诊断由独立脱敏器、低级别过滤和 UI host-events/支持包承担；Go 侧不再保留多代 journal 或通用探针存储。`ProfileStore`、设置、WANT、日志与支持包均不携带控制器 Secret；LAN、支持包导出、订阅删除与清空流量统计按需确认。详见[诊断参考](reference/diagnostics.md)与[隐私声明](privacy.md)。

## 集成边界

Zashboard 承担节点、策略组、连接、日志、规则和 Smart 管理；原生宿主只承担系统、订阅、状态与故障恢复。配置生成统一经过平台约束，控制面共享一个端口与认证来源；面板宿主、会话与资源事务见 [Controller 与面板宿主参考](reference/controller.md)，Smart 渲染边界见[配置参考](reference/configuration.md)，平台与网络范围见[平台参考](reference/platform.md)。

## 设计选择与演进

- 沿用 ClashOH 的原生 HarmonyOS VPN/NAPI/Go 底座，而不是引入完整 Flutter 客户端，以保留系统 VPN、前台服务与扩展生命周期的一致性；Mihomo Smart 作为唯一数据面，Zashboard 作为唯一运行控制面板。
- ArkUI 只拥有系统启停、授权、订阅、必要状态和设置，面板不拥有 VPN 生命周期；离线资源、认证与配置持久化由宿主统一管理。
- 宿主入口保持精简：连接、订阅、设置与原生诊断/流量页；不提供原生 YAML 编辑、Merge 或高级策略覆写。历史配置存储与旧页面通过 Git 保留，运行时不迁移、不删除用户旧沙箱数据。
- 当前配置采用独立 `profiles-v2` 不可变快照、LKG 与带会话/修订号的串行事务；订阅统一按 Smart 托管渲染，只保留节点与 provider，Smart 候选同时覆盖内联节点与 provider 过滤规则。后台任务以单一状态与生命周期队列管理；数据传输实况窗只展示连接时长与真实流量，计算任务用系统普通通知。域名和 CN 双栈 IP 使用构建期校验的 MRS，损坏缓存从包内原子重建；不再读取或播种旧 GeoData 文件，也不删除旧用户沙箱文件。桌面连接卡片和入口已恢复，并通过同一 `VpnController` 状态/停止核实逻辑执行；面板故障恢复与离线错误链路独立保留。
- 旧 ADR 的有效理由已并入本节；当前行为以本仓库源码和技术参考为准，一次性调查与验收结果留在对应 Issue/PR。
