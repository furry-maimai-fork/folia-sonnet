import { useEffect } from 'react';
import { Style, StatusBar } from '@capacitor/status-bar';
import { isCapacitorAndroid, isCapacitorIOS } from '../platform/runtime';
import { readStoredAndroidPhoneFitOrientation, syncAndroidPhoneFitNative } from '../services/androidPhoneLayout';

// 当前文件：标记 Capacitor Android 运行时，并让系统栏图标跟随 Folia 明暗主题。

/**
 * Capacitor Android 下的系统栏处理。
 *
 * 这里**刻意不调用** StatusBar.setOverlaysWebView：插件内部走的是已废弃的
 * decorView.setSystemUiVisibility(SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN)，
 * 它只覆盖状态栏、不覆盖底部导航栏，而且是在 JS 加载后才执行的，
 * 会把 MainActivity 已经压好的全沉浸状态冲掉 —— 表现就是顶部/底部留出一条空白带。
 *
 * 全沉浸与内容铺满现在统一由原生侧负责（MainActivity.applyImmersiveMode，
 * 里面同时做了 setDecorFitsSystemWindows(false) 与双栏透明）。
 *
 * setStyle 保留：它只调 setAppearanceLightStatusBars，改的是图标明暗，
 * 不碰 systemUiVisibility，不会破坏沉浸态。
 */
export const useCapacitorSystemBars = (isDaylight: boolean): void => {
  useEffect(() => {
    if (isCapacitorIOS()) {
      // Make the WKWebView itself cover the status bar and home-indicator areas; content inside still
      // reads env(safe-area-inset-*) for its controls.
      const root = document.documentElement;
      root.dataset.runtime = 'capacitor-ios';
      // WKWebView 的 safe-area env 在覆盖状态栏后可能一直是 0；用固定值兜底，写 inline 确保压过 :root。
      root.style.setProperty('--folia-safe-area-top', '60px');
      // 恢复上次保存的「强制横屏」；Android 由原生侧自己恢复，这里补 iOS。
      syncAndroidPhoneFitNative(true, readStoredAndroidPhoneFitOrientation());
      // 禁止 iOS 输入框聚焦自动放大：配合 CSS 的 16px 输入控件字号，限制视口缩放。
      const viewport = document.querySelector<HTMLMetaElement>('meta[name="viewport"]');
      const previousViewport = viewport?.content;
      if (viewport) {
        viewport.content = 'width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no, viewport-fit=cover';
      }
      void StatusBar.setOverlaysWebView({ overlay: true }).catch(() => undefined);
      void StatusBar.setStyle({ style: isDaylight ? Style.Dark : Style.Light }).catch(() => undefined);
      return () => {
        delete root.dataset.runtime;
        root.style.removeProperty('--folia-safe-area-top');
        if (viewport && previousViewport !== undefined) viewport.content = previousViewport;
      };
    }
    if (!isCapacitorAndroid()) return;

    document.documentElement.dataset.runtime = 'capacitor-android';
    // 必须接住：插件没注册（或某个 ROM 上不认）时这里会 reject，`void` 掉就变成一条
    // 未处理的 Promise 拒绝 —— 日志里那一串
    // `Unhandled rejection: "StatusBar" plugin is not implemented on android` 就是它。
    // 图标明暗不是关键功能，失败了不该把整条启动日志污染掉。
    StatusBar.setStyle({ style: isDaylight ? Style.Dark : Style.Light }).catch((error: unknown) => {
      console.warn('[SystemBars] StatusBar.setStyle failed', error);
    });

    return () => {
      delete document.documentElement.dataset.runtime;
    };
  }, [isDaylight]);
};
