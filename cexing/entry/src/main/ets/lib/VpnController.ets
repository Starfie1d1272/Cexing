/*
 * VpnController.ets - 主进程 VPN 启停控制（Wave 1B 单队列模型）
 *
 * 收敛为：
 *   - 一份用户连接意愿（userWantsConnected，配合 Settings.vpnWasConnected 持久化）
 *   - 一个当前实例标识（currentInstanceId）
 *   - 一条串行操作队列（operationQueue）
 *
 * 启动路径：startVpnExtensionAbility(带 EXPLICIT_START/SESSION_ID/VPN_CONFIG/HOST_SETTINGS)
 *           -> 轻量 connectServiceExtensionAbility（仅进程优先级绑定与存活观察）
 *           -> 认证 /ohos/session active 作为唯一就绪依据（/version 仅查版本）。
 * 停止路径：撤销意愿 -> 解绑 -> stopVpnExtensionAbility；失败时认证核实并提供重试。
 * 移除 CoreStatusRemote 三操作码 IPC、RECOVER_ONLY、last_stop_result.json、
 * session-applied-settings.json 与 unknown 持久锁定态。
 */
import { vpnExtension, connection } from '@kit.NetworkKit';
import { common, Want } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { Logger } from './Logger';
import { CoreApi } from './CoreApi';
import { rpc } from '@kit.IPCKit';
import { Settings } from './Settings';
import { ConnectionFailure, ConnectionFailures } from './ConnectionFailure';
import { VpnPhase, VpnPhaseOutcome } from './VpnPhases';
import { ProfileStore, ProfileRoutingConfig, ProfileSnapshotRefs } from './ProfileStore';
import { ManagedRouting } from './ManagedRouting';

const TAG = 'vpnCtrl';
const VPN_ABILITY_NAME = 'CexingVpnAbility';
// 与 vpnability/CexingVpnAbility.ets 的 LAST_ERROR_FILE / CLEAN_STOP_FILE / 参数键一致
const LAST_ERROR_FILE = 'last_start_error.txt';
const CLEAN_STOP_FILE = 'clean_stop_session.txt';
const EXPLICIT_START_PARAM = 'EXPLICIT_START';
const SESSION_ID_PARAM = 'SESSION_ID';
const VPN_CONFIG_PARAM = 'VPN_CONFIG';
const HOST_SETTINGS_PARAM = 'HOST_SETTINGS';
const SNAPSHOT_CURRENT_PARAM = 'SNAPSHOT_CURRENT';
const SNAPSHOT_LKG_PARAM = 'SNAPSHOT_LKG';
const TUN_MTU = 1400;
const CORE_READY_TIMEOUT_MS = 120000;
const CORE_POLL_INTERVAL_MS = 500;
const BIND_TIMEOUT_MS = 5000;

export enum VpnStatus {
  Disconnected = 0,
  Connecting = 1,
  Connected = 2,
  Disconnecting = 3
}

export type DisconnectReason = 'none' | 'user' | 'revoked' | 'other_vpn' | 'abnormal';

type StatusListener = (s: VpnStatus) => void;

// API 22 accepts up to 64 entries; black mode reserves one for this bundle.
export const VPN_APPLICATION_LIMIT = 64;

export interface VpnApplicationPolicy {
  trustedApplications?: string[];
  blockedApplications?: string[];
}

export function validVpnBundleName(value: string): boolean {
  return value.length >= 3 && value.length <= 128 && /^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$/.test(value);
}

export function buildVpnApplicationPolicy(mode: string, list: string[], self: string): VpnApplicationPolicy {
  if (mode === 'all') { return { blockedApplications: [self] }; }
  if (mode !== 'white' && mode !== 'black') { throw new Error('请重新选择应用范围'); }
  const names: string[] = [];
  for (const value of list) {
    if (typeof value !== 'string' || !validVpnBundleName(value)) { throw new Error('请检查应用包名'); }
    if (value !== self && names.indexOf(value) < 0) { names.push(value); }
  }
  if (names.length + (mode === 'black' ? 1 : 0) > VPN_APPLICATION_LIMIT) {
    throw new Error('应用数量超过上限');
  }
  if (mode === 'white') {
    if (names.length === 0) { throw new Error('请先添加要连接的应用'); }
    return { trustedApplications: names };
  }
  return { blockedApplications: [self, ...names] };
}

// 默认全量走 TUN，所有流量统一进 TUN 由规则分流。
export function buildVpnRoutes(ipv6: boolean): connection.RouteInfo[] {
  const routes: connection.RouteInfo[] = [];
  routes.push({
    interface: 'vpn-tun',
    destination: { address: { address: '0.0.0.0', family: 1 }, prefixLength: 0 },
    gateway: { address: '', family: 1 },
    hasGateway: false,
    isDefaultRoute: true
  });
  if (ipv6) {
    routes.push({
      interface: 'vpn-tun',
      destination: { address: { address: '::', family: 2 }, prefixLength: 0 },
      gateway: { address: '', family: 2 },
      hasGateway: false,
      isDefaultRoute: true
    });
  }
  return routes;
}

/** 读取 :vpn 进程写入的最近一次启动失败原因（空串=无失败） */
function readLastStartError(context: common.UIAbilityContext): string {
  try {
    const p = `${context.filesDir}/${LAST_ERROR_FILE}`;
    if (fileIo.accessSync(p)) {
      return fileIo.readTextSync(p).trim();
    }
  } catch (_) {}
  return '';
}

function consumeCleanStop(context: common.UIAbilityContext): boolean {
  try {
    const p = `${context.filesDir}/${CLEAN_STOP_FILE}`;
    if (!fileIo.accessSync(p)) {
      return false;
    }
    const marker = fileIo.readTextSync(p).trim();
    if (marker.length === 0) {
      return false;
    }
    try {
      const f = fileIo.openSync(p, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, '');
      } finally {
        fileIo.closeSync(f);
      }
    } catch (_) {}
    return true;
  } catch (_) {}
  return false;
}

function classifyDisconnectReason(failure: ConnectionFailure | null): DisconnectReason {
  if (failure === null) { return 'abnormal'; }
  if (failure.code === 2203002) { return 'other_vpn'; }
  if (failure.phase === 'authorization') { return 'revoked'; }
  return 'abnormal';
}

export namespace VpnController {
  export let status: VpnStatus = VpnStatus.Disconnected;
  /** 最近一次内核启动失败原因（空串=正常）。UI 读取后调用 consumeLastStartError 清空。 */
  export let lastStartError: string = '';
  export let lastStartFailure: ConnectionFailure | null = null;
  export let lastDisconnectReason: DisconnectReason = 'none';

  // 单一连接意愿、单一当前实例标识、单一串行操作队列
  let userWantsConnected: boolean = false;
  let currentInstanceId: string = '';
  let instanceSequence: number = 0;
  let operationQueue: Promise<void> = Promise.resolve();
  let startPending: Promise<boolean> | null = null;
  let stopPending: Promise<boolean> | null = null;
  let recoveryAttempt: number = 0;

  let serviceId: number = -1;
  let serviceContext: common.UIAbilityContext | null = null;
  let serviceRemote: rpc.IRemoteObject | null = null;
  let bindingPending: Promise<rpc.IRemoteObject | null> | null = null;
  let coreSession: string = '';
  let verifyUnreachableCount: number = 0;
  let stopUnconfirmedState: boolean = false;

  // 仅保留进程内存中的会话已应用设置键，不再写 session-applied-settings.json
  let pendingSettings: string = '';
  let appliedSettings: string = '';

  export function bindManagedRouting(): void {
    ManagedRouting.bindVpnState((): number => status);
    ManagedRouting.bindReconnect((context: common.Context): void => {
      const ctx = context as common.UIAbilityContext;
      void (async (): Promise<void> => {
        await stop(ctx);
        if (status === VpnStatus.Disconnected) { start(ctx); }
      })();
    });
  }

  const listeners: StatusListener[] = [];
  const phaseListeners: ((phase: VpnPhase) => void)[] = [];

  export function wantsConnected(): boolean {
    return userWantsConnected;
  }

  export function revokeIntent(reason: DisconnectReason = 'user'): void {
    userWantsConnected = false;
    lastDisconnectReason = reason;
    cancelRecovery();
  }

  export function settingsNeedReconnect(context: common.UIAbilityContext): boolean {
    return status === VpnStatus.Connected && appliedSettings.length > 0 &&
      Settings.restartKey(Settings.load(context), context.applicationInfo.name) !== appliedSettings;
  }

  /** 当前已就绪内核的会话 token；流量账本以该生命周期为键。 */
  export function trafficSession(): string { return coreSession; }
  export function stopUnconfirmed(): boolean { return stopUnconfirmedState; }

  export function onPhase(listener: (phase: VpnPhase) => void): () => void {
    phaseListeners.push(listener);
    return (): void => {
      const index = phaseListeners.indexOf(listener);
      if (index >= 0) { phaseListeners.splice(index, 1); }
    };
  }

  function phase(stage: string, outcome: VpnPhaseOutcome, session: string,
    code: string = '', durationMs: number = 0, reason: string = ''): void {
    const event: VpnPhase = {
      operation: 'vpn',
      stage,
      outcome,
      object: session.length > 0 ? `vpn-session:${session}` : 'unidentified-vpn-session',
      code,
      reason,
      durationMs: Math.max(0, durationMs)
    };
    for (const listener of phaseListeners) {
      try { listener(event); } catch (_) {}
    }
  }

  export function onChanged(cb: StatusListener): void {
    if (listeners.indexOf(cb) < 0) {
      listeners.push(cb);
    }
  }

  export function offChanged(cb: StatusListener): void {
    const index = listeners.indexOf(cb);
    if (index >= 0) {
      listeners.splice(index, 1);
    }
  }

  export function consumeLastStartError(): string {
    const msg = lastStartError;
    lastStartError = '';
    return msg;
  }

  export function getLastStartFailure(): ConnectionFailure | null {
    return lastStartFailure;
  }

  function recordFailure(failure: ConnectionFailure): void {
    lastStartFailure = failure;
    lastStartError = ConnectionFailures.label(failure);
  }

  function notifyStatus(): void {
    for (const cb of listeners) { cb(status); }
  }

  function setStatus(s: VpnStatus): void {
    if (status === s) {
      return;
    }
    status = s;
    Logger.info(TAG, `status -> ${VpnStatus[s]}`);
    notifyStatus();
  }

  function enqueue<T>(task: () => Promise<T>): Promise<T> {
    const run = operationQueue.then(task, task);
    operationQueue = run.then((): void => {}, (): void => {});
    return run;
  }

  function clearBindingRefs(): void {
    serviceId = -1;
    serviceContext = null;
    serviceRemote = null;
    bindingPending = null;
  }

  function clearCoreSession(): void {
    coreSession = '';
    verifyUnreachableCount = 0;
  }

  function isCurrentInstance(instanceId: string): boolean {
    return instanceId.length > 0 && currentInstanceId === instanceId;
  }

  /**
   * 仅作进程优先级绑定与存活观察：不携带 EXPLICIT_START / VPN_CONFIG，
   * 即使扩展被绑定回调触发 onCreate 也不会拉起 TUN。
   */
  function bindObservationService(context: common.UIAbilityContext, instanceId: string): Promise<rpc.IRemoteObject | null> {
    if (serviceRemote !== null) { return Promise.resolve(serviceRemote); }
    if (bindingPending !== null) { return bindingPending; }
    serviceContext = context;
    phase('service_binding', 'started', instanceId);
    const pending = new Promise<rpc.IRemoteObject | null>((resolve) => {
      const timer = setTimeout(() => {
        if (bindingPending === pending) { bindingPending = null; }
        resolve(null);
      }, BIND_TIMEOUT_MS);
      try {
        const id = context.connectServiceExtensionAbility({
          bundleName: context.applicationInfo.name,
          abilityName: VPN_ABILITY_NAME
        }, {
          onConnect: (_element, remote: rpc.IRemoteObject) => {
            clearTimeout(timer);
            if (!isCurrentInstance(instanceId)) {
              resolve(null);
              return;
            }
            serviceRemote = remote;
            phase('service_binding', 'success', instanceId);
            resolve(remote);
          },
          onDisconnect: () => {
            clearTimeout(timer);
            if (!isCurrentInstance(instanceId)) {
              resolve(null);
              return;
            }
            clearBindingRefs();
            resolve(null);
            handleUnexpectedDisconnect(context, instanceId);
          },
          onFailed: (code: number) => {
            clearTimeout(timer);
            if (!isCurrentInstance(instanceId)) {
              resolve(null);
              return;
            }
            clearBindingRefs();
            phase('service_binding', 'failed', instanceId, `${code}`);
            resolve(null);
          }
        });
        serviceId = id;
        if (id < 0) {
          clearTimeout(timer);
          clearBindingRefs();
          resolve(null);
        }
      } catch (e) {
        clearTimeout(timer);
        clearBindingRefs();
        phase('service_binding', 'failed', instanceId, 'SERVICE_BIND_FAILED');
        resolve(null);
      }
    });
    bindingPending = pending;
    pending.then(() => {
      if (bindingPending === pending && serviceRemote === null && serviceId < 0) {
        bindingPending = null;
      }
    });
    return pending;
  }

  function handleUnexpectedDisconnect(context: common.UIAbilityContext, instanceId: string): void {
    if (!isCurrentInstance(instanceId)) { return; }
    if (status === VpnStatus.Disconnecting || status === VpnStatus.Disconnected) { return; }
    const saved = ConnectionFailures.decode(readLastStartError(context), instanceId);
    if (saved === null && consumeCleanStop(context)) {
      userWantsConnected = false;
      lastDisconnectReason = 'user';
      lastStartError = '';
      lastStartFailure = null;
      clearCoreSession();
      appliedSettings = '';
      stopUnconfirmedState = false;
      try {
        const s = Settings.load(context);
        s.vpnWasConnected = false;
        Settings.save(context, s, ['vpnWasConnected']).catch(() => {});
      } catch (_) {}
      setStatus(VpnStatus.Disconnected);
      return;
    }
    const failure = saved ?? ConnectionFailures.classify('service', 'disconnect');
    recordFailure(failure);
    const reason = classifyDisconnectReason(failure);
    if (reason === 'other_vpn' || reason === 'revoked') {
      userWantsConnected = false;
    }
    lastDisconnectReason = reason;
    clearCoreSession();
    appliedSettings = '';
    stopUnconfirmedState = false;
    setStatus(VpnStatus.Disconnected);
  }

  interface StartupSnapshot {
    file: string;
    currentId: string;
    lkgId: string;
    hostSettings: string;
  }

  async function commitStartupVerification(context: common.UIAbilityContext, startup: StartupSnapshot | null,
    sessionDigest: string): Promise<void> {
    if (startup === null || startup.file.length === 0) { return; }
    const candidates: string[] = [];
    if (startup.currentId.length > 0) { candidates.push(startup.currentId); }
    if (startup.lkgId.length > 0 && startup.lkgId !== startup.currentId) { candidates.push(startup.lkgId); }
    for (const snapshotId of candidates) {
      const content = ProfileStore.getSnapshotContent(context, snapshotId);
      if (content === null || content.length === 0) { continue; }
      const digest = await CoreApi.configurationIdentity(content, startup.hostSettings);
      if (digest === sessionDigest) {
        try {
          ProfileStore.markVerifiedContent(context, startup.file, snapshotId);
        } catch (e) {
          Logger.warn(TAG, `startup verification commit failed: ${(e as Error).message ?? ''}`);
        }
        return;
      }
    }
    Logger.warn(TAG, 'startup session digest did not match captured snapshots');
  }

  async function waitForControllerReady(context: common.UIAbilityContext, instanceId: string,
    startup: StartupSnapshot | null = null): Promise<boolean> {
    const deadline = Date.now() + CORE_READY_TIMEOUT_MS;
    while (isCurrentInstance(instanceId) && status === VpnStatus.Connecting) {
      const state = await CoreApi.getSessionState();
      if (!isCurrentInstance(instanceId) || status !== VpnStatus.Connecting) { return false; }
      if (state.status === 'active') {
        await commitStartupVerification(context, startup, state.configDigest);
        if (!isCurrentInstance(instanceId) || status !== VpnStatus.Connecting) { return false; }
        coreSession = state.session;
        verifyUnreachableCount = 0;
        stopUnconfirmedState = false;
        lastStartError = '';
        lastStartFailure = null;
        lastDisconnectReason = 'none';
        appliedSettings = pendingSettings;
        phase('kernel_readiness', 'success', instanceId);
        setStatus(VpnStatus.Connected);
        try {
          const settings = Settings.load(context);
          settings.vpnWasConnected = true;
          await Settings.save(context, settings, ['vpnWasConnected']);
        } catch (_) {
          Logger.error(TAG, 'connection preference save failed');
        }
        AppStorage.setOrCreate('managedStatusEpoch', Date.now());
        return true;
      }
      const saved = ConnectionFailures.decode(readLastStartError(context), instanceId);
      if (saved !== null) {
        recordFailure(saved);
        const reason = classifyDisconnectReason(saved);
        if (reason === 'other_vpn' || reason === 'revoked') {
          userWantsConnected = false;
        }
        lastDisconnectReason = reason;
        clearCoreSession();
        return false;
      }
      if (Date.now() >= deadline) {
        recordFailure(ConnectionFailures.classify('readiness', 'timeout'));
        lastDisconnectReason = 'abnormal';
        clearCoreSession();
        phase('kernel_readiness', 'failed', instanceId, 'READINESS_TIMEOUT');
        return false;
      }
      await new Promise<void>((resolve) => { setTimeout(resolve, CORE_POLL_INTERVAL_MS); });
    }
    return false;
  }

  /**
   * 冷启动 / 回前台会话核查：
   * 先通过回环认证 Controller 确认内核是否存活，存活则直接重绑 HostBinding，
   * 不重新授权或新建 TUN。
   */
  export function recover(onDone?: (alive: boolean) => void,
    context?: common.UIAbilityContext): void {
    if (status !== VpnStatus.Disconnected) {
      if (onDone !== undefined) { onDone(status === VpnStatus.Connected); }
      return;
    }
    const attempt = ++recoveryAttempt;
    phase('recovery_probe', 'started', currentInstanceId);
    if (context !== undefined) {
      CoreApi.bindContext(context);
      try { userWantsConnected = Settings.load(context).vpnWasConnected; } catch (_) {}
    }
    (async (): Promise<void> => {
      const state = await CoreApi.getSessionState();
      if (attempt !== recoveryAttempt || status !== VpnStatus.Disconnected) { return; }
      const alive = state.status === 'active';
      phase('recovery_probe', alive ? 'success' : (state.status === 'inactive' ? 'failed' : 'unknown'), currentInstanceId,
        alive ? '' : (state.status === 'inactive' ? 'CORE_INACTIVE' : 'CONTROLLER_PROBE_UNCONFIRMED'));
      let confirmed = false;
      if (alive) {
        coreSession = state.session;
        verifyUnreachableCount = 0;
        stopUnconfirmedState = false;
        const instanceId = currentInstanceId.length > 0 ? currentInstanceId : `${Date.now()}-r${++instanceSequence}`;
        currentInstanceId = instanceId;
        if (context !== undefined) {
          await bindObservationService(context, instanceId);
          if (attempt !== recoveryAttempt || !isCurrentInstance(instanceId) || status !== VpnStatus.Disconnected) {
            return;
          }
        }
        lastStartFailure = null;
        lastStartError = '';
        lastDisconnectReason = 'none';
        appliedSettings = '';
        confirmed = true;
        setStatus(VpnStatus.Connected);
      } else if (context !== undefined && consumeCleanStop(context)) {
        userWantsConnected = false;
        lastDisconnectReason = 'user';
        clearCoreSession();
        try {
          const s = Settings.load(context);
          s.vpnWasConnected = false;
          await Settings.save(context, s, ['vpnWasConnected']);
        } catch (_) {}
      }
      if (attempt === recoveryAttempt && onDone !== undefined) { onDone(confirmed); }
    })().catch(() => {
      if (attempt === recoveryAttempt && onDone !== undefined) { onDone(false); }
    });
  }

  /** 在途会话核实：active 且 token 一致为健康；inactive/token 替换立即断开；unreachable 连续阈值才判定失联。 */
  export async function verify(context: common.UIAbilityContext): Promise<void> {
    if (status !== VpnStatus.Connected) { return; }
    const instanceId = currentInstanceId;
    const expectedSession = coreSession;
    const state = await CoreApi.getSessionState();
    if (!isCurrentInstance(instanceId) || status !== VpnStatus.Connected) { return; }
    if (state.status === 'active') {
      if (expectedSession.length > 0 && state.session !== expectedSession) {
        verifyUnreachableCount = 0;
        phase('runtime_validation', 'failed', instanceId, 'SESSION_REPLACED');
        clearBindingRefs();
        handleUnexpectedDisconnect(context, instanceId);
        return;
      }
      coreSession = state.session;
      verifyUnreachableCount = 0;
      return;
    }
    if (state.status === 'inactive') {
      verifyUnreachableCount = 0;
      phase('runtime_validation', 'failed', instanceId, 'CORE_INACTIVE');
      clearBindingRefs();
      handleUnexpectedDisconnect(context, instanceId);
      return;
    }
    verifyUnreachableCount++;
    phase('runtime_validation', 'unknown', instanceId, 'CONTROLLER_UNREACHABLE');
    if (verifyUnreachableCount >= 3) {
      verifyUnreachableCount = 0;
      phase('runtime_validation', 'failed', instanceId, 'VPN_SESSION_UNCONFIRMED');
      clearBindingRefs();
      handleUnexpectedDisconnect(context, instanceId);
    }
  }

  /** 使在途冷恢复失效；不停止已建立的 VPN。 */
  export function cancelRecovery(): void {
    recoveryAttempt++;
  }

  export function configurationEpoch(): number { return instanceSequence; }

  /**
   * 显式启动 VPN：重复调用合并到当前连接操作，经串行队列执行。
   */
  export function start(context: common.UIAbilityContext): boolean {
    if (Settings.isLanPersistenceUncertain()) {
      lastStartError = '共享设置未确认，请重试保存';
      notifyStatus();
      return false;
    }
    if (stopUnconfirmedState) {
      lastStartError = '断开未确认，请先在连接页重试断开';
      notifyStatus();
      return false;
    }
    if (status === VpnStatus.Connected || status === VpnStatus.Connecting || startPending !== null) {
      Logger.warn(TAG, `start coalesced, status=${VpnStatus[status]}`);
      return true;
    }
    try {
      const settings = Settings.load(context);
      buildVpnApplicationPolicy(settings.accessMode, settings.accessList, context.applicationInfo.name);
    } catch (e) {
      lastStartError = (e as Error).message;
      notifyStatus();
      return false;
    }
    cancelRecovery();
    userWantsConnected = true;
    lastDisconnectReason = 'none';
    lastStartError = '';
    lastStartFailure = null;
    pendingSettings = '';
    appliedSettings = '';
    clearCoreSession();
    stopUnconfirmedState = false;
    CoreApi.bindContext(context);

    const instanceId = `${Date.now()}-${++instanceSequence}`;
    currentInstanceId = instanceId;
    setStatus(VpnStatus.Connecting);

    const pending = enqueue(async (): Promise<boolean> => {
      if (!isCurrentInstance(instanceId) || !userWantsConnected) {
        return false;
      }
      const s = Settings.load(context);
      await Settings.idle();
      if (!isCurrentInstance(instanceId) || !userWantsConnected) {
        return false;
      }
      let applications: VpnApplicationPolicy;
      try {
        applications = buildVpnApplicationPolicy(s.accessMode, s.accessList, context.applicationInfo.name);
      } catch (e) {
        lastStartError = (e as Error).message;
        setStatus(VpnStatus.Disconnected);
        return false;
      }
      const vpnConfig: vpnExtension.VpnConfig = {
        addresses: s.ipv6 ? [
          { address: { address: '172.19.0.1', family: 1 }, prefixLength: 30 },
          { address: { address: 'fdfe:dcba:9876::1', family: 2 }, prefixLength: 126 }
        ] : [{ address: { address: '172.19.0.1', family: 1 }, prefixLength: 30 }],
        mtu: TUN_MTU,
        dnsAddresses: s.ipv6 ? ['172.19.0.2', 'fdfe:dcba:9876::2'] : ['172.19.0.2'],
        routes: buildVpnRoutes(s.ipv6),
        isIPv4Accepted: true,
        isIPv6Accepted: s.ipv6
      };
      if (applications.trustedApplications !== undefined) {
        vpnConfig.trustedApplications = applications.trustedApplications;
      } else {
        vpnConfig.blockedApplications = applications.blockedApplications;
      }
      pendingSettings = Settings.restartKey(s, context.applicationInfo.name);
      const activeFile = ProfileStore.getActiveFile(context);
      const defaultRouting: ProfileRoutingConfig = { aiPolicy: { mode: 'auto' } };
      const routing: ProfileRoutingConfig = activeFile.length > 0
        ? ProfileStore.getProfileRouting(context, activeFile)
        : defaultRouting;
      const hostSettings = ManagedRouting.buildStartupHostSettings(s, routing);
      const snapshotRefs: ProfileSnapshotRefs = activeFile.length > 0
        ? ProfileStore.getSnapshotRefs(context, activeFile)
        : { currentId: '', lkgId: '' };
      const startup: StartupSnapshot = {
        file: activeFile,
        currentId: snapshotRefs.currentId,
        lkgId: snapshotRefs.lkgId,
        hostSettings: hostSettings
      };
      const params: Record<string, Object> = {};
      params[EXPLICIT_START_PARAM] = true;
      params[SESSION_ID_PARAM] = instanceId;
      params[VPN_CONFIG_PARAM] = vpnConfig;
      params[HOST_SETTINGS_PARAM] = hostSettings;
      params[SNAPSHOT_CURRENT_PARAM] = startup.currentId;
      params[SNAPSHOT_LKG_PARAM] = startup.lkgId;
      const want: Want = {
        bundleName: context.applicationInfo.name,
        abilityName: VPN_ABILITY_NAME,
        parameters: params
      };
      const authorizationAt = Date.now();
      phase('authorization', 'started', instanceId);
      try {
        await vpnExtension.startVpnExtensionAbility(want);
      } catch (e) {
        if (!isCurrentInstance(instanceId)) { return false; }
        const code = (e as Record<string, Object>)?.['code'];
        phase('authorization', 'failed', instanceId, code !== undefined ? `${code}` : 'AUTHORIZATION_FAILED',
          Date.now() - authorizationAt);
        const failure = ConnectionFailures.classify('authorization', JSON.stringify(e));
        recordFailure(failure);
        const reason = classifyDisconnectReason(failure);
        userWantsConnected = false;
        lastDisconnectReason = reason;
        setStatus(VpnStatus.Disconnected);
        return false;
      }
      if (!isCurrentInstance(instanceId) || !userWantsConnected) {
        phase('authorization', 'cancelled', instanceId, 'START_SUPERSEDED');
        return false;
      }
      phase('authorization', 'success', instanceId, '', Date.now() - authorizationAt);
      // 建立轻量观察绑定（不影响扩展启动）
      bindObservationService(context, instanceId).catch(() => {});
      const ready = await waitForControllerReady(context, instanceId, startup);
      if (!ready && isCurrentInstance(instanceId) && status === VpnStatus.Connecting) {
        setStatus(VpnStatus.Disconnected);
      }
      return ready;
    });
    startPending = pending;
    pending.then(() => {
      if (startPending === pending) { startPending = null; }
    }, () => {
      if (startPending === pending) { startPending = null; }
    });
    return true;
  }

  /**
   * 显式停止 VPN：立即撤销意愿并让本地会话失效；停止命令失败时通过认证
   * /ohos/session 核实，未确认状态由 stopUnconfirmed() 提供给所有入口重试。
   */
  export function stop(context: common.UIAbilityContext, preserveFailure: boolean = false): Promise<boolean> {
    if (stopPending !== null) {
      return stopPending;
    }
    revokeIntent('user');
    if (!preserveFailure) {
      lastStartError = '';
      lastStartFailure = null;
    }
    const instanceId = currentInstanceId;
    currentInstanceId = '';
    const stoppingAt = Date.now();
    phase('stop', 'started', instanceId);
    const hadSession = status !== VpnStatus.Disconnected || serviceId >= 0 || serviceRemote !== null ||
      stopUnconfirmedState || coreSession.length > 0;
    if (!hadSession) {
      try {
        const s = Settings.load(context);
        s.vpnWasConnected = false;
        Settings.save(context, s, ['vpnWasConnected']).catch(() => {});
      } catch (_) {}
      stopUnconfirmedState = false;
      return Promise.resolve(true);
    }
    const stoppingServiceId = serviceId;
    const stoppingContext = serviceContext ?? context;
    clearBindingRefs();
    clearCoreSession();
    appliedSettings = '';
    pendingSettings = '';
    setStatus(VpnStatus.Disconnecting);

    const pending = enqueue(async (): Promise<boolean> => {
      const want: Want = { bundleName: context.applicationInfo.name, abilityName: VPN_ABILITY_NAME };
      if (stoppingServiceId >= 0) {
        try {
          await stoppingContext.disconnectServiceExtensionAbility(stoppingServiceId);
        } catch (_) {
          Logger.warn(TAG, 'service disconnect failed');
        }
      }
      let systemStopped = false;
      try {
        await vpnExtension.stopVpnExtensionAbility(want);
        systemStopped = true;
      } catch (_) {
        Logger.error(TAG, 'VPN Extension stop failed');
      }
      let verified = systemStopped;
      if (!verified) {
        const state = await CoreApi.getSessionState();
        verified = state.status === 'inactive';
      }
      if (verified) {
        try {
          const s = Settings.load(context);
          s.vpnWasConnected = false;
          await Settings.save(context, s, ['vpnWasConnected']);
        } catch (_) {
          Logger.error(TAG, 'disconnect preference save failed');
        }
      }
      stopUnconfirmedState = !verified;
      phase('stop', verified ? 'success' : 'failed', instanceId,
        verified ? '' : 'STOP_NOT_CONFIRMED', Date.now() - stoppingAt);
      setStatus(VpnStatus.Disconnected);
      return verified;
    });
    stopPending = pending;
    pending.then(() => {
      if (stopPending === pending) { stopPending = null; }
    }, () => {
      if (stopPending === pending) { stopPending = null; }
    });
    return pending;
  }
}
