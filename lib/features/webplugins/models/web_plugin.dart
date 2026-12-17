import 'package:flutter/material.dart';

import '../../lexitown/page/lexitown_page_css.dart';
import '../../murmurtown/page/murmurtown_page_css.dart';
import '../../picwords/page/picwords_page_css.dart';
import 'plugin_page_theme.dart';

/// 一个「Web 插件」在 App 里的描述：入口卡怎么显示、整页打开哪个地址、
/// 怎么判断服务器装没装、注入什么样式。
///
/// 加第三个插件 = 在这里多一个 const + 一行 [webPlugins]，不再复制 WebView
/// 管道（cookie / Basic Auth / 登录态 / 站外链接拦截 / 墨水屏重绘）。
@immutable
class WebPlugin {
  /// provider 家族键，也是日志里的标识。
  final String id;

  /// 入口卡标题与整页 AppBar 标题。
  final String title;
  final IconData icon;

  /// 蓝图挂载路径，**带尾斜杠**（`/picwords/`）；页面地址 = 服务器 + 它。
  final String path;

  /// 探测用的静态资源（相对服务器根）。
  ///
  /// 探静态包而不是 `*/api/state`：后者会加载整份词表/关卡并算 due，弱 CPU 上
  /// 秒级；而这份 JS 正是页面必需的客户端代码 —— 拿不到它页面一定打不开，
  /// 判据与结论正好对齐。
  final String probeAssetPath;

  /// 可用时入口卡上的那行说明。
  final String availableSubtitle;

  /// 整页首次加载时的提示语。
  final String loadingMessage;

  /// 整页加载失败时的标题。
  final String failureTitle;

  /// 404 时整页展示的原因（入口卡会直接藏掉，这里是兜底的手输地址/收藏场景）。
  final String notInstalledMessage;

  /// 页面级 CSS。去 chrome、容器归零、body 底色由 `pluginBaseCss` 统一处理。
  final String Function(PluginPageTheme theme, {required bool eInk}) pageCss;

  const WebPlugin({
    required this.id,
    required this.title,
    required this.icon,
    required this.path,
    required this.probeAssetPath,
    required this.availableSubtitle,
    required this.loadingMessage,
    required this.failureTitle,
    required this.notInstalledMessage,
    required this.pageCss,
  });

  /// `{serverUrl}/picwords/` 形态的整页地址。
  String pageUrl(String serverUrl) {
    final base = serverUrl.endsWith('/')
        ? serverUrl.substring(0, serverUrl.length - 1)
        : serverUrl;
    return '$base$path';
  }

  /// 这个 URL 是不是本插件自己的页面（含子路径）。
  ///
  /// [basePath] 是服务器可能部署在子路径时的前缀（`''` 或 `/lute`）。
  bool ownsPath(Uri uri, String basePath) {
    final prefix = '$basePath${path.endsWith('/') ? path.substring(0, path.length - 1) : path}';
    return uri.path == prefix || uri.path.startsWith('$prefix/');
  }

  @override
  bool operator ==(Object other) => other is WebPlugin && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// Review 落地页的「看图背单词」（lute-picwords）。
const WebPlugin picWordsPlugin = WebPlugin(
  id: 'picwords',
  title: 'Picture Words',
  icon: Icons.photo_library_outlined,
  path: '/picwords/',
  probeAssetPath: '/picwords/static/js/picwords.js',
  availableSubtitle: 'Learn words from pictures · 看图背单词',
  loadingMessage: 'Opening the picture album \u2026',
  failureTitle: 'Picture Words could not load',
  notInstalledMessage: 'The Picture Words plugin is not installed on this server.',
  pageCss: picWordsPageCss,
);

/// Review 落地页的「词彩小镇」（lute-lexitown）。
const WebPlugin lexiTownPlugin = WebPlugin(
  id: 'lexitown',
  title: 'LexiTown',
  icon: Icons.holiday_village_outlined,
  path: '/lexitown/',
  probeAssetPath: '/lexitown/static/js/main.js',
  availableSubtitle: 'Light up a 3D town word by word · 词彩小镇',
  loadingMessage: 'Opening the town \u2026',
  failureTitle: 'LexiTown could not load',
  notInstalledMessage: 'The LexiTown plugin is not installed on this server.',
  pageCss: lexiTownPageCss,
);

/// Review 落地页的「低语镇」（lute-murmurtown）。
const WebPlugin murmurTownPlugin = WebPlugin(
  id: 'murmurtown',
  title: 'Murmur Town',
  icon: Icons.location_city_outlined,
  path: '/murmurtown/',
  probeAssetPath: '/murmurtown/static/js/main.js',
  availableSubtitle: 'Walk a 3D town and collect its words · 低语镇',
  loadingMessage: 'Opening the town \u2026',
  failureTitle: 'Murmur Town could not load',
  notInstalledMessage: 'The Murmur Town plugin is not installed on this server.',
  pageCss: murmurTownPageCss,
);

/// Review 落地页上依次列出的 Web 插件入口（顺序即显示顺序）。
const List<WebPlugin> webPlugins = [
  picWordsPlugin,
  lexiTownPlugin,
  murmurTownPlugin,
];
