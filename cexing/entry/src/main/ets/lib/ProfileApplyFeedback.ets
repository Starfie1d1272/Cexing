import { common } from '@kit.AbilityKit';

export type ProfileApplyFailureKind = 'unconfirmed' | 'committed-pending' | 'selection-required' | 'failed';

/** Closed UI categories. Never return arbitrary backend text or config values. */
export namespace ProfileApplyFeedback {
  export function missingGeoSite(message: string): string {
    const match = /^(?:配置版本操作失败: )?GEOSITE_MISSING(?::([a-z0-9_!.\-]{1,64}))?$/.exec(message);
    if (match === null) { return ''; }
    const name = match[1] ?? '';
    const publicNames: string[] = ['apple-cn', 'biliintl', 'gfw', 'google-cn', 'httpdns',
      'sharepoint', 'tracker', 'win-extra', 'win-spy', 'win-update'];
    return publicNames.includes(name) ? name : '*';
  }

  export function classify(_message: string): ProfileApplyFailureKind {
    return 'failed';
  }

  export function key(kind: ProfileApplyFailureKind): string {
    if (kind === 'unconfirmed') { return 'apply_feedback_unconfirmed'; }
    if (kind === 'committed-pending') { return 'apply_feedback_committed'; }
    if (kind === 'selection-required') { return 'apply_feedback_selection'; }
    return 'apply_feedback_failed';
  }

  export function recovery(_context: common.Context): ProfileApplyFailureKind | '' {
    return '';
  }
}
