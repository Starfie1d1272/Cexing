/*
 * ManagedRouting.ets - Wave 2B 托管分流协议序列化、热重载与自动判定锁定
 * 统一构造 startup HOST_SETTINGS / overridesJson 与 PUT /configs?force=true 的 overrides 字段，
 * 确保 VpnController、CexingVpnAbility、AutoUpdater 与 UI 共享同一协议契约。
 */
import { common } from '@kit.AbilityKit';
import { CoreApi, ManagedStatus } from './CoreApi';
import { ProfileStore, ProfileRoutingConfig, ProfileStrategy, AiPolicy } from './ProfileStore';
import { AppSettings, Settings } from './Settings';
import { Logger } from './Logger';

const TAG = 'managedRouting';

export interface StartupOverridesPayload {
  mixedPort: number;
  logLevel: string;
  allowLan: boolean;
  mode: string;
  logToFile: boolean;
  strategy: ProfileStrategy;
  aiPolicy: AiPolicy;
  manualOnlyProxies: string[];
  directDns: string[];
}

export interface ReloadOverridesPayload {
  mode: string;
  logLevel: string;
  logToFile: boolean;
  strategy: ProfileStrategy;
  aiPolicy: AiPolicy;
  manualOnlyProxies: string[];
  directDns: string[];
}

export namespace ManagedRouting {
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

  /** Build HOST_SETTINGS JSON payload sent from UI process to CexingVpnAbility on explicit start. */
  export function buildStartupHostSettings(settings: AppSettings, routing: ProfileRoutingConfig): string {
    const payload: StartupOverridesPayload = {
      mixedPort: settings.mixedPort,
      logLevel: settings.logLevel,
      allowLan: settings.allowLan,
      mode: settings.mode,
      logToFile: settings.logToFile,
      strategy: routing.strategy,
      aiPolicy: routing.aiPolicy,
      manualOnlyProxies: routing.manualOnlyProxies.slice(),
      directDns: normalizeDirectDnsList(settings.directDns)
    };
    return JSON.stringify(payload);
  }

  /**
   * Build overrides JSON for hot reload (PUT /configs?force=true).
   * Deliberately omits allowLan and mixedPort so Go preserves the host-confirmed
   * startup values and never rejects the reload with 400.
   */
  export function buildReloadOverrides(settings: AppSettings, routing: ProfileRoutingConfig): string {
    const payload: ReloadOverridesPayload = {
      mode: settings.mode,
      logLevel: settings.logLevel,
      logToFile: settings.logToFile,
      strategy: routing.strategy,
      aiPolicy: routing.aiPolicy,
      manualOnlyProxies: routing.manualOnlyProxies.slice(),
      directDns: normalizeDirectDnsList(settings.directDns)
    };
    return JSON.stringify(payload);
  }

  /**
   * When active profile strategy is 'auto', query Go's GET /ohos/managed-status and
   * lock the profile record to 'smart' or 'original' so future updates do not re-judge it.
   */
  export async function lockAutoStrategyIfNeeded(context: common.Context, file: string): Promise<ManagedStatus | null> {
    const status = await CoreApi.getManagedStatus();
    if (status === null) {
      return null;
    }
    if (file.length > 0) {
      try {
        const routing = ProfileStore.getProfileRouting(context, file);
        if (routing.strategy === 'auto') {
          ProfileStore.lockResolvedStrategy(context, file, status.strategy);
        }
      } catch (e) {
        Logger.warn(TAG, `lockAutoStrategy failed: ${(e as Error).message ?? ''}`);
      }
    }
    return status;
  }

  /**
   * Hot-reload the active profile with its current routing config and Settings.directDns.
   * Only marks the profile verified when Go confirms 'applied'.
   * On 'rejected' or 'unknown', keeps the running kernel state untouched and returns false.
   */
  export async function reloadActiveProfile(context: common.Context, targetFile?: string): Promise<boolean> {
    const file = targetFile !== undefined && targetFile.length > 0
      ? targetFile
      : ProfileStore.getActiveFile(context);
    if (file.length === 0) {
      return false;
    }
    const content = ProfileStore.getCurrentContent(context, file);
    if (content === null || content.length === 0) {
      return false;
    }
    const settings = Settings.load(context);
    const routing = ProfileStore.getProfileRouting(context, file);
    const overrides = buildReloadOverrides(settings, routing);
    const session = (await CoreApi.getControllerSession()) ?? undefined;
    const result = await CoreApi.applyConfigText(content, session, overrides);
    if (result !== 'applied') {
      Logger.warn(TAG, `hot reload did not apply (${result}) for ${file}`);
      return false;
    }
    try {
      ProfileStore.markVerified(context, file);
    } catch (e) {
      Logger.warn(TAG, `markVerified after reload failed: ${(e as Error).message ?? ''}`);
    }
    if (routing.strategy === 'auto') {
      await lockAutoStrategyIfNeeded(context, file);
    }
    return true;
  }
}
