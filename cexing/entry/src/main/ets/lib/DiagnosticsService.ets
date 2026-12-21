/* Local support evidence without libentry.so. Reads only host redacted events
 * and authenticated runtime Controller read-only info; offline export never wakes Go. */
import { common, bundleManager } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { CoreApi } from './CoreApi';
import { Settings } from './Settings';
import { VpnController, VpnStatus } from './VpnController';

export type DiagnosticOutcome = 'started' | 'success' | 'failed' | 'skipped' | 'unknown' | 'cancelled';
export type DiagnosticCheckKind = 'controller' | 'dns' | 'connection' | 'delay' | 'bandwidth';
export interface DiagnosticPhase {
  operation: string;
  stage: string;
  outcome: DiagnosticOutcome;
  object?: string;
  reason?: string;
  code?: string;
  durationMs?: number;
}
export interface DiagnosticFailure {
  kind: string;
  code?: string;
  message: string;
  causes?: DiagnosticFailure[];
}
export interface DiagnosticCheckResult {
  kind: DiagnosticCheckKind;
  stage: string;
  outcome: DiagnosticOutcome;
  at: string;
  durationMs: number;
  reason?: string;
  error?: DiagnosticFailure;
  details?: Record<string, Object>;
}
export interface DiagnosticExport {
  json: string;
  path: string;
  fileName: string;
}
interface HostEvent {
  at: string;
  operation: string;
  stage: string;
  outcome: string;
  code?: string;
  reason?: string;
  durationMs?: number;
}
interface HostSnapshot {
  appVersion: string;
  versionCode: number;
  sdkVersion: number;
  osVersion: string;
  deviceType: string;
  abi: string;
  settings: Record<string, Object>;
}

const MAX_HOST_EVENTS = 128;

export namespace DiagnosticsService {
  let initializedDir: string = '';
  let cachedEvents: HostEvent[] = [];
  let cachedSnapshot: HostSnapshot | null = null;

  function journalDir(context: common.Context): string {
    const dir = `${context.filesDir}/diagnostics`;
    if (!fileIo.accessSync(dir)) { fileIo.mkdirSync(dir, true); }
    return dir;
  }

  function journalPath(context: common.Context): string {
    return `${journalDir(context)}/host-events.json`;
  }

  function loadEvents(context: common.Context): HostEvent[] {
    try {
      const p = journalPath(context);
      if (!fileIo.accessSync(p)) { return []; }
      const parsed = JSON.parse(fileIo.readTextSync(p)) as HostEvent[];
      return Array.isArray(parsed) ? parsed.slice(-MAX_HOST_EVENTS) : [];
    } catch (_) { return []; }
  }

  function saveEvents(context: common.Context, events: HostEvent[]): boolean {
    const p = journalPath(context);
    const temp = `${p}.pending`;
    try {
      const file = fileIo.openSync(temp, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try { fileIo.writeSync(file.fd, JSON.stringify(events.slice(-MAX_HOST_EVENTS))); }
      finally { fileIo.closeSync(file); }
      fileIo.moveFileSync(temp, p);
      return true;
    } catch (_) {
      try { if (fileIo.accessSync(temp)) { fileIo.unlinkSync(temp); } } catch (_) {}
      return false;
    }
  }

  export async function initialize(context: common.Context): Promise<boolean> {
    if (initializedDir === context.filesDir) { return true; }
    cachedEvents = loadEvents(context);
    snapshot(context);
    initializedDir = context.filesDir;
    return true;
  }

  export function observe(context: common.Context): () => void {
    const capture = (status: VpnStatus): void => {
      const names = ['disconnected', 'connecting', 'connected', 'disconnecting'];
      const failure = VpnController.getLastStartFailure();
      record(context, {
        operation: 'vpn',
        stage: failure?.phase ?? 'state_observation',
        outcome: failure === null ? 'success' : 'failed',
        reason: names[status] ?? 'unknown',
        code: failure === null || failure.code === 0 ? undefined : `${failure.code}`
      }).catch(() => {});
    };
    initialize(context).then(() => capture(VpnController.status)).catch(() => {});
    VpnController.onChanged(capture);
    return (): void => { VpnController.offChanged(capture); };
  }

  export async function record(context: common.Context, phase: DiagnosticPhase): Promise<boolean> {
    try {
      const events = cachedEvents.length > 0 ? cachedEvents : loadEvents(context);
      const next: HostEvent = {
        at: new Date().toISOString(),
        operation: phase.operation,
        stage: phase.stage,
        outcome: phase.outcome
      };
      if (phase.code !== undefined && /^[0-9a-zA-Z_:\-]{1,64}$/.test(phase.code)) { next.code = phase.code; }
      if (phase.reason !== undefined && /^[0-9a-zA-Z_:\-]{1,64}$/.test(phase.reason)) { next.reason = phase.reason; }
      if (phase.durationMs !== undefined && Number.isFinite(phase.durationMs)) { next.durationMs = phase.durationMs; }
      events.push(next);
      cachedEvents = events.slice(-MAX_HOST_EVENTS);
      return saveEvents(context, cachedEvents);
    } catch (_) { return false; }
  }

  function snapshot(context: common.Context): boolean {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      const settings = Settings.load(context);
      cachedSnapshot = {
        appVersion: info.versionName,
        versionCode: info.versionCode,
        sdkVersion: deviceInfo.sdkApiVersion,
        osVersion: deviceInfo.osFullName,
        deviceType: deviceInfo.deviceType,
        abi: deviceInfo.abiList,
        settings: {
          'keepAlive': settings.keepAlive,
          'ipv6': settings.ipv6,
          'allowLan': settings.allowLan,
          'logToFile': settings.logToFile,
          'autoUpdate': settings.autoUpdate,
          'autoRestore': settings.autoRestore,
          'mixedPort': settings.mixedPort,
          'autoUpdateIntervalHours': settings.autoUpdateIntervalHours,
          'accessMode': settings.accessMode,
          'mode': settings.mode,
          'logLevel': settings.logLevel
        }
      };
      return true;
    } catch (_) { return false; }
  }

  async function readRuntimeControllerVersion(): Promise<Record<string, Object> | null> {
    if (VpnController.status !== VpnStatus.Connected) { return null; }
    const access = CoreApi.getControllerAccess();
    if (access === null) { return null; }
    const request = http.createHttp();
    try {
      const response = await request.request(access.httpBase + '/version', {
        method: http.RequestMethod.GET,
        header: { 'Authorization': `Bearer ${access.secret}` },
        connectTimeout: 2000, readTimeout: 3000
      });
      if (response.responseCode !== 200) { return null; }
      const text = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
      return JSON.parse(text) as Record<string, Object>;
    } catch (_) { return null; }
    finally { request.destroy(); }
  }

  export async function check(context: common.Context, kind: DiagnosticCheckKind,
    proxy: string = ''): Promise<DiagnosticCheckResult> {
    const epoch = VpnController.configurationEpoch();
    const session = VpnController.trafficSession();
    const connected = VpnController.status === VpnStatus.Connected;
    const current = (): boolean => connected && VpnController.status === VpnStatus.Connected &&
      epoch === VpnController.configurationEpoch() && session === VpnController.trafficSession();
    await initialize(context);
    const started = Date.now();
    const result: DiagnosticCheckResult = { kind: kind, stage: 'controller_transport',
      outcome: 'unknown', at: new Date(started).toISOString(), durationMs: 0 };
    if (!current()) {
      result.stage = 'precondition'; result.outcome = connected ? 'cancelled' : 'skipped';
      result.reason = connected ? 'session_changed' : 'not_connected';
      return result;
    }
    if (kind === 'bandwidth') {
      result.stage = 'precondition'; result.outcome = 'skipped';
      result.reason = 'requires_explicit_bandwidth_test';
      await persistCheck(context, result); return result;
    }
    const access = CoreApi.getControllerAccess();
    if (access === null) {
      result.stage = 'controller_credentials'; result.outcome = 'failed';
      result.reason = 'credentials_unavailable';
      await persistCheck(context, result); return result;
    }
    const request = http.createHttp();
    try {
      const response = await request.request(access.httpBase +
        (kind === 'controller' ? '/version' : '/ohos/diagnostics/check'), {
        method: kind === 'controller' ? http.RequestMethod.GET : http.RequestMethod.POST,
        header: { 'Authorization': `Bearer ${access.secret}`, 'Content-Type': 'application/json' },
        extraData: kind === 'controller' ? undefined : JSON.stringify({ kind: kind, proxy: proxy }),
        connectTimeout: 4000, readTimeout: 10000
      });
      if (response.responseCode !== 200) {
        result.stage = response.responseCode === 401 || response.responseCode === 403 ?
          'controller_authorization' : 'controller_http';
        result.outcome = 'failed'; result.error = { kind: 'http_status',
          code: `${response.responseCode}`, message: 'local controller rejected diagnostic request' };
      } else {
        const text = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
        if (kind === 'controller') {
          const version = JSON.parse(text) as Record<string, Object>;
          if (typeof version['version'] !== 'string') { throw new Error('invalid version'); }
          result.stage = 'controller_version'; result.outcome = 'success';
        } else {
          const parsed = JSON.parse(text) as DiagnosticCheckResult;
          if (parsed.kind !== kind || typeof parsed.stage !== 'string' || typeof parsed.at !== 'string' ||
            !['success', 'failed', 'skipped'].includes(parsed.outcome)) { throw new Error('invalid diagnostic result'); }
          result.stage = parsed.stage; result.outcome = parsed.outcome; result.reason = parsed.reason;
          result.error = parsed.error; result.details = parsed.details;
        }
      }
    } catch (error) {
      result.outcome = 'failed';
      const code = (error as DiagnosticFailure).code;
      result.error = { kind: 'platform_transport', code: `${code ?? 'unknown'}`,
        message: 'local controller request failed' };
    } finally { request.destroy(); }
    result.durationMs = Date.now() - started;
    if (!current()) {
      result.stage = 'session_scope'; result.outcome = 'cancelled'; result.reason = 'session_changed';
      result.error = undefined; result.details = undefined; return result;
    }
    await persistCheck(context, result); return result;
  }

  async function persistCheck(context: common.Context, result: DiagnosticCheckResult): Promise<void> {
    const ok = await record(context, { operation: `check_${result.kind}`, stage: result.stage,
      outcome: result.outcome, reason: result.reason,
      code: result.error?.code, durationMs: result.durationMs });
    if (!ok) {
      const details: Record<string, Object> = result.details ?? JSON.parse('{}') as Record<string, Object>;
      details['evidencePersisted'] = false;
      result.details = details;
    }
  }

  export async function exportBundle(context: common.Context): Promise<DiagnosticExport> {
    await initialize(context);
    snapshot(context);
    const runtimeVersion = await readRuntimeControllerVersion();
    const emptyEnv: Record<string, Object> = {};
    const offlineRuntime: Record<string, Object> = { 'status': 'offline_or_unavailable' };
    const bundle: Record<string, Object> = {
      'schema': 'cexing-support-bundle/1',
      'exportedAt': new Date().toISOString(),
      'environment': cachedSnapshot ?? emptyEnv,
      'events': cachedEvents,
      'runtime': runtimeVersion ?? offlineRuntime
    };
    const json = JSON.stringify(bundle, null, 2);
    const path = `${context.cacheDir}/cexing-support.json`;
    const temp = `${path}.pending`;
    const file = fileIo.openSync(temp, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try { fileIo.writeSync(file.fd, json); } finally { fileIo.closeSync(file); }
    fileIo.moveFileSync(temp, path);
    return { json: json, path: path, fileName: 'cexing-support.json' };
  }
}
