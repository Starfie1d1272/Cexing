# 本地诊断与日志

策星的诊断分为本地 UI 事件/支持包与 Go 内核侧脱敏日志和 DNS 检查。两者均只保存在应用私有沙箱，不自动上传，UI 层零 `libentry.so` 依赖。

## UI 侧诊断服务

`DiagnosticsService` 位于 UI 进程，不调用 NAPI 或 Go。事件保存到 `filesDir/diagnostics/host-events.json`（最多 128 条），通过临时文件写入与原子移动落盘。事件字段为 `at`、`operation`、`stage`、`outcome`，可选 `code`、`reason`、`durationMs`；`code`/`reason` 只接受 `^[0-9a-zA-Z_:\-]{1,64}$`，不接收原始异常、URL、配置或凭据。写入失败只返回 `false`，不改变 VPN 控制结果。

- `initialize(context)` 读取已有事件并生成环境快照，相同 `filesDir` 重复调用幂等。
- `observe(context)` 订阅 `VpnController.onChanged`，把状态变化与最近启动失败记录为 `operation=vpn` 事件；返回释放函数，页面或 Ability 重建由 `AppRuntime` 持有并释放。
- `record(context, phase)` 追加事件并截断到最近 128 条。后台任务事件使用 `operation=background`，覆盖 `task_start`、`task_cancel`、`task_suspend`、`task_resume`、`task_reapply` 等阶段，原因与错误码受同一有限字符集约束。
- `check(context, kind)` 仅支持 `controller` 与 `dns`：`controller` 调用认证 `GET /version`；`dns` 调用认证 `POST /ohos/diagnostics/check`，请求体只有 `{ "kind": "dns" }`。在 Connected 且配置代次/流量会话未变化时执行；请求前后核对会话，迟到结果标为 `cancelled` 且不持久化；非 200 响应保留 `controller_authorization` 或 `controller_http` 等固定阶段。检查结果最多追加一条有界 host 事件，事件字段受上述字符集约束。旧的 `connection`/`delay`/`bandwidth` 探针、探测词表与中文资源已删除。
- `exportBundle(context)` 生成 `cexing-support-bundle/1` JSON，写入 `cacheDir/cexing-support.json`，内容为 `schema`、`exportedAt`、`environment`（应用版本、系统/SDK、设备与允许的设置偏好，标明为偏好而非运行时确认）、`events`（最多 128 条，含后台撤销/挂起/恢复与启动失败/检查事件）与 `runtime`（Connected 时读取 `/version`，否则为 `{"status":"offline_or_unavailable"}`）。导出不触发任何网络检查。

诊断页的保存/分享流程在导出后调用 `DiagnosticsBundleView.facts` 校验当前协议（不超过 1 MiB，且 `schema`、`exportedAt`、`events`、`environment`、`runtime` 类型有效）并生成摘要：导出时间、事件条数、运行状态（`runtime.version` 缺失时显示离线/不可用）、应用版本与系统版本。非法或超限包按导出失败处理；文件生成本身不触发网络检查。

## Go 内核检查与脱敏

Go 侧不再保留多代 journal 或通用诊断存储；`/ohos/diagnostics/check` 只接受严格 JSON `{ "kind": "dns" }`，未知字段或其它 kind 返回 400，同一时刻只允许一个探针（并发返回 429）。

- **DNS 检查**：在 `tunListener != nil` 时使用当前配置的 `resolver.DefaultResolver` 对 `example.com` 执行一次 A 查询，8 秒截止；保存阶段、结果、耗时、rcode、答案数量、截断标志与错误码，不导出解析地址。内核未就绪返回 `stage=precondition, outcome=skipped, reason=core_not_ready`。缓存命中可能不触发外部查询；结果不证明系统 TUN 的 DNS 劫持正常。
- **独立脱敏器**：`core/redaction.go` 的 `logRedactor` 与日志目标分离，进程内维护有界私有配置值字典（16384 个值或 8 MiB），以 HMAC 生成 `object-...` 标识替换节点名、域名、IP 与引用值；URL 整体去除，认证头及折行续行整段省略，凭据字段、路径、十六进制标识与引号文本按脱敏值处理。字典不可用或达到容量时省略自由文本（`DETAIL_OMITTED_*`）；错误原因链最多四层并保留结构化 code/errno/DNS 码。
- **诊断错误边界**：`/ohos/diagnostics/check` 的错误响应只含脱敏后的错误对象。其它旧 Go 诊断字段词表与 `diagnostics_*` 持久化文件已删除；新增检查或事件必须使用有界字段并在 host-events 记录，不开放任意目标、URL 或正文。

支持包只在 UI 进程由 `DiagnosticsService` 生成，Go 侧不保留第二套导出路径。日志与诊断不采集成功流量或一般 Mihomo 浏览日志；原始 `mihomo.log`、系统 hilog 与订阅侧车文件不自动作为附件。

## 普通日志与 stderr

“内核日志记录到文件”开关默认关闭，只控制普通 `mihomo.log`；不关闭 hilog、stderr 故障类别或 host 诊断事件。普通日志默认最低级别为 `warning`，普通日志级别使用原子值并发安全保存；`startLogRelay` 在格式化与脱敏前先按该阈值过滤事件，配置热重载成功或 `PATCH /configs` 更新 `log-level` 时同步更新该阈值。Controller `/logs` 面板流保留独立的 `level` 查询参数语义，不改变普通 hilog/文件过滤阈值。

- 普通 hilog/文件与 `/logs` 均复用同一脱敏器：保留当前和历史配置中的敏感值字典，URL 整体去除，凭据、节点/组标识、IP（含 IPv6）与路径按脱敏值处理，认证头整个字段及折行续行统一省略；容量或初始化异常时省略自由文本；文件写入前再次脱敏并限制长度。
- `mihomo.log` 与 `mihomo.log.old` 各不超过 2 MiB，文件 0600，带 `CEXING_REDACTED_LOG_V1` 标头。每次写入检查七天保留期，下次启动产生首条日志时也会清理；应用完全不运行时不会唤醒系统清理。写入持有非阻塞进程间锁并重新打开当前文件，避免跨进程轮转后向旧 inode 追加。符号/硬链接、FIFO、非本 UID 文件拒绝；无脱敏标头的旧日志代在首次写入时清除。写入失败退避 30 秒，锁竞争可丢弃普通文件行而不等待另一进程。
- bridge 在首次带 `homeDir` 的请求、加载 Go 前，验证目录真实路径、所有权及组/其他用户不可写权限。stderr 使用其中的 0700 `runtime-logs`，当前/旧文件各 256 KiB、0600，并按写入时的七天期限清理。旧硬编码位置的原始 `go_stderr.log` 会删除。stderr 早于 Go 字典，任意 panic 值、堆栈参数和路径均可能含敏感内容，因此只落时间和固定事件类别（panic、fatal、traceback 或 stderr），明确 `detail_omitted`，不描述为完整崩溃堆栈。捕获管道写端非阻塞，单行内存最多 512 字节，磁盘工作在独立消费者线程执行，失败退避。

## 参考与验证

诊断脱敏与轮转设计参考 [Mizar 支持包](https://github.com/Starfie1d1272/Mizar/blob/c5a2633d15e0d7efd0c5d4ca1bf71ff8932c7dd8/apps/companion/src/support/routes.ts)、[Mizar 日志契约](https://github.com/Starfie1d1272/Mizar/blob/c5a2633d15e0d7efd0c5d4ca1bf71ff8932c7dd8/apps/companion/src/support/logs.ts) 与 [lumberjack](https://github.com/natefinch/lumberjack) 的轮转设计，未复制外部源码或添加日志依赖。锁语义依据 [flock](https://man7.org/linux/man-pages/man2/flock.2.html)，管道背压依据 [pipe](https://man7.org/linux/man-pages/man7/pipe.7.html)。

合成回归覆盖隐私脱敏、并发级别过滤、会话/错误码边界、host 事件持久化与后台任务诊断记录、日志轮转和 DNS-only 检查；Linux/宿主测试不证明 HarmonyOS 沙箱、进程强杀或真机崩溃捕获，须按 [设备指南](../how-to/device.md) 在真机核验。
