/*
 * ManagedRouting.ets - Smart 托管分流协议序列化与串行配置事务
 * 激活、订阅更新、AI 出口修改与热重载统一经此队列提交：
 * 只有内核确认应用（或超时后按会话+配置身份核实）才提交偏好、激活状态与 LKG。
 */
import { common } from '@kit.AbilityKit';
import { CoreApi, ConfigApplyResult } from './CoreApi';
import { ProfileStore, ProfileRoutingConfig, AiPolicy } from './ProfileStore';
import { AppSettings, Settings } from './Settings';
import { Logger } from './Logger';

const TAG = 'managedRouting';

export interface StartupOverridesPayload {
  mixedPort: number;
  logLevel: string;
  allowLan: boolean;
  mode: string;
  logToFile: boolean;
  aiPolicy: AiPolicy;
  directDns: string[];
  ipv6?: boolean;
}

export interface ReloadOverridesPayload {
  mode: string;
  logLevel: string;
  logToFile: boolean;
  aiPolicy: AiPolicy;
  directDns: string[];
}

export interface ManagedUpdateResult {
  outcome: ConfigApplyResult;
}

export namespace ManagedRouting {
  let queue: Promise<void> = Promise.resolve();
  let stateProvider: (() => number) | null = null;

  /** VpnController binds its live status once at module init; avoids a circular import. */
  export function bindVpnState(provider: () => number): void {
    stateProvider = provider;
  }

  function enqueue<T>(task: () => Promise<T>): Promise<T> {
    const run = queue.then(task, task);
    queue = run.then((): void => {}, (): void => {});
    return run;
  }

  export function normalizeDirectDnsList(list: string[] | undefined): string[] {
    if (!Array.isArray(list)) { return []; }
    const out: string[] = [];
    for (const item of list) {
      if (typeof item === 'string') {
        const trimmed = item.trim();
        if (trimmed.length > 0 && out.indexOf(trimmed) < 0) {
          out.push(trimmed);
        }
      }
    }
    return out;
  }

  function cloneAiPolicy(policy: AiPolicy): AiPolicy {
    return JSON.parse(JSON.stringify(policy)) as AiPolicy;
  }

  function buildCommonOverrides(settings: AppSettings, routing: ProfileRoutingConfig): ReloadOverridesPayload {
    return {
      mode: settings.mode,
      logLevel: settings.logLevel,
      logToFile: settings.logToFile,
      aiPolicy: cloneAiPolicy(routing.aiPolicy),
      directDns: normalizeDirectDnsList(settings.directDns)
    };
  }

  /** Build HOST_SETTINGS JSON payload sent from UI process to CexingVpnAbility on explicit start. */
  export function buildStartupHostSettings(settings: AppSettings, routing: ProfileRoutingConfig): string {
    const common = buildCommonOverrides(settings, routing);
    const payload: StartupOverridesPayload = {
      mixedPort: settings.mixedPort,
      logLevel: common.logLevel,
      allowLan: settings.allowLan,
      mode: common.mode,
      logToFile: common.logToFile,
      aiPolicy: common.aiPolicy,
      directDns: common.directDns
    };
    return JSON.stringify(payload);
  }

  /**
   * Build overrides JSON for hot reload (PUT /configs payload).
   * Deliberately omits allowLan and mixedPort so Go preserves host-confirmed
   * startup values; the same exact string is used for config identity.
   */
  export function buildReloadOverrides(settings: AppSettings, routing: ProfileRoutingConfig): string {
    const payload: ReloadOverridesPayload = buildCommonOverrides(settings, routing);
    return JSON.stringify(payload);
  }

  function vpnStatus(): number {
    if (stateProvider !== null) {
      try { return stateProvider(); } catch (_) {}
    }
    return -1;
  }

  async function online(): Promise<boolean> {
    const status = vpnStatus();
    if (status >= 0) { return status === 2; }
    return (await CoreApi.getSessionState()).status === 'active';
  }

  /** Apply a candidate with a required matching active session; verify timeouts by digest. */
  async function applyOnline(content: string, overrides: string): Promise<ConfigApplyResult> {
    const state = await CoreApi.getSessionState();
    if (state.status !== 'active') {
      return state.status === 'inactive' ? 'rejected' : 'unknown';
    }
    const digest = await CoreApi.configurationIdentity(content, overrides);
    const result = await CoreApi.applyConfigText(content, state.session, overrides);
    if (result !== 'unknown') { return result; }
    const after = await CoreApi.getSessionState();
    if (after.status === 'active' && after.session === state.session) {
      return after.configDigest === digest ? 'applied' : 'rejected';
    }
    return 'unknown';
  }

  function markEpoch(): void {
    AppStorage.setOrCreate('managedStatusEpoch', Date.now());
  }

  function activeSessionReady(): boolean {
    return vpnStatus() === 2;
  }

  /**
   * Activate a profile. While connected, the target snapshot must be applied by
   * Go before it becomes active; offline activation only records selection.
   */
  export function activateProfile(context: common.Context, file: string): Promise<ConfigApplyResult> {
    return enqueue(async (): Promise<ConfigApplyResult> => {
      if (file.length === 0) { return 'rejected'; }
      if (!(await online())) {
        const status = vpnStatus();
        if (status === 1 || status === 3) { return 'rejected'; }
        ProfileStore.setActive(context, file);
        return 'applied';
      }
      const content = ProfileStore.getCurrentContent(context, file);
      if (content === null || content.length === 0) { return 'rejected'; }
      const routing = ProfileStore.getProfileRouting(context, file);
      const overrides = buildReloadOverrides(Settings.load(context), routing);
      const outcome = await applyOnline(content, overrides);
      if (outcome !== 'applied') {
        Logger.warn(TAG, `profile activation reload ${outcome} for ${file}`);
        return outcome;
      }
      ProfileStore.setActive(context, file);
      ProfileStore.markVerifiedContent(context, file, content);
      markEpoch();
      return 'applied';
    });
  }

  /** Explicitly reload the active profile (or target file when still active). */
  export function reloadActiveProfile(context: common.Context, targetFile?: string): Promise<boolean> {
    return enqueue(async (): Promise<boolean> => {
      const active = ProfileStore.getActiveFile(context);
      const file = targetFile !== undefined && targetFile.length > 0 ? targetFile : active;
      if (file.length === 0 || file !== active || !activeSessionReady()) { return false; }
      const content = ProfileStore.getCurrentContent(context, file);
      if (content === null || content.length === 0) { return false; }
      const routing = ProfileStore.getProfileRouting(context, file);
      const overrides = buildReloadOverrides(Settings.load(context), routing);
      const outcome = await applyOnline(content, overrides);
      if (outcome !== 'applied') {
        Logger.warn(TAG, `hot reload ${outcome} for ${file}`);
        return false;
      }
      ProfileStore.markVerifiedContent(context, file, content);
      markEpoch();
      return true;
    });
  }

  /** Persist AI egress only after the reloaded runtime configuration is confirmed. */
  export function updateAiPolicy(context: common.Context, file: string,
    policy: AiPolicy): Promise<ConfigApplyResult> {
    return enqueue(async (): Promise<ConfigApplyResult> => {
      if (file.length === 0) { return 'rejected'; }
      if (!(await online())) {
        const status = vpnStatus();
        if (status === 1 || status === 3) { return 'rejected'; }
        ProfileStore.updateProfileRouting(context, file, { aiPolicy: policy });
        return 'applied';
      }
      const content = ProfileStore.getCurrentContent(context, file);
      if (content === null || content.length === 0) { return 'rejected'; }
      const candidate: ProfileRoutingConfig = { aiPolicy: cloneAiPolicy(policy) };
      const overrides = buildReloadOverrides(Settings.load(context), candidate);
      const outcome = await applyOnline(content, overrides);
      if (outcome !== 'applied') {
        Logger.warn(TAG, `AI policy reload ${outcome} for ${file}`);
        return outcome;
      }
      ProfileStore.updateProfileRouting(context, file, { aiPolicy: policy });
      ProfileStore.markVerifiedContent(context, file, content);
      markEpoch();
      return 'applied';
    });
  }

  /**
   * Download and apply a subscription update transactionally. The downloaded
   * snapshot replaces current only after Go confirms it; rejected/unknown keeps
   * current, LKG and activation untouched. allowOfflineCommit=false is used by
   * the automatic updater so a disconnected result never commits unverified content.
   */
  export function updateProfileFromOrigin(context: common.Context, file: string,
    current?: () => boolean, allowOfflineCommit: boolean = true): Promise<ConfigApplyResult> {
    return enqueue(async (): Promise<ConfigApplyResult> => {
      const guard = (): boolean => current === undefined || current();
      if (file.length === 0 || !guard()) { return 'rejected'; }
      const isOnline = await online();
      if (!isOnline && !allowOfflineCommit) { return 'rejected'; }
      const downloaded = await ProfileStore.downloadFromOrigin(context, file);
      if (!guard()) { return 'rejected'; }
      const active = ProfileStore.getActiveFile(context);
      if (!isOnline) {
        ProfileStore.commitDownloaded(context, file, downloaded);
        return 'applied';
      }
      if (active !== file) {
        ProfileStore.commitDownloaded(context, file, downloaded);
        return 'applied';
      }
      const base = ProfileStore.getCurrentContent(context, file);
      if (base === null || base.length === 0) { return 'rejected'; }
      const routing = ProfileStore.getProfileRouting(context, file);
      const overrides = buildReloadOverrides(Settings.load(context), routing);
      const outcome = await applyOnline(downloaded.content, overrides);
      if (outcome !== 'applied') {
        Logger.warn(TAG, `subscription reload ${outcome} for ${file}; keeping current snapshot`);
        return outcome;
      }
      if (!ProfileStore.commitVerifiedCandidate(context, file, downloaded, base)) {
        Logger.warn(TAG, `late subscription result ignored for ${file}; current content changed`);
        return 'rejected';
      }
      markEpoch();
      return 'applied';
    });
  }
}
