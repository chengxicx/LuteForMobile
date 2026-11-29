import '../../webplugins/models/plugin_page_theme.dart';

/// lute-lexitown（词彩小镇）页面级样式。
///
/// 与 picwords 不同，这张页面**不接 App 配色**：`#nt_app` 是一块
/// `position: fixed; inset: 0` 的 3D 舞台，深色底是场景本身的一部分（灰阶房间
/// + 点亮后恢复的颜色），换成 App 的浅色反而会让 HUD 与场景一起发白。
/// 这里只做三件事：不让页面滚动（舞台自己管手势）、把 body 底色先铺成游戏的
/// 深色避免白闪、以及给 App 里的窄视口让出安全区。
String lexiTownPageCss(PluginPageTheme theme, {required bool eInk}) {
  return '''
html, body {
  overflow: hidden !important;
  overscroll-behavior: none !important;
  background: #0d1017 !important;
}
/* 舞台自己处理触摸手势，别让浏览器把拖拽当成滚动/回弹。 */
#nt_app, #nt_canvas_host, #nt_canvas {
  touch-action: none;
  overscroll-behavior: none;
}
/* 刘海屏/圆角屏：HUD 与右上角菜单别顶到切口下面。 */
#nt_hud { top: max(16px, env(safe-area-inset-top)) !important; }
#nt_topbar { top: max(16px, env(safe-area-inset-top)) !important; }
#nt_hint { bottom: max(18px, env(safe-area-inset-bottom)) !important; }
''';
}
