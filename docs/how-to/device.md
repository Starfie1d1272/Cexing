# 签名与设备验证

策星支持 **HarmonyOS 6.0.2（API 22）及以上的 ARM64 设备**，应用包名为 `com.starfie1d.cexing`。

1. 在 [GitHub Releases](https://github.com/Starfie1d1272/Cexing/releases/latest) 下载 `entry-default-unsigned.hap` 和 `SHA256SUMS`。默认包使用已获 `ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM` 授权的签名 Profile，可申请计算任务。若签名工具或 Profile 不支持这项受限权限，改用 `entry-no-acl-unsigned.hap` 兼容包。
2. 核对下载摘要，在本地用轻启·安装器、HoKit 或华为调试签名工具签装。两种变体使用同一个包名，选装一种即可；覆盖升级要使用与原安装相同的签名身份。后台表现由系统调度，兼容包的实况窗在深睡或低流量时可能被系统撤销。

从源码构建的未签名包也需要用匹配包名的 AGC Profile 在本地签名。`scripts/sign-agc.sh` 默认读取工程内 `.signing/cexing-debug.{p12,cer,p7b}` 与 `CEXING_STORE_PW`（或私有 `store_pw`），私钥别名为 `cexing-debug`。签名材料不得入库；旧包名的 Profile 不能直接用于策星。

通过 HDC 核对目标设备后，运行 `scripts/install.sh` 覆盖安装并启动。手机调试与 VPN 首次授权由用户确认。包名变更会使用独立沙箱，先保留旧应用并通过其导出功能迁移配置；禁止卸载或清除用户数据来绕过问题。

## Smart 托管分流与独立 AI 出口

策星采用纯 Smart 托管分流架构：导入任何 Clash/Mihomo 订阅（无论原配置是否包含规则或策略组）时，宿主仅保留可用代理节点（`proxies`）与 `proxy-providers`，由内核渲染器统一生成：

- **日常代理组（Smart）**：使用 Mihomo `type: smart` 统计权重策略（Smart 组固定 `uselightgbm: false`、`collectdata: false`、`lgbm-auto-update: false`，不分发或加载 `Model.bin`），结合内置离线 `.mrs` 域名与 CN 双栈 IP 规则 自动完成国内外分流与选线。
- **独立 AI 出口**：通用 AI 出口组覆盖 ChatGPT/OpenAI、Claude、Gemini、Copilot 等主流 AI 服务，支持默认自动选线、固定节点或暂停；OpenAI、Claude、Gemini 还可按服务单独固定节点，并通过规则兜底防止因节点失效而静默回落到直连。

若订阅更新后原本固定的 AI 节点被移除，受影响的 AI 组会安全降级为 `REJECT` 并提示重新选择，不会阻断 VPN 冷启动或日常连接。

## 两项独立的流量验收

- **订阅服务额度/到期**：正常导入及更新后核对原站提供的已用、总量、剩余、本地到期日期和信息获取时间；列表摘要和详情一致。单独覆盖未提供、过期、超额、更新失败保留旧信息、前台重入时间重算，以及长 Unicode 名称/大字号的实际可读性。只使用获授权的订阅，不在报告中放 URL、原始头或节点。
- **本机实时/累计流量**：核对运行会话的速率与本机累计统计，并以实际请求验证转发。它不能替代订阅服务额度/到期，订阅信息也不能证明本机转发或累计计量正确。

## 真机验收方法

常用日志查看可运行 `bash scripts/logs.sh [过滤词]`（需要 HDC 设备连接）。

- **订阅与配置**：URL/文件/粘贴导入、更新、重命名、切换激活订阅；验证失败回退至最近有效配置（LKG）。
- **连接生命周期**：首次授权、启动中取消、正常断开/重连、异常恢复；迟到操作不能影响新会话。核对 `/ohos/session` 就绪边界、停止失败后的“断开未完成”核实与重试、旧会话拒绝。
- **独立 AI 出口与热重载**：在首页打开 AI 出口面板，分别验证默认跟随 Smart、单独固定节点、节点失效降级提示与热重载失败保留旧偏好；验证重载超时后的摘要核实与 LKG 竞态不覆盖新内容。
- **离线 Zashboard 面板**：REST/流量 WS 可用，返回、隐藏、失联/重连不停止 VPN，离线资源/CSP/ArkWeb 导航行为正常。
- **后台任务与常驻**：确认实际申请的任务类型：计算任务普通通知不跑流量刷新；兼容包实况窗仅在进程可运行时刷新。用户划掉任务不自动重建，系统撤销后回前台恢复；核对挂起与系统恢复；验证通知相关 host 事件导出。
- **网络与 24 小时常驻**：手机浏览器真实 TUN 请求（MTU 1400）、TLS/REALITY、DNS/UDP、IPv6、Wi-Fi 与蜂窝切换；连续息屏 8 小时以上唤醒直连及 24 小时周期性请求（常规/AI/直连）与自动恢复验收。

记录源码 SHA、HAP 摘要、系统版本及脱敏结果。源码审查、Linux 转发、SDK 构建与手机验收是不同证据；Connected 或 `/version` 不能单独证明真实转发。公共反馈不要上传订阅 URL、节点凭据或原始配置。
