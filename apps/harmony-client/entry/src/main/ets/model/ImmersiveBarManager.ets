import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'LuXianBars';

/**
 * Direct-handle (non-AppStorage, zero-Proxy) system bar & window controller for HarmonyOS NEXT:
 * - CRITICAL: Never store `window.Window` in `AppStorage`! ArkTS `AppStorage` wraps objects in an
 *   observation `Proxy` that breaks NAPI C++ `this` unwrapping on `setSpecificSystemBarEnabled` /
 *   `setWindowKeepScreenOn` / `setPreferredOrientation`.
 * - CRITICAL: Do NOT mix `setWindowSystemBarEnable` with `setSpecificSystemBarEnabled` (Huawei WMS
 *   docs warn mixing them causes race/override conflicts). Use `setSpecificSystemBarEnabled('status')`
 *   and `setSpecificSystemBarEnabled('navigationIndicator')` sequentially after `setWindowLayoutFullScreen(true)`.
 */
export class ImmersiveBarManager {
  private static rawWin: window.Window | null = null;
  private static stageRef: window.WindowStage | null = null;
  private static active: boolean = false;
  private static hidLegacyNav: boolean = false;
  private static opChain: Promise<void> = Promise.resolve();
  private static watchdogTimer: number = -1;
  private static autoHideTimer: number = -1;
  private static reinforceTimers: number[] = [];
  private static forceHideWindowUntil: number = 0;
  private static idleHideDeadline: number = 0;
  private static lastEdgeTouchAt: number = 0;
  private static lastPeriodicHideAt: number = 0;
  private static lastDiag: string = 'init';

  static bindWindowStage(stage: window.WindowStage): void {
    ImmersiveBarManager.stageRef = stage;
    try {
      const w = stage.getMainWindowSync();
      if (w) {
        ImmersiveBarManager.rawWin = w;
      }
    } catch {}
  }

  static bindMainWindow(win: window.Window | null): void {
    if (win) {
      ImmersiveBarManager.rawWin = win;
    }
  }

  static isActive(): boolean {
    return ImmersiveBarManager.active;
  }

  static getDiagnostics(): string {
    return ImmersiveBarManager.lastDiag;
  }

  private static async resolveWindow(ctx?: common.UIAbilityContext): Promise<window.Window | null> {
    if (ctx) {
      try {
        const w = await window.getLastWindow(ctx);
        if (w) {
          ImmersiveBarManager.rawWin = w;
          return w;
        }
      } catch {}
    }
    if (ImmersiveBarManager.rawWin) {
      return ImmersiveBarManager.rawWin;
    }
    if (ImmersiveBarManager.stageRef) {
      try {
        const w = ImmersiveBarManager.stageRef.getMainWindowSync();
        if (w) {
          ImmersiveBarManager.rawWin = w;
          return w;
        }
      } catch {}
    }
    return null;
  }

  static setKeepScreenOn(on: boolean, ctx?: common.UIAbilityContext): void {
    ImmersiveBarManager.resolveWindow(ctx).then((win: window.Window | null) => {
      if (!win) {
        return;
      }
      win.setWindowKeepScreenOn(!!on).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'setWindowKeepScreenOn err=%{public}d %{public}s', e.code, e.message);
      });
      if (ImmersiveBarManager.active) {
        ImmersiveBarManager.reinforceHide();
      }
    }).catch(() => {});
  }

  static setOrientation(mode: string, ctx?: common.UIAbilityContext): void {
    ImmersiveBarManager.resolveWindow(ctx).then((win: window.Window | null) => {
      if (!win) {
        return;
      }
      let orient = window.Orientation.AUTO_ROTATION_RESTRICTED;
      if (mode === 'landscape') {
        orient = window.Orientation.AUTO_ROTATION_LANDSCAPE;
      } else if (mode === 'portrait') {
        orient = window.Orientation.PORTRAIT;
      }
      win.setPreferredOrientation(orient).then(() => {
        if (ImmersiveBarManager.active) {
          ImmersiveBarManager.reinforceHide();
        }
      }).catch(() => {
        if (ImmersiveBarManager.active) {
          ImmersiveBarManager.reinforceHide();
        }
      });
    }).catch(() => {});
  }

  static areBarsVisible(win: window.Window | null = ImmersiveBarManager.rawWin): boolean {
    if (!win) {
      return false;
    }
    try {
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      return (
        sys.topRect.height > 0 ||
        sys.bottomRect.height > 0 ||
        nav.topRect.height > 0 ||
        nav.bottomRect.height > 0
      );
    } catch {
      return false;
    }
  }

  private static enqueueBarState(hide: boolean, ctx?: common.UIAbilityContext): void {
    ImmersiveBarManager.opChain = ImmersiveBarManager.opChain.then(async () => {
      if (hide !== ImmersiveBarManager.active) {
        return;
      }
      const win = await ImmersiveBarManager.resolveWindow(ctx);
      if (!win) {
        ImmersiveBarManager.lastDiag = 'no_window';
        return;
      }
      try {
        await win.setWindowLayoutFullScreen(true);
      } catch (e) {
        const be = e as BusinessError;
        hilog.warn(DOMAIN, TAG, 'setWindowLayoutFullScreen err=%{public}d %{public}s', be.code, be.message);
      }
      if (hide !== ImmersiveBarManager.active) {
        return;
      }

      if (hide) {
        let specificFailed = false;
        try {
          await win.setSpecificSystemBarEnabled('status', false);
        } catch (e) {
          specificFailed = true;
          const be = e as BusinessError;
          ImmersiveBarManager.lastDiag = `status_err_${be.code}`;
          hilog.error(DOMAIN, TAG, 'hide status err=%{public}d %{public}s', be.code, be.message);
        }
        try {
          await win.setSpecificSystemBarEnabled('navigationIndicator', false);
        } catch (e) {
          specificFailed = true;
          const be = e as BusinessError;
          ImmersiveBarManager.lastDiag = `navInd_err_${be.code}`;
          hilog.error(DOMAIN, TAG, 'hide navigationIndicator err=%{public}d %{public}s', be.code, be.message);
        }
        // Only if a legacy 3-button or foldable Dock bar still occupies TYPE_SYSTEM.bottomRect, hide 'navigation' too.
        try {
          const sysAfter = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          if (sysAfter.bottomRect.height > 0) {
            await win.setSpecificSystemBarEnabled('navigation', false);
            ImmersiveBarManager.hidLegacyNav = true;
          }
        } catch {}
        // Fallback to batch API ONLY if setSpecificSystemBarEnabled threw an error on this firmware.
        if (specificFailed) {
          try {
            await win.setWindowSystemBarEnable([]);
          } catch {}
        } else {
          ImmersiveBarManager.lastDiag = 'hidden_ok';
        }
      } else {
        let specificFailed = false;
        try {
          await win.setSpecificSystemBarEnabled('status', true);
        } catch {
          specificFailed = true;
        }
        try {
          await win.setSpecificSystemBarEnabled('navigationIndicator', true);
        } catch {
          specificFailed = true;
        }
        if (ImmersiveBarManager.hidLegacyNav) {
          ImmersiveBarManager.hidLegacyNav = false;
          try {
            await win.setSpecificSystemBarEnabled('navigation', true);
          } catch {}
        }
        if (specificFailed) {
          try {
            await win.setWindowSystemBarEnable(['status', 'navigation']);
          } catch {}
        }
        ImmersiveBarManager.lastDiag = 'restored_ok';
      }
    }).catch(() => {});
  }

  private static clearTimers(): void {
    if (ImmersiveBarManager.autoHideTimer !== -1) {
      clearTimeout(ImmersiveBarManager.autoHideTimer);
      ImmersiveBarManager.autoHideTimer = -1;
    }
    for (const id of ImmersiveBarManager.reinforceTimers) {
      clearTimeout(id);
    }
    ImmersiveBarManager.reinforceTimers = [];
  }

  private static stopWatchdog(): void {
    if (ImmersiveBarManager.watchdogTimer !== -1) {
      clearInterval(ImmersiveBarManager.watchdogTimer);
      ImmersiveBarManager.watchdogTimer = -1;
    }
  }

  static enterRemoteDesktop(ctx?: common.UIAbilityContext): void {
    ImmersiveBarManager.active = true;
    AppStorage.setOrCreate<boolean>('immersiveRemoteActive', true);
    ImmersiveBarManager.idleHideDeadline = 0;
    ImmersiveBarManager.reinforceHide(ctx);
    ImmersiveBarManager.ensureWatchdog();
  }

  static reinforceHide(ctx?: common.UIAbilityContext): void {
    if (!ImmersiveBarManager.active) {
      return;
    }
    const now = Date.now();
    if (now - ImmersiveBarManager.lastEdgeTouchAt < 1800) {
      ImmersiveBarManager.scheduleAutoHide(2700);
      return;
    }
    ImmersiveBarManager.forceHideWindowUntil = now + 1300;
    ImmersiveBarManager.clearTimers();
    ImmersiveBarManager.enqueueBarState(true, ctx);
    ImmersiveBarManager.lastPeriodicHideAt = now;
    const delays: number[] = [180, 520, 1150];
    for (const ms of delays) {
      const tid = setTimeout(() => {
        if (ImmersiveBarManager.active && Date.now() - ImmersiveBarManager.lastEdgeTouchAt >= 1800) {
          ImmersiveBarManager.enqueueBarState(true);
        }
      }, ms);
      ImmersiveBarManager.reinforceTimers.push(tid);
    }
  }

  static notifyEdgeTouch(): void {
    if (!ImmersiveBarManager.active) {
      return;
    }
    ImmersiveBarManager.lastEdgeTouchAt = Date.now();
    ImmersiveBarManager.forceHideWindowUntil = 0;
    ImmersiveBarManager.scheduleAutoHide(2700);
  }

  static notifyDesktopTouch(): void {
    if (!ImmersiveBarManager.active) {
      return;
    }
    const now = Date.now();
    if (now - ImmersiveBarManager.lastEdgeTouchAt < 350) {
      return;
    }
    if (ImmersiveBarManager.areBarsVisible() || now - ImmersiveBarManager.lastEdgeTouchAt < 12000) {
      ImmersiveBarManager.lastEdgeTouchAt = 0;
      ImmersiveBarManager.idleHideDeadline = 0;
      ImmersiveBarManager.enqueueBarState(true);
      ImmersiveBarManager.lastPeriodicHideAt = now;
    }
  }

  static onAvoidAreaChanged(): void {
    if (!ImmersiveBarManager.active) {
      return;
    }
    const visible = ImmersiveBarManager.areBarsVisible();
    if (!visible) {
      ImmersiveBarManager.idleHideDeadline = 0;
      return;
    }
    const now = Date.now();
    const involuntary = (now < ImmersiveBarManager.forceHideWindowUntil) && (now - ImmersiveBarManager.lastEdgeTouchAt >= 1800);
    ImmersiveBarManager.scheduleAutoHide(involuntary ? 220 : 2600);
  }

  private static scheduleAutoHide(delayMs: number): void {
    if (!ImmersiveBarManager.active) {
      return;
    }
    ImmersiveBarManager.idleHideDeadline = Date.now() + delayMs;
    if (ImmersiveBarManager.autoHideTimer !== -1) {
      clearTimeout(ImmersiveBarManager.autoHideTimer);
    }
    ImmersiveBarManager.autoHideTimer = setTimeout(() => {
      ImmersiveBarManager.autoHideTimer = -1;
      if (!ImmersiveBarManager.active) {
        return;
      }
      ImmersiveBarManager.enqueueBarState(true);
      ImmersiveBarManager.lastPeriodicHideAt = Date.now();
    }, delayMs);
  }

  private static ensureWatchdog(): void {
    if (ImmersiveBarManager.watchdogTimer !== -1) {
      return;
    }
    ImmersiveBarManager.watchdogTimer = setInterval(() => {
      if (!ImmersiveBarManager.active) {
        ImmersiveBarManager.stopWatchdog();
        return;
      }
      const now = Date.now();
      const visible = ImmersiveBarManager.areBarsVisible();
      if (visible) {
        if (ImmersiveBarManager.idleHideDeadline === 0) {
          ImmersiveBarManager.idleHideDeadline = now + 2600;
        } else if (now >= ImmersiveBarManager.idleHideDeadline) {
          ImmersiveBarManager.enqueueBarState(true);
          ImmersiveBarManager.lastPeriodicHideAt = now;
        }
      } else {
        ImmersiveBarManager.idleHideDeadline = 0;
        if (now - ImmersiveBarManager.lastEdgeTouchAt >= 3000 && now - ImmersiveBarManager.lastPeriodicHideAt >= 3200) {
          ImmersiveBarManager.enqueueBarState(true);
          ImmersiveBarManager.lastPeriodicHideAt = now;
        }
      }
    }, 850);
  }

  static exitRemoteDesktop(ctx?: common.UIAbilityContext): void {
    ImmersiveBarManager.active = false;
    AppStorage.setOrCreate<boolean>('immersiveRemoteActive', false);
    ImmersiveBarManager.idleHideDeadline = 0;
    ImmersiveBarManager.forceHideWindowUntil = 0;
    ImmersiveBarManager.lastEdgeTouchAt = 0;
    ImmersiveBarManager.clearTimers();
    ImmersiveBarManager.stopWatchdog();
    ImmersiveBarManager.enqueueBarState(false, ctx);
  }
}
