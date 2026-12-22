# GeoData 来源、许可与规则变化

本包 `geoip.metadb` 从固定输入生成：DB-IP 2026-10 Country Lite 和 ASN Lite，gaoyifan/china-operator-ip 中国运营商列表，Tor Metrics 出口快照，Cloudflare、Telegram、Google、Fastly 和 AWS 公开 IP 列表；Loyalsoldier/geoip 固定配置用于确定 ASN 与服务字段，MetaCubeX/geo 固定源码用于转换。输入、摘要、转换脚本、来源及差异见源码包 `third_party/geodata-candidate/`。DB-IP 数据依据 CC BY 4.0 使用：IP Geolocation by DB-IP，https://db-ip.com ；许可正文为 `licenses/DBIP-CC-BY-4.0.txt`。Tor Metrics 对其站点数据提供 CC0 声明，gaoyifan 快照附 MIT 许可。服务商快照的具体适用条件和来源说明见源码包；请勿把某一个项目根许可当作所有数据的许可。

GeoIP 使用 DB-IP Lite 的国家与 ASN 数据，精度和覆盖与旧 GeoLite 不同；CN 沿用运营商输入语义，服务商 IP 和 Tor 数据按固定快照更新。各分类地址集合增减统计见源码包 `third_party/geodata-candidate/IP-DIFF.jsonl`。转换器 `MetaCubeX/geo` 按 GPL-3.0 提供，固定来源、补丁与 Go 依赖声明随源码包；工具许可本身不自动决定输出数据许可。

`third_party/geodata/sources/HTTPDNS.Block.list` 取自 [GetSomeFries 固定版本](https://github.com/VirgilClyne/GetSomeFries/blob/b4aa767bcbc4d39bea5b549a3277a00517891d1e/ruleset/HTTPDNS.Block.list)，作为来源材料随包并在构建/发行校验中核对摘要；当前规则生成不再读取该文件，其上游内容和 GPL-3.0 许可原样保留。内部 ASN 与服务字段配置取自 [Loyalsoldier/geoip 固定提交](https://github.com/Loyalsoldier/geoip/blob/084eb113e458b82374919dabefbc49cd2c2dd079/config.json)，仓库声明 CC BY-SA 4.0，具体适用范围仍需按项目说明核对（对应许可文本随发行材料提供）。`MetaCubeX/geo` 转换器按 GPL-3.0 提供，固定来源与补丁见 `third_party/geodata-candidate/`。

构建和发行检查核对资产身份、实际包含的声明与来源材料；它们不替代具体许可条件、订阅出口或设备验证。
