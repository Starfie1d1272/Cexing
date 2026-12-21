<div align="center">
  <img src="design/brand/cexing-mark-flat.png" width="112" height="112" alt="策星 Cexing Logo" />
  <h1>策星 · Cexing</h1>
  <p><strong>HarmonyOS 原生智能分流代理客户端</strong></p>
  <p>导入你自己的订阅，日常连接交给 Smart 自动选线，AI 服务按需单独锁出口。</p>

  <p>
    <img src="design/brand/badges/harmonyos.svg" alt="HarmonyOS 6.0.2+ (API 22+)" />
    <img src="design/brand/badges/arch.svg" alt="ARM64" />
    <img src="design/brand/badges/core.svg" alt="Mihomo Smart" />
    <img src="design/brand/badges/panel.svg" alt="Zashboard v3.31.0" />
    <a href="LICENSE"><img src="design/brand/badges/license.svg" alt="GPL-3.0" /></a>
  </p>

  <p>
    <a href="#三步上手">快速上手</a> ·
    <a href="#核心特性">核心特性</a> ·
    <a href="docs/how-to/device.md">签名与安装</a> ·
    <a href="docs/architecture.md">架构说明</a> ·
    <a href="docs/privacy.md">隐私声明</a> ·
    <a href="https://github.com/Starfie1d1272/Cexing/issues">问题反馈</a>
  </p>
</div>

## 为什么做策星

手机代理工具最常让人疲惫的两件事，一是**在手机上折腾复杂的 YAML 规则和几十个策略组**，二是**切网、息屏或机场改名后断连、卡死甚至把 AI 流量漏到直连**。

策星不做全能 YAML 编辑器，而是把重心收束到一件事：**为 HarmonyOS 6（API 22+）提供一套“导入即用、后台克制、AI 出口可控”的原生代理体验**。原生界面只保留连接、订阅、设置三个清爽入口；复杂规则由内核统一托管；需要看实时连接、测速、日志或手工干预时，一键打开随包内置的离线 Zashboard 面板。

## 核心特性

- **导入即用的纯 Smart 托管分流**
  导入任意 Clash / Mihomo 订阅（URL、本地文件或剪贴板）时，策星自动提取有效节点，丢弃容易冲突的上游规则与 DNS 覆盖，由内核统一渲染 **Mihomo Smart 统计选线策略** 与编译内置的离线 `.mrs` 规则 + `geoip.metadb`。无需下载外部模型，也不依赖运行时联网拉取规则。
- **独立 AI 出口与防泄漏兜底**
  针对 ChatGPT / OpenAI、Claude、Gemini、Copilot 等主流 AI 服务提供独立出口分组：默认自动择优，也可在首页一键为单个或全部 AI 服务固定指定节点。订阅更新后若固定节点被移除，受影响的 AI 组会安全降级为 `REJECT` 并提示重新选择，避免阻断冷启动或静默回落直连。
- **面向鸿蒙原生的底层架构**
  独立 `CexingVpnAbility` 持有系统 TUN（系统与 Go 两端统一 MTU 1400、`OH_NetConn_BindSocket` 物理网口防环路、可选双栈 IPv6），经 C++ 单线程 NAPI worker 隔离 Go runtime（仅保留 4 个最小 C ABI）；配合实况窗、长时任务与最近有效配置（LKG）回滚机制，让切网恢复和异常排查更可控。
- **随包内置离线 Zashboard 面板**
  基于自维护 [Starfie1d1272/zashboard](https://github.com/Starfie1d1272/zashboard)（`cexing-host` 分支，同步上游 v3.31.0）构建并随 HAP 离线打包，经回环地址与随机 32 字节 Bearer Secret 鉴权，不依赖外部图床、CDN 或运行时下载。
- **本地优先与脱敏诊断**
  订阅、节点与偏好全部保存在本机应用私有沙箱，零遥测、零云端上传。遇到异常时可在「设置 → 诊断」一键导出结构化脱敏支持包（自动脱敏订阅 URL、节点凭据、认证头与控制面令牌），详见 [隐私声明](docs/privacy.md)。

## 三步上手

> **使用前须知**：策星仅提供开源代理客户端本体，**不内置、不提供也不推荐任何代理节点或订阅服务**，请自备合规的 Clash / Mihomo 订阅。当前阶段在 GitHub Releases 分发**未签名 ARM64 HAP**，需在本地签名后安装。

1. **获取安装包**：前往本仓库右侧 **Releases** 页面下载最新 `entry-default-unsigned.hap` 与 `SHA256SUMS` 并核对摘要（或按 [构建指南](docs/how-to/build.md) 从源码自行编译）。
2. **本地签名安装**：使用 HoKit 或华为官方调试签名工具签名后通过 HDC 安装至 HarmonyOS 6.0.2+（API 22+）ARM64 设备，详细步骤见 [签名与设备验证](docs/how-to/device.md)。
3. **导入订阅并连接**：打开策星 → 在「订阅」页导入你自己的订阅链接 → 返回「连接」页开启系统 VPN 授权；如需为 AI 服务指定固定地区节点，直接在首页展开 AI 出口面板即可。

## 支持范围与透明边界

| 项目 | 说明 |
|---|---|
| **系统要求** | HarmonyOS 6.0.2+（API 22+），目标 API 26，ARM64 真机 |
| **应用身份** | 包名 `com.starfie1d.cexing`，VPN 扩展 `CexingVpnAbility` |
| **内核与策略** | 锁定 `vernesong/mihomo` Smart 统计模式（离线补丁已禁用 LightGBM 与联网模型下载） |
| **构建与开源合规** | 每个正式 Release 均附带完整 `cexing-sources.tar.gz` 对应源码包、依赖许可清单与 `SHA256SUMS` |
| **诚实边界** | 不做“永不掉线、零泄漏、防封号、零耗电”等绝对化承诺；后台常驻表现受系统电池与网络策略影响，以真机实测为准 |

## 文档导航

| 文档 | 内容 |
|---|---|
| [签名与设备验证](docs/how-to/device.md) | 本地签名、HDC 安装与 24 小时真机验收清单 |
| [构建指南](docs/how-to/build.md) | 工具链配置、Go 内核与 HAP 本地编译步骤 |
| [架构说明](docs/architecture.md) | ArkUI、AppRuntime、VPN Extension、C++ worker 与 Go 边界 |
| [系统 VPN 与网络契约](docs/reference/vpn-network-contract.md) | MTU 1400、双栈 IPv6、进程防环路与应用分流契约 |
| [Zashboard 离线构建](docs/how-to/zashboard.md) | 离线面板源码锁定、跨平台一致性验证与宿主接口 |
| [隐私声明](docs/privacy.md) | 本地存储边界、零遥测原则与诊断日志脱敏机制 |
| [完整文档索引](docs/README.md) | 全部技术参考、CI 规范、ADR 与品牌规范 |

## 致谢与许可

- 基于 [tom-cat-mao/clash-OpenHarmony](https://github.com/tom-cat-mao/clash-OpenHarmony) 演进，项目沿用 **[GPL-3.0](LICENSE)** 开源协议。
- 核心数据面与面板生态感谢 [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)、[vernesong/mihomo](https://github.com/vernesong/mihomo)、[Zashboard](https://github.com/Starfie1d1272/zashboard) 与 [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)。
- 全部第三方组件来源、固定提交与许可证全文见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

<details>
<summary><strong>English Summary</strong></summary>

**Cexing (策星)** is an open-source, native HarmonyOS (6.0.2+ / API 22+, ARM64) smart-routing proxy client built with ArkTS, a single-thread C++ NAPI worker (4 minimal C ABIs), and a Mihomo Smart core.

- **Bring-your-own subscription, Smart by default**: Imports proxies from standard Clash/Mihomo subscriptions and renders a unified statistical Smart routing profile with compiled-in offline `.mrs` rules and `geoip.metadb` (no LightGBM model or runtime rule downloads).
- **Dedicated AI egress**: Separate routing groups for ChatGPT/OpenAI, Claude, Gemini, and Copilot with per-service node pinning and fail-safe `REJECT` degradation if a pinned node disappears.
- **Offline Zashboard panel**: Bundled from `Starfie1d1272/zashboard` (`cexing-host`, based on v3.31.0) behind a loopback random Bearer Secret controller.
- **Local-only & GPL-3.0**: No bundled nodes, no telemetry, structured redacted local diagnostics ([Privacy Notice](docs/privacy.md)). Unsigned ARM64 HAP builds and corresponding source archives are published in GitHub Releases.

</details>
