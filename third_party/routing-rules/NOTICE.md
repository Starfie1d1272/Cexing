# 离线规则数据来源

- 域名分类来自已锁定的 [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community/tree/dd4e3c080cee602512768e8109f89fafaa94b8ca)，MIT，见本目录 LICENSE、source.json 与源码包的原始 domains.json。现有的 Google CN、YouTube、小型私网保底清单保持原有来源及行为。MRS 无法表达的关键字和正则保留为 classical 规则。
- 中国 IPv4/IPv6 前缀复用已跟踪的 [gaoyifan/china-operator-ip 固定快照](https://github.com/gaoyifan/china-operator-ip/tree/af96830e7e2c992a00889745c58e3bef9ebc8587) cn4.txt.gz / cn6.txt.gz，MIT 许可正文与输入一同提供。它是基于运营商归属的分类，并非实时地理位置。使用 Mihomo 的 IP-CIDR MRS 引擎与 no-resolve，不为这个规则额外查询 DNS。
- 项目按成熟 Mihomo Native 的顺序组织共用分类；没有重新分发 MetaCubeX 聚合分支的 MRS 文件。平台特有下载和 AI 分类保持现有锁，避免未经核实的新来源。
- core/rulecatalog/cmd/buildmrs 使用仓库锁定的 Mihomo 转换器生成标准 MRS；完整源码、独立原始许可、固定输入和摘要随源码包提供。构建结果不等同真实设备验证。
