import 'package:flutter/material.dart';

import '../../../../shared/theme/player_palette.dart';

/// 卡片式播放条外壳,MP3 与 TTS 朗读两个播放条共用。
///
/// 播放器从整宽色带改为浮在阅读区上方的圆角卡片:彩色主题下是"一块带棱边的
/// 板"——卡面渐变(顶部受光)、顶边 1px 高光、四周 1px 极淡描边、柔和投影,
/// 圆角 20;eInk 下没有阴影/渐变语义(灰阶里渐变会分成脏色带),改用整圈
/// 2px 实色描边保持同样的轮廓 —— 1px 在 16 级灰阶里会淡成浅灰。
/// 配色全部取自 [PlayerPalette]。
/// 报错条也在壳内,由调用方决定能否关闭。
class PlayerCard extends StatelessWidget {
  final Widget child;

  /// 非空时在卡片顶部显示报错条。
  final String? errorMessage;

  /// 报错条末尾关闭按钮的回调;为 null 时不显示关闭按钮。
  final VoidCallback? onDismissError;

  /// 中性提示(不是错误):例如「书的语言未解析,朗读按回退语言 en」。
  /// 语义与 [errorMessage] 不同,所以既不带 Error: 前缀,也不染成报错色 ——
  /// 它说的是一件需要知道、但并不是故障的事。
  final String? notice;

  /// 提示条末尾关闭按钮的回调;为 null 时不显示关闭按钮。
  final VoidCallback? onDismissNotice;

  const PlayerCard({
    super.key,
    required this.child,
    this.errorMessage,
    this.onDismissError,
    this.notice,
    this.onDismissNotice,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.playerPalette;
    final radius = BorderRadius.circular(palette.cardRadius);
    final gradient = palette.cardGradient;
    final rim = palette.cardRim;

    // 两种轮廓，互斥：
    //   · 材质卡（彩色主题）：四周 1px 极淡描边做"厚度"，顶边另叠 1px
    //     高光做"棱边"。棱边不能写成 Border(top:...) —— Flutter 的
    //     BoxDecoration 明确禁止"非均匀色的 border + borderRadius"
    //     （box_border.dart 里直接抛 FlutterError），所以顶部高光是裁剪
    //     之后独立画的一条线。
    //   · 墨水屏：整圈 2px 实色描边（1px 在 16 级灰阶里会淡成浅灰）。
    Border? border;
    if (palette.cardBorderWidth > 0) {
      border = Border.all(
        color: palette.cardBorder,
        width: palette.cardBorderWidth,
      );
    } else if (palette.cardRing != null) {
      border = Border.all(color: palette.cardRing!);
    }

    Widget body = Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (errorMessage != null)
            _buildBanner(
              context,
              message: errorMessage!,
              background: palette.errorBackground,
              ink: palette.errorInk,
              onDismiss: onDismissError,
            ),
          if (notice != null)
            _buildBanner(
              context,
              message: notice!,
              // 中性色:既不是报错的粉底,也不是卡面本色(后者在彩色主题里
              // 会彻底看不见)。groupFill 是这套配色里现成的"次要区块底"。
              background: palette.groupFill,
              ink: palette.icon,
              onDismiss: onDismissNotice,
            ),
          child,
        ],
      ),
    );

    if (rim != null) {
      body = ClipRRect(
        borderRadius: radius,
        child: Stack(
          children: [
            body,
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SizedBox(height: 1, child: ColoredBox(color: rim)),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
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

  Widget _buildBanner(
    BuildContext context, {
    required String message,
    required Color background,
    required Color ink,
    required VoidCallback? onDismiss,
  }) {
    final palette = context.playerPalette;
    // 墨水屏下提示底就是卡面本身(原先那层 20% 透明粉在灰阶里不存在),
    // 所以补一圈 1px 描边,让"这是一条独立提示"还看得出来。
    final needsBorder = palette.eInk;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(10),
        border: needsBorder
            ? Border.all(color: palette.cardBorder, width: 1)
            : null,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: ink, fontSize: palette.labelFontSize),
            ),
          ),
          if (onDismiss != null)
            IconButton(
              icon: Icon(Icons.close, size: 18, color: ink),
              onPressed: onDismiss,
              padding: EdgeInsets.zero,
              visualDensity: VisualDensity.compact,
              tooltip: 'Dismiss',
            ),
        ],
      ),
    );
  }
}
