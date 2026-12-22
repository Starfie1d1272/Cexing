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
import { process, util } from '@kit.ArkTS';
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
export const EXPLICIT_START_PARAM = 'EXPLICIT_START';
export const SESSION_ID_PARAM = 'SESSION_ID';
export const VPN_CONFIG_PARAM = 'VPN_CONFIG';
export const HOST_SETTINGS_PARAM = 'HOST_SETTINGS';
// 独立扩展销毁看门狗：3 秒内未完成清理则仅退出扩展进程，交由系统回收 fd 与 VPN。
const DESTROY_WATCHDOG_MS = 3000;
// 与 lib/VpnController.ets 的 VpnConfig.addresses 保持一致（系统 tun 接口地址）
const TUN_ADDR = '172.19.0.1';
const TUN_PREFIX = 30;
const TUN_MTU = 1400;

interface CoreTunConfig {
  stack: string;
  address: string;
  mtu: number;
  'dns-hijack': string[];
}

interface CoreDnsConfig {
  enable: boolean;
  listen: string;
  'enhanced-mode': string;
  'fake-ip-range': string;
  nameserver: string[];
  'default-nameserver': string[];
}

interface CoreConfig {
  'mixed-port': number;
  mode: string;
  'log-level': string;
  'external-controller': string;
  ipv6: boolean;
  'find-process-mode': string;
  dns: CoreDnsConfig;
  tun: CoreTunConfig;
}

/** 设置页用户覆写（键名与 Settings.ets 一致，Go 侧做驼峰->kebab 映射）；
 *  mode 为空串=用户未显式选择，Go 侧跳过，沿用订阅配置自带 mode */
interface UserOverrides {
  ipv6: boolean;
  mixedPort: number;
  logLevel: string;
  allowLan: boolean;
  mode: string;
  /** 内核日志是否落盘 mihomo.log（false=仅系统 hilog；wrapper 消费，不进 mihomo 配置） */
  logToFile: boolean;
  aiPolicy?: AiPolicy;
  manualOnlyProxies?: string[];
  directDns?: string[];
}

interface SelectedProfileConfig {
  file: string;
  content: string;
  isLkg: boolean;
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

  private async startCore(want: Want, session: string): Promise<void> {
    let fd = -1;
    let activeFile = '';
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
      if (this.stopping || session !== this.startupSession) { return; }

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
          if (this.stopping || session !== this.startupSession) { return; }
          fd = await connection.create(config);
        } else {
          throw createErr as Error;
        }
      }
      this.tunFd = fd;
      this.tunDestroyed = false;
      Logger.info(TAG, `tun fd acquired: ${fd}`);
      if (this.stopping || session !== this.startupSession) {
        await this.destroyTunOnce();
        return;
      }

      this.startupPhase = 'protect';
      await connection.protectProcessNet();
      Logger.info(TAG, 'protectProcessNet done, starting mihomo core...');
      if (this.stopping || session !== this.startupSession) {
        await this.destroyTunOnce();
        return;
      }

      const filesDir = this.context.filesDir;
      this.startupPhase = 'assets';
      await this.seedGeoData();
      // Static resource failure is recoverable; Controller credentials still fail closed.
      await ZashboardAssets.prepare(this.context);
      if (this.stopping || session !== this.startupSession) {
        await this.destroyTunOnce();
        return;
      }

      this.startupPhase = 'core-init';
      const initErr: string = await core.initCore(filesDir);
      if (initErr) {
        Logger.error(TAG, 'initCore failed');
        throw new Error(`initCore failed: ${initErr}`);
      }
      Logger.info(TAG, `initCore ok, homeDir=${filesDir}`);
      this.coreInitialized = true;
      if (this.stopping || session !== this.startupSession) {
        await this.releaseCurrentInstance();
        return;
      }

      // 用户覆写合并进内核配置：覆写项 > 订阅配置同名键（IPv6 使用本次系统 TUN 快照）
      const hostSettings = want.parameters?.[HOST_SETTINGS_PARAM];
      if (typeof hostSettings !== 'string' || hostSettings.length > 16384) {
        throw new Error('启动设置未确认，请重新连接');
      }
      const s = JSON.parse(hostSettings) as UserOverrides;
      if (!Number.isInteger(s.mixedPort) || s.mixedPort < 1 || s.mixedPort > 65535 ||
        !['silent', 'error', 'warning', 'info', 'debug'].includes(s.logLevel) ||
        typeof s.allowLan !== 'boolean' || typeof s.logToFile !== 'boolean' ||
        !['', 'rule', 'global', 'direct'].includes(s.mode)) {
        throw new Error('启动设置无效，请重新连接');
      }
      const overrides: UserOverrides = {
        ipv6: ipv6,
        mixedPort: s.mixedPort,
        logLevel: s.logLevel,
        allowLan: s.allowLan,
        mode: s.mode,
        logToFile: s.logToFile
      };
      if (s.aiPolicy !== undefined && s.aiPolicy !== null) {
        overrides.aiPolicy = s.aiPolicy;
      }
      if (Array.isArray(s.manualOnlyProxies)) {
        overrides.manualOnlyProxies = s.manualOnlyProxies.filter((item: string): boolean => typeof item === 'string' && item.trim().length > 0);
      }
      if (Array.isArray(s.directDns)) {
        overrides.directDns = s.directDns.filter((item: string): boolean => typeof item === 'string' && item.trim().length > 0);
      }
      const overridesJson = JSON.stringify(overrides);
      Logger.info(TAG,
        `user overrides: mixedPort=${s.mixedPort} logLevel=${s.logLevel} allowLan=${s.allowLan} mode=${s.mode} logToFile=${s.logToFile}`);

      this.startupPhase = 'config';
      const selected = await this.buildCoreConfig();
      activeFile = selected.file;
      let usedLkg = selected.isLkg;

      this.startupPhase = 'core-start';
      let startErr: string = await core.startTun(fd, selected.content, overridesJson);
      if (startErr && !usedLkg && activeFile.length > 0) {
        // 当前快照损坏时，自动回退同一配置的 LKG 快照重试一次。
        const lkg = ProfileStore.getLkgContent(this.context, activeFile);
        if (lkg !== null && lkg.length > 0) {
          Logger.warn(TAG, `current snapshot failed (${activeFile}), falling back to LKG`);
          usedLkg = true;
          startErr = await core.startTun(fd, lkg, overridesJson);
        }
      }
      if (startErr) {
        this.startupPhase = startErr.includes('parse configJson') ? 'config' : 'core-start';
        throw new Error(startErr);
      }
      this.coreStarted = true;
      if (!usedLkg && activeFile.length > 0) {
        try {
          ProfileStore.markVerified(this.context, activeFile);
        } catch (e) {
          Logger.warn(TAG, `markVerified failed: ${(e as Error).message ?? JSON.stringify(e)}`);
        }
      }
      Logger.info(TAG, 'mihomo core started, TUN handed over');
    } catch (e) {
      const msg = (e as Error).message ?? JSON.stringify(e);
      const encoded = ConnectionFailures.encode(session, ConnectionFailures.classify(this.startupPhase, msg));
      Logger.error(TAG, `startCore failed: ${this.startupPhase}`);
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

  /** 按序释放当前实例：先销毁系统 TUN（原 fd 一次），再停止 Go 内核（复制 fd 一次）。 */
  private releaseCurrentInstance(): Promise<void> {
    if (this.cleanupPending !== null) {
      return this.cleanupPending;
    }
    this.cleanupPending = (async (): Promise<void> => {
      await this.destroyTunOnce();
      if (this.coreInitialized) {
        try {
          await core.stopCore();
          Logger.info(TAG, 'mihomo core stopped');
        } catch (_) {
          Logger.error(TAG, 'stopCore failed');
        } finally {
          this.coreStarted = false;
          this.coreInitialized = false;
        }
      }
      this.starting = null;
    })();
    return this.cleanupPending;
  }

  onDestroy(): void {
    Logger.info(TAG, 'CexingVpnAbility.onDestroy');
    this.stopping = true;
    if (this.startupSession.length > 0 && (this.coreStarted || this.tunFd > 0)) {
      this.writeCleanStop(`${Date.now()}`);
    }
    this.unregisterEnvironmentCallback();
    const watchdog = setTimeout((): void => {
      this.exitExtensionProcess('cleanup_timeout');
    }, DESTROY_WATCHDOG_MS);
    const pendingStartup = this.starting;
    (async (): Promise<void> => {
      await this.releaseCurrentInstance();
      if (pendingStartup !== null) {
        try { await pendingStartup; } catch (_) {}
      }
      // 防止在途 create 在首次 destroy 后才返回，确保迟到 fd 也被关闭一次。
      await this.destroyTunOnce();
    })().then((): void => {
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

  /**
   * 优先读取当前激活快照；损坏时自动回退同一配置的 LKG 快照。
   * 无用户配置时依次读取内置 override.yaml 和最小默认配置。
   */
  private async buildCoreConfig(): Promise<SelectedProfileConfig> {
    try {
      const file = ProfileStore.getActiveFile(this.context);
      if (file.length > 0) {
        const current = ProfileStore.getCurrentContent(this.context, file);
        if (current !== null && current.length > 0) {
          Logger.info(TAG, `config source: active profile, ${current.length} bytes`);
          return { file: file, content: current, isLkg: false };
        }
        const lkg = ProfileStore.getLkgContent(this.context, file);
        if (lkg !== null && lkg.length > 0) {
          Logger.warn(TAG, `config source: LKG fallback for ${file}, ${lkg.length} bytes`);
          return { file: file, content: lkg, isLkg: true };
        }
      }
    } catch (e) {
      Logger.warn(TAG, `config source: active profile read failed: ${JSON.stringify(e)}`);
    }
    try {
      const buf: Uint8Array = await this.context.resourceManager.getRawFileContent('override.yaml');
      if (buf && buf.length > 0) {
        const text: string = util.TextDecoder.create('utf-8').decodeToString(buf);
        Logger.info(TAG, `config source: rawfile override.yaml, ${buf.length} bytes`);
        return { file: '', content: text, isLkg: false };
      }
    } catch (e) {
      Logger.warn(TAG, `config source: rawfile override.yaml read failed: ${JSON.stringify(e)}`);
    }
    const cfg: CoreConfig = {
      'mixed-port': 7890,
      mode: 'rule',
      'log-level': 'info',
      'external-controller': '127.0.0.1:9090',
      ipv6: false,
      'find-process-mode': 'off',
      dns: {
        enable: true,
        listen: '0.0.0.0:1053',
        'enhanced-mode': 'fake-ip',
        'fake-ip-range': '198.18.0.1/16',
        nameserver: ['223.5.5.5', '8.8.8.8'],
        'default-nameserver': ['223.5.5.5', '8.8.8.8']
      },
      tun: {
        stack: 'gvisor',
        address: `${TUN_ADDR}/${TUN_PREFIX}`,
        mtu: TUN_MTU,
        'dns-hijack': ['0.0.0.0:53']
      }
    };
    Logger.info(TAG, 'config source: hardcoded default');
    return { file: '', content: JSON.stringify(cfg), isLkg: false };
  }
}
