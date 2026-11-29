import 'dart:convert';

import '../models/plugin_page_theme.dart';

/// 所有 Web 插件页共用的那层样式：去掉 Lute 全站 chrome、容器归零、铺底色。
///
/// 每个插件页面都继承 Song 的 `base.html`，于是自带宽高的全站导航（logo +
/// Book/Term/Setting 菜单 + 语言选择/搜索/主题按钮）。在手机视口里（Leaf5C
/// ≈ 674 CSS px）那圈 chrome 纯属浪费，hover 式子菜单在触屏上也没法用。
String pluginBaseCss(PluginPageTheme theme) {
  return '''
/* 1. 去掉 Lute 全站导航：logo、h1 标题、Book/Term/Setting 菜单、
      语言选择/搜索/主题按钮、备份盘图标。 */
.menu-bar, .menu, #top-toolbar-placeholder,
#datatables_config_widget_top, #home_backup_icon {
  display: none !important;
}
html, body { margin: 0 !important; padding: 0 !important; }
/* .container 默认 margin: 0 24px；留白交给各插件自己的 padding。 */
.container {
  width: 100% !important;
  margin: 0 !important;
  padding: 0 !important;
  box-sizing: border-box;
}
/* 2. 页面底色与文字色跟 App 一致，避免「深色 App 里弹出一块白板」。 */
body {
  color-scheme: ${theme.dark ? 'dark' : 'light'} !important;
  background-color: ${theme.background} !important;
  color: ${theme.primaryText} !important;
}
''';
}

/// 装载样式的 JS。
///
/// 与 `eInkPaperScript` 同一套写法：取同 id 的 `<style>`、改 `textContent`、
/// 再 `appendChild` 一次 —— 已存在的节点会被"移动"到 head 末尾，于是我们的
/// 样式永远排在页面后加载的样式之后。
///
/// 顺带两件事：
///  * 插件用 `new Audio(url)` 放 `/tts/` 的音频，那个对象不在 DOM 里，退出时
///    `querySelectorAll` 抓不到 —— 在它之前包一层构造函数把实例登记下来，
///    [pluginStopMediaScript] 才停得掉；
///  * 墨水屏上 `scrollTo({behavior:'smooth'})` 是一次几十帧的全屏刷新，只把
///    smooth 降级成 auto，位置原样保留。
String pluginInjectionScript({
  required String pluginId,
  required String css,
  required bool eInk,
}) {
  final encoded = jsonEncode(css);
  final audioKey = 'lutePluginAudioPatched';
  return '''
(function () {
  var id = 'lute-plugin-chrome-$pluginId';
  var s = document.getElementById(id);
  if (!s) { s = document.createElement('style'); s.id = id; }
  s.textContent = $encoded;
  (document.head || document.documentElement).appendChild(s);

  if (!window.$audioKey) {
    window.$audioKey = true;
    window.__lutePluginAudios = [];
    var NativeAudio = window.Audio;
    if (NativeAudio) {
      window.Audio = function (src) {
        var a = new NativeAudio(src);
        window.__lutePluginAudios.push(a);
        return a;
      };
      window.Audio.prototype = NativeAudio.prototype;
    }
  }

  if (${eInk ? 'true' : 'false'} && !window.__lutePluginScrollPatched) {
    window.__lutePluginScrollPatched = true;
    var nativeScrollTo = window.scrollTo.bind(window);
    window.scrollTo = function (x, y) {
      if (typeof x === 'object' && x && x.behavior === 'smooth') {
        return nativeScrollTo({ left: x.left || 0, top: x.top || 0, behavior: 'auto' });
      }
      return nativeScrollTo(x, y);
    };
  }
})();
''';
}

/// 退出整页前停掉页面正在放的声音。
const String pluginStopMediaScript = '''
(function () {
  try { window.speechSynthesis && window.speechSynthesis.cancel(); } catch (e) {}
  var live = window.__lutePluginAudios || [];
  for (var i = 0; i < live.length; i++) {
    try { live[i].pause(); } catch (e) {}
  }
  var media = document.querySelectorAll('audio, video');
  for (var j = 0; j < media.length; j++) {
    try { media[j].pause(); } catch (e) {}
  }
})();
''';
