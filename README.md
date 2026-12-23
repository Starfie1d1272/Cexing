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
    <a href="https://github.com/Starfie1d1272/Cexing/actions/workflows/quick.yml"><img src="https://github.com/Starfie1d1272/Cexing/actions/workflows/quick.yml/badge.svg?branch=main" alt="Quick CI" /></a>
    <a href="https://github.com/Starfie1d1272/Cexing/releases/latest"><img src="https://img.shields.io/github/v/release/Starfie1d1272/Cexing?label=release" alt="Latest release" /></a>
  </p>

  <p>
    <a href="#简介">简介</a> ·
    <a href="#三步上手">快速上手</a> ·
    <a href="docs/how-to/device.md">签名与安装</a> ·
    <a href="docs/architecture.md">架构说明</a> ·
    <a href="docs/privacy.md">隐私声明</a> ·
    <a href="https://github.com/Starfie1d1272/Cexing/issues">问题反馈</a>
  </p>
</div>

## 简介

策星是一款面向 HarmonyOS 6（API 22+）的原生代理客户端，围绕全天后台常驻、准确分流与原生体验设计。导入自己的 Clash / Mihomo 订阅即可启用：

- **适合全天常驻**：针对 Wi-Fi 与蜂窝切换、长时间息屏与订阅更新等日常场景优化，减少切网后手动重连或假在线的困扰；异常中断时按策略恢复，用户主动断开则保持断开。
- **Smart 自动分流，避免流量误走直连**：支持 URL、本地文件、剪贴板与扫码导入订阅，导入时仅保留可用节点与 `proxy-providers`，由内置 Mihomo Smart 统计策略搭配内置离线 `.mrs` 域名与 CN 双栈 IP 规则 统一接管国内外分流，无需维护复杂 YAML 或联网拉取规则；代理规则兜底拦截，防止异常时静默回落直连。
- **AI 服务独立出口**：通用 AI 出口组覆盖 ChatGPT / OpenAI、Claude、Gemini、Copilot 等服务，默认自动选线，也支持固定节点或暂停；OpenAI、Claude、Gemini 可按服务单独固定节点。订阅更新后若固定节点失效，对应 AI 组会降级为 `REJECT` 并提示重新选择，避免静默切换地区或回落直连。
- **原生鸿蒙体验与离线面板**：纯 ArkUI 实现，保留连接、订阅、设置三个核心入口，支持后台常驻通知与桌面卡片；需要查看实时连接、节点延迟、规则命中或日志时，可直接打开随包内置的离线 Zashboard 面板（基于 [Starfie1d1272/zashboard](https://github.com/Starfie1d1272/zashboard) `cexing-host` 分支，同步上游 v3.31.0）。
- **本地存储与脱敏诊断**：订阅、节点与偏好均保存在本机私有沙箱，无遥测上报；「设置 → 诊断」可按需导出结构化支持包，自动脱敏订阅 URL、节点凭据、认证头与控制面令牌，详见 [隐私声明](docs/privacy.md)。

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
| **内核与策略** | 锁定 `vernesong/mihomo` Smart 统计模式（Smart 组禁用 LightGBM 与联网模型下载，不分发 `Model.bin`） |
| **构建与开源合规** | 每个正式 Release 均附带完整 `cexing-sources.tar.gz` 对应源码包、依赖许可清单与 `SHA256SUMS` |
| **诚实边界** | 不做“永不掉线、零泄漏、防封号、零耗电”等绝对化承诺；后台常驻表现受系统电池与网络策略影响，以真机实测为准 |

## 文档导航

| 文档 | 内容 |
|---|---|
| [签名与设备验证](docs/how-to/device.md) | 本地签名、HDC 安装与 24 小时真机验收清单 |
| [构建指南](docs/how-to/build.md) | 工具链配置、Go 内核与 HAP 本地编译步骤 |
| [架构说明](docs/architecture.md) | ArkUI、AppRuntime、VPN Extension、C++ worker 与 Go 边界 |
| [平台与网络契约](docs/reference/platform.md) | MTU 1400、双栈 IPv6、进程防环路、平台投影与核心补丁契约 |
| [Zashboard 离线构建](docs/how-to/zashboard.md) | 离线面板源码锁定、跨平台一致性验证与宿主接口 |
| [隐私声明](docs/privacy.md) | 本地存储边界、零遥测原则与诊断日志脱敏机制 |
| [完整文档索引](docs/README.md) | 全部技术参考、CI 规范与品牌规范 |

## 致谢与许可

- 基于 [tom-cat-mao/clash-OpenHarmony](https://github.com/tom-cat-mao/clash-OpenHarmony) 演进，项目沿用 **[GPL-3.0](LICENSE)** 开源协议。
- 核心数据面与面板生态感谢 [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)、[vernesong/mihomo](https://github.com/vernesong/mihomo)、[Zashboard](https://github.com/Starfie1d1272/zashboard) 与 [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)。
- 全部第三方组件来源、固定提交与许可证全文见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

<details>
<summary><strong>English Summary</strong></summary>

**Cexing (策星)** is an open-source, native HarmonyOS (6.0.2+ / API 22+, ARM64) smart-routing proxy client built with ArkTS, a single-thread C++ NAPI worker (4 minimal C ABIs), and a Mihomo Smart core.

- **Bring-your-own subscription, Smart by default**: Keeps `proxies` and `proxy-providers` from standard Clash/Mihomo subscriptions and renders a unified statistical Smart routing profile with compiled-in offline `.mrs` domain and CN IPv4/IPv6 rules (no LightGBM model or runtime rule downloads).
- **Dedicated AI egress**: A shared AI group covers ChatGPT/OpenAI, Claude, Gemini, and Copilot; OpenAI, Claude, and Gemini can also be pinned per service, with fail-safe `REJECT` degradation if a pinned node disappears.
- **Offline Zashboard panel**: Bundled from `Starfie1d1272/zashboard` (`cexing-host`, based on v3.31.0) behind a loopback random Bearer Secret controller.
- **Local-only & GPL-3.0**: No bundled nodes, no telemetry, structured redacted local diagnostics ([Privacy Notice](docs/privacy.md)). Unsigned ARM64 HAP builds and corresponding source archives are published in GitHub Releases.

</details>
