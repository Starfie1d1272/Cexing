/*
 * ManagedRouting.ets - Smart 托管分流协议序列化与串行配置事务
 * 激活、订阅更新、AI 出口修改与热重载统一经此队列提交：
 * 只有内核确认应用（并复核会话、修订号与配置摘要）才提交快照索引、偏好与激活状态。
 * 落盘失败或结果不明时用最近已保存快照做一次带修订号的恢复 PUT，失败则由宿主
 * 通过现有启停入口做一次受控重连。
 */
import { common } from '@kit.AbilityKit';
import { CoreApi, ConfigApplyResult, CoreSessionState } from './CoreApi';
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
  ipv6: boolean;
  aiPolicy: AiPolicy;
  directDns: string[];
}

export interface ReloadOverridesPayload {
  mode: string;
  logLevel: string;
  logToFile: boolean;
  aiPolicy: AiPolicy;
  directDns: string[];
}

interface ApplyMode {
  kind: 'online' | 'offline' | 'busy' | 'unknown';
  state?: CoreSessionState;
}

export namespace ManagedRouting {
  let queue: Promise<void> = Promise.resolve();
  let stateProvider: (() => number) | null = null;
  let reconnectHandler: ((context: common.Context) => Promise<void> | void) | null = null;

  /** VpnController binds its live status once at module init; avoids a circular import. */
  export function bindVpnState(provider: () => number): void {
    stateProvider = provider;
  }

  /** Bind the existing VPN start/stop entry for a controlled single reconnect. */
  export function bindReconnect(handler: (context: common.Context) => Promise<void> | void): void {
    reconnectHandler = handler;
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
      ipv6: settings.ipv6,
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

  async function resolveMode(): Promise<ApplyMode> {
    const status = vpnStatus();
    if (status === 1 || status === 3) { return { kind: 'busy' }; }
    if (status === 0) { return { kind: 'offline' }; }
    const state = await CoreApi.getSessionState();
    if (state.status === 'active' && (status === 2 || status < 0)) {
      return { kind: 'online', state: state };
    }
    if (status === 2) { return { kind: 'unknown' }; }
    return { kind: 'offline' };
  }

  /** Apply a candidate with matching session/revision; confirm by re-reading session and digest. */
  async function applyOnline(content: string, overrides: string, state: CoreSessionState): Promise<ConfigApplyResult> {
    const digest = await CoreApi.configurationIdentity(content, overrides);
    const result = await CoreApi.applyConfigText(content, state.session, state.configRevision, overrides);
    if (result === 'rejected') { return 'rejected'; }
    const after = await CoreApi.getSessionState();
    if (after.status === 'active' && after.session === state.session &&
      after.configRevision === state.configRevision + 1 && after.configDigest === digest) {
      return 'applied';
    }
    return 'unknown';
  }

  async function recoverSaved(content: string, overrides: string): Promise<boolean> {
    try {
      const state = await CoreApi.getSessionState();
      if (state.status !== 'active') { return false; }
      const result = await applyOnline(content, overrides, state);
      return result === 'applied';
    } catch (_) {
      return false;
    }
  }

  async function triggerReconnect(context: common.Context): Promise<void> {
    const handler = reconnectHandler;
    if (handler === null) { return; }
    try {
      await handler(context);
    } catch (_) {
      Logger.warn(TAG, 'controlled reconnect failed');
    }
  }

  /** Recover runtime to the last saved snapshot; fall back to a controlled reconnect. */
  async function settleUnknown(context: common.Context, savedContent: string,
    savedOverrides: string): Promise<ConfigApplyResult> {
    if (savedContent.length > 0) {
      if (await recoverSaved(savedContent, savedOverrides)) { return 'rejected'; }
    }
    await triggerReconnect(context);
    return 'unknown';
  }

  function markEpoch(): void {
    AppStorage.setOrCreate('managedStatusEpoch', Date.now());
  }

  /**
   * Activate a profile. While connected, the target snapshot must be applied by
   * Go before it becomes active; offline activation only records selection.
   */
  export function activateProfile(context: common.Context, file: string): Promise<ConfigApplyResult> {
    return enqueue(async (): Promise<ConfigApplyResult> => {
      if (file.length === 0) { return 'rejected'; }
      const mode = await resolveMode();
      if (mode.kind === 'busy') { return 'rejected'; }
      if (mode.kind === 'unknown') { return 'unknown'; }
      if (mode.kind === 'offline') {
        ProfileStore.setActive(context, file);
        return 'applied';
      }
      const state = mode.state as CoreSessionState;
      const refs = ProfileStore.getSnapshotRefs(context, file);
      const content = ProfileStore.getSnapshotContent(context, refs.currentId);
      if (content === null || content.length === 0) { return 'rejected'; }
      const routing = ProfileStore.getProfileRouting(context, file);
      const overrides = buildReloadOverrides(Settings.load(context), routing);

      const previous = ProfileStore.getActiveFile(context);
      let savedContent = '';
      let savedOverrides = '';
      if (previous.length > 0) {
        const prevRefs = ProfileStore.getSnapshotRefs(context, previous);
        savedContent = ProfileStore.getSnapshotContent(context, prevRefs.currentId) ?? '';
        savedOverrides = buildReloadOverrides(Settings.load(context), ProfileStore.getProfileRouting(context, previous));
      }

      const outcome = await applyOnline(content, overrides, state);
      if (outcome === 'rejected') {
        Logger.warn(TAG, `profile activation reload rejected for ${file}`);
        return 'rejected';
      }
      if (outcome === 'unknown') {
        Logger.warn(TAG, `profile activation reload unknown for ${file}`);
        return settleUnknown(context, savedContent, savedOverrides);
      }
      try {
        ProfileStore.setActive(context, file);
        ProfileStore.markVerifiedContent(context, file, refs.currentId);
        markEpoch();
        return 'applied';
      } catch (_) {
        Logger.warn(TAG, `profile activation commit failed for ${file}`);
        return settleUnknown(context, savedContent, savedOverrides);
      }
    });
  }

  /** Persist AI egress only after the reloaded runtime configuration is confirmed. */
  export function updateAiPolicy(context: common.Context, file: string,
    policy: AiPolicy): Promise<ConfigApplyResult> {
    return enqueue(async (): Promise<ConfigApplyResult> => {
      if (file.length === 0) { return 'rejected'; }
      const mode = await resolveMode();
      if (mode.kind === 'busy') { return 'rejected'; }
      if (mode.kind === 'unknown') { return 'unknown'; }
      if (mode.kind === 'offline') {
        ProfileStore.updateProfileRouting(context, file, { aiPolicy: policy });
        return 'applied';
      }
      const state = mode.state as CoreSessionState;
      const refs = ProfileStore.getSnapshotRefs(context, file);
      const content = ProfileStore.getSnapshotContent(context, refs.currentId);
      if (content === null || content.length === 0) { return 'rejected'; }
      const settings = Settings.load(context);
      const savedOverrides = buildReloadOverrides(settings, ProfileStore.getProfileRouting(context, file));
      const candidate: ProfileRoutingConfig = { aiPolicy: cloneAiPolicy(policy) };
      const overrides = buildReloadOverrides(settings, candidate);
      const outcome = await applyOnline(content, overrides, state);
      if (outcome === 'rejected') {
        Logger.warn(TAG, `AI policy reload rejected for ${file}`);
        return 'rejected';
      }
      if (outcome === 'unknown') {
        Logger.warn(TAG, `AI policy reload unknown for ${file}`);
        return settleUnknown(context, content, savedOverrides);
      }
      try {
        ProfileStore.updateProfileRouting(context, file, { aiPolicy: policy });
        ProfileStore.markVerifiedContent(context, file, refs.currentId);
        markEpoch();
        return 'applied';
      } catch (_) {
        Logger.warn(TAG, `AI policy commit failed for ${file}`);
        return settleUnknown(context, content, savedOverrides);
      }
    });
  }

  /** Delete a profile through the shared configuration queue. */
  export function deleteProfile(context: common.Context, file: string): Promise<boolean> {
    return enqueue(async (): Promise<boolean> => {
      if (file.length === 0) { return false; }
      const status = vpnStatus();
      if (ProfileStore.getActiveFile(context) === file && (status === 1 || status === 2 || status === 3)) {
        return false;
      }
      await ProfileStore.deleteProfile(context, file);
      return true;
    });
  }

  /** Rename only the display name through the shared configuration queue. */
  export function renameProfile(context: common.Context, file: string, newName: string): Promise<string> {
    return enqueue(async (): Promise<string> => {
      const id = ProfileStore.renameProfile(context, file, newName);
      const profiles = ProfileStore.list(context);
      for (const meta of profiles) {
        if (meta.file === id) { return meta.name; }
      }
      return newName.trim().replace(/\.(yaml|yml)$/i, '');
    });
  }

  /**
   * Download and apply a subscription update transactionally. Download happens
   * outside the queue; once queued, source identity, active profile, VPN session
   * and snapshot baseline are re-read before an online or offline commit.
   */
  export async function updateProfileFromOrigin(context: common.Context, file: string,
    current?: () => boolean, allowOfflineCommit: boolean = true): Promise<ConfigApplyResult> {
    const guard = (): boolean => current === undefined || current();
    if (file.length === 0 || !guard()) { return 'rejected'; }
    const origin = ProfileStore.getOrigin(context, file);
    if (origin.length === 0) {
      throw new Error('该配置无订阅来源（本地导入）');
    }
    const downloaded = await ProfileStore.downloadFromOrigin(context, file);
    if (!guard()) { return 'rejected'; }
    return enqueue(async (): Promise<ConfigApplyResult> => {
      if (!guard()) { return 'rejected'; }
      if (ProfileStore.getOrigin(context, file) !== origin) { return 'rejected'; }
      const mode = await resolveMode();
      if (mode.kind === 'busy') { return 'rejected'; }
      if (mode.kind === 'unknown') { return 'unknown'; }
      const active = ProfileStore.getActiveFile(context);
      if (mode.kind === 'offline') {
        if (!allowOfflineCommit) { return 'rejected'; }
        try {
          ProfileStore.commitDownloaded(context, file, downloaded);
        } catch (_) {
          return 'rejected';
        }
        return 'applied';
      }
      if (active !== file) {
        try {
          ProfileStore.commitDownloaded(context, file, downloaded);
        } catch (_) {
          return 'rejected';
        }
        return 'applied';
      }
      const state = mode.state as CoreSessionState;
      const refs = ProfileStore.getSnapshotRefs(context, file);
      const base = ProfileStore.getSnapshotContent(context, refs.currentId);
      if (base === null || base.length === 0 || refs.currentId.length === 0) { return 'rejected'; }
      const routing = ProfileStore.getProfileRouting(context, file);
      const overrides = buildReloadOverrides(Settings.load(context), routing);
      const outcome = await applyOnline(downloaded.content, overrides, state);
      if (outcome === 'rejected') {
        Logger.warn(TAG, `subscription reload rejected for ${file}; keeping current snapshot`);
        return 'rejected';
      }
      if (outcome === 'unknown') {
        Logger.warn(TAG, `subscription reload unknown for ${file}; restoring saved snapshot`);
        return settleUnknown(context, base, overrides);
      }
      try {
        if (!ProfileStore.commitVerifiedCandidate(context, file, downloaded, refs.currentId)) {
          Logger.warn(TAG, `late subscription result ignored for ${file}; restoring saved snapshot`);
          return settleUnknown(context, base, overrides);
        }
        markEpoch();
        return 'applied';
      } catch (_) {
        Logger.warn(TAG, `subscription commit failed for ${file}; restoring saved snapshot`);
        return settleUnknown(context, base, overrides);
      }
    });
  }
}
