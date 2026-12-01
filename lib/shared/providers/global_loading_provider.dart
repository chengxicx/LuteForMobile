import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../features/books/providers/books_provider.dart';
import '../../features/reader/providers/reader_provider.dart';

/// 任何「用户看得见的等待」都算加载，只有一样除外：词条 tooltip 预取。
///
/// tooltip 是翻页后为下一页提前拉的后台数据（一页几十个词条，逐个请求，
/// 好几秒才停）。把它算进来，左上角汉堡上那圈 spinner 会跟着翻页一直转，
/// 看上去像「每翻一页都在加载」—— 而正文其实早就从缓存出来了。它现在是
/// 纯后台行为，不该出现在全局加载指示里。
final globalLoadingProvider = Provider<bool>((ref) {
  final booksState = ref.watch(booksProvider);
  final readerState = ref.watch(readerProvider);

  return booksState.isRefreshing ||
      readerState.isLoading ||
      readerState.isBackgroundRefreshing;
});
