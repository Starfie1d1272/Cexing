/*
 * TrafficLedger.ets - 轻量原生整体流量账本（仅记录本地总字节数，不记录域名或连接明细）
 * 数据源：CoreApi.getTraffic()（/ohos/traffic-total 的内核原子累计值）。
 * 统计维度：本次（或上次）会话、今日、本月；按本地日期自然切日/切月并持久化到私有 Preferences。
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { CoreApi, TrafficMsg, validTraffic } from './CoreApi';
import { Logger } from './Logger';

const TAG = 'trafficLedger';
const STORE = 'clashoh_traffic_ledger';
const KEY_STATE = 'ledger_v1';

export interface TrafficLedgerState {
  dayKey: string;
  monthKey: string;
  todayUp: number;
  todayDown: number;
  monthUp: number;
  monthDown: number;
  lastSessionId: string;
  lastSessionUp: number;
  lastSessionDown: number;
  lastObservedUp: number;
  lastObservedDown: number;
  updatedAt: number;
}

export interface TrafficSnapshot {
  dayKey: string;
  monthKey: string;
  sessionUp: number;
  sessionDown: number;
  todayUp: number;
  todayDown: number;
  monthUp: number;
  monthDown: number;
  updatedAt: number;
}

function pad2(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

export function localDayKey(nowMs: number): string {
  const d = new Date(nowMs);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())}`;
}

export function localMonthKey(nowMs: number): string {
  const d = new Date(nowMs);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}`;
}

function safeNonNeg(value: Object | undefined): number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? Math.floor(value) : 0;
}

export function emptyLedgerState(nowMs: number = Date.now()): TrafficLedgerState {
  return {
    dayKey: localDayKey(nowMs),
    monthKey: localMonthKey(nowMs),
    todayUp: 0,
    todayDown: 0,
    monthUp: 0,
    monthDown: 0,
    lastSessionId: '',
    lastSessionUp: 0,
    lastSessionDown: 0,
    lastObservedUp: 0,
    lastObservedDown: 0,
    updatedAt: 0
  };
}

export function rollOverLedger(state: TrafficLedgerState, nowMs: number): TrafficLedgerState {
  const curDay = localDayKey(nowMs);
  const curMonth = localMonthKey(nowMs);
  const next: TrafficLedgerState = {
    dayKey: state.dayKey,
    monthKey: state.monthKey,
    todayUp: state.todayUp,
    todayDown: state.todayDown,
    monthUp: state.monthUp,
    monthDown: state.monthDown,
    lastSessionId: state.lastSessionId,
    lastSessionUp: state.lastSessionUp,
    lastSessionDown: state.lastSessionDown,
    lastObservedUp: state.lastObservedUp,
    lastObservedDown: state.lastObservedDown,
    updatedAt: state.updatedAt
  };
  if (next.dayKey !== curDay) {
    next.dayKey = curDay;
    next.todayUp = 0;
    next.todayDown = 0;
  }
  if (next.monthKey !== curMonth) {
    next.monthKey = curMonth;
    next.monthUp = 0;
    next.monthDown = 0;
  }
  return next;
}

export function applyTrafficSample(
  prev: TrafficLedgerState,
  sample: TrafficMsg,
  sessionId: string,
  nowMs: number
): TrafficLedgerState {
  const next = rollOverLedger(prev, nowMs);
  if (!validTraffic(sample)) {
    return next;
  }
  const up = Math.floor(sample.up);
  const down = Math.floor(sample.down);

  let deltaUp = 0;
  let deltaDown = 0;
  const sameSession = sessionId.length > 0 && sessionId === next.lastSessionId;
  if (sameSession) {
    // 同一会话内计数器单调递增取差值；若内核重载导致计数器归零，则以新计数作为增量。
    deltaUp = up >= next.lastObservedUp ? up - next.lastObservedUp : up;
    deltaDown = down >= next.lastObservedDown ? down - next.lastObservedDown : down;
    next.lastSessionUp += deltaUp;
    next.lastSessionDown += deltaDown;
  } else {
    deltaUp = up;
    deltaDown = down;
    next.lastSessionId = sessionId;
    next.lastSessionUp = up;
    next.lastSessionDown = down;
  }

  next.lastObservedUp = up;
  next.lastObservedDown = down;
  next.todayUp += deltaUp;
  next.todayDown += deltaDown;
  next.monthUp += deltaUp;
  next.monthDown += deltaDown;
  next.updatedAt = nowMs;
  return next;
}

export function toSnapshot(state: TrafficLedgerState, nowMs: number = Date.now()): TrafficSnapshot {
  const rolled = rollOverLedger(state, nowMs);
  return {
    dayKey: rolled.dayKey,
    monthKey: rolled.monthKey,
    sessionUp: rolled.lastSessionUp,
    sessionDown: rolled.lastSessionDown,
    todayUp: rolled.todayUp,
    todayDown: rolled.todayDown,
    monthUp: rolled.monthUp,
    monthDown: rolled.monthDown,
    updatedAt: rolled.updatedAt
  };
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) {
    return '—';
  }
  if (bytes < 1024) {
    return `${Math.floor(bytes)} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${(bytes / 1024).toFixed(1)} KB`;
  }
  if (bytes < 1024 * 1024 * 1024) {
    return `${(bytes / 1024 / 1024).toFixed(2)} MB`;
  }
  return `${(bytes / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

export namespace TrafficLedger {
  let store: preferences.Preferences | null = null;
  let cached: TrafficLedgerState | null = null;
  let tail: Promise<void> = Promise.resolve();
  let resetEpoch: number = 0;
  let sampleSequence: number = 0;
  let lastAppliedSequence: number = 0;
  const listeners: ((snapshot: TrafficSnapshot) => void)[] = [];

  function getStore(context: common.Context): preferences.Preferences {
    if (store === null) {
      store = preferences.getPreferencesSync(context, { name: STORE });
    }
    return store;
  }

  function parseState(raw: string, nowMs: number): TrafficLedgerState {
    if (raw.trim().length === 0) {
      return emptyLedgerState(nowMs);
    }
    try {
      const parsed = JSON.parse(raw) as Record<string, Object>;
      const base = emptyLedgerState(nowMs);
      const state: TrafficLedgerState = {
        dayKey: typeof parsed['dayKey'] === 'string' && (parsed['dayKey'] as string).length > 0
          ? (parsed['dayKey'] as string) : base.dayKey,
        monthKey: typeof parsed['monthKey'] === 'string' && (parsed['monthKey'] as string).length > 0
          ? (parsed['monthKey'] as string) : base.monthKey,
        todayUp: safeNonNeg(parsed['todayUp']),
        todayDown: safeNonNeg(parsed['todayDown']),
        monthUp: safeNonNeg(parsed['monthUp']),
        monthDown: safeNonNeg(parsed['monthDown']),
        lastSessionId: typeof parsed['lastSessionId'] === 'string' ? (parsed['lastSessionId'] as string) : '',
        lastSessionUp: safeNonNeg(parsed['lastSessionUp']),
        lastSessionDown: safeNonNeg(parsed['lastSessionDown']),
        lastObservedUp: safeNonNeg(parsed['lastObservedUp']),
        lastObservedDown: safeNonNeg(parsed['lastObservedDown']),
        updatedAt: safeNonNeg(parsed['updatedAt'])
      };
      return rollOverLedger(state, nowMs);
    } catch (_) {
      return emptyLedgerState(nowMs);
    }
  }

  function ensureLoaded(context: common.Context, nowMs: number = Date.now()): TrafficLedgerState {
    if (cached === null) {
      try {
        const raw = getStore(context).getSync(KEY_STATE, '') as string;
        cached = parseState(typeof raw === 'string' ? raw : '', nowMs);
      } catch (e) {
        Logger.warn(TAG, 'load ledger failed');
        cached = emptyLedgerState(nowMs);
      }
    } else {
      cached = rollOverLedger(cached, nowMs);
    }
    return cached;
  }

  function notify(snapshot: TrafficSnapshot): void {
    listeners.slice().forEach((fn: (s: TrafficSnapshot) => void) => {
      try { fn(snapshot); } catch (_) {}
    });
  }

  function persist(context: common.Context, next: TrafficLedgerState): Promise<void> {
    const op = tail.then(async () => {
      try {
        const p = getStore(context);
        p.putSync(KEY_STATE, JSON.stringify(next));
        await p.flush();
      } catch (_) {
        Logger.warn(TAG, 'persist ledger failed');
      }
    });
    tail = op.catch(() => {});
    return op;
  }

  export function onChanged(listener: (snapshot: TrafficSnapshot) => void): () => void {
    if (!listeners.includes(listener)) {
      listeners.push(listener);
    }
    return () => {
      offChanged(listener);
    };
  }

  export function offChanged(listener: (snapshot: TrafficSnapshot) => void): void {
    const idx = listeners.indexOf(listener);
    if (idx >= 0) {
      listeners.splice(idx, 1);
    }
  }

  export function load(context: common.Context, nowMs: number = Date.now()): TrafficSnapshot {
    return toSnapshot(ensureLoaded(context, nowMs), nowMs);
  }

  export async function sample(context: common.Context, sessionId: string,
    isCurrent?: () => boolean): Promise<TrafficSnapshot | null> {
    if (sessionId.length === 0) {
      return null;
    }
    const epoch = resetEpoch;
    const sequence = ++sampleSequence;
    const traffic = await CoreApi.getTraffic();
    if (traffic === null || traffic.session !== sessionId || epoch !== resetEpoch ||
      sequence < lastAppliedSequence) {
      return null;
    }
    try {
      if (isCurrent !== undefined && !isCurrent()) { return null; }
    } catch (_) { return null; }
    const nowMs = Date.now();
    const prev = ensureLoaded(context, nowMs);
    const sameSession = sessionId === prev.lastSessionId;
    const up = Math.floor(traffic.up);
    const down = Math.floor(traffic.down);
    const curDay = localDayKey(nowMs);
    const curMonth = localMonthKey(nowMs);
    if (sameSession && prev.updatedAt > 0 &&
      up === prev.lastObservedUp && down === prev.lastObservedDown &&
      localDayKey(prev.updatedAt) === curDay && localMonthKey(prev.updatedAt) === curMonth) {
      lastAppliedSequence = sequence;
      return toSnapshot(prev, nowMs);
    }
    lastAppliedSequence = sequence;
    const next = applyTrafficSample(prev, traffic, sessionId, nowMs);
    cached = next;
    await persist(context, next);
    // A reset may have occurred while the write was in flight; never notify stale totals.
    if (epoch !== resetEpoch) { return null; }
    const snap = toSnapshot(next, nowMs);
    notify(snap);
    return snap;
  }

  export async function reset(context: common.Context, nowMs: number = Date.now()): Promise<TrafficSnapshot> {
    resetEpoch++;
    const prev = ensureLoaded(context, nowMs);
    // 保留 lastSessionId 与 lastObserved 计数，避免正在连接时下一次采样把历史连接字节重新加回来。
    const next: TrafficLedgerState = {
      dayKey: localDayKey(nowMs),
      monthKey: localMonthKey(nowMs),
      todayUp: 0,
      todayDown: 0,
      monthUp: 0,
      monthDown: 0,
      lastSessionId: prev.lastSessionId,
      lastSessionUp: 0,
      lastSessionDown: 0,
      lastObservedUp: prev.lastObservedUp,
      lastObservedDown: prev.lastObservedDown,
      updatedAt: 0
    };
    cached = next;
    await persist(context, next);
    const snap = toSnapshot(next, nowMs);
    notify(snap);
    return snap;
  }
}
