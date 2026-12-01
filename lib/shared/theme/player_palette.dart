import 'package:flutter/material.dart';

import 'eink_scope.dart';
import 'theme_extensions.dart';

/// 播放条（MP3 / TTS 两条朗读条、YouTube 条、漫画顶条）的整套配色与尺寸。
///
/// 存在的理由：墨水屏和彩色屏要的不是"同一套布局换几个色值"，而是两套表达
/// 方式。2026-09-26 Leaf 5C 真机反馈"播放器看不清"，逐条对上是：
///
/// 1. 深紫卡面（`audio.background` #6750A4）在 Kaleido 3 的半分辨率彩色层上
///    量化成 #5E5E5E 的脏灰，压在它上面的浅色元素跟着一起塌：
///    - 播放键圆底（白 14% 叠紫）≈ #747474，与卡面只差约 1.4 级灰（16 级里）
///      → "按钮"的形状没了，只剩一个白三角浮在灰块上；
///    - 未播滑轨（描边色 30% 叠紫）≈ #6C5B99，与卡面只差约 0.4 级灰
///      → 进度条只剩一个滑块，没有轨道可读。
/// 2. 半透明在 16 级灰阶里会被量化掉（辅助区底 0.08、拖动 overlay 0.12 直接
///    归零）→ 全部换**实色**。
/// 3. 细笔画被灰阶吃掉（18/22px 图标）→ 图标整体放大一档。
/// 4. 激活态（循环 / 自动暂停 / 书签）用琥珀 #FFA000 高亮，而琥珀在灰阶里
///    是 #B5B5B5（对比 3.15:1），比未激活的纯白图标（6.44:1）**更暗** ——
///    开着的那一项反而更不显眼，方向是反的 → 改成**实心圆底 + 反色图标**：
///    "有没有块"比"什么颜色"可靠，而且换成白卡面后琥珀会彻底消失。
/// 5. 进度条两端对比不足 → 已播纯黑、未播实灰、轨道加粗、滑块加大。
///
/// 彩色主题那一支 2026-12-01 改成了「实色材质」：底色取自
/// `audio.background`，再派生"顶部微亮渐变 + 1px 棱边 + 1px 极淡描边"
/// 三件表面，圆角 16 → 20。改的原因不是好看，是网易那种毛玻璃做不出来 ——
/// 正文在 InAppWebView 里，BackdropFilter 对 platform view 的像素差实测
/// 为 0.00，透明度只会让正文透上来。见 test/player_components_test.dart
/// 里对"渐变两个 stop 必须不透明"的断言。
class PlayerPalette {
  /// 是否处于墨水屏模式。仅用于那些"墨水屏下干脆不画"的装饰性元素。
  final bool eInk;

  /// 卡片底色。
  final Color card;

  /// 卡片描边色；[cardBorderWidth] 为 0 时不画。
  final Color cardBorder;
  final double cardBorderWidth;

  /// 卡片投影。墨水屏为 null —— 灰阶下阴影只会变脏。
  final List<BoxShadow>? cardShadow;

  /// 卡面渐变（自上而下两个 stop）。
  ///
  /// 非空 = 走「材质卡」：底色不再是单一色块，而是"顶部受光、底部沉下去"
  /// 的一层渐变；同时 [cardRim] / [cardRing] 补上棱边与厚度。null = 纯色
  /// [card]，墨水屏走这一支。
  final List<Color>? cardGradient;

  /// 顶边 1px 内高光（棱边）。null 表示不画。
  ///
  /// 这是"一块硬质板"最关键的 1px：没有它，渐变就只是脏污的色块过渡。
  final Color? cardRim;

  /// 四周 1px 极淡描边（厚度）。null 表示不画。
  ///
  /// 描边把卡片从背景里"切"出来，比加大投影更省、更干净 ——
  /// 浅色背景上尤其明显。
  final Color? cardRing;

  /// 卡片圆角。材质卡比纯色卡大一档（小圆角撑不起"一块板"的厚度感）。
  final double cardRadius;

  /// 主图标 / 主文字色。
  final Color icon;

  /// 次要文字（时间标签、倍速数字）。
  final Color muted;

  /// 禁用控件（置灰的不可用按钮）。
  ///
  /// 与 [muted] 分开各有一份：muted 的语义是"次要但可读"（彩色主题下
  /// 85% 透明度、墨水屏下就是墨色），拿来做禁用态两套主题都不合格 ——
  /// 彩色主题 85% 白 vs 100% 白几乎看不出差别，墨水屏干脆同色
  /// （2026-10-11 手机实测：切换键置灰后用户"没看出不能按"）。
  final Color disabled;

  /// 激活态颜色（彩色主题：琥珀；墨水屏：实心块上的反色）。
  final Color active;

  /// 激活态的实心底；null 表示像彩色主题那样只用颜色区分。
  final Color? activeFill;

  /// 大播放键的圆底与键面图标色。
  final Color playSurface;
  final Color playInk;
  final double playButtonSize;
  final double playIconSize;

  /// 进度条：已播 / 未播 / 滑块 / 拖动光晕。
  final Color trackActive;
  final Color trackInactive;
  final Color thumb;
  final Color overlay;
  final double trackHeight;
  final double thumbRadius;
  final double overlayRadius;

  /// 书签刻度。
  final Color bookmark;

  /// 书签刻度落在**已播段**上的颜色。
  ///
  /// 彩色模式下已播轨是浅色，[bookmark] 本身就够看，这里取同一个值。
  /// 墨水屏下必须反色：已播轨是黑的、刻度也是黑的话，播放一越过书签，
  /// 那条刻度就整条消失（2026-09-27 Leaf 5C 实测）。
  final Color bookmarkOnActive;

  /// MP3 条上"上一书签/加书签/下一书签"这一组的底色。墨水屏下透明。
  final Color groupFill;

  /// 报错条。
  final Color errorBackground;
  final Color errorInk;

  /// 图标与文字尺寸。
  final double iconSize;

  /// 主控键（MP3 的 ±10s）用的放大档。
  final double largeIconSize;

  /// 时间 / 倍速等小字。
  final double labelFontSize;

  const PlayerPalette({
    required this.eInk,
    required this.card,
    required this.cardBorder,
    required this.cardBorderWidth,
    required this.cardShadow,
    this.cardGradient,
    this.cardRim,
    this.cardRing,
    required this.cardRadius,
    required this.icon,
    required this.muted,
    required this.disabled,
    required this.active,
    required this.activeFill,
    required this.playSurface,
    required this.playInk,
    required this.playButtonSize,
    required this.playIconSize,
    required this.trackActive,
    required this.trackInactive,
    required this.thumb,
    required this.overlay,
    required this.trackHeight,
    required this.thumbRadius,
    required this.overlayRadius,
    required this.bookmark,
    required this.bookmarkOnActive,
    required this.groupFill,
    required this.errorBackground,
    required this.errorInk,
    required this.iconSize,
    required this.largeIconSize,
    required this.labelFontSize,
  });

  /// 按当前 context 解析。墨水屏那一支的所有颜色都是**不透明**的，
  /// 见 test/player_components_test.dart 里的不透明性断言。
  factory PlayerPalette.resolve(BuildContext context) {
    final colors = context.appColorScheme;

    if (context.eInk) {
      final ink = colors.text.primary;
      final surface = colors.background.surface;
      return PlayerPalette(
        eInk: true,
        card: surface,
        cardBorder: ink,
        cardBorderWidth: 2,
        cardShadow: null,
        // 灰阶下渐变只会分成脏色带，棱边/描边也不是这套语言 —— 保持纯色。
        cardGradient: null,
        cardRim: null,
        cardRing: null,
        cardRadius: 16,
        icon: ink,
        muted: ink,
        // 实心中灰（墨与纸的插值）：灰阶下「半亮的键」是经典禁用语言，
        // 不能用透明度（灰阶下会整档消失）。
        disabled: Color.lerp(ink, surface, 0.55)!,
        // 反色：黑圆底上写白图标。
        active: surface,
        activeFill: ink,
        playSurface: ink,
        playInk: surface,
        playButtonSize: 54,
        playIconSize: 32,
        trackActive: ink,
        trackInactive: colors.border.outline,
        thumb: ink,
        // 拖动光晕在灰阶下要么是一圈脏灰要么是白圈，两种都不要。
        overlay: surface,
        trackHeight: 6,
        thumbRadius: 9,
        overlayRadius: 16,
        bookmark: ink,
        bookmarkOnActive: surface,
        groupFill: Colors.transparent,
        errorBackground: surface,
        errorInk: ink,
        iconSize: 24,
        largeIconSize: 28,
        labelFontSize: 13,
      );
    }

    final icon = colors.audio.icon;
    final bookmark = colors.audio.bookmark;
    final outline = colors.border.outline;

    // 卡面材质（路线 1：实色材质）。
    //
    // 底色不再是"品牌紫"死值，而是 [colors.audio.background] 本身 —— 深色
    // 与浅色预设都已改成 #26232A，自建主题仍可在主题编辑器里改这一档。
    // 渐变、棱边、描边全部由它派生：换一个底色，整套材质跟着换，不会出现
    // "紫卡配灰棱边"这种拼接感。
    //
    // 为什么是渐变而不是毛玻璃：正文在 InAppWebView 里，真机实测
    // BackdropFilter 对它 σ=0 与 σ=40 的像素差是 0.00（同位置换 Flutter
    // 自绘内容是 59.24）。半透明只会让正文透上来糊在卡面上，所以"受光"
    // 只能画死在卡面自己身上。
    final cardBase = colors.audio.background;
    final onCard = cardBase.computeLuminance() < 0.5
        ? Colors.white
        : Colors.black;
    // 顶部提 3.5%、底部压 18%：差值够看出"受光"，又不至于变成明显的
    // 双色条。深卡上是 #2A2730 → #1F1D22，与 mockup 逐值同向。
    final cardTop = Color.lerp(cardBase, Colors.white, 0.035)!;
    final cardBottom = Color.lerp(cardBase, Colors.black, 0.18)!;

    return PlayerPalette(
      eInk: false,
      card: cardBase,
      cardBorder: outline,
      cardBorderWidth: 0,
      cardShadow: [
        BoxShadow(
          // 深卡要更实的投影才"落"得住；浅卡用 40% 就脏了。
          color: Colors.black.withValues(
            alpha: onCard == Colors.white ? 0.40 : 0.12,
          ),
          blurRadius: 10,
          offset: const Offset(0, 2),
        ),
      ],
      cardGradient: [cardTop, cardBottom],
      // 棱边 13% / 描边 7%：都在 [onCard] 上取，深卡用白、浅卡用墨。
      cardRim: onCard.withValues(alpha: 0.13),
      cardRing: onCard.withValues(alpha: 0.07),
      cardRadius: 20,
      icon: icon,
      muted: icon.withValues(alpha: 0.85),
      // 45%：明显暗于可用的 100% 白，又不至于在彩底上彻底看不见。
      disabled: icon.withValues(alpha: 0.45),
      active: bookmark,
      activeFill: null,
      playSurface: icon.withValues(alpha: 0.14),
      playInk: icon,
      playButtonSize: 48,
      playIconSize: 28,
      trackActive: icon,
      // 未播轨从"主题 outline 30%"改成"卡面墨色 22%"：换成深卡后
      // outline(#938F99) 30% 压在 #26232A 上只差约 1.6:1，轨道几乎看不出。
      trackInactive: onCard.withValues(alpha: 0.22),
      thumb: icon,
      overlay: icon.withValues(alpha: 0.12),
      trackHeight: 4,
      thumbRadius: 7,
      overlayRadius: 14,
      bookmark: bookmark,
      bookmarkOnActive: bookmark,
      groupFill: onCard.withValues(alpha: 0.08),
      errorBackground: colors.audio.errorBackground,
      errorInk: colors.audio.error,
      iconSize: 22,
      largeIconSize: 26,
      labelFontSize: 11,
    );
  }
}

extension PlayerPaletteContextX on BuildContext {
  /// 当前主题 + 墨水屏开关下的播放条配色。
  PlayerPalette get playerPalette => PlayerPalette.resolve(this);
}
