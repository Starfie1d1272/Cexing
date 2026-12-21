# Smart 补丁来源

- 基于 vernesong/mihomo `daf3ad03021cca6031f4a7303ca6d861a14d5a16`（GPL-3.0），模块 ZIP 与 go.mod 摘要固定于 `core/go.sum`。
- `core/patches/smart-offline.patch` 保留统计 Smart 模式，禁用 LightGBM 模型加载、热重载与全部联网模型下载/更新；不再随包分发 `Model.bin` 或暴露 `/smart/model`、`/smart/status` 管理接口。
- `inbound-policy-race.patch` 仅对上述固定 fork 的构建专用模块缓存应用：LAN 允许/拒绝与免认证前缀以拷贝后的 atomic 快照发布，避免热重载写入与 mixed 入站读取并发访问同一 slice。源码与补丁摘要写入构建身份；编译后恢复原模块字节并复验完整性。
