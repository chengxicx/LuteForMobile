import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:song_mobile/core/network/api_service.dart';
import 'package:song_mobile/core/network/session_manager.dart';
import 'package:song_mobile/features/webplugins/models/plugin_probe_state.dart';
import 'package:song_mobile/features/webplugins/models/web_plugin.dart';
import 'package:song_mobile/features/webplugins/providers/plugin_probe_provider.dart';
import 'package:song_mobile/shared/providers/network_providers.dart';

class MockApiService extends Mock implements ApiService {}

/// Per-test harness (getters are illegal inside main()).
class Harness {
  final MockApiService api = MockApiService();
  late final ProviderContainer container = ProviderContainer(
    overrides: [apiServiceProvider.overrideWithValue(api)],
  );

  PluginProbeState stateOf(WebPlugin plugin) =>
      container.read(pluginProbeProvider.notifier).stateOf(plugin);

  PluginProbeNotifier get notifier =>
      container.read(pluginProbeProvider.notifier);

  void dispose() => container.dispose();
}

DioException _dioError({
  DioExceptionType type = DioExceptionType.badResponse,
  int? status,
  Object? error,
  String path = '/picwords/static/js/picwords.js',
}) {
  final options = RequestOptions(path: path);
  return DioException(
    requestOptions: options,
    type: type,
    error: error,
    response: status == null
        ? null
        : Response<dynamic>(requestOptions: options, statusCode: status),
  );
}

void main() {
  const url = 'https://lute.example.com';
  const picwords = picWordsPlugin;
  const lexitown = lexiTownPlugin;
  const murmurtown = murmurTownPlugin;

  test('plugin present -> available', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) async => true);

    await h.notifier.probe(plugin: picwords, serverUrl: url);

    expect(h.stateOf(picwords).availability, PluginAvailability.available);
    expect(h.stateOf(picwords).serverUrl, url);
    expect(h.stateOf(picwords).isSettled, isTrue);
    h.dispose();
  });

  test('each plugin probes its own asset path', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) async => true);

    await h.notifier.probe(plugin: picwords, serverUrl: url);
    await h.notifier.probe(plugin: lexitown, serverUrl: url);
    await h.notifier.probe(plugin: murmurtown, serverUrl: url);

    verify(() => h.api.probeWebPlugin(picwords.probeAssetPath)).called(1);
    verify(() => h.api.probeWebPlugin(lexitown.probeAssetPath)).called(1);
    verify(() => h.api.probeWebPlugin(murmurtown.probeAssetPath)).called(1);
    h.dispose();
  });

  test('every registered plugin is listed once with its own id', () {
    expect(webPlugins, containsAll([picwords, lexitown, murmurtown]));
    expect(
      webPlugins.map((p) => p.id).toSet().length,
      webPlugins.length,
      reason: 'probe conclusions are keyed by plugin id',
    );
  });

  test('conclusions are per plugin, not global', () async {
    final h = Harness();
    when(
      () => h.api.probeWebPlugin(picwords.probeAssetPath),
    ).thenAnswer((_) async => true);
    when(
      () => h.api.probeWebPlugin(lexitown.probeAssetPath),
    ).thenAnswer((_) async => false);

    await h.notifier.probe(plugin: picwords, serverUrl: url);
    await h.notifier.probe(plugin: lexitown, serverUrl: url);

    expect(h.stateOf(picwords).isAvailable, isTrue);
    expect(h.stateOf(lexitown).isNotInstalled, isTrue);
    h.dispose();
  });

  test('404 -> notInstalled (entry hidden)', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) async => false);

    await h.notifier.probe(plugin: picwords, serverUrl: url);

    expect(h.stateOf(picwords).isNotInstalled, isTrue);
    expect(h.stateOf(picwords).isSettled, isTrue);
    h.dispose();
  });

  test('302 -> /login surfaces as loginRequired', () async {
    final h = Harness();
    // The session interceptor wraps the login redirect in
    // DioException.error, so catching the bare exception is not enough.
    when(() => h.api.probeWebPlugin(any())).thenThrow(
      _dioError(error: const ServerLoginRequiredException()),
    );

    await h.notifier.probe(plugin: picwords, serverUrl: url);

    expect(h.stateOf(picwords).availability, PluginAvailability.loginRequired);
    expect(
      h.stateOf(picwords).isSettled,
      isFalse,
      reason: 'must stay retryable',
    );
    h.dispose();
  });

  test('connection failure -> unreachable, not "not installed"', () async {
    final h = Harness();
    when(
      () => h.api.probeWebPlugin(any()),
    ).thenThrow(_dioError(type: DioExceptionType.connectionError));

    await h.notifier.probe(plugin: picwords, serverUrl: url);

    expect(h.stateOf(picwords).availability, PluginAvailability.unreachable);
    expect(h.stateOf(picwords).message, isNotNull);
    h.dispose();
  });

  test('500 -> serverError with the status in the message', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenThrow(_dioError(status: 500));

    await h.notifier.probe(plugin: picwords, serverUrl: url);

    expect(h.stateOf(picwords).availability, PluginAvailability.serverError);
    expect(h.stateOf(picwords).message, contains('500'));
    h.dispose();
  });

  test('ensureProbed does not re-ask once a settled answer exists', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) async => true);

    await h.notifier.ensureProbed(plugin: picwords, serverUrl: url);
    await h.notifier.ensureProbed(plugin: picwords, serverUrl: url);

    verify(() => h.api.probeWebPlugin(any())).called(1);
    h.dispose();
  });

  test('ensureProbed re-asks after the server URL changes', () async {
    final h = Harness();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) async => false);

    await h.notifier.ensureProbed(plugin: picwords, serverUrl: url);
    await h.notifier.ensureProbed(
      plugin: picwords,
      serverUrl: 'https://other.example.com',
    );

    verify(() => h.api.probeWebPlugin(any())).called(2);
    expect(h.stateOf(picwords).serverUrl, 'https://other.example.com');
    h.dispose();
  });

  test('concurrent probes share one request per plugin', () async {
    final h = Harness();
    final gate = Completer<bool>();
    when(() => h.api.probeWebPlugin(any())).thenAnswer((_) => gate.future);

    final first = h.notifier.probe(plugin: picwords, serverUrl: url);
    final second = h.notifier.probe(plugin: picwords, serverUrl: url);
    gate.complete(true);
    await Future.wait([first, second]);

    verify(() => h.api.probeWebPlugin(any())).called(1);
    expect(h.stateOf(picwords).availability, PluginAvailability.available);
    h.dispose();
  });

  test('empty server URL short-circuits without a request', () async {
    final h = Harness();

    await h.notifier.probe(plugin: picwords, serverUrl: '');

    expect(h.stateOf(picwords).availability, PluginAvailability.unreachable);
    verifyNever(() => h.api.probeWebPlugin(any()));
    h.dispose();
  });

  group('WebPlugin descriptor', () {
    test('pageUrl tolerates a trailing slash on the server URL', () {
      expect(
        lexitown.pageUrl('https://lute.example.com'),
        'https://lute.example.com/lexitown/',
      );
      expect(
        lexitown.pageUrl('https://lute.example.com/'),
        'https://lute.example.com/lexitown/',
      );
    });

    test('ownsPath accepts the plugin page and its sub-paths only', () {
      final u = lexitown.pageUrl('https://lute.example.com');
      expect(lexitown.ownsPath(Uri.parse(u), ''), isTrue);
      expect(
        lexitown.ownsPath(Uri.parse('${u}static/js/main.js'), ''),
        isTrue,
      );
      expect(lexitown.ownsPath(Uri.parse('https://x.com/lexitownX/'), ''), isFalse);
      expect(lexitown.ownsPath(Uri.parse('https://x.com/review/index'), ''), isFalse);
      // 部署在子路径（https://host/lute/）时前缀要带上。
      expect(
        lexitown.ownsPath(Uri.parse('https://x.com/lute/lexitown/'), '/lute'),
        isTrue,
      );
      expect(lexitown.ownsPath(Uri.parse('https://x.com/lexitown/'), '/lute'), isFalse);
      expect(picwords.ownsPath(Uri.parse(u), ''), isFalse);
    });

    test('Murmur Town page and place sub-paths belong to the plugin', () {
      final hub = murmurtown.pageUrl('https://lute.example.com');
      expect(hub, 'https://lute.example.com/murmurtown/');
      expect(murmurtown.ownsPath(Uri.parse(hub), ''), isTrue);
      expect(
        murmurtown.ownsPath(
          Uri.parse('https://lute.example.com/murmurtown/p/bakery'),
          '',
        ),
        isTrue,
      );
      expect(
        murmurtown.ownsPath(
          Uri.parse('https://lute.example.com/murmurtown/static/js/main.js'),
          '',
        ),
        isTrue,
      );
      expect(
        murmurtown.ownsPath(
          Uri.parse('https://lute.example.com/lute/murmurtown/p/square'),
          '/lute',
        ),
        isTrue,
      );
      expect(murmurtown.ownsPath(Uri.parse(hub), '/lute'), isFalse);
      expect(
        murmurtown.ownsPath(
          Uri.parse('https://lute.example.com/murmurtownX/'),
          '',
        ),
        isFalse,
      );
    });
  });
}
