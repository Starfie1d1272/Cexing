import { UiText } from '../lib/UiText';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { VpnController, VpnStatus } from '../lib/VpnController';
import { CoreApi, ManagedStatus, TrafficMsg, formatRate } from '../lib/CoreApi';
import {
  ProfileStore,
  AiPolicy,
  AiPolicyMode,
  AiServiceOverrides
} from '../lib/ProfileStore';
import { ManagedRouting } from '../lib/ManagedRouting';
import { ProxyNameParser } from '../lib/ProxyNameParser';
import { Settings } from '../lib/Settings';
import { TrafficLedger, TrafficSnapshot, formatBytes } from '../lib/TrafficLedger';
import { AiEgressSheet } from './AiEgressSheet';
import { LiveViewKeeper } from '../lib/LiveViewKeeper';
import { AppRuntime } from '../lib/AppRuntime';
import { NativeTheme as UI } from './NativeTheme';
import { ProfileDetailBus } from './ProfilePage';

const MODE_LABELS: string[] = [
  UiText.get($r('app.string.mode_rule')),
  UiText.get($r('app.string.mode_global')),
  UiText.get($r('app.string.mode_direct'))
];
const MODE_VALUES: string[] = ['rule', 'global', 'direct'];
let notificationGuideShown = false;


@Component
export struct HomePage {
  @Consume('rootVisible') @Watch('onVisibilityChanged') rootVisible: boolean;
  @Consume('profileRevision') @Watch('onProfilesChanged') profileRevision: number;
  @Consume('nav') navStack: NavPathStack;
  @Consume('tabJump') tabJump: number;
  @Consume('tab') @Watch('onTabVisible') currentVisibleTab: number;
  @StorageLink('appForeground') @Watch('onVisibilityChanged') appForeground: boolean = true;
  @StorageLink('managedStatusEpoch') @Watch('onManagedStatusEpoch') managedStatusEpoch: number = 0;
  @StorageLink('managedReloadError') managedReloadError: string = '';

  @State status: VpnStatus = VpnController.status;
  @State activeFile: string = '';
  @State profileName: string = UiText.get($r('app.string.state_not_imported'));
  @State hasProfile: boolean = false;
  @State aiPolicyMode: AiPolicyMode = 'auto';
  @State aiFixedProxy: string = '';
  @State aiServiceOverrides: AiServiceOverrides = {};
  @State managedStatus: ManagedStatus | null = null;
  @State upRate: string = '—';
  @State downRate: string = '—';
  @State todayTotalText: string = '';
  @State mode: string = 'rule';
  @State stageWidth: number = 340;
  @State wide: boolean = false;
  @State stageHeight: number = 174;
  @State shortWindow: boolean = false;
  @State startFailed: boolean = false;

  // AI Egress bindSheet state
  @State showAiSheet: boolean = false;
  @State aiNodes: string[] = [];
  @State aiNodesLoading: boolean = false;
  @State aiSaving: boolean = false;
  @State aiPickerTarget: string = ''; // '' | 'default' | 'openai' | 'claude' | 'gemini'

  private lastTrafficAt: number = 0;
  private freshnessTimer: number = -1;
  private stopRequest: number = 0;
  private watcher: CoreApi.TrafficWatcher = new CoreApi.TrafficWatcher();
  private offTrafficLedger: (() => void) | null = null;
  private visible: boolean = false;
  private notificationGuideChecked: boolean = false;

  private listener: (status: VpnStatus) => void = (status: VpnStatus) => {
    if ((status === VpnStatus.Connecting || status === VpnStatus.Connected) &&
      (this.status === VpnStatus.Disconnected || this.status === VpnStatus.Disconnecting)) {
      this.stopRequest++;
    }
    this.status = status;
    if (status === VpnStatus.Disconnected && VpnController.getLastStartFailure() === null) {
      this.startFailed = false;
    }
    if (this.visible) {
      this.refreshTraffic();
      if (status === VpnStatus.Connected) {
        this.refreshManagedStatus();
        this.maybeShowNotificationGuide();
      }
      this.showStartFailure();
    }
  };

  private isPageActive(): boolean {
    return this.visible && this.rootVisible && this.currentVisibleTab === 0 && this.appForeground;
  }

  private showStartFailure(): void {
    const message = VpnController.consumeLastStartError();
    if (message.length > 0) {
      this.startFailed = true;
      promptAction.showToast({ message: UiText.get($r('app.string.failure_start_detail'), message), duration: 3000 });
    }
  }

  aboutToAppear(): void {
    this.visible = true;
    this.status = VpnController.status;
    VpnController.onChanged(this.listener);
    this.offTrafficLedger = TrafficLedger.onChanged((snap: TrafficSnapshot) => {
      if (this.visible) {
        this.applyTrafficSummary(snap);
      }
    });
    this.showStartFailure();
    this.refreshProfile();
    this.refreshTrafficSummary();
    this.refreshTraffic();
    this.maybeShowNotificationGuide();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.stopRequest++;
    VpnController.offChanged(this.listener);
    if (this.offTrafficLedger !== null) {
      this.offTrafficLedger();
      this.offTrafficLedger = null;
    }
    this.stopTrafficAndTimer();
  }

  private applyTrafficSummary(snap: TrafficSnapshot): void {
    const todayTotal = snap.todayUp + snap.todayDown;
    this.todayTotalText = todayTotal > 0 ? formatBytes(todayTotal) : '';
  }

  private refreshTrafficSummary(): void {
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      this.applyTrafficSummary(TrafficLedger.load(ctx));
    } catch (_) {}
  }

  private onProfilesChanged(): void {
    if (this.visible && this.currentVisibleTab === 0) {
      this.refreshProfile();
    }
  }

  private onManagedStatusEpoch(): void {
    if (this.visible && this.currentVisibleTab === 0) {
      this.refreshProfile();
    }
  }

  private onVisibilityChanged(): void {
    if (!this.isPageActive()) {
      this.stopRequest++;
    } else {
      this.refreshProfile();
      this.refreshTrafficSummary();
    }
    this.refreshTraffic();
    this.maybeShowNotificationGuide();
  }

  private onTabVisible(): void {
    if (this.currentVisibleTab !== 0) {
      this.stopRequest++;
    } else {
      this.refreshProfile();
      this.refreshTrafficSummary();
    }
    this.refreshTraffic();
    this.maybeShowNotificationGuide();
  }

  private notificationGuideAvailable(): boolean {
    return this.isPageActive() && VpnController.status === VpnStatus.Connected;
  }

  private async maybeShowNotificationGuide(): Promise<void> {
    if (!this.notificationGuideAvailable() || this.notificationGuideChecked || notificationGuideShown) { return; }
    this.notificationGuideChecked = true;
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const settings = Settings.load(context);
      if (!settings.keepAlive || settings.notificationGuideSeen) { return; }
      const enabled = await LiveViewKeeper.notificationEnabled();
      if (enabled === true) { return; }
      if (enabled === null || !this.notificationGuideAvailable()) {
        this.notificationGuideChecked = false;
        return;
      }
      const latest = Settings.load(context);
      if (!latest.keepAlive || latest.notificationGuideSeen || notificationGuideShown) { return; }
      this.getUIContext().showAlertDialog({
        title: UiText.get($r('app.string.background_notification_guide_title')),
        message: UiText.get($r('app.string.background_notification_guide_message')),
        primaryButton: { value: UiText.get($r('app.string.background_notification_later')), action: () => {} },
        secondaryButton: {
          value: UiText.get($r('app.string.background_notification_enable')),
          action: () => {
            if (this.notificationGuideAvailable() && Settings.load(context).keepAlive) {
              LiveViewKeeper.requestNotificationPermission(context).catch(() => {});
            }
          }
        }
      });
      notificationGuideShown = true;
      latest.notificationGuideSeen = true;
      Settings.save(context, latest, ['notificationGuideSeen']).catch(() => {});
    } catch (_) { this.notificationGuideChecked = false; }
  }

  private refreshProfile(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    const file = ProfileStore.getActiveFile(ctx);
    this.activeFile = file;
    this.hasProfile = file.length > 0;
    const activeMeta = this.hasProfile
      ? ProfileStore.list(ctx).find((meta) => meta.file === file) : undefined;
    this.profileName = this.hasProfile
      ? (activeMeta !== undefined ? activeMeta.name : UiText.get($r('app.string.state_not_imported')))
      : UiText.get($r('app.string.state_not_imported'));
    if (this.hasProfile) {
      const routing = ProfileStore.getProfileRouting(ctx, file);
      this.aiPolicyMode = routing.aiPolicy.mode;
      this.aiFixedProxy = routing.aiPolicy.fixedProxy ?? '';
      this.aiServiceOverrides = routing.aiPolicy.serviceOverrides ?? {};
    } else {
      this.aiPolicyMode = 'auto';
      this.aiFixedProxy = '';
      this.aiServiceOverrides = {};
      this.managedStatus = null;
    }
    const saved = Settings.load(ctx).mode;
    if (MODE_VALUES.indexOf(saved) >= 0) {
      this.mode = saved;
    } else {
      this.mode = 'rule';
    }
    if (this.status === VpnStatus.Connected) {
      CoreApi.getConfigs().then((config) => {
        if (config !== null && this.visible) {
          this.mode = config.mode;
          if (MODE_VALUES.indexOf(config.mode) >= 0) {
            const current = Settings.load(ctx);
            if (current.mode !== config.mode) {
              current.mode = config.mode;
              Settings.save(ctx, current, ['mode']).catch(() => {});
            }
          }
        }
      });
      this.refreshManagedStatus();
    }
  }

  private refreshManagedStatus(): void {
    if (this.status !== VpnStatus.Connected) {
      return;
    }
    const file = this.activeFile;
    CoreApi.getManagedStatus().then((ms: ManagedStatus | null) => {
      if (!this.visible || this.activeFile !== file || ms === null) {
        return;
      }
      this.managedStatus = ms;
    });
  }

  private stopTrafficAndTimer(): void {
    this.watcher.stop();
    if (this.freshnessTimer >= 0) {
      clearInterval(this.freshnessTimer);
      this.freshnessTimer = -1;
    }
  }

  private refreshTraffic(): void {
    this.stopTrafficAndTimer();
    this.upRate = '—';
    this.downRate = '—';
    this.lastTrafficAt = 0;
    if (this.isPageActive() && this.status === VpnStatus.Connected) {
      this.watcher.start((traffic: TrafficMsg) => {
        this.lastTrafficAt = Date.now();
        this.upRate = formatRate(traffic.up);
        this.downRate = formatRate(traffic.down);
      }, (): boolean => this.isPageActive());
      this.freshnessTimer = setInterval(() => {
        if (this.lastTrafficAt > 0 && Date.now() - this.lastTrafficAt > 4000) {
          this.upRate = '—';
          this.downRate = '—';
        }
      }, 1000);
    }
  }

  private async stopVpn(ctx: common.UIAbilityContext): Promise<void> {
    const request = ++this.stopRequest;
    let completed = false;
    try {
      completed = await VpnController.stop(ctx);
    } catch (_) {}
    if (request !== this.stopRequest) { return; }
    if (!completed) {
      promptAction.showToast({ message: UiText.get($r('app.string.entry_disconnect_unconfirmed')), duration: 3000 });
    }
  }

  private async toggle(): Promise<void> {
    AppRuntime.cancelRestore();
    const ctx = getContext(this) as common.UIAbilityContext;
    if (this.status === VpnStatus.Disconnected) {
      if (VpnController.stopUnconfirmed()) {
        this.stopVpn(ctx);
        return;
      }
      const file = ProfileStore.getActiveFile(ctx);
      if (file.length === 0) {
        this.tabJump = 1;
        return;
      }
      const request = this.stopRequest;
      this.startFailed = false;
      if (request !== this.stopRequest || !this.isPageActive() ||
        VpnController.status !== VpnStatus.Disconnected ||
        ProfileStore.getActiveFile(ctx) !== file) { return; }
      VpnController.start(ctx);
    } else if (this.status === VpnStatus.Connecting || this.status === VpnStatus.Connected) {
      this.stopVpn(ctx);
    }
  }

  private async changeMode(index: number): Promise<void> {
    const next = MODE_VALUES[index];
    if (this.status === VpnStatus.Connected && !(await CoreApi.patchMode(next))) {
      promptAction.showToast({ message: UiText.get($r('app.string.failure_mode_change')) });
      return;
    }
    this.mode = next;
    const ctx = getContext(this) as common.UIAbilityContext;
    const settings = Settings.load(ctx);
    settings.mode = next;
    try { await Settings.save(ctx, settings, ['mode']); }
    catch (_) { promptAction.showToast({ message: UiText.get($r('app.string.failure_mode_save')) }); }
  }

  private aiBarText(): string {
    if (this.mode !== 'rule') {
      return UiText.get($r('app.string.home_ai_bar_unavailable'));
    }
    if (this.aiPolicyMode === 'paused') {
      return UiText.get($r('app.string.home_ai_bar_paused'));
    }
    if (this.aiPolicyMode === 'fixed' && this.aiFixedProxy.length > 0) {
      return UiText.get($r('app.string.home_ai_bar_fixed'), this.aiFixedProxy);
    }
    if (this.status === VpnStatus.Connected && this.managedStatus?.aiStatus === 'needs_selection') {
      return UiText.get($r('app.string.home_ai_bar_needs_selection'));
    }
    return UiText.get($r('app.string.home_ai_bar_auto'));
  }

  private openAiSheet(): void {
    this.aiPickerTarget = '';
    this.showAiSheet = true;
    this.loadAiNodes();
  }

  private loadLocalProfileNodes(file: string): string[] {
    if (file.length === 0) {
      return [];
    }
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const content = ProfileStore.getProfileContent(ctx, file);
      if (content === null || content.length === 0) {
        return [];
      }
      const names = ProxyNameParser.extractProxyNames(content);
      names.sort();
      return names;
    } catch (_) {
      return [];
    }
  }

  private async loadAiNodes(): Promise<void> {
    const targetFile = this.activeFile;
    if (this.status !== VpnStatus.Connected) {
      this.aiNodesLoading = false;
      this.aiNodes = this.loadLocalProfileNodes(targetFile);
      return;
    }
    this.aiNodesLoading = true;
    try {
      const managed = this.managedStatus ?? await CoreApi.getManagedStatus();
      if (!this.visible || this.activeFile !== targetFile) {
        return;
      }
      if (managed === null) {
        this.aiNodes = [];
        return;
      }
      const out = managed.proxies.slice();
      out.sort();
      this.aiNodes = out;
    } finally {
      this.aiNodesLoading = false;
    }
  }

  private async saveAiPolicy(nextPolicy: AiPolicy): Promise<void> {
    if (this.aiSaving || this.activeFile.length === 0) {
      return;
    }
    this.aiSaving = true;
    const ctx = getContext(this) as common.UIAbilityContext;
    const file = this.activeFile;
    try {
      const outcome = await ManagedRouting.updateAiPolicy(ctx, file, nextPolicy);
      const current = ProfileStore.getProfileRouting(ctx, file);
      this.aiPolicyMode = current.aiPolicy.mode;
      this.aiFixedProxy = current.aiPolicy.fixedProxy ?? '';
      this.aiServiceOverrides = current.aiPolicy.serviceOverrides ?? {};
      this.profileRevision++;
      if (outcome === 'applied') {
        this.managedReloadError = '';
        if (this.status === VpnStatus.Connected) {
          this.refreshManagedStatus();
          promptAction.showToast({ message: UiText.get($r('app.string.home_ai_applied')), duration: 1500 });
        } else {
          promptAction.showToast({ message: UiText.get($r('app.string.home_ai_saved_offline')), duration: 1500 });
        }
      } else {
        this.managedReloadError = outcome === 'unknown' ? UiText.get($r('app.string.profile_apply_unknown')) :
          UiText.get($r('app.string.home_ai_reload_failed_error'));
        promptAction.showToast({ message: UiText.get($r('app.string.home_ai_reload_reverted')), duration: 2500 });
      }
    } catch (_) {
      promptAction.showToast({ message: UiText.get($r('app.string.failure_save')), duration: 2000 });
    } finally {
      this.aiSaving = false;
    }
  }

  private setTopAiMode(mode: AiPolicyMode, fixedProxy?: string): void {
    const next: AiPolicy = {
      mode: mode,
      serviceOverrides: this.aiServiceOverrides
    };
    if (mode === 'fixed' && fixedProxy !== undefined && fixedProxy.length > 0) {
      next.fixedProxy = fixedProxy;
    }
    this.aiPickerTarget = '';
    this.saveAiPolicy(next);
  }

  private setServiceOverride(serviceKey: string, value: string): void {
    const trimmed = value.trim();
    const nextOpenai = serviceKey === 'openai' ? (trimmed.length > 0 ? trimmed : undefined) : this.aiServiceOverrides.openai;
    const nextClaude = serviceKey === 'claude' ? (trimmed.length > 0 ? trimmed : undefined) : this.aiServiceOverrides.claude;
    const nextGemini = serviceKey === 'gemini' ? (trimmed.length > 0 ? trimmed : undefined) : this.aiServiceOverrides.gemini;
    const nextOverrides: AiServiceOverrides = {};
    if (nextOpenai !== undefined && nextOpenai.length > 0) { nextOverrides.openai = nextOpenai; }
    if (nextClaude !== undefined && nextClaude.length > 0) { nextOverrides.claude = nextClaude; }
    if (nextGemini !== undefined && nextGemini.length > 0) { nextOverrides.gemini = nextGemini; }
    const next: AiPolicy = {
      mode: this.aiPolicyMode,
      fixedProxy: this.aiFixedProxy.length > 0 ? this.aiFixedProxy : undefined,
      serviceOverrides: nextOverrides
    };
    this.aiPickerTarget = '';
    this.saveAiPolicy(next);
  }


  private label(): string {
    if (this.status === VpnStatus.Connected) { return UiText.get($r('app.string.state_connected')); }
    if (this.status === VpnStatus.Connecting) { return UiText.get($r('app.string.state_connecting')); }
    if (this.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.state_disconnecting')); }
    if (VpnController.stopUnconfirmed()) { return UiText.get($r('app.string.entry_disconnect_incomplete')); }
    return this.startFailed ? UiText.get($r('app.string.state_connect_failed')) : UiText.get($r('app.string.state_disconnected'));
  }

  private stateLine(): string {
    if (this.status === VpnStatus.Connected) { return UiText.get($r('app.string.state_connected_actions')); }
    if (this.status === VpnStatus.Connecting) { return UiText.get($r('app.string.state_system_connecting')); }
    if (this.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.state_system_disconnecting')); }
    if (VpnController.stopUnconfirmed()) { return UiText.get($r('app.string.entry_retry_disconnect')); }
    return this.startFailed ? UiText.get($r('app.string.state_retry_diagnostics')) : UiText.get($r('app.string.state_ready_connect'));
  }

  @Builder
  Rate(upload: boolean, label: string) {
    Column({ space: 7 }) {
      Text(label).fontSize(12).fontColor('#C9D3D9')
      Text() {
        Span((upload ? this.upRate : this.downRate).split(' ')[0]).fontSize(28).fontWeight(600)
        Span((upload ? this.upRate : this.downRate).indexOf(' ') >= 0 ?
          ` ${(upload ? this.upRate : this.downRate).split(' ').slice(1).join(' ')}` : '')
          .fontSize(12).fontColor('#C9D3D9')
      }.fontColor(Color.White).fontFeature('tnum')
    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      .accessibilityGroup(true).accessibilityText(`${label} ${upload ? this.upRate : this.downRate}`)
  }

  @Builder
  ConnectionCard() {
    Column() {
      Stack({ alignContent: Alignment.Start }) {
        Polygon().width('100%').height(this.stageHeight)
          .points([[this.stageWidth * 0.87, 0], [this.stageWidth, 0],
            [this.stageWidth, this.stageHeight], [this.stageWidth * 0.64, this.stageHeight]])
          .fill('#EDF0F1').accessibilityLevel('no')
        Polygon().width('100%').height(this.stageHeight)
          .points([[this.stageWidth, this.stageHeight * 0.14], [this.stageWidth, this.stageHeight], [this.stageWidth * 0.74, this.stageHeight]])
          .fill(UI.stage).accessibilityLevel('no')
        Polygon().width('100%').height(this.stageHeight)
          .points([[this.stageWidth * 0.86, this.stageHeight * 0.6], [this.stageWidth * 0.87, this.stageHeight * 0.6],
            [this.stageWidth * 0.75, this.stageHeight], [this.stageWidth * 0.74, this.stageHeight]])
          .fill(this.status === VpnStatus.Connected ? UI.signal : '#AEBCC3').accessibilityLevel('no')
        Column({ space: 13 }) {
          if (!this.shortWindow) {
            Text(UiText.get($r('app.string.home_connection_state'))).fontSize(12).fontColor(UI.stateMuted).margin({ bottom: 5 })
          }
          Text(this.label()).fontSize(36).fontWeight(600, { enableVariableFontWeight: true }).fontColor(UI.stateInk)
          Row({ space: 8 }) {
            if (this.status === VpnStatus.Connecting || this.status === VpnStatus.Disconnecting) {
              LoadingProgress().width(16).height(16).color('#00869B')
            } else {
              Circle().width(7).height(7)
                .fill(this.status === VpnStatus.Connected ? '#00869B' : '#97A6AE')
            }
            Text(this.stateLine()).fontSize(13).fontColor(UI.stateMuted)
          }
        }.alignItems(HorizontalAlign.Start).padding({ left: 24, right: 24, top: this.shortWindow ? 16 : 24,
          bottom: this.shortWindow ? 16 : 24 }).width('74%')
      }.width('100%').constraintSize({ minHeight: this.stageHeight })
        .onAreaChange((_old: Area, area: Area) => { this.stageWidth = Number(area.width); })
      if (this.status === VpnStatus.Connected) {
        Row({ space: 16 }) {
          this.Rate(true, UiText.get($r('app.string.home_upload')))
          Divider().vertical(true).height(48).color('#52616A')
          this.Rate(false, UiText.get($r('app.string.home_download')))
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(15).fontColor(['#9FB0BA']).accessibilityLevel('no')
        }.padding({ top: 18, bottom: 18, left: 24, right: 20 }).width('100%').backgroundColor(UI.stage)
          .accessibilityGroup(true).accessibilityText(UiText.get($r('app.string.home_traffic_description'), this.upRate, this.downRate))
          .onClick(() => { this.navStack.pushPath({ name: 'traffic' }); })
      } else {
        Row({ space: 8 }) {
          Text(this.todayTotalText.length > 0 ? UiText.get($r('app.string.home_traffic_today'), this.todayTotalText) :
            UiText.get($r('app.string.home_traffic_disconnected')))
            .fontSize(12).fontColor('#C9D3D9').layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor(['#9FB0BA']).accessibilityLevel('no')
        }.width('100%').padding({ top: 17, bottom: 17, left: 24, right: 20 }).backgroundColor(UI.stage)
          .onClick(() => { this.navStack.pushPath({ name: 'traffic' }); })
      }
    }.width(this.wide ? '48%' : '100%').backgroundColor(Color.White)
      .borderRadius(28).clip(true).border({ width: 1, color: UI.line })
  }

  @Builder
  PanelEntry() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(18).fontColor([UI.onAccent])
        Column({ space: 4 }) {
          Text(UiText.get($r('app.string.nav_panel'))).fontSize(17).fontWeight(FontWeight.Medium)
          Text(UiText.get($r('app.string.home_panel_actions'))).fontSize(13).fontColor(UI.onAccent)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%').padding(18)
    }.width('100%').constraintSize({ minHeight: 80 }).borderRadius(24)
      .backgroundColor(UI.action).fontColor(UI.onAccent).enabled(this.status === VpnStatus.Connected)
      .onClick(() => { this.navStack.pushPath({ name: 'zashboard' }); })
  }

  @Builder
  AiEgressRow() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 10 }) {
        Circle().width(7).height(7)
          .fill(this.mode !== 'rule' ? UI.muted :
            (this.status === VpnStatus.Connected && this.managedStatus?.aiStatus === 'needs_selection' ? UI.error :
              (this.aiPolicyMode === 'paused' ? UI.muted : UI.accent)))
        Text(this.aiBarText())
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.mode === 'rule' ? UI.ink : UI.muted)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([UI.muted]).accessibilityLevel('no')
      }.width('100%').padding({ left: 16, right: 16, top: 14, bottom: 14 })
    }
    .width('100%')
    .constraintSize({ minHeight: 50 })
    .borderRadius(20)
    .backgroundColor(UI.surface)
    .opacity(this.mode === 'rule' ? 1 : 0.65)
    .enabled(this.mode === 'rule')
    .accessibilityText(this.aiBarText())
    .onClick(() => { this.openAiSheet(); })
  }

  @Builder
  AiEgressSheetBuilder() {
    AiEgressSheet({
      showAiSheet: $showAiSheet,
      aiPickerTarget: $aiPickerTarget,
      aiPolicyMode: this.aiPolicyMode,
      aiFixedProxy: this.aiFixedProxy,
      aiServiceOverrides: this.aiServiceOverrides,
      aiNodes: this.aiNodes,
      aiNodesLoading: this.aiNodesLoading,
      aiSaving: this.aiSaving,
      aiNeedsSelection: this.managedStatus?.aiStatus === 'needs_selection',
      connected: this.status === VpnStatus.Connected,
      onSetTopAiMode: (mode: AiPolicyMode, fixedProxy?: string): void => { this.setTopAiMode(mode, fixedProxy); },
      onSetServiceOverride: (serviceKey: string, value: string): void => { this.setServiceOverride(serviceKey, value); }
    })
  }

  @Builder
  ConnectionTools() {
    Column({ space: 16 }) {
      Row() {
        Text(UiText.get($r('app.string.home_current_profile'))).fontSize(13).fontColor(UI.muted).layoutWeight(1)
        Button(UiText.get($r('app.string.action_manage')), { type: ButtonType.Normal }).constraintSize({ minHeight: 48 }).fontSize(14)
          .backgroundColor(Color.Transparent).fontColor(UI.ink).onClick(() => { this.tabJump = 1; })
      }.width('100%')
      Button({ type: ButtonType.Normal }) {
        Row({ space: 10 }) {
          Column({ space: 6 }) {
            Text(this.profileName).fontSize(17).fontWeight(FontWeight.Medium).fontColor(UI.ink)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([UI.muted]).accessibilityLevel('no')
        }.padding(18).width('100%')
      }.fontColor(UI.ink).width('100%').constraintSize({ minHeight: 80 }).borderRadius(24).backgroundColor(UI.surface)
        .accessibilityText(UiText.get($r('app.string.a11y_current_profile'), this.profileName))
        .onClick(() => {
          const file = ProfileStore.getActiveFile(getContext(this) as common.UIAbilityContext);
          if (file.length === 0) { this.tabJump = 1; return; }
          ProfileDetailBus.current = file;
          this.navStack.pushPath({ name: 'profileDetail' });
        })

      if (this.hasProfile) {
        this.AiEgressRow()
      }

      Row({ space: 4 }) {
        ForEach(MODE_LABELS, (label: string, index: number) => {
          Button(label).layoutWeight(1).constraintSize({ minHeight: 48 }).fontSize(14)
            .backgroundColor(this.mode === MODE_VALUES[index] ? UI.soft : Color.Transparent)
            .fontColor(this.mode === MODE_VALUES[index] ? UI.accentText : UI.muted)
            .accessibilitySelected(this.mode === MODE_VALUES[index])
            .accessibilityDescription(this.status === VpnStatus.Connecting || this.status === VpnStatus.Disconnecting ? this.stateLine() : '')
            .enabled(this.status === VpnStatus.Connected || this.status === VpnStatus.Disconnected)
            .onClick(() => this.changeMode(index))
        }, (label: string) => label)
      }.padding(4).borderRadius(28).backgroundColor(UI.surface).width('100%')

      if (this.managedReloadError.length > 0) {
        Column({ space: 8 }) {
          Text(this.managedReloadError).fontSize(13).fontColor(UI.error).width('100%')
          Row({ space: 8 }) {
            if (this.hasProfile) {
              Button(UiText.get($r('app.string.home_reselect'))).constraintSize({ minHeight: 40 }).fontSize(13)
                .backgroundColor(UI.soft).fontColor(UI.accentText)
                .onClick(() => { this.openAiSheet(); })
            }
            Button(UiText.get($r('app.string.home_open_diagnostics'))).constraintSize({ minHeight: 40 }).fontSize(13)
              .backgroundColor(UI.soft).fontColor(UI.ink)
              .onClick(() => { this.navStack.pushPath({ name: 'diagnostics' }); })
          }
        }.width('100%').padding(14).borderRadius(18).backgroundColor(UI.surface)
      }

      Button({ type: ButtonType.Normal }) {
        Row({ space: 12 }) {
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(18).fontColor([UI.accentText])
          Text(UiText.get($r('app.string.home_check_connection'))).fontSize(16).fontWeight(FontWeight.Medium).fontColor(UI.ink).layoutWeight(1)
        }.width('100%').padding({ left: 18, right: 18 })
      }.fontColor(UI.ink).width('100%').constraintSize({ minHeight: 56 }).borderRadius(20).backgroundColor(UI.surface)
        .accessibilityText(UiText.get($r('app.string.home_check_description')))
        .onClick(() => { this.navStack.pushPath({ name: 'diagnostics' }); })
    }.width(this.wide ? '48%' : '100%').alignItems(HorizontalAlign.Start)
      .margin({ top: this.wide ? 0 : 6 })
  }

  build() {
    Column({ space: 12 }) {
      Text(UiText.get($r('app.string.nav_connection'))).fontSize(26).fontWeight(600, { enableVariableFontWeight: true }).fontColor(UI.ink)
        .width('100%').margin({ top: 16, bottom: 12 })
      Scroll() {
        Column({ space: 20 }) {
          if (!this.hasProfile) {
            Column({ space: 18 }) {
              Text(UiText.get($r('app.string.home_import_profile'))).fontSize(36).fontWeight(FontWeight.Bold).fontColor(UI.ink)
              Text(UiText.get($r('app.string.home_import_description'))).fontSize(14).fontColor(UI.muted).width('100%')
            }.padding(24).width('100%').borderRadius(28).backgroundColor(UI.surface)
          } else {
            if (this.status === VpnStatus.Connected) { this.PanelEntry() }
            Flex({ direction: this.wide ? FlexDirection.Row : FlexDirection.Column,
              justifyContent: FlexAlign.SpaceBetween }) {
              this.ConnectionCard()
              this.ConnectionTools()
            }.width('100%')
            if (this.startFailed && this.status === VpnStatus.Disconnected) {
              Row({ space: 10 }) {
                Button(UiText.get($r('app.string.home_open_diagnostics'))).layoutWeight(1).constraintSize({ minHeight: 44 })
                  .backgroundColor(UI.soft).fontColor(UI.ink)
                  .onClick(() => { this.navStack.pushPath({ name: 'diagnostics' }); })
              }.width('100%')
            }
          }
        }.width('100%').padding({ bottom: 12 })
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)

      // 主按钮位置稳定：无订阅显示“导入订阅”，有订阅显示“连接 / 断开”。
      Button(!this.hasProfile ? UiText.get($r('app.string.action_add_profile')) :
        (this.status === VpnStatus.Disconnected ? (VpnController.stopUnconfirmed() ?
          UiText.get($r('app.string.entry_disconnect_incomplete')) : UiText.get($r('app.string.action_connect_vpn'))) :
          (this.status === VpnStatus.Connecting ? UiText.get($r('app.string.action_cancel_connect')) :
            (this.status === VpnStatus.Disconnecting ? UiText.get($r('app.string.state_disconnecting')) :
              UiText.get($r('app.string.action_disconnect'))))))
        .width('100%').constraintSize({ minHeight: 56 }).fontSize(16).fontWeight(FontWeight.Medium)
        .backgroundColor(this.status === VpnStatus.Connected ? UI.soft : UI.action)
        .fontColor(this.status === VpnStatus.Connected ? UI.accentText : UI.onAccent)
        .accessibilityDescription(this.status === VpnStatus.Disconnecting ? this.stateLine() : '')
        .enabled(this.status !== VpnStatus.Disconnecting)
        .onClick(() => {
          if (!this.hasProfile) {
            this.tabJump = 1;
            return;
          }
          this.toggle();
        })
    }.padding({ left: 24, right: 24, bottom: 12 }).width('100%').height('100%')
      .backgroundColor(UI.paper).constraintSize({ maxWidth: 1120 }).alignSelf(ItemAlign.Center)
      .bindSheet($$this.showAiSheet, this.AiEgressSheetBuilder(), {
        height: SheetSize.LARGE,
        dragBar: true
      })
      .onAreaChange((_old: Area, area: Area) => {
        this.wide = Number(area.width) >= 700;
        const scale = (getContext(this) as common.UIAbilityContext).config.fontSizeScale ?? 1;
        this.shortWindow = Number(area.height) <= 400;
        this.stageHeight = (this.shortWindow ? 134 : 174) + Math.max(0, scale - 1) * 160;
      })
  }
}
