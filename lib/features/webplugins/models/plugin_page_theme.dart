import 'package:flutter/material.dart';

import '../../../shared/theme/theme_extensions.dart';

/// 注入给 Web 插件页面的主题取值。
///
/// 全部已经换算成 CSS 能吃的 `#RRGGBB`：Flutter 的 `0xAARRGGBB` 直接塞进
/// CSS 会被当成长度或无效值，插件页于是保持自己的深色底，在浅色 App 里就是
/// "突然弹出一块黑板"。
@immutable
class PluginPageTheme {
  final String background;
  final String surface;
  final String primaryText;
  final String secondaryText;
  final String divider;
  final String accent;
  final bool dark;

  const PluginPageTheme({
    required this.background,
    required this.surface,
    required this.primaryText,
    required this.secondaryText,
    required this.divider,
    required this.accent,
    required this.dark,
  });
}

/// 取当前上下文的注入主题；与词卡 AI 页（`_serverAiTheme`）同一套取值规则。
PluginPageTheme pluginPageThemeOf(BuildContext context) {
  final scheme = context.appColorScheme;
  final dark = Theme.of(context).brightness == Brightness.dark;
  return PluginPageTheme(
    background: cssHex(scheme.background.background),
    surface: cssHex(scheme.background.surface),
    primaryText: cssHex(scheme.text.primary),
    secondaryText: cssHex(scheme.text.secondary),
    divider: cssHex(scheme.border.dividerColor),
    // 深色下沿用 M3 深色主题的 primary：浅色主题的 primary 在深底上对比度
    // 不够，链接会糊成一片。
    accent: cssHex(dark ? const Color(0xFFD0BCFF) : scheme.material3.primary),
    dark: dark,
  );
}

/// CSS 不接受 Flutter 的 0xAARRGGBB，这里只取 RGB（主题色都是不透明的）。
String cssHex(Color color) {
  final rgb = color.toARGB32() & 0xFFFFFF;
  return '#${rgb.toRadixString(16).padLeft(6, '0').toUpperCase()}';
}
