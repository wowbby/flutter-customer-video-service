import { common, wantAgent } from '@kit.AbilityKit';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { deviceInfo } from '@kit.BasicServicesKit';

// One lease per call. Start while the Ability is visible, and
// keep the same grant over repeated Home / foreground transitions.
export class VoipAudioTask {
  private context: common.UIAbilityContext;
  private av?: avSession.AVSession;
  private taskId?: number;
  private notificationId?: number;
  private ownsTask: boolean = false;
  private invalidated: Set<number> = new Set();
  private closed: boolean = false;
  private muted: boolean;
  private dialing: boolean;
  private pending: Promise<void>;
  private cleanup?: Promise<boolean>;
  private hangup: () => void;
  private unavailable: () => void;

  constructor(context: common.UIAbilityContext, muted: boolean, hangup: () => void,
    ready: () => void, unavailable: () => void, dialing: boolean = false) {
    this.context = context;
    this.dialing = dialing;
    this.muted = muted;
    this.hangup = hangup;
    this.unavailable = unavailable;
    this.pending = this.open().then(() => { if (this.granted) { ready(); } });
  }

  get available(): boolean { return !this.closed; }
  get granted(): boolean { return !this.closed && this.taskId !== undefined; }

  private fail(): void {
    if (this.closed) { return; }
    this.close();
    this.unavailable();
  }

  private cancelled = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (this.taskId === undefined) { this.invalidated.add(info.id); }
    if (this.taskId !== info.id) { return; }
    this.ownsTask = false;
    this.fail();
  };
  private suspended = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (this.taskId === undefined) { this.invalidated.add(info.continuousTaskId); }
    if (this.taskId === info.continuousTaskId) { this.fail(); }
  };

  private async open(): Promise<void> {
    try {
      this.av = await avSession.createAVSession(this.context, 'customer_rtc', 'voice_call');
      if (this.closed) { return; }
      this.av.on('hangUp', () => { if (!this.closed) { this.hangup(); } });
      await this.publishState(true);
      if (this.closed) { return; }
      await this.av.activate();
      if (this.closed) { return; }

      backgroundTaskManager.on('continuousTaskCancel', this.cancelled);
      backgroundTaskManager.on('continuousTaskSuspend', this.suspended);
      const ability = this.context.abilityInfo;
      const existing = await backgroundTaskManager.getAllContinuousTasks(this.context, true);
      if (this.closed) { return; }
      // Some SDK/host variants already supply VoIP. Never stop a borrowed
      // grant, nor replace a music/download task with the single-task API.
      const current = existing.filter(task => task.abilityName === ability.name);
      const borrowed = current.find(task => !task.suspendState && task.backgroundModes.includes('voip'));
      if (borrowed) {
        this.taskId = borrowed.continuousTaskId;
        if (this.invalidated.has(this.taskId)) { this.fail(); }
        return;
      }
      if (current.length > 0) { throw new Error('ability_busy'); }
      const target = await wantAgent.getWantAgent({
        wants: [{ bundleName: ability.bundleName, abilityName: ability.name }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 7142,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (this.closed) { return; }
      const task = await backgroundTaskManager.startBackgroundRunning(this.context, ['voip'], target);
      this.ownsTask = true;
      this.notificationId = task.notificationId;
      this.taskId = task.continuousTaskId;
      if (this.taskId === undefined) {
        // The notification's task ID is optional. Never stop by Ability
        // alone if a grant cannot be identified.
        this.taskId = await this.resolveTaskId();
      }
      if (this.taskId === undefined || this.invalidated.has(this.taskId)) { this.fail(); }
    } catch (_) {
      this.fail();
    }
  }

  private async resolveTaskId(): Promise<number | undefined> {
    if (this.notificationId === undefined) { return undefined; }
    try {
      const tasks = await backgroundTaskManager.getAllContinuousTasks(this.context, true);
      return tasks.find(item => item.abilityName === this.context.abilityInfo.name &&
        item.backgroundModes.includes('voip') && item.notificationId === this.notificationId)?.continuousTaskId;
    } catch (_) { return undefined; }
  }

  private async publishState(metadata: boolean): Promise<void> {
    if (!this.av || this.closed) { return; }
    if (metadata) {
      await this.av.setCallMetadata({ name: this.dialing ? '视频客服 · 等待接听，麦克风使用中' : '视频客服' });
    }
    if (!this.closed) {
      const state = this.dialing ? avSession.CallState.CALL_STATE_DIALING : avSession.CallState.CALL_STATE_ACTIVE;
      await this.av.setAVCallState({ state, muted: this.muted });
    }
  }

  private update(metadata: boolean): void {
    this.pending = this.pending.then(async () => {
      await this.publishState(metadata);
    }).catch(() => this.fail());
  }

  connected(): void {
    if (this.closed || !this.dialing) { return; }
    this.dialing = false;
    this.update(true);
  }

  updateMuted(muted: boolean): void {
    if (this.closed || muted === this.muted) { return; }
    this.muted = muted;
    this.update(false);
  }

  close(): Promise<boolean> {
    this.closed = true;
    if (!this.cleanup) { this.cleanup = this.release(); }
    return this.cleanup;
  }

  private async release(): Promise<boolean> {
    // A hangup can race any of the grants above. Drain their final results
    // before the engine lease is returned to a subsequent caller.
    await this.pending;
    try { backgroundTaskManager.off('continuousTaskCancel', this.cancelled); } catch (_) {}
    try { backgroundTaskManager.off('continuousTaskSuspend', this.suspended); } catch (_) {}
    if (this.ownsTask && this.taskId === undefined) {
      // The first inventory may have raced task registration. Try the
      // original notification again before surrendering the engine lease.
      this.taskId = await this.resolveTaskId();
    }
    let success = !this.ownsTask || this.taskId !== undefined;
    if (this.ownsTask && this.taskId !== undefined) {
      try {
        if (deviceInfo.sdkApiVersion >= 21) {
          await backgroundTaskManager.stopBackgroundRunning(this.context, this.taskId);
        } else {
          // API 20 stop is Ability-wide. Verify ownership immediately before stopping.
          const tasks = await backgroundTaskManager.getAllContinuousTasks(this.context, true);
          if (tasks.some(task => task.abilityName === this.context.abilityInfo.name &&
              task.backgroundModes.includes('voip') && task.continuousTaskId === this.taskId)) {
            await backgroundTaskManager.stopBackgroundRunning(this.context);
          }
        }
      } catch (_) { success = false; }
    }
    try { await this.av?.destroy(); } catch (_) { success = false; }
    this.av = undefined;
    return success;
  }
}
