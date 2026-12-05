/// 底栏切页离开阅读页再回来时，装载音源该采用哪个位置。
///
/// 纯判定，无插件、无 IO，可以直接测。
///
/// 背景：阅读页整页有 14 天 TTL 的 Hive 缓存，页面里的 `audioCurrentPos`
/// 是**加载那一刻**的快照。底栏从 Reader 切到 Grammar 再切回来时，
/// `reloadPage()` 拿到的仍是那份旧快照；而播放器在离开时已经把真实位置
/// 存进 state（并写回服务端）。若按旧快照 `loadAudio()`，单句循环的锚点
/// 会被重置到旧位置/文章开头 —— 用户看到的就是"回来以后从头播"。
///
/// 只在"同一本书、同一页、同一音源"时才让内存位置顶掉页面快照：
/// 真正的换书/换页必须采用新页面给的位置。
library;

/// 导航恢复态下采用哪个位置。
///
/// [livePosition] 是离开前（或之后用户显式 seek 到的）真实位置，
/// [pagePosition] 是页面 HTML 里的快照。
///
/// 返回 null 表示"没有可恢复的位置"，调用方据此不 seek —— 与
/// `player_save_policy.dart` 的 `resumePositionToAdopt` 一致。
Duration? navigationResumePosition({
  required bool sameSource,
  required bool preferLivePosition,
  required Duration? livePosition,
  required Duration? pagePosition,
}) {
  if (!sameSource || !preferLivePosition) return pagePosition;
  // 内存里没有正数位置时不倒退到 0：那等于把用户刚听的地方清掉。
  if (livePosition == null || livePosition <= Duration.zero) return pagePosition;
  return livePosition;
}
