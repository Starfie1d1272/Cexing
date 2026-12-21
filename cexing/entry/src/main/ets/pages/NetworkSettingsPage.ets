import { UiText } from '../lib/UiText';
import { SettingsReconnectButton } from './SettingsReconnectButton';
import { NativeTheme as UI } from './NativeTheme';
/*
 * NetworkSettingsPage.ets - 网络设置（设置 → 网络设置）
 * IPv6 / 按应用分流（模式 + 手动名单）。改动在下次 VPN 启动时生效。
 */
import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { Settings } from '../lib/Settings';
import { buildVpnApplicationPolicy, validVpnBundleName, vpnRouteExceptions } from '../lib/VpnController';

const ACCESS_MODES: string[] = [UiText.get($r('app.string.network_all')), UiText.get($r('app.string.network_only')), UiText.get($r('app.string.network_except'))];
const ACCESS_VALUES: string[] = ['all', 'white', 'black'];

@Component
export struct NetworkSettingsPage {
  @State ipv6: boolean = false;
  @State allowLan: boolean = false;
  @State accessIndex: number = 0;
  @State accessList: string[] = [];
  @State directDnsInput: string = '';
  @State hasCustomDirectDns: boolean = false;
  @State inputPkg: string = '';
  @State showAddDialog: boolean = false;
  private pageActive: boolean = false;
  @State ready: boolean = false;
  private saveGeneration: number = 0;
  @State showRouteDetails: boolean = false;

  aboutToAppear(): void {
    this.pageActive = true;
    this.saveGeneration++;
    const generation = this.saveGeneration;
    this.ready = false;
    this.readSettings();
    Settings.idle().then(() => {
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.readSettings(); this.ready = true;
    }).catch(() => {
      if (this.pageActive && generation === this.saveGeneration) {
        promptAction.showToast({ message: UiText.get($r('app.string.network_read_failed')) });
      }
    });
  }

  aboutToDisappear(): void { this.pageActive = false; this.saveGeneration++; this.cancelAddPackage(); this.showRouteDetails = false; }

  private readSettings(): void {
    const context = getContext(this) as common.UIAbilityContext;
    const s = Settings.load(context);
    this.ipv6 = s.ipv6;
    this.allowLan = s.allowLan;
    this.accessList = s.accessList;
    this.directDnsInput = s.directDns.join('\n');
    this.hasCustomDirectDns = s.directDns.length > 0;
    const idx = ACCESS_VALUES.indexOf(s.accessMode);
    this.accessIndex = idx >= 0 ? idx : 0;
  }

  private onAllowLanFlip(next: boolean): void {
    if (!this.pageActive || !this.ready) { return; }
    if (!next) {
      this.applyAllowLan(false);
      return;
    }
    if (this.allowLan) { return; }
    this.allowLan = true;
    AlertDialog.show({
      title: UiText.get($r('app.string.network_allow_lan_dialog_title')),
      message: UiText.get($r('app.string.network_allow_lan_dialog_message')),
      primaryButton: {
        value: UiText.get($r('app.string.network_cancel')),
        action: () => { this.allowLan = false; }
      },
      secondaryButton: {
        value: UiText.get($r('app.string.network_allow_lan_confirm')),
        fontColor: UI.error,
        action: () => { this.applyAllowLan(true); }
      },
      cancel: () => { this.allowLan = false; }
    });
  }

  private async applyAllowLan(enabled: boolean): Promise<void> {
    const generation = ++this.saveGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      await Settings.setAllowLan(context, enabled);
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.allowLan = Settings.load(context).allowLan;
      this.changedHint();
    } catch (_) {
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.allowLan = Settings.load(context).allowLan;
      promptAction.showToast({ message: UiText.get($r('app.string.network_save_failed')), duration: 2000 });
    }
  }

  private async saveDirectDns(): Promise<void> {
    if (!this.pageActive || !this.ready) { return; }
    const entries = this.directDnsInput
      .split(/[\n,]+/)
      .map((item: string): string => item.trim())
      .filter((item: string): boolean => item.length > 0);
    const generation = ++this.saveGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    const s = Settings.load(context);
    s.directDns = entries;
    try {
      await Settings.save(context, s, ['directDns']);
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.directDnsInput = entries.join('\n');
      this.hasCustomDirectDns = entries.length > 0;
      this.changedHint();
    } catch (_) {
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      promptAction.showToast({ message: UiText.get($r('app.string.network_save_failed')), duration: 2000 });
    }
  }

  private async resetDirectDnsDefault(): Promise<void> {
    if (!this.pageActive || !this.ready) { return; }
    const generation = ++this.saveGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    try {
      await Settings.resetDirectDns(context);
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.directDnsInput = '';
      this.hasCustomDirectDns = false;
      this.changedHint();
    } catch (_) {
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      promptAction.showToast({ message: UiText.get($r('app.string.network_save_failed')), duration: 2000 });
    }
  }

  private async persist(fields: string[]): Promise<void> {
    if (!this.pageActive || !this.ready) { return; }
    const generation = ++this.saveGeneration;
    const context = getContext(this) as common.UIAbilityContext;
    const s = Settings.load(context);
    s.ipv6 = this.ipv6;
    s.accessMode = ACCESS_VALUES[this.accessIndex];
    s.accessList = this.accessList;
    try {
      await Settings.save(context, s, fields);
      if (this.pageActive && generation === this.saveGeneration) { this.changedHint(); }
    } catch (_) {
      if (!this.pageActive || generation !== this.saveGeneration) { return; }
      this.aboutToAppear();
      promptAction.showToast({ message: UiText.get($r('app.string.network_save_failed')), duration: 2000 });
    }
  }

  private changedHint(): void {
    promptAction.showToast({ message: UiText.get($r('app.string.network_saved')), duration: 1500 });
  }

  private addPackage(): void {
    if (!this.showAddDialog) { return; }
    const pkg = this.inputPkg.trim();
    const context = getContext(this) as common.UIAbilityContext;
    if (!validVpnBundleName(pkg) || pkg === context.applicationInfo.name) {
      promptAction.showToast({ message: UiText.get($r('app.string.network_invalid_package')), duration: 1500 });
      return;
    }
    if (this.accessList.indexOf(pkg) >= 0) {
      promptAction.showToast({ message: UiText.get($r('app.string.network_added')), duration: 1500 });
      return;
    }
    const next = [...this.accessList, pkg];
    try { buildVpnApplicationPolicy(ACCESS_VALUES[this.accessIndex], next, context.applicationInfo.name); }
    catch (e) { promptAction.showToast({ message: (e as Error).message, duration: 1500 }); return; }
    this.accessList = next;
    this.persist(['accessList']);
    this.inputPkg = '';
    this.showAddDialog = false;
  }

  private cancelAddPackage(): void {
    this.inputPkg = '';
    this.showAddDialog = false;
  }

  @Builder
  ToggleRow(title: string, sub: string, isOn: boolean, onFlip: (v: boolean) => void) {
    Row() {
      Column({ space: 4 }) {
        Text(title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(UI.ink)
        if (sub.length > 0) {
          Text(sub)
            .fontSize(13)
            .fontColor(UI.muted)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: isOn })
        .selectedColor(UI.accent)
        .onChange((v: boolean) => onFlip(v))
    }
    .width('100%')
    .padding({ top: 13, bottom: 13, left: 14, right: 14 })
  }

  @Builder
  AddPkgDialog() {
    Column({ space: 14 }) {
      Text(UiText.get($r('app.string.network_add_package')))
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor(UI.ink)
      TextInput({ placeholder: UiText.get($r('app.string.network_package_placeholder')), text: this.inputPkg }).constraintSize({ minHeight: 48 })
        .width('100%')
        .onChange((v: string) => {
          this.inputPkg = v;
        })
      Row({ space: 12 }) {
        Button(UiText.get($r('app.string.network_cancel')))
          .constraintSize({ minHeight: 48 })
          .layoutWeight(1)
          .backgroundColor(UI.soft)
          .fontColor(UI.ink)
          .onClick(() => {
            this.cancelAddPackage();
          })
        Button(UiText.get($r('app.string.network_add')))
          .constraintSize({ minHeight: 48 }).backgroundColor(UI.action).fontColor(UI.onAccent)
          .layoutWeight(1)
          .onClick(() => {
            this.addPackage();
          })
      }
      .width('100%')
    }
    .padding(20)
    .backgroundColor(UI.surface)
    .borderRadius(24)
  }

  @Builder
  RouteDetails() {
    Column({ space: 12 }) {
      Text(UiText.get($r('app.string.network_routes'))).fontSize(17).fontWeight(FontWeight.Medium).fontColor(UI.ink)
      Text(UiText.get($r('app.string.network_route_help')))
        .fontSize(13).fontColor(UI.muted).width('100%')
      ForEach(vpnRouteExceptions(), (cidr: string) => {
        Text(cidr).fontSize(14).fontColor(UI.ink).width('100%')
      }, (cidr: string) => cidr)
      Text(UiText.get($r('app.string.network_route_defaults'))).fontSize(13).fontColor(UI.muted).width('100%')
      Button(UiText.get($r('app.string.network_done'))).width('100%').constraintSize({ minHeight: 48 }).backgroundColor(UI.action).fontColor(UI.onAccent)
        .onClick(() => { this.showRouteDetails = false; })
    }.padding(20).backgroundColor(UI.surface)
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        SettingsReconnectButton()
        Column() {
          this.ToggleRow('IPv6', UiText.get($r('app.string.network_next_start')), this.ipv6, (v: boolean) => {
            this.ipv6 = v;
            this.persist(['ipv6']);
          })
          Divider().color(UI.line).margin({ left: 14 })
          this.ToggleRow(UiText.get($r('app.string.network_allow_lan')), UiText.get($r('app.string.network_allow_lan_hint')), this.allowLan, (v: boolean) => {
            this.onAllowLanFlip(v);
          })
        }
        .width('100%')
        .backgroundColor(UI.surface)
        .borderRadius(24)

        Column({ space: 10 }) {
          Row() {
            Text(UiText.get($r('app.string.network_direct_dns_title'))).fontSize(15).fontWeight(FontWeight.Medium).fontColor(UI.ink).layoutWeight(1)
            Text(this.hasCustomDirectDns ? UiText.get($r('app.string.network_direct_dns_custom')) : UiText.get($r('app.string.network_direct_dns_default'))).fontSize(12).fontColor(UI.muted)
          }.width('100%')
          TextArea({
            text: this.directDnsInput,
            placeholder: UiText.get($r('app.string.network_direct_dns_placeholder'))
          })
            .width('100%')
            .height(76)
            .fontSize(13)
            .onChange((v: string) => { this.directDnsInput = v; })
          Row({ space: 10 }) {
            Button(UiText.get($r('app.string.network_direct_dns_reset')))
              .layoutWeight(1)
              .constraintSize({ minHeight: 44 })
              .backgroundColor(UI.soft)
              .fontColor(UI.ink)
              .enabled(this.hasCustomDirectDns || this.directDnsInput.trim().length > 0)
              .onClick(() => { this.resetDirectDnsDefault(); })
            Button(UiText.get($r('app.string.network_direct_dns_save')))
              .layoutWeight(1)
              .constraintSize({ minHeight: 44 })
              .backgroundColor(UI.action)
              .fontColor(UI.onAccent)
              .onClick(() => { this.saveDirectDns(); })
          }.width('100%')
        }
        .width('100%')
        .padding(14)
        .backgroundColor(UI.surface)
        .borderRadius(24)

        Column({ space: 0 }) {
          Row() {
            Text(UiText.get($r('app.string.network_per_app')))
              .fontSize(13)
              .fontColor(UI.muted)
            Blank()
          }
          .width('100%')
          .padding({ top: 13, bottom: 6, left: 14, right: 14 })

          Row({ space: 0 }) {
            ForEach(ACCESS_MODES, (label: string, index: number) => {
              Text(label).accessibilityRole(AccessibilityRoleType.BUTTON).accessibilitySelected(this.accessIndex === index)
                .fontSize(14)
                .constraintSize({ minHeight: 48 })
                .layoutWeight(1)
                .textAlign(TextAlign.Center)
                .fontWeight(this.accessIndex === index ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(this.accessIndex === index ? UI.onAccent : UI.muted)
                .backgroundColor(this.accessIndex === index ? UI.action : Color.Transparent)
                .borderRadius(14)
                .padding({ left: 4, right: 4 })
                .stateStyles({
                  pressed: { .opacity(0.6) },
                  normal: { .opacity(1.0) }
                })
                .onClick(() => {
                  this.accessIndex = index;
                  this.persist(['accessMode']);
                    })
            }, (label: string) => label)
          }
          .backgroundColor(UI.soft)
          .borderRadius(24)
          .padding(2)
          .margin({ left: 14, right: 14, bottom: 8 })

          if (this.accessIndex > 0) {
            if (this.accessIndex === 1 && this.accessList.filter((pkg: string) =>
              validVpnBundleName(pkg) && pkg !== (getContext(this) as common.UIAbilityContext).applicationInfo.name).length === 0) {
              Text(UiText.get($r('app.string.network_add_required'))).fontSize(13).fontColor(UI.error)
                .width('100%').padding({ left: 14, right: 14, bottom: 6 })
            }
            ForEach(this.accessList, (pkg: string) => {
              Row() {
                Text(pkg)
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(UI.ink)
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Row() {
                  SymbolGlyph($r('sys.symbol.xmark')).accessibilityLevel('no')
                    .fontSize(16)
                    .fontColor([UI.muted])
                }
                .width(48)
                .constraintSize({ minHeight: 48 })
                .justifyContent(FlexAlign.Center)
                .margin({ left: 8 })
                .stateStyles({
                  pressed: { .opacity(0.6) },
                  normal: { .opacity(1.0) }
                })
                .accessibilityRole(AccessibilityRoleType.BUTTON).accessibilityText(UiText.get($r('app.string.network_remove_app'), pkg))
                .onClick(() => {
                  this.accessList = this.accessList.filter((x) => x !== pkg);
                  this.persist(['accessList']);
                })
              }
              .width('100%')
              .padding({ top: 2, bottom: 2, left: 14, right: 6 })
            }, (pkg: string) => pkg)

            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.plus'))
                .fontSize(14)
                .fontColor([UI.accentText])
              Text(UiText.get($r('app.string.network_add_short')))
                .fontSize(14)
                .fontColor(UI.accentText)
            }
            .width('100%')
            .constraintSize({ minHeight: 48 })
            .padding({ top: 10, bottom: 14, left: 14, right: 14 })
            .stateStyles({
              pressed: { .opacity(0.6) },
              normal: { .opacity(1.0) }
            })
            .accessibilityRole(AccessibilityRoleType.BUTTON).accessibilityText(UiText.get($r('app.string.network_add_package')))
            .onClick(() => {
              this.inputPkg = '';
              this.showAddDialog = true;
            })
          }
        }
        .width('100%')
        .backgroundColor(UI.surface)
        .borderRadius(24)

        Button(UiText.get($r('app.string.network_routes'))).constraintSize({ minHeight: 48 }).width('100%').backgroundColor(UI.soft).fontColor(UI.ink)
          .onClick(() => { this.showRouteDetails = true; })

        Text(UiText.get($r('app.string.network_package_help')))
          .fontSize(13)
          .fontColor(UI.muted)
          .width('100%')
          .padding({ left: 4 })
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 8 })
    }
    .width('100%').height('100%').enabled(this.ready).backgroundColor(UI.paper).constraintSize({ maxWidth: 760 }).alignSelf(ItemAlign.Center)
    .bindSheet($$this.showRouteDetails, this.RouteDetails(), { height: SheetSize.MEDIUM })
    .bindSheet($$this.showAddDialog, this.AddPkgDialog(), { height: SheetSize.MEDIUM })
  }
}
