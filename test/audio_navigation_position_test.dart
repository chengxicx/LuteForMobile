// 底栏切页回来后，装载音源该信"播放器内存里的真实位置"还是页面快照。
//
// 回归场景（2026-12-05 真机复现）：MP3 单句循环播到第 1 句 → 底栏 Grammar
// → 底栏 Reader。离开时 reset() 卸了音源，回来 reloadPage() 又把页面里那份
// 过时的 audioCurrentPos 交给 loadAudio()，循环锚点于是被重置到开头。
//
// 这里只测纯判定：同一份音源才允许内存位置顶掉页面快照，且 0 不是位置。

import 'package:flutter_test/flutter_test.dart';
import 'package:song_mobile/features/reader/utils/navigation_position.dart';

Duration? decide({
  required bool sameSource,
  required bool preferLive,
  Duration? live,
  Duration? page,
}) {
  return navigationResumePosition(
    sameSource: sameSource,
    preferLivePosition: preferLive,
    livePosition: live,
    pagePosition: page,
  );
}

void main() {
  const live = Duration(milliseconds: 131000);
  const page = Duration(milliseconds: 42500);

  test('同一份音源、导航恢复态：用内存里的真实位置', () {
    expect(
      decide(sameSource: true, preferLive: true, live: live, page: page),
      live,
    );
  });

  test('页面快照和真实位置一致时原样返回', () {
    expect(
      decide(sameSource: true, preferLive: true, live: page, page: page),
      page,
    );
  });

  test('换书/换页：必须用新页面给的位置', () {
    expect(
      decide(sameSource: false, preferLive: true, live: live, page: page),
      page,
    );
  });

  test('非导航恢复态：页面快照照旧生效', () {
    expect(
      decide(sameSource: true, preferLive: false, live: live, page: page),
      page,
    );
  });

  test('内存位置为 0 时不能把已恢复的进度清成 0', () {
    expect(
      decide(
        sameSource: true,
        preferLive: true,
        live: Duration.zero,
        page: page,
      ),
      page,
    );
  });

  test('没有内存位置时用页面快照', () {
    expect(
      decide(sameSource: true, preferLive: true, live: null, page: page),
      page,
    );
  });

  test('两边都没有位置：返回 null，调用方不 seek', () {
    expect(
      decide(sameSource: true, preferLive: true, live: null, page: null),
      isNull,
    );
  });
}
