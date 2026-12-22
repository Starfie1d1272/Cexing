import { UiText } from './UiText';
/*
 * LiveViewKeeper.ets - dataTransfer 长时任务 + 系统后台常驻通知（后台保活）
 * 主包保持零受限 ACL：使用 MODE_DATA_TRANSFER + SUBMODE_LIVE_VIEW_NOTIFICATION，
 * 通过当前 SDK 支持的 notificationManager.publish 更新同一通知的数据传输进度，
 * 不调用 updateBackgroundRunning 续期。真实流量累计值每 5 分钟更新一次（熄屏同样执行）。
 */
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent, common } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { CoreApi, formatRate } from './CoreApi';
import { Settings } from './Settings';
import { VpnController, VpnStatus } from './VpnController';
import { Logger } from './Logger';
import { LiveViewStrategy } from './LiveViewStrategy';
import { DiagnosticsService, DiagnosticOutcome, DiagnosticPhase } from './DiagnosticsService';

const TAG = 'liveview';

/** 后台常驻通知刷新周期：5min（降低后台唤醒与 REST 开销；不保证系统授予持续运行） */
const UPDATE_INTERVAL_MS = 5 * 60 * 1000;
/** 系统取消后的自愈重申请延迟 */
const REAPPLY_DELAY_MS = 30 * 1000;
/** 每小时最多自愈重申请次数，超出等前台 ensure */
const MAX_REAPPLY_PER_HOUR = 3;
/** 节点/模式名显示截断长度 */
const MAX_NAME_LEN = 18;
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

// Backend guarantees are observations of the owned system task, never VPN health.
export type BackgroundTaskState = 'unknown' | 'disabled' | 'requesting' | 'active' | 'failed' | 'revoked' | 'user-stopped';
export type BackgroundNotificationState = 'unknown' | 'ready' | 'failed';
export interface BackgroundState {
  task: BackgroundTaskState;
  notification: BackgroundNotificationState;
  suspended: boolean;
  suspendReason: number;
}

export namespace LiveViewKeeper {
  let taskState: BackgroundTaskState = 'unknown';
  let notificationState: BackgroundNotificationState = 'unknown';
  let suspended: boolean = false;
  let suspendReason: number = 0;
  const observers: ((state: BackgroundState) => void)[] = [];

  export function state(): BackgroundState {
    return { task: taskState, notification: notificationState, suspended: suspended, suspendReason: suspendReason };
  }

  export function onChanged(listener: (state: BackgroundState) => void): () => void {
    observers.push(listener);
    return (): void => {
      const index = observers.indexOf(listener);
      if (index >= 0) { observers.splice(index, 1); }
    };
  }

  function report(task: BackgroundTaskState, notification: BackgroundNotificationState = 'unknown',
    isSuspended: boolean = false, reason: number = 0): void {
    if (taskState === task && notificationState === notification && suspended === isSuspended &&
      suspendReason === reason) { return; }
    taskState = task; notificationState = notification; suspended = isSuspended; suspendReason = reason;
    for (const listener of observers.slice()) {
      try { listener(state()); } catch (_) { Logger.warn(TAG, 'background observer failed'); }
    }
  }

  export function needsAttention(value: BackgroundState): boolean {
    return value.task === 'failed' || value.task === 'revoked' || value.suspended ||
      (value.task === 'active' && value.notification === 'failed');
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

  let running: boolean = false;
  /** 用户主动移除/取消后台常驻通知：尊重用户意愿，不再自动重建，等待显式重试。 */
  let userStopped: boolean = false;
  /** 系统明确未授权/禁止后停止自动申请，直到用户显式重试。 */
  let autoApplyAllowed: boolean = true;
  let notificationId: number = -1;
  let continuousTaskId: number = -1;
  /** VPN 连接时刻（后台常驻通知正计时起点；自愈重申请不清零） */
  let connectedAt: number = 0;
  let timerId: number = -1;
  let lastContext: common.UIAbilityContext | null = null;
  let eventsRegistered: boolean = false;
  // 所有任务启动、停止和取消清理串行化，旧会话停止不能撤销新会话。
  let lifecycleQueue: Promise<void> = Promise.resolve();
  let lifecycleGeneration: number = 0;
  // 异步流量回调只允许写入发起它们的任务。
  let workGeneration: number = 0;
  let reapplyTimer: number = -1;
  let notificationQueue: Promise<void> = Promise.resolve();

  function isCurrent(generation: number): boolean {
    return running && generation === workGeneration;
  }

  function cancelReapply(): void {
    if (reapplyTimer >= 0) {
      clearTimeout(reapplyTimer);
      reapplyTimer = -1;
    }
  }

  export function rebindContext(context: common.UIAbilityContext): void {
    lastContext = context;
  }

  function enqueue(action: () => Promise<void>): Promise<void> {
    const result = lifecycleQueue.then(action);
    lifecycleQueue = result.catch(() => {});
    return result;
  }
  let lastUpBps: number = 0;
  let lastDownBps: number = 0;
  let lastTotalUp: number = -1;
  let lastTotalDown: number = -1;
  let lastSampleAt: number = 0;
  /** 显示策略/模式名缓存 */
  let displayGroup: string = '';
  let metadataGeneration: number = 0;
  let modeName: string = '';
  /** 自愈重申请时间戳（1 小时窗口内最多 3 次） */
  const reapplyLog: number[] = [];

  function errorCode(e: Object): number {
    const code = (e as Record<string, Object>)?.['code'];
    return typeof code === 'number' && Number.isInteger(code) ? code : 0;
  }

  function isPermissionDenied(code: number): boolean {
    return code === 201 || code === 401 || code === 9800005;
  }

  async function requestBackgroundTask(ctx: common.UIAbilityContext,
    agent: WantAgent): Promise<backgroundTaskManager.ContinuousTaskNotification> {
    const request = new backgroundTaskManager.ContinuousTaskRequest();
    request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_DATA_TRANSFER];
    request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_LIVE_VIEW_NOTIFICATION];
    request.wantAgent = agent;
    return await backgroundTaskManager.startBackgroundRunning(ctx, request);
  }

  /** 申请 dataTransfer 长时任务 + 发布后台常驻通知 + 启动 5min 定时器 + 注册事件监听。幂等。 */
  export function start(context: common.UIAbilityContext): Promise<boolean> {
    rebindContext(context);
    lifecycleGeneration++;
    cancelReapply();
    const intent = lifecycleGeneration;
    const result = lifecycleQueue.then(() => {
      const ctx = lastContext;
      return ctx === null || intent !== lifecycleGeneration ? Promise.resolve(false) : startTask(ctx, intent);
    });
    lifecycleQueue = result.then(() => {}, () => {});
    return result;
  }

  /** Explicit retry clears a user dismissal or prior authorization denial and retries the task. */
  export async function retry(context: common.UIAbilityContext): Promise<boolean> {
    rebindContext(context);
    if (VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    if (running && !suspended) {
      await publishLiveView(workGeneration);
      return notificationState === 'ready';
    }
    userStopped = false;
    autoApplyAllowed = true;
    if (running) { await stop(context); }
    rebindContext(context);
    if (VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    const acquired = await start(context);
    return acquired && taskState === 'active' && notificationState === 'ready' && !suspended;
  }

  async function startTask(context: common.UIAbilityContext, intent: number): Promise<boolean> {
    if (!Settings.load(context).keepAlive) {
      report('disabled');
      return false;
    }
    if (running) {
      return true;
    }
    userStopped = false;
    autoApplyAllowed = true;
    report('requesting', notificationState, false, 0);
    const generation = ++workGeneration;
    try {
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (generation !== workGeneration) {
        return false;
      }
      const ctx = lastContext !== null ? lastContext : context;
      const res = await requestBackgroundTask(ctx, agent);
      notificationId = res.notificationId;
      continuousTaskId = res.continuousTaskId !== undefined ? res.continuousTaskId : -1;
      if (generation !== workGeneration) {
        return false; // 已取得任务身份，排队的 stop 负责释放。
      }
      if (!Settings.load(ctx).keepAlive || VpnController.status !== VpnStatus.Connected ||
        (await CoreApi.getSessionState()).status !== 'active') {
        await reset(true);
        if (intent === lifecycleGeneration) { report(!Settings.load(ctx).keepAlive ? 'disabled' : 'unknown'); }
        return false;
      }
      if (connectedAt === 0) {
        connectedAt = Date.now();
      }
      running = true;
      registerEvents();
      report('active', 'unknown', false, 0);
      Logger.info(TAG, 'task started notificationId=' + notificationId + ' continuousTaskId=' + continuousTaskId);
      recordDiagnostic(ctx, 'task_start', 'success');
      await refreshMeta(generation);
      await publishLiveView(generation);
      if (!isCurrent(generation)) {
        return false;
      }
      timerId = setInterval(() => {
        updateTick(generation).catch((e: Object) => {
          Logger.warn(TAG, 'update tick error: ' + errMsg(e));
        });
      }, UPDATE_INTERVAL_MS);
      return true;
    } catch (e) {
      const code = errorCode(e);
      if (isPermissionDenied(code)) { autoApplyAllowed = false; }
      Logger.error(TAG, 'start failed code=' + code);
      await reset(true);
      if (intent === lifecycleGeneration) { report('failed'); }
      recordDiagnostic(context, 'task_start', 'failed', autoApplyAllowed ? 'retryable' : 'unauthorized',
        code === 0 ? 'START_FAILED' : `${code}`);
      return false;
    }
  }

  /** 前台兜底：VPN Connected && keepAlive && 允许自动申请；挂起任务不再被 running 短路。 */
  export function ensure(context: common.UIAbilityContext): void {
    if (VpnController.status !== VpnStatus.Connected) {
      return;
    }
    if (userStopped || !autoApplyAllowed) {
      return;
    }
    if (!Settings.load(context).keepAlive) {
      return;
    }
    if (running && !suspended) {
      return;
    }
    const action = running && suspended ? retry(context) : start(context);
    action.then((ok: boolean) => {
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
    cancelReapply();
    const intent = lifecycleGeneration;
    return enqueue(async () => {
      await reset(true);
      if (intent === lifecycleGeneration) { report(Settings.load(context).keepAlive ? 'unknown' : 'disabled'); }
    });
  }

  /** 复位全部状态与资源。stopTask=true 时额外执行 stopBackgroundRunning。 */
  async function reset(stopTask: boolean): Promise<void> {
    running = false;
    workGeneration++;
    cancelReapply();
    if (timerId >= 0) {
      clearInterval(timerId);
      timerId = -1;
    }
    if (notificationId >= 0) {
      try {
        const id = notificationId;
        const cancel = notificationQueue.then(() => notificationManager.cancel(id));
        notificationQueue = cancel.catch(() => {});
        await cancel;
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
    running = false;
    if (stopTask) {
      userStopped = false;
    }
    notificationId = -1;
    continuousTaskId = -1;
    connectedAt = 0;
    suspended = false;
    suspendReason = 0;
    lastUpBps = 0;
    lastDownBps = 0;
    lastTotalUp = -1;
    lastTotalDown = -1;
    lastSampleAt = 0;
    displayGroup = '';
    metadataGeneration++;
    modeName = '';
  }

  function onCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): void {
    enqueue(() => handleCancel(info)).catch((e: Object) => {
      Logger.warn(TAG, 'cancel handler error: ' + errMsg(e));
    });
  }

  function onSuspend(info: backgroundTaskManager.ContinuousTaskSuspendInfo): void {
    if (!running || continuousTaskId < 0 || info.continuousTaskId !== continuousTaskId) { return; }
    if (info.suspendState === false) {
      report('active', notificationState, false, 0);
      return;
    }
    const reason = typeof info.suspendReason === 'number' ? info.suspendReason : 0;
    report('unknown', notificationState, true, reason);
    Logger.info(TAG, 'task suspended id=' + info.continuousTaskId + ' reason=' + reason);
    recordDiagnostic(lastContext, 'task_suspend', 'success', 'system_suspended', `${reason}`);
  }

  function onActive(info: backgroundTaskManager.ContinuousTaskActiveInfo): void {
    if (!running || continuousTaskId < 0 || info.id !== continuousTaskId) { return; }
    report('active', notificationState, false, 0);
    Logger.info(TAG, 'task active id=' + info.id);
    recordDiagnostic(lastContext, 'task_resume', 'success', 'system_resumed');
    updateTick(workGeneration).catch(() => {});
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
   * - reason=USER_CANCEL(1) 且 detailed=DATA_TRANSFER_NOT_UPDATE(12) 视为系统撤销并恢复；
   * - SYSTEM_CANCEL_USER_UNAUTHORIZED(14) 或权限拒绝：停止自动申请；
   * - 其他系统原因：30s 后重申请，每小时最多 3 次。
   */
  async function handleCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): Promise<void> {
    if (!running || continuousTaskId < 0 || info.id !== continuousTaskId) {
      return;
    }
    const generation = lifecycleGeneration;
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
      userStopped = true;
      report('user-stopped');
      await reset(false);
      recordDiagnostic(ctx, 'task_cancel', 'cancelled', 'user_removed', `${detailed ?? reason}`);
      return;
    }
    if (unauthorized) {
      autoApplyAllowed = false;
      Logger.warn(TAG, 'task canceled unauthorized reason=' + reason + ' detailed=' + detailed);
      report('revoked');
      await reset(false);
      recordDiagnostic(ctx, 'task_cancel', 'failed', 'unauthorized', `${detailed}`);
      return;
    }
    Logger.warn(TAG, 'task canceled reason=' + reason + ' detailed=' + detailed);
    report('revoked');
    await reset(false);
    recordDiagnostic(ctx, 'task_cancel', 'failed', 'system_revoked', `${detailed ?? reason}`);
    if (ctx === null || generation !== lifecycleGeneration || userStopped || !autoApplyAllowed) {
      return;
    }
    if (VpnController.status !== VpnStatus.Connected) { return; }
    if ((await CoreApi.getSessionState()).status !== 'active') {
      Logger.warn(TAG, 'cancel: core session inactive, wait foreground ensure');
      return;
    }
    if (generation !== lifecycleGeneration || userStopped || !autoApplyAllowed) { return; }
    if (!Settings.load(ctx).keepAlive) { return; }
    const now = Date.now();
    while (reapplyLog.length > 0 && now - reapplyLog[0] > 60 * 60 * 1000) {
      reapplyLog.shift();
    }
    if (reapplyLog.length >= MAX_REAPPLY_PER_HOUR) {
      Logger.warn(TAG, 'cancel: reapply rate limit reached, wait foreground ensure');
      recordDiagnostic(ctx, 'task_reapply', 'skipped', 'rate_limited');
      return;
    }
    reapplyLog.push(now);
    reapplyTimer = setTimeout(() => {
      reapplyTimer = -1;
      const currentCtx = lastContext;
      if (generation !== lifecycleGeneration || userStopped || !autoApplyAllowed || currentCtx === null) {
        return;
      }
      if (VpnController.status !== VpnStatus.Connected || !Settings.load(currentCtx).keepAlive) {
        Logger.info(TAG, 'reapply skipped: vpn not connected');
        return;
      }
      start(currentCtx).then((ok: boolean) => {
        Logger.info(TAG, 'reapply ' + (ok ? 'ok' : 'failed'));
        recordDiagnostic(currentCtx, 'task_reapply', ok ? 'success' : 'failed');
      }).catch((e: Object) => {
        Logger.warn(TAG, 'reapply error: ' + errMsg(e));
      });
    }, REAPPLY_DELAY_MS);
    Logger.info(TAG, 'cancel: reapply scheduled in 30s');
    recordDiagnostic(ctx, 'task_reapply', 'started', 'scheduled');
  }

  /** 5min 周期：熄屏同样读取真实累计流量计数差值，更新后台常驻通知。 */
  async function updateTick(generation: number): Promise<void> {
    if (!isCurrent(generation)) {
      return;
    }
    const sample = await CoreApi.getTraffic();
    if (!isCurrent(generation)) {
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
    await publishLiveView(generation);
    Logger.info(TAG, 'live view updated rate=' + Math.round(lastDownBps + lastUpBps));
  }

  /** Explicit display changes refresh metadata without active delay probing. */
  export async function refreshDisplayGroup(): Promise<void> {
    if (!running) { return; }
    const generation = workGeneration;
    await refreshMeta(generation);
    await publishLiveView(generation);
  }

  /** Read-only Controller snapshots. */
  async function refreshMeta(generation: number): Promise<void> {
    const metadata = ++metadataGeneration;
    const proxiesRequest = CoreApi.getProxies();
    const configsRequest = CoreApi.getConfigs();
    const proxies = await proxiesRequest;
    const cfg = await configsRequest;
    if (!isCurrent(generation) || metadata !== metadataGeneration) { return; }
    const next = proxies !== null ? LiveViewStrategy.choose(proxies) : '';
    displayGroup = next;
    modeName = cfg !== null ? LiveViewStrategy.mode(cfg.mode) : '';
  }

  /** 按当前状态通过 notificationManager.publish 更新同一后台常驻通知。 */
  async function publishLiveView(generation: number): Promise<void> {
    if (!isCurrent(generation) || notificationId < 0) {
      return;
    }
    const status = VpnController.status;
    let capsuleTitle: string = UiText.get($r('app.string.live_connected_title'));
    let mainTitle: string = UiText.get($r('app.string.live_main_title'));
    let text: string = UiText.get($r('app.string.live_idle'));
    let fileName: string = UiText.get($r('app.string.live_rule_mode'));
    const modePart = modeName;
    if (status === VpnStatus.Connecting) {
      capsuleTitle = UiText.get($r('app.string.live_connecting_title'));
      mainTitle = UiText.get($r('app.string.live_connecting'));
      text = UiText.get($r('app.string.live_tunnel_start'));
      fileName = modePart;
    } else if (status === VpnStatus.Disconnecting) {
      capsuleTitle = UiText.get($r('app.string.live_disconnecting_title'));
      mainTitle = UiText.get($r('app.string.live_disconnecting'));
      text = UiText.get($r('app.string.live_tunnel_stop'));
      fileName = modePart;
    } else {
      const strategy = displayGroup.length > 0 ? UiText.get($r('app.string.live_strategy'), truncateName(displayGroup)) : '';
      fileName = modePart + (modePart.length > 0 && strategy.length > 0 ? ' · ' : '') + strategy;
      if (lastDownBps > 0 || lastUpBps > 0) {
        text = UiText.get($r('app.string.live_traffic'), formatRate(lastDownBps), formatRate(lastUpBps), formatUptime());
      } else {
        text = UiText.get($r('app.string.live_idle'));
      }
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
      progressValue: progressValue()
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
      const publish = notificationQueue.then(async () => {
        if (isCurrent(generation)) {
          await notificationManager.publish(request);
        }
      });
      notificationQueue = publish.catch(() => {});
      await publish;
      if (isCurrent(generation)) { report(taskState, 'ready', suspended, suspendReason); }
    } catch (e) {
      if (isCurrent(generation)) { report(taskState, 'failed', suspended, suspendReason); }
      Logger.warn(TAG, 'publish failed: ' + errMsg(e));
    }
  }

  /** 后台常驻通知模板要求 progressValue 字段；主包不制造虚构进度，固定为 0。 */
  function progressValue(): number {
    return 0;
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

  /** 节点/模式名超 18 字符截断加省略号 */
  function truncateName(name: string): string {
    if (name.length <= MAX_NAME_LEN) {
      return name;
    }
    return name.substring(0, MAX_NAME_LEN - 1) + '…';
  }

  function errMsg(e: Object): string {
    const err = e as Error;
    if (err !== null && typeof err.message === 'string' && err.message.length > 0) {
      return err.message;
    }
    return JSON.stringify(e);
  }
}
