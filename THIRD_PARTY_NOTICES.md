# 第三方来源与声明

本项目沿用 [GPL-3.0](LICENSE)。脱离 GitHub Fork 关系不改变来源、版权或许可证义务；直接复用文件已有声明应保留。精确历史调查 SHA 见 [来源快照](https://github.com/Starfie1d1272/Cexing/blob/df757138/docs/evidence/2026-10-12-sources.md)，实际构建依赖以 `core/go.mod` / `go.sum` 为准。

| 来源 | 使用范围 | 许可与说明 |
|---|---|---|
| [ClashOH / tom-cat-mao](https://github.com/tom-cat-mao/clash-OpenHarmony) | ArkTS 工程、VPN/NAPI/Go 底座、构建脚本 | GPL-3.0；在原工程上精简宿主、解耦运行时，保留历史与适用声明 |
| [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo) | Go 依赖与数据面 | GPL-3.0；模块图及其传递依赖声明须随发行核查 |
| [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community) | 离线 AI、影音服务与国内域名分类，完整递归展开 | MIT；[固定来源与摘要](third_party/routing-rules/source.json)、[原始声明](third_party/routing-rules/LICENSE)。写入 `core/rulecatalog/data/domains.json`，运行时编译为 Mihomo 离线 `.mrs` 规则（无法编码的少量条目保留 classical 规则），不是服务可用性或地域授权清单 |
| GeoData 固定输入与转换器（DB-IP Lite、gaoyifan/china-operator-ip、Tor Metrics、Cloudflare/Telegram/Google/Fastly/AWS、[Loyalsoldier/geoip](https://github.com/Loyalsoldier/geoip) 配置、[MetaCubeX/geo](https://github.com/MetaCubeX/geo)） | 构建时生成固定 `geoip.metadb`；GeoSite 已退役，域名规则由内置离线 `.mrs` 承担 | 各输入许可与分发限制见 [GeoData 声明](third_party/geodata/NOTICE.md)：DB-IP CC BY 4.0、gaoyifan MIT、Tor Metrics CC0、Loyalsoldier 配置声明 CC BY-SA 4.0、转换器 `MetaCubeX/geo` GPL-3.0；服务商快照与适用范围须逐项核查，二进制不入源码仓库 |
| [vernesong/mihomo](https://github.com/vernesong/mihomo) | 固定 Smart 内核（统计模式；Smart 组配置禁用 LightGBM/联网模型下载，不分发 `Model.bin`） | GPL-3.0；模块路径、版本与摘要以 `core/go.mod` / `core/go.sum` 为准，固定补丁及源文件身份见 `core/patches/` 与 `core-build.json`；完整 GPL 正文随包，发行仍须核查对应源码提供义务 |
| [DB-IP City Lite](https://db-ip.com/db/download/ip-to-city-lite) | 用户主动下载的 2026-10 城市库；公网 IP 仅在本机查询 | CC BY 4.0；保留 DB-IP.com 来源链接及许可，数据不随默认 HAP 内置，固定身份见 [城市库来源](third_party/city-geoip/source.json) |
| [Zashboard](https://github.com/Starfie1d1272/zashboard) | 锁定源码构建的离线面板资源，经宿主认证通道接入 Controller REST/WS | MIT；基于 Zephyruso/zashboard 演进，锁定身份、宿主适配和许可证见 [third_party/zashboard](third_party/zashboard/source.json)。HAP 内携带上游 LICENSE、依赖 notices；本地 Fira Sans 为 SIL OFL 1.1，地球贴图保留上游 CC BY 4.0 attribution。未分发许可未完整核实的上游旗帜字体，改用系统 emoji |

TunBox、Clash Mi、Bettbox、FlClash-ohos、Paws 是设计调查参考，见来源快照；不因参考就声称复制了它们的代码。尤其 TunBox 的项目许可未明确时，不复制其自有实现。Huawei SDK/NDK 与工具链由开发者按供应商授权取得，不随本仓库分发。

新代码、资源和第三方组件接入时登记来源、固定身份、许可及实际修改。公开项目不包含个人私有代理策略、订阅、真实节点或覆写脚本。
