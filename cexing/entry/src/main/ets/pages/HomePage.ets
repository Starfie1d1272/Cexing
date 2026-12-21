import { UiText } from '../lib/UiText';
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { VpnController, VpnStatus } from '../lib/VpnController';
import { CoreApi, ManagedStatus, ProxyInfo, TrafficMsg, formatRate } from '../lib/CoreApi';
import {
  ProfileStore,
  ProfileStrategy,
  AiPolicy,
  AiPolicyMode,
  AiServiceOverrides
} from '../lib/ProfileStore';
import { ManagedRouting } from '../lib/ManagedRouting';
import { Settings } from '../lib/Settings';
import { BackgroundNotice } from './BackgroundNotice';
import { AppRuntime } from '../lib/AppRuntime';
import { NativeTheme as UI } from './NativeTheme';
import { ProfileDetailBus } from './ProfilePage';

const MODE_LABELS: string[] = [
  UiText.get($r('app.string.mode_rule')),
  UiText.get($r('app.string.mode_global')),
  UiText.get($r('app.string.mode_direct'))
];
const MODE_VALUES: string[] = ['rule', 'global', 'direct'];

const GROUP_TYPES: string[] = [
  'Selector',
  'URLTest',
  'Fallback',
  'LoadBalance',
  'Smart',
  'Relay',
  'Direct',
  'Reject',
  'RejectDrop',
  'Compatible',
  'Pass'
];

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
  @State strategy: ProfileStrategy = 'original';
  @State aiPolicyMode: AiPolicyMode = 'auto';
  @State aiFixedProxy: string = '';
  @State aiServiceOverrides: AiServiceOverrides = {};
  @State managedStatus: ManagedStatus | null = null;
  @State upRate: string = '—';
  @State downRate: string = '—';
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
  private watcher: CoreApi.StreamWatcher<TrafficMsg> = new CoreApi.StreamWatcher<TrafficMsg>();
  private visible: boolean = false;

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
    this.showStartFailure();
    this.refreshProfile();
    this.refreshTraffic();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.stopRequest++;
    VpnController.offChanged(this.listener);
    this.stopTrafficAndTimer();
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
    }
    this.refreshTraffic();
  }

  private onTabVisible(): void {
    if (this.currentVisibleTab !== 0) {
      this.stopRequest++;
    } else {
      this.refreshProfile();
    }
    this.refreshTraffic();
  }

  private refreshProfile(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    const file = ProfileStore.getActiveFile(ctx);
    this.activeFile = file;
    this.hasProfile = file.length > 0;
    this.profileName = this.hasProfile ? file.replace(/\.(yaml|yml)$/i, '') : UiText.get($r('app.string.state_not_imported'));
    if (this.hasProfile) {
      const routing = ProfileStore.getProfileRouting(ctx, file);
      this.strategy = routing.strategy;
      this.aiPolicyMode = routing.aiPolicy.mode;
      this.aiFixedProxy = routing.aiPolicy.fixedProxy ?? '';
      this.aiServiceOverrides = routing.aiPolicy.serviceOverrides ?? {};
    } else {
      this.strategy = 'original';
      this.aiPolicyMode = 'auto';
      this.aiFixedProxy = '';
      this.aiServiceOverrides = {};
      this.managedStatus = null;
    }
    const saved = Settings.load(ctx).mode;
    if (MODE_VALUES.indexOf(saved) >= 0) {
      this.mode = saved;
    } else if (this.strategy === 'smart') {
      this.mode = 'rule';
    }
    if (this.status === VpnStatus.Connected) {
      CoreApi.getConfigs().then((config) => {
        if (config !== null && this.visible) {
          this.mode = config.mode;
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
      if (this.strategy === 'auto' && file.length > 0) {
        const ctx = getContext(this) as common.UIAbilityContext;
        if (ProfileStore.lockResolvedStrategy(ctx, file, ms.strategy)) {
          this.strategy = ms.strategy;
          this.profileRevision++;
        }
      }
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
      this.watcher.start('/traffic', (traffic: TrafficMsg) => {
        this.lastTrafficAt = Date.now();
        this.upRate = formatRate(traffic.up);
        this.downRate = formatRate(traffic.down);
      });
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
    try {
      await VpnController.stop(ctx);
    } catch (_) {}
    if (request !== this.stopRequest) { return; }
  }

  private async toggle(): Promise<void> {
    AppRuntime.cancelRestore();
    const ctx = getContext(this) as common.UIAbilityContext;
    if (this.status === VpnStatus.Disconnected) {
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

  private isSmartActive(): boolean {
    if (this.managedStatus !== null && this.status === VpnStatus.Connected) {
      return this.managedStatus.strategy === 'smart';
    }
    return this.strategy === 'smart';
  }

  private strategyBadgeText(): string {
    if (this.isSmartActive()) {
      return '策星 Smart';
    }
    if (this.strategy === 'auto') {
      return '自动判定';
    }
    return '原配置';
  }

  private aiBarText(): string {
    if (this.mode !== 'rule') {
      return 'AI 出口 · 当前模式不适用';
    }
    if (this.aiPolicyMode === 'paused') {
      return 'AI 出口 · 已暂停';
    }
    if (this.aiPolicyMode === 'fixed' && this.aiFixedProxy.length > 0) {
      return `AI 出口 · 已固定 · ${this.aiFixedProxy}`;
    }
    if (this.status === VpnStatus.Connected && this.managedStatus?.aiStatus === 'needs_selection') {
      return 'AI 出口 · 需选择';
    }
    return 'AI 出口 · 自动优选';
  }

  private openAiSheet(): void {
    this.aiPickerTarget = '';
    this.showAiSheet = true;
    this.loadAiNodes();
  }

  private async loadAiNodes(): Promise<void> {
    if (this.status !== VpnStatus.Connected) {
      this.aiNodes = [];
      return;
    }
    this.aiNodesLoading = true;
    try {
      const proxies = await CoreApi.getProxies();
      if (proxies === null) {
        this.aiNodes = [];
        return;
      }
      const out: string[] = [];
      for (const name of Object.keys(proxies)) {
        const info: ProxyInfo = proxies[name];
        if (name === 'GLOBAL' || name === 'DIRECT' || name === 'REJECT' || name === 'REJECT-DROP') {
          continue;
        }
        if (GROUP_TYPES.indexOf(info.type) >= 0) {
          continue;
        }
        out.push(name);
      }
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
    const prevRouting = ProfileStore.getProfileRouting(ctx, file);
    try {
      const updated = ProfileStore.updateProfileRouting(ctx, file, { aiPolicy: nextPolicy });
      this.aiPolicyMode = updated.aiPolicy.mode;
      this.aiFixedProxy = updated.aiPolicy.fixedProxy ?? '';
      this.aiServiceOverrides = updated.aiPolicy.serviceOverrides ?? {};
      this.profileRevision++;
      if (this.status === VpnStatus.Connected) {
        const ok = await ManagedRouting.reloadActiveProfile(ctx, file);
        if (ok) {
          this.managedReloadError = '';
          this.refreshManagedStatus();
          promptAction.showToast({ message: 'AI 出口策略已应用', duration: 1500 });
        } else {
          const reverted = ProfileStore.updateProfileRouting(ctx, file, { aiPolicy: prevRouting.aiPolicy });
          this.aiPolicyMode = reverted.aiPolicy.mode;
          this.aiFixedProxy = reverted.aiPolicy.fixedProxy ?? '';
          this.aiServiceOverrides = reverted.aiPolicy.serviceOverrides ?? {};
          this.profileRevision++;
          this.managedReloadError = 'AI 策略热重载失败，已保持当前运行配置，请检查节点是否仍可用';
          promptAction.showToast({ message: '未能热重载，已恢复原策略', duration: 2500 });
        }
      } else {
        promptAction.showToast({ message: 'AI 出口策略已保存', duration: 1500 });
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

  private pickerTitle(): string {
    if (this.aiPickerTarget === 'openai') { return 'ChatGPT / OpenAI'; }
    if (this.aiPickerTarget === 'claude') { return 'Claude'; }
    if (this.aiPickerTarget === 'gemini') { return 'Gemini'; }
    return '指定默认 AI 节点';
  }

  private isNodeSelectedForTarget(node: string): boolean {
    if (this.aiPickerTarget === 'default') {
      return this.aiPolicyMode === 'fixed' && this.aiFixedProxy === node;
    }
    return this.serviceOverrideValue(this.aiPickerTarget) === node;
  }

  private selectNodeForTarget(node: string): void {
    if (this.aiPickerTarget === 'default') {
      this.setTopAiMode('fixed', node);
    } else if (this.aiPickerTarget.length > 0) {
      this.setServiceOverride(this.aiPickerTarget, node);
    }
  }

  private serviceOverrideValue(serviceKey: string): string {
    if (serviceKey === 'openai') { return this.aiServiceOverrides.openai ?? ''; }
    if (serviceKey === 'claude') { return this.aiServiceOverrides.claude ?? ''; }
    if (serviceKey === 'gemini') { return this.aiServiceOverrides.gemini ?? ''; }
    return '';
  }

  private serviceOverrideLabel(serviceKey: string): string {
    const v = this.serviceOverrideValue(serviceKey);
    if (v.length === 0) { return '继承默认'; }
    if (v === 'auto') { return '自动优选'; }
    if (v === 'paused') { return '已暂停'; }
    return v;
  }

  private label(): string {
    if (this.status === VpnStatus.Connected) { return UiText.get($r('app.string.state_connected')); }
    if (this.status === VpnStatus.Connecting) { return UiText.get($r('app.string.state_connecting')); }
    if (this.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.state_disconnecting')); }
    return this.startFailed ? UiText.get($r('app.string.state_connect_failed')) : UiText.get($r('app.string.state_disconnected'));
  }

  private stateLine(): string {
    if (this.status === VpnStatus.Connected) { return UiText.get($r('app.string.state_connected_actions')); }
    if (this.status === VpnStatus.Connecting) { return UiText.get($r('app.string.state_system_connecting')); }
    if (this.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.state_system_disconnecting')); }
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
        Row({ space: 20 }) {
          this.Rate(true, UiText.get($r('app.string.home_upload')))
          Divider().vertical(true).height(48).color('#52616A')
          this.Rate(false, UiText.get($r('app.string.home_download')))
        }.padding({ top: 18, bottom: 18, left: 24, right: 24 }).width('100%').backgroundColor(UI.stage)
          .accessibilityGroup(true).accessibilityText(UiText.get($r('app.string.home_traffic_description'), this.upRate, this.downRate))
      } else {
        Row() {
          Text('未连接 · 连接后显示实时速率').fontSize(12).fontColor('#C9D3D9').layoutWeight(1)
        }.width('100%').padding({ top: 17, bottom: 17, left: 24, right: 24 }).backgroundColor(UI.stage)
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
  AiSheetOption(label: string, selected: boolean, onTap: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row() {
        Text(label).fontSize(15).fontColor(selected ? UI.accentText : UI.ink)
          .fontWeight(selected ? FontWeight.Medium : FontWeight.Regular)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        if (selected) {
          SymbolGlyph($r('sys.symbol.checkmark')).fontSize(16).fontColor([UI.accentText])
        }
      }.width('100%').padding({ left: 14, right: 14, top: 12, bottom: 12 })
    }
    .width('100%')
    .constraintSize({ minHeight: 48 })
    .borderRadius(16)
    .backgroundColor(selected ? UI.soft : Color.Transparent)
    .enabled(!this.aiSaving)
    .onClick(onTap)
  }

  @Builder
  ServiceOverrideRow(serviceKey: string, title: string) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 8 }) {
        Text(title).fontSize(15).fontColor(UI.ink).layoutWeight(1)
        Text(this.serviceOverrideLabel(serviceKey))
          .fontSize(13)
          .fontColor(this.serviceOverrideValue(serviceKey).length > 0 ? UI.accentText : UI.muted)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '48%' })
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(14).fontColor([UI.muted]).accessibilityLevel('no')
      }.width('100%').padding({ left: 14, right: 14, top: 12, bottom: 12 })
    }
    .width('100%')
    .constraintSize({ minHeight: 48 })
    .borderRadius(16)
    .backgroundColor(Color.Transparent)
    .enabled(!this.aiSaving)
    .onClick(() => { this.aiPickerTarget = serviceKey; })
  }

  @Builder
  AiEgressSheet() {
    Column({ space: 14 }) {
      if (this.aiPickerTarget.length === 0) {
        Text('AI 出口').fontSize(20).fontWeight(FontWeight.Bold).fontColor(UI.ink).width('100%')
        Scroll() {
          Column({ space: 14 }) {
            if (this.managedStatus?.aiStatus === 'needs_selection') {
              Text('当前订阅无推荐的非香港地区节点，请指定信任节点或暂停 AI 出口。')
                .fontSize(13).fontColor(UI.error).width('100%')
            }
            Column({ space: 4 }) {
              Text('默认 AI 出口').fontSize(12).fontColor(UI.muted).width('100%').padding({ left: 10, top: 4, bottom: 2 })
              this.AiSheetOption('自动优选', this.aiPolicyMode === 'auto', () => { this.setTopAiMode('auto'); })
              Button({ type: ButtonType.Normal }) {
                Row({ space: 8 }) {
                  Text('固定节点')
                    .fontSize(15)
                    .fontColor(this.aiPolicyMode === 'fixed' ? UI.accentText : UI.ink)
                    .fontWeight(this.aiPolicyMode === 'fixed' ? FontWeight.Medium : FontWeight.Regular)
                    .layoutWeight(1)
                  Text(this.aiPolicyMode === 'fixed' && this.aiFixedProxy.length > 0 ? this.aiFixedProxy : '选择节点')
                    .fontSize(13)
                    .fontColor(this.aiPolicyMode === 'fixed' ? UI.accentText : UI.muted)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: '48%' })
                  SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([UI.muted]).accessibilityLevel('no')
                }.width('100%').padding({ left: 14, right: 14, top: 12, bottom: 12 })
              }
              .width('100%')
              .constraintSize({ minHeight: 48 })
              .borderRadius(16)
              .backgroundColor(this.aiPolicyMode === 'fixed' ? UI.soft : Color.Transparent)
              .enabled(!this.aiSaving)
              .onClick(() => { this.aiPickerTarget = 'default'; })
              this.AiSheetOption('暂停 AI 出口', this.aiPolicyMode === 'paused', () => { this.setTopAiMode('paused'); })
            }.width('100%').padding(6).backgroundColor(UI.surface).borderRadius(20)

            Column({ space: 2 }) {
              Text('按服务单独指定').fontSize(12).fontColor(UI.muted).width('100%').padding({ left: 10, top: 4, bottom: 2 })
              this.ServiceOverrideRow('openai', 'ChatGPT / OpenAI')
              Divider().color(UI.line).margin({ left: 14, right: 14 })
              this.ServiceOverrideRow('claude', 'Claude')
              Divider().color(UI.line).margin({ left: 14, right: 14 })
              this.ServiceOverrideRow('gemini', 'Gemini')
            }.width('100%').padding(6).backgroundColor(UI.surface).borderRadius(20)
          }.width('100%').padding({ bottom: 8 })
        }
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })

        Button('完成')
          .width('100%')
          .constraintSize({ minHeight: 48 })
          .backgroundColor(UI.action)
          .fontColor(UI.onAccent)
          .onClick(() => { this.showAiSheet = false; })
      } else {
        Row({ space: 10 }) {
          Button('返回', { type: ButtonType.Normal })
            .constraintSize({ minHeight: 36 })
            .padding({ left: 12, right: 12 })
            .borderRadius(14)
            .fontSize(14)
            .backgroundColor(UI.soft)
            .fontColor(UI.ink)
            .onClick(() => { this.aiPickerTarget = ''; })
          Text(this.pickerTitle())
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(UI.ink)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (this.aiNodesLoading) {
            LoadingProgress().width(16).height(16).color(UI.accent)
          }
        }.width('100%')

        List({ space: 4 }) {
          if (this.aiPickerTarget !== 'default') {
            ListItem() {
              this.AiSheetOption('继承默认 AI 出口', this.serviceOverrideValue(this.aiPickerTarget) === '',
                () => { this.setServiceOverride(this.aiPickerTarget, ''); })
            }
            ListItem() {
              this.AiSheetOption('自动优选', this.serviceOverrideValue(this.aiPickerTarget) === 'auto',
                () => { this.setServiceOverride(this.aiPickerTarget, 'auto'); })
            }
            ListItem() {
              this.AiSheetOption('暂停此服务', this.serviceOverrideValue(this.aiPickerTarget) === 'paused',
                () => { this.setServiceOverride(this.aiPickerTarget, 'paused'); })
            }
          } else {
            ListItem() {
              this.AiSheetOption('自动优选', this.aiPolicyMode === 'auto', () => { this.setTopAiMode('auto'); })
            }
          }
          if (this.status !== VpnStatus.Connected) {
            ListItem() {
              Text('连接后可从当前订阅的全部节点中直接选择。')
                .fontSize(13).fontColor(UI.muted).width('100%').padding(12)
            }
          } else if (!this.aiNodesLoading && this.aiNodes.length === 0) {
            ListItem() {
              Text('未获取到可选节点。')
                .fontSize(13).fontColor(UI.muted).width('100%').padding(12)
            }
          } else {
            ForEach(this.aiNodes, (node: string) => {
              ListItem() {
                this.AiSheetOption(node, this.isNodeSelectedForTarget(node), () => { this.selectNodeForTarget(node); })
              }
            }, (node: string) => `${this.aiPickerTarget}-${node}`)
          }
        }
        .layoutWeight(1)
        .width('100%')
        .padding(6)
        .backgroundColor(UI.surface)
        .borderRadius(20)
        .scrollBar(BarState.Auto)
        .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
      }
    }.width('100%').height('100%').padding({ left: 20, right: 20, top: 16, bottom: 20 })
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
            Text(this.strategyBadgeText())
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.isSmartActive() ? UI.accentText : UI.muted)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(10)
              .backgroundColor(this.isSmartActive() ? UI.soft : UI.paper)
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([UI.muted]).accessibilityLevel('no')
        }.padding(18).width('100%')
      }.fontColor(UI.ink).width('100%').constraintSize({ minHeight: 80 }).borderRadius(24).backgroundColor(UI.surface)
        .accessibilityText(UiText.get($r('app.string.a11y_current_profile'), `${this.profileName} ${this.strategyBadgeText()}`))
        .onClick(() => {
          const file = ProfileStore.getActiveFile(getContext(this) as common.UIAbilityContext);
          if (file.length === 0) { this.tabJump = 1; return; }
          ProfileDetailBus.current = file;
          this.navStack.pushPath({ name: 'profileDetail' });
        })

      if (this.isSmartActive()) {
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
            if (this.isSmartActive()) {
              Button('重新选择').constraintSize({ minHeight: 40 }).fontSize(13)
                .backgroundColor(UI.soft).fontColor(UI.accentText)
                .onClick(() => { this.openAiSheet(); })
            }
            Button('打开诊断').constraintSize({ minHeight: 40 }).fontSize(13)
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
          BackgroundNotice({ status: this.status, visible: this.rootVisible && this.currentVisibleTab === 0 })
          if (!this.hasProfile) {
            Column({ space: 18 }) {
              Text(UiText.get($r('app.string.home_import_profile'))).fontSize(36).fontWeight(FontWeight.Bold).fontColor(UI.ink)
              Text('导入自己的订阅后即可连接，默认自动选择分流策略。').fontSize(14).fontColor(UI.muted).width('100%')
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
                Button('打开诊断').layoutWeight(1).constraintSize({ minHeight: 44 })
                  .backgroundColor(UI.soft).fontColor(UI.ink)
                  .onClick(() => { this.navStack.pushPath({ name: 'diagnostics' }); })
              }.width('100%')
            }
          }
        }.width('100%').padding({ bottom: 12 })
      }.layoutWeight(1).width('100%').scrollBar(BarState.Off)

      // 主按钮位置稳定：无订阅显示“导入订阅”，有订阅显示“连接 / 断开”。
      Button(!this.hasProfile ? UiText.get($r('app.string.action_add_profile')) :
        (this.status === VpnStatus.Disconnected ? UiText.get($r('app.string.action_connect_vpn')) :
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
      .bindSheet($$this.showAiSheet, this.AiEgressSheet(), {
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
