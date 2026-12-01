import 'package:flutter/material.dart';

import '../../../shared/theme/player_palette.dart';
import '../../../shared/theme/theme_extensions.dart';

/// 「跳到第 N 页」工具卡。
///
/// 原来这里是 Material 默认的 AlertDialog：卡底取页面框架色 #48484A、圆角
/// 28、滑轨被 content padding 24 + 轨道自身 overlay 半径 24 各夹一次，368dp
/// 宽的屏上只剩 183dp 行程 —— 3685 页的书每 dp 要装 20 页，长书根本拖不准。
///
/// 现在改成和播放条同一块「深板」材质（见 [PlayerPalette]：顶部微亮渐变 +
/// 1px 棱边 + 1px 极淡描边 + 圆角 20），因为它就是从播放条 / 顶栏的页码上
/// 点开的，属于同一族控件，卡面跟着播放条走才不会像系统弹窗混进来。滑轨只
/// 留滑块半径那点安全边，368dp 宽的屏上行程 183dp → 297dp（每 dp 从 20 页
/// 降到 12.4 页），墨水屏走 [PlayerPalette] 的纯色 + 2px 描边那一支。
///
/// 返回被选中的页码（取消/点外面返回 null）。
class PageNavigationCard extends StatefulWidget {
  final int currentPage;
  final int pageCount;

  const PageNavigationCard({
    super.key,
    required this.currentPage,
    required this.pageCount,
  });

  @override
  State<PageNavigationCard> createState() => _PageNavigationCardState();
}

class _PageNavigationCardState extends State<PageNavigationCard> {
  /// 滑轨两端给滑块留的安全边（等于滑块半径）。
  ///
  /// 注意这是**滑轨两端**的安全边，不是内边距：[Slider.padding] 一旦非空，
  /// 框架就不再帮轨道内缩（slider_parts.dart 里 `padding == null` 才 inset
  /// 一个 max(overlay, thumb) 半径），轨道会顶到 Slider 的两端 —— 拖到第 1
  /// 页 / 最后一页时滑块有一半被卡片圆角切掉。所以这里显式给滑块半径，
  /// 轨道仍然几乎通宽，但滑块中心始终落在 Slider 内部。
  static const double _thumbRadius = 11;

  late double _page;

  /// 单页的书也要有一个可拖的滑轨，max 至少 2（min == max 会让 [Slider] 除零）。
  double get _maxPage =>
      widget.pageCount < 2 ? 2 : widget.pageCount.toDouble();

  @override
  void initState() {
    super.initState();
    _page = widget.currentPage.toDouble().clamp(1.0, _maxPage);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.playerPalette;
    final colors = context.appColorScheme;

    // 强调色：彩色主题把品牌紫往白提 28%。#6750A4 压在 #26232A 上只有
    // 2.2:1，做 6dp 的滑轨会糊进卡面；提亮后约 4.9:1。墨水屏取墨色，
    // 与播放条的"实心块 + 反色字"是同一套语言。
    final accent = palette.eInk
        ? palette.playSurface
        : Color.lerp(colors.material3.primary, Colors.white, 0.28)!;
    final onAccent = palette.eInk
        ? palette.playInk
        : colors.status.highlightedText;

    final radius = BorderRadius.circular(palette.cardRadius);

    Widget body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 13, 18, 0),
          child: Row(
            children: [
              Text(
                'GO TO PAGE',
                style: TextStyle(
                  color: palette.muted,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.4,
                ),
              ),
              const Spacer(),
              Text(
                '${(_page / _maxPage * 100).round()}%',
                style: TextStyle(
                  color: palette.muted,
                  fontSize: 10.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 7, 18, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                '${_page.round()}',
                style: TextStyle(
                  color: palette.icon,
                  fontSize: 30,
                  fontWeight: FontWeight.w600,
                  height: 1.15,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 7),
              Text(
                '/ ${widget.pageCount}',
                style: TextStyle(
                  color: palette.muted,
                  fontSize: 14,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        // 滑轨两侧只留 [_trackInset]（不是 24+24 的两层 padding）：这是整张
        // 卡要变长的唯一来源，别在这里加内边距。
        Padding(
          padding: const EdgeInsets.fromLTRB(6, 4, 6, 0),
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 6,
              activeTrackColor: accent,
              inactiveTrackColor: palette.trackInactive,
              thumbColor: accent,
              overlayColor: accent.withValues(alpha: 0.16),
              // 页数动辄上千，刻度画出来只会是一条脏带子。
              tickMarkShape: SliderTickMarkShape.noTickMark,
              thumbShape: const RoundSliderThumbShape(
                enabledThumbRadius: _thumbRadius,
                elevation: 0,
                pressedElevation: 0,
              ),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 17),
            ),
            child: Slider(
              value: _page,
              min: 1,
              max: _maxPage,
              divisions: widget.pageCount < 2 ? null : widget.pageCount - 1,
              padding: const EdgeInsets.symmetric(horizontal: _thumbRadius),
              onChanged: (value) => setState(() => _page = value),
            ),
          ),
        ),
        // 首末页码跟着滑轨的两端对齐，拖到哪大致知道离两端有多远。
        Padding(
          padding: const EdgeInsets.fromLTRB(
            6 + _thumbRadius,
            0,
            6 + _thumbRadius,
            0,
          ),
          child: Row(
            children: [
              Text('1', style: _endLabelStyle(palette)),
              const Spacer(),
              Text('${widget.pageCount}', style: _endLabelStyle(palette)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                style: TextButton.styleFrom(
                  foregroundColor: palette.muted,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  shape: const StadiumBorder(),
                ),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 4),
              TextButton(
                onPressed: () => Navigator.of(context).pop(_page.round()),
                style: TextButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: onAccent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 10,
                  ),
                  shape: const StadiumBorder(),
                ),
                child: const Text(
                  'Go',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    // 顶边 1px 高光必须画在裁剪层里：BoxDecoration 不允许"非均匀色的
    // border + borderRadius"（这里是均匀 border，但同样不能用 Border(top:)
    // 叠在圆角上）。与 player_card.dart 的棱边同款。
    if (palette.cardRim != null) {
      body = ClipRRect(
        borderRadius: radius,
        child: Stack(
          children: [
            body,
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SizedBox(
                height: 1,
                child: ColoredBox(color: palette.cardRim!),
              ),
            ),
          ],
        ),
      );
    }

    Border? border;
    if (palette.cardBorderWidth > 0) {
      border = Border.all(
        color: palette.cardBorder,
        width: palette.cardBorderWidth,
      );
    } else if (palette.cardRing != null) {
      border = Border.all(color: palette.cardRing!);
    }

    final gradient = palette.cardGradient;

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      // 40 → 16：卡宽从 283dp 提到 331dp（368dp 屏），这是滑轨变长的另一半。
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: Container(
        decoration: BoxDecoration(
          color: gradient == null ? palette.card : null,
          gradient: gradient == null
              ? null
              : LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: gradient,
                ),
          borderRadius: radius,
          border: border,
          boxShadow: palette.cardShadow,
        ),
        child: body,
      ),
    );
  }

  TextStyle _endLabelStyle(PlayerPalette palette) {
    return TextStyle(
      color: palette.muted.withValues(alpha: 0.55),
      fontSize: 10,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
  }
}
