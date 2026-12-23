import BuildProfile from 'BuildProfile';
import { UiText } from './UiText';
/*
 * LiveViewKeeper.ets - 长时任务与系统通知
 * 已授权的 ACL 包优先申请计算任务及其普通通知；其余走数据传输实况窗。
 * 实况窗定时器仅在进程可运行时更新，不承诺熄屏深睡下继续执行。
 * 单个 task 状态表达 active/suspended/user-stopped/permission-denied 等阶段；
 * 启停、挂起、取消与通知发布共用一条生命周期队列串行执行。
 */
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent, common } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { CoreApi, formatRate } from './CoreApi';
import { Settings } from './Settings';
import { VpnController, VpnStatus } from './VpnController';
import { Logger } from './Logger';
import { DiagnosticsService, DiagnosticOutcome, DiagnosticPhase } from './DiagnosticsService';

const TAG = 'liveview';

/** 后台常驻通知刷新周期：5min（降低后台唤醒与 REST 开销；不保证系统授予持续运行） */
const UPDATE_INTERVAL_MS = 5 * 60 * 1000;
/** 胶囊品牌蓝（ARGB） */
const CAPSULE_BG = '#FF0A59F7';
/** 后台常驻通知类型：上传下载 */
const LIVE_VIEW_TYPE_CODE = 8;

/** downloadTemplate 模板数据（ArkTS 严格模式：命名 interface 显式标注，extends Record 满足 data 类型） */
interface TemplateDataExt extends Record<string, Object> {
  title: string;
  fileName: string;
  progressValue: number;
}

export type BackgroundTaskState = 'unknown' | 'disabled' | 'requesting' | 'active' | 'suspended' |
  'failed' | 'revoked' | 'user-stopped' | 'permission-denied';
export type BackgroundNotificationState = 'unknown' | 'ready' | 'failed' | 'disabled';
export type BackgroundTaskMode = 'unknown' | 'taskKeeping' | 'dataTransfer';
export interface BackgroundState {
  task: BackgroundTaskState;
  mode: BackgroundTaskMode;
  notification: BackgroundNotificationState;
  suspendReason: number;
}

export namespace LiveViewKeeper {
  let taskState: BackgroundTaskState = 'unknown';
  let notificationState: BackgroundNotificationState = 'unknown';
  let suspendReason: number = 0;
  const observers: ((state: BackgroundState) => void)[] = [];

  export function state(): BackgroundState {
    return { task: taskState, mode: isOwnedTask() ? (taskKeeping ? 'taskKeeping' : 'dataTransfer') : 'unknown',
      notification: notificationState, suspendReason: suspendReason };
  }

  export function onChanged(listener: (state: BackgroundState) => void): () => void {
    observers.push(listener);
    return (): void => {
      const index = observers.indexOf(listener);
      if (index >= 0) { observers.splice(index, 1); }
    };
  }

  function report(task: BackgroundTaskState, notification: BackgroundNotificationState = notificationState,
    reason: number = 0): void {
    if (taskState === task && notificationState === notification && suspendReason === reason) { return; }
    taskState = task; notificationState = notification; suspendReason = reason;
    for (const listener of observers.slice()) {
      try { listener(state()); } catch (_) { Logger.warn(TAG, 'background observer failed'); }
    }
  }

  export function needsAttention(value: BackgroundState): boolean {
    return value.task === 'failed' || value.task === 'revoked' || value.task === 'suspended' ||
      value.task === 'permission-denied' || (value.task === 'active' && (value.notification === 'failed' || value.notification === 'disabled'));
  }

  function recordDiagnostic(context: common.Context | null, stage: string, outcome: DiagnosticOutcome,
    reason?: string, code?: string): void {
    const ctx = context ?? lastContext;
    if (ctx === null) { return; }
    try {
      const request: DiagnosticPhase = {
        operation: 'background',
        stage: stage,
        outcome: outcome,
        reason: reason,
        code: code
      };
      DiagnosticsService.record(ctx, request).catch(() => {});
    } catch (_) {}
  }

  let notificationId: number = -1;
  let continuousTaskId: number = -1;
  /** VPN 连接时刻（后台常驻通知正计时起点） */
  let connectedAt: number = 0;
  let timerId: number = -1;
  let lastContext: common.UIAbilityContext | null = null;
  let eventsRegistered: boolean = false;
  // 所有任务启动、停止、挂起、取消与通知发布串行化，旧会话不能撤销新会话。
  let lifecycleQueue: Promise<void> = Promise.resolve();
  let lifecycleGeneration: number = 0;
  // 异步流量回调只允许写入发起它们的任务。
  let workGeneration: number = 0;
  let foreground: boolean = false;
  let taskKeeping: boolean = false;
  let lastUpBps: number = 0;
  let lastDownBps: number = 0;
  let lastTotalUp: number = -1;
  let lastTotalDown: number = -1;
  let lastSampleAt: number = 0;

  function isActive(generation: number): boolean {
    return taskState === 'active' && generation === workGeneration;
  }

  export function setForeground(value: boolean): void {
    foreground = value;
  }

  export function rebindContext(context: common.UIAbilityContext): void {
    lastContext = context;
  }

  function enqueue<T>(action: () => Promise<T>): Promise<T> {
    const result = lifecycleQueue.then(action);
    lifecycleQueue = result.then((): void => {}, (): void => {});
    return result;
  }

  function errorCode(e: Object): number {
    const code = (e as Record<string, Object>)?.['code'];
    return typeof code === 'number' && Number.isInteger(code) ? code : 0;
  }

  function isPermissionDenied(code: number): boolean {
    return code === 201 || code === 401 || code === 9800005;
  }

  function backgroundRequest(agent: WantAgent, keeping: boolean): backgroundTaskManager.ContinuousTaskRequest {
    const request = new backgroundTaskManager.ContinuousTaskRequest();
    request.backgroundTaskModes = [keeping ? backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING :
      backgroundTaskManager.BackgroundTaskMode.MODE_DATA_TRANSFER];
    request.backgroundTaskSubmodes = [keeping ? backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION :
      backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_LIVE_VIEW_NOTIFICATION];
    request.wantAgent = agent;
    return request;
  }

  function canRequest(intent: number): boolean {
    return foreground && intent === lifecycleGeneration;
  }

  function startUpdateTimer(generation: number): void {
    if (taskKeeping) { return; }
    if (timerId >= 0) {
      clearInterval(timerId);
      timerId = -1;
    }
    timerId = setInterval(() => {
      updateTick(generation).catch((e: Object) => {
        Logger.warn(TAG, 'update tick error: ' + errMsg(e));
      });
    }, UPDATE_INTERVAL_MS);
  }

  /** 仅前台申请；连接和保活选项由运行时负责。 */
  export function start(context: common.UIAbilityContext): Promise<boolean> {
    rebindContext(context);
    lifecycleGeneration++;
    const intent = lifecycleGeneration;
    return enqueue(async (): Promise<boolean> => {
      const ctx = lastContext;
      if (ctx === null || !canRequest(intent)) { return false; }
      return startTask(ctx, intent);
    });
  }

  export async function notificationEnabled(): Promise<boolean | null> {
    try { return await notificationManager.isNotificationEnabled(); }
    catch (_) { return null; } // Unavailable is not a denial.
  }

  async function refreshNotification(): Promise<boolean | null> {
    const generation = workGeneration;
    const enabled = await notificationEnabled();
    if (!isActive(generation)) { return enabled; }
    if (enabled === false) {
      report('active', 'disabled');
    } else if (taskKeeping) {
      report('active', enabled === true && notificationId >= 0 ? 'ready' : 'unknown');
    } else if (enabled === true && (notificationState === 'disabled' || notificationState === 'failed')) {
      await publishNow(generation);
    }
    return enabled;
  }

  export async function requestNotificationPermission(context: common.UIAbilityContext): Promise<boolean> {
    if (!foreground) { return false; }
    if (await notificationEnabled() === false && foreground) {
      try { await notificationManager.requestEnableNotification(context); }
      catch (_) {} // Denial never opens settings on the user's behalf.
    }
    return await enqueue(refreshNotification) === true;
  }

  /** Only called from an explicit settings action; opening settings is not a grant. */
  export async function openNotificationSettings(context: common.UIAbilityContext): Promise<boolean> {
    if (!foreground) { return false; }
    let opened = false;
    try {
      if (typeof notificationManager.openNotificationSettingsWithResult === 'function') {
        await notificationManager.openNotificationSettingsWithResult(context);
      } else {
        await notificationManager.openNotificationSettings(context);
      }
      opened = true;
    } catch (_) {
      Logger.warn(TAG, 'cannot open notification settings');
    }
    await enqueue(refreshNotification);
    return opened;
  }

  /** Explicit retry clears a user dismissal or authorization denial and retries the task. */
  export async function retry(context: common.UIAbilityContext): Promise<boolean> {
    rebindContext(context);
    if (!foreground || VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    if (taskState === 'active') {
      await enqueue(async (): Promise<void> => {
        if (taskState !== 'active') { return; }
        if (taskKeeping) { await refreshNotification(); }
        else { await publishNow(workGeneration); }
      });
      return notificationState === 'ready';
    }
    await enqueue(async (): Promise<void> => {
      await reset(true);
      report('unknown', 'unknown', 0);
    });
    if (VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    rebindContext(context);
    const acquired = await start(context);
    return acquired && state().task === 'active' && notificationState === 'ready';
  }

  async function startTask(context: common.UIAbilityContext, intent: number): Promise<boolean> {
    if (!Settings.load(context).keepAlive) {
      report('disabled', 'unknown', 0);
      return false;
    }
    if (taskState === 'user-stopped' || taskState === 'permission-denied') {
      return false;
    }
    if (taskState === 'active' || taskState === 'suspended') {
      return true;
    }
    report('requesting', 'unknown', 0);
    const generation = ++workGeneration;
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (generation !== workGeneration || !canRequest(intent)) {
        if (generation === workGeneration && intent === lifecycleGeneration) { report('unknown', 'unknown', 0); }
        return false;
      }
      const ctx = lastContext !== null ? lastContext : context;
      let res: backgroundTaskManager.ContinuousTaskNotification | null = null;
      if (BuildProfile.TASK_KEEPING_ACL) {
        const preferred = backgroundRequest(agent, true);
        try {
          if (preferred.isModeSupported()) {
            res = await backgroundTaskManager.startBackgroundRunning(ctx, preferred);
            taskKeeping = true;
          }
        } catch (e) {
          const code = errorCode(e);
          if (code !== 201 && code !== 9800005) { throw e as Error; }
          Logger.warn(TAG, 'taskKeeping unavailable code=' + code);
        }
      }
      if (res === null) {
        if (generation !== workGeneration || !canRequest(intent)) {
          if (generation === workGeneration && intent === lifecycleGeneration) { report('unknown', 'unknown', 0); }
          return false;
        }
        res = await backgroundTaskManager.startBackgroundRunning(ctx, backgroundRequest(agent, false));
      }
      notificationId = res.notificationId;
      continuousTaskId = res.continuousTaskId !== undefined ? res.continuousTaskId : -1;
      if (generation !== workGeneration || intent !== lifecycleGeneration) {
        return false; // 已取得任务身份，排队的 stop 负责释放。
      }
      const session = await CoreApi.getSessionState();
      if (generation !== workGeneration || intent !== lifecycleGeneration) {
        return false;
      }
      if (!Settings.load(ctx).keepAlive || VpnController.status !== VpnStatus.Connected ||
        session.status !== 'active') {
        await reset(true);
        if (intent === lifecycleGeneration) {
          report(!Settings.load(ctx).keepAlive ? 'disabled' : 'unknown', 'unknown', 0);
        }
        return false;
      }
      if (connectedAt === 0) {
        connectedAt = Date.now();
      }
      registerEvents();
      report('active', 'unknown', 0);
      Logger.info(TAG, 'task started mode=' + (taskKeeping ? 'taskKeeping' : 'dataTransfer') +
        ' notificationId=' + notificationId + ' continuousTaskId=' + continuousTaskId);
      recordDiagnostic(ctx, 'task_start', 'success', taskKeeping ? 'taskKeeping' : 'dataTransfer');
      if (taskKeeping) {
        await refreshNotification();
        return isActive(generation);
      }
      await publishNow(generation);
      if (!isActive(generation)) {
        return false;
      }
      startUpdateTimer(generation);
      return true;
    } catch (e) {
      const code = errorCode(e);
      const denied = isPermissionDenied(code);
      Logger.error(TAG, 'start failed code=' + code);
      await reset(true);
      if (intent === lifecycleGeneration) {
        report(denied ? 'permission-denied' : 'failed', 'unknown', 0);
      }
      recordDiagnostic(context, 'task_start', 'failed', denied ? 'unauthorized' : 'retryable',
        code === 0 ? 'START_FAILED' : `${code}`);
      return false;
    }
  }

  /** 前台兜底：VPN Connected && keepAlive；尊重用户移除与授权拒绝，挂起任务走显式重建。 */
  export function ensure(context: common.UIAbilityContext): void {
    if (!foreground || VpnController.status !== VpnStatus.Connected) {
      return;
    }
    if (!Settings.load(context).keepAlive) {
      return;
    }
    if (taskState === 'user-stopped' || taskState === 'permission-denied') {
      return;
    }
    if (taskState === 'active') {
      enqueue(refreshNotification).catch(() => {});
      return;
    }
    if (taskState === 'requesting') { return; }
    if (taskState === 'suspended') {
      return;
    }
    start(context).then((ok: boolean) => {
      if (!ok) {
        Logger.warn(TAG, 'ensure: task unavailable');
      }
    }).catch((e: Object) => {
      Logger.warn(TAG, 'ensure error: ' + errMsg(e));
    });
  }

  /** 停止定时器/监听，取消后台常驻通知，stopBackgroundRunning（优先带 continuousTaskId）。幂等。 */
  export function stop(context: common.UIAbilityContext): Promise<void> {
    rebindContext(context);
    lifecycleGeneration++;
    workGeneration++;
    const intent = lifecycleGeneration;
    return enqueue(async (): Promise<void> => {
      await reset(true);
      if (intent === lifecycleGeneration) {
        report(Settings.load(context).keepAlive ? 'unknown' : 'disabled', 'unknown', 0);
      }
    });
  }

  /** 复位全部资源。stopTask=true 时额外执行 stopBackgroundRunning。 */
  async function reset(stopTask: boolean): Promise<void> {
    workGeneration++;
    if (timerId >= 0) {
      clearInterval(timerId);
      timerId = -1;
    }
    if (!taskKeeping && notificationId >= 0) {
      try {
        await notificationManager.cancel(notificationId);
      } catch (e) {
        Logger.warn(TAG, 'cancel notification failed: ' + errMsg(e));
      }
    }
    if (eventsRegistered) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', onCancel);
      } catch (e) {
        Logger.warn(TAG, 'off cancel failed: ' + errMsg(e));
      }
      try {
        backgroundTaskManager.off('continuousTaskSuspend', onSuspend);
      } catch (e) {
        Logger.warn(TAG, 'off suspend failed: ' + errMsg(e));
      }
      try {
        backgroundTaskManager.off('continuousTaskActive', onActive);
      } catch (e) {
        Logger.warn(TAG, 'off active failed: ' + errMsg(e));
      }
      eventsRegistered = false;
    }
    if (stopTask && (notificationId >= 0 || continuousTaskId >= 0)) {
      const ctx = lastContext;
      if (ctx !== null) {
        try {
          if (continuousTaskId >= 0) {
            await backgroundTaskManager.stopBackgroundRunning(ctx, continuousTaskId);
          } else {
            await backgroundTaskManager.stopBackgroundRunning(ctx);
          }
          Logger.info(TAG, 'continuous task stopped');
        } catch (e) {
          Logger.warn(TAG, 'stopBackgroundRunning failed: ' + errMsg(e));
        }
      }
    }
    notificationId = -1;
    continuousTaskId = -1;
    taskKeeping = false;
    connectedAt = 0;
    lastUpBps = 0;
    lastDownBps = 0;
    lastTotalUp = -1;
    lastTotalDown = -1;
    lastSampleAt = 0;
  }

  function isOwnedTask(): boolean {
    return taskState === 'active' || taskState === 'suspended';
  }

  function onCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): void {
    enqueue(async (): Promise<void> => {
      await handleCancel(info);
    }).catch((e: Object) => {
      Logger.warn(TAG, 'cancel handler error: ' + errMsg(e));
    });
  }

  function onSuspend(info: backgroundTaskManager.ContinuousTaskSuspendInfo): void {
    enqueue(async (): Promise<void> => {
      await handleSuspend(info);
    }).catch((e: Object) => {
      Logger.warn(TAG, 'suspend handler error: ' + errMsg(e));
    });
  }

  function onActive(info: backgroundTaskManager.ContinuousTaskActiveInfo): void {
    enqueue(async (): Promise<void> => {
      await handleActive(info);
    }).catch((e: Object) => {
      Logger.warn(TAG, 'active handler error: ' + errMsg(e));
    });
  }

  async function handleSuspend(info: backgroundTaskManager.ContinuousTaskSuspendInfo): Promise<void> {
    if (!isOwnedTask() || continuousTaskId < 0 || info.continuousTaskId !== continuousTaskId) { return; }
    if (info.suspendState === false) {
      if (taskState !== 'active') {
        report('active', notificationState, 0);
        if (timerId < 0) { startUpdateTimer(workGeneration); }
      }
      return;
    }
    const reason = typeof info.suspendReason === 'number' ? info.suspendReason : 0;
    if (timerId >= 0) {
      clearInterval(timerId);
      timerId = -1;
    }
    report('suspended', notificationState, reason);
    Logger.info(TAG, 'task suspended id=' + info.continuousTaskId + ' reason=' + reason);
    recordDiagnostic(lastContext, 'task_suspend', 'success', 'system_suspended', `${reason}`);
  }

  async function handleActive(info: backgroundTaskManager.ContinuousTaskActiveInfo): Promise<void> {
    if (!isOwnedTask() || continuousTaskId < 0 || info.id !== continuousTaskId) { return; }
    if (taskState === 'active') { return; }
    report('active', notificationState, 0);
    Logger.info(TAG, 'task active id=' + info.id);
    recordDiagnostic(lastContext, 'task_resume', 'success', 'system_resumed');
    startUpdateTimer(workGeneration);
    if (taskKeeping) { await refreshNotification(); }
    else { updateTick(workGeneration).catch(() => {}); }
  }

  function registerEvents(): void {
    if (eventsRegistered) {
      return;
    }
    // 部分 on 成功后失败也须由 start 的 catch/reset 解绑。
    eventsRegistered = true;
    backgroundTaskManager.on('continuousTaskCancel', onCancel);
    backgroundTaskManager.on('continuousTaskSuspend', onSuspend);
    backgroundTaskManager.on('continuousTaskActive', onActive);
  }

  /**
   * 优先使用 detailedReason 分类，缺失时回退 reason：
   * - detailed USER_CANCEL_REMOVE_NOTIFICATION(3) 或缺失 detailed 时 USER_CANCEL / REMOVE：用户移除；
   * - reason=USER_CANCEL(1) 且 detailed=DATA_TRANSFER_NOT_UPDATE(12) 视为系统撤销；
   * - SYSTEM_CANCEL_USER_UNAUTHORIZED(14) 或权限拒绝：进入 permission-denied 停止自动申请；
   * - 其他系统原因：仅记录撤销，等待回前台。
   */
  async function handleCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): Promise<void> {
    if (!isOwnedTask() || continuousTaskId < 0 || info.id !== continuousTaskId) {
      return;
    }
    const ctx = lastContext;
    const reason = info.reason;
    const detailed = info.detailedReason;
    let userCancel = false;
    let unauthorized = false;
    if (typeof detailed === 'number') {
      if (detailed === 3) { userCancel = true; }
      else if (detailed === 14) { unauthorized = true; }
    } else {
      userCancel = reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
        reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION;
    }
    if (userCancel) {
      Logger.info(TAG, 'task canceled by user reason=' + reason + ' detailed=' + detailed);
      await reset(false);
      report('user-stopped', 'unknown', 0);
      recordDiagnostic(ctx, 'task_cancel', 'cancelled', 'user_removed', `${detailed ?? reason}`);
      return;
    }
    if (unauthorized) {
      Logger.warn(TAG, 'task canceled unauthorized reason=' + reason + ' detailed=' + detailed);
      await reset(false);
      report('permission-denied', 'unknown', 0);
      recordDiagnostic(ctx, 'task_cancel', 'failed', 'unauthorized', `${detailed}`);
      return;
    }
    Logger.warn(TAG, 'task canceled reason=' + reason + ' detailed=' + detailed);
    await reset(false);
    report('revoked', 'unknown', 0);
    recordDiagnostic(ctx, 'task_cancel', 'failed', 'system_revoked', `${detailed ?? reason}`);
  }

  /** 进程可运行时读取真实累计流量计数差值，更新实况窗。 */
  async function updateTick(generation: number): Promise<void> {
    if (!isActive(generation)) {
      return;
    }
    const sample = await CoreApi.getTraffic();
    if (!isActive(generation)) {
      return;
    }
    const now = Date.now();
    if (sample !== null) {
      if (lastSampleAt > 0 && lastTotalUp >= 0 && lastTotalDown >= 0 &&
        sample.up >= lastTotalUp && sample.down >= lastTotalDown) {
        const elapsedSec = Math.max(1, (now - lastSampleAt) / 1000);
        lastUpBps = Math.round((sample.up - lastTotalUp) / elapsedSec);
        lastDownBps = Math.round((sample.down - lastTotalDown) / elapsedSec);
      } else {
        lastUpBps = 0;
        lastDownBps = 0;
      }
      lastTotalUp = sample.up;
      lastTotalDown = sample.down;
      lastSampleAt = now;
    } else {
      lastUpBps = 0;
      lastDownBps = 0;
    }
    await enqueue(async (): Promise<void> => {
      if (isActive(generation)) { await publishNow(generation); }
    });
    Logger.info(TAG, 'live view updated rate=' + Math.round(lastDownBps + lastUpBps));
  }

  /** 按当前状态通过 notificationManager.publish 更新同一后台常驻通知；只显示连接时长与真实流量。 */
  async function publishNow(generation: number): Promise<void> {
    if (taskKeeping || !isActive(generation) || notificationId < 0) {
      return;
    }
    const status = VpnController.status;
    let capsuleTitle: string = UiText.get($r('app.string.live_connected_title'));
    let mainTitle: string = UiText.get($r('app.string.live_main_title'));
    let text: string = UiText.get($r('app.string.live_idle'));
    const fileName: string = formatUptime();
    if (status === VpnStatus.Connecting) {
      capsuleTitle = UiText.get($r('app.string.live_connecting_title'));
      mainTitle = UiText.get($r('app.string.live_connecting'));
      text = UiText.get($r('app.string.live_tunnel_start'));
    } else if (status === VpnStatus.Disconnecting) {
      capsuleTitle = UiText.get($r('app.string.live_disconnecting_title'));
      mainTitle = UiText.get($r('app.string.live_disconnecting'));
      text = UiText.get($r('app.string.live_tunnel_stop'));
    } else if (lastDownBps > 0 || lastUpBps > 0) {
      text = UiText.get($r('app.string.live_traffic'), formatRate(lastDownBps), formatRate(lastUpBps), formatUptime());
    } else {
      text = UiText.get($r('app.string.live_idle'));
    }
    const capsule: notificationManager.NotificationCapsule = {
      title: capsuleTitle,
      backgroundColor: CAPSULE_BG
    };
    const time: notificationManager.NotificationTime = {
      initialTime: connectedAt,
      isCountDown: false
    };
    const lv: notificationManager.NotificationSystemLiveViewContent = {
      typeCode: LIVE_VIEW_TYPE_CODE,
      title: mainTitle,
      text: text,
      capsule: capsule,
      time: time
    };
    const content: notificationManager.NotificationContent = {
      notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
      systemLiveView: lv
    };
    const templateData: TemplateDataExt = {
      title: mainTitle,
      fileName: fileName,
      progressValue: 0
    };
    const template: notificationManager.NotificationTemplate = {
      name: 'downloadTemplate',
      data: templateData
    };
    const request: notificationManager.NotificationRequest = {
      id: notificationId,
      content: content,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      template: template,
      isOngoing: true,
      isAlertOnce: true
    };
    try {
      await notificationManager.publish(request);
      if (isActive(generation)) { report(taskState, 'ready', suspendReason); }
    } catch (e) {
      if (isActive(generation)) { report(taskState, 'failed', suspendReason); }
      Logger.warn(TAG, 'publish failed: ' + errMsg(e));
    }
  }

  /** 运行时长 HH:MM:SS（正计时） */
  function formatUptime(): string {
    const sec = Math.max(0, Math.floor((Date.now() - connectedAt) / 1000));
    const h = Math.floor(sec / 3600);
    const m = Math.floor((sec % 3600) / 60);
    const s = sec % 60;
    const hh = h.toString().padStart(2, '0');
    const mm = m.toString().padStart(2, '0');
    const ss = s.toString().padStart(2, '0');
    return hh + ':' + mm + ':' + ss;
  }

  function errMsg(e: Object): string {
    const err = e as Error;
    if (err !== null && typeof err.message === 'string' && err.message.length > 0) {
      return err.message;
    }
    return JSON.stringify(e);
  }
}
