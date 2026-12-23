# 后台保活与通知参考

`LiveViewKeeper` 在串行生命周期队列中维护单一 `BackgroundState`，不修改 `VpnController.status`。`task` 表示本进程拥有任务的观测状态：`unknown`、`disabled`、`requesting`、`active`、`suspended`、`failed`、`revoked`、`user-stopped`、`permission-denied`；`notification` 独立为 `unknown`、`ready`、`failed`，`suspendReason` 保存系统给出的原因码。不再保留重复的 `running`、`suspended`、`userStopped`、`autoApplyAllowed` 布尔。`active` 不保证 VPN 数据路径、息屏存活或未来不被系统撤销；`notification=ready` 表示系统返回计算任务通知 ID，或数据传输通知发布成功。

`AppRuntime.backgroundState()` 返回快照；`onBackgroundChanged(listener)` 返回解绑函数，页面销毁只解绑观察者。`retryBackground()` 仅在当前进程上下文、VPN Connected 且持久设置 `keepAlive` 已开启时调用 `LiveViewKeeper.retry`，不开启偏好、不重启 VPN；显式重试会清除用户移除与未授权导致的自动申请禁止，并在任务挂起或未运行时重新申请。后台常驻通知失败时复用已取得的任务重新发布；用户主动划掉任务后前台 `ensure` 不自动恢复，只有显式重试或重新连接恢复。

`BackgroundNotice` 仅在 Connected 且任务申请失败、系统撤销、暂停或后台常驻通知发布失败时显示一句短反馈和重试、设置入口。未知初始状态、申请中、健康、关闭偏好及用户取消不显示故障。用于首页时传入 `status` 和 `visible: rootVisible && currentVisibleTab === 0`；放在可滚动操作区中，不挤占底部连接按钮。首页和诊断页已接线，不复制反馈状态或重试接口。

## 生命周期与系统撤销

任务申请、取消、暂停/恢复和异步通知以当前任务身份（`continuousTaskId`）及代次过滤，全部启停、挂起、取消与通知发布串行执行。关闭偏好或断开期间迟到的授权结果只清理任务，不发出新成功；重复点击不会同时申请两份任务。`ensure` 对 `active`/`suspended` 不自动重建；挂起的任务由显式 `retry` 重新申请并重建。

系统取消事件 `continuousTaskCancel` 优先读取 `detailedReason`，缺失时回退 `reason`：

- `detailedReason=3`（`USER_CANCEL_REMOVE_NOTIFICATION`）或缺失 detailed 且 `reason` 为 `USER_CANCEL`/`USER_CANCEL_REMOVE_NOTIFICATION`：视为用户移除，记录 `user-stopped`，不自动重建；尊重用户意愿直到显式重试或重新连接。
- `detailedReason=14`（`USER_UNAUTHORIZED`）：记录 `permission-denied`，停止自动申请直到显式重试。
- `reason=USER_CANCEL(1)` 且 `detailedReason=DATA_TRANSFER_NOT_UPDATE(12)` 等其他系统撤销：记录 `revoked`，等待下次前台 `ensure`；不在后台重申请。
- 申请任务返回权限错误码 `201`、`401`、`9800005` 时记录 `permission-denied` 并停止自动申请，直到显式重试；其他失败保留 `failed`。

`continuousTaskSuspend` 记录 `task=suspended` 与 `suspendReason` 并停止刷新定时器，`continuousTaskActive` 由系统恢复为 `active`，仅数据传输模式恢复 5 分钟更新并立即刷新通知；`onSuspend` 收到 `suspendState=false` 也恢复到 `active`。挂起、恢复与取消通过 `DiagnosticsService.record` 写入 `operation=background` 的有界 host 事件（`task_start`、`task_cancel`、`task_suspend`、`task_resume`），默认界面不展示平台错误原文。

## 后台常驻通知

默认包声明受限 ACL `KEEP_BACKGROUND_RUNNING_SYSTEM`，设备支持且获授权时使用 `MODE_TASK_KEEPING + SUBMODE_NORMAL_NOTIFICATION`；复用系统普通通知，不启动周期刷新。缺少能力或计算任务权限被拒时回退 `MODE_DATA_TRANSFER + SUBMODE_LIVE_VIEW_NOTIFICATION`；无受限 ACL 兼容包直接使用后者。通知通过当前 SDK 支持的 `notificationManager.publish` 更新同一通知 ID 的数据传输内容；不调用 `updateBackgroundRunning` 续期。

后台常驻通知只显示连接时长与真实流量，不再显示代理模式/策略组名称，也不查询 `/proxies`、`/configs` 或刷新元数据；已删除 `LiveViewStrategy.ets`、`refreshDisplayGroup()` 与 `refreshMeta()`。通知发布结果独立于任务状态，发布失败不撤销任务，失败时复用已取得任务重试发布。

保活任务只读取真实流量，不发起主动测速、延迟探测或 PUT 选择组。`LiveViewKeeper` 每 5 分钟（`UPDATE_INTERVAL_MS`）读取 `/ohos/traffic-total` 的内核累计上/下行字节，与上次采样做差分得到速率并发布更新；系统允许进程运行时按周期执行；锁屏深睡冻结时不保证更新，系统可撤销任务。短周期内没有流量时不伪造进度；计数回退时归零速率，Controller 失联或任务暂停/撤销时按状态清理显示。前台/后台切换时 `AppRuntime` 调整健康探活，后台不增加高频轮询。

任务只从前台发起，建立后应答时会再次核对 VPN Connected 与 `/ohos/session` active；仅任务身份与当前工作代次匹配的异步流量结果可以写入通知。依据：[OpenHarmony backgroundTaskManager 官方接口](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-backgroundtasks-kit/js-apis-resourceschedule-backgroundTaskManager.md)。仅借鉴 API 契约，无复制外部实现。长时间息屏、低流量转发与系统撤销后的真实设备行为按 [设备指南](../how-to/device.md) 真机验收。

面板端 Smart 与策略组展示边界以锁定源码 [third_party/zashboard/source.json](../../third_party/zashboard/source.json)（`Starfie1d1272/zashboard` `cexing-host` 分支）为准；本实现不复制外部模板。
