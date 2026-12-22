import { UiText } from './UiText';
/*
 * LiveViewKeeper.ets - dataTransfer 长时任务 + 系统实况窗常驻通知（后台保活）
 * 主包保持零受限 ACL：使用 MODE_DATA_TRANSFER + SUBMODE_LIVE_VIEW_NOTIFICATION
 * 并基于真实流量计数（/connections 增量）更新实况窗。
 * 已移除保活专用主动测速（delayTest）、虚构进度与高频后台轮询。
 * 可选的授权本地自签构建可通过 BuildFlags 开启 taskKeeping，
 * 复用同一套运行逻辑；未授权或设备不支持时自动回落至 dataTransfer 普通路径。
 */
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wantAgent, WantAgent, common } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { power } from '@kit.BasicServicesKit';
import { CoreApi, formatRate } from './CoreApi';
import { Settings } from './Settings';
import { VpnController, VpnStatus } from './VpnController';
import { Logger } from './Logger';
import { LiveViewStrategy } from './LiveViewStrategy';

const TAG = 'liveview';

/** 主包默认关闭；授权本地自签构建变体可置为 true 以尝试 taskKeeping。 */
export const TASK_KEEPING_ENABLED: boolean = false;
/** 实况窗刷新周期：5min（降低后台唤醒与 REST 开销；不保证系统授予持续运行） */
const UPDATE_INTERVAL_MS = 5 * 60 * 1000;
/** 系统取消后的自愈重申请延迟 */
const REAPPLY_DELAY_MS = 30 * 1000;
/** 每小时最多自愈重申请次数，超出等前台 ensure */
const MAX_REAPPLY_PER_HOUR = 3;
/** 节点/模式名显示截断长度 */
const MAX_NAME_LEN = 18;
/** 胶囊品牌蓝（ARGB） */
const CAPSULE_BG = '#FF0A59F7';
/** 实况窗类型：上传下载 */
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
}

export namespace LiveViewKeeper {
  let taskState: BackgroundTaskState = 'unknown';
  let notificationState: BackgroundNotificationState = 'unknown';
  let suspended: boolean = false;
  const observers: ((state: BackgroundState) => void)[] = [];

  export function state(): BackgroundState {
    return { task: taskState, notification: notificationState, suspended: suspended };
  }

  export function onChanged(listener: (state: BackgroundState) => void): () => void {
    observers.push(listener);
    return (): void => {
      const index = observers.indexOf(listener);
      if (index >= 0) { observers.splice(index, 1); }
    };
  }

  function report(task: BackgroundTaskState, notification: BackgroundNotificationState = 'unknown', isSuspended: boolean = false): void {
    if (taskState === task && notificationState === notification && suspended === isSuspended) { return; }
    taskState = task; notificationState = notification; suspended = isSuspended;
    for (const listener of observers.slice()) {
      try { listener(state()); } catch (_) { Logger.warn(TAG, 'background observer failed'); }
    }
  }

  export function needsAttention(value: BackgroundState): boolean {
    return value.task === 'failed' || value.task === 'revoked' || value.suspended ||
      (value.task === 'active' && value.notification === 'failed');
  }

  let running: boolean = false;
  /** start() 进行中门闩：防止 onCoreUp 与 ensure() 并发触发重复申请任务 */
  let starting: boolean = false;
  /** 用户主动取消（划掉实况窗/关闭任务）：不再自动重建，等用户重新连接 */
  let userStopped: boolean = false;
  let notificationId: number = -1;
  let continuousTaskId: number = -1;
  /** VPN 连接时刻（实况窗正计时起点；自愈重申请不清零） */
  let connectedAt: number = 0;
  let timerId: number = -1;
  let lastContext: common.UIAbilityContext | null = null;
  let eventsRegistered: boolean = false;
  // 所有任务启动、停止和取消清理串行化，旧会话停止不能撤销新会话。
  let lifecycleQueue: Promise<void> = Promise.resolve();
  let lifecycleGeneration: number = 0;
  // 异步流量/测速回调只允许写入发起它们的任务。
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

  async function requestBackgroundTask(ctx: common.UIAbilityContext,
    agent: WantAgent): Promise<backgroundTaskManager.ContinuousTaskNotification> {
    if (TASK_KEEPING_ENABLED) {
      try {
        const enhanced = new backgroundTaskManager.ContinuousTaskRequest();
        enhanced.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_TASK_KEEPING];
        enhanced.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_LIVE_VIEW_NOTIFICATION];
        enhanced.wantAgent = agent;
        return await backgroundTaskManager.startBackgroundRunning(ctx, enhanced);
      } catch (e) {
        Logger.warn(TAG, 'taskKeeping unavailable, falling back to dataTransfer: ' + errMsg(e));
      }
    }
    const request = new backgroundTaskManager.ContinuousTaskRequest();
    request.backgroundTaskModes = [backgroundTaskManager.BackgroundTaskMode.MODE_DATA_TRANSFER];
    request.backgroundTaskSubmodes = [backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_LIVE_VIEW_NOTIFICATION];
    request.wantAgent = agent;
    return await backgroundTaskManager.startBackgroundRunning(ctx, request);
  }

  /** 申请 dataTransfer 长时任务 + 发布实况窗 + 启动 60s/5min 定时器 + 注册事件监听。幂等。 */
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

  /** Explicit retry may restore a user-dismissed task; foreground ensure never does. */
  export async function retry(context: common.UIAbilityContext): Promise<boolean> {
    if (starting || VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    if (running && !suspended) {
      await publishLiveView(workGeneration);
      return notificationState === 'ready';
    }
    if (running) { await stop(context); }
    if (VpnController.status !== VpnStatus.Connected || !Settings.load(context).keepAlive) { return false; }
    userStopped = false;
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
    if (starting) {
      return true;
    }
    starting = true;
    userStopped = false;
    report('requesting');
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
      if (!Settings.load(ctx).keepAlive || VpnController.status !== VpnStatus.Connected) {
        await reset(true);
        if (intent === lifecycleGeneration) { report(!Settings.load(ctx).keepAlive ? 'disabled' : 'unknown'); }
        return false;
      }
      if (connectedAt === 0) {
        connectedAt = Date.now();
      }
      running = true;
      registerEvents();
      report('active');
      Logger.info(TAG, 'task started notificationId=' + notificationId + ' continuousTaskId=' + continuousTaskId);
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
      Logger.error(TAG, 'start failed: ' + errMsg(e));
      await reset(true);
      if (intent === lifecycleGeneration) { report('failed'); }
      return false;
    } finally {
      starting = false;
    }
  }

  /** 前台兜底：VPN Connected && keepAlive && 无任务 && !userStopped → start() */
  export function ensure(context: common.UIAbilityContext): void {
    if (VpnController.status !== VpnStatus.Connected) {
      return;
    }
    if (running || starting || userStopped) {
      return;
    }
    if (!Settings.load(context).keepAlive) {
      return;
    }
    start(context).then((ok: boolean) => {
      if (!ok) {
        Logger.warn(TAG, 'ensure: start returned false');
      }
    }).catch((e: Object) => {
      Logger.warn(TAG, 'ensure error: ' + errMsg(e));
    });
  }

  /** 停止定时器/监听，取消实况窗通知，stopBackgroundRunning（优先带 continuousTaskId）。幂等。 */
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

  export function isRunning(): boolean {
    return running;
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
    report('unknown', notificationState, true);
    Logger.info(TAG, 'task suspended id=' + info.continuousTaskId);
  }

  function onActive(info: backgroundTaskManager.ContinuousTaskActiveInfo): void {
    if (!running || continuousTaskId < 0 || info.id !== continuousTaskId) { return; }
    report('active', notificationState);
    Logger.info(TAG, 'task active id=' + info.id);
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
   * 系统取消事件分类自愈：
   * - 用户主动（reason=USER_CANCEL / USER_CANCEL_REMOVE_NOTIFICATION 或 detailedReason=3）：userStopped，仅日志；
   * - 其他系统原因且内核仍活（GET /version 通）：30s 后重申请，每小时最多 3 次，超出等前台 ensure。
   */
  async function handleCancel(info: backgroundTaskManager.ContinuousTaskCancelInfo): Promise<void> {
    if (!running || continuousTaskId < 0 || info.id !== continuousTaskId) {
      return;
    }
    const generation = lifecycleGeneration;
    const reason = info.reason;
    const detailed = info.detailedReason;
    // ContinuousTaskDetailedCancelReason 为 API 26+ 枚举：低版本系统上枚举对象可能不存在，
    // 需先判空再取值，避免 API 24/25 设备上取消事件处理整体抛错。
    const detailedEnum = backgroundTaskManager.ContinuousTaskDetailedCancelReason;
    const userCancel = reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
      reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION ||
      (detailedEnum !== undefined && detailed === detailedEnum.USER_CANCEL_REMOVE_NOTIFICATION);
    if (userCancel) {
      Logger.info(TAG, 'task canceled by user reason=' + reason + ' detailed=' + detailed);
      userStopped = true;
      report('user-stopped');
      await reset(false);
      return;
    }
    Logger.warn(TAG, 'task canceled reason=' + reason + ' detailed=' + detailed);
    report('revoked');
    await reset(false);
    if (lastContext === null) {
      return;
    }
    if (!(await CoreApi.isAlive())) {
      Logger.warn(TAG, 'cancel: core not alive, wait foreground ensure');
      return;
    }
    if (generation !== lifecycleGeneration) {
      return;
    }
    const now = Date.now();
    while (reapplyLog.length > 0 && now - reapplyLog[0] > 60 * 60 * 1000) {
      reapplyLog.shift();
    }
    if (reapplyLog.length >= MAX_REAPPLY_PER_HOUR) {
      Logger.warn(TAG, 'cancel: reapply rate limit reached, wait foreground ensure');
      return;
    }
    reapplyLog.push(now);
    reapplyTimer = setTimeout(() => {
      const ctx = lastContext;
      if (generation !== lifecycleGeneration || userStopped || ctx === null) {
        return;
      }
      reapplyTimer = -1;
      if (VpnController.status !== VpnStatus.Connected) {
        Logger.info(TAG, 'reapply skipped: vpn not connected');
        return;
      }
      start(ctx).then((ok: boolean) => {
        Logger.info(TAG, 'reapply ' + (ok ? 'ok' : 'failed'));
      }).catch((e: Object) => {
        Logger.warn(TAG, 'reapply error: ' + errMsg(e));
      });
    }, REAPPLY_DELAY_MS);
    Logger.info(TAG, 'cancel: reapply scheduled in 30s');
  }

  /** 屏幕是否处于亮屏活跃状态；熄屏时跳过周期性实况窗推送，避免反复唤醒锁屏。 */
  function isScreenActive(): boolean {
    try {
      return power.isActive();
    } catch (_) {
      return true;
    }
  }

  /** 5min 周期：仅读取真实累计流量计数差值，更新实况窗（节点/模式元数据由显式切换刷新） */
  async function updateTick(generation: number): Promise<void> {
    if (!isCurrent(generation)) {
      return;
    }
    if (!isScreenActive()) {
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
        // 熄屏超过 10 分钟后亮屏首帧仅重置采样基线，避免将长时间平均值当作当前瞬时速率。
        if (elapsedSec > 600) {
          lastUpBps = 0;
          lastDownBps = 0;
        } else {
          lastUpBps = Math.round((sample.up - lastTotalUp) / elapsedSec);
          lastDownBps = Math.round((sample.down - lastTotalDown) / elapsedSec);
        }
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

  /** Read-only Controller snapshots. An unavailable saved group remains unknown. */
  async function refreshMeta(generation: number): Promise<void> {
    const metadata = ++metadataGeneration;
    const proxiesRequest = CoreApi.getProxies();
    const configsRequest = CoreApi.getConfigs();
    const proxies = await proxiesRequest;
    const cfg = await configsRequest;
    if (!isCurrent(generation) || metadata !== metadataGeneration) { return; }
    const requested = lastContext !== null ? Settings.load(lastContext).mainGroup : '';
    const next = proxies !== null ? LiveViewStrategy.choose(proxies, requested) : '';
    displayGroup = next;
    modeName = cfg !== null ? LiveViewStrategy.mode(cfg.mode) : '';
  }

  /** 按当前状态发布/更新实况窗 */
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
      if (isCurrent(generation)) { report(taskState, 'ready', suspended); }
    } catch (e) {
      if (isCurrent(generation)) { report(taskState, 'failed', suspended); }
      Logger.warn(TAG, 'publish failed: ' + errMsg(e));
    }
  }

  /** 实况窗模板要求 progressValue 字段；主包不制造虚构进度，固定为 0。 */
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

