# GeoData 来源、许可与规则变化

本包 `geoip.metadb` 从固定输入生成：DB-IP 2026-10 Country Lite 和 ASN Lite，gaoyifan/china-operator-ip 中国运营商列表，Tor Metrics 出口快照，以及 Cloudflare、Telegram、Google、Fastly 和 AWS 公开 IP 列表。输入、摘要、转换脚本、来源及差异见源码包 `third_party/geodata-candidate/`。DB-IP 数据依据 CC BY 4.0 使用：IP Geolocation by DB-IP，https://db-ip.com ；许可正文为 `licenses/DBIP-CC-BY-4.0.txt`。Tor Metrics 对其站点数据提供 CC0 声明，gaoyifan 快照附 MIT 许可。服务商快照的具体适用条件和来源说明见源码包；请勿把某一个项目根许可当作所有数据的许可。

GeoIP 使用 DB-IP Lite 的国家与 ASN 数据，精度和覆盖与旧 GeoLite 不同；CN 沿用运营商输入语义，服务商 IP 和 Tor 数据按固定快照更新。各分类地址集合增减统计见源码包 `third_party/geodata-candidate/IP-DIFF.jsonl`。转换器 `MetaCubeX/geo` 按 GPL-3.0 提供，固定来源、补丁与 Go 依赖声明随源码包；工具许可本身不自动决定输出数据许可。

HTTPDNS 取 [GetSomeFries 固定版本](https://github.com/VirgilClyne/GetSomeFries/blob/b4aa767bcbc4d39bea5b549a3277a00517891d1e/ruleset/HTTPDNS.Block.list) 的原有 22 项，原文件和 GPL-3.0 许可随包。`httpdns.baidu.com`、`httpdns.baidubce.com`、`httpsdns.baidu.com` 从该上游精确匹配改为后缀匹配，保留先前行为；不引入上游额外域名或 IP。

构建和发行检查核对资产身份、实际包含的声明与来源材料；它们不替代具体许可条件、订阅出口或设备验证。
