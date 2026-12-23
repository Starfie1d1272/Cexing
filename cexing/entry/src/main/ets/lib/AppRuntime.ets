// 应用进程拥有后台任务、订阅调度与异常断开退避自愈；页面销毁不释放 VPN 运行资源。
import { common } from '@kit.AbilityKit';
import { connection } from '@kit.NetworkKit';
import { VpnController, VpnStatus } from './VpnController';
import { LiveViewKeeper, BackgroundState } from './LiveViewKeeper';
import { AutoUpdater } from './AutoUpdater';
import { Settings } from './Settings';
import { Logger } from './Logger';
import { DiagnosticsService, DiagnosticPhase } from './DiagnosticsService';
import { TrafficLedger } from './TrafficLedger';
import { VpnPhase } from './VpnPhases';
import { ProfileStore } from './ProfileStore';

// Wave 1B 异常断开退避序列：2s → 15s → 1m → 5m（30 分钟内最多 4 次）
export const RECOVERY_BACKOFF_MS: number[] = [2000, 15000, 60000, 300000];
export const RECOVERY_WINDOW_MS = 30 * 60 * 1000;
export const RECOVERY_MAX_ATTEMPTS = 4;

export namespace AppRuntime {
  let context: common.UIAbilityContext | null = null;
  let registered: boolean = false;
  let restoreTimer: number = -1;
  let servicesStarted: boolean = false;
  let restoreGeneration: number = 0;
  let recoveryGeneration: number = -1;
  let healthTimer: number = -1;
  let isForeground: boolean = false;
  let checking: boolean = false;
  let contextDestroyed: boolean = false;

  function startHealthTimer(): void {
    if (healthTimer >= 0 || !isForeground || !servicesStarted) { return; }
    healthTimer = setInterval(() => { checkSession(); }, 15000);
  }

  function stopHealthTimer(): void {
    if (healthTimer >= 0) {
      clearInterval(healthTimer);
      healthTimer = -1;
    }
  }
  let diagnosticsObserverOff: (() => void) | null = null;
  let diagnosticsPhaseOff: (() => void) | null = null;
  let lastStatus: VpnStatus = VpnController.status;
  let waitingForNetwork: boolean = false;
  let automaticStart: boolean = false;
  let networkObserver: connection.NetConnection | null = null;
  const recoveryTimestamps: number[] = [];

  function pruneRecoveryWindow(now: number): void {
    while (recoveryTimestamps.length > 0 && now - recoveryTimestamps[0] > RECOVERY_WINDOW_MS) {
      recoveryTimestamps.shift();
    }
  }

  function clearNetworkWait(): void {
    waitingForNetwork = false;
    const obs = networkObserver;
    networkObserver = null;
    if (obs !== null) {
      try { obs.unregister(() => {}); } catch (_) {}
    }
  }

  function isNetworkAvailable(): boolean {
    try {
      if (typeof connection?.hasDefaultNetSync === 'function') {
        return connection.hasDefaultNetSync();
      }
    } catch (_) {}
    return true;
  }

  function watchNetworkForRecovery(generation: number): void {
    if (waitingForNetwork) { return; }
    waitingForNetwork = true;
    try {
      const conn = connection.createNetConnection();
      networkObserver = conn;
      conn.register(() => {});
      conn.on('netAvailable', () => {
        if (generation !== restoreGeneration || context === null) {
          clearNetworkWait();
          return;
        }
        clearNetworkWait();
        scheduleRecovery(context, generation);
      });
    } catch (_) {
      waitingForNetwork = false;
      networkObserver = null;
    }
  }

  function canAutoRecover(ctx: common.UIAbilityContext): boolean {
    const settings = Settings.load(ctx);
    if (!settings.autoRestore || !settings.vpnWasConnected) { return false; }
    if (ProfileStore.getActiveFile(ctx).length === 0) { return false; }
    if (!VpnController.wantsConnected()) { return false; }
    const reason = VpnController.lastDisconnectReason;
    if (reason === 'user' || reason === 'revoked' || reason === 'other_vpn') { return false; }
    return VpnController.status === VpnStatus.Disconnected;
  }

  function scheduleRecovery(ctx: common.UIAbilityContext, generation: number): void {
    if (restoreTimer >= 0 || generation !== restoreGeneration) { return; }
    if (!canAutoRecover(ctx)) { return; }
    if (!isNetworkAvailable()) {
      watchNetworkForRecovery(generation);
      return;
    }
    const now = Date.now();
    pruneRecoveryWindow(now);
    if (recoveryTimestamps.length >= RECOVERY_MAX_ATTEMPTS) {
      Logger.warn('runtime', 'auto-recovery rate limit reached (4 per 30m)');
      return;
    }
    const delay = RECOVERY_BACKOFF_MS[recoveryTimestamps.length];
    restoreTimer = setTimeout(() => {
      restoreTimer = -1;
      if (generation !== restoreGeneration || context === null) { return; }
      const currentCtx = context;
      if (!canAutoRecover(currentCtx)) { return; }
      if (!isNetworkAvailable()) {
        watchNetworkForRecovery(generation);
        return;
      }
      recoveryTimestamps.push(Date.now());
      Logger.info('runtime', `auto-recovery attempt #${recoveryTimestamps.length}`);
      automaticStart = true;
      VpnController.start(currentCtx);
    }, delay);
  }

  export function initialize(ctx: common.UIAbilityContext, onReady?: () => void): void {
    cancelRestore();
    VpnController.bindManagedRouting();
    const generation = restoreGeneration;
    recoveryGeneration = generation;
    releaseDiagnostics();
    context = ctx;
    contextDestroyed = false;
    isForeground = false;
    LiveViewKeeper.setForeground(false);
    stopHealthTimer();
    try { DiagnosticsService.initialize(ctx).catch(() => {}); } catch (_) {}
    try { diagnosticsObserverOff = DiagnosticsService.observe(ctx); } catch (_) {}
    diagnosticsPhaseOff = VpnController.onPhase((event: VpnPhase) => {
      const current = context;
      if (current !== null) {
        try {
          const request: DiagnosticPhase = {
            operation: event.operation,
            stage: event.stage,
            outcome: event.outcome,
            object: event.object,
            reason: event.reason,
            code: event.code,
            durationMs: event.durationMs
          };
          DiagnosticsService.record(current, request).catch(() => {});
        } catch (_) {}
      }
    });
    LiveViewKeeper.rebindContext(ctx);
    AutoUpdater.rebindContext(ctx);
    if (!registered) {
      registered = true;
      VpnController.onChanged(sync);
    }
    VpnController.recover(() => {
      if (generation !== restoreGeneration) {
        return;
      }
      recoveryGeneration = -1;
      sync(VpnController.status);
      if (onReady !== undefined) { onReady(); }
      if (generation !== restoreGeneration) { return; }
      if (canAutoRecover(ctx)) {
        scheduleRecovery(ctx, generation);
      }
    }, ctx);
  }

  function releaseDiagnostics(): void {
    try { diagnosticsObserverOff?.(); } catch (_) {}
    try { diagnosticsPhaseOff?.(); } catch (_) {}
    diagnosticsObserverOff = null;
    diagnosticsPhaseOff = null;
  }

  function sync(status: VpnStatus): void {
    const prev = lastStatus;
    if (status !== prev) {
      lastStatus = status;
      if (status === VpnStatus.Connected) {
        // 恢复成功后清零退避等待状态
        automaticStart = false;
        clearNetworkWait();
        if (recoveryGeneration !== restoreGeneration) {
          cancelRestore();
        }
      } else if (status === VpnStatus.Disconnecting || status === VpnStatus.Connecting) {
        if (status === VpnStatus.Disconnecting) {
          automaticStart = false;
          cancelRestore();
        }
      } else if (status === VpnStatus.Disconnected && prev === VpnStatus.Connected) {
        automaticStart = false;
        const ctx = context;
        if (ctx !== null && canAutoRecover(ctx)) {
          scheduleRecovery(ctx, restoreGeneration);
        }
      } else if (status === VpnStatus.Disconnected && prev === VpnStatus.Connecting) {
        // 自动启动超时且连接意愿仍有效：从 Connecting -> Disconnected 继续下一退避档位。
        const wasAutomatic = automaticStart;
        automaticStart = false;
        const ctx = context;
        if (wasAutomatic && ctx !== null && canAutoRecover(ctx)) {
          scheduleRecovery(ctx, restoreGeneration);
        }
      }
    }
    const ctx = context;
    if (ctx === null) {
      return;
    }
    if (status === VpnStatus.Connected && !servicesStarted) {
      servicesStarted = true;
      startHealthTimer();
      const session = VpnController.trafficSession();
      TrafficLedger.sample(ctx, session,
        (): boolean => VpnController.status === VpnStatus.Connected && VpnController.trafficSession() === session).catch(() => {});
      if (isForeground) { LiveViewKeeper.ensure(ctx); }
      AutoUpdater.start(ctx);
      AutoUpdater.checkAndRun(ctx).catch(() => Logger.warn('runtime', 'subscription check failed'));
    } else if (status === VpnStatus.Disconnected && servicesStarted) {
      servicesStarted = false;
      stopHealthTimer();
      LiveViewKeeper.stop(ctx).catch(() => Logger.warn('runtime', 'background task stop failed'));
      AutoUpdater.stop();
    }
    if (contextDestroyed && status === VpnStatus.Disconnected) {
      releaseDiagnostics();
    }
  }

  async function checkSession(): Promise<void> {
    const ctx = context;
    if (ctx === null || checking || VpnController.status !== VpnStatus.Connected) { return; }
    checking = true;
    try {
      await VpnController.verify(ctx);
      if (context === ctx && VpnController.status === VpnStatus.Connected) {
        const session = VpnController.trafficSession();
        TrafficLedger.sample(ctx, session,
          (): boolean => VpnController.status === VpnStatus.Connected &&
            VpnController.trafficSession() === session).catch(() => {});
      }
    } finally { checking = false; }
  }

  // UI reads background observations without changing VPN status or task ownership.
  export function backgroundState(): BackgroundState { return LiveViewKeeper.state(); }

  export function onBackgroundChanged(listener: (state: BackgroundState) => void): () => void {
    return LiveViewKeeper.onChanged(listener);
  }

  export function retryBackground(): Promise<boolean> {
    const ctx = context;
    if (ctx === null || VpnController.status !== VpnStatus.Connected || !Settings.load(ctx).keepAlive) {
      return Promise.resolve(false);
    }
    return LiveViewKeeper.retry(ctx);
  }

  export function background(): void {
    isForeground = false;
    LiveViewKeeper.setForeground(false);
    stopHealthTimer();
  }

  export function foreground(): void {
    isForeground = true;
    LiveViewKeeper.setForeground(true);
    const ctx = context;
    if (ctx === null) { return; }
    LiveViewKeeper.ensure(ctx);
    if (VpnController.status === VpnStatus.Connected) {
      startHealthTimer();
      checkSession();
    } else if (VpnController.status === VpnStatus.Disconnected && canAutoRecover(ctx)) {
      // 冻结期间错过定时回调时，回前台立即核实并恢复
      if (restoreTimer >= 0) {
        clearTimeout(restoreTimer);
        restoreTimer = -1;
      }
      const generation = restoreGeneration;
      VpnController.recover((alive: boolean) => {
        if (generation !== restoreGeneration || alive) { return; }
        scheduleRecovery(ctx, generation);
      }, ctx);
    }
  }

  export function abilityDestroyed(ctx: common.UIAbilityContext): void {
    // 旧 Ability 的迟到销毁不能撤销新 Ability 已安排的恢复。
    if (context === ctx) {
      contextDestroyed = true;
      background();
      cancelRestore();
      if (VpnController.status === VpnStatus.Disconnected) {
        releaseDiagnostics();
      }
    }
  }

  export function cancelRestore(): void {
    restoreGeneration++;
    VpnController.cancelRecovery();
    clearNetworkWait();
    automaticStart = false;
    if (restoreTimer >= 0) {
      clearTimeout(restoreTimer);
      restoreTimer = -1;
    }
  }
}
