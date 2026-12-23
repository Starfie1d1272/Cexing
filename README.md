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

策星是为 HarmonyOS 打造的开源原生智能分流客户端。导入自己的 Clash / Mihomo 订阅，即可开启日常连接与独立 AI 出口。

- **智能分流与自动选线**：Mihomo Smart 自动选择日常线路，内置离线规则；支持链接、文件、剪贴板与扫码导入订阅。
- **独立 AI 出口**：在连接页为 OpenAI、Claude、Gemini 单独固定节点，也可以交给 Smart 自动选择。
- **内置 Zashboard**：查看实时流量、连接和节点延迟，切换节点、管理策略。面板随应用安装（[Zashboard v3.31.0](https://github.com/Starfie1d1272/zashboard)，`cexing-host` 分支）。
- **原生连接体验**：在连接、订阅、设置三个入口完成日常操作；后台任务支持锁屏和退到后台时的连接，异常中断时可按你的设置尝试恢复。
- **资料留在本机**：订阅与偏好保存在设备上，无遥测。需要排查时，可在「设置 → 诊断」导出脱敏记录。详见[隐私声明](docs/privacy.md)。

## 三步上手

1. **下载**：打开 [GitHub Releases](https://github.com/Starfie1d1272/Cexing/releases/latest)，优先选择默认包 `entry-default-unsigned.hap`；若签名工具提示缺少计算任务权限，改用兼容包 `entry-no-acl-unsigned.hap`。可下载 `SHA256SUMS` 校验文件。
2. **签装**：两个包都需要本地签名，可使用轻启·安装器、HoKit 或官方调试签名工具。两包选其一，覆盖升级使用与原安装相同的签名身份。详见[签名与安装指南](docs/how-to/device.md)。
3. **连接**：在「订阅」中导入自己使用的订阅，返回「连接」并确认系统 VPN 授权。需要时可在连接页设置独立 AI 出口。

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

**Cexing (策星)** is an open-source, native HarmonyOS client for smart routing. Bring your own Clash or Mihomo subscription.

- **Smart routing:** Mihomo Smart selects routes for everyday traffic using built-in offline rules. Import a subscription by link, file, clipboard, or QR code.
- **Separate routes for AI:** Pin a node for OpenAI, Claude, or Gemini, or let Smart pick one.
- **Built-in Zashboard:** See live traffic, connections, and node latency. Switch nodes or manage routing policies from the panel.
- **Background support:** Enable background operation and choose whether Cexing tries to reconnect after an unexpected interruption. Subscription data and preferences stay on your device. See the [privacy notice](docs/privacy.md).

**Get started:** Download the recommended default HAP from [GitHub Releases](https://github.com/Starfie1d1272/Cexing/releases/latest). If your signing tool reports that the required background-task permission is missing, choose the no-ACL HAP instead. Sign and install locally, then import your subscription and connect. Use the same signing identity for upgrades. See the [installation guide](docs/how-to/device.md).

</details>
