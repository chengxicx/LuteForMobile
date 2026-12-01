import 'dart:async';
import 'dart:io'
    show InternetAddressType, NetworkInterface;
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart';
import '../../../core/logger/api_logger.dart';
import '../../../core/network/content_service.dart';
import '../models/manga_page.dart';
import '../models/page_data.dart';
import '../models/paragraph.dart';
import '../models/pdf_page.dart';
import '../models/text_item.dart';
import '../models/term_tooltip.dart';
import '../models/term_form.dart';
import '../models/language_sentence_settings.dart';
import '../repositories/reader_repository.dart';
import '../services/manga_image_prefetch.dart';
import '../../../shared/providers/network_providers.dart';
import '../../../features/settings/providers/settings_provider.dart';

import 'sentence_reader_provider.dart';
import '../../../core/cache/providers/book_progress_provider.dart';
import '../../../core/cache/providers/term_cache_provider.dart';
import '../../../core/cache/providers/tooltip_cache_provider.dart';
import '../../../core/cache/providers/page_cache_provider.dart';
import 'epub_offline_provider.dart';
import '../../../features/terms/providers/terms_provider.dart';
import '../../../shared/providers/app_startup_providers.dart';
import '../../../shared/providers/server_status_provider.dart';
import '../services/page_load_strategy.dart';
import '../../../core/outbox/providers/outbox_provider.dart';
import '../../../core/outbox/status_overlay.dart';
import '../../../core/outbox/models/pending_intent.dart';

@immutable
class ReaderState {
  final bool isLoading;
  final PageData? pageData;
  final String? errorMessage;
  final bool isTermTooltipLoading;
  final bool isTermFormLoading;
  final LanguageSentenceSettings? languageSentenceSettings;
  final bool isBackgroundRefreshing;
  final bool isPreloadingTooltips;

  const ReaderState({
    this.isLoading = false,
    this.pageData,
    this.errorMessage,
    this.isTermTooltipLoading = false,
    this.isTermFormLoading = false,
    this.languageSentenceSettings,
    this.isBackgroundRefreshing = false,
    this.isPreloadingTooltips = false,
  });

  ReaderState copyWith({
    bool? isLoading,
    PageData? pageData,
    String? errorMessage,
    bool? isTermTooltipLoading,
    bool? isTermFormLoading,
    LanguageSentenceSettings? languageSentenceSettings,
    bool? isBackgroundRefreshing,
    bool? isPreloadingTooltips,
  }) {
    return ReaderState(
      isLoading: isLoading ?? this.isLoading,
      pageData: pageData ?? this.pageData,
      errorMessage: errorMessage,
      isTermTooltipLoading: isTermTooltipLoading ?? this.isTermTooltipLoading,
      isTermFormLoading: isTermFormLoading ?? this.isTermFormLoading,
      languageSentenceSettings:
          languageSentenceSettings ?? this.languageSentenceSettings,
      isBackgroundRefreshing:
          isBackgroundRefreshing ?? this.isBackgroundRefreshing,
      isPreloadingTooltips: isPreloadingTooltips ?? this.isPreloadingTooltips,
    );
  }
}

class ReaderNotifier extends Notifier<ReaderState> {
  // Track the current page request to ignore stale responses
  String _currentRequestKey = '';

  /// Which page load is allowed to write state.
  ///
  /// Every non-refresh [loadPage] takes a new number; an answer that comes
  /// back carrying an older one is dropped.  Without this, opening book B
  /// while book A's request is still in flight leaves the winner to timing:
  /// on a slow link A's response lands last and paints book A over book B --
  /// the reader then shows the *previously* opened book while
  /// `settings.currentBookId` points at B (language, TTS and progress all
  /// following the wrong book).  [_currentRequestKey] cannot do this job: it
  /// is only consulted by the background refresh, and it is set *before* the
  /// fetch, so two overlapping loads end up with the same key whenever the
  /// page number matches.
  int _loadGeneration = 0;

  // Sequential prefetch queue - ensures tooltip preloads happen in order
  // and don't overlap (prevents duplicate fetches for shared terms)
  Future<void>? _prefetchQueue;

  /// 页面正文的预取队列，与 [_prefetchQueue] **分开**。
  ///
  /// 两者共用一个串行队列时，一页的几十个词条 tooltip（4 并发、逐个请求）
  /// 会把队列占住数秒；下一次翻页的 [preloadNextPage] 排在它们后面，往往到
  /// 用户翻页那一刻还没轮到，于是每一页都只能等网络 —— 这就是「好像没有
  /// 预取」的由来。正文预取因此独立成队，永远不排在 tooltip 后面。
  Future<void>? _pagePrefetchQueue;

  /// 翻页后那次「服务端状态校正」的等待计时器。
  ///
  /// 见 [_scheduleStatusRefresh]：读者停下来才校正，连翻时跳过。
  Timer? _statusRefreshTimer;

  /// 停留多久才算「停下来了」。
  static const Duration _statusRefreshDelay = Duration(milliseconds: 1200);

  /// Parsed term tooltips, keyed by word id.
  ///
  /// The first layer to answer a tap so it is instant; the on-disk tooltip
  /// cache (prefetched per page, kept 48 hours) is the second -- it makes
  /// taps work offline.  Entries are dropped when a term changes (see
  /// _forgetTooltip); the rest die with the notifier, so nothing needs
  /// invalidating across pages.
  final Map<int, TermTooltip> _tooltipMemory = {};
  static const int _tooltipMemoryMax = 300;

  /// Parallel fetches per tooltip preload pass.
  static const int _maxConcurrentTooltipFetches = 4;

  void _rememberTooltip(int termId, TermTooltip tooltip) {
    if (!_tooltipMemory.containsKey(termId) &&
        _tooltipMemory.length >= _tooltipMemoryMax) {
      // Map preserves insertion order, so this drops the oldest entry.
      _tooltipMemory.remove(_tooltipMemory.keys.first);
    }
    _tooltipMemory[termId] = tooltip;
  }

  /// Drop a term's cached tooltip.  Must run whenever a term's status or content
  /// changes, or the card keeps showing the pre-edit version.
  void _forgetTooltip(int termId) {
    _tooltipMemory.remove(termId);
  }

  @override
  ReaderState build() {
    return const ReaderState();
  }

  /// Adds a prefetch task to the sequential queue.
  /// Ensures that prefetch operations don't overlap and cause duplicate fetches.
  Future<void> _enqueuePrefetch(Future<void> Function() task) async {
    ApiLogger.logRequest(
      '_enqueuePrefetch',
      details: 'queueActive=${_prefetchQueue != null}',
    );
    final future =
        _prefetchQueue?.then((_) => task()).catchError((_) => task()) ?? task();
    _prefetchQueue = future;
    return future;
  }

  /// Adds a page-HTML prefetch task to its own sequential queue.
  ///
  /// Kept separate from [_enqueuePrefetch] so a page turn's warm-up never
  /// queues behind the previous page's tooltip fetches -- see
  /// [_pagePrefetchQueue].
  Future<void> _enqueuePagePrefetch(Future<void> Function() task) async {
    ApiLogger.logRequest(
      '_enqueuePagePrefetch',
      details: 'queueActive=${_pagePrefetchQueue != null}',
    );
    final future =
        _pagePrefetchQueue?.then((_) => task()).catchError((_) => task()) ??
        task();
    _pagePrefetchQueue = future;
    return future;
  }

  /// 翻页之后的「服务端状态校正」，等读者停下来再做。
  ///
  /// 原先每翻一页就立刻发一次 refresh_page 并点亮 isBackgroundRefreshing：
  /// 正文其实已经从缓存出来了，但左上角那圈 spinner 跟着一直转，弱网下要转
  /// 一两秒 —— 看起来就是「每翻一页都在加载」。校正本身只是把别处改过的
  /// 词条状态同步过来（[silent]），晚一点没有任何影响；连翻时旧计时器会被
  /// 新的一页顶掉，只在停下来的那一页补做一次。
  void _scheduleStatusRefresh(
    int bookId,
    int pageNum,
    String requestKey,
    int gen,
  ) {
    _statusRefreshTimer?.cancel();
    _statusRefreshTimer = Timer(_statusRefreshDelay, () {
      // 读者已经翻走 / 换了书：这一页的校正没有意义了。
      if (requestKey != _currentRequestKey || gen != _loadGeneration) return;
      _enqueuePrefetch(
        () => _backgroundRefreshStatuses(
          bookId,
          pageNum,
          requestKey,
          gen,
          silent: true,
        ),
      );
    });
  }

  ReaderRepository get _repository => ref.read(readerRepositoryProvider);

  void clearPageData() {
    // 换书 / 退出阅读：还没到点的状态校正直接作废。
    _statusRefreshTimer?.cancel();
    // Tooltips are keyed by term id only, and term ids are server-global --
    // an account switch must not leave the previous account's card in memory
    // (it would be served before the disk/network layers even get a chance).
    _tooltipMemory.clear();
    state = const ReaderState();
  }

  /// Shown when a book has nothing usable on disk and the server cannot be
  /// reached.  Deliberately distinct from the generic network error: this
  /// one is not worth retrying until there is signal.
  static const String _offlineNoPageMessage =
      'You are offline and this page has not been downloaded yet. '
      'Connect to load it.';

  String _getRequestKey(int bookId, int? pageNum) {
    return '${bookId}_${pageNum ?? 0}';
  }

  /// Whether [pageNum] of [bookId] is already on disk.
  ///
  /// A plain cache read that never touches the network -- this runs on the
  /// book-open path, so a miss has to be cheap and silent.  Expired entries
  /// count as absent (the cache service deletes them as it reports the miss).
  Future<bool> _isPageCached(int bookId, int pageNum) async {
    try {
      final entry = await ref
          .read(pageCacheServiceProvider)
          .getFromCache(bookId, pageNum);
      return entry != null;
    } catch (e) {
      ApiLogger.logError('isPageCached', e, details: 'bookId=$bookId');
      return false;
    }
  }

  /// Term statuses the user changed but the server has not confirmed yet.
  ///
  /// Keyed by term id, valued by the status *string* the UI uses
  /// (`'0'`..`'5'`, `'98'`, `'99'`).  Failed intents are included: the user
  /// still asked for that status, and the page must not silently disagree
  /// with the intent list they can see.
  ///
  /// [serverPage] must be the copy that came off the network, never the local
  /// one.  When an "All Known" is still queued, the words it covers are found
  /// by looking for status-0 items *in that copy* -- locally there are none
  /// left, because the optimistic flip already turned them known, and the
  /// merge would then happily copy the server's status-0 back over them.
  Map<int, String> _pendingStatusesFor(PageData serverPage) {
    final intents = ref.read(outboxServiceProvider).intents;
    if (intents.isEmpty) return const {};

    final pending = pendingStatusByTermId(intents);
    if (hasPendingPageKnown(intents, serverPage.bookId, serverPage.currentPage)) {
      // Cannot disagree with the per-word map: the words this flips are
      // exactly the ones sitting at status 0, which no term intent covers.
      pending.addAll(unknownWordStatuses(serverPage));
    }
    return pending;
  }

  /// Re-applies pending offline edits on top of a page that just arrived.
  ///
  /// The server has never heard of an unsynced edit, so every response it
  /// sends is stale *by construction*.  Without this, a background refresh
  /// one second after a tap would hand back the old status and the word
  /// would visibly revert -- the worst possible feedback for a subway edit.
  PageData _overlayPendingStatuses(PageData page) {
    final pending = _pendingStatusesFor(page);
    if (pending.isEmpty) return page;
    return applyPendingStatuses(page, pending);
  }

  String _formatError(dynamic error) {
    if (error is DioException) {
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
          return 'Connection timed out. Please check your network connection.';
        case DioExceptionType.sendTimeout:
          return 'Request timed out. The server may be slow or unavailable.';
        case DioExceptionType.receiveTimeout:
          return 'Server took too long to respond. Please try again.';
        case DioExceptionType.connectionError:
          return 'Unable to connect to server. Please check your network connection and server settings.';
        case DioExceptionType.badResponse:
          final statusCode = error.response?.statusCode;
          if (statusCode != null && statusCode >= 500) {
            return 'Server error ($statusCode). Please try again later.';
          } else if (statusCode != null && statusCode >= 400) {
            return 'Request error ($statusCode). Please check your settings.';
          }
          return 'Server error occurred. Please try again.';
        case DioExceptionType.cancel:
          return 'Request was cancelled.';
        case DioExceptionType.unknown:
          if (error.error?.toString().contains('Connection refused') == true) {
            return 'Server is not running or is unreachable. Please check your server URL.';
          }
          return 'Network error occurred. Please check your connection.';
        default:
          return 'An unexpected error occurred. Please try again.';
      }
    }
    if (error.toString().contains('Failed to load page')) {
      return 'Could not load page. Please check your network connection.';
    }
    return 'An error occurred: $error';
  }

  /// Loads one page into the reader.
  ///
  /// Returns whether the requested page reached state.  `false` is not
  /// always an error: with [keepCurrentPage] the previous page stays on
  /// screen, and the caller decides what to say about the miss (the reader
  /// turns pages that way so a slow link never blanks the text).
  Future<bool> loadPage({
    required int bookId,
    int? pageNum,
    bool updateReaderState = true,
    bool showFullPageError = true,
    bool useCache = true,
    bool refreshStatuses = false,
    bool keepCurrentPage = false,
  }) async {
    // A background refresh belongs to the load it was queued behind, so it
    // never supersedes anything; every real load makes the ones before it
    // stale.  Answers carrying an older generation are dropped instead of
    // painted over the screen (see [_loadGeneration]).  A load that does not
    // touch the reader's state (the sentence screen's preview fetch) must
    // not supersede the page someone is reading either.
    final ownsScreen = updateReaderState && !refreshStatuses;
    final gen = ownsScreen ? ++_loadGeneration : _loadGeneration;
    // A turn must not erase what is already on screen -- that is the whole
    // difference between "next page" and "open a book".
    final keepOldPage = keepCurrentPage && state.pageData != null;

    if (!_repository.contentService.isConfigured) {
      if (updateReaderState) {
        state = state.copyWith(
          isLoading: false,
          errorMessage: 'Server URL not configured. Please set it in settings.',
        );
      }
      return false;
    }

    // Decide where this load actually starts, before touching any state.
    //
    // Opening a book from the shelf passes no page number, which used to
    // mean "always ask the server" -- so on the subway the app sat on a
    // spinner for 15s while the page sat on disk.  Now a book we have read
    // before resumes from the remembered page, and the server gets to
    // correct that in the background.
    var effectivePageNum = pageNum;
    var resumeFromLocal = false;
    if (!refreshStatuses) {
      final localPage = await ref
          .read(bookProgressServiceProvider)
          .getPage(bookId);
      final localPageCached =
          localPage != null && await _isPageCached(bookId, localPage);
      if (gen != _loadGeneration) return false; // superseded while probing
      // A chapter that has never been read has no remembered page.  If the
      // previous chapter warmed its first page (see [_prefetchNextChapter]),
      // render it from disk instead of asking the server and sitting on a
      // full-screen spinner.
      var resumePage = localPage;
      var resumePageCached = localPageCached;
      if (pageNum == null && localPage == null) {
        if (await _isPageCached(bookId, 1)) {
          resumePage = 1;
          resumePageCached = true;
        }
        if (gen != _loadGeneration) return false;
      }
      final strategy = resolvePageLoadStrategy(
        requestedPage: pageNum,
        localPage: resumePage,
        localPageCached: resumePageCached,
        serverReachable: ServerStatusManager.isReachable,
      );

      if (strategy == PageLoadStrategy.offlineNoCache) {
        // Nothing usable on disk and no way to ask for it.  Fail now
        // rather than letting the request queue hold the spinner for its
        // full 15s safety timeout.
        if (updateReaderState) {
          state = state.copyWith(
            isLoading: false,
            errorMessage: keepOldPage ? null : _offlineNoPageMessage,
          );
        }
        return false;
      }

      resumeFromLocal = strategy == PageLoadStrategy.localCacheThenRefresh;
      if (resumeFromLocal || strategy == PageLoadStrategy.recordNetwork) {
        // A remembered page that is *not* cached still beats letting the
        // server choose: the network branch below fetches this exact page.
        effectivePageNum = resumePage;
      }
    }

    // Set the current request key to track this page load
    final requestKey = _getRequestKey(bookId, effectivePageNum);
    _currentRequestKey = requestKey;

    ApiLogger.logRequest(
      'loadPage',
      details:
          'requestKey=$requestKey, useCache=$useCache, refreshStatuses=$refreshStatuses, gen=$gen',
    );

    if (updateReaderState && !refreshStatuses && !keepOldPage) {
      state = state.copyWith(isLoading: true);
    }

    // Safety timeout - if loading takes more than 15 seconds, force stop.
    // Only the load that owns the spinner may end it: an older timer firing
    // over a newer load used to paint "Loading timed out" over a page that
    // was still on its way.
    Timer? safetyTimeout;
    if (updateReaderState && !refreshStatuses && !keepOldPage) {
      safetyTimeout = Timer(const Duration(seconds: 15), () {
        if (gen != _loadGeneration) return;
        if (state.isLoading) {
          state = state.copyWith(
            isLoading: false,
            errorMessage: 'Loading timed out. Please try again.',
          );
        }
      });
    }

    try {
      final rawPageData = await _repository.getPage(
        bookId: bookId,
        pageNum: effectivePageNum,
        useCache: useCache && !refreshStatuses,
        forceRefresh: false,
      );
      // The reader has moved on (another book, another page): this answer
      // belongs to a screen nobody is looking at any more.
      if (gen != _loadGeneration) {
        ApiLogger.logBackground(
          'loadPageStale',
          details: 'gen=$gen, current=$_loadGeneration, requestKey=$requestKey',
        );
        return false;
      }
      // Covers every branch below -- the cache hit, the refresh merge, and
      // the cache-miss path that hands off to _backgroundRefreshStatuses.
      final pageData = rawPageData == null
          ? null
          : _overlayPendingStatuses(rawPageData);

      if (updateReaderState) {
        if (refreshStatuses) {
          // Background refresh mode: merge with current data
          final currentData = state.pageData;
          if (currentData != null && pageData != null) {
            final mergedData = _mergePageStatuses(currentData, pageData);
            state = state.copyWith(
              isBackgroundRefreshing: false,
              pageData: mergedData,
            );
          } else if (pageData != null) {
            // No current data, just use the fresh data
            state = state.copyWith(
              isBackgroundRefreshing: false,
              isLoading: false,
              pageData: pageData,
            );
          }
        } else if (pageData != null) {
          // Cache hit: update state with cached data
          state = state.copyWith(isLoading: false, pageData: pageData);

          // Preload the next page FIRST: the reader is one tap away from
          // it, so the preload head start is the whole point.  It used to
          // queue behind the status refresh below, whose 3 retries with
          // backoff can hold this serial queue for seconds and nullify
          // the head start.
          _triggerNextPagePreload(pageData);

          // Only background-refresh statuses when this load can actually come
          // from cache (explicit page requests). For pageNum == null, the
          // initial load already fetched fresh network data.
          if (useCache && effectivePageNum != null) {
            if (resumeFromLocal) {
              // A local resume deliberately hands the server the choice of
              // page -- that is what lets it correct us when the book moved
              // on somewhere else.  It runs right away and still spins: the
              // answer can move the reader somewhere else.
              _enqueuePrefetch(
                () => _backgroundRefreshStatuses(bookId, null, requestKey, gen),
              );
            } else {
              // A page turn: reconcile the page already on screen -- but only
              // once the reader has settled on it, and without touching the
              // global spinner.  Doing it eagerly on every turn is what made
              // the app look like it was loading every single page.
              _scheduleStatusRefresh(
                bookId,
                effectivePageNum,
                requestKey,
                gen,
              );
            }
          }
          _enqueuePrefetch(() => preloadTooltipsForCurrentPage());

          // Signal that reader is ready for other operations to begin
          if (updateReaderState && !refreshStatuses) {
            ref.read(readerReadinessProvider.notifier).markReady();
          }
          return true;
        } else {
          // Cache miss: the network answer is the only one there is.  Stay
          // in whatever loading state this load set (a page turn keeps the
          // old page and sets none).
          return await _backgroundRefreshStatuses(
            bookId,
            pageNum,
            requestKey,
            gen,
          );
        }
      }
      return true; // updateReaderState == false: nothing was written
    } catch (e) {
      if (gen != _loadGeneration) return false;
      if (keepOldPage && updateReaderState) {
        // A turn: the text on screen stays, the caller offers a retry.  A
        // full-page error here would trade a readable page for an error
        // message because of one lost request.
        ApiLogger.logError('loadPageTurn', e);
        state = state.copyWith(isLoading: false, isBackgroundRefreshing: false);
      } else if (showFullPageError && updateReaderState && !refreshStatuses) {
        state = state.copyWith(
          isLoading: false,
          isBackgroundRefreshing: false,
          errorMessage: _formatError(e),
        );
      } else if (updateReaderState) {
        ApiLogger.logError('loadPageNavigation', e);
        state = state.copyWith(isLoading: false, isBackgroundRefreshing: false);
      }
      return false;
    } finally {
      // Always cancel the safety timeout
      safetyTimeout?.cancel();
    }
  }

  /// Fetches [pageNum] from the network (3 attempts) and publishes it.
  ///
  /// Returns whether a page reached state; `gen` is the load generation the
  /// caller belongs to, so an answer that arrives after the reader moved on
  /// is dropped instead of painted.
  Future<bool> _backgroundRefreshStatuses(
    int bookId,
    int? pageNum,
    String requestKey,
    int gen, {
    bool silent = false,
  }) async {
    // 静默模式：翻页后的后台校正不点亮顶栏的转圈（见
    // [_scheduleStatusRefresh]）。真正的加载（打开书、首屏取页、翻到没有
    // 缓存的页）仍然是非静默的，该转的地方照转。
    if (!silent) state = state.copyWith(isBackgroundRefreshing: true);

    const maxRetries = 3;
    int attempt = 0;
    PageData? freshPage;
    Object? lastError;

    while (attempt < maxRetries && freshPage == null) {
      try {
        freshPage = await _repository.getPage(
          bookId: bookId,
          pageNum: pageNum,
          mode: ContentMode.reading,
          useCache: false,
          forceRefresh: true,
        );
      } catch (e) {
        attempt++;
        lastError = e;
        ApiLogger.logBackground(
          'statusRefresh',
          details: 'attempt=$attempt failed',
        );
        if (attempt < maxRetries) {
          await Future.delayed(Duration(milliseconds: 500 * attempt));
        }
      }
    }

    ApiLogger.logBackground(
      'statusRefreshComplete',
      details: 'requestKey=$requestKey, freshPage=${freshPage != null}',
    );

    // Check if this response is still valid (user hasn't navigated to a
    // different page, or opened another book entirely).
    if (requestKey != _currentRequestKey || gen != _loadGeneration) {
      ApiLogger.logBackground(
        'statusRefreshIgnored',
        details:
            'pageChanged from $requestKey to $_currentRequestKey, '
            'gen=$gen current=$_loadGeneration',
      );
      return false;
    }

    if (freshPage == null) {
      final currentData = state.pageData;
      if (currentData != null) {
        state = state.copyWith(isBackgroundRefreshing: false, isLoading: false);
      } else {
        state = state.copyWith(
          isBackgroundRefreshing: false,
          isLoading: false,
          errorMessage: lastError != null
              ? 'Failed to load page: ${_formatError(lastError)}'
              : 'Failed to load page',
        );
      }
      return false;
    }

    final currentData = state.pageData;
    // Overlay once, up front: this response predates any unsynced edit, and
    // the two branches below assign it to state *verbatim* -- including the
    // manga/pdf fields that _mergePageStatuses does not touch at all.
    final overlaid = _overlayPendingStatuses(freshPage);
    if (currentData == null) {
      // No cached data, use fresh data directly and stop loading
      state = state.copyWith(
        isBackgroundRefreshing: false,
        isLoading: false,
        pageData: overlaid,
      );
      // This load came off the network, so the next page is certainly not
      // cached either -- start its preload now.
      _triggerNextPagePreload(overlaid);
    } else if (currentData.currentPage == freshPage.currentPage) {
      // Same page - merge statuses with existing data
      final mergedData = _mergePageStatuses(currentData, overlaid);
      state = state.copyWith(
        isBackgroundRefreshing: false,
        isLoading: false,
        pageData: mergedData,
      );
      ApiLogger.logBackground(
        'statusRefresh',
        details: 'failedAfter=$maxRetries attempts',
      );
    } else {
      // Different page - use fresh data directly.  This is the page-turn
      // that missed the cache (the old page is still on screen, the new one
      // just came off the network).  It must re-arm the preload chain too:
      // without this, one cache miss meant every following turn missed as
      // well -- nothing ever warmed the next page again.
      state = state.copyWith(
        isBackgroundRefreshing: false,
        isLoading: false,
        pageData: overlaid,
      );
      _triggerNextPagePreload(overlaid);
    }
    return true;
  }

  PageData _mergePageStatuses(PageData currentPage, PageData freshPage) {
    // This is the single line that would silently undo an offline edit: it
    // takes the server's statusClass for every word on the page, and the
    // server has not been told about the edit yet.  Anything still in the
    // outbox wins over the fresh value here.  `freshPage` is the server's
    // view, which is what the pending "All Known" set has to be read from.
    final pending = _pendingStatusesFor(freshPage);

    final updatedParagraphs = currentPage.paragraphs.asMap().entries.map((
      entry,
    ) {
      final paraIdx = entry.key;
      final currentPara = entry.value;

      if (paraIdx >= freshPage.paragraphs.length) {
        return currentPara;
      }

      final freshPara = freshPage.paragraphs[paraIdx];
      final updatedItems = currentPara.textItems.asMap().entries.map((
        itemEntry,
      ) {
        final itemIdx = itemEntry.key;
        final currentItem = itemEntry.value;

        if (itemIdx >= freshPara.textItems.length) {
          return currentItem;
        }

        final freshItem = freshPara.textItems[itemIdx];
        final pendingStatus = pending[currentItem.wordId];
        return currentItem.copyWith(
          statusClass: pendingStatus != null
              ? 'status$pendingStatus'
              : freshItem.statusClass,
        );
      }).toList();

      return currentPara.copyWith(textItems: updatedItems);
    }).toList();

    return currentPage.copyWith(paragraphs: updatedParagraphs);
  }

  Future<void> preloadNextPage() async {
    final currentPageData = state.pageData;
    if (currentPageData == null) {
      ApiLogger.logRequest('preloadNextPage', details: 'SKIP - no page data');
      return;
    }

    final nextPageNum = currentPageData.currentPage + 1;
    if (nextPageNum > currentPageData.pageCount) {
      ApiLogger.logRequest(
        'preloadNextPage',
        details: 'SKIP - already at last page (${currentPageData.pageCount})',
      );
      return;
    }

    ApiLogger.logRequest(
      'preloadNextPage',
      details: 'START - bookId=${currentPageData.bookId}, page=$nextPageNum',
    );

    // Get cached metadata from current page to reuse (avoids extra API call)
    final cacheService = ref.read(pageCacheServiceProvider);
    final cachedMetadata = await cacheService.getMetadataFromCache(
      currentPageData.bookId,
      currentPageData.currentPage,
    );

    // Use the dedicated preload method which checks cache first and fetches if needed
    await _repository.preloadPage(
      currentPageData.bookId,
      nextPageNum,
      cachedMetadataHtml: cachedMetadata,
    );

    ApiLogger.logRequest(
      'preloadNextPage',
      details: 'DONE - bookId=${currentPageData.bookId}, page=$nextPageNum',
    );
  }

  /// Warms `currentPage - 1`, the mirror of [preloadNextPage].
  ///
  /// Only the direction the reader is most likely to move in is worth a
  /// request, which is why this is one page and not a window: the ±10-page
  /// walk in [_runFullBookPreload] covers both directions but runs on
  /// unmetered networks only.  On mobile data a back turn had no warm-up at
  /// all -- including pages read a minute earlier, which is what "going back
  /// reloads and stutters" was.
  ///
  /// [ContentService.preloadPage] answers from the cache without a request
  /// when the page is already there, so the common case (going back to a page
  /// just left) costs one Hive read.
  Future<void> preloadPreviousPage() async {
    final current = state.pageData;
    if (current == null) return;
    final prevPageNum = current.currentPage - 1;
    if (prevPageNum < 1) {
      ApiLogger.logRequest(
        'preloadPreviousPage',
        details: 'SKIP - already at first page',
      );
      return;
    }

    final cacheService = ref.read(pageCacheServiceProvider);
    final cachedMetadata = await cacheService.getMetadataFromCache(
      current.bookId,
      current.currentPage,
    );
    await _repository.preloadPage(
      current.bookId,
      prevPageNum,
      cachedMetadataHtml: cachedMetadata,
    );
  }

  /// Kicks off the preload chain for the pages either side of the one in
  /// view: the page HTML via [preloadNextPage] / [preloadPreviousPage], the
  /// neighbouring chapters of a chapter book, and -- for manga -- the next
  /// page's image into the disk cache.
  void _triggerNextPagePreload(PageData pageData) {
    _startFullBookPreload(pageData);

    // 正文预取排进**自己的**队列，而且下一页排第一：它是用户下一次点击
    // 唯一要用的东西，晚一拍就等于没预取。
    if (pageData.currentPage < pageData.pageCount) {
      _enqueuePagePrefetch(() async {
        await preloadNextPage();
        // Fire and forget: a page image is multi-MB, and holding the serial
        // prefetch queue (status refresh, tooltips) behind its download
        // would trade one latency for another.
        unawaited(_preloadNearbyMangaImages(pageData));
      });
    }

    // 上一页也要热。整本 ±10 页的预载只在 WiFi 下跑（见
    // [_runFullBookPreload]），而单页预取原先只看 +1 —— 于是在移动数据下
    // 往回翻永远是冷请求，连一分钟前刚读过的页也要从网络重取一遍。
    _enqueuePagePrefetch(() => preloadPreviousPage());

    // EPUB chapters are separate books, so the page cache and the next-page
    // preload never see the chapter boundary.  Warm both neighbours here,
    // while the reader is still on this one.
    _enqueuePagePrefetch(() => _prefetchNextChapter(pageData));
    _enqueuePagePrefetch(() => _prefetchPrevChapter(pageData));

    _enqueuePrefetch(() => preloadTooltipsForNextPage());
  }

  /// Warms the first page of [PageData.seriesNextBookId] (pack + Hive page
  /// cache) so the next chapter opens from disk instead of a network load.
  ///
  /// Best effort: an offline or failed warm-up only means the chapter opens
  /// the way it did before.  Duplicate work is filtered by
  /// [EpubOfflinePrefetch]'s own per-book/page guard.
  Future<void> _prefetchNextChapter(PageData pageData) async {
    if (!pageData.isEpub) return;
    final nextBookId = pageData.seriesNextBookId;
    if (nextBookId == null) return;
    if (!ServerStatusManager.isReachable) return;
    try {
      await ref.read(epubOfflinePrefetchProvider).prefetchNearby(
            bookId: nextBookId,
            page: 1,
            pageCount: 1,
            // The next chapter's real pageCount is unknown here; this call
            // must not mark its pack as complete.
            updatePageCount: false,
          );
    } catch (e) {
      ApiLogger.logError(
        'prefetchNextChapter',
        e,
        details: 'bookId=$nextBookId',
      );
    }
  }

  /// Warms the first page of [PageData.seriesPrevBookId] the same way
  /// [_prefetchNextChapter] warms the next one.
  ///
  /// Going back a chapter used to be the only direction with no warm-up at
  /// all: the pack grows forward as you read, but the *document* still has
  /// to be navigated again, and on a cold pack that is a network load.  A
  /// chapter read ten seconds ago should re-open from disk.
  Future<void> _prefetchPrevChapter(PageData pageData) async {
    if (!pageData.isEpub) return;
    final prevBookId = pageData.seriesPrevBookId;
    if (prevBookId == null) return;
    if (!ServerStatusManager.isReachable) return;
    try {
      await ref.read(epubOfflinePrefetchProvider).prefetchNearby(
            bookId: prevBookId,
            page: 1,
            pageCount: 1,
            // The previous chapter's real pageCount is unknown here; this
            // call must not mark its pack as complete.
            updatePageCount: false,
          );
    } catch (e) {
      ApiLogger.logError(
        'prefetchPrevChapter',
        e,
        details: 'bookId=$prevBookId',
      );
    }
  }

  int? _fullPreloadBookId;
  bool _fullPreloadRunning = false;

  /// 整本预载的页数窗口：当前页前后各这么多页。
  ///
  /// 原来是 1..pageCount 全本走一遍。一整本就可能是几百次请求，读一本
  /// 30 页的书要把它后面所有章节也拉下来，而用户真正会翻到的只有附近
  /// 那几页；跨几十页的跳转另有页码直达的加载路径。±10 页大约 20 次
  /// 请求，既覆盖常规跳转，也不会在后台把整本书刷一遍。
  static const int _fullPreloadRadius = 10;

  /// Whole-book background preload.
  ///
  /// The reader already preloads page N+1 after each turn, but any jump of
  /// two or more pages (or flipping back) still hits the network and shows
  /// the loading spinner. This walks the pages around the one in view,
  /// sequentially and gently (short pause between fetches), so jumps of a
  /// few pages are cache hits. Runs behind the user's own requests because
  /// each page fetch is a single awaited call in its own micro-task chain —
  /// never holds the serial prefetch queue. Aborted on book switch and on
  /// leaving the unmetered network; the first failed fetch (offline) aborts
  /// the walk and the next page view re-arms it. Manga page *images* are NOT
  /// included — they are multi-MB each and stay on the next-page-only
  /// prefetch.
  void _startFullBookPreload(PageData pageData) {
    if (_fullPreloadRunning && _fullPreloadBookId == pageData.bookId) return;
    _fullPreloadBookId = pageData.bookId;
    _fullPreloadRunning = true;
    unawaited(
      _runFullBookPreload(
        pageData.bookId,
        pageData.currentPage,
        pageData.pageCount,
      ),
    );
  }

  Future<void> _runFullBookPreload(
    int bookId,
    int startPage,
    int pageCount,
  ) async {
    try {
      // 只在不计量网络上预载：整本预载是几十次请求，移动数据下不该由
      // 后台悄悄跑掉用户的流量。逐页预取（下一项）不受影响，它只多取
      // 一页、且是用户正在翻的方向。
      if (!await _isUnmeteredNetwork()) return;
      final cacheService = ref.read(pageCacheServiceProvider);
      // Metadata is per-book static except #page_num, which preloadPage
      // patches per page — same reuse preloadNextPage already does.
      final metadata = await cacheService.getMetadataFromCache(
        bookId,
        startPage,
      );
      for (final pageNum in _preloadOrder(startPage, pageCount)) {
        if (_fullPreloadBookId != bookId) return; // switched books
        // 中途断开 WiFi 就地停：剩下的页等用户回到 WiFi 再补。
        if (!await _isUnmeteredNetwork()) return;
        final cached = await cacheService.getFromCache(bookId, pageNum);
        if (cached != null) continue;
        await _repository.preloadPage(
          bookId,
          pageNum,
          cachedMetadataHtml: metadata,
        );
        // Fetch failed (offline / server down) — stop hammering, re-arm on
        // the next page view.
        if (await cacheService.getFromCache(bookId, pageNum) == null) return;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    } finally {
      if (_fullPreloadBookId == bookId) {
        _fullPreloadRunning = false;
      }
    }
  }

  /// 从当前页向两侧扩散的预载顺序：下一页、上一页、下二页、上二页……
  /// 用户最可能先翻到的那几页因此最先落盘。
  List<int> _preloadOrder(int startPage, int pageCount) {
    final pages = <int>[if (startPage >= 1 && startPage <= pageCount) startPage];
    for (var delta = 1; delta <= _fullPreloadRadius; delta++) {
      final next = startPage + delta;
      final previous = startPage - delta;
      if (next <= pageCount) pages.add(next);
      if (previous >= 1) pages.add(previous);
    }
    return pages;
  }

  /// 当前是否在 WiFi/以太网这类不计量网络上。
  ///
  /// 项目没有 connectivity 依赖，也就没有现成的"网络类型"API；这里用
  /// 接口名判断（Android 上 WiFi 是 wlan0，以太网是 eth0）。判断不出来
  /// （抛异常）时返回 true：宁可多预载几页，也不能让 WiFi 下的读者因为
  /// 一次误判拿不到缓存。
  Future<bool> _isUnmeteredNetwork() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.IPv4,
      );
      for (final interface in interfaces) {
        final name = interface.name.toLowerCase();
        if (name.startsWith('wlan') ||
            name.startsWith('eth') ||
            name.startsWith('ap')) {
          return true;
        }
      }
      return false;
    } catch (_) {
      return true;
    }
  }

  /// 漫画图片预取半径（当前页 ±N）。
  ///
  /// 原来是「下一页」一张：往回翻或快速连翻时都得等网络。窗口重叠加
  /// 自管磁盘缓存后，翻一页只会真正新增一页的 HTML 与图片。
  static const int _mangaPrefetchRadius = 3;

  /// 把当前页 ±3 的漫画页图和 HTML 预热进各自缓存。
  ///
  /// 只对漫画页生效；显式下载（pin）的书里这些图不会被全局配额淘汰。
  Future<void> _preloadNearbyMangaImages(PageData currentPageData) async {
    try {
      if (currentPageData.mangaPage == null) return;
      final bookId = currentPageData.bookId;
      final pageCache = ref.read(pageCacheServiceProvider);
      final parser = ref.read(contentServiceProvider).parser;
      final prefetcher = ref.read(mangaImagePrefetchProvider);

      final first = currentPageData.currentPage - _mangaPrefetchRadius;
      final last = currentPageData.currentPage + _mangaPrefetchRadius;
      String? metadata = await pageCache.getMetadataFromCache(
        bookId,
        currentPageData.currentPage,
      );

      for (var page = first; page <= last; page++) {
        if (page < 1 || page > currentPageData.pageCount) continue;

        var cached = await pageCache.getFromCache(bookId, page);
        if (cached == null) {
          // 窗口内的页还没有 HTML：先取一份，再按其中的 imagePath 预热图片。
          await ref
              .read(contentServiceProvider)
              .preloadPage(bookId, page, cachedMetadataHtml: metadata);
          cached = await pageCache.getFromCache(bookId, page);
          if (cached == null) continue;
        }
        metadata ??= cached.metadataHtml;

        final manga = parser
            .parsePage(
              cached.pageTextHtml,
              cached.metadataHtml,
              bookId: bookId,
            )
            .mangaPage;
        if (manga == null || manga.imagePath.isEmpty) continue;
        await prefetcher.prefetch(bookId: bookId, imagePath: manga.imagePath);
      }
    } catch (e) {
      ApiLogger.logError('preloadNearbyMangaImages', e);
    }
  }

  /// Preload tooltips for terms on the current page
  Future<void> preloadTooltipsForCurrentPage() async {
    final currentPageData = state.pageData;
    if (currentPageData == null) return;

    state = state.copyWith(isPreloadingTooltips: true);
    try {
      // Extract unique term IDs from the current page
      final termIds = <int>{};
      for (final paragraph in currentPageData.paragraphs) {
        for (final item in paragraph.textItems) {
          if (item.wordId != null && item.wordId! > 0) {
            termIds.add(item.wordId!);
          }
        }
      }

      await _preloadTooltipsForTerms(termIds, 'current');
    } finally {
      state = state.copyWith(isPreloadingTooltips: false);
    }
  }

  /// Helper method to preload tooltips for a set of term IDs
  /// Fetches in parallel (see [_maxConcurrentTooltipFetches])
  /// Uses concurrent queue pattern - maintains N concurrent requests,
  /// starting a new one as soon as any completes
  Future<void> _preloadTooltipsForTerms(
    Set<int> termIds,
    String pageLabel,
  ) async {
    if (termIds.isEmpty) return;

    final tooltipCacheService = ref.read(tooltipCacheServiceProvider);
    const maxConcurrent = _maxConcurrentTooltipFetches;
    int cachedCount = 0;
    final fetchedHtmlByTermId = <int, String>{};

    // Phase 1: Check cache for ALL terms in parallel to identify misses
    final cacheChecks = termIds.map((termId) async {
      final cached = await tooltipCacheService.getFromCache(termId);
      return {'termId': termId, 'cached': cached != null};
    });
    final cacheResults = await Future.wait(cacheChecks);

    // Phase 2: Filter to uncached term IDs only
    final uncachedTermIds = cacheResults
        .where((r) => r['cached'] == false)
        .map((r) => r['termId'] as int)
        .toSet();

    cachedCount = cacheResults.where((r) => r['cached'] == true).length;

    if (uncachedTermIds.isEmpty) {
      if (cachedCount > 0) {
        ApiLogger.logCache(
          'preloadTooltipsComplete',
          details: '$pageLabel: fetched=0, cached=$cachedCount (all cached)',
        );
      }
      return;
    }

    // Phase 3: Concurrent queue pattern - maintain N concurrent requests
    // When any request completes, immediately start the next one
    final queue = List<int>.from(uncachedTermIds);
    int activeCount = 0;
    final completer = Completer<void>();

    Future<void> fetchNext() async {
      if (queue.isEmpty) {
        if (activeCount == 0 && !completer.isCompleted) {
          completer.complete();
        }
        return;
      }

      activeCount++;
      final termId = queue.removeAt(0);

      try {
        final result = await _repository.getTermTooltipWithHtml(termId);
        if (result != null) {
          final (_, html) = result;
          fetchedHtmlByTermId[termId] = html.isEmpty ? ' ' : html;
        }
      } catch (e) {
        ApiLogger.logError('preloadTooltip', e, details: 'termId=$termId');
      } finally {
        activeCount--;
        fetchNext(); // Immediately trigger next request
      }
    }

    // Start initial batch (up to maxConcurrent concurrent)
    for (int i = 0; i < maxConcurrent && queue.isNotEmpty; i++) {
      fetchNext();
    }

    // Wait for all to complete
    if (queue.isNotEmpty || activeCount > 0) {
      await completer.future;
    }

    if (fetchedHtmlByTermId.isNotEmpty) {
      await tooltipCacheService.bulkSaveToCache(fetchedHtmlByTermId);
    }

    final fetchedCount = fetchedHtmlByTermId.length;

    if (fetchedCount > 0 || cachedCount > 0) {
      ApiLogger.logCache(
        'preloadTooltipsComplete',
        details:
            '$pageLabel: fetched=$fetchedCount, cached=$cachedCount, maxConcurrent=$maxConcurrent',
      );
    }
  }

  /// Preload tooltips for terms on the next page
  Future<void> preloadTooltipsForNextPage() async {
    final currentPageData = state.pageData;
    if (currentPageData == null) return;

    final nextPageNum = currentPageData.currentPage + 1;
    if (nextPageNum > currentPageData.pageCount) return;

    state = state.copyWith(isPreloadingTooltips: true);
    try {
      // Get the next page data to identify terms that need tooltips
      final nextPageData = await _repository.getPage(
        bookId: currentPageData.bookId,
        pageNum: nextPageNum,
        useCache: true,
        forceRefresh: false,
      );

      if (nextPageData == null) return;

      // Extract unique term IDs from the next page
      final termIds = <int>{};
      for (final paragraph in nextPageData.paragraphs) {
        for (final item in paragraph.textItems) {
          if (item.wordId != null && item.wordId! > 0) {
            termIds.add(item.wordId!);
          }
        }
      }

      await _preloadTooltipsForTerms(termIds, 'next');
    } catch (e) {
      print('Error preloading tooltips for next page: $e');
    } finally {
      state = state.copyWith(isPreloadingTooltips: false);
    }
  }

  Future<void> refreshCurrentPageStatuses() async {
    final currentPageData = state.pageData;
    if (currentPageData == null) return;

    state = state.copyWith(isBackgroundRefreshing: true);

    try {
      final freshPage = await _repository.getPage(
        bookId: currentPageData.bookId,
        pageNum: currentPageData.currentPage,
        mode: ContentMode.refresh,
        useCache: false,
        forceRefresh: true,
      );

      if (freshPage == null) {
        state = state.copyWith(isBackgroundRefreshing: false);
        return;
      }

      final mergedData = _mergePageStatuses(currentPageData, freshPage);
      state = state.copyWith(
        isBackgroundRefreshing: false,
        pageData: mergedData,
      );
    } catch (e) {
      ApiLogger.logError('backgroundRefresh', e);
      state = state.copyWith(isBackgroundRefreshing: false);
    }
  }

  /// Hand authority back to the server for everything that just synced.
  ///
  /// Until now the local view was optimistic: it showed the edit while the
  /// server still had the old value, and [_overlayPendingStatuses] was the
  /// only thing keeping the two from fighting.  The moment the server
  /// confirms the edit, that overlay disappears -- so any cache still holding
  /// the *pre-sync* copy is now actively wrong, and would resurrect the old
  /// status on the next read.  Those copies are dropped here.
  Future<void> handleOutboxSynced(List<PendingIntent> sent) async {
    if (sent.isEmpty) return;

    final termIds = <int>{};
    final pageCache = ref.read(pageCacheServiceProvider);
    final epubStore = ref.read(epubOfflineStoreProvider);
    final current = state.pageData;
    var touchedCurrentPage = false;
    var createdTermOnThisPage = false;

    // The epub offline pack pages embed the same pre-sync statuses the
    // page cache does; drop them alongside so the next prefetch re-fetches.
    Future<void> dropEpubPage(int bookId, int page) async {
      try {
        await epubStore.removePages(bookId, [page]);
      } catch (e) {
        ApiLogger.logError('outboxSyncedEpubPack', e);
      }
    }

    for (final intent in sent) {
      switch (intent) {
        case TermEditIntent i:
          termIds.add(i.termId);
        case TermCreateIntent i:
          // The server owns this term now, so the page's markup changed under
          // us: the words it covers are one span now, not several.
          // [_mergePageStatuses] only repaints statuses onto spans that
          // already exist, so it can never express that -- the page has to be
          // replaced.  Only worth chasing when the reader is still looking at
          // those words.
          if (current != null && pageShowsText(current, i.text)) {
            createdTermOnThisPage = true;
          }
        case PageDoneIntent i:
          await pageCache.removeFromCache(i.bookId, i.pageNum);
          await dropEpubPage(i.bookId, i.pageNum);
          if (current != null &&
              current.bookId == i.bookId &&
              current.currentPage == i.pageNum) {
            touchedCurrentPage = true;
          }
      }
    }

    if (termIds.isNotEmpty) {
      // A term edit is part of the cached page JSON, so the page that shows
      // it is stale too.  We do not track which page a term lives on; the
      // user edits what they are looking at, so the current page is the one
      // that matters.  A miss here costs one refresh, never a wrong colour.
      if (current != null) {
        await pageCache.removeFromCache(current.bookId, current.currentPage);
        await dropEpubPage(current.bookId, current.currentPage);
        touchedCurrentPage = true;
      }

      for (final termId in termIds) {
        _forgetTooltip(termId);
        try {
          await ref.read(tooltipCacheServiceProvider).removeFromCache(termId);
        } catch (e) {
          ApiLogger.logError('outboxSyncedTooltip', e);
        }
      }

      // The sentence view keeps its own copy of the same statuses.
      await ref.read(sentenceReaderProvider.notifier).clearCacheForTermChange();
    }

    if (createdTermOnThisPage && current != null) {
      // The cached copy predates the term, so drop it first -- otherwise the
      // next page turn resurrects the old two-word markup.
      await pageCache.removeFromCache(current.bookId, current.currentPage);
      await dropEpubPage(current.bookId, current.currentPage);
      await refreshCurrentPageAfterTermCreate();
    } else if (touchedCurrentPage) {
      await refreshCurrentPageStatuses();
    }
  }

  /// Replace the page on screen with the server's copy, in place.
  ///
  /// For a term that was just *created*: the page's HTML has changed shape,
  /// which [_mergePageStatuses] cannot express.  Nothing here goes through
  /// `isLoading`, so the page never blanks and the scroll position survives
  /// (the widget key does not change) -- the new term simply appears where the
  /// reader left off, instead of the whole page reloading under a spinner.
  Future<void> refreshCurrentPageAfterTermCreate() async {
    final before = state.pageData;
    if (before == null) return;

    state = state.copyWith(isBackgroundRefreshing: true);
    try {
      final freshPage = await _repository.getPage(
        bookId: before.bookId,
        pageNum: before.currentPage,
        mode: ContentMode.refresh,
        useCache: false,
        forceRefresh: true,
      );

      // The reader may have turned the page while we waited; a result that
      // arrives late belongs to a page that is no longer on screen.
      final now = state.pageData;
      if (freshPage == null ||
          now == null ||
          now.bookId != before.bookId ||
          now.currentPage != before.currentPage) {
        state = state.copyWith(isBackgroundRefreshing: false);
        return;
      }

      state = state.copyWith(
        isBackgroundRefreshing: false,
        pageData: _overlayPendingStatuses(freshPage),
      );
    } catch (e) {
      ApiLogger.logError('refreshCurrentPageAfterTermCreate', e);
      state = state.copyWith(isBackgroundRefreshing: false);
    }
  }

  void setPageDirectly(PageData pageData) {
    state = state.copyWith(isLoading: false, pageData: pageData);
  }

  void clearError() {
    state = state.copyWith(errorMessage: null);
  }

  Future<void> fetchLanguageSentenceSettings(int langId) async {
    try {
      final settings = await _repository.getLanguageSentenceSettings(langId);
      state = state.copyWith(languageSentenceSettings: settings);
    } catch (e) {
      state = state.copyWith(languageSentenceSettings: null);
    }
  }

  Future<TermTooltip?> fetchTermTooltip(int termId) async {
    // Memory first: the only path with no I/O at all, and the one that makes a
    // tap on an already-seen word instant.
    final memo = _tooltipMemory[termId];
    if (memo != null) return memo;

    // On-disk cache next: prefetched per page, so a first tap on a word the
    // page preload has already seen costs no network round trip.
    try {
      final tooltipCacheService = ref.read(tooltipCacheServiceProvider);

      final cachedEntry = await tooltipCacheService.getFromCache(termId);
      if (cachedEntry != null) {
        // Parse the cached HTML to create a TermTooltip object using the same parser as the server
        final contentService = ref.read(contentServiceProvider);
        final tooltip = contentService.parser.parseTermTooltip(
          cachedEntry.tooltipHtml,
        );
        _rememberTooltip(termId, tooltip);
        return tooltip;
      }
    } catch (e) {
      ApiLogger.logError('getTooltipFromCache', e, details: 'termId=$termId');
    }

    // Offline: the popup GET would only sit in the request queue until its
    // deadline expires and fail anyway. Fail fast instead -- the tap handler
    // falls back to a locally-built card (see [buildLocalTooltipFallback]),
    // and the network is not coming back in the middle of a tap.
    if (!ServerStatusManager.isReachable) {
      return null;
    }

    try {
      // Fetch from network using single API call
      final resultWithHtml = await _repository.getTermTooltipWithHtml(termId);

      if (resultWithHtml != null) {
        final (tooltip, rawHtml) = resultWithHtml;

        // Save to cache (including empty HTML as " " marker)
        try {
          final tooltipCacheService = ref.read(tooltipCacheServiceProvider);
          final htmlToCache = rawHtml.isEmpty ? ' ' : rawHtml;
          await tooltipCacheService.saveToCache(termId, htmlToCache);
        } catch (e) {
          ApiLogger.logError(
            'saveTooltipToCache',
            e,
            details: 'termId=$termId',
          );
        }

        _rememberTooltip(termId, tooltip);
        return tooltip;
      }

      return null;
    } catch (e) {
      return null;
    }
  }

  /// Local fallback card for a tap whose fetch came back empty -- offline
  /// (the popup GET fails fast above), or the request simply failed. Built
  /// from what the page already has (term text, status class) plus whatever
  /// the term cache still remembers (translation, reading), so a tap always
  /// answers with a card and a pronunciation instead of dead silence.
  Future<TermTooltip?> buildLocalTooltipFallback(TextItem item) async {
    final termId = item.wordId;
    final text = item.displayText;
    if (termId == null || text.trim().isEmpty) return null;

    String? translation;
    String? romanization;
    try {
      final cached = await ref.read(termCacheServiceProvider).getTerm(termId);
      translation = cached?.translation;
      romanization = cached?.romanization;
    } catch (e) {
      ApiLogger.logError(
        'buildLocalTooltipFallback',
        e,
        details: 'termId=$termId',
      );
    }

    final hasTranslation = translation?.trim().isNotEmpty ?? false;
    final hasReading = romanization?.trim().isNotEmpty ?? false;
    final statusMatch = RegExp(r'(\d+)').firstMatch(item.statusClass);
    return TermTooltip(
      term: text,
      romanization: hasReading ? romanization!.trim() : null,
      translation: hasTranslation ? translation!.trim() : null,
      termId: termId,
      status: statusMatch?.group(1) ?? '0',
    );
  }

  Future<TermForm?> fetchTermForm(int langId, String text) async {
    // 已知不可达：不发请求，直接让上层开本地表单。
    //
    // 这条请求即使带 `noQueue` 也会先走一次拦截器 + 一次健康探测，而长按
    // 建卡在飞行模式下**实测要 18 秒**才回落 —— 全耗在这条注定失败的
    // 往返上。可达性标志由队列轮询/其它请求维护，这里只读。
    if (!ServerStatusManager.isReachable) return null;
    state = state.copyWith(isTermFormLoading: true);
    try {
      return await _repository.getTermForm(langId, text);
    } catch (e) {
      return null;
    } finally {
      state = state.copyWith(isTermFormLoading: false);
    }
  }

  /// 断网 / 请求失败时用来兜底的词条表单。
  ///
  /// 词卡的内容一直是服务器给的（`getTermForm` 要一次往返），断网时那边
  /// 直接抛异常、上层拿到 null 就什么也不弹 —— 长按和多选在飞行模式下
  /// 都像是"没反应"。这里用页面本身 + 词条缓存拼一张表单出来，至少让
  /// 卡片照常弹出：词、状态、缓存里的释义/读音都在，词典区本来就走本机
  /// 词典池，断网照样能查。
  ///
  /// [termId] 为空 = 新词（多选拼出来的那种）。
  Future<TermForm> buildLocalTermFormFallback({
    required int languageId,
    required String text,
    int? termId,
    String? statusClass,
  }) async {
    String? translation;
    String? romanization;
    if (termId != null) {
      try {
        final cached = await ref.read(termCacheServiceProvider).getTerm(termId);
        translation = cached?.translation;
        romanization = cached?.romanization;
      } catch (e) {
        ApiLogger.logError(
          'buildLocalTermFormFallback',
          e,
          details: 'termId=$termId',
        );
      }
    }

    return buildOfflineTermForm(
      languageId: languageId,
      text: text,
      termId: termId,
      statusClass: statusClass,
      translation: translation,
      romanization: romanization,
    );
  }

  Future<TermForm?> fetchTermFormById(int termId) async {
    // 长按建卡的第一条请求：离线时必须立刻交回 null，让调用方开本地表单。
    // 否则用户要等完整条注定失败的往返（实测 18 秒）。
    if (!ServerStatusManager.isReachable) return null;
    state = state.copyWith(isTermFormLoading: true);
    try {
      return await _repository.getTermFormByIdWithParentDetails(termId);
    } catch (e) {
      return null;
    } finally {
      state = state.copyWith(isTermFormLoading: false);
    }
  }

  Future<TermForm?> fetchTermFormWithDetails(int langId, String text) async {
    if (!ServerStatusManager.isReachable) return null;
    state = state.copyWith(isTermFormLoading: true);
    try {
      return await _repository.getTermFormWithParentDetails(langId, text);
    } catch (e) {
      return null;
    } finally {
      state = state.copyWith(isTermFormLoading: false);
    }
  }

  Future<bool> saveTermForm(
    int langId,
    String text,
    Map<String, dynamic> data,
  ) async {
    try {
      await _repository.saveTermForm(langId, text, data);

      return true;
    } catch (e) {
      return false;
    }
  }

  Future<bool> editTerm(int termId, Map<String, dynamic> data) async {
    try {
      await _repository.editTerm(termId, data);
      _forgetTooltip(termId);

      try {
        final tooltipCacheService = ref.read(tooltipCacheServiceProvider);
        await tooltipCacheService.removeFromCache(termId);
      } catch (e) {
        ApiLogger.logError(
          'invalidateTooltipCache',
          e,
          details: 'termId=$termId',
        );
      }

      return true;
    } catch (e) {
      return false;
    }
  }

  /// Queue a term edit -- or a brand-new term -- and reflect it locally now.
  ///
  /// The `true` here means *accepted*, not *the server has it*.  The outbox
  /// owns the retry, so a form the user finished filling in must never be
  /// answered with a failure dialog just because the train is in a tunnel.
  /// Every caller already treats `false` as "show an error", and that is
  /// exactly the outcome this change removes.
  Future<bool> saveTerm(TermForm termForm) async {
    final termId = termForm.termId;
    final outbox = ref.read(outboxServiceProvider);

    if (termId == null) {
      // A new term has no id until the server assigns one, so it cannot be
      // coalesced with anything and it cannot be shown on the page yet --
      // the page's HTML does not contain it.  It appears once it syncs.
      await outbox.enqueueTermCreate(
        termForm.languageId,
        termForm.term,
        termForm.toFormData(),
      );
      return true;
    }

    // The snapshot carries the fields the user did not touch.  `/read/edit_term`
    // submits a whole term, so without it the flush would have to re-fetch the
    // form first -- and would post whatever the server has now, not what the
    // user was looking at.  `status` rides along separately because a later
    // double-tap coalesces onto this same intent and moves only the status.
    await outbox.enqueueTermStatus(
      termId,
      termForm.status,
      langId: termForm.languageId,
      formData: termForm.toFormData(),
    );

    try {
      _forgetTooltip(termId);
      await updateTermStatus(termId, termForm.status);

      // The stats bar counts status-99 terms; nudge it so the number follows
      // the edit instead of waiting for the sync.
      if (termForm.status == '99') {
        final currentPageData = state.pageData;
        if (currentPageData != null) {
          int? langId;
          for (final paragraph in currentPageData.paragraphs) {
            for (final item in paragraph.textItems) {
              if (item.wordId == termId && item.langId != null) {
                langId = item.langId;
                break;
              }
            }
            if (langId != null) break;
          }

          if (langId != null) {
            if (ref.read(settingsProvider).showStatsBar) {
              ref.read(termsProvider.notifier).loadStatus99Only(langId);
            }
          }
        }
      }

      // Invalidate tooltip cache for this term and its parents
      try {
        final tooltipCacheService = ref.read(tooltipCacheServiceProvider);
        await tooltipCacheService.removeFromCache(termId);

        // Also invalidate cache for parent terms
        for (final parent in termForm.parents) {
          if (parent.id != null) {
            await tooltipCacheService.removeFromCache(parent.id!);
            _forgetTooltip(parent.id!);
          }
        }
      } catch (e) {
        ApiLogger.logError('invalidateTooltipCache', e);
      }
    } catch (e) {
      // The edit is already queued; a local repaint failure must not turn
      // into "Failed to save term" in front of the user.
      ApiLogger.logError('saveTermLocal', e);
    }

    return true;
  }

  Future<void> updateTermStatus(int termId, String status) async {
    // The card's content depends on the term's status, so expire it even when the
    // term is not on the current page -- the memory cache is shared with the
    // sentence view and with pages fetched later.
    _forgetTooltip(termId);

    final currentPageData = state.pageData;
    if (currentPageData == null) {
      return;
    }

    // A term can live in three places depending on the page type: the
    // text page's paragraphs, the manga overlay's blocks, or the PDF
    // overlay's word boxes.  Patch whichever holds it -- updating only
    // paragraphs on a manga/PDF page left `found` false and the state
    // untouched, so a double-tap status cycle never repainted.
    var found = false;
    var updatedPage = currentPageData;

    final paragraphs = _patchPageParagraphs(currentPageData, termId, status);
    if (!identical(paragraphs, currentPageData.paragraphs)) {
      found = true;
      updatedPage = updatedPage.copyWith(paragraphs: paragraphs);
    }

    final mangaPage = currentPageData.mangaPage;
    if (mangaPage != null) {
      List<MangaBlock>? changedBlocks;
      for (var i = 0; i < mangaPage.blocks.length; i++) {
        final block = mangaPage.blocks[i];
        List<List<TextItem>>? changedLines;
        for (var j = 0; j < block.lineItems.length; j++) {
          final line = _patchItems(block.lineItems[j], termId, status);
          if (identical(line, block.lineItems[j])) {
            changedLines?.add(line);
            continue;
          }
          changedLines ??= block.lineItems.sublist(0, j);
          changedLines.add(line);
        }
        if (changedLines == null) continue;
        found = true;
        changedBlocks ??= mangaPage.blocks.sublist(0, i);
        changedBlocks.add(block.copyWith(lineItems: changedLines));
      }
      if (changedBlocks != null) {
        updatedPage = updatedPage.copyWith(
          paragraphs: paragraphs,
          mangaPage: mangaPage.copyWith(blocks: changedBlocks),
        );
      }
    }

    final pdfPage = currentPageData.pdfPage;
    if (pdfPage != null) {
      List<PdfWord>? changedWords;
      for (var i = 0; i < pdfPage.words.length; i++) {
        final items = _patchItems(pdfPage.words[i].items, termId, status);
        if (identical(items, pdfPage.words[i].items)) {
          changedWords?.add(pdfPage.words[i]);
          continue;
        }
        changedWords ??= pdfPage.words.sublist(0, i);
        changedWords.add(pdfPage.words[i].copyWith(items: items));
      }
      if (changedWords != null) {
        updatedPage = updatedPage.copyWith(
          paragraphs: paragraphs,
          pdfPage: pdfPage.copyWith(words: changedWords),
        );
      }
    }

    if (found) {
      state = state.copyWith(pageData: updatedPage);

      ref
          .read(sentenceReaderProvider.notifier)
          .updateTermStatusInSentences(termId, status);

      // Invalidate tooltip cache for this term
      try {
        final tooltipCacheService = ref.read(tooltipCacheServiceProvider);
        await tooltipCacheService.removeFromCache(termId);
      } catch (e) {
        ApiLogger.logError('invalidateTooltipCache', e);
      }
    }
  }

  /// [page.paragraphs] with every [termId] item re-stamped to [status];
  /// the same instance when nothing changed.
  List<Paragraph> _patchPageParagraphs(
    PageData page,
    int termId,
    String status,
  ) {
    List<Paragraph>? result;
    for (var i = 0; i < page.paragraphs.length; i++) {
      final paragraph = page.paragraphs[i];
      final items = _patchItems(paragraph.textItems, termId, status);
      if (identical(items, paragraph.textItems)) {
        result?.add(paragraph);
        continue;
      }
      result ??= page.paragraphs.sublist(0, i);
      result.add(paragraph.copyWith(textItems: items));
    }
    return result ?? page.paragraphs;
  }

  /// [items] with every [termId] item re-stamped to [status]; the same
  /// instance when nothing changed.
  List<TextItem> _patchItems(List<TextItem> items, int termId, String status) {
    List<TextItem>? result;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      if (item.wordId == termId) {
        result ??= items.sublist(0, i);
        result.add(item.copyWith(statusClass: 'status$status'));
      } else {
        result?.add(item);
      }
    }
    return result ?? items;
  }

  /// Gets the current page number from the server for a book
  /// This is used to check if the server's current page matches the reader's page
  Future<int> getCurrentPageForBook(int bookId) async {
    try {
      return await _repository.getCurrentPageForBook(bookId);
    } catch (e) {
      ApiLogger.logError('getCurrentPageForBook', e, details: 'bookId=$bookId');
      return -1;
    }
  }

  /// Pushes the locally displayed page to the server (fire-and-forget).
  ///
  /// See [ContentService.syncCurrentPageToServer] for why the local page wins
  /// on resume instead of the server's (often stale) record.
  Future<void> syncCurrentPageToServer(int bookId, int pageNum) {
    return _repository.contentService
        .syncCurrentPageToServer(bookId, pageNum);
  }

  /// Record that the page was read.
  ///
  /// Goes through the outbox rather than straight to the network.  This fires
  /// on every page turn when `swipeMarksRead` is on, and the call sites are
  /// fire-and-forget -- so offline it was the single most common source of
  /// unhandled async errors, and every one of those page-read stats was lost.
  Future<void> markPageRead(int bookId, int pageNum) async {
    await ref
        .read(outboxServiceProvider)
        .enqueuePageDone(bookId: bookId, pageNum: pageNum, markRead: true);
  }

  /// Flip this page's still-unknown words to known.
  ///
  /// The server's `restknown=1` also stamps the read date, so this subsumes
  /// [markPageRead]; the outbox ORs the two flags when it coalesces.
  Future<void> markPageKnown(int bookId, int pageNum) async {
    // Repaint first: the server cannot confirm anything offline, but the user
    // pressed the button and the page in front of them has to agree.
    _applyLocalPageKnown(bookId, pageNum);
    await ref
        .read(outboxServiceProvider)
        .enqueuePageDone(bookId: bookId, pageNum: pageNum, markKnown: true);
  }

  void _applyLocalPageKnown(int bookId, int pageNum) {
    final current = state.pageData;
    if (current == null ||
        current.bookId != bookId ||
        current.currentPage != pageNum) {
      return;
    }
    state = state.copyWith(pageData: applyPageKnown(current));
  }

  Future<void> clearPageCacheForBook(int bookId) async {
    final cacheService = ref.read(pageCacheServiceProvider);
    await cacheService.clearBookCache(bookId);
  }

  Future<void> clearAllPageCache() async {
    final cacheService = ref.read(pageCacheServiceProvider);
    await cacheService.clearAllCache();
  }
}

/// Does [page]'s text contain [text]?
///
/// Decides whether a term that just reached the server is even on the page
/// being read -- see `handleOutboxSynced`.  Whitespace is ignored on both
/// sides: the term is the concatenation of the selected word spans, while the
/// page text is joined span by span and can differ in the blanks between
/// paragraphs.
bool pageShowsText(PageData page, String text) {
  final needle = text.replaceAll(RegExp(r'\s+'), '');
  if (needle.isEmpty) return false;

  final buffer = StringBuffer();
  for (final paragraph in page.paragraphs) {
    for (final item in paragraph.textItems) {
      buffer.write(item.text);
    }
  }
  final manga = page.mangaPage;
  if (manga != null) {
    for (final block in manga.blocks) {
      for (final line in block.lineItems) {
        for (final item in line) {
          buffer.write(item.text);
        }
      }
    }
  }

  return buffer.toString().replaceAll(RegExp(r'\s+'), '').contains(needle);
}

/// 用「页面 + 本机词条缓存」拼一张词条表单，供断网时开卡使用。
///
/// 词卡的内容一直是服务器给的（`getTermForm` 要一次往返），断网时请求抛
/// 异常、上层拿到 null 就什么也不弹 —— 长按和多选在飞行模式下都像是"没
/// 反应"。这张表只保证卡片能开、词和状态对得上；释义/读音来自 [termCache]，
/// 词典区本来就走本机词典池，断网照样能查。
///
/// [termId] 为空 = 还没建过的新词（多选拼出来的那种）。
TermForm buildOfflineTermForm({
  required int languageId,
  required String text,
  int? termId,
  String? statusClass,
  String? translation,
  String? romanization,
}) {
  // status0 = 页面上的"还没定过状态"。0 不是 Lute 的合法词条状态（1~5 /
  // 98 / 99），表单里摆一个 0 会让状态选择器整排都不亮，所以退回 learning 1。
  final rawStatus = RegExp(r'(\d+)').firstMatch(statusClass ?? '')?.group(1);
  final status = (rawStatus == null || rawStatus == '0') ? '1' : rawStatus;
  return TermForm(
    term: text,
    translation: (translation?.trim().isNotEmpty ?? false)
        ? translation!.trim()
        : null,
    romanization: (romanization?.trim().isNotEmpty ?? false)
        ? romanization!.trim()
        : null,
    termId: termId,
    languageId: languageId,
    status: status,
    parents: const [],
    // 有 termId 说明服务器上本来就有这条词，只是这会儿拿不到完整表单；
    // 没有 id 的是还没建过的新词。
    syncStatus: termId != null,
  );
}

final readerRepositoryProvider = Provider<ReaderRepository>((ref) {
  final contentService = ref.watch(contentServiceProvider);
  return ReaderRepository(contentService: contentService);
});

final readerProvider = NotifierProvider<ReaderNotifier, ReaderState>(() {
  return ReaderNotifier();
});
