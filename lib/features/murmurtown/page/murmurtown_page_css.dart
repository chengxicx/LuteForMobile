import '../../webplugins/models/plugin_page_theme.dart';

/// lute-murmurtown（低语镇）页面级样式。
///
/// 和词彩小镇一样是全屏 3D 舞台（`#mt` 自己 `position: fixed; inset: 0`、
/// 自带深色底），不接 App 配色；但首页（`/murmurtown/` 小镇地图）仍是普通
/// 滚动页，所以**不能**把 `html/body` 的 overflow 锁死，否则地图列表在手机
/// 上滚不动。
///
/// 手机竖屏（约 360 CSS px）上，场景顶栏那排控件（返回 / 探索·搜索 /
/// 第一人称·俯瞰 / 地图 / 移动）默认尺寸加起来超过 400px，会把按钮挤到
/// 换行或互相压住；窄屏下收紧圆钮、胶囊按钮的字号与内边距，让它们一行排完。
String murmurTownPageCss(PluginPageTheme theme, {required bool eInk}) {
  return '''
/* 页面自己的底色是深色场景，先铺上，避免 WebView 加载时白闪。 */
#mt { background: #17191a !important; }

/* 舞台自己处理触摸手势；整页只禁止回弹，不禁滚动（小镇地图首页要滚）。 */
html, body { overscroll-behavior: none !important; }
#mt, #mt-canvas, #mt-stick {
  touch-action: none;
  overscroll-behavior: none;
}

/* 刘海屏 / 圆角屏 / 手势条：顶栏、底部控件别顶到切口下面。
   顶部不再叠 env(safe-area-inset-top)：App 的 AppBar / SafeArea 已经让开了
   状态栏，WebView 仍会上报切口 inset，再叠一次会把顶栏压到进度条上。 */
#mt-topbar {
  left: max(16px, env(safe-area-inset-left)) !important;
  right: max(16px, env(safe-area-inset-right)) !important;
}
#mt-bottom {
  left: max(16px, env(safe-area-inset-left)) !important;
  right: max(16px, env(safe-area-inset-right)) !important;
  bottom: max(18px, env(safe-area-inset-bottom)) !important;
}
#mt-emotes {
  right: max(16px, env(safe-area-inset-right)) !important;
  bottom: max(18px, env(safe-area-inset-bottom)) !important;
}
/* 摇杆：参照王者荣耀的位置 —— 圆心落在左下角 (20% 宽, 20% 高)。
   原来用固定 left/bottom，竖屏还凑合，横屏（792×363 CSS px）就变成
   贴左边、悬在半腰。translate 让 left/bottom 指圆心而不是左上角。 */
#mt-stick {
  left: max(20%, 58px) !important;
  bottom: max(20%, 58px) !important;
  transform: translate(-50%, 50%) !important;
}

/* 窄屏：顶栏一行放下五个控件。 */
@media (max-width: 480px) {
  #mt-topbar {
    left: 8px !important;
    right: 8px !important;
    gap: 3px !important;
  }
  .mt-round {
    width: 32px !important;
    height: 32px !important;
    font-size: 16px !important;
  }
  .mt-mode-pill {
    padding: 2px 3px !important;
    gap: 0 !important;
  }
  .mt-mode-pill button {
    padding: 5px 4px !important;
    font-size: 10.5px !important;
    white-space: nowrap !important;
  }
  .mt-mode-sep { height: 13px !important; }
  #mt-view button {
    padding: 5px 4px !important;
    font-size: 10.5px !important;
    white-space: nowrap !important;
  }
  #mt-progress { top: 54px !important; }
  #mt-menu { top: 42px !important; }
  #mt-moves { top: 42px !important; }
}
''';
}
