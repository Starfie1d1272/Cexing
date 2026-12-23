<div align="center">
  <img src="design/brand/cexing-mark-flat.png" width="112" height="112" alt="策星 Cexing Logo" />
  <h1>策星 · Cexing</h1>
  <p><strong>HarmonyOS 原生智能分流代理客户端</strong></p>
  <p>导入你自己的订阅，日常连接交给 Smart 自动选线，AI 服务按需单独锁出口。</p>

  <p>
    <img src="design/brand/badges/harmonyos.svg" alt="HarmonyOS 原生" />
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

策星是为 HarmonyOS 打造的开源原生智能分流客户端，围绕全天后台常驻、准确分流与原生体验设计。导入自己的 Clash / Mihomo 订阅，即可开启日常连接与独立 AI 出口。

- **适合全天常驻**：针对 Wi-Fi 与蜂窝网络切换、锁屏和订阅更新做了优化。支持系统后台任务；连接意外中断时，可按设置尝试恢复。主动断开后则保持断开。
- **Smart 自动分流**：支持链接、文件、剪贴板与扫码导入 Clash / Mihomo 订阅，保留可用节点与代理提供者（`proxy-providers`）。Mihomo Smart 搭配内置离线域名与中国大陆 IPv4/IPv6 规则自动分流，无需维护复杂的 YAML 或在运行时下载分流规则。分流策略为应走代理的流量设有兜底，避免线路异常时自动改成直连。
- **AI 服务独立出口**：通用 AI 出口组覆盖 ChatGPT / OpenAI、Claude、Gemini、Copilot 等服务，默认自动选线，也可固定节点或暂停。OpenAI、Claude、Gemini 还能分别设置；如果固定节点失效，策星会提示重新选择，不会悄悄换地区或改用直连。
- **原生 ArkUI 与离线面板**：连接、订阅、设置三个核心入口，支持系统后台通知与桌面卡片。通过随包内置的离线 Zashboard，可以查看实时连接、流量、节点延迟、规则命中与日志，也能切换节点和管理策略。面板基于 [Starfie1d1272/zashboard](https://github.com/Starfie1d1272/zashboard) 的 `cexing-host` 分支，版本 v3.31.0。
- **本地存储与脱敏诊断**：订阅、节点和偏好都保存在本机，无遥测。在「设置 → 诊断」中可按需导出结构化脱敏支持包。详见[隐私声明](docs/privacy.md)。

## 三步上手

> 策星是客户端，不内置或提供代理节点和订阅服务。请使用你自己的 Clash / Mihomo 订阅。

1. **下载**：打开 [GitHub Releases](https://github.com/Starfie1d1272/Cexing/releases/latest)，优先选择默认包 `entry-default-unsigned.hap`；若签名工具或 Profile 提示缺少计算任务权限，改用兼容包 `entry-no-acl-unsigned.hap`。可下载 `SHA256SUMS` 校验文件，或按[构建指南](docs/how-to/build.md)从源码编译。
2. **签装**：两个包都需要本地签名，可使用轻启·安装器、HoKit 或官方调试签名工具。两包选其一，覆盖升级使用与原安装相同的签名身份。详见[签名与安装指南](docs/how-to/device.md)。
3. **连接**：在「订阅」中导入自己的订阅，返回「连接」并确认系统 VPN 授权。需要时可在连接页展开 AI 出口面板，设置通用或单项服务的节点。

## 支持范围

| 项目 | 说明 |
|---|---|
| **设备与安装** | HarmonyOS ARM64 真机，下载包需本地签名；系统版本要求见[安装指南](docs/how-to/device.md) |
| **应用包名** | `com.starfie1d.cexing` |
| **内核与规则** | [Mihomo Smart](https://github.com/vernesong/mihomo) 统计选线，使用随包分发的离线规则，不需要额外下载模型 |
| **对应源码与校验** | [正式发行](https://github.com/Starfie1d1272/Cexing/releases)附带 `cexing-sources.tar.gz`、依赖许可声明和 `SHA256SUMS` |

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
- 分流基线与 AI 固定出口的处理参考了 [Mihomo Native](https://github.com/Starfie1d1272/mihomo-native)。
- 全部第三方组件来源、固定提交与许可证全文见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

<details>
<summary><strong>English Summary</strong></summary>

**Cexing (策星)** is an open-source, native HarmonyOS client for all-day background connectivity and smart routing. Bring your own Clash or Mihomo subscription; Cexing does not provide subscriptions or proxy nodes.

- **Designed for all-day background connectivity:** Designed for Wi-Fi and mobile-data changes, screen lock, and subscription updates. System background tasks help keep the VPN running. Cexing can try to reconnect after an unexpected interruption if enabled, and stays disconnected when you turn it off yourself.
- **Smart routing by default:** Import by link, file, clipboard, or QR code. Cexing keeps the usable nodes and proxy providers from your subscription. Mihomo Smart uses bundled domain and mainland China IPv4/IPv6 rules without manual YAML editing or runtime rule downloads. Routing rules guard against silently sending proxied traffic direct if a route fails.
- **Separate routes for AI:** The shared AI group covers ChatGPT/OpenAI, Claude, Gemini, Copilot, and other services. It selects a node automatically by default, or you can pin a node or pause the group. OpenAI, Claude, and Gemini can each have a separate setting. If a pinned node is no longer available, Cexing prompts you to choose another rather than silently changing regions or sending traffic direct.
- **Native ArkUI and bundled Zashboard:** Connect, manage subscriptions, or change settings from three main tabs. Cexing supports system background notifications and home-screen widgets. The bundled offline panel shows live connections, traffic, node latency, rule matches, and logs, and lets you switch nodes and manage policies. It uses [Starfie1d1272/zashboard](https://github.com/Starfie1d1272/zashboard) v3.31.0 from the `cexing-host` branch.
- **Local data and diagnostics:** Subscription details, nodes, and preferences stay on your device. There is no telemetry. Export a structured, redacted support bundle from Settings → Diagnostics when needed. See the [privacy notice](docs/privacy.md).

**Get started:** Download the recommended default ARM64 HAP from [GitHub Releases](https://github.com/Starfie1d1272/Cexing/releases/latest). If your signing tool or profile reports that the required background-task permission is missing, choose the no-ACL HAP instead. Sign and install locally, then import your subscription and connect. Use the same signing identity for upgrades. Each release includes the corresponding source archive, license notices, and checksums. See the [installation guide](docs/how-to/device.md) for device requirements.

</details>
