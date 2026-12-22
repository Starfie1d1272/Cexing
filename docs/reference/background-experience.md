# 后台保障与反馈契约

`LiveViewKeeper` 在已有串行任务生命周期中维护 `BackgroundState`，不修改 `VpnController.status`。`task` 表示本进程拥有任务的观测状态：unknown、disabled、requesting、active、failed、revoked、user-stopped；`notification` 独立为 unknown、ready、failed。`suspended` 表示收到匹配当前任务的暂停事件。active 不保证 VPN 数据路径、息屏存活或未来不被系统撤销；notification ready 只表示本次发布成功。

`AppRuntime.backgroundState()` 返回快照；`onBackgroundChanged(listener)` 返回解绑函数，页面销毁只解绑观察者。`retryBackground()` 仅在当前进程上下文、VPN Connected 且持久设置 `keepAlive` 已开启时调用现有任务重试，不开启偏好、不重启 VPN。后台常驻通知失败时复用已取得的任务重新发布；用户主动划掉任务后，前台 ensure 不自动恢复，只有显式重试或重新连接恢复。

`BackgroundNotice` 仅在 Connected 且任务申请失败、系统撤销、暂停或后台常驻通知发布失败时显示一句短反馈和重试、设置入口。未知初始状态、申请中、健康、关闭偏好及用户取消不显示故障。用于首页时传入 `status` 和 `visible: rootVisible && currentVisibleTab === 0`；放在可滚动操作区中，不挤占底部连接按钮。首页和诊断页已接线，不复制反馈状态或重试接口。

任务申请、取消、暂停/恢复和异步通知以当前任务身份及代次过滤。关闭偏好或断开期间迟到的授权结果只清理任务，不发出新成功；重复点击不会同时申请两份任务。日志保留错误细节，默认界面不展示平台错误原文。

依据：[OpenHarmony backgroundTaskManager 官方接口](https://github.com/openharmony/docs/blob/master/zh-cn/application-dev/reference/apis-backgroundtasks-kit/js-apis-resourceschedule-backgroundTaskManager.md)。仅借鉴 API 契约，无复制外部实现。长时间息屏、低流量转发与系统撤销后的真实设备行为按 [设备指南](../how-to/device.md) 真机验收。

## 后台常驻通知显示策略

主包使用 `MODE_DATA_TRANSFER + SUBMODE_LIVE_VIEW_NOTIFICATION` 常驻通知，未接入 `LiveViewKit` 状态栏胶囊。

后台常驻通知仅标 `显示策略 <组名>`，不会沿 `Selector.now` 推断全局出口，也不把 `REJECT` 当直连。显示组按可展示策略组顺序选择首个非 `GLOBAL` 可用组，不写回偏好；Controller 无法读取时省略名称。当前没有独立的显示组偏好或编辑入口。

保活任务只读取真实流量，不发起主动测速或延迟探测。`LiveViewKeeper` 以 5 分钟为刷新周期读取 `/ohos/traffic-total` 的内核累计上/下行字节，与上次采样做差分得到速率并刷新后台常驻通知；短周期内没有流量时不伪造进度。Controller 失联或任务暂停/撤销时按状态清理显示；后台刷新从不 PUT 选择组或切换模式。前台/后台切换时 `AppRuntime` 暂停或恢复健康定时器，后台不增加高频轮询。

面板端 Smart 与策略组展示边界以锁定源码 [third_party/zashboard/source.json](../../third_party/zashboard/source.json)（`Starfie1d1272/zashboard` `cexing-host` 分支）为准；本实现不复制外部模板。
