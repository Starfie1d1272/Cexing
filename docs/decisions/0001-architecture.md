# ADR 0001：原生 VPN 宿主与 Web 控制面

状态：接受。日期：2026-10-12。后续演进说明：本文记录当时决策；LightGBM 模型与联网下载已禁用（保留统计 Smart），配置事务与候选版本已由 ProfileStore v2、LKG 与 `ManagedRouting` 热重载取代，诊断由原生服务与 Go 诊断存储共同承担，桌面连接卡片已恢复。

## 背景

需要 HarmonyOS 系统 VPN、订阅与原生生命周期，也需要成熟的策略组和代理诊断界面。ClashOH 提供已可构建的 ArkTS、VPN Extension、NAPI worker 与 Go wrapper；完整 Flutter 客户端引入额外 UI 和平台插件维护边界。

## 决定

沿用原生 VPN 底座，以 Mihomo Smart 为目标内核、Zashboard 为目标管理面板。ArkUI 管系统启停、授权、订阅、必要状态和设置，面板不拥有 VPN 生命周期。优先用 Mihomo external-ui 服务本地静态资源。

## 影响

需统一 Controller 认证、离线资源、配置持久化与许可声明。当时设想的配置事务与模型授权已由后续实现取代；Smart 编译兼容不证明运行稳定，网络行为仍需真机验收。调查身份见 [来源快照](https://github.com/Starfie1d1272/Cexing/blob/df757138/docs/evidence/2026-10-12-sources.md)。
