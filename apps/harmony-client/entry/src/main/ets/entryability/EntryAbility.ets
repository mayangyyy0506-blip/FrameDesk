import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError, Callback } from '@kit.BasicServicesKit';
import { display, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ImmersiveBarManager } from '../model/ImmersiveBarManager';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  private foldCallback: Callback<display.FoldStatus> | null = null;

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    AppStorage.setOrCreate<string>('foldStatus', 'folded');
    AppStorage.setOrCreate<boolean>('isFoldable', false);
    AppStorage.setOrCreate<number>('winWidthVp', 390);
    AppStorage.setOrCreate<number>('winHeightVp', 844);
    AppStorage.setOrCreate<number>('safeTopVp', 0);
    AppStorage.setOrCreate<number>('safeBottomVp', 0);
    AppStorage.setOrCreate<number>('safeLeftVp', 0);
    AppStorage.setOrCreate<number>('safeRightVp', 0);
    AppStorage.setOrCreate<number>('keyboardHeightVp', 0);
    AppStorage.setOrCreate<number>('keyboardChangeSeq', 0);
    AppStorage.setOrCreate<boolean>('immersiveRemoteActive', false);
    AppStorage.setOrCreate<number>('foldChangeSeq', 0);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    ImmersiveBarManager.bindWindowStage(windowStage);

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'LuXian', 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      windowStage.getMainWindow().then((win: window.Window) => {
        this.mainWindow = win;
        // CRITICAL: Bind raw unwrapped window.Window directly to singleton — NEVER store window.Window in AppStorage!
        ImmersiveBarManager.bindMainWindow(win);

        // Edge-to-edge fullscreen layout for Huawei Pura Max unfolded & folded cover screen
        win.setWindowLayoutFullScreen(true).catch((e: BusinessError) => {
          hilog.warn(DOMAIN, 'LuXian', 'setWindowLayoutFullScreen err: %{public}s', e.message);
        });
        win.setWindowSystemBarProperties({
          statusBarColor: '#00000000',
          statusBarContentColor: '#FFFFFF',
          navigationBarColor: '#00000000',
          navigationBarContentColor: '#FFFFFF'
        }).catch(() => {});

        this.syncWindowMetrics(win);
        this.syncAvoidAreas(win);
        this.initFoldMonitor();

        win.on('windowSizeChange', (size: window.Size) => {
          this.applyPixelSize(size.width, size.height);
          this.syncAvoidAreas(win, false);
          if (ImmersiveBarManager.isActive()) {
            ImmersiveBarManager.reinforceHide();
          }
        });
        win.on('avoidAreaChange', () => {
          this.syncAvoidAreas(win, false);
          ImmersiveBarManager.onAvoidAreaChanged();
        });
        win.on('windowEvent', (ev: window.WindowEventType) => {
          if (
            (ev === window.WindowEventType.WINDOW_ACTIVE || ev === window.WindowEventType.WINDOW_SHOWN) &&
            ImmersiveBarManager.isActive()
          ) {
            ImmersiveBarManager.reinforceHide();
          }
        });
        win.on('keyboardHeightChange', (kbPx: number) => {
          let density = 3;
          try {
            density = display.getDefaultDisplaySync().densityPixels || 3;
          } catch {}
          const kbVp = Math.max(0, Math.round((kbPx || 0) / density));
          AppStorage.setOrCreate<number>('keyboardHeightVp', kbVp);
          const kbSeq = (AppStorage.get<number>('keyboardChangeSeq') ?? 0) + 1;
          AppStorage.setOrCreate<number>('keyboardChangeSeq', kbSeq);
          if (kbVp === 0 && ImmersiveBarManager.isActive()) {
            ImmersiveBarManager.reinforceHide();
          }
        });

        // Re-apply immersive hide if user already navigated to RemotePage right as window finished loading
        if (ImmersiveBarManager.isActive()) {
          ImmersiveBarManager.reinforceHide();
        }
      }).catch((e: BusinessError) => {
        hilog.error(DOMAIN, 'LuXian', 'getMainWindow failed: %{public}s', e.message);
      });
    });
  }

  onWindowStageDestroy(): void {
    ImmersiveBarManager.exitRemoteDesktop();
    if (this.foldCallback) {
      try {
        display.off('foldStatusChange', this.foldCallback);
      } catch {}
      this.foldCallback = null;
    }
    this.mainWindow = null;
  }

  private initFoldMonitor(): void {
    try {
      const foldable = display.isFoldable();
      AppStorage.setOrCreate<boolean>('isFoldable', foldable);
      if (foldable) {
        this.applyFoldStatus(display.getFoldStatus());
        this.foldCallback = (status: display.FoldStatus) => {
          this.applyFoldStatus(status);
          if (this.mainWindow) {
            this.syncWindowMetrics(this.mainWindow);
            this.syncAvoidAreas(this.mainWindow, false);
          }
          if (ImmersiveBarManager.isActive()) {
            ImmersiveBarManager.reinforceHide();
          }
        };
        display.on('foldStatusChange', this.foldCallback);
      }
    } catch (e) {
      hilog.warn(DOMAIN, 'LuXian', 'fold monitor unavailable');
    }
  }

  private applyFoldStatus(status: display.FoldStatus): void {
    let label = 'folded';
    if (status === display.FoldStatus.FOLD_STATUS_EXPANDED) {
      label = 'expanded';
    } else if (status === display.FoldStatus.FOLD_STATUS_HALF_FOLDED) {
      label = 'half_folded';
    }
    AppStorage.setOrCreate<string>('foldStatus', label);
    this.bumpSeq();
  }

  private syncWindowMetrics(win: window.Window): void {
    try {
      const props = win.getWindowProperties();
      this.applyPixelSize(props.windowRect.width, props.windowRect.height);
    } catch {}
  }

  private applyPixelSize(pxW: number, pxH: number): void {
    let density = 3;
    try {
      density = display.getDefaultDisplaySync().densityPixels || 3;
    } catch {}
    const wVp = Math.round(pxW / density);
    const hVp = Math.round(pxH / density);
    AppStorage.setOrCreate<number>('winWidthVp', wVp);
    AppStorage.setOrCreate<number>('winHeightVp', hVp);
    if (!AppStorage.get<boolean>('isFoldable')) {
      const minSide = Math.min(wVp, hVp);
      AppStorage.setOrCreate<string>('foldStatus', minSide >= 500 ? 'expanded' : 'folded');
    }
    this.bumpSeq();
  }

  private syncAvoidAreas(win: window.Window, bumpFold: boolean = true): void {
    let density = 3;
    try {
      density = display.getDefaultDisplaySync().densityPixels || 3;
    } catch {}
    try {
      const sys = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const nav = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cut = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const topPx = Math.max(sys.topRect.height, cut.topRect.height);
      const botPx = Math.max(nav.bottomRect.height, sys.bottomRect.height, cut.bottomRect.height);
      const leftPx = Math.max(sys.leftRect.width, cut.leftRect.width);
      const rightPx = Math.max(sys.rightRect.width, cut.rightRect.width);
      AppStorage.setOrCreate<number>('safeTopVp', Math.round(topPx / density));
      AppStorage.setOrCreate<number>('safeBottomVp', Math.round(botPx / density));
      AppStorage.setOrCreate<number>('safeLeftVp', Math.round(leftPx / density));
      AppStorage.setOrCreate<number>('safeRightVp', Math.round(rightPx / density));
      if (bumpFold) {
        this.bumpSeq();
      }
    } catch {}
  }

  private bumpSeq(): void {
    const cur = AppStorage.get<number>('foldChangeSeq') ?? 0;
    AppStorage.setOrCreate<number>('foldChangeSeq', cur + 1);
  }
}
