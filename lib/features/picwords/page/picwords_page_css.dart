import '../../webplugins/models/plugin_page_theme.dart';

/// lute-picwords（看图背单词）页面级样式。
///
/// 只写这张页面自己的东西：去 Lute 全站导航、容器归零、按插件 token 换配色
/// 由 `pluginBaseCss` 统一处理，这里从「App 配色」开始接。
///
/// picwords 的调色板本来就架在 Song 的 token 上（`--pw-ink: var(--font-color)`、
/// `--pw-card: var(--panel-bg)` 等，见 picwords.css:9-17），所以换掉这几个变量
/// 整页就跟 App 的深浅色一致。
String picWordsPageCss(PluginPageTheme theme, {required bool eInk}) {
  final eInkPart = eInk
      ? '''
/* 墨水屏：只关「会连续重绘」和「会脏」的东西，不动配色 ——
   --pw-accent/--pw-sage 是答对/答错的语义色，量化后仍然分得开。 */
.pw-app *, .pw-app *::before, .pw-app *::after {
  animation: none !important;
  transition: none !important;
  box-shadow: none !important;
}
.pw-spinner { display: none !important; }
/* 方角。picwords 里只有一部分圆角走 var(--pw-radius)，其余二十多处是写死的
   9/14/16/18/20/26px 和 50%/99px —— 单压变量压不干净（实测反馈卡仍是圆角），
   所以对整棵子树归零。 */
.pw-app, .pw-app *, .pw-app *::before, .pw-app *::after {
  border-radius: 0 !important;
}
.pw-app { --pw-radius: 0 !important; --pw-shadow: none !important; }
'''
      : '';

  return '''
/* 1. App 配色。picwords 的 --pw-* 都建立在下面这些 Song token 上。 */
body {
  --background-color: ${theme.background} !important;
  --font-color: ${theme.primaryText} !important;
  --panel-bg: ${theme.surface} !important;
  --text-muted: ${theme.secondaryText} !important;
  --border-subtle: ${theme.divider} !important;
  --border-strong: ${theme.divider} !important;
  --light-grey: ${theme.secondaryText} !important;
  --link-color: ${theme.accent} !important;
  --input-bg: ${theme.background} !important;
  --input-fg: ${theme.primaryText} !important;
}

/* 2. 一屏做完一道题。App 里这是全屏页，纵向空间就是屏幕高度；默认布局在
      手机（视口 363×695）上是「顶栏 56 + 标签 32 + 正方形图 323 + 句子 70 +
      选项 134 ≈ 690」，正好顶到边，答完出现反馈就溢出，每题都得往下拖。
      这里收紧纵向节奏、按视口高度给图片封顶，反馈出现时图片再让一档。 */
/* 与 AppBar 返回重复：页面内的「×」退出按钮去掉（退出即返回）。 */
#pw-exit { display: none !important; }
.pw-app { padding-top: 10px !important; padding-bottom: 14px !important; }
.pw-session-top { padding: 0 0 8px !important; }
.pw-label { margin: 0 0 8px !important; }

.pw-prompt-picture { gap: 10px !important; margin-bottom: 12px !important; }
.pw-prompt-picture .pw-art,
.pw-intro-card .pw-art {
  max-height: clamp(140px, 30vh, 300px) !important;
  /* 保持正方形并在列内居中：只压 max-height 会被 grid 拉成宽扁矩形。 */
  width: auto !important;
  justify-self: center !important;
}
.pw-cloze { line-height: 1.45 !important; }

.pw-options { gap: 8px !important; }
.pw-option { min-height: 54px !important; padding: 9px 12px !important; }

/* 出反馈后（对错 + 例句 + 继续）也要留在屏内。图片整张收掉：反馈卡自己带
   缩略图，答案也已经揭晓，这一屏的重点是「对不对 + 例句 + 继续」。 */
.pw-quiz:has(.pw-feedback) .pw-prompt-picture .pw-art {
  display: none !important;
}
.pw-quiz:has(.pw-feedback) .pw-prompt-picture {
  margin-bottom: 8px !important;
}
.pw-feedback { margin-top: 10px !important; padding: 12px !important; }

/* 反馈态把「题干 + 选项」一起压紧：它们此刻只是"刚才那张题"的回放，
   真正要看的是下面的对错、例句和继续。四种题型都要压（看图/释义/听音）。 */
.pw-quiz:has(.pw-feedback) .pw-prompt-word { padding: 6px 0 2px !important; }
.pw-quiz:has(.pw-feedback) .pw-prompt-word .pw-word {
  font-size: clamp(34px, 7vw, 56px) !important;
}
.pw-quiz:has(.pw-feedback) .pw-listen { padding: 4px 0 8px !important; gap: 6px !important; }
.pw-quiz:has(.pw-feedback) .pw-orb { width: 72px !important; height: 72px !important; }
.pw-quiz:has(.pw-feedback) .pw-options { gap: 6px !important; }
.pw-quiz:has(.pw-feedback) .pw-option {
  min-height: 42px !important;
  padding: 6px 10px !important;
}
.pw-quiz:has(.pw-feedback) .pw-options.is-words .pw-option-text {
  font-size: 18px !important;
}

/* 「继续」按钮里的箭头 SVG 在插件 ≤0.1.0 里没有尺寸规则（orb / icon-btn /
   speak 都有，只有按钮漏了）：窄屏按钮被 `flex: 1` 拉满后，图标长成满宽
   巨箭头，按钮被撑到约 200px 高，把自己顶出屏外。插件 0.1.1 已修
   （`.pw-btn svg { 16px }`），这条留着当旧版服务器的兜底 —— 连别人的
   Song 时插件可能还是 0.1.0。 */
.pw-btn svg {
  width: 16px !important;
  height: 16px !important;
  flex: 0 0 auto !important;
}

$eInkPart''';
}
