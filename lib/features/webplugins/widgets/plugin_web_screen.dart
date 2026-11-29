import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/network/dictionary_service.dart';
import '../../../core/network/session_manager.dart';
import '../../../shared/theme/eink_scope.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/error_display.dart';
import '../../../shared/widgets/loading_indicator.dart';
import '../../settings/models/settings.dart';
import '../../settings/providers/settings_provider.dart';
import '../models/plugin_page_theme.dart';
import '../models/web_plugin.dart';
import 'plugin_page_css.dart';

/// 一个 Song Web 插件的整页容器（`/picwords/`、`/lexitown/` …）。
///
/// 插件页面都继承 Lute 的 `base.html`，所以这里统一做四件事：
///  1. **去掉那圈 chrome**（见 [pluginBaseCss]），只留插件自己的根元素；
///  2. **把 App 配色注入页面**（插件自己决定接不接，见 [WebPlugin.pageCss]）；
///  3. **复用 App 已有的 WebView 设施**，不重造：渲染设置与 UA 走
///     [DictionaryService.webviewSettings]、首请求凭证走
///     [SessionManager.authHeaders]、页内后续导航的会话走
///     [DictionaryService.installSessionCookie]、墨水屏白屏走
///     [DictionaryService.forceRepaint]；
///  4. **只放行插件自己的路径**：页脚/错误提示里的站内链接（`/review/index`、
///     `/language/index`）在 App 里都有原生实现，点进去只会让人迷失在
///     没有返回路径的 Web 页面里。
class PluginWebScreen extends ConsumerStatefulWidget {
  final WebPlugin plugin;

  const PluginWebScreen({super.key, required this.plugin});

  @override
  ConsumerState<PluginWebScreen> createState() => _PluginWebScreenState();
}

class _PluginWebScreenState extends ConsumerState<PluginWebScreen>
    with WidgetsBindingObserver {
  InAppWebViewController? _controller;

  /// 初始化时抓一次：设置页改服务器地址不该让一个已经打开的页面重载。
  late final String _serverUrl;
  late final String _pageUrl;

  /// 服务器可能部署在子路径（`https://host/lute/`），拦截判断要带上它。
  late final String _basePath;

  bool _firstLoadDone = false;
  bool _loginRequired = false;
  bool _leaving = false;
  String? _loadError;

  /// 进来前用户锁的方向。插件整页（尤其 3D 的词彩小镇）横屏才好用，所以
  /// 在这张页面上放开方向锁，离开时按设置恢复。
  late final OrientationLock _savedOrientationLock;

  WebPlugin get _plugin => widget.plugin;

  @override
  void initState() {
    super.initState();
    _serverUrl = ref.read(settingsProvider).serverUrl;
    _pageUrl = _plugin.pageUrl(_serverUrl);

    // 只「放开」，不强制横屏：系统里用户转不转手机说了算，转过去页面就
    // 用横屏排版（插件侧有 orientation 断点）。
    _savedOrientationLock = ref.read(settingsProvider).orientationLock;
    SettingsNotifier.applyOrientationLock(OrientationLock.system);

    var path = Uri.tryParse(_serverUrl)?.path ?? '';
    if (path.endsWith('/')) path = path.substring(0, path.length - 1);
    _basePath = path; // '' 或 '/lute'

    // 没有服务器地址时不能构造相对 URL（WebUri('/picwords/') 没有 scheme），
    // 直接把错误摆出来，比让 WebView 抛断言好。
    if (_serverUrl.isEmpty) {
      _loadError =
          'Set the server address in Settings \u203a Server, then try again.';
      _firstLoadDone = true;
    }

    // 首个主文档能带 header，页面自己发的 fetch/XHR 带不上 —— 必须在 WebView
    // 创建前把 session cookie 写进 cookie store，否则多用户模式下
    // 插件的 api 请求会被 302 到 /login。
    unawaited(DictionaryService.installSessionCookie(_serverUrl));
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // 离开整页就还回用户的方向锁，别让一次插件访问永久改掉全局行为。
    SettingsNotifier.applyOrientationLock(_savedOrientationLock);
    super.dispose();
  }

  /// BOOX 上 WebView 切到后台再回来经常整页空白：渲染树还在、合成器不出帧。
  /// 与词卡/EPUB 章节页同一条解法。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final controller = _controller;
      if (controller != null) DictionaryService.forceRepaint(controller);
    }
  }

  @override
  Widget build(BuildContext context) {
    final eInk = context.eInk;
    final surface = context.appColorScheme.background.surface;
    final script = _injectionScript(context, eInk: eInk);
    final size = MediaQuery.sizeOf(context);

    // 横屏时整条 AppBar（+状态栏）能吃掉可视高度的 ~1/4（横屏 WebView 只剩
    // 250dp 上下），插件的摇杆/动作键/卡片全被挤。横屏改成无标题栏，只留左
    // 边缘一个半透明返回标签；竖屏维持原样。
    final isLandscape = size.width > size.height;

    return PopScope(
      // 自己接管返回：先把页内发音停掉再 pop，否则退出后声音还在放。
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_leave());
      },
      child: Scaffold(
        appBar: isLandscape
            ? null
            : AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.arrow_back),
                  tooltip: 'Back to Review',
                  onPressed: () => unawaited(_leave()),
                ),
                title: Text(_plugin.title),
                // 不放刷新按钮：reload 会丢掉插件内存里的这一轮 session（剩余
                // 卡片直接消失，虽然答过的已经逐题写回服务端），而加载失败
                // 已经有 Retry。
              ),
        body: SafeArea(
          // 横屏没有 AppBar，body 会顶到状态栏底下；竖屏时 AppBar 已经让开，
          // 再加 SafeArea 会多出一条空白。
          top: isLandscape,
          bottom: false,
          child: Stack(
          children: [
            Positioned.fill(child: ColoredBox(color: surface)),
            if (_serverUrl.isNotEmpty)
              Positioned.fill(child: _buildWebView(script)),
            if (!_firstLoadDone && _loadError == null && !_loginRequired)
              Positioned.fill(
                child: ColoredBox(
                  color: surface,
                  child: LoadingIndicator(message: _plugin.loadingMessage),
                ),
              ),
            if (_loadError != null)
              Positioned.fill(
                child: ColoredBox(
                  color: surface,
                  child: ErrorDisplay(
                    icon: Icons.cloud_off,
                    title: _plugin.failureTitle,
                    message: _loadError!,
                    onRetry: _reload,
                  ),
                ),
              ),
            if (_loginRequired)
              Positioned.fill(
                child: ColoredBox(
                  color: surface,
                  child: Column(
                    children: [
                      const Expanded(
                        child: ErrorDisplay(
                          icon: Icons.person_off,
                          title: 'Sign-in required',
                          message:
                              'The server session has expired. '
                              'Log in again under Settings \u203a Server.',
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
                        child: SizedBox(
                          width: double.infinity,
                          child: FilledButton(
                            onPressed: () => unawaited(_leave()),
                            child: const Text('Back to Review'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            // 横屏没有 AppBar，退出入口改成左边缘的窄标签：贴边、半透明，
            // 不占摇杆（左下）/HUD（左上）/动作键（右下）任何一块操作区。
            if (isLandscape)
              Align(
                alignment: Alignment.centerLeft,
                child: _LandscapeBackTab(
                  surface: surface,
                  onTap: () => unawaited(_leave()),
                ),
              ),
          ],
          ),
        ),
      ),
    );
  }

  Widget _buildWebView(String script) {
    // 以 DictionaryService.webviewSettings 为基线（UA / cookie / 缓存 /
    // viewport 只维护一处），只在这里追加整页场景需要的几项。
    final base = DictionaryService.webviewSettings(localDictionary: false);

    return InAppWebView(
      initialUrlRequest: URLRequest(
        url: WebUri(_pageUrl),
        headers: SessionManager.authHeaders(),
      ),
      initialSettings: InAppWebViewSettings(
        sharedCookiesEnabled: base.sharedCookiesEnabled,
        cacheEnabled: base.cacheEnabled,
        javaScriptEnabled: base.javaScriptEnabled,
        userAgent: base.userAgent,
        useWideViewPort: base.useWideViewPort,
        loadWithOverviewMode: base.loadWithOverviewMode,
        // 布局交给页面自己的断点，双指缩放只会把版式推乱。
        supportZoom: false,
        // 不开这个，shouldOverrideUrlLoading 根本不会被回调。
        useShouldOverrideUrlLoading: true,
        // listen 卡是定时自动播放的，默认的"必须用户手势"会让它没声音。
        mediaPlaybackRequiresUserGesture: false,
      ),
      initialUserScripts: UnmodifiableListView<UserScript>([
        UserScript(
          source: script,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        ),
      ]),
      // 不在 PageView 里，没有横向滑动要留给父级：必须 eager，否则 Flutter 会
      // 把指针事件缓存到抬手才一次性回放，滚动/拖拽视角"不跟手"。
      gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
        Factory(() => EagerGestureRecognizer()),
      },
      onWebViewCreated: (controller) {
        _controller = controller;
        unawaited(DictionaryService.installSessionCookie(_serverUrl));
      },
      onLoadStart: (controller, url) {
        // 重新登录后 cookie 会变，每次主文档开始都补一次（幂等、极快）。
        unawaited(DictionaryService.installSessionCookie(_serverUrl));
        if (url != null && _isLoginPath(_asUri(url))) _markLoginRequired();
      },
      onLoadStop: (controller, url) async {
        if (url != null && _isLoginPath(_asUri(url))) {
          _markLoginRequired();
          return;
        }
        if (mounted) {
          setState(() {
            _loadError = null;
            _firstLoadDone = true;
          });
        }
        // 再注入一次：页面后加载的样式可能排在我们前面。
        try {
          await controller.evaluateJavascript(
            source: _injectionScript(context, eInk: context.eInk),
          );
        } catch (_) {
          // 页面正在导航；下次 loadStop 会补上。
        }
        unawaited(_logPageCapabilities(controller));
        DictionaryService.forceRepaint(controller);
      },
      onReceivedError: (controller, request, error) {
        // 只认「我们自己的那一页」的失败。被 [shouldOverrideUrlLoading] 取消
        // 的站内链接（/review/index 之类）也会走到这里，甚至带着一个上游
        // 假状态；那个 URL 的失败与当前文档无关，不能整页顶成错误。
        if (!_isOurPageRequest(request)) return;
        // CANCELLED 是自己发起的跳转/重载打断的，不是失败。
        if (error.type == WebResourceErrorType.CANCELLED) return;
        _fail(error.description);
      },
      onReceivedHttpError: (controller, request, response) {
        if (!_isOurPageRequest(request)) return;
        final status = response.statusCode ?? 0;
        if (status < 400) return;
        _fail(
          status == 404
              ? _plugin.notInstalledMessage
              : 'The server answered with $status.',
        );
      },
      onReceivedHttpAuthRequest: _onHttpAuthRequest,
      onPermissionRequest: _onPermissionRequest,
      shouldOverrideUrlLoading: _shouldOverrideUrlLoading,
      onConsoleMessage: (controller, message) {
        // 插件页的错误只发生在 JS 里，release 包没 devtools；不转进 logcat
        // 就只能"页面没反应"地瞎猜（录音这类 API 的拒绝原因全在控制台）。
        debugPrint(
          '[plugin:${_plugin.id}] console.${message.messageLevel} '
          '${message.message}',
        );
      },
    );
  }

  /// 把页面的「录音能力」打到 logcat。
  ///
  /// 页内 `getUserMedia` 有一票否决条件（安全上下文 / MediaRecorder），而这三样
  /// 在 App 里都与浏览器不同 —— 例如服务器地址写成 `http://` 时
  /// `isSecureContext` 直接是 false，页面会一直报"无法录音"。诊断一次，就不用
  /// 靠猜。
  Future<void> _logPageCapabilities(InAppWebViewController controller) async {
    try {
      final raw = await controller.evaluateJavascript(
        source: '''
JSON.stringify({
  href: location.href,
  protocol: location.protocol,
  secure: window.isSecureContext,
  mediaDevices: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia),
  mediaRecorder: typeof MediaRecorder,
  recorderScript: typeof window.LuteRecorder
})''',
      );
      debugPrint('[plugin:${_plugin.id}] caps=$raw');
    } catch (_) {
      // 页面正在导航；下一次 loadStop 会补上。
    }
  }

  // ---------------------------------------------------------------------------
  // 状态
  // ---------------------------------------------------------------------------

  void _reload() {
    setState(() {
      _loadError = null;
      _loginRequired = false;
    });
    final controller = _controller;
    if (controller != null) unawaited(controller.reload());
  }

  void _fail(String message) {
    if (!mounted || _loadError == message) return;
    setState(() {
      _loadError = message;
      _firstLoadDone = true;
    });
  }

  void _markLoginRequired() {
    if (!mounted || _loginRequired) return;
    setState(() {
      _loginRequired = true;
      _firstLoadDone = true;
    });
  }

  Future<void> _leave() async {
    if (_leaving) return; // 双击返回只 pop 一次
    _leaving = true;
    await _stopPageMedia();
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  /// 退出前把页面正在放的发音停掉。250ms 超时兜底：即便 JS 卡住（3D 场景
  /// 满载时主线程很忙）也不能把返回键按住不放。
  Future<void> _stopPageMedia() async {
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller
          .evaluateJavascript(source: pluginStopMediaScript)
          .timeout(const Duration(milliseconds: 250), onTimeout: () => null);
    } catch (_) {
      // WebView 可能已经没了；退出不为这个卡住。
    }
  }

  // ---------------------------------------------------------------------------
  // 鉴权与导航
  // ---------------------------------------------------------------------------

  /// 与 `epub_chapter_view.dart` 同一规则：只回答自己服务器的 Basic Auth
  /// 挑战，其他 host 一律 CANCEL，凭据不外泄。
  Future<HttpAuthResponse?> _onHttpAuthRequest(    InAppWebViewController controller,
    URLAuthenticationChallenge challenge,
  ) async {
    final serverHost = Uri.tryParse(_serverUrl)?.host ?? '';
    final user = SessionManager.basicAuthUser;
    if (serverHost.isEmpty ||
        user.isEmpty ||
        challenge.protectionSpace.host != serverHost) {
      return HttpAuthResponse(action: HttpAuthResponseAction.CANCEL);
    }
    return HttpAuthResponse(
      username: user,
      password: SessionManager.basicAuthPassword,
      action: HttpAuthResponseAction.PROCEED,
    );
  }

  /// 页内 `getUserMedia` 的授权。
  ///
  /// 插件用浏览器的录音 API 做读音考察（词彩小镇的「🎤 读音考察」、看图背单词的
  /// 口语卡）。**InAppWebView 默认拒绝网页提出的一切权限请求** —— 不接这个回调，
  /// 页面里的 `canRecord()` 直接判死，表现就是"点了没反应 / 提示当前环境无法录音"。
  /// 这里只放行麦克风，摄像头等其余资源一律拒绝；系统级运行时权限没给过时
  /// 先弹一次（与 shadowing 自己录音同一条规则：每次都真问）。
  Future<PermissionResponse?> _onPermissionRequest(
    InAppWebViewController controller,
    PermissionRequest request,
  ) async {
    // 6.x 的资源常量是 PermissionResourceType.MICROPHONE（不是 Android 侧的
    // RESOURCE_AUDIO_CAPTURE 名字）
    final mic = request.resources
        .where((r) => r == PermissionResourceType.MICROPHONE)
        .toList();
    if (mic.isEmpty) {
      return PermissionResponse(
        resources: request.resources,
        action: PermissionResponseAction.DENY,
      );
    }
    final status = await Permission.microphone.request();
    final granted = status.isGranted || status.isLimited;
    debugPrint(
      '[plugin:${_plugin.id}] permissionRequest mic '
      'resources=${request.resources.map((r) => r.toString()).toList()} '
      'status=$status granted=$granted',
    );
    return PermissionResponse(
      resources: mic,
      action: granted
          ? PermissionResponseAction.GRANT
          : PermissionResponseAction.DENY,
    );
  }

  /// 只放行插件自己的页面。
  Future<NavigationActionPolicy> _shouldOverrideUrlLoading(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final uri = action.request.url;
    if (uri == null) return NavigationActionPolicy.ALLOW;

    final target = _asUri(uri);
    final scheme = target.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return NavigationActionPolicy.CANCEL; // tel/mailto/intent：静默丢弃
    }

    final sameHost = target.host == (Uri.tryParse(_serverUrl)?.host ?? '');

    // 会话过期时页面会被 302 到 /login：就地提示重新登录，别让用户看一张
    // 在 App 里毫无意义的 Web 登录页。
    if (sameHost && _isLoginPath(target)) {
      _markLoginRequired();
      return NavigationActionPolicy.CANCEL;
    }
    if (sameHost && _plugin.ownsPath(target, _basePath)) {
      return NavigationActionPolicy.ALLOW;
    }

    _notifyBlocked(target);
    return NavigationActionPolicy.CANCEL;
  }

  /// 这个请求是不是「当前应该显示的那一页」（主框架 + 插件路径前缀）。
  bool _isOurPageRequest(WebResourceRequest request) {
    if (request.isForMainFrame != true) return false;
    return _plugin.ownsPath(_asUri(request.url), _basePath);
  }

  bool _isLoginPath(Uri uri) {
    final path = uri.path;
    return path == '/login' ||
        path.startsWith('/login?') ||
        path.startsWith('/login/');
  }

  void _notifyBlocked(Uri uri) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar(); // 连点多个链接不叠一堆
    messenger.showSnackBar(
      SnackBar(
        content: Text('Web-only link blocked: ${uri.path}'),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// 通用层（去 chrome / 容器归零 / 底色）+ 插件自己的页面样式。
  String _injectionScript(BuildContext context, {required bool eInk}) {
    final theme = pluginPageThemeOf(context);
    return pluginInjectionScript(
      pluginId: _plugin.id,
      css: pluginBaseCss(theme) + _plugin.pageCss(theme, eInk: eInk),
      eInk: eInk,
    );
  }
}

// -----------------------------------------------------------------------------
// 注入脚本
// -----------------------------------------------------------------------------

/// `WebUri` 不是 `Uri` 的子类型，路径/host 判断统一转成 `Uri` 再做。
Uri _asUri(WebUri uri) => Uri.parse(uri.toString());

// -----------------------------------------------------------------------------
// 横屏返回标签
// -----------------------------------------------------------------------------

/// 横屏没有 AppBar 时的退出入口：贴着左边缘的一条窄标签。
///
/// 为什么不做成悬浮按钮：横屏的游戏操作区四角都被占满了（左上 HUD、右上
/// 菜单/地图、左下摇杆、右下动作键），浮在中间又会挡视线。贴边竖条只吃
/// 30×52，且与 WebView 内部的任何控件都不重叠。
class _LandscapeBackTab extends StatelessWidget {
  final Color surface;
  final VoidCallback onTap;

  const _LandscapeBackTab({required this.surface, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: surface.withValues(alpha: 0.5),
      borderRadius: const BorderRadius.horizontal(right: Radius.circular(8)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 30,
          height: 52,
          child: Icon(
            Icons.chevron_left,
            size: 20,
            color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.85),
          ),
        ),
      ),
    );
  }
}
