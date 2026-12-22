// Fixed fields only; this module performs no storage, networking or VPN control.
export type VpnPhaseOutcome = 'started' | 'success' | 'failed' | 'skipped' | 'unknown' | 'cancelled';
export interface VpnPhase {
  operation: string;
  stage: string;
  outcome: VpnPhaseOutcome;
  object?: string;
  reason?: string;
  code?: string;
  durationMs?: number;
}
interface NumericFailure { code?: number; }

export namespace VpnPhases {
  export function code(error: Object, fallback: string): string {
    try {
      const value = (error as NumericFailure).code;
      if (typeof value === 'number' && Number.isInteger(value) && value >= -2147483648 && value <= 4294967295) { return `${value}`; }
    } catch (_) {}
    return fallback;
  }
}
