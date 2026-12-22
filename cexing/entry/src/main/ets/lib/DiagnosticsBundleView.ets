import { UiText } from './UiText';
import { DiagnosticCheckResult } from './DiagnosticsService';

interface BundlePreview {
  schema: string;
  exportedAt: string;
  environment: Record<string, Object>;
  events: Object[];
  runtime: Record<string, Object>;
}

export class DiagnosticsBundleView {
  static title(kind: string): string {
    if (kind === 'dns') { return 'DNS'; }
    if (kind === 'connection') { return UiText.get($r('app.string.diag_title_connection')); }
    if (kind === 'delay') { return UiText.get($r('app.string.diag_title_delay')); }
    if (kind === 'bandwidth') { return UiText.get($r('app.string.diag_title_bandwidth')); }
    return UiText.get($r('app.string.diag_local_service'));
  }

  static result(result: DiagnosticCheckResult): string {
    if (result.reason === 'page_check_timeout') { return UiText.get($r('app.string.diag_timeout')); }
    if (result.stage === 'controller_credentials') { return UiText.get($r('app.string.diag_credentials_failed')); }
    if (result.stage === 'controller_authorization') { return UiText.get($r('app.string.diag_auth_failed')); }
    if (result.reason === 'core_not_ready') { return UiText.get($r('app.string.diag_connect_first')); }
    if (result.reason === 'proxy_not_selected') { return UiText.get($r('app.string.diag_proxy_first')); }
    if (result.kind === 'bandwidth') { return UiText.get($r('app.string.diag_bandwidth_disabled')); }
    if (result.outcome === 'success') {
      return result.kind === 'controller' ? UiText.get($r('app.string.diag_reachable')) : UiText.get($r('app.string.diag_passed'), DiagnosticsBundleView.title(result.kind));
    }
    if (result.outcome === 'skipped') { return UiText.get($r('app.string.diag_skipped')); }
    const code = result.error?.code;
    const suffix = code !== undefined && /^[A-Za-z0-9_-]{1,64}$/.test(code) ? UiText.get($r('app.string.diag_error_code'), code) : '';
    return result.outcome === 'failed' ? UiText.get($r('app.string.diag_failed'), suffix) : UiText.get($r('app.string.diag_unknown'));
  }

  static facts(json: string): string[] {
    if (json.length > 1024 * 1024) { throw new Error('invalid bundle'); }
    const parsed = JSON.parse(json) as BundlePreview | null;
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      throw new Error('invalid bundle');
    }
    const bundle = parsed as BundlePreview;
    if (bundle.schema !== 'cexing-support-bundle/1' ||
      typeof bundle.exportedAt !== 'string' ||
      !Array.isArray(bundle.events) ||
      typeof bundle.environment !== 'object' || bundle.environment === null || Array.isArray(bundle.environment) ||
      typeof bundle.runtime !== 'object' || bundle.runtime === null || Array.isArray(bundle.runtime)) {
      throw new Error('invalid bundle');
    }
    const runtimeVersion = bundle.runtime['version'];
    const appVersion = bundle.environment['appVersion'];
    const osVersion = bundle.environment['osVersion'];
    const unknown = UiText.get($r('app.string.diag_fact_unknown'));
    return [
      UiText.get($r('app.string.diag_fact_exported_at'), bundle.exportedAt),
      UiText.get($r('app.string.diag_fact_event_count'), bundle.events.length),
      UiText.get($r('app.string.diag_fact_runtime'),
        typeof runtimeVersion === 'string' && runtimeVersion.length > 0 ? runtimeVersion :
          UiText.get($r('app.string.diag_fact_runtime_offline'))),
      UiText.get($r('app.string.diag_fact_app_version'),
        typeof appVersion === 'string' && appVersion.length > 0 ? appVersion : unknown),
      UiText.get($r('app.string.diag_fact_os_version'),
        typeof osVersion === 'string' && osVersion.length > 0 ? osVersion : unknown)
    ];
  }
}
