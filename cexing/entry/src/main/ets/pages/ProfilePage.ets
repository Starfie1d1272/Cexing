import { ProfileApplyFeedback, ProfileApplyFailureKind } from '../lib/ProfileApplyFeedback';
import { UiText } from '../lib/UiText';
import { SubscriptionInfo, SubscriptionView } from '../lib/SubscriptionInfo';
import { NativeTheme as UI } from './NativeTheme';
/*
 * Profile 列表（激活/更新/编辑/重命名/导出/删除）+ 订阅导入（URL/文件/剪贴板，入口在右上 ＋ 半屏菜单）
 * 激活=写入 active 标记；若内核运行中则 PUT /configs 热切换，无需重启 VPN
 */
import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ConnectionFailures } from '../lib/ConnectionFailure';
import { ImportFailures } from '../lib/ImportFailure';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { ProfileImportInput, ProfileImportCandidate } from '../lib/ProfileImportInput';
import { BoundedFileReader } from '../lib/BoundedFileReader';
import { ProfileRecovery } from '../lib/ProfileRecovery';
import { AutoUpdater } from '../lib/AutoUpdater';
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { ProfileStore, ProfileMeta, ProfileMetaExt, ProfileStrategy } from '../lib/ProfileStore';
import { ManagedRouting } from '../lib/ManagedRouting';
import { Settings } from '../lib/Settings';
import { VpnController, VpnStatus } from '../lib/VpnController';
import { CoreApi } from '../lib/CoreApi';
import { AppRuntime } from '../lib/AppRuntime';
import { Logger } from '../lib/Logger';

const TAG = 'profile';

/** 半屏 sheet 内容切换 */
const SHEET_NONE = 0;
const SHEET_IMPORT = 1;
const SHEET_URL = 2;
const SHEET_RENAME = 3;
const SHEET_READY = 4;
const SHEET_PASTE = 5;
const SHEET_SHARED_FILE = 8;
const REGION_NAMES: string[] = ['香港', '台湾', '日本', '新加坡', '美国', '韩国', '英国', '德国', '未知'];

class RegionSelectOption {
  value: string;
  constructor(value: string) { this.value = value; }
}

export class ProfileDetailBus {
  static current: string = '';
}

@Component
export struct ProfilePage {
  @StorageLink('subscriptionStatusEpoch') @Watch('onSubscriptionForeground') subscriptionStatusEpoch: number = 0;
  @State subscriptionNow: number = 0;
  @StorageLink('profileImportRequest') @Watch('acceptExternalImport') importRequest: number = 0;
  @Prop detailFile: string = '';
  @Consume('profileRevision') @Watch('refresh') profileRevision: number;
  @Consume('nav') navStack: NavPathStack;
  @Consume('tabJump') tabJump: number;
  @Consume('rootVisible') @Watch('onRootVisible') rootVisible: boolean;
  @Consume('tab') @Watch('onTabVisible') currentVisibleTab: number;
  @State profiles: ProfileMeta[] = [];
  @State metas: Record<string, ProfileMetaExt> = {};
  @State importing: boolean = false;
  @State activating: boolean = false;
  @State scanning: boolean = false;
  @State moreActions: boolean = false;
  @State exporting: boolean = false;
  private exportGeneration: number = 0;
  @State recoveryNeeded: boolean = false;
  @State recoveryFailure: ProfileApplyFailureKind | '' = '';
  @State recovering: boolean = false;
  @State updateFeedback: Record<string, string> = {};
  @State updateTimes: Record<string, number> = {};
  private sharedFileUri: string = '';
  private externalImport: ProfileImportCandidate | null = null;
  private importGeneration: number = 0;
  @State updatingFile: string = '';
  @State refreshing: boolean = false;
  @State showSheet: boolean = false;
  @State sheetMode: number = SHEET_NONE;
  @State inputUrl: string = '';
  @State renameTarget: string = '';
  @State renameInput: string = '';
  @State selectedFile: string = '';
  @State importedFile: string = '';
  @State inputPaste: string = '';
  @State importError: string = '';
  @State importStrategy: ProfileStrategy = 'auto';
  @State importAutoUpdate: boolean = false;
  @State switchingStrategy: boolean = false;
  private pageVisible: boolean = false;
  private pageGeneration: number = 0;
  private removeIdleListener: (() => void) | null = null;
  private settlementRefresh: number = -1;
  private activationRequest: number = 0;

  private detailOnTop(): boolean {
    const paths = this.navStack.getAllPathName();
    return this.pageVisible && this.detailFile.length > 0 &&
      paths.length > 0 && paths[paths.length - 1] === 'profileDetail' &&
      ProfileDetailBus.current === this.detailFile;
  }

  private samePath(paths: string[]): boolean {
    const current = this.navStack.getAllPathName();
    return paths.length === current.length && paths.every((name: string, index: number) => name === current[index]);
  }

  private activationPageCurrent(request: number, page: number, tab: number, paths: string[]): boolean {
    return this.pageVisible && request === this.activationRequest && page === this.pageGeneration &&
      tab === this.currentVisibleTab && this.samePath(paths) &&
      (this.detailFile.length === 0 || this.detailOnTop());
  }

  // Called only after a definite activation success. #51's transaction result is
  // 'applied' or 'saved'; rejection and unknown outcomes must not enter here.
  private finishActivationNavigation(request: number, page: number, tab: number, paths: string[]): void {
    this.profileRevision++;
    if (!this.activationPageCurrent(request, page, tab, paths) || this.showSheet || ProfileImportInput.hasPending()) { return; }
    this.refresh();
    if (this.detailOnTop()) { this.navStack.pop(); }
    this.tabJump = 0;
  }

  private onTabVisible(): void {
    if (this.detailFile.length === 0 && this.currentVisibleTab !== 1) { this.cancelExport(); this.activationRequest++; this.importGeneration++; this.importing = false; }
    if (this.currentVisibleTab === 1) { this.refresh(); this.acceptExternalImport(); }
  }

  private onRootVisible(): void {
    if (this.rootVisible) { this.refresh(); this.acceptExternalImport(); }
    if (this.detailFile.length === 0 && !this.rootVisible) { this.cancelExport(); this.activationRequest++; this.importGeneration++; this.importing = false; }
  }

  private changed(): void {
    this.profileRevision++;
    this.refresh();
  }

  private finishImport(file: string, enableAutoUpdate: boolean = false): void {
    const context = getContext(this) as common.UIAbilityContext;
    const s = Settings.load(context);
    const saveFields: string[] = [];
    if (this.importStrategy !== 'original' && s.mode !== 'rule') {
      s.mode = 'rule';
      saveFields.push('mode');
    }
    if (enableAutoUpdate) {
      s.autoUpdate = true;
      s.autoUpdateIntervalHours = 24;
      saveFields.push('autoUpdate', 'autoUpdateIntervalHours');
    }
    if (saveFields.length > 0) {
      Settings.save(context, s, saveFields).catch(() => {});
    }
    this.releaseExternalImport();
    this.changed();
    this.importedFile = file;
    this.importError = '';
    this.importStrategy = 'auto';
    this.importAutoUpdate = false;
    this.sheetMode = SHEET_READY;
    this.showSheet = true;
  }

  private strategyBadge(strategy: ProfileStrategy | undefined): string {
    if (strategy === 'smart') { return '策星 Smart'; }
    if (strategy === 'auto') { return '自动判定'; }
    return '原配置';
  }

  private async switchProfileStrategy(p: ProfileMeta, next: ProfileStrategy): Promise<void> {
    if (this.switchingStrategy) { return; }
    const context = getContext(this) as common.UIAbilityContext;
    const prevRouting = ProfileStore.getProfileRouting(context, p.file);
    if (prevRouting.strategy === next) { return; }
    this.switchingStrategy = true;
    try {
      ProfileStore.updateProfileRouting(context, p.file, { strategy: next });
      this.changed();
      if (p.active && VpnController.status === VpnStatus.Connected) {
        const ok = await ManagedRouting.reloadActiveProfile(context, p.file);
        if (ok) {
          AppStorage.setOrCreate('managedReloadError', '');
          AppStorage.setOrCreate('managedStatusEpoch', Date.now());
          this.toast(`已切换为${this.strategyBadge(next)}`);
        } else {
          ProfileStore.updateProfileRouting(context, p.file, { strategy: prevRouting.strategy });
          this.changed();
          AppStorage.setOrCreate('managedReloadError', '切换策略热重载失败，已保持当前运行配置');
          this.toast('热重载失败，已恢复原策略');
        }
      } else {
        this.toast(`已设为${this.strategyBadge(next)}`);
      }
    } catch (_) {
      this.toast(UiText.get($r('app.string.failure_save')));
    } finally {
      this.switchingStrategy = false;
    }
  }

  private confirmDelete(p: ProfileMeta): void {
    AlertDialog.show({
      title: UiText.get($r('app.string.profile_delete_title')),
      message: p.name,
      primaryButton: { value: UiText.get($r('app.string.profile_keep')), action: () => {} },
      secondaryButton: { value: UiText.get($r('app.string.profile_delete')), fontColor: UI.error, action: async () => {
        const context = getContext(this) as common.UIAbilityContext;
        if (ProfileStore.getActiveFile(context) === p.file &&
          VpnController.status !== VpnStatus.Disconnected) {
          this.toast(UiText.get($r('app.string.profile_disconnect_delete')));
          return;
        }
        try {
          await ProfileStore.deleteProfile(context, p.file);
          this.changed();
          this.toast(UiText.get($r('app.string.profile_deleted')));
        } catch (_) {
          this.refresh();
          this.toast(UiText.get($r('app.string.profile_delete_failed')));
        }
      } }
    });
  }

  aboutToAppear(): void {
    this.pageVisible = true;
    this.pageGeneration++;
    this.selectedFile = this.detailFile;
    this.removeIdleListener?.();
    this.removeIdleListener = null;
    this.refresh();
    this.acceptExternalImport();
  }

  aboutToDisappear(): void {
    this.removeIdleListener?.(); this.removeIdleListener = null;
    if (this.settlementRefresh >= 0) { clearTimeout(this.settlementRefresh); this.settlementRefresh = -1; }
    this.cancelExport();
    this.releaseExternalImport();
    this.pageVisible = false;
    this.importGeneration++; this.importing = false;
    this.pageGeneration++;
    this.activationRequest++;
  }

  private onSubscriptionForeground(): void {
    if (this.pageVisible) { this.refresh(); }
  }

  private refresh(): void {
    this.subscriptionNow = Math.floor(Date.now() / 1000);
    const context = getContext(this) as common.UIAbilityContext;
    this.profiles = ProfileStore.list(context);
    this.metas = ProfileStore.getMeta(context);
    this.recoveryFailure = ProfileApplyFeedback.recovery(context);
    this.recoveryNeeded = this.recoveryFailure === 'unconfirmed' || this.recoveryFailure === 'committed-pending';
    const feedback: Record<string, string> = {};
    const times: Record<string, number> = {};
    for (const p of this.profiles) {
      if (!this.isUrlProfile(p.file)) { continue; }
      try {
        const state = ProfileStore.updateState(context, p.file);
        times[p.file] = Math.max(state.succeededAt, (this.metas[p.file]?.updatedAt ?? 0) * 1000);
        if (state.failedAt > state.succeededAt) { feedback[p.file] = UiText.get($r('app.string.profile_auto_failed')); }
      } catch (_) { feedback[p.file] = UiText.get($r('app.string.profile_update_unavailable')); }
    }
    this.updateFeedback = feedback; this.updateTimes = times;
    if (this.selectedFile.length > 0 && !this.profiles.some((p: ProfileMeta) => p.file === this.selectedFile)) {
      this.selectedFile = '';
      if (this.detailOnTop()) { this.navStack.pop(); }
    }
  }

  private toast(msg: string): void {
    promptAction.showToast({ message: msg, duration: 1800 });
  }

  private metaStamp(file: string): number {
    const m = this.metas[file];
    return m !== undefined ? m.updatedAt : 0;
  }

  private lastUpdated(file: string): string {
    return SubscriptionInfo.view(this.metas[file]?.sub, true, this.subscriptionNow).updated;
  }

  private detailKey(p: ProfileMeta): string {
    return `${p.file}|${p.active ? '1' : '0'}|${this.metaStamp(p.file)}|${this.profileRevision}|${this.subscriptionNow}`;
  }

  private isUrlProfile(file: string): boolean {
    const context = getContext(this) as common.UIAbilityContext;
    return ProfileStore.getOrigin(context, file).length > 0;
  }

  private subscription(p: ProfileMeta): SubscriptionView {
    return SubscriptionInfo.view(this.metas[p.file]?.sub, this.isUrlProfile(p.file), this.subscriptionNow);
  }

  private rowAccessibility(p: ProfileMeta): string {
    const state = p.active ? UiText.get($r('app.string.profile_current')) :
      (this.isUrlProfile(p.file) ? UiText.get($r('app.string.profile_url_type')) : UiText.get($r('app.string.profile_local_type')));
    return `${p.name} · ${state}` + (this.isUrlProfile(p.file) ? ` · ${this.subscription(p).summary}` : '');
  }

  private activationError(error: Error): string {
    const message = error.message ?? '';
    const missingGeoSite = ProfileApplyFeedback.missingGeoSite(message);
    if (missingGeoSite !== '') {
      return missingGeoSite === '*' ? UiText.get($r('app.string.geosite_missing_generic')) :
        UiText.get($r('app.string.geosite_missing_named'), missingGeoSite);
    }
    // The native version bridge returns closed codes, not parser text or YAML.
    if (message === '配置版本操作失败: CONFIG_INVALID' ||
      message === '配置版本操作失败: CORE_VALIDATION_FAILED') {
      return UiText.get($r('app.string.profile_invalid_config'));
    }
    if (/provider|来源资源/i.test(message)) { return UiText.get($r('app.string.profile_provider_missing')); }
    if (/资源|RESOURCE/.test(message)) { return UiText.get($r('app.string.profile_resource_missing')); }
    if (/空节点|没有节点/.test(message)) { return UiText.get($r('app.string.profile_nodes_missing')); }
    if (/引用|reference|循环/i.test(message)) { return UiText.get($r('app.string.profile_invalid_reference')); }
    if (/校验|解析|validate|parse/i.test(message)) { return UiText.get($r('app.string.profile_invalid_config')); }
    if (/未知|未确认/.test(message)) { return UiText.get($r('app.string.profile_apply_unknown')); }
    return UiText.get($r('app.string.profile_enable_failed'));
  }

  private async activateAndConnect(): Promise<void> {
    if (this.activating || this.importing) { return; }
    if (VpnController.status !== VpnStatus.Disconnected && VpnController.status !== VpnStatus.Connected) {
      this.importError = UiText.get($r('app.string.profile_connection_busy')); return;
    }
    if (VpnController.needsStop()) {
      this.importError = UiText.get($r('app.string.profile_connection_unconfirmed')); return;
    }
    const file = this.importedFile;
    if (!this.profiles.some((p: ProfileMeta) => p.file === file)) {
      this.importError = UiText.get($r('app.string.profile_missing')); return;
    }
    const request = ++this.activationRequest;
    const page = this.pageGeneration;
    const tab = this.currentVisibleTab;
    const paths = this.navStack.getAllPathName();
    const context = getContext(this) as common.UIAbilityContext;
    this.activating = true;
    this.importError = '';
    AppRuntime.cancelRestore();
    const prevActive = ProfileStore.getActiveFile(context);
    try {
      ProfileStore.setActive(context, file);
      this.profileRevision++;
      if (!this.activationPageCurrent(request, page, tab, paths) || !this.showSheet ||
        this.sheetMode !== SHEET_READY) { return; }
      if (VpnController.status === VpnStatus.Connected) {
        const ok = await ManagedRouting.reloadActiveProfile(context, file);
        if (!this.activationPageCurrent(request, page, tab, paths) || !this.showSheet ||
          this.sheetMode !== SHEET_READY) { return; }
        if (!ok) {
          if (prevActive.length > 0 && prevActive !== file) {
            ProfileStore.setActive(context, prevActive);
            this.changed();
          }
          AppStorage.setOrCreate('managedReloadError', '切换订阅热重载失败，已保持当前运行配置');
          this.importError = '热重载失败，已保持当前运行配置，请检查配置或断开后重试';
          return;
        }
        AppStorage.setOrCreate('managedReloadError', '');
        AppStorage.setOrCreate('managedStatusEpoch', Date.now());
      } else if (VpnController.status === VpnStatus.Disconnected) {
        if (!this.activationPageCurrent(request, page, tab, paths) || !this.showSheet ||
          this.sheetMode !== SHEET_READY || ProfileStore.getActiveFile(context) !== file) { return; }
        if (VpnController.status !== VpnStatus.Disconnected || VpnController.needsStop()) {
          this.importError = UiText.get($r('app.string.profile_connection_changed')); return;
        }
        if (!VpnController.start(context)) {
          this.importError = UiText.get($r('app.string.profile_start_failed')); return;
        }
      }
      this.showSheet = false;
      this.sheetMode = SHEET_NONE;
      this.finishActivationNavigation(request, page, tab, paths);
    } catch (error) {
      if (this.activationPageCurrent(request, page, tab, paths) && this.showSheet) {
        this.importError = this.activationError(error as Error);
      }
    } finally { this.activating = false; this.acceptExternalImport(); }
  }

  private async activate(p: ProfileMeta): Promise<void> {
    if (this.activating) { return; }
    this.activating = true;
    const request = ++this.activationRequest;
    const page = this.pageGeneration;
    const tab = this.currentVisibleTab;
    const paths = this.navStack.getAllPathName();
    const context = getContext(this) as common.UIAbilityContext;
    const prevActive = ProfileStore.getActiveFile(context);
    try {
      ProfileStore.setActive(context, p.file);
      if (VpnController.status === VpnStatus.Connected) {
        const ok = await ManagedRouting.reloadActiveProfile(context, p.file);
        if (!ok) {
          if (prevActive.length > 0 && prevActive !== p.file) {
            ProfileStore.setActive(context, prevActive);
            this.changed();
          }
          AppStorage.setOrCreate('managedReloadError', '切换订阅热重载失败，已保持当前运行配置');
          if (this.activationPageCurrent(request, page, tab, paths)) {
            this.toast('热重载失败，已保持原运行配置');
          }
          return;
        }
        AppStorage.setOrCreate('managedReloadError', '');
        AppStorage.setOrCreate('managedStatusEpoch', Date.now());
      }
      if (this.activationPageCurrent(request, page, tab, paths)) {
        this.toast(UiText.get($r('app.string.profile_selected'), p.name));
      }
      this.finishActivationNavigation(request, page, tab, paths);
    } catch (e) {
      if (this.activationPageCurrent(request, page, tab, paths)) {
        this.refresh();
        const kind = this.recoveryFailure || ProfileApplyFeedback.classify((e as Error).message);
        this.toast(kind === 'failed' ? this.activationError(e as Error) : context.resourceManager.getStringByNameSync(ProfileApplyFeedback.key(kind)));
      }
    } finally { this.activating = false; this.acceptExternalImport(); }
  }

  private confirmRecovery(): void {
    if (this.recovering) { return; }
    const page = this.pageGeneration;
    const request = ++this.activationRequest;
    const tab = this.currentVisibleTab;
    const paths = this.navStack.getAllPathName();
    const context = getContext(this) as common.UIAbilityContext;
    const session = VpnController.trafficSession();
    const file = ProfileStore.getActiveFile(context);
    let consumed = false;
    AlertDialog.show({ title: UiText.get($r('app.string.profile_reconnect_title')), message: UiText.get($r('app.string.profile_reconnect_risk')),
      primaryButton: { value: UiText.get($r('app.string.profile_cancel')), action: () => { consumed = true; } },
      secondaryButton: { value: UiText.get($r('app.string.profile_reconnect')), action: () => {
        if (consumed || !this.activationPageCurrent(request, page, tab, paths) ||
          VpnController.trafficSession() !== session || ProfileStore.getActiveFile(context) !== file) { return; }
        consumed = true;
        this.recoverProfile(page, request, tab, paths);
      } } });
  }

  private async recoverProfile(page: number, request: number, tab: number, paths: string[]): Promise<void> {
    if (this.recovering || !this.activationPageCurrent(request, page, tab, paths)) { return; }
    const current = (): boolean => this.activationPageCurrent(request, page, tab, paths);
    this.recovering = true;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const accepted = await ProfileRecovery.reconnect(context, current);
      if (!current()) { return; }
      this.refresh();
      if (accepted) { this.finishActivationNavigation(request, page, tab, paths); }
      else { this.toast(UiText.get($r('app.string.profile_not_started'))); }
    } catch (_) {
      if (current()) { this.refresh(); this.toast(UiText.get($r('app.string.profile_recovery_failed'))); }
    } finally { this.recovering = false; this.acceptExternalImport(); }
  }

  private async retryAutomatic(p: ProfileMeta): Promise<void> {
    if (this.updatingFile.length > 0 || !p.active) { return; }
    const page = this.pageGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    const paths = this.navStack.getAllPathName();
    this.updatingFile = p.file;
    try {
      const before = ProfileStore.updateState(context, p.file);
      await AutoUpdater.retry(context);
      if (!this.pageVisible || page !== this.pageGeneration || !this.samePath(paths) ||
        ProfileStore.getActiveFile(context) !== p.file) { return; }
      this.changed();
      const after = ProfileStore.updateState(context, p.file);
      if (after.id === before.id && after.succeededAt > before.succeededAt && after.failedAt === 0) {
        this.toast(UiText.get($r('app.string.profile_updated')));
      } else { this.toast(UiText.get($r('app.string.profile_auto_retry_failed'))); }
    } catch (_) {
      if (this.pageVisible && page === this.pageGeneration && this.samePath(paths)) {
        this.refresh(); this.toast(UiText.get($r('app.string.profile_update_incomplete')));
      }
    } finally { this.updatingFile = ''; this.acceptExternalImport(); }
  }

  private async updateProfile(p: ProfileMeta): Promise<void> { await this.updateFile(p.file); }

  private async updateFile(file: string): Promise<void> {
    if (this.updatingFile.length > 0) { return; }
    const context = getContext(this) as common.UIAbilityContext;
    const page = this.pageGeneration; const tab = this.currentVisibleTab;
    const paths = this.navStack.getAllPathName();
    const current = (): boolean => this.pageVisible && page === this.pageGeneration &&
      tab === this.currentVisibleTab && this.samePath(paths) &&
      (this.detailFile.length === 0 ? this.rootVisible : this.detailOnTop());
    this.updatingFile = file;
    try {
      const downloaded = await ProfileStore.downloadFromOrigin(context, file);
      if (!current()) { return; }
      ProfileStore.commitDownloaded(context, file, downloaded);
      if (ProfileStore.getActiveFile(context) === file && VpnController.status === VpnStatus.Connected) {
        const ok = await ManagedRouting.reloadActiveProfile(context, file);
        if (!current()) { return; }
        if (ok) {
          AppStorage.setOrCreate('managedReloadError', '');
          AppStorage.setOrCreate('managedStatusEpoch', Date.now());
          this.toast(UiText.get($r('app.string.profile_updated')));
        } else {
          AppStorage.setOrCreate('managedReloadError', '订阅更新后未能应用（可能移除了已固定 AI 节点），已保持当前运行配置');
          this.toast('已下载但热重载失败，已保持当前配置');
        }
      } else {
        this.toast(UiText.get($r('app.string.profile_updated_saved')));
      }
      this.changed();
    } catch (error) {
      if (current()) {
        this.refresh();
        const pending = (error as Error).message === '请先应用或撤销当前更新草稿';
        const kind = this.recoveryFailure || ProfileApplyFeedback.classify((error as Error).message);
        this.toast(kind !== 'failed' ? context.resourceManager.getStringByNameSync(ProfileApplyFeedback.key(kind)) :
          pending ? UiText.get($r('app.string.profile_update_pending')) :
          ProfileApplyFeedback.missingGeoSite((error as Error).message) !== '' ? this.activationError(error as Error) :
          UiText.get($r('app.string.profile_update_incomplete')));
      }
    } finally {
      this.updatingFile = '';
      if (this.samePath(paths)) { this.acceptExternalImport(); }
    }
  }

  private async copyOrigin(context: common.UIAbilityContext, file: string): Promise<void> {
    const origin = ProfileStore.getOrigin(context, file);
    if (origin.length === 0) {
      return;
    }
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, origin);
      await pasteboard.getSystemPasteboard().setData(data);
      this.toast(UiText.get($r('app.string.profile_url_copied')));
    } catch (e) {
      Logger.warn(TAG, `copyOrigin: ${JSON.stringify(e)}`);
      this.toast(UiText.get($r('app.string.profile_copy_failed')));
    }
  }

  private async doRename(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    const target = this.renameTarget;
    const input = this.renameInput.trim();
    this.showSheet = false;
    this.sheetMode = SHEET_NONE;
    this.renameTarget = '';
    this.renameInput = '';
    if (target.length === 0 || input.length === 0) {
      return;
    }
    try {
      const renamed = ProfileStore.renameProfile(context, target, input);
      if (this.selectedFile === target) { this.selectedFile = renamed; }
      this.toast(UiText.get($r('app.string.profile_renamed'), renamed.replace(/\.(yaml|yml)$/, '')));
      this.changed();
    } catch (e) {
      this.toast(UiText.get($r('app.string.profile_rename_failed')));
    } finally { this.acceptExternalImport(); }
  }

  private cancelExport(): void { this.exportGeneration++; this.exporting = false; }

  private exportCurrent(page: number, request: number): boolean {
    return this.pageVisible && page === this.pageGeneration && request === this.exportGeneration &&
      (this.detailFile.length > 0 ? this.detailOnTop() : this.rootVisible && this.currentVisibleTab === 1);
  }

  private confirmExport(profile: ProfileMeta): void {
    if (this.exporting || !this.pageVisible) { return; }
    const page = this.pageGeneration;
    const request = ++this.exportGeneration;
    this.exporting = true;
    let available = true;
    const cancel = (): void => {
      if (!available) { return; }
      available = false;
      if (request === this.exportGeneration) { this.cancelExport(); this.acceptExternalImport(); }
    };
    AlertDialog.show({ title: UiText.get($r('app.string.profile_export')),
      message: UiText.get($r('app.string.profile_export_risk')),
      primaryButton: { value: UiText.get($r('app.string.profile_cancel')), action: cancel }, cancel: cancel,
      secondaryButton: { value: UiText.get($r('app.string.profile_export_choose')), action: () => {
        if (!available || !this.exportCurrent(page, request)) { return; }
        available = false;
        this.exportProfile(profile, page, request);
      } } });
  }

  private async exportProfile(profile: ProfileMeta, page: number, request: number): Promise<void> {
    const current = (): boolean => this.exportCurrent(page, request);
    try {
      if (!current()) { return; }
      const context = getContext(this) as common.UIAbilityContext;
      const content = await ProfileStore.getProfileContentAsync(context, profile.file, current);
      if (!current()) { return; }
      if (content === null) { this.toast(UiText.get($r('app.string.profile_read_failed'))); return; }
      const docPicker = new picker.DocumentViewPicker(context);
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [`${profile.name}.yaml`];
      options.fileSuffixChoices = [UiText.get($r('app.string.profile_yaml_type'))];
      const uris = await docPicker.save(options);
      if (!current() || uris.length === 0) { return; }
      const bytes = new util.TextEncoder().encodeInto(content);
      await BoundedFileReader.write(uris[0], bytes.buffer as ArrayBuffer, current);
      if (current()) { this.toast(UiText.get($r('app.string.profile_exported'))); }
    } catch (error) {
      Logger.warn(TAG, 'profile-export ' + JSON.stringify(ConnectionFailures.classify('assets', (error as Error).message ?? '')));
      if (current()) { this.toast(UiText.get($r('app.string.profile_export_failed'))); }
    } finally {
      if (request === this.exportGeneration) { this.exporting = false; this.acceptExternalImport(); }
    }
  }

  private releaseExternalImport(): void {
    ProfileImportInput.release(this.externalImport);
    this.externalImport = null;
  }

  private cancelImport(): void {
    this.importGeneration++; this.importing = false;
    this.activationRequest++;
    this.releaseExternalImport();
    this.inputUrl = '';
    this.sharedFileUri = '';
    this.showSheet = false;
    this.sheetMode = SHEET_NONE;
    this.acceptExternalImport();
  }

  private acceptExternalImport(): void {
    if (!this.pageVisible || this.detailFile.length > 0 || !this.rootVisible ||
      this.currentVisibleTab !== 1 || this.importing || this.exporting || this.activating || this.scanning ||
      this.showSheet || this.sheetMode !== SHEET_NONE || this.recovering ||
      this.updatingFile.length > 0 || this.refreshing) { return; }
    if ((this.navStack.getAllPathName?.() ?? []).length > 0) { return; }
    const candidate = ProfileImportInput.take();
    if (candidate === null) { return; }
    this.externalImport = candidate;
    this.importGeneration++; this.importing = false;
    this.importError = '';
    if (candidate.kind === 'url') {
      this.inputUrl = candidate.value;
      this.sheetMode = SHEET_URL;
    } else {
      this.sharedFileUri = candidate.value;
      this.sheetMode = SHEET_SHARED_FILE;
    }
    this.showSheet = true;
  }

  private scanInput(): void {
    if (this.scanning || this.importing || this.activating) { return; }
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
      this.toast(UiText.get($r('app.string.profile_scan_unsupported'))); return;
    }
    const page = this.pageGeneration;
    const tab = this.currentVisibleTab;
    const paths = this.navStack.getAllPathName();
    const request = ++this.importGeneration;
    this.scanning = true;
    this.showSheet = false;
    this.sheetMode = SHEET_NONE;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      scanBarcode.startScanForResult(context, {
        scanTypes: [scanCore.ScanType.QR_CODE], enableMultiMode: false, enableAlbum: true
      }, (error, result) => {
        try {
        if (!this.pageVisible || page !== this.pageGeneration || request !== this.importGeneration ||
          tab !== this.currentVisibleTab || !this.samePath(paths)) { return; }
        if (error) {
          // Cancellation/denied camera does not start another action. Album and
          // ordinary import remain available on the next user request.
          return;
        }
        const candidate = ProfileImportInput.parseText(result.originalValue);
        if (candidate === null) { this.toast(UiText.get($r('app.string.profile_scan_no_link'))); return; }
        this.inputUrl = candidate.value;
        this.importError = '';
        this.sheetMode = SHEET_URL;
        this.showSheet = true;
        } finally { this.scanning = false; this.acceptExternalImport(); }
      });
    } catch (_) {
      this.scanning = false;
      this.toast(UiText.get($r('app.string.profile_scan_failed')));
      this.acceptExternalImport();
    }
  }

  private async importUrl(): Promise<void> {
    const url = this.inputUrl.trim();
    if (url.length === 0) {
      return;
    }
    if (this.importing) { return; }
    const context = getContext(this) as common.UIAbilityContext;
    const existing = this.profiles.find((p: ProfileMeta) => ProfileStore.getOrigin(context, p.file) === url);
    if (existing !== undefined) {
      this.finishImport(existing.file); return;
    }
    this.importError = '';
    this.importing = true;
    const page = this.pageGeneration;
    const request = ++this.importGeneration;
    const chosenStrategy = this.importStrategy;
    const enableAutoUpdate = this.importAutoUpdate;
    try {
      const file = await ProfileStore.importFromUrl(
        context,
        url,
        () => this.pageVisible && page === this.pageGeneration && request === this.importGeneration,
        chosenStrategy
      );
      if (!this.pageVisible || page !== this.pageGeneration || request !== this.importGeneration) { return; }
      this.inputUrl = '';
      this.finishImport(file, enableAutoUpdate);
    } catch (error) {
      if (this.pageVisible && page === this.pageGeneration && request === this.importGeneration) {
        this.importError = ImportFailures.label(error as Error, 'request');
      }
    } finally {
      if (request === this.importGeneration) { this.importing = false; this.acceptExternalImport(); }
    }
  }

  private async pickLocalFileForConfirm(): Promise<void> {
    if (this.importing) { return; }
    this.importing = true;
    const page = this.pageGeneration;
    const request = ++this.importGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      const docPicker = new picker.DocumentViewPicker(context);
      const picked = await docPicker.select({
        maxSelectNumber: 1,
        selectMode: picker.DocumentSelectMode.FILE,
        fileSuffixFilters: ['.yaml', '.yml']
      });
      if (!picked || picked.length === 0) {
        return;
      }
      if (!this.pageVisible || page !== this.pageGeneration || request !== this.importGeneration) { return; }
      this.sharedFileUri = picked[0];
      this.importError = '';
      this.sheetMode = SHEET_SHARED_FILE;
      this.showSheet = true;
    } catch (e) {
      if (this.pageVisible && page === this.pageGeneration && request === this.importGeneration) {
        const message = ImportFailures.label(e as Error, 'read');
        if (message !== '') { this.toast(message); }
      }
    } finally {
      if (request === this.importGeneration) { this.importing = false; this.acceptExternalImport(); }
    }
  }

  private async importFile(sharedUri: string = ''): Promise<void> {
    if (this.importing) { return; }
    this.importing = true;
    const page = this.pageGeneration;
    const request = ++this.importGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      let uris: string[] = [sharedUri];
      if (sharedUri.length === 0) {
        const docPicker = new picker.DocumentViewPicker(context);
        uris = await docPicker.select({
          maxSelectNumber: 1,
          selectMode: picker.DocumentSelectMode.FILE,
          fileSuffixFilters: ['.yaml', '.yml']
        });
      }
      if (!uris || uris.length === 0) {
        return;
      }
      if (!this.pageVisible || page !== this.pageGeneration || request !== this.importGeneration) { return; }
      const uri = uris[0];
      const current = (): boolean => this.pageVisible && page === this.pageGeneration &&
        request === this.importGeneration;
      const content = await BoundedFileReader.yaml(uri, current);
      if (!current()) { return; }
      const seg = uri.split('/').pop() ?? `file_${Date.now()}`;
      const name = decodeURIComponent(seg).replace(/\.(yaml|yml)$/i, '');
      const file = await ProfileStore.importContentAsync(context, name, content, current, this.importStrategy);
      if (!current()) { return; }
      this.finishImport(file);
    } catch (e) {
      if (this.pageVisible && page === this.pageGeneration && request === this.importGeneration) {
        const message = ImportFailures.label(e as Error, 'read');
        if (message !== '') { this.toast(message); }
      }
    } finally { if (request === this.importGeneration) { this.importing = false; this.acceptExternalImport(); } }
  }

  private async importClipboard(): Promise<void> {
    if (this.importing) { return; }
    this.importing = true;
    const page = this.pageGeneration; const request = ++this.importGeneration;
    const current = (): boolean => this.pageVisible && page === this.pageGeneration && request === this.importGeneration;
    try {
    const context = getContext(this) as common.UIAbilityContext;
    let text = '';
    try {
      const data = await pasteboard.getSystemPasteboard().getData();
      if (!current()) { return; }
      text = data.getPrimaryText().trim();
    } catch (e) {
      if (!current()) { return; }
      Logger.warn(TAG, 'clipboard read failed');
      // 普通应用无 READ_PASTEBOARD（system_basic 级权限），跨应用内容读不到：
      // 回退到手动粘贴表单，保留 URL 与 YAML 导入
      this.toast(UiText.get($r('app.string.profile_paste_manually')));
      this.sheetMode = SHEET_PASTE;
      this.showSheet = true;
      return;
    }
    if (text.length === 0) {
      this.sheetMode = SHEET_PASTE;
      this.showSheet = true;
      return;
    }
    try {
      if (text.includes('proxies:') || text.includes('proxy-groups:') || text.includes('proxy-providers:')) {
        const name = `clipboard_${Date.now()}`;
        const file = await ProfileStore.importContentAsync(context, name, text, current, this.importStrategy);
        if (current()) { this.finishImport(file); }
      } else {
        const file = await ProfileStore.importFromUrl(context, text, current, this.importStrategy);
        if (current()) { this.finishImport(file, this.importAutoUpdate); }
      }
      this.changed();
    } catch (e) {
      if (!current()) { return; }
      this.importError = ImportFailures.label(e as Error, 'prepare');
      if (this.importError === '') { return; }
      this.sheetMode = SHEET_PASTE;
      this.showSheet = true;
    }
    } finally {
      if (request === this.importGeneration) { this.importing = false; this.acceptExternalImport(); }
    }
  }

  /** 下拉刷新：激活配置为 URL 源时重新下载并热重载 */
  private async onPullRefresh(): Promise<void> {
    if (this.refreshing) { return; }
    this.refreshing = true;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const active = ProfileStore.getActiveFile(context);
      if (active.length > 0 && this.isUrlProfile(active)) {
        await this.updateFile(active);
      }
      this.refresh();
    } finally {
      this.refreshing = false;
      this.acceptExternalImport();
    }
  }

  private regionNames(): string[] {
    return REGION_NAMES;
  }

  private regionLabel(name: string): string {
    // Region keys are persisted canonical data. Only their display labels are localized.
    if (name === '香港') { return UiText.get($r('app.string.profile_region_hk')); }
    if (name === '台湾') { return UiText.get($r('app.string.profile_region_tw')); }
    if (name === '日本') { return UiText.get($r('app.string.profile_region_jp')); }
    if (name === '新加坡') { return UiText.get($r('app.string.profile_region_sg')); }
    if (name === '美国') { return UiText.get($r('app.string.profile_region_us')); }
    if (name === '韩国') { return UiText.get($r('app.string.profile_region_kr')); }
    if (name === '英国') { return UiText.get($r('app.string.profile_region_uk')); }
    if (name === '德国') { return UiText.get($r('app.string.profile_region_de')); }
    return name === '未知' ? UiText.get($r('app.string.profile_other_region')) : name;
  }

  @Builder
  ProfileRow(p: ProfileMeta) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.doc')).fontSize(20).fontColor([UI.muted])
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text(p.name).fontSize(17).fontWeight(FontWeight.Medium).fontColor(UI.ink)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            Text(this.strategyBadge(p.strategy))
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(p.strategy === 'smart' ? UI.accentText : UI.muted)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(8)
              .backgroundColor(p.strategy === 'smart' ? UI.soft : UI.paper)
          }.width('100%')
          Text(p.active ? UiText.get($r('app.string.profile_current')) : (this.isUrlProfile(p.file) ? UiText.get($r('app.string.profile_url_type')) : UiText.get($r('app.string.profile_local_type'))))
            .fontSize(13).fontColor(UI.muted)
          if (this.isUrlProfile(p.file)) {
            Text(this.subscription(p).summary).fontSize(13).fontColor(UI.muted).width('100%')
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).accessibilityLevel('no').fontSize(16).fontColor([UI.muted])
      }.padding(18).width('100%')
    }.fontColor(UI.ink).accessibilityText(this.rowAccessibility(p)).accessibilitySelected(p.active).width('100%').constraintSize({ minHeight: 84 }).backgroundColor(UI.surface).borderRadius(24)
      .onClick(() => {
        ProfileDetailBus.current = p.file;
        this.navStack.pushPath({ name: 'profileDetail' });
      })
  }

  @Builder
  DetailAction(label: string, onTap: () => void, enabled: boolean = true) {
    Button({ type: ButtonType.Normal }) {
      Row() {
        Text(label).fontSize(16).fontWeight(FontWeight.Medium).layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).accessibilityLevel('no').fontSize(16).fontColor([UI.muted])
      }.padding(18).width('100%')
    }.width('100%').constraintSize({ minHeight: 72 }).borderRadius(24).backgroundColor(UI.surface).fontColor(UI.ink)
      .enabled(enabled).accessibilityText(label).onClick(onTap)
  }

  @Builder
  ProfileDetail(p: ProfileMeta) {
    Column({ space: 16 }) {
      Scroll() {
        Column({ space: 16 }) {
          Text(p.active ? UiText.get($r('app.string.profile_current')) : UiText.get($r('app.string.profile_details'))).fontSize(13).fontColor(UI.muted).width('100%')
          Text(p.name).fontSize(28).fontWeight(FontWeight.Bold).fontColor(UI.ink).width('100%')
          Text(this.isUrlProfile(p.file) ? UiText.get($r('app.string.profile_url_type')) : UiText.get($r('app.string.profile_local_type'))).fontSize(14).fontColor(UI.muted).width('100%')
          if (this.isUrlProfile(p.file)) {
            Text(this.subscription(p).usage).fontSize(14).fontColor(UI.muted).width('100%')
            Text(this.subscription(p).remaining).fontSize(14).fontColor(UI.muted).width('100%')
            Text(this.subscription(p).expiry).fontSize(14).fontColor(UI.muted).width('100%')
          }
          if (this.isUrlProfile(p.file)) { Text(this.lastUpdated(p.file)).fontSize(14).fontColor(UI.muted).width('100%') }
          Column({ space: 8 }) {
            Row() {
              Text('分流策略').fontSize(13).fontColor(UI.muted).layoutWeight(1)
              Text(this.strategyBadge(p.strategy)).fontSize(12).fontColor(p.strategy === 'smart' ? UI.accentText : UI.muted)
            }.width('100%')
            Row({ space: 6 }) {
              Button('原配置')
                .layoutWeight(1)
                .constraintSize({ minHeight: 44 })
                .fontSize(14)
                .backgroundColor(p.strategy === 'original' ? UI.action : UI.soft)
                .fontColor(p.strategy === 'original' ? UI.onAccent : UI.ink)
                .enabled(!this.switchingStrategy)
                .onClick(() => { this.switchProfileStrategy(p, 'original'); })
              Button('策星 Smart')
                .layoutWeight(1)
                .constraintSize({ minHeight: 44 })
                .fontSize(14)
                .backgroundColor(p.strategy === 'smart' ? UI.action : UI.soft)
                .fontColor(p.strategy === 'smart' ? UI.onAccent : UI.ink)
                .enabled(!this.switchingStrategy)
                .onClick(() => { this.switchProfileStrategy(p, 'smart'); })
            }.width('100%')
          }.width('100%').padding(14).backgroundColor(UI.surface).borderRadius(20)
          if (this.updateFeedback[p.file] !== undefined) {
            Text(this.updateFeedback[p.file]).fontSize(14).fontColor(UI.error).width('100%')
            if (p.active) {
              Button(this.updatingFile === p.file ? UiText.get($r('app.string.profile_updating')) : UiText.get($r('app.string.profile_retry_auto'))).backgroundColor(UI.soft).fontColor(UI.ink).width('100%').constraintSize({ minHeight: 48 })
                .enabled(this.updatingFile.length === 0).onClick(() => { this.retryAutomatic(p); })
            }
          }
          if (!p.active) {
            Button(UiText.get($r('app.string.profile_enable'))).width('100%').constraintSize({ minHeight: 56 }).backgroundColor(UI.action).fontColor(UI.onAccent)
              .enabled(!this.activating && this.updatingFile.length === 0).onClick(() => this.activate(p))
          }
          if (this.isUrlProfile(p.file)) {
            Button(this.updatingFile === p.file ? UiText.get($r('app.string.profile_updating')) : UiText.get($r('app.string.profile_update')))
              .width('100%').constraintSize({ minHeight: 56 }).backgroundColor(UI.soft).fontColor(UI.ink).enabled(!this.activating && this.updatingFile.length === 0)
              .onClick(() => this.updateProfile(p))
          }
          Button(this.moreActions ? UiText.get($r('app.string.profile_less')) : UiText.get($r('app.string.profile_more'))).backgroundColor(UI.soft).fontColor(UI.ink)
            .constraintSize({ minHeight: 48 }).width('100%')
            .accessibilityDescription(this.moreActions ? UiText.get($r('app.string.profile_expanded')) : UiText.get($r('app.string.profile_collapsed')))
            .onClick(() => { this.moreActions = !this.moreActions; })
          if (this.moreActions) {
          this.DetailAction(UiText.get($r('app.string.profile_rename')), () => {
            this.renameTarget = p.file;
            this.renameInput = p.name;
            this.sheetMode = SHEET_RENAME;
            this.showSheet = true;
          })
          this.DetailAction(this.exporting ? UiText.get($r('app.string.profile_exporting')) : UiText.get($r('app.string.profile_export')), () => { this.confirmExport(p); }, !this.exporting)
            if (this.isUrlProfile(p.file)) {
            this.DetailAction(UiText.get($r('app.string.profile_copy_url')), () => {
              this.copyOrigin(getContext(this) as common.UIAbilityContext, p.file);
            })
            }
          Button(UiText.get($r('app.string.profile_remove'))).width('100%').constraintSize({ minHeight: 48 }).backgroundColor(Color.Transparent)
            .fontColor(UI.error).onClick(() => this.confirmDelete(p))
          }
        }.width('100%').padding({ bottom: 12 })
      }.width('100%').layoutWeight(1).scrollBar(BarState.Off)
    }.width('100%').height('100%')
  }

  @Builder
  ImportEntry(icon: Resource, label: string, onTap: () => void) {
    Row({ space: 12 }) {
      SymbolGlyph(icon).accessibilityLevel('no')
        .fontSize(20)
        .fontColor([UI.muted])
      Text(label)
        .fontSize(15)
        .fontColor(UI.ink)
        .layoutWeight(1)
      SymbolGlyph($r('sys.symbol.chevron_right')).accessibilityLevel('no')
        .fontSize(16)
        .fontColor([UI.muted])
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ top: 14, bottom: 14, left: 20, right: 20 })
    .stateStyles({
      pressed: { .backgroundColor(UI.soft) },
      normal: { .backgroundColor(Color.Transparent) }
    })
    .onClick(() => {
      onTap();
    })
  }

  @Builder
  ImportMenuSheet() {
    Column({ space: 0 }) {
      Text(UiText.get($r('app.string.profile_add')))
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(UI.ink)
        .width('100%')
        .padding({ top: 20, left: 20, right: 20, bottom: 8 })
      this.ImportEntry($r('sys.symbol.qrcode'), UiText.get($r('app.string.profile_scan')), () => { this.scanInput(); })
      this.ImportEntry($r('sys.symbol.link'), UiText.get($r('app.string.profile_link')), () => {
        this.sheetMode = SHEET_URL;
      })
      this.ImportEntry($r('sys.symbol.folder'), UiText.get($r('app.string.profile_file')), () => {
        this.showSheet = false;
        this.sheetMode = SHEET_NONE;
        this.pickLocalFileForConfirm();
      })
      this.ImportEntry($r('sys.symbol.text_clipboard'), UiText.get($r('app.string.profile_clipboard')), () => {
        this.showSheet = false;
        this.sheetMode = SHEET_NONE;
        this.importClipboard();
      })
      Row()
        .height(16)
    }
    .width('100%')
    .backgroundColor(UI.surface)
    .borderRadius(24)
  }

  @Builder
  ImportStrategyPicker(showAutoUpdate: boolean) {
    Column({ space: 8 }) {
      Text('导入策略').fontSize(13).fontColor(UI.muted).width('100%')
      Button({ type: ButtonType.Normal }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text('自动判定（推荐）').fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor(this.importStrategy === 'auto' ? UI.accentText : UI.ink)
            Text('仅节点用 Smart，完整配置沿用原规则').fontSize(12).fontColor(UI.muted)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          if (this.importStrategy === 'auto') {
            SymbolGlyph($r('sys.symbol.checkmark')).fontSize(15).fontColor([UI.accentText])
          }
        }.width('100%').padding({ left: 12, right: 12, top: 10, bottom: 10 })
      }.width('100%').borderRadius(14).backgroundColor(this.importStrategy === 'auto' ? UI.soft : Color.Transparent)
        .onClick(() => { this.importStrategy = 'auto'; })
      Row({ space: 8 }) {
        Button('策星 Smart')
          .layoutWeight(1).constraintSize({ minHeight: 40 }).fontSize(13)
          .backgroundColor(this.importStrategy === 'smart' ? UI.action : UI.soft)
          .fontColor(this.importStrategy === 'smart' ? UI.onAccent : UI.ink)
          .onClick(() => { this.importStrategy = 'smart'; })
        Button('沿用原配置')
          .layoutWeight(1).constraintSize({ minHeight: 40 }).fontSize(13)
          .backgroundColor(this.importStrategy === 'original' ? UI.action : UI.soft)
          .fontColor(this.importStrategy === 'original' ? UI.onAccent : UI.ink)
          .onClick(() => { this.importStrategy = 'original'; })
      }.width('100%')
      if (showAutoUpdate) {
        Row() {
          Text('每 24 小时自动更新').fontSize(14).fontColor(UI.ink).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.importAutoUpdate })
            .selectedColor(UI.accent)
            .onChange((v: boolean) => { this.importAutoUpdate = v; })
        }.width('100%').padding({ top: 6, left: 4, right: 4 })
      }
    }.width('100%').padding(12).borderRadius(16).backgroundColor(UI.paper)
  }

  @Builder
  UrlImportDialog() {
    Column({ space: 14 }) {
      Text(UiText.get($r('app.string.profile_import_url')))
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(UI.ink)
      TextInput({ placeholder: 'https://example.com/sub.yaml', text: this.inputUrl }).accessibilityText(UiText.get($r('app.string.profile_link')))
        .constraintSize({ minHeight: 48 })
        .width('100%')
        .onChange((v: string) => {
          this.inputUrl = v;
        })
      this.ImportStrategyPicker(true)
      if (this.importError.length > 0) {
        Text(this.importError).fontSize(14).fontColor(UI.error).width('100%')
      }
      Row({ space: 12 }) {
        Button(UiText.get($r('app.string.profile_cancel')))
          .constraintSize({ minHeight: 48 })
          .enabled(!this.importing)
          .layoutWeight(1)
          .backgroundColor(UI.soft)
          .fontColor(UI.ink)
          .onClick(() => { this.cancelImport(); })
        Button(this.importing ? UiText.get($r('app.string.profile_importing')) : UiText.get($r('app.string.profile_import')))
          .constraintSize({ minHeight: 48 })
          .backgroundColor(UI.action).fontColor(UI.onAccent)
          .layoutWeight(1)
          .enabled(!this.importing)
          .onClick(() => this.importUrl())
      }
      .width('100%')
    }
    .padding(20)
    .backgroundColor(UI.surface)
    .borderRadius(24)
  }

  @Builder
  RenameSheet() {
    Column({ space: 14 }) {
      Text(UiText.get($r('app.string.profile_rename_title')))
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(UI.ink)
      TextInput({ placeholder: UiText.get($r('app.string.profile_new_name')), text: this.renameInput })
        .constraintSize({ minHeight: 48 })
        .width('100%')
        .onChange((v: string) => {
          this.renameInput = v;
        })
      Row({ space: 12 }) {
        Button(UiText.get($r('app.string.profile_cancel'))).constraintSize({ minHeight: 48 })
          .layoutWeight(1)
          .backgroundColor(UI.soft)
          .fontColor(UI.ink)
          .onClick(() => {
            this.showSheet = false;
            this.sheetMode = SHEET_NONE;
            this.renameTarget = '';
            this.renameInput = '';
          })
        Button(UiText.get($r('app.string.profile_confirm')))
          .constraintSize({ minHeight: 48 }).backgroundColor(UI.action).fontColor(UI.onAccent)
          .layoutWeight(1)
          .onClick(() => {
            this.doRename();
          })
      }
      .width('100%')
    }
    .padding(20)
    .backgroundColor(UI.surface)
    .borderRadius(24)
  }

  private async importPaste(): Promise<void> {
    if (this.importing || this.inputPaste.trim().length === 0) { return; }
    this.importing = true;
    this.importError = '';
    const page = this.pageGeneration; const request = ++this.importGeneration;
    const current = (): boolean => this.pageVisible && page === this.pageGeneration && request === this.importGeneration;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const text = this.inputPaste.trim();
      const isUrl = /^https?:\/\//.test(text);
      const file = isUrl
        ? await ProfileStore.importFromUrl(context, text, current, this.importStrategy)
        : await ProfileStore.importContentAsync(context, `clipboard_${Date.now()}`, text, current, this.importStrategy);
      if (!current()) { return; }
      this.inputPaste = '';
      this.finishImport(file, isUrl && this.importAutoUpdate);
    } catch (e) {
      if (!current()) { return; }
      this.importError = ImportFailures.label(e as Error, 'prepare');
    } finally {
      if (request === this.importGeneration) { this.importing = false; this.acceptExternalImport(); }
    }
  }

  @Builder
  PasteSheet() {
    Column({ space: 16 }) {
      Text(UiText.get($r('app.string.profile_paste_title'))).fontSize(20).fontWeight(FontWeight.Medium).fontColor(UI.ink)
      TextArea({ text: this.inputPaste, placeholder: UiText.get($r('app.string.profile_paste_placeholder')) }).height(140)
        .fontSize(14).onChange((value: string) => { this.inputPaste = value; })
      this.ImportStrategyPicker(/^https?:\/\//.test(this.inputPaste.trim()))
      if (this.importError.length > 0) {
        Text(this.importError).fontSize(14).fontColor(UI.error)
      }
      Button(this.importing ? UiText.get($r('app.string.profile_importing')) : UiText.get($r('app.string.profile_import'))).width('100%').constraintSize({ minHeight: 56 })
        .backgroundColor(UI.action).fontColor(UI.onAccent).enabled(!this.importing).onClick(() => this.importPaste())
    }.padding(24).width('100%')
  }

  private sharedFileName(): string {
    if (this.sharedFileUri.length === 0) { return ''; }
    const seg = this.sharedFileUri.split('/').pop() ?? '';
    try { return decodeURIComponent(seg); } catch (_) { return seg; }
  }

  @Builder
  SharedFileSheet() {
    Column({ space: 16 }) {
      Text(UiText.get($r('app.string.profile_import_file_title'))).fontSize(21).fontWeight(FontWeight.Bold).fontColor(UI.ink)
      if (this.sharedFileName().length > 0) {
        Text(this.sharedFileName()).fontSize(13).fontColor(UI.muted)
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      }
      this.ImportStrategyPicker(false)
      Button(this.importing ? UiText.get($r('app.string.profile_importing')) : UiText.get($r('app.string.profile_import'))).backgroundColor(UI.action).fontColor(UI.onAccent).width('100%').constraintSize({ minHeight: 48 })
        .enabled(!this.importing).onClick(() => { this.importFile(this.sharedFileUri); })
      Button(UiText.get($r('app.string.profile_cancel'))).width('100%').constraintSize({ minHeight: 48 }).backgroundColor(UI.soft).fontColor(UI.ink)
        .onClick(() => {
          this.cancelImport();
        })
    }.width('100%').padding(24)
  }

  @Builder
  ReadySheet() {
    Column({ space: 20 }) {
      Text(UiText.get($r('app.string.profile_imported'))).fontSize(24).fontWeight(FontWeight.Bold).fontColor(UI.ink)
      Text(this.importedFile.replace(/\.(yaml|yml)$/, '')).fontSize(16).fontColor(UI.muted)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      if (this.importError.length > 0) {
        Text(this.importError).fontSize(14).fontColor(UI.error).width('100%')
      }
      Button(this.activating ? UiText.get($r('app.string.profile_enabling')) : UiText.get($r('app.string.profile_enable_connect')))
        .width('100%').constraintSize({ minHeight: 56 }).backgroundColor(UI.action).fontColor(UI.onAccent)
        .enabled(!this.activating).onClick(() => { this.activateAndConnect(); })
      Button(UiText.get($r('app.string.profile_enable_later'))).width('100%').constraintSize({ minHeight: 48 }).backgroundColor(UI.soft).fontColor(UI.accentText)
        .onClick(() => {
          this.activationRequest++;
          this.showSheet = false; this.sheetMode = SHEET_NONE;
        })
    }.padding(24).width('100%')
  }

  @Builder
  MainSheet() {
    if (this.sheetMode === SHEET_IMPORT) { this.ImportMenuSheet() }
    else if (this.sheetMode === SHEET_URL) { this.UrlImportDialog() }
    else if (this.sheetMode === SHEET_RENAME) { this.RenameSheet() }
    else if (this.sheetMode === SHEET_SHARED_FILE) { this.SharedFileSheet() }
    else if (this.sheetMode === SHEET_READY) { this.ReadySheet() }
    else if (this.sheetMode === SHEET_PASTE) { this.PasteSheet() }
  }

  build() {
    Column({ space: 16 }) {
      if (this.recoveryNeeded) {
        Text(this.recoveryFailure === 'committed-pending' ? UiText.get($r('app.string.apply_feedback_committed')) : UiText.get($r('app.string.profile_uncertain'))).fontSize(14).fontColor(UI.error).width('100%')
        Button(this.recovering ? UiText.get($r('app.string.profile_recovering')) : UiText.get($r('app.string.profile_recover'))).backgroundColor(UI.soft).fontColor(UI.ink).width('100%').constraintSize({ minHeight: 48 })
          .enabled(!this.recovering).onClick(() => { this.confirmRecovery(); })
      }
      if (this.selectedFile.length > 0) {
        ForEach(this.profiles.filter((p: ProfileMeta) => p.file === this.selectedFile), (p: ProfileMeta) => {
          this.ProfileDetail(p)
        }, (p: ProfileMeta) => this.detailKey(p))
      } else {
        Row() {
          Text(UiText.get($r('app.string.profile_tab'))).fontSize(26).fontWeight(FontWeight.Bold).fontColor(UI.ink).layoutWeight(1)
          Button(UiText.get($r('app.string.profile_add_short'))).constraintSize({ minHeight: 48 }).fontSize(14).backgroundColor(UI.soft).fontColor(UI.accentText)
            .onClick(() => { this.sheetMode = SHEET_IMPORT; this.importError = ''; this.showSheet = true; })
        }.width('100%').margin({ top: 16, bottom: 12 })
        if (this.profiles.length === 0) {
          Column({ space: 20 }) {
            Text(UiText.get($r('app.string.profile_import_title'))).fontSize(32).fontWeight(FontWeight.Bold).fontColor(UI.ink).width('100%')
            this.ImportEntry($r('sys.symbol.qrcode'), UiText.get($r('app.string.profile_scan')), () => { this.scanInput(); })
            this.ImportEntry($r('sys.symbol.link'), UiText.get($r('app.string.profile_link')), () => {
              this.sheetMode = SHEET_URL; this.showSheet = true;
            })
            this.ImportEntry($r('sys.symbol.folder'), UiText.get($r('app.string.profile_file')), () => { this.pickLocalFileForConfirm(); })
            this.ImportEntry($r('sys.symbol.text_clipboard'), UiText.get($r('app.string.profile_clipboard')), () => { this.importClipboard(); })
          }.padding(20).width('100%').backgroundColor(UI.surface).borderRadius(28)
        } else {
          Refresh({ refreshing: $$this.refreshing }) {
            List({ space: 12 }) {
              ForEach(this.profiles, (p: ProfileMeta) => {
                ListItem() { this.ProfileRow(p) }
              }, (p: ProfileMeta) => this.detailKey(p))
            }.width('100%').scrollBar(BarState.Off)
          }.onRefreshing(() => { this.onPullRefresh(); }).width('100%').layoutWeight(1)
        }
      }
    }.width('100%').height('100%').padding({ left: 24, right: 24, bottom: 12 })
      .backgroundColor(UI.paper).constraintSize({ maxWidth: 760 }).alignSelf(ItemAlign.Center)
      .bindSheet($$this.showSheet, this.MainSheet(), { height: SheetSize.FIT_CONTENT,
        onDisappear: () => {
          if (!this.showSheet) {
            this.sheetMode = SHEET_NONE;
            this.releaseExternalImport();
            this.acceptExternalImport();
          }
        },
        shouldDismiss: (dismiss: SheetDismiss) => {
          if (!this.importing && !this.activating) {
            this.importGeneration++; this.importing = false; this.activationRequest++;
            dismiss.dismiss();
          }
        } })
  }
}
