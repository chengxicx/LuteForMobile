import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:song_mobile/features/reader/widgets/page_navigation_card.dart';

/// 跳页工具卡的几何与返回值。
///
/// 这张卡存在的主要理由是「长书拖得准」：旧的 AlertDialog 把滑轨夹在
/// content padding 24 + 轨道 overlay 24 之间，368dp 屏上只剩 183dp 行程。
/// 所以这里不只断言文字，还钉住滑轨占屏宽的比例 —— 谁再加一层内边距就会红。
void main() {
  // 368dp × 3.5 = 1288 物理像素，与 OnePlus（1272）/ Leaf 5C 同量级。
  void usePhone(WidgetTester tester) {
    tester.view.physicalSize = const Size(1288, 2792);
    tester.view.devicePixelRatio = 3.5;
    addTearDown(tester.view.reset);
  }

  Widget harness({
    required int current,
    required int count,
    void Function(int?)? onResult,
  }) {
    return MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final result = await showDialog<int>(
                context: context,
                builder: (_) => PageNavigationCard(
                  currentPage: current,
                  pageCount: count,
                ),
              );
              onResult?.call(result);
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
  }

  testWidgets('滑轨占屏宽 85% 以上（旧弹窗只有 50%）', (tester) async {
    usePhone(tester);
    await tester.pumpWidget(harness(current: 2150, count: 3685));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final sliderWidth = tester.getSize(find.byType(Slider)).width;
    final screenWidth = tester.view.physicalSize.width /
        tester.view.devicePixelRatio;

    expect(sliderWidth / screenWidth, greaterThan(0.85));
  });

  testWidgets('当前页与大页数一起显示', (tester) async {
    usePhone(tester);
    await tester.pumpWidget(harness(current: 2150, count: 3685));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('2150'), findsOneWidget);
    expect(find.text('/ 3685'), findsOneWidget);
    expect(find.text('58%'), findsOneWidget);
    expect(find.text('GO TO PAGE'), findsOneWidget);
  });

  testWidgets('Go 返回拖到的页，Cancel 返回 null', (tester) async {
    usePhone(tester);
    int? result;

    await tester.pumpWidget(
      harness(current: 10, count: 500, onResult: (v) => result = v),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    // 拖到滑轨最右端：应落在最后一页。
    await tester.drag(find.byType(Slider), const Offset(600, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Go'));
    await tester.pumpAndSettle();

    expect(result, 500);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(result, isNull);
  });

  testWidgets('单页的书也不崩（滑轨退化成两端相同）', (tester) async {
    usePhone(tester);
    await tester.pumpWidget(harness(current: 1, count: 1));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(Slider), findsOneWidget);
  });
}
