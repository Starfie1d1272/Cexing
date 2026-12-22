# 本地诊断与日志

策星的诊断分为两条本地链路：UI 进程写入的轻量 host 事件与诊断页导出的支持包，以及 Go 内核侧用于日志脱敏、内核事件和检查记录的诊断存储。两者均只保存在应用私有沙箱，不自动上传，UI 层零 `libentry.so` 依赖。

## UI 侧诊断服务

`DiagnosticsService` 位于 UI 进程，不调用 NAPI 或 Go。事件保存到 `filesDir/diagnostics/host-events.json`（最多 128 条），通过临时文件写入与原子移动落盘。事件字段为 `at`、`operation`、`stage`、`outcome`，可选 `code`、`reason`、`durationMs`；`code`/`reason` 通过有限字符集校验，不接收原始异常、URL、配置或凭据。写入失败只返回 `false`，不改变 VPN 控制结果。

- `initialize(context)` 读取已有事件并生成环境快照，相同 `filesDir` 重复调用幂等。
- `observe(context)` 订阅 `VpnController.onChanged`，把状态变化与最近启动失败记录为 `operation=vpn` 事件；返回释放函数，页面或 Ability 重建由 `AppRuntime` 持有并释放。
- `record(context, phase)` 追加事件并截断到最近 128 条。
- `check(context, kind, proxy)` 在 Connected 且配置代次/流量会话未变化时执行：`controller` 调用认证 `GET /version`；`dns`、`connection`、`delay` 调用认证 `POST /ohos/diagnostics/check`；`bandwidth` 固定返回跳过，不自动启动大流量测试。请求前后核对会话，迟到结果标记为取消；非 200 响应保留凭据缺失、授权失败或 HTTP 状态等固定阶段。当前诊断页未接线代理选择列表，`proxy` 默认为空。
- `exportBundle(context)` 生成 `cexing-support-bundle/1` JSON，写入 `cacheDir/cexing-support.json`，内容为 `schema`、`exportedAt`、`environment`（应用版本、系统/SDK、设备与允许的设置偏好，标明为偏好而非运行时确认）、`events`（上述最多 128 条）与 `runtime`（Connected 时读取 `/version`，否则为 `offline_or_unavailable`）。导出不触发任何网络检查。

诊断页的保存/分享流程在导出后调用 `DiagnosticsBundleView.facts` 生成展示摘要。当前该解析器仍要求旧 Go 支持包字段 `sources`，而 UI 导出器已改为 `environment/events/runtime`，两者尚未统一；在该回归修复前，导出后展示摘要可能返回“导出失败”，文件生成逻辑本身已完成。涉及字段的调整列入后续变更，不在清理中改变行为。

## Go 内核诊断存储

Go 内核的 `diagnosticStore` 仍用于：

- 内核日志事件与失败的拨号/DNS/启动/重载记录（`kernelDiagnostic`、`kernelDiagnosticLog`），并在 `/ohos/diagnostics/check` 中保存 DNS、连接与延迟检查记录。
- 普通日志与诊断字段脱敏：进程内维护脱敏字典，登记运行中与历史配置中的敏感值；容量上限为 16384 个值或 8 MiB，满额后省略自由文本，不影响结构化阶段/错误码。日志、错误原因链、端点、节点名与凭据在落盘前脱敏，名称/端点用私有安装密钥关联，导出时再加盐，不导出密钥。字段采用白名单/数值范围，未知值只保留关联 identity。
- 内核 journal 按 host/kernel 两条流分开存储，每进程首次写入时轮转 current/previous/older 三个会话；每个 journal 最多 256 条和 192 KiB，写入使用 0600 临时文件、fsync 与原子 rename。允许的代表性事件与检查结果由 `core/diagnostics_*.go` 定义。
- Go 侧 `diagnosticBundle(home)` 可生成包含 host/kernel 分源、省略计数与检查覆盖的支持包，但当前没有 NAPI/UI 调用路径，仅由 Go 回归测试覆盖；UI 诊断页实际使用上面的本地 `DiagnosticsService` 导出。字段与展示器统一前，不应把 Go bundle 当作当前真机导出契约。

日志与诊断不采集成功流量或一般 Mihomo 浏览日志；原始 `mihomo.log`、系统 hilog 与订阅侧车文件不自动作为附件。字段词表在 `core/diagnostics_fields.go`，未列入的阶段、原因或错误码记为 `unknown` 并保存包内关联 identity，不允许通过“符合标识符格式”传入任意明文。

## 检查范围

检查只在用户明确执行时联网，且只访问固定目标：

- **DNS**：通过配置的核心 resolver 对 `example.com` 执行一次 A 查询，保存 rcode、答案数量、截断标志与耗时，不导出解析地址。缓存命中可能不触发外部查询；结果不证明系统 TUN 的 DNS 劫持正常。
- **connection/delay**：选定代理适配器向固定 `www.gstatic.com` HTTPS `/generate_204` 拨号，区分代理拨号、TLS 握手与 HTTP 状态，发送一次 HEAD，不读响应正文。提供总耗时与子阶段耗时，不称为带宽测试，也不证明设备浏览器经 TUN 转发成功；未选代理或内核未就绪有明确跳过原因，不自动替用户选 `DIRECT`。
- **bandwidth**：服务不执行，只记录需要独立显式带宽操作的原因。

Controller 检查保留凭据缺失、授权拒绝、HTTP 码和平台传输码。认证接口限制固定 kind、256 字节以内代理名、单个并发探针与 8 秒截止，不接受 URL、正文或任意目标。

## 普通日志与 stderr

“内核日志记录到文件”开关默认关闭，只控制普通 `mihomo.log`；不关闭 hilog、stderr 故障类别或结构化诊断事件。

- Go 日志的 hilog、stdout、Controller `/logs` 与 `mihomo.log` 共用同一脱敏器：保留当前和历史配置中的敏感值字典，URL 整体去除，凭据、节点/组标识、IP（含 IPv6）与路径按脱敏值处理；认证头整个字段及折行续行统一省略，不依赖具体 scheme。没有头名称的已知认证 scheme 也保守省略同一行后续文本。字典不可用或达到容量时省略自由文本；文件写入前再次执行脱敏和长度限制。
- `mihomo.log` 与 `mihomo.log.old` 各不超过 2 MiB，文件 0600。每次写入检查七天保留期，下次启动产生首条日志时也会清理；应用完全不运行时不会唤醒系统执行清理。写入持有非阻塞进程间锁并重新打开当前文件，避免跨进程轮转后向旧 inode 追加。符号/硬链接、FIFO、非本 UID 文件拒绝；无脱敏标头的旧日志代在首次写入时清除。写入失败退避 30 秒，锁竞争可丢弃普通文件行而不等待另一进程。
- bridge 在首次带 `homeDir` 的请求、加载 Go 前，验证目录真实路径、所有权及组/其他用户不可写权限。stderr 使用其中的 0700 `runtime-logs`，当前/旧文件各 256 KiB、0600，并按写入时的七天期限清理。旧硬编码位置的原始 `go_stderr.log` 会删除。stderr 早于 Go 字典，任意 panic 值、堆栈参数和路径均可能含敏感内容，因此只落时间和固定事件类别（panic、fatal、traceback 或 stderr），明确 `detail_omitted`，不描述为完整崩溃堆栈。捕获管道写端非阻塞，单行内存最多 512 字节，磁盘工作在独立消费者线程执行，失败退避。

## 参考与验证

诊断脱敏与轮转设计参考 [Mizar 支持包](https://github.com/Starfie1d1272/Mizar/blob/c5a2633d15e0d7efd0c5d4ca1bf71ff8932c7dd8/apps/companion/src/support/routes.ts)、[Mizar 日志契约](https://github.com/Starfie1d1272/Mizar/blob/c5a2633d15e0d7efd0c5d4ca1bf71ff8932c7dd8/apps/companion/src/support/logs.ts) 与 [lumberjack](https://github.com/natefinch/lumberjack) 的轮转设计，未复制外部源码或添加日志依赖。锁语义依据 [flock](https://man7.org/linux/man-pages/man2/flock.2.html)，管道背压依据 [pipe](https://man7.org/linux/man-pages/man7/pipe.7.html)。

合成回归覆盖隐私脱敏、事件持久化、检查边界、日志轮转与错误码词表；Linux/宿主测试不证明 HarmonyOS 沙箱、进程强杀或真机崩溃捕获，须按 [设备指南](../how-to/device.md) 在真机核验。
