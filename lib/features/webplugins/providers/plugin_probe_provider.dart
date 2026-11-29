import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/logger/api_logger.dart';
import '../../../core/network/session_manager.dart';
import '../../../shared/providers/network_providers.dart';
import '../models/plugin_probe_state.dart';
import '../models/web_plugin.dart';

/// 探测服务器上装了哪些 Web 插件（`/picwords/`、`/lexitown/` …）。
///
/// 状态按插件 id 分槽存在一张表里，而不是每个插件一个 provider：结论很少、
/// 只有两个插件，家庭工厂反而要额外维护参数相等性。结论是**全局缓存**的：
/// 切 tab、IndexedStack 重建都不会重发请求，只有点 Retry 或换服务器
/// （[PluginProbeState.serverUrl] 不匹配）才重新问一次。这样离线时进 Review
/// 不会被几条 6 秒的请求反复卡住。
class PluginProbeNotifier extends Notifier<Map<String, PluginProbeState>> {
  /// 并发去重：连点两次 Retry 只发一条。
  final Map<String, Future<void>> _inFlight = {};

  @override
  Map<String, PluginProbeState> build() => const {};

  PluginProbeState stateOf(WebPlugin plugin) =>
      state[plugin.id] ?? const PluginProbeState();

  /// 落地页挂载时调用。
  ///
  /// 已有确定性结论（可用 / 确实没装）且服务器没换过，就不再请求。
  /// 「问不到」这类不确定结论**不自动重试** —— 离线时每次切 tab 都重试等于
  /// 每次切 tab 都卡一条超时；用户点 Retry 才重查。
  Future<void> ensureProbed({
    required WebPlugin plugin,
    required String serverUrl,
  }) {
    final current = stateOf(plugin);
    if (current.isSettled && current.serverUrl == serverUrl) {
      return Future<void>.value();
    }
    return probe(plugin: plugin, serverUrl: serverUrl);
  }

  /// 用户点 Retry（或 [ensureProbed] 判定需要重查）时调用。
  Future<void> probe({
    required WebPlugin plugin,
    required String serverUrl,
  }) {
    final running = _inFlight[plugin.id];
    if (running != null) return running;

    final future = _run(plugin, serverUrl);
    _inFlight[plugin.id] = future;
    return future.whenComplete(() {
      _inFlight.remove(plugin.id);
    });
  }

  Future<void> _run(WebPlugin plugin, String serverUrl) async {
    if (serverUrl.isEmpty) {
      _put(
        plugin,
        const PluginProbeState(
          availability: PluginAvailability.unreachable,
          message: 'Set the server address in Settings \u203a Server first.',
        ),
      );
      return;
    }

    _put(
      plugin,
      PluginProbeState(
        availability: PluginAvailability.checking,
        serverUrl: serverUrl,
      ),
    );

    try {
      final installed = await ref
          .read(apiServiceProvider)
          .probeWebPlugin(plugin.probeAssetPath);
      _put(
        plugin,
        PluginProbeState(
          availability: installed
              ? PluginAvailability.available
              : PluginAvailability.notInstalled,
          serverUrl: serverUrl,
        ),
      );
    } on DioException catch (e, stackTrace) {
      ApiLogger.logError('plugin.probe.${plugin.id}', e, stackTrace: stackTrace);
      // 302 → /login 在拦截器里被包成 DioException(error: ...)，不能只 catch
      // 裸异常。
      if (e.error is ServerLoginRequiredException) {
        _put(
          plugin,
          PluginProbeState(
            availability: PluginAvailability.loginRequired,
            message: 'Your server session expired. Log in again to use this.',
            serverUrl: serverUrl,
          ),
        );
        return;
      }
      final status = e.response?.statusCode;
      final isConnectionFailure = switch (e.type) {
        DioExceptionType.connectionError ||
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => true,
        _ => false,
      };
      _put(
        plugin,
        PluginProbeState(
          availability: status != null
              ? PluginAvailability.serverError
              : (isConnectionFailure
                    ? PluginAvailability.unreachable
                    : PluginAvailability.serverError),
          message: status != null
              ? 'The server answered with $status.'
              : (isConnectionFailure
                    ? 'The server is unreachable.'
                    : 'Could not check the server.'),
          serverUrl: serverUrl,
        ),
      );
    } catch (e, stackTrace) {
      ApiLogger.logError('plugin.probe.${plugin.id}', e, stackTrace: stackTrace);
      _put(
        plugin,
        PluginProbeState(
          availability: PluginAvailability.serverError,
          message: 'Could not check the server.',
          serverUrl: serverUrl,
        ),
      );
    }
  }

  void _put(WebPlugin plugin, PluginProbeState next) {
    state = {...state, plugin.id: next};
  }
}

final pluginProbeProvider =
    NotifierProvider<PluginProbeNotifier, Map<String, PluginProbeState>>(
      PluginProbeNotifier.new,
    );

/// 读表的小助手：widget 里 `pluginProbeOf(ref, plugin)` 一句话拿到结论。
PluginProbeState pluginProbeOf(
  Map<String, PluginProbeState> states,
  WebPlugin plugin,
) =>
    states[plugin.id] ?? const PluginProbeState();
