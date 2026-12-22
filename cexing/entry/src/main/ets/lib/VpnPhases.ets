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
