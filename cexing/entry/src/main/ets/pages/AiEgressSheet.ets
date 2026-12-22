import { AiPolicyMode, AiServiceOverrides } from '../lib/ProfileStore';
import { UiText } from '../lib/UiText';
import { NativeTheme as UI } from './NativeTheme';

@Component
export struct AiEgressSheet {
  @Link showAiSheet: boolean;
  @Link aiPickerTarget: string;
  @Prop aiPolicyMode: AiPolicyMode = 'auto';
  @Prop aiFixedProxy: string = '';
  @Prop aiServiceOverrides: AiServiceOverrides = {};
  @Prop aiNodes: string[] = [];
  @Prop aiNodesLoading: boolean = false;
  @Prop aiSaving: boolean = false;
  @Prop aiNeedsSelection: boolean = false;
  @Prop connected: boolean = false;
  onSetTopAiMode: (mode: AiPolicyMode, fixedProxy?: string) => void = () => {};
  onSetServiceOverride: (serviceKey: string, value: string) => void = () => {};

  private pickerTitle(): string {
    if (this.aiPickerTarget === 'openai') { return 'ChatGPT / OpenAI'; }
    if (this.aiPickerTarget === 'claude') { return 'Claude'; }
    if (this.aiPickerTarget === 'gemini') { return 'Gemini'; }
    return UiText.get($r('app.string.ai_picker_default_title'));
  }

  private serviceOverrideValue(serviceKey: string): string {
    if (serviceKey === 'openai') { return this.aiServiceOverrides.openai ?? ''; }
    if (serviceKey === 'claude') { return this.aiServiceOverrides.claude ?? ''; }
    if (serviceKey === 'gemini') { return this.aiServiceOverrides.gemini ?? ''; }
    return '';
  }

  private serviceOverrideLabel(serviceKey: string): string {
    const v = this.serviceOverrideValue(serviceKey);
    if (v.length === 0) { return UiText.get($r('app.string.ai_inherit_default')); }
    if (v === 'auto') { return UiText.get($r('app.string.ai_auto')); }
    if (v === 'paused') { return UiText.get($r('app.string.ai_paused')); }
    return v;
  }

  private isNodeSelectedForTarget(node: string): boolean {
    if (this.aiPickerTarget === 'default') {
      return this.aiPolicyMode === 'fixed' && this.aiFixedProxy === node;
    }
    return this.serviceOverrideValue(this.aiPickerTarget) === node;
  }

  private selectNodeForTarget(node: string): void {
    if (this.aiPickerTarget === 'default') {
      this.onSetTopAiMode('fixed', node);
    } else if (this.aiPickerTarget.length > 0) {
      this.onSetServiceOverride(this.aiPickerTarget, node);
    }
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

  build() {
    Column({ space: 14 }) {
      if (this.aiPickerTarget.length === 0) {
        Text(UiText.get($r('app.string.ai_title'))).fontSize(20).fontWeight(FontWeight.Bold).fontColor(UI.ink).width('100%')
        Scroll() {
          Column({ space: 14 }) {
            if (this.aiNeedsSelection) {
              Text(UiText.get($r('app.string.ai_no_recommended')))
                .fontSize(13).fontColor(UI.error).width('100%')
            }
            Column({ space: 4 }) {
              Text(UiText.get($r('app.string.ai_default_section'))).fontSize(12).fontColor(UI.muted).width('100%').padding({ left: 10, top: 4, bottom: 2 })
              this.AiSheetOption(UiText.get($r('app.string.ai_auto')), this.aiPolicyMode === 'auto', () => { this.onSetTopAiMode('auto'); })
              Button({ type: ButtonType.Normal }) {
                Row({ space: 8 }) {
                  Text(UiText.get($r('app.string.ai_fixed_node')))
                    .fontSize(15)
                    .fontColor(this.aiPolicyMode === 'fixed' ? UI.accentText : UI.ink)
                    .fontWeight(this.aiPolicyMode === 'fixed' ? FontWeight.Medium : FontWeight.Regular)
                    .layoutWeight(1)
                  Text(this.aiPolicyMode === 'fixed' && this.aiFixedProxy.length > 0 ? this.aiFixedProxy : UiText.get($r('app.string.ai_choose_node')))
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
              this.AiSheetOption(UiText.get($r('app.string.ai_pause')), this.aiPolicyMode === 'paused', () => { this.onSetTopAiMode('paused'); })
            }.width('100%').padding(6).backgroundColor(UI.surface).borderRadius(20)

            Column({ space: 2 }) {
              Text(UiText.get($r('app.string.ai_per_service'))).fontSize(12).fontColor(UI.muted).width('100%').padding({ left: 10, top: 4, bottom: 2 })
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

        Button(UiText.get($r('app.string.action_done')))
          .width('100%')
          .constraintSize({ minHeight: 48 })
          .backgroundColor(UI.action)
          .fontColor(UI.onAccent)
          .onClick(() => { this.showAiSheet = false; })
      } else {
        Row({ space: 10 }) {
          Button(UiText.get($r('app.string.action_back')), { type: ButtonType.Normal })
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
              this.AiSheetOption(UiText.get($r('app.string.ai_override_inherit')), this.serviceOverrideValue(this.aiPickerTarget) === '',
                () => { this.onSetServiceOverride(this.aiPickerTarget, ''); })
            }
            ListItem() {
              this.AiSheetOption(UiText.get($r('app.string.ai_auto')), this.serviceOverrideValue(this.aiPickerTarget) === 'auto',
                () => { this.onSetServiceOverride(this.aiPickerTarget, 'auto'); })
            }
            ListItem() {
              this.AiSheetOption(UiText.get($r('app.string.ai_pause_service')), this.serviceOverrideValue(this.aiPickerTarget) === 'paused',
                () => { this.onSetServiceOverride(this.aiPickerTarget, 'paused'); })
            }
          } else {
            ListItem() {
              this.AiSheetOption(UiText.get($r('app.string.ai_auto')), this.aiPolicyMode === 'auto', () => { this.onSetTopAiMode('auto'); })
            }
          }
          if (!this.aiNodesLoading && this.aiNodes.length === 0) {
            ListItem() {
              Text(this.connected
                ? UiText.get($r('app.string.ai_no_nodes_connected'))
                : UiText.get($r('app.string.ai_no_nodes_offline')))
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
}
