import { NativeTheme as UI } from './NativeTheme';

export class ProfileUpdateBus {
  static backGuard: (() => boolean) | null = null;
}

@Component
export struct ProfileUpdatePage {
  @Prop visible: boolean = false;

  build() {
    Column({ space: 12 }) {
      Text($r('app.string.profile_update_expired')).fontColor(UI.muted)
    }.width('100%').height('100%').padding(20).justifyContent(FlexAlign.Center)
  }
}
