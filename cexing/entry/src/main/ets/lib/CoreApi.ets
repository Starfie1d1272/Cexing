/*
 * CoreApi.ets - mihomo REST 控制面客户端（主进程 -> :vpn 进程 127.0.0.1:9090）
 * REST 用 http 模块；/traffic 与 /logs 是流式端点，用 WebSocket 订阅。
 * 所有方法失败返回 null/空，不抛异常（VPN 未启动时内核不在）。
 */
import { http, webSocket } from '@kit.NetworkKit';
import { Logger } from './Logger';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { application, common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';

const TAG = 'coreApi';
const BASE = 'http://127.0.0.1:9090';
const WS_BASE = 'ws://127.0.0.1:9090';
const TIMEOUT = 8000;
const SECRET_FILE = 'controller-security/secret';

/** Sensitive in-memory access for the local panel; never persist or navigate with secret. */
export interface ControllerAccess {
  httpBase: string;
  wsBase: string;
  secret: string;
}

export interface ControllerUiStatus {
  available: boolean;
  error: string;
}

export type ManagedAiStatus = 'auto' | 'fixed' | 'paused' | 'needs_selection' | 'not_applicable';

export interface ManagedStatus {
  aiStatus: ManagedAiStatus;
  proxies: string[];
}

export interface DelayHistory {
  time: string;
  delay: number;
}

export interface ProxyInfo {
  name: string;
  type: string;
  now: string;
  all: string[];
  history: DelayHistory[];
  udp: boolean;
}

export interface ProxiesResp {
  proxies: Record<string, ProxyInfo>;
}

export interface ConfigsResp {
  mode: string;
  'mixed-port': number;
  'allow-lan': boolean;
  'log-level': string;
}

export type ConfigApplyResult = 'applied' | 'rejected' | 'unknown';
export type CoreSessionStatus = 'unreachable' | 'inactive' | 'active';

export interface CoreSessionState {
  status: CoreSessionStatus;
  session: string;
  configDigest: string;
  configRevision: number;
}

interface HttpResult {
  kind: 'ok' | 'rejected' | 'transport';
  code: number;
  text: string;
}

interface ConfigApplyBody {
  payload: string;
  expectedSession: string;
  expectedRevision: number;
  overrides?: string;
}

export interface TrafficMsg {
  up: number;
  down: number;
  session?: string;
}

export namespace CoreApi {
  let filesDir: string = '';

  export function bindContext(context: common.Context): void {
    filesDir = context.filesDir;
  }

  /** Read on each connection, including cold UI-process recovery. Never generate here. */
  export function getControllerAccess(): ControllerAccess | null {
    try {
      if (filesDir.length === 0) {
        filesDir = application.getApplicationContext().createModuleContext('entry').filesDir;
      }
      const secret = fileIo.readTextSync(`${filesDir}/${SECRET_FILE}`);
      if (!/^[0-9a-f]{64}$/.test(secret)) {
        return null;
      }
      return { httpBase: BASE, wsBase: WS_BASE, secret: secret };
    } catch (e) {
      return null; // Missing/corrupt credential must never fall back to anonymous HTTP.
    }
  }


  async function send(method: http.RequestMethod, path: string, body?: string | ArrayBuffer,
    contentType: string = 'application/json'): Promise<HttpResult> {
    const access = getControllerAccess();
    if (access === null) {
      return { kind: 'transport', code: 0, text: '' };
    }
    const req = http.createHttp();
    try {
      const resp = await req.request(BASE + path, {
        method: method,
        header: { 'Content-Type': contentType, 'Authorization': `Bearer ${access.secret}` },
        extraData: body,
        connectTimeout: TIMEOUT,
        readTimeout: TIMEOUT
      });
      const text = typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result ?? '');
      if (resp.responseCode >= 200 && resp.responseCode < 300) {
        return { kind: 'ok', code: resp.responseCode, text: text };
      }
      Logger.warn(TAG, `${method} request rejected (${resp.responseCode})`);
      return { kind: 'rejected', code: resp.responseCode, text: text };
    } catch (_) {
      Logger.warn(TAG, `${method} request failed`);
      return { kind: 'transport', code: 0, text: '' };
    } finally {
      req.destroy();
    }
  }

  async function request(method: http.RequestMethod, path: string, body?: string | ArrayBuffer,
    contentType: string = 'application/json'): Promise<string | null> {
    const result = await send(method, path, body, contentType);
    return result.kind === 'ok' ? result.text : null;
  }

  /** Startup UI degradation report; API readiness is independent of this status. */
  export async function getControllerUiStatus(): Promise<ControllerUiStatus | null> {
    const result = await request(http.RequestMethod.GET, '/ohos/ui-status');
    if (result === null) {
      return null;
    }
    try {
      return JSON.parse(result) as ControllerUiStatus;
    } catch (e) {
      return null;
    }
  }

  /** Authenticated session authority: active only after config applied and gVisor TUN created. */
  export async function getSessionState(): Promise<CoreSessionState> {
    const result = await send(http.RequestMethod.GET, '/ohos/session');
    if (result.kind !== 'ok') {
      return { status: 'unreachable', session: '', configDigest: '', configRevision: 0 };
    }
    try {
      const parsed = JSON.parse(result.text) as Record<string, Object>;
      if (parsed['active'] === false) {
        return { status: 'inactive', session: '', configDigest: '', configRevision: 0 };
      }
      const session = parsed['session'];
      const digest = parsed['configDigest'];
      const revision = parsed['configRevision'];
      if (parsed['active'] === true && typeof session === 'string' && /^[0-9a-f]{32}$/.test(session) &&
        typeof digest === 'string' && /^[0-9a-f]{64}$/.test(digest) &&
        typeof revision === 'number' && Number.isInteger(revision) && revision >= 0) {
        return { status: 'active', session: session, configDigest: digest, configRevision: revision };
      }
    } catch (_) {}
    return { status: 'unreachable', session: '', configDigest: '', configRevision: 0 };
  }

  export async function configurationIdentity(content: string, overrides: string): Promise<string> {
    const bytes = util.TextEncoder.create('utf-8').encodeInto(content + '\n--cexing-overrides--\n' + overrides);
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: bytes });
    const digest = await md.digest();
    return Array.from(digest.data).map((b: number) => b.toString(16).padStart(2, '0')).join('');
  }

  /** 请求内核在低内存信号下立即归还空闲堆内存（内核侧 10s 节流）。 */
  export async function freeMemory(): Promise<boolean> {
    return (await request(http.RequestMethod.POST, '/ohos/memory/free')) !== null;
  }

  export async function getConfigs(): Promise<ConfigsResp | null> {
    const s = await request(http.RequestMethod.GET, '/configs');
    if (s === null) {
      return null;
    }
    try {
      return JSON.parse(s) as ConfigsResp;
    } catch (e) {
      return null;
    }
  }

  export async function patchMode(mode: string): Promise<boolean> {
    // PATCH 枚举成员 API 26 才加入，低版本系统运行时为 undefined 会退化成 GET；
    // HTTP 方法本质是报文字符串，直接传字面量即可（mihomo REST 正常处理 PATCH）
    const s = await request('PATCH' as http.RequestMethod, '/configs', JSON.stringify({ mode: mode }));
    return s !== null;
  }

  export async function getProxies(): Promise<Record<string, ProxyInfo> | null> {
    const s = await request(http.RequestMethod.GET, '/proxies');
    if (s === null) {
      return null;
    }
    try {
      return (JSON.parse(s) as ProxiesResp).proxies;
    } catch (e) {
      return null;
    }
  }

  /**
   * 单次 REST 取累计流量。
   * 注意：/traffic 是无限流式端点（mihomo 每 1s tick 持续输出，REST 单次请求永不结束），
   * 故通过轻量级 /ohos/traffic-total 直接读取内核原子累计值，避免全连接列表序列化开销。
   */
  export async function getTraffic(): Promise<TrafficMsg | null> {
    const s = await request(http.RequestMethod.GET, '/ohos/traffic-total');
    if (s === null) {
      return null;
    }
    try {
      const r = JSON.parse(s) as Record<string, Object>;
      const upload = r['uploadTotal'];
      const download = r['downloadTotal'];
      const session = r['session'];
      if (typeof upload !== 'number' || typeof download !== 'number') { return null; }
      const t: TrafficMsg = {
        up: upload,
        down: download,
        session: typeof session === 'string' ? session : ''
      };
      return validTraffic(t) ? t : null;
    } catch (e) {
      return null;
    }
  }

  /** A transport failure cannot establish whether the core accepted the request. */
  export async function applyConfigText(content: string, expectedSession: string,
    expectedRevision: number, overrides?: string): Promise<ConfigApplyResult> {
    if (!/^[0-9a-f]{32}$/.test(expectedSession) ||
      !Number.isInteger(expectedRevision) || expectedRevision < 0) { return 'rejected'; }
    const body: ConfigApplyBody = {
      payload: content,
      expectedSession: expectedSession,
      expectedRevision: expectedRevision
    };
    if (overrides !== undefined) { body.overrides = overrides; }
    const result = await send(http.RequestMethod.PUT, '/configs', JSON.stringify(body));
    if (result.kind === 'ok') { return 'applied'; }
    if (result.kind === 'rejected') { return 'rejected'; }
    return 'unknown';
  }

  /** Read-only managed routing snapshot from Go (GET /ohos/managed-status). */
  export async function getManagedStatus(): Promise<ManagedStatus | null> {
    const result = await request(http.RequestMethod.GET, '/ohos/managed-status');
    if (result === null) { return null; }
    try {
      const parsed = JSON.parse(result) as Record<string, Object>;
      const aiStatus = parsed['aiStatus'];
      if (aiStatus !== 'auto' && aiStatus !== 'fixed' && aiStatus !== 'paused' &&
        aiStatus !== 'needs_selection' && aiStatus !== 'not_applicable') {
        return null;
      }
      const proxiesRaw = parsed['proxies'];
      const proxies: string[] = Array.isArray(proxiesRaw)
        ? (proxiesRaw as Object[]).filter((item: Object): boolean => typeof item === 'string').map((item: Object): string => item as string)
        : [];
      return {
        aiStatus: aiStatus as ManagedAiStatus,
        proxies: proxies
      };
    } catch (_) { return null; }
  }

  /**
   * 原生页面只消费可见的 /traffic 流；面板在 ArkWeb 内自管连接。
   * 服务端仅写文本帧、从不读取控制帧，SDK 默认 30s ping + 30s pong 超时会在
   * 约 60s 关闭连接；本机回环关闭客户端心跳（pingInterval=0）。
   */
  export class TrafficWatcher {
    private ws: webSocket.WebSocket | null = null;
    private cb: (msg: TrafficMsg) => void = () => {};
    private isVisible: () => boolean = () => true;
    private stopped: boolean = true;
    private gotFirst: boolean = false;
    private reconnectTimer: number = -1;
    private trafficDeadline: number = -1;
    private generation: number = 0;

    start(onTraffic: (msg: TrafficMsg) => void, visible?: () => boolean): void {
      if (!this.stopped) {
        return;
      }
      this.stopped = false;
      this.cb = onTraffic;
      this.isVisible = visible ?? ((): boolean => true);
      this.connect(this.generation);
    }

    private visibility(): string {
      try {
        return this.isVisible() ? 'visible' : 'hidden';
      } catch (_) {
        return 'hidden';
      }
    }

    private retry(generation: number): void {
      if (this.stopped || generation !== this.generation || this.reconnectTimer >= 0) {
        return;
      }
      this.reconnectTimer = setTimeout(() => {
        this.reconnectTimer = -1;
        if (generation === this.generation) {
          this.connect(generation);
        }
      }, 3000);
    }

    private releaseSocket(): void {
      if (this.trafficDeadline >= 0) { clearTimeout(this.trafficDeadline); this.trafficDeadline = -1; }
      const ws = this.ws;
      this.ws = null;
      if (ws === null) {
        return;
      }
      try {
        ws.off('open');
        ws.off('message');
        ws.off('close');
        ws.off('error');
        ws.close().catch(() => {});
      } catch (e) {
        Logger.warn(TAG, 'ws close failed');
      }
    }

    private safeCloseReason(reason: string | undefined): string {
      if (typeof reason !== 'string' || reason.length === 0) { return 'none'; }
      return /^[A-Za-z0-9 _.-]{1,32}$/.test(reason) ? reason : 'other';
    }

    private safeErrorCategory(error: Object | undefined): string {
      const code = error !== null && error !== undefined ? (error as Record<string, Object>)['code'] : undefined;
      return typeof code === 'number' && Number.isInteger(code) && Math.abs(code) <= 2147483647 ? `code=${code}` : 'category=transport';
    }

    private connect(generation: number): void {
      if (this.stopped || generation !== this.generation) {
        return;
      }
      this.releaseSocket();
      const access = getControllerAccess();
      if (access === null) {
        Logger.warn(TAG, `ws credentials unavailable visibility=${this.visibility()}`);
        this.retry(generation);
        return;
      }
      const ws = webSocket.createWebSocket();
      this.ws = ws;
      ws.on('open', (_err: Object) => {
        if (this.ws === ws && generation === this.generation) {
          Logger.info(TAG, `ws open visibility=${this.visibility()}`);
        }
      });
      ws.on('message', (_err: Object, value: string | ArrayBuffer) => {
        if (this.stopped || this.ws !== ws || generation !== this.generation) {
          return;
        }
        try {
          let text = '';
          if (typeof value === 'string') {
            text = value;
          } else if (value instanceof ArrayBuffer) {
            text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(value));
          }
          if (text.length > 0) {
            const sample = JSON.parse(text) as TrafficMsg;
            if (!validTraffic(sample)) { return; }
            this.armTrafficDeadline(ws, generation);
            if (!this.gotFirst) {
              this.gotFirst = true;
              Logger.info(TAG, 'ws first message');
            }
            this.cb(sample);
          }
        } catch (e) {
          // Ignore a malformed message without logging arbitrary payloads.
        }
      });
      const reconnect = (): void => {
        if (this.ws !== ws || generation !== this.generation || this.stopped) {
          return;
        }
        this.releaseSocket();
        this.retry(generation);
      };
      ws.on('close', (_err: Object, result?: webSocket.CloseResult) => {
        if (this.ws !== ws || generation !== this.generation || this.stopped) { return; }
        const code = result !== undefined && typeof result.code === 'number' && Number.isInteger(result.code) ? result.code : 0;
        Logger.info(TAG, `ws close code=${code} reason=${this.safeCloseReason(result?.reason)} visibility=${this.visibility()}`);
        reconnect();
      });
      ws.on('error', (err?: Object) => {
        if (this.ws !== ws || generation !== this.generation || this.stopped) { return; }
        Logger.warn(TAG, `ws error ${this.safeErrorCategory(err)} visibility=${this.visibility()}`);
        reconnect();
      });
      this.armTrafficDeadline(ws, generation);
      // pingInterval=0 disables SDK control-frame heartbeat on the local loopback stream.
      ws.connect(access.wsBase + '/traffic', {
        header: { 'Authorization': `Bearer ${access.secret}` },
        pingInterval: 0
      }).catch(() => {
        if (this.ws === ws && generation === this.generation && !this.stopped) {
          Logger.warn(TAG, `ws connect failed category=transport visibility=${this.visibility()}`);
          reconnect();
        }
      });
    }

    private armTrafficDeadline(ws: webSocket.WebSocket, generation: number): void {
      if (this.trafficDeadline >= 0) { clearTimeout(this.trafficDeadline); }
      this.trafficDeadline = setTimeout(() => {
        if (this.stopped || this.ws !== ws || generation !== this.generation) { return; }
        this.trafficDeadline = -1;
        Logger.warn(TAG, `ws idle timeout category=no-data visibility=${this.visibility()}`);
        this.releaseSocket();
        this.retry(generation);
      }, 5000);
    }

    stop(): void {
      this.stopped = true;
      this.generation++;
      this.gotFirst = false;
      if (this.reconnectTimer >= 0) {
        clearTimeout(this.reconnectTimer);
        this.reconnectTimer = -1;
      }
      this.releaseSocket();
    }
  }
}

export function validTraffic(sample: TrafficMsg): boolean {
  return sample !== null && typeof sample === 'object' &&
    typeof sample.up === 'number' && Number.isFinite(sample.up) && sample.up >= 0 &&
    typeof sample.down === 'number' && Number.isFinite(sample.down) && sample.down >= 0;
}

export function formatRate(bytesPerSec: number): string {
  if (!Number.isFinite(bytesPerSec) || bytesPerSec < 0) { return '—'; }
  if (bytesPerSec < 1024) {
    return `${bytesPerSec} B/s`;
  }
  if (bytesPerSec < 1024 * 1024) {
    return `${(bytesPerSec / 1024).toFixed(1)} KB/s`;
  }
  return `${(bytesPerSec / 1024 / 1024).toFixed(2)} MB/s`;
}
