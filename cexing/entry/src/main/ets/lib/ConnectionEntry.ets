import { common, Want } from '@kit.AbilityKit';
import { promptAction } from '@kit.ArkUI';
import { VpnController, VpnStatus } from './VpnController';
import { ProfileStore } from './ProfileStore';
import { AppRuntime } from './AppRuntime';
import { ConnectionCards } from './ConnectionCards';
import { UiText } from './UiText';

export namespace ConnectionEntry {
  export let action: string = '';
  export let request: number = 0;
  export let ready: boolean = false;
  let context: common.UIAbilityContext | null = null;
  let registered: boolean = false;
  let consumed: number = 0;
  let running: boolean = false;
  let stopUnknown: boolean = false;

  function changed(): void {
    if (context !== null && ready) {
      stopUnknown = stopUnknown || VpnController.getLastStopCompleted() === false;
      if (VpnController.getLastStopCompleted() === true) { stopUnknown = false; }
      if (VpnController.status === VpnStatus.Connected && VpnController.getTunCreateObserved() &&
        VpnController.getKernelReadyReported()) { stopUnknown = false; }
      ConnectionCards.publish(context, label(), stopUnknown);
    }
  }

  export function bind(ctx: common.UIAbilityContext): void {
    context = ctx;
    action = '';
    consumed = request;
    running = false;
    ready = false;
    stopUnknown = ConnectionCards.read(ctx).stopUnknown;
    if (!registered) {
      registered = true;
      VpnController.onChanged(changed);
    }
    changed();
  }

  export function recovered(ctx: common.UIAbilityContext): void {
    if (context !== ctx) { return; }
    ready = true;
    if (action.length > 0) { AppRuntime.cancelRestore(); }
    changed();
    executePending();
  }

  export function destroyed(ctx: common.UIAbilityContext): void {
    if (context !== ctx) { return; }
    ready = false;
    request++;
    running = false;
    changed();
  }

  // Explicit intents execute once after runtime recovery, without a second confirmation.
  export function receive(want: Want): void {
    let desired = want.parameters?.cexingConnectionAction;
    // postCardAction's router payload is serialized under Want.parameters.params;
    // static shortcut parameters are delivered directly on Want.parameters.
    if (desired === undefined && typeof want.parameters?.params === 'string') {
      try {
        const params = JSON.parse(want.parameters.params as string) as Record<string, Object>;
        desired = params.cexingConnectionAction;
      } catch (_) { return; }
    }
    if (desired !== 'connect' && desired !== 'disconnect') { return; }
    action = desired as string;
    if (ready) { AppRuntime.cancelRestore(); }
    request++;
    AppStorage.setOrCreate('connectionEntryRequest', request);
    executePending();
  }

  async function executePending(): Promise<void> {
    if (!ready || context === null || running || request === consumed) { return; }
    const ctx = context;
    const expected = request;
    running = true;
    let message = '';
    try { message = await execute(ctx, expected); }
    catch (_) { message = UiText.get($r('app.string.entry_operation_failed')); }
    finally {
      if (context !== ctx) { return; }
      running = false;
      if (context === ctx && expected === request && message.length > 0) {
        promptAction.showToast({ message, duration: 3000 });
      }
      if (ready && request !== consumed) { executePending(); }
    }
  }

  export function label(): string {
    if (!ready) { return UiText.get($r('app.string.entry_checking')); }
    if (VpnController.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.state_disconnecting')); }
    if (VpnController.status === VpnStatus.Connecting) { return UiText.get($r('app.string.state_connecting')); }
    if (VpnController.status === VpnStatus.Connected) { return UiText.get($r('app.string.state_connected')); }
    if (stopUnknown || VpnController.getLastStopCompleted() === false) { return UiText.get($r('app.string.entry_disconnect_incomplete')); }
    if (VpnController.getLastStartFailure() !== null) { return UiText.get($r('app.string.state_connect_failed')); }
    return UiText.get($r('app.string.state_disconnected'));
  }

  async function execute(ctx: common.UIAbilityContext, expected: number): Promise<string> {
    consumed = expected;
    AppRuntime.cancelRestore();
    if (action === 'disconnect') {
      if (VpnController.status === VpnStatus.Disconnected && !stopUnknown &&
        !VpnController.needsStop()) { return ''; }
      let completed = false;
      try { completed = await VpnController.stop(ctx); } catch (_) {}
      if (context !== ctx || request !== expected) { return ''; }
      stopUnknown = !completed;
      changed();
      return completed ? '' : UiText.get($r('app.string.entry_disconnect_unconfirmed'));
    }
    if (VpnController.status === VpnStatus.Connected) {
      await VpnController.verify(ctx);
      if (context !== ctx || request !== expected || !ready) { return ''; }
    }
    if (VpnController.status === VpnStatus.Connected || VpnController.status === VpnStatus.Connecting) { return ''; }
    if (VpnController.status === VpnStatus.Disconnecting) { return UiText.get($r('app.string.entry_disconnecting_wait')); }
    if (stopUnknown || VpnController.needsStop()) {
      return UiText.get($r('app.string.entry_retry_disconnect'));
    }
    const file = ProfileStore.getActiveFile(ctx);
    if (file.length === 0) { return UiText.get($r('app.string.entry_add_profile')); }
    if (context !== ctx || !ready || request !== expected || action !== 'connect' ||
      VpnController.status !== VpnStatus.Disconnected || stopUnknown ||
      VpnController.needsStop() || ProfileStore.getActiveFile(ctx) !== file) { return ''; }
    const started = VpnController.start(ctx);
    changed();
    if (!started) { return UiText.get($r('app.string.entry_start_failed')); }
    return '';
  }
}
