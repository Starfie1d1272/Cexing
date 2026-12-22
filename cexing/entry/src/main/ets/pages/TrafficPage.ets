import { common } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { CoreApi, TrafficMsg, formatRate } from '../lib/CoreApi';
import { VpnController, VpnStatus } from '../lib/VpnController';
import { TrafficLedger, TrafficSnapshot, formatBytes, toSnapshot, emptyLedgerState } from '../lib/TrafficLedger';
import { NativeTheme as UI } from './NativeTheme';

@Component
export struct TrafficPage {
  @StorageLink('appForeground') @Watch('syncLive') appForeground: boolean = true;
  @State status: VpnStatus = VpnController.status;
  @State upRate: string = '—';
  @State downRate: string = '—';
  @State snapshot: TrafficSnapshot = toSnapshot(emptyLedgerState());
  @State resetting: boolean = false;

  private visible: boolean = false;
  private watcher: CoreApi.StreamWatcher<TrafficMsg> = new CoreApi.StreamWatcher<TrafficMsg>();
  private pollTimer: number = -1;
  private offLedger: (() => void) | null = null;
  private listener: (status: VpnStatus) => void = (status: VpnStatus) => {
    this.status = status;
    this.syncLive();
  };

  aboutToAppear(): void {
    this.visible = true;
    this.status = VpnController.status;
    const ctx = getContext(this) as common.UIAbilityContext;
    this.snapshot = TrafficLedger.load(ctx);
    this.offLedger = TrafficLedger.onChanged((snap: TrafficSnapshot) => {
      if (this.visible) {
        this.snapshot = snap;
      }
    });
    VpnController.onChanged(this.listener);
    this.syncLive();
  }

  aboutToDisappear(): void {
    this.visible = false;
    VpnController.offChanged(this.listener);
    if (this.offLedger !== null) {
      this.offLedger();
      this.offLedger = null;
    }
    this.stopLive();
  }

  private stopLive(): void {
    this.watcher.stop();
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
    this.upRate = '—';
    this.downRate = '—';
  }

  private syncLive(): void {
    this.stopLive();
    if (!this.visible || !this.appForeground || this.status !== VpnStatus.Connected) {
      return;
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    TrafficLedger.sample(ctx, VpnController.trafficSession()).catch(() => {});
    this.watcher.start('/traffic', (msg: TrafficMsg) => {
      if (this.visible) {
        this.upRate = formatRate(msg.up);
        this.downRate = formatRate(msg.down);
      }
    });
    this.pollTimer = setInterval(() => {
      if (this.visible && this.status === VpnStatus.Connected) {
        TrafficLedger.sample(ctx, VpnController.trafficSession()).catch(() => {});
      }
    }, 5000);
  }

  private confirmReset(): void {
    if (this.resetting) {
      return;
    }
    AlertDialog.show({
      title: '清空流量记录',
      message: '将清空本地保存的本次、今日与本月流量统计，不影响当前网络连接。',
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '清空',
        fontColor: UI.error,
        action: () => {
          this.doReset();
        }
      }
    });
  }

  private async doReset(): Promise<void> {
    if (this.resetting) {
      return;
    }
    this.resetting = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      this.snapshot = await TrafficLedger.reset(ctx);
      promptAction.showToast({ message: '流量记录已清空', duration: 1500 });
    } catch (_) {
      promptAction.showToast({ message: '清空失败，请重试', duration: 1500 });
    } finally {
      this.resetting = false;
    }
  }

  private updatedLabel(): string {
    if (this.snapshot.updatedAt <= 0) {
      return '尚无统计记录';
    }
    const d = new Date(this.snapshot.updatedAt);
    const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
    return `最近记录 ${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  @Builder
  RateBlock(label: string, value: string) {
    Column({ space: 6 }) {
      Text(label).fontSize(12).fontColor('#C9D3D9')
      Text(value).fontSize(24).fontWeight(600).fontColor(Color.White).fontFeature('tnum')
    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
  }

  @Builder
  BucketCard(title: string, subtitle: string, up: number, down: number) {
    Column({ space: 12 }) {
      Row() {
        Column({ space: 2 }) {
          Text(title).fontSize(15).fontWeight(FontWeight.Medium).fontColor(UI.ink)
          if (subtitle.length > 0) {
            Text(subtitle).fontSize(12).fontColor(UI.muted)
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Text(formatBytes(up + down))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(UI.ink)
          .fontFeature('tnum')
      }.width('100%')

      Row({ space: 16 }) {
        Row({ space: 6 }) {
          Text('上传').fontSize(12).fontColor(UI.muted)
          Text(formatBytes(up)).fontSize(13).fontWeight(FontWeight.Medium).fontColor(UI.ink).fontFeature('tnum')
        }.layoutWeight(1)
        Row({ space: 6 }) {
          Text('下载').fontSize(12).fontColor(UI.muted)
          Text(formatBytes(down)).fontSize(13).fontWeight(FontWeight.Medium).fontColor(UI.ink).fontFeature('tnum')
        }.layoutWeight(1)
      }.width('100%')
    }
    .width('100%')
    .padding(18)
    .borderRadius(22)
    .backgroundColor(UI.surface)
  }

  build() {
    Column({ space: 16 }) {
      Scroll() {
        Column({ space: 16 }) {
          if (this.status === VpnStatus.Connected) {
            Row({ space: 20 }) {
              this.RateBlock('实时上传', this.upRate)
              Divider().vertical(true).height(44).color('#52616A')
              this.RateBlock('实时下载', this.downRate)
            }
            .width('100%')
            .padding({ left: 22, right: 22, top: 20, bottom: 20 })
            .borderRadius(24)
            .backgroundColor(UI.stage)
          } else {
            Row() {
              Text('当前未连接 · 仅展示本地累计记录').fontSize(13).fontColor('#C9D3D9').layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 22, right: 22, top: 18, bottom: 18 })
            .borderRadius(24)
            .backgroundColor(UI.stage)
          }

          this.BucketCard(
            this.status === VpnStatus.Connected ? '本次连接' : '上次连接',
            this.status === VpnStatus.Connected ? '当前会话累计' : '最近一次会话累计',
            this.snapshot.sessionUp,
            this.snapshot.sessionDown
          )
          this.BucketCard('今日累计', this.snapshot.dayKey, this.snapshot.todayUp, this.snapshot.todayDown)
          this.BucketCard('本月累计', this.snapshot.monthKey, this.snapshot.monthUp, this.snapshot.monthDown)

          Column({ space: 6 }) {
            Text(this.updatedLabel()).fontSize(12).fontColor(UI.muted).width('100%')
            Text('仅记录本地整体上传与下载字节数，不记录访问域名、目标地址或单条连接明细；后台被系统冻结期间可能存在少量统计缺口。')
              .fontSize(12)
              .fontColor(UI.muted)
              .lineHeight(18)
              .width('100%')
          }.width('100%').padding({ left: 6, right: 6 })

          Button('清空记录')
            .width('100%')
            .constraintSize({ minHeight: 48 })
            .fontSize(15)
            .backgroundColor(UI.soft)
            .fontColor(UI.error)
            .enabled(!this.resetting)
            .onClick(() => { this.confirmReset(); })
        }.width('100%').padding({ bottom: 12 })
      }.width('100%').layoutWeight(1).scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .padding(24)
    .backgroundColor(UI.paper)
    .constraintSize({ maxWidth: 760 })
    .alignSelf(ItemAlign.Center)
  }
}
