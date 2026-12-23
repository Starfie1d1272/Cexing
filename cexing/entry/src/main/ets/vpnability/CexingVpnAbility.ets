import { ZashboardAssets } from '../lib/ZashboardAssets';
import { GeoDataAssets } from '../lib/GeoDataAssets';
/*
 * CexingVpnAbility.ets - VPN 扩展能力（独立进程 :vpn）
 *
 * Wave 1B 生命周期模型：
 *   onCreate(want) 仅在显式启动参数（EXPLICIT_START === true 且携带有效 SESSION_ID）
 *                  下触发建 TUN、protectProcessNet、core.initCore、core.startTun；
 *                  UI 观察绑定触发 onCreate 时仅挂载上下文，绝不自行拉起 TUN。
 *   onConnect      仅返回轻量 HostBinding（空 rpc.RemoteObject）用于进程优先级绑定与存活观察。
 *   onDisconnect   仅清理绑定引用，保持 VPN 会话运行。
 *   onDestroy      按序释放当前实例持有的 TUN（原 fd 与复制 fd 各关闭一次）并调用 core.stopCore()，
 *                  附带 3 秒看门狗；正常完成即撤销，仅在清理卡死时退出扩展进程，不影响 UI 进程。
 */
import { vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { rpc } from '@kit.IPCKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { AbilityConstant, Configuration, EnvironmentCallback, Want } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import core from 'libentry.so';
import { Logger } from '../lib/Logger';
import { ProfileStore, AiPolicy } from '../lib/ProfileStore';
import { CoreApi } from '../lib/CoreApi';
import { ConnectionFailures } from '../lib/ConnectionFailure';

const TAG = 'vpn';
// 主进程（首页）读取的最近一次启动失败原因
const LAST_ERROR_FILE = 'last_start_error.txt';
// 正常走 onDestroy 关闭的会话标记，用于区分系统设置主动停 VPN 与异常崩死
const CLEAN_STOP_FILE = 'clean_stop_session.txt';
// 显式启动参数键（与 VpnController.ets 保持一致）
const EXPLICIT_START_PARAM = 'EXPLICIT_START';
const SESSION_ID_PARAM = 'SESSION_ID';
const VPN_CONFIG_PARAM = 'VPN_CONFIG';
const HOST_SETTINGS_PARAM = 'HOST_SETTINGS';
const SNAPSHOT_CURRENT_PARAM = 'SNAPSHOT_CURRENT';
const SNAPSHOT_LKG_PARAM = 'SNAPSHOT_LKG';
// 独立扩展销毁看门狗：3 秒内未完成清理则仅退出扩展进程，交由系统回收 fd 与 VPN。
const DESTROY_WATCHDOG_MS = 3000;
const SNAPSHOT_ID_PATTERN = /^[A-Za-z0-9-]{1,64}$/;

/** 设置页用户覆写（键名与 Settings.ets 一致，Go 侧做驼峰->kebab 映射）；
 *  mode 取 rule/global/direct；空值兜底由 Go 沿用已渲染配置的 mode */
interface UserOverrides {
  ipv6: boolean;
  mixedPort: number;
  logLevel: string;
  allowLan: boolean;
  mode: string;
  /** 内核日志是否落盘 mihomo.log（false=仅系统 hilog；wrapper 消费，不进 mihomo 配置） */
  logToFile: boolean;
  aiPolicy?: AiPolicy;
  directDns?: string[];
}

/** 轻量宿主绑定对象：不承载业务 IPC，仅用于系统进程优先级绑定与存活观察。 */
class HostBinding extends rpc.RemoteObject {
  constructor() {
    super('cexing.vpn.host');
  }
}

export default class CexingVpnAbility extends VpnExtensionAbility {
  private connection: vpnExtension.VpnConnection | null = null;
  private coreStarted = false;
  private coreInitialized = false;
  private tunFd = -1;
  private tunDestroyed = false;
  private starting: Promise<void> | null = null;
  private stopping = false;
  private cleanupPending: Promise<void> | null = null;
  private stopCorePending: Promise<void> | null = null;
  private startupPhase: string = 'vpn';
  private startupSession: string = '';
  private activeBindings: number = 0;
  private exiting: boolean = false;
  private envCallbackId: number = -1;

  /** 记录启动失败原因到 filesDir，主进程读取并提示用户 */
  private writeLastError(msg: string): void {
    try {
      const p = `${this.context.filesDir}/${LAST_ERROR_FILE}`;
      const f = fileIo.openSync(p, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, msg);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (e) {
      Logger.warn(TAG, `writeLastError failed: ${(e as Error).message ?? JSON.stringify(e)}`);
    }
  }

  private clearLastError(): void {
    this.writeLastError('');
  }

  private writeCleanStop(session: string): void {
    try {
      const p = `${this.context.filesDir}/${CLEAN_STOP_FILE}`;
      const f = fileIo.openSync(p, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(f.fd, session);
      } finally {
        fileIo.closeSync(f);
      }
    } catch (_) {}
  }

  private clearCleanStop(): void {
    this.writeCleanStop('');
  }

  private registerEnvironmentCallback(): void {
    if (this.envCallbackId >= 0) {
      return;
    }
    const envCallback: EnvironmentCallback = {
      onConfigurationUpdated: (_config: Configuration): void => {},
      onMemoryLevel: (level: AbilityConstant.MemoryLevel): void => {
        if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ||
          level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL ||
          level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW ||
          level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) {
          Logger.warn(TAG, `low memory level=${level}, requesting core freeMemory`);
          CoreApi.freeMemory().catch(() => {});
        }
      }
    };
    try {
      this.envCallbackId = this.context.getApplicationContext().on('environment', envCallback);
    } catch (_) {
      Logger.warn(TAG, 'register environment callback failed');
    }
  }

  private unregisterEnvironmentCallback(): void {
    if (this.envCallbackId < 0) {
      return;
    }
    const id = this.envCallbackId;
    this.envCallbackId = -1;
    try {
      this.context.getApplicationContext().off('environment', id).catch(() => {});
    } catch (_) {}
  }

  onCreate(want: Want): void {
    Logger.info(TAG, 'CexingVpnAbility.onCreate');
    CoreApi.bindContext(this.context);
    this.connection = vpnExtension.createVpnConnection(this.context);
    this.registerEnvironmentCallback();

    const explicitStart = want?.parameters?.[EXPLICIT_START_PARAM] === true;
    const session = typeof want?.parameters?.[SESSION_ID_PARAM] === 'string'
      ? (want.parameters[SESSION_ID_PARAM] as string) : '';

    // 非显式启动（如异常残留绑定唤醒）时不拉起 TUN，直接请求停止自身以防空转驻留。
    if (!explicitStart || session.length === 0) {
      Logger.info(TAG, 'onCreate without explicit start intent; stopping self');
      vpnExtension.stopVpnExtensionAbility({
        bundleName: this.context.applicationInfo.name,
        abilityName: 'CexingVpnAbility'
      }).catch(() => {});
      return;
    }

    this.startupSession = session;
    this.stopping = false;
    this.tunDestroyed = false;
    this.cleanupPending = null;
    this.stopCorePending = null;
    this.coreInitialized = false;
    this.coreStarted = false;
    this.tunFd = -1;
    this.clearLastError();
    this.clearCleanStop();
    this.starting = this.startCore(want, session);
    this.starting.catch((e: Error) => {
      Logger.error(TAG, `explicit start failed: ${e?.message ?? ''}`);
    });
  }

  onConnect(_want: Want): rpc.RemoteObject {
    this.activeBindings++;
    Logger.info(TAG, `CexingVpnAbility.onConnect bindings=${this.activeBindings}`);
    return new HostBinding();
  }

  onDisconnect(_want: Want): void {
    if (this.activeBindings > 0) {
      this.activeBindings--;
    }
    // 解绑仅清理绑定引用，保持 VPN 会话继续运行。
    Logger.info(TAG, `CexingVpnAbility.onDisconnect bindings=${this.activeBindings}`);
  }

  private isCancelled(session: string): boolean {
    return this.stopping || session !== this.startupSession;
  }

  private snapshotParam(want: Want, key: string): string {
    const value = want?.parameters?.[key];
    if (typeof value !== 'string' || !SNAPSHOT_ID_PATTERN.test(value)) {
      return '';
    }
    return value;
  }

  private async startCore(want: Want, session: string): Promise<void> {
    let fd = -1;
    try {
      const connection = this.connection;
      if (connection === null) {
        throw new Error('vpn connection unavailable');
      }
      const config = want.parameters?.[VPN_CONFIG_PARAM] as vpnExtension.VpnConfig;
      if (config === undefined || config === null) {
        throw new Error('VPN 配置缺失，请重新连接');
      }
      // Release SDK marks process protection as API 22. Never start unprotected.
      this.startupPhase = 'protect';
      if (deviceInfo.sdkApiVersion < 22 || typeof connection.protectProcessNet !== 'function') {
        throw new Error('process network protection unavailable');
      }
      const ipv6 = config.isIPv6Accepted === true;
      if (this.isCancelled(session)) { return; }

      try {
        fd = await connection.create(config);
      } catch (createErr) {
        const createCode = (createErr as Record<string, Object>)?.['code'];
        if (createCode === 2203002) {
          Logger.warn(TAG, 'connection.create hit 2203002; attempting single destroy+retry');
          try {
            await connection.destroy();
          } catch (destroyErr) {
            const destroyCode = (destroyErr as Record<string, Object>)?.['code'];
            if (destroyCode === 2200002) {
              throw createErr as Error;
            }
            Logger.warn(TAG, `stale TUN destroy failed (${destroyCode ?? 'unknown'}), retrying create once`);
          }
          if (this.isCancelled(session)) { return; }
          fd = await connection.create(config);
        } else {
          throw createErr as Error;
        }
      }
      this.tunFd = fd;
      this.tunDestroyed = false;
      Logger.info(TAG, `tun fd acquired: ${fd}`);
      if (this.isCancelled(session)) {
        await this.destroyTunOnce();
        return;
      }

      this.startupPhase = 'protect';
      await connection.protectProcessNet();
      Logger.info(TAG, 'protectProcessNet done, starting mihomo core...');
      if (this.isCancelled(session)) {
        await this.destroyTunOnce();
        return;
      }

      const filesDir = this.context.filesDir;
      this.startupPhase = 'assets';
      await this.seedGeoData();
      // Static resource failure is recoverable; Controller credentials still fail closed.
      await ZashboardAssets.prepare(this.context);
      if (this.isCancelled(session)) {
        await this.destroyTunOnce();
        return;
      }

      this.startupPhase = 'core-init';
      const initErr: string = await core.initCore(filesDir);
      if (this.isCancelled(session)) {
        if (!initErr) {
          // Late init success after cancellation still needs the cleanup stop.
          this.coreInitialized = true;
        }
        return;
      }
      if (initErr) {
        Logger.error(TAG, 'initCore failed');
        throw new Error(`initCore failed: ${initErr}`);
      }
      Logger.info(TAG, `initCore ok, homeDir=${filesDir}`);
      this.coreInitialized = true;

      // 设置原文由宿主捕获并经 WANT 传入，原样交给 Go；不在此重新序列化。
      const hostSettings = want.parameters?.[HOST_SETTINGS_PARAM];
      if (typeof hostSettings !== 'string' || hostSettings.length > 16384) {
        throw new Error('启动设置未确认，请重新连接');
      }
      let s: UserOverrides;
      try {
        s = JSON.parse(hostSettings) as UserOverrides;
      } catch (_) {
        throw new Error('启动设置无效，请重新连接');
      }
      if (typeof s.ipv6 !== 'boolean' || s.ipv6 !== ipv6 ||
        !Number.isInteger(s.mixedPort) || s.mixedPort < 1 || s.mixedPort > 65535 ||
        !['silent', 'error', 'warning', 'info', 'debug'].includes(s.logLevel) ||
        typeof s.allowLan !== 'boolean' || typeof s.logToFile !== 'boolean' ||
        !['', 'rule', 'global', 'direct'].includes(s.mode)) {
        throw new Error('启动设置无效，请重新连接');
      }
      Logger.info(TAG,
        `user overrides: mixedPort=${s.mixedPort} logLevel=${s.logLevel} allowLan=${s.allowLan} mode=${s.mode} logToFile=${s.logToFile} ipv6=${s.ipv6}`);

      this.startupPhase = 'config';
      const currentSnapshotId = this.snapshotParam(want, SNAPSHOT_CURRENT_PARAM);
      const lkgSnapshotId = this.snapshotParam(want, SNAPSHOT_LKG_PARAM);
      let content: string | null = currentSnapshotId.length > 0
        ? ProfileStore.getSnapshotContent(this.context, currentSnapshotId) : null;
      let usedLkg = false;
      if (this.isCancelled(session)) { return; }
      if ((content === null || content.length === 0) &&
        lkgSnapshotId.length > 0 && lkgSnapshotId !== currentSnapshotId) {
        content = ProfileStore.getSnapshotContent(this.context, lkgSnapshotId);
        usedLkg = content !== null && content.length > 0;
        if (this.isCancelled(session)) { return; }
      }
      if (content === null || content.length === 0) {
        throw new Error('无可用配置快照，请先导入订阅');
      }

      this.startupPhase = 'core-start';
      let startErr: string = await core.startTun(fd, content, hostSettings);
      if (startErr === '') {
        this.coreStarted = true;
      }
      if (this.isCancelled(session)) { return; }
      const snapshotParseFailure = startErr.includes('parse configJson') ||
        startErr.includes('no usable proxy nodes') || startErr.includes('configuration validation failed') ||
        startErr.includes('configuration has invalid field types');
      if (startErr && snapshotParseFailure && !usedLkg && lkgSnapshotId.length > 0 &&
        lkgSnapshotId !== currentSnapshotId) {
        // 当前快照失败时仅重试同一来源的 LKG，沿用本次设置与 AI 偏好。
        const lkg = ProfileStore.getSnapshotContent(this.context, lkgSnapshotId);
        if (this.isCancelled(session)) { return; }
        if (lkg !== null && lkg.length > 0) {
          Logger.warn(TAG, `current snapshot failed, falling back to LKG`);
          usedLkg = true;
          startErr = await core.startTun(fd, lkg, hostSettings);
          if (startErr === '') {
            this.coreStarted = true;
          }
          if (this.isCancelled(session)) { return; }
        }
      }
      if (startErr) {
        this.startupPhase = startErr.includes('parse configJson') ? 'config' : 'core-start';
        throw new Error(startErr);
      }
      Logger.info(TAG, 'mihomo core started, TUN handed over');
    } catch (e) {
      if (this.isCancelled(session)) {
        return;
      }
      const msg = (e as Error).message ?? JSON.stringify(e);
      const failure = ConnectionFailures.classify(this.startupPhase, msg);
      const encoded = ConnectionFailures.encode(session, failure);
      const errno = msg.match(/\b(?:EPERM|EACCES|ENOENT|EBADF|EADDRINUSE|EINVAL)\b/)?.[0] ?? 'none';
      Logger.error(TAG, `startCore failed: phase=${failure.phase} category=${failure.category} errno=${errno}`);
      this.writeLastError(encoded);
      await this.releaseCurrentInstance();
      if (!this.stopping) {
        vpnExtension.stopVpnExtensionAbility({
          bundleName: this.context.applicationInfo.name,
          abilityName: 'CexingVpnAbility'
        }).catch(() => {});
      }
    }
  }

  private async seedGeoData(): Promise<void> {
    if (await GeoDataAssets.inspect(this.context) !== 'ready') {
      await GeoDataAssets.restore(this.context, { cancelled: false });
    }
  }

  /** 系统侧原始 fd 通过 connection.destroy() 关闭一次。 */
  private async destroyTunOnce(): Promise<void> {
    if (this.tunDestroyed || this.tunFd <= 0) {
      return;
    }
    this.tunDestroyed = true;
    const connection = this.connection;
    if (connection === null) {
      return;
    }
    try {
      await connection.destroy();
      Logger.info(TAG, 'TUN destroyed');
    } catch (_) {
      Logger.error(TAG, 'VPN destroy failed');
    } finally {
      this.tunFd = -1;
    }
  }

  /** 释放 Go 内核（复制 fd 一次）；多次调用只执行一次。 */
  private stopCoreOnce(): Promise<void> {
    if (this.stopCorePending !== null) {
      return this.stopCorePending;
    }
    if (!this.coreInitialized) {
      return Promise.resolve();
    }
    const pending = (async (): Promise<void> => {
      try {
        await core.stopCore();
        Logger.info(TAG, 'mihomo core stopped');
      } catch (_) {
        Logger.error(TAG, 'stopCore failed');
      } finally {
        this.coreStarted = false;
        this.coreInitialized = false;
      }
    })();
    this.stopCorePending = pending;
    pending.then((): void => {
      if (this.stopCorePending === pending) { this.stopCorePending = null; }
    });
    return pending;
  }

  /** 正常失败路径释放当前实例：先销毁系统 TUN（原 fd 一次），再停止 Go 内核。 */
  private async releaseCurrentInstance(): Promise<void> {
    await this.destroyTunOnce();
    await this.stopCoreOnce();
  }

  onDestroy(): void {
    Logger.info(TAG, 'CexingVpnAbility.onDestroy');
    this.stopping = true;
    if (this.startupSession.length > 0 && (this.coreStarted || this.coreInitialized || this.tunFd > 0)) {
      this.writeCleanStop(`${Date.now()}`);
    }
    this.unregisterEnvironmentCallback();
    const watchdog = setTimeout((): void => {
      this.exitExtensionProcess('cleanup_timeout');
    }, DESTROY_WATCHDOG_MS);
    const pendingStartup = this.starting;
    if (this.cleanupPending === null) {
      // 清理 Promise 覆盖整个过程：先销毁已取得的 TUN，等待启动结算，
      // 回收迟到 TUN，并对（包括迟到成功的）初始化调用一次 stopCore。
      this.cleanupPending = (async (): Promise<void> => {
        await this.destroyTunOnce();
        if (pendingStartup !== null) {
          try { await pendingStartup; } catch (_) {}
        }
        await this.destroyTunOnce();
        await this.stopCoreOnce();
      })();
    }
    this.cleanupPending.then((): void => {
      clearTimeout(watchdog);
      Logger.info(TAG, 'onDestroy cleanup completed');
    }, (): void => {
      clearTimeout(watchdog);
      this.exitExtensionProcess('cleanup_failed');
    });
  }

  /** 仅在当前扩展实例清理卡死时退出扩展进程，不影响 UI 进程。 */
  private exitExtensionProcess(reason: string): void {
    if (this.exiting) {
      return;
    }
    this.exiting = true;
    Logger.error(TAG, `exiting vpn extension process: ${reason}`);
    try {
      new process.ProcessManager().exit(0);
    } catch (_) {}
  }

}
