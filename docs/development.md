# 开发顺序与验收门槛

这里定义依赖与完成条件，工作进度留在 PR/Issue。未通过前置门槛，不删除它保护的可用能力。

| 顺序 | 工作 | 前置与验收 |
|---|---|---|
| 1 | 运行时与 Controller 安全 | 保持 VPN 状态机；统一回环/端口/随机密钥，原生 REST/WS 认证通过；系统会话健康与 Controller 探活分开 |
| 2 | ProfileStore v2 与 Smart 托管渲染 | 依赖平台强约束；通过 [配置契约](reference/configuration.md) 的导入/更新/LKG/热重载回退、Smart 与 AI 出口分组、离线 `.mrs` 自愈用例 |
| 3 | Zashboard | 依赖认证与 LKG/热重载；持续通过 [面板契约](reference/integrations.md#zashboard)；旧页删除前证明无生产路由调用，保留现有面板错误恢复；ArkWeb 真机单独验收 |
| 4 | Mihomo Smart | 使用固定统计模式模块（LightGBM 模型与联网下载已禁用），许可明确；保持 ABI，通过 [Smart 契约](reference/integrations.md#mihomo-smart) 和真机转发验证 |
| 5 | 平台可靠性 | [设备测试](how-to/device.md#真机验收方法)：UDP/DNS、IPv6、路由排除、日常低流量后台运行、网络切换与异常恢复 |
| 6 | 发布与独立品牌 | 可复现源码/资源、发行身份、许可证、签名流程与回退；应用身份与签名 Profile 一致 |

资源构建和内核调查可独立开展，运行验收沿上述依赖合流。不要把换核、面板、热重载和后台机制同时混改成一次无法定位问题的验证。

每个实现 PR 给出触发条件、行为变化、测试结果和未覆盖边界。配置测试用合成 fixture；VPN 测试覆盖就绪/失败/迟到回调/取消；系统测试记录真实流量。构建通过不替代真机验收。

问题、研究与验收结果在 [Issues](https://github.com/Starfie1d1272/Cexing/issues) 和对应 PR 跟踪。
