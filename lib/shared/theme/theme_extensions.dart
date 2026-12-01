import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'theme_definitions.dart';
import 'theme_presets.dart';
import 'app_theme.dart';
import 'eink_scope.dart';

extension BuildContextExtension on BuildContext {
  AppThemeColorScheme get appColorScheme {
    final extension = Theme.of(this).extension<AppThemeColorExtension>();
    return extension?.colorScheme ?? darkThemePreset;
  }

  Map<int, StatusMode> get statusModes {
    final extension = Theme.of(this).extension<AppThemeColorExtension>();
    return extension?.statusModes ?? defaultStatusModes();
  }

  /// 播放条的图标色。
  ///
  /// 墨水屏下换成页面文字色：`audio.icon` 是给深紫卡面（`audio.background`）
  /// 配的白色，而 YouTube 条、漫画顶条这类"直接画在页面上"的播放控件在墨水屏
  /// 下卡面是页面本身 —— 白图标落在白纸上等于隐身（2026-09-26 Leaf 5C 反馈）。
  /// 卡面内的播放条另有 [playerPalette]，那边连底带边一起换。
  Color get audioPlayerIcon =>
      eInk ? appColorScheme.text.primary : appColorScheme.audio.icon;

  /// 播放条卡面。墨水屏下换成页面底色，轮廓交给 2px 描边
  /// （Kaleido 3 的彩色层只有 150ppi，深紫量化后是脏灰）。
  Color get audioPlayerBackground =>
      eInk ? appColorScheme.background.surface : appColorScheme.audio.background;

  Color get audioBookmark => appColorScheme.audio.bookmark;
  Color get audioError => appColorScheme.audio.error;
  Color get audioErrorBackground => appColorScheme.audio.errorBackground;

  /// Background of the line the player is currently reading, drawn in the
  /// reading text itself so the reader can follow along there and not only in
  /// the player bar.
  ///
  /// A tint of [audioBookmark] composited over the page background rather
  /// than a translucent colour: the block has to be one solid mark (a word's
  /// own status colour is replaced by it), and compositing here is what lets
  /// [playingLineText] be picked against the real thing.  Amber on the colour
  /// themes, grey on the monochrome one.  At 28% the block sits ~27 ΔE from
  /// the light page background, ~33 from the dark one and ~20 from the
  /// monochrome one -- see test/palette_contrast_test.dart.
  Color get playingLineHighlight => resolvePlayingLineHighlight(appColorScheme);

  /// Text colour for words on the playing line.
  ///
  /// The per-word status text colours are chosen against the status swatches,
  /// which the playing block replaces: the dark theme's status text is
  /// near-black and its block is mid-brown, so a status word left alone would
  /// go dark-on-dark.  The page's own text colour is legible on all three
  /// themes' blocks (>= 4.5:1), and the whole line reading in one colour is
  /// what makes the mark read as a single line.
  Color get playingLineText => appColorScheme.text.primary;

  Color get status1 => appColorScheme.status.status1;
  Color get status2 => appColorScheme.status.status2;
  Color get status3 => appColorScheme.status.status3;
  Color get status4 => appColorScheme.status.status4;
  Color get status5 => appColorScheme.status.status5;
  Color get status98 => appColorScheme.status.status98;
  Color get status99 => appColorScheme.status.status99;
  Color get status0 => appColorScheme.status.status0;
  Color get wordGlowColor => appColorScheme.status.wordGlowColor;
  Color get multiTermSelectionColor =>
      appColorScheme.status.multiTermSelectionColor;

  Color get success => appColorScheme.semantic.success;
  Color get warning => appColorScheme.semantic.warning;
  Color get error => appColorScheme.error.error;
  Color get info => appColorScheme.semantic.info;

  Color get connected => appColorScheme.semantic.connected;
  Color get disconnected => appColorScheme.semantic.disconnected;

  Color get aiProvider => appColorScheme.semantic.aiProvider;
  Color get localProvider => appColorScheme.semantic.localProvider;

  Color get m3Primary => appColorScheme.material3.primary;
  Color get m3Secondary => appColorScheme.material3.secondary;
  Color get m3Tertiary => appColorScheme.material3.tertiary;
  Color get m3PrimaryContainer => appColorScheme.material3.primaryContainer;
  Color get m3SecondaryContainer => appColorScheme.material3.secondaryContainer;
  Color get m3TertiaryContainer => appColorScheme.material3.tertiaryContainer;

  Color getStatusTextColor(String status) {
    final statusNum = int.tryParse(status);
    if (statusNum == null) return appColorScheme.text.primary;
    final mode = statusModes[statusNum] ?? StatusMode.background;
    final statusColor = getStatusColor(status);

    if (mode == StatusMode.none) {
      return appColorScheme.text.primary;
    }
    if (mode == StatusMode.text) {
      return statusColor;
    }
    return appColorScheme.status.highlightedText;
  }

  Color? getStatusBackgroundColor(String status) {
    final statusNum = int.tryParse(status) ?? 0;
    final mode = statusModes[statusNum] ?? StatusMode.background;
    if (mode != StatusMode.background) return null;
    return getStatusColor(status);
  }

  Color getStatusColor(String status) {
    switch (status) {
      case '1':
        return appColorScheme.status.status1;
      case '2':
        return appColorScheme.status.status2;
      case '3':
        return appColorScheme.status.status3;
      case '4':
        return appColorScheme.status.status4;
      case '5':
        return appColorScheme.status.status5;
      case '98':
        return appColorScheme.status.status98;
      case '99':
        return appColorScheme.status.status99;
      case '0':
      default:
        return appColorScheme.status.status0;
    }
  }

  Color getStatusColorWithOpacity(String status, {double opacity = 0.1}) {
    return getStatusColor(status).withValues(alpha: opacity);
  }

  /// Always returns a visible status swatch color for charts/legends/stats.
  Color getStatusColorForVisualization(String status) {
    final color = getStatusColor(status);
    return color.a == 0 ? color.withValues(alpha: 1.0) : color;
  }
}

/// [BuildContextExtension.playingLineHighlight] 的纯函数版本。
///
/// 单独拆出来是为了让配色守护测试（test/palette_contrast_test.dart）直接对
/// 「主题 → 底纹色」这一步断言，不必造一个 BuildContext。
///
/// 为什么不是简单的「bookmark 28% 压页面底色」：单色主题的 `audio.bookmark`
/// 是给**黑卡上的书签刻度**用的浅灰（黑白预设 #999999），它压到白纸底色上
/// 只剩 #E2E2E2 —— CIE76 ΔE 仅 10，朗读行几乎糊进背景（2026-12-01 全量测试
/// 抓到的回归）。这种时候改用页面文字色当底纹：#000 28% 压 #FFFFFF 得
/// #B8B8B8，ΔE 20.6，而文字色与页面底色本来就是最可读的一对。
Color resolvePlayingLineHighlight(AppThemeColorScheme colors) {
  final background = colors.background.background;
  final tinted = Color.alphaBlend(
    colors.audio.bookmark.withValues(alpha: 0.28),
    background,
  );
  if (_deltaE76(tinted, background) >= _minPlayingLineDeltaE) return tinted;
  return Color.alphaBlend(
    colors.text.primary.withValues(alpha: 0.28),
    background,
  );
}

/// 朗读行底纹与页面底色至少拉开的 CIE76 ΔE。
/// 与 test/palette_contrast_test.dart 的阈值同源，改这里要同步改那边。
const double _minPlayingLineDeltaE = 20;

double _srgbToLinear(double v) =>
    v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();

/// sRGB -> CIELAB（D65 白点），只用于上面的 ΔE 判断。
List<double> _toLab(Color c) {
  final r = _srgbToLinear(c.r);
  final g = _srgbToLinear(c.g);
  final b = _srgbToLinear(c.b);

  final x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047;
  final y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b;
  final z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883;

  double f(double t) =>
      t > 0.008856 ? math.pow(t, 1 / 3).toDouble() : 7.787 * t + 16 / 116;

  final fx = f(x);
  final fy = f(y);
  final fz = f(z);

  return [116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)];
}

double _deltaE76(Color a, Color b) {
  final la = _toLab(a);
  final lb = _toLab(b);
  final dl = la[0] - lb[0];
  final da = la[1] - lb[1];
  final db = la[2] - lb[2];
  return math.sqrt(dl * dl + da * da + db * db);
}

extension AppTextThemeExtension on TextTheme {
  TextStyle get statusBadge {
    return const TextStyle(fontSize: 12, fontWeight: FontWeight.w500);
  }

  TextStyle get providerBadge {
    return const TextStyle(fontSize: 10, fontWeight: FontWeight.w600);
  }
}
