import 'dart:async';
import 'dart:convert';
import 'package:audioplayers/audioplayers.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:song_mobile/core/network/session_manager.dart';
import 'package:song_mobile/features/settings/models/tts_settings.dart';
import 'package:song_mobile/shared/utils/edge_tts_voices.dart';

/// Normalizes text about to be synthesized -- once, at the TTS entry points,
/// so every provider sees the same string.
///
/// Two jobs, both about text that *looks* fine on screen but breaks synthesis.
///
/// **1. Zero-width characters.**  Lute joins the tokens of a multi-word term
/// with zero-width spaces (U+200B) in its text-item data, so a term like
/// ました arrives as `まし\u200Bた`.  On-device engines treat U+200B as a word
/// boundary and voice it as まし + pause + た; the edge-tts server strips
/// zero-width characters itself, which is why only on-device TTS showed the
/// pauses.
///
/// **2. Whitespace that cannot survive the URL.**  [EdgeTTSService] puts the
/// text in the *path*: `/tts/<lang>/<text>`.  A sentence carrying a trailing
/// newline -- which the server's text items routinely do, and which HTML
/// collapses so nothing is visible on screen -- arrives as a `%0A` at the end
/// of the path, and the request then **404s**:
///
///   * Werkzeug's `path` converter regex is `[^/].*?`, and `Rule._parse_rule`
///     appends `\Z` to the final part, so the path must be consumed right to
///     the end.
///   * The state-machine matcher compiles that part with a bare
///     `re.compile(...)` -- no `re.DOTALL` -- so `.` refuses to match the
///     newline, `.*?` stops short of it, and the `\Z` anchor can never be
///     satisfied.  Nothing matches, and the request 404s before the route
///     body ever runs.
///
/// That 404 is *not* the "this fragment cannot be voiced" signal (which is
/// 422 -- see [EdgeTTSService.isSynthesisFailureResponse]), so it surfaced as a
/// hard error and stopped read-aloud on the first such sentence.
///
/// Collapsing runs of whitespace to one space and trimming is exactly what the
/// web player's `cleanSentenceText` does before building the same URL, so this
/// also keeps the two clients sending identical bytes.
///
/// `#` / `＃` are deliberately **not** stripped here, unlike the web helper:
/// both are legal in a path segment, so neither can cause the 404 above, and
/// dropping them would change how legitimate text such as `C#` is read.
String normalizeTtsText(String text) => text
    .replaceAll('\u200B', '')
    .replaceAll('\uFEFF', '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Whether [text] holds anything an engine can actually pronounce.
///
/// The server cuts a page into sentences, and a closing quote that sits on its
/// own line comes through as a sentence of its own: `”`, `」`, `……`.  Those
/// fragments have no phonemes, so every engine refuses them -- edge-tts answers
/// **422**, the read-aloud player retries once (a second round trip) and only
/// then moves on, while the on-device engine simply says nothing.  The reader
/// sees that as "it spins for a second or two every time the text closes a
/// quote" (nginx, 2026-12-04: `GET /tts/zh-CN/%E2%80%9D 422` twice per
/// occurrence, ~0.45 s each).
///
/// Such a fragment is therefore completed **locally** instead of being sent --
/// see `TTSPlayerNotifier._speakCurrent` -- and skipped when prefetching, so
/// the sentence *after* it is already in memory when the playhead reaches it.
///
/// A letter or a digit anywhere makes the text worth sending: `【一】` is a
/// heading, `3` is a number to read out, `C#` is a word.  Only text made
/// entirely of punctuation, symbols and whitespace is silent by nature.
bool hasSpeakableText(String text) => _speakableRe.hasMatch(text);

/// Any Unicode letter or digit.  Property escapes need `unicode: true`.
final RegExp _speakableRe = RegExp(r'[\p{L}\p{N}]', unicode: true);

class TTSVoice {
  final String name;
  final String locale;
  final String? quality;
  final bool isNetworkConnectionRequired;

  /// 引擎自报的能力标签。Android 上是 flutter_tts 的 `features` 键（用
  /// `\t` 连接）；其中 `notInstalled` 表示这一档语音**没有下载到本机**。
  ///
  /// 它与 [isNetworkConnectionRequired] 是两件事：Google TTS 的
  /// `ko-KR-language` 自报 `network_required=0`，却带着 `notInstalled`，
  /// 合成时派发到 `ko-kr-x-ism-server`（离线下 -4，一声不出）。
  final String features;

  TTSVoice({
    required this.name,
    required this.locale,
    this.quality,
    this.isNetworkConnectionRequired = false,
    this.features = '',
  });

  /// 这一档语音能不能在**断网**时真的出声。
  ///
  /// 只看 `isNetworkConnectionRequired` 不够：本机韩语那档自报「离线」，
  /// 实际没装语音包，点了就是静默无声。
  bool get isUsableOffline =>
      !isNetworkConnectionRequired && !features.contains('notInstalled');

  String get displayName {
    String displayName = name;

    displayName = displayName.replaceFirst(
      RegExp(r'^([a-z]{2}-[a-z]{2})-'),
      '',
    );
    displayName = displayName.replaceFirst(
      RegExp(r'^com\.google\.android\.tts\.'),
      '',
    );
    displayName = displayName.replaceFirst(
      RegExp(r'^com\.apple\.ttsbundle\.'),
      '',
    );
    displayName = displayName.replaceFirst(RegExp(r'^com\.samsung\.smt\.'), '');
    displayName = displayName.replaceAll('#', ' ');
    displayName = displayName.replaceAll('_', ' ');

    if (displayName.isEmpty) {
      displayName = name;
    }

    final parts = displayName.split(' ');
    final formattedName = parts
        .map(
          (part) => part.isEmpty
              ? ''
              : '${part[0].toUpperCase()}${part.substring(1)}',
        )
        .join(' ');

    final localeDisplay = locale.isNotEmpty ? ' [$locale]' : '';
    final qualitySuffix = quality != null && quality != 'normal'
        ? ' ($quality)'
        : '';
    final networkSuffix = isNetworkConnectionRequired ? ' (Online)' : '';

    return '$formattedName$localeDisplay$qualitySuffix$networkSuffix';
  }

  factory TTSVoice.fromMap(Map<dynamic, dynamic> map) {
    return TTSVoice(
      name: map['name']?.toString() ?? '',
      locale: map['locale']?.toString() ?? '',
      quality: map['quality']?.toString(),
      isNetworkConnectionRequired: _networkRequired(map),
      features: map['features']?.toString() ?? '',
    );
  }

  /// flutter_tts 的 Android 端把「是否需要联网」放在 **字符串** 键
  /// `network_required`（"1"/"0"），桌面/iOS 端才是布尔
  /// `isNetworkConnectionRequired`。只认后者会把所有云端 voice 当成
  /// 离线可用 —— 本机韩语 `ko-KR-language` 实际映射到
  /// `ko-kr-x-ism-server`，飞行模式下 Google TTS 合成报 -4，一声不出。
  static bool _networkRequired(Map<dynamic, dynamic> map) {
    final raw = map['network_required'] ?? map['isNetworkConnectionRequired'];
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    if (raw is String) {
      final value = raw.trim().toLowerCase();
      return value == '1' || value == 'true';
    }
    return false;
  }
}

abstract class TTSService {
  Future<void> speak(String text);

  /// Play audio that has already been fetched, skipping the synthesis round
  /// trip [speak] pays.
  ///
  /// The read-aloud player prefetches the *next* sentence while the current
  /// one is being read, then hands the bytes straight to the platform player.
  /// Without this the reader stalls between every pair of sentences for one
  /// full HTTP request plus server-side synthesis -- the reason reading aloud
  /// on mobile "stops after every sentence" while the web player does not
  /// (the web player synthesises locally in the browser).
  ///
  /// Only services that report [supportsBytesOutput] get bytes; the rest
  /// throw, and the caller falls back to [speak].
  Future<void> speakBytes(Uint8List bytes);
  Future<void> stop();
  Future<void> setLanguage(String languageCode);
  Future<void> setSettings(TTSSettingsConfig config);

  /// Applies the speaking rate to subsequent utterances.
  ///
  /// The read-aloud player calls this before every sentence, so a rate picked
  /// in the player bar wins over whatever the settings say.  A service that
  /// has no rate concept (server-side voices whose speed is fixed, or TTS
  /// switched off) implements this as a no-op rather than failing.
  Future<void> setPlaybackRate(double rate);

  Future<List<TTSVoice>> getAvailableVoices();
  void dispose();
  Stream<PlayerState> get playerStateStream;
  Future<Uint8List> getAudioBytes(String text);
  bool get supportsBytesOutput;
}

class OnDeviceTTSService implements TTSService {
  final FlutterTts _flutterTts = FlutterTts();
  AudioPlayer? _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  /// 引擎级错误。**刻意不塞进 [playerStateStream]**：那条流里的 `stopped`
  /// 曾被整页朗读读成「这一句读完了」，于是「引擎报错」被当成「播完」——
  /// 高亮一路往前走、却没有任何声音。错误必须走自己的通道。
  final _engineErrorController = StreamController<TTSException>.broadcast();

  /// 引擎错误流（引擎报错 / 引擎不肯接受这句话）。整页朗读订阅它，
  /// 收到就停下来报错，而不是当作播完继续往下走。
  Stream<TTSException> get engineErrorStream => _engineErrorController.stream;

  /// Last applied config. A rebuilt engine loses voice/rate/pitch settings,
  /// so they are re-applied after recovery.
  TTSSettingsConfig? _config;

  /// 本句是否真的开口过（引擎回了 onStart）。
  ///
  /// 用来识别「引擎收下了、却一声不出就报完成」：本机 Google TTS 在没有
  /// Play 商店时语音数据加载失败（`synthesizeWithoutLoadingVoice() failed`），
  /// 错误又不上报（`Skipping Synthesiscallback.error()`），最后只来一个
  /// onDone —— 播放器于是把这句当成念完了，整页变成"静音连播"（进度在走、
  /// 一点声音都没有）。完成时必须核对 onStart 来过没有。
  bool _utteranceStarted = false;

  /// How long the platform call may take to *accept* an utterance. Acceptance
  /// is a local enqueue (no synthesis happens yet), sub-100ms on a live
  /// engine -- anything longer means the call was parked (see [speak]).
  static const Duration _speakAcceptTimeout = Duration(seconds: 4);

  /// How long an engine rebuild may take: bind + init of a possibly
  /// just-thawed engine process.
  static const Duration _engineRebuildTimeout = Duration(seconds: 10);

  OnDeviceTTSService() {
    // Non-blocking speak: the read-aloud player's contract is that speak()
    // returns once playback has *started* and completion arrives later via
    // playerStateStream -- that is how every audioplayers-based service
    // behaves, and the player flips loading->playing (pause icon, playhead)
    // on that basis. With awaitSpeakCompletion(true) speak() would not
    // return until the whole utterance is done, pinning the player in its
    // loading spinner for the entire sentence. flutter_tts still fires the
    // completion handler on utterance end regardless of this flag.
    _flutterTts.awaitSpeakCompletion(false);
    _flutterTts.setStartHandler(() {
      _utteranceStarted = true;
      _playerStateController.add(PlayerState.playing);
    });
    _flutterTts.setCompletionHandler(() {
      // 只来过 onDone、从没来过 onStart = 引擎一声没出。那不是「念完了」，
      // 是引擎没有可用的语音数据；当作播完就会整页静音连播（见
      // [_utteranceStarted]）。走错误通道让播放器停下来、把原因说出来。
      if (!_utteranceStarted) {
        _engineErrorController.add(
          TTSException(
            'On-device TTS produced no audio: no usable voice data for this '
            'language (install the system speech data, or switch back to the '
            'server voice).',
          ),
        );
        return;
      }
      _playerStateController.add(PlayerState.completed);
    });
    _flutterTts.setErrorHandler((msg) {
      // 只报错，**不发** PlayerState.stopped：见 [engineErrorStream]。
      _engineErrorController.add(
        TTSException('On-device TTS engine error: $msg'),
      );
    });
  }

  @override
  Future<void> speak(String text) async {
    // 每一句都重新核对「是否真的开口过」（见 [_utteranceStarted]）。
    _utteranceStarted = false;
    try {
      // Resolves once the engine has accepted the utterance, not when it
      // finishes speaking (see awaitSpeakCompletion above).
      await _flutterTts.speak(text).timeout(_speakAcceptTimeout);
    } on TimeoutException {
      // The call was parked forever inside the plugin: the engine session
      // died while the app was idle (ColorOS freezes the TTS engine process
      // after inactivity; observed as "Failed creating TTS session" at
      // startup, after which every speak() waits on an init that never
      // completes -- no retry, no error, player spinning endlessly).
      //
      // Rebuild the engine instance: setEngine re-binds it, resolves once
      // the new engine is initialized (throws PlatformException on init
      // failure), and re-runs the parked utterance on the fresh engine.
      try {
        await _recoverStalledEngine(text);
      } catch (e) {
        throw TTSException('On-device TTS engine did not recover: $e');
      }
    } catch (e) {
      if (e is TTSException) rethrow;
      throw TTSException('Failed to speak with on-device TTS: $e');
    }
  }

  /// 引擎卡死后的重建 + 重念。
  ///
  /// 重建之前先 `stop()`：被 park 的那句话有可能其实已经被引擎收下，
  /// 若不清掉，它会在新语句之外多念一遍 —— 那正是「听到的句子和字幕
  /// 不是同一句」的来源之一（同一句被排两遍，音频永远落后高亮一句）。
  /// 重建后同样再 `stop()` 一次，只让最后那次 speak 出声。
  Future<void> _recoverStalledEngine(String text) async {
    await _flushEngineQueue();
    await _rebuildEngine();
    await _flushEngineQueue();
    // 重建后重念是一句新话：旧句的 onStart 不能算在这句头上。
    _utteranceStarted = false;
    await _flutterTts.speak(text).timeout(
      _speakAcceptTimeout,
      onTimeout: () => throw TTSException(
        'On-device TTS engine accepted no utterance after a rebuild.',
      ),
    );
  }

  /// Best effort flush of whatever the engine still holds. 引擎已经死了时
  /// `stop()` 自己也可能卡住，所以给个上限，超时就当冲掉了。
  Future<void> _flushEngineQueue() async {
    try {
      await _flutterTts.stop().timeout(const Duration(seconds: 2));
    } catch (_) {
      // Nothing to flush, or the engine is beyond saving; either way the
      // rebuild (or the error) below is what matters.
    }
  }

  /// Recreates the platform TTS engine behind the shared flutter_tts plugin.
  Future<void> _rebuildEngine() async {
    String engine;
    try {
      engine =
          (await _flutterTts.getDefaultEngine.timeout(_engineRebuildTimeout))
              .toString();
    } catch (e) {
      throw TTSException('On-device TTS engine is unavailable: $e');
    }
    try {
      await _flutterTts.setEngine(engine).timeout(_engineRebuildTimeout);
    } on TimeoutException {
      throw TTSException(
        'On-device TTS engine did not recover. Try again in a moment.',
      );
    } on PlatformException catch (e) {
      throw TTSException(
        'On-device TTS engine failed to initialize: ${e.message ?? e.code}',
      );
    }
    final config = _config;
    if (config != null) {
      try {
        await setSettings(config);
      } catch (_) {
        // Engine is usable; a failed voice/rate re-apply must not kill the
        // utterance -- it just falls back to the engine default voice.
      }
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    throw TTSException('On-device TTS does not support byte playback');
  }

  @override
  Future<void> stop() async {
    try {
      await _flutterTts.stop();
      _playerStateController.add(PlayerState.stopped);
      if (_audioPlayer != null) {
        await _audioPlayer!.stop();
        await _audioPlayer!.release();
      }
    } catch (e) {
      throw TTSException('Failed to stop on-device TTS: $e');
    }
  }

  @override
  Future<void> setLanguage(String languageCode) async {
    try {
      await _flutterTts.setLanguage(languageCode);
    } catch (e) {
      throw TTSException('Failed to set language: $e');
    }
  }

  /// 切到 [languageTag] 对应的、设备上**真正装了**的那一档语音。
  ///
  /// 系统 TTS 在目标语言没有已装语音时不会报错，而是静默退回系统默认
  /// locale（本机实测是 ja_JP）：英文单词因此被日语语音念出来。所以只看
  /// [setLanguage] 的返回值不够，必须先拿 [getAvailableVoices] 的真实条目
  /// 核对，命中之后才 setLanguage/setVoice。
  ///
  /// 同一主语言下优先真正能离线出声的语音（[TTSVoice.isUsableOffline]：
  /// 既不要联网、也没带 `notInstalled` 标签）—— 离线兜底本来就用不了网络
  /// 语音。一个都没有就抛 [TTSVoiceUnavailableException]：宁可不开口，也不发
  /// 错语种的音，更不静默。
  ///
  /// 例外：引擎根本列不出语音（[getAvailableVoices] 返回空）时无从核对，
  /// 只设 locale 返回 null —— 那不是「没装语音」，别把它判成失败。
  Future<TTSVoice?> setLanguageForBook(String languageTag) async {
    final primary = languageTag.toLowerCase().split(RegExp(r'[-_]')).first;
    List<TTSVoice> voices;
    try {
      voices = await getAvailableVoices();
    } on TTSException catch (e) {
      // 引擎根本列不出语音（未初始化 / 平台不实现清单）：无从核对。**不能**
      // 把「列不出」当成「设备没有语音」，否则每次兜底发音都会被判成无语音；
      // 真出不来声，是由 speak 后的开口确认门报出来的。
      debugPrint(
        'On-device TTS: voice list unavailable (${e.message}); setting locale '
        '$languageTag without a voice check',
      );
      await _flutterTts.setLanguage(languageTag);
      return null;
    }

    if (voices.isEmpty) {
      // 引擎不提供语音清单（桌面/iOS，或实现不全的引擎）：同上，只定 locale。
      debugPrint(
        'On-device TTS: engine listed no voices; setting locale '
        '$languageTag without a voice check',
      );
      await _flutterTts.setLanguage(languageTag);
      return null;
    }

    TTSVoice? exactOffline;
    TTSVoice? exactOnline;
    TTSVoice? sameLangOffline;
    TTSVoice? sameLangOnline;
    final candidates = <String>[];
    for (final voice in voices) {
      if (voice.name.isEmpty) continue;
      final localePrimary =
          voice.locale.toLowerCase().split(RegExp(r'[-_]')).first;
      if (localePrimary != primary) continue;
      candidates.add(
        '${voice.name}(${voice.locale}, networkRequired='
        '${voice.isNetworkConnectionRequired}, features=${voice.features})',
      );
      final exact = voice.locale.toLowerCase() == languageTag.toLowerCase();
      if (voice.isUsableOffline) {
        if (exact) {
          exactOffline ??= voice;
        } else {
          sameLangOffline ??= voice;
        }
      } else {
        if (exact) {
          exactOnline ??= voice;
        } else {
          sameLangOnline ??= voice;
        }
      }
    }
    final chosen =
        exactOffline ?? sameLangOffline ?? exactOnline ?? sameLangOnline;
    if (chosen == null) {
      debugPrint(
        'On-device TTS: no voice for "$languageTag" at all '
        '(candidates: ${candidates.isEmpty ? 'none' : candidates.join('; ')})',
      );
      throw TTSVoiceUnavailableException(
        'No installed voice for "$languageTag" on this device. '
        'Install an offline voice for this language in the system '
        'text-to-speech settings.',
      );
    }
    if (!chosen.isUsableOffline) {
      // 只剩云端档（或没下载的档）能选：离线时它大概率一声不出。仍按原样
      // 交给引擎（在线时是正常的），但把这件事写进日志，方便区分
      // 「选错语音」与「合成失败」。
      debugPrint(
        'On-device TTS: only a voice that is not usable offline matches '
        '$languageTag (candidates: ${candidates.join('; ')})',
      );
    }

    try {
      await _flutterTts.setLanguage(chosen.locale);
      try {
        await _flutterTts.setVoice({
          'name': chosen.name,
          'locale': chosen.locale,
        });
      } catch (e) {
        // 个别引擎不支持按名字选 voice；setLanguage 已把 locale 定住。
        debugPrint('On-device TTS: setVoice failed ($e); keeping locale '
            '${chosen.locale}');
      }
    } catch (e) {
      throw TTSException('Failed to select a voice for "$languageTag": $e');
    }
    debugPrint(
      'On-device TTS: using voice "${chosen.name}" (${chosen.locale}) '
      'for $languageTag (offlineUsable=${chosen.isUsableOffline}, '
      'features=${chosen.features})',
    );
    return chosen;
  }

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {
    try {
      _config = config;
      String? voiceName = config.voice;
      String? voiceLocale = config.voiceLocale;

      debugPrint(
        'Applying on-device TTS settings: voice=$voiceName, locale=$voiceLocale, rate=${config.rate}, pitch=${config.pitch}, volume=${config.volume}',
      );

      if (voiceLocale != null && voiceLocale.isNotEmpty) {
        await _flutterTts.setLanguage(voiceLocale);
      }

      if (voiceName != null && voiceName.isNotEmpty) {
        if (voiceLocale != null && voiceLocale.isNotEmpty) {
          await _flutterTts.setVoice({
            'name': voiceName,
            'locale': voiceLocale,
          });
        } else {
          await _flutterTts.setVoice({'name': voiceName});
        }
      }
      if (config.rate != null) {
        await _flutterTts.setSpeechRate(config.rate!);
      }
      if (config.pitch != null) {
        await _flutterTts.setPitch(config.pitch!);
      }
      if (config.volume != null) {
        await _flutterTts.setVolume(config.volume!);
      }
    } catch (e) {
      throw TTSException('Failed to set on-device TTS settings: $e');
    }
  }

  @override
  Future<void> setPlaybackRate(double rate) async {
    // flutter_tts takes the rate into account on the *next* utterance, which
    // is why the player restarts the current sentence when the rate changes.
    try {
      await _flutterTts.setSpeechRate(rate);
    } catch (e) {
      throw TTSException('Failed to set on-device speech rate: $e');
    }
  }

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    try {
      final voices = await _flutterTts.getVoices;
      // flutter_tts answers null when the platform TTS engine never
      // initialized (e.g. the engine could not be bound at startup). There
      // are no voices to list, and speak() would silently hang too, so say
      // so instead of letting the null surface as a cryptic type error from
      // the loop below.
      if (voices == null) {
        throw TTSException(
          'Device TTS engine is unavailable. Install/enable a TTS engine '
          '(e.g. Google Speech Services) in system settings.',
        );
      }
      final result = <TTSVoice>[];
      for (final v in voices) {
        try {
          final voice = TTSVoice.fromMap(v);
          if (voice.name.isNotEmpty) {
            result.add(voice);
          }
        } catch (e) {
          debugPrint('Error parsing voice: $e');
        }
      }
      result.sort((a, b) {
        final localeCompare = a.locale.compareTo(b.locale);
        if (localeCompare != 0) return localeCompare;
        return a.name.compareTo(b.name);
      });
      return result;
    } catch (e) {
      throw TTSException('Failed to get available voices: $e');
    }
  }

  @override
  void dispose() {
    _audioPlayer?.dispose();
    _playerStateController.close();
    _engineErrorController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    throw TTSException('On-device TTS does not support byte output');
  }

  @override
  bool get supportsBytesOutput => false;
}

class KokoroTTSService implements TTSService {
  final String endpointUrl;
  final List<KokoroVoiceWeight> voices;
  final String audioFormat;
  final double speed;

  final Dio _dio = Dio();
  late final AudioPlayer _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  KokoroTTSService({
    required this.endpointUrl,
    required this.voices,
    this.audioFormat = 'mp3',
    this.speed = 1.0,
  }) {
    _audioPlayer = AudioPlayer()
      ..setReleaseMode(ReleaseMode.stop)
      ..onPlayerStateChanged.listen((state) {
        _playerStateController.add(state);
      });
  }

  String _generateVoiceString() {
    if (voices.isEmpty) return '';
    if (voices.length == 1) {
      return voices.first.voice;
    }
    return voices.map((v) => '${v.voice}(${v.weight})').join('+');
  }

  @override
  Future<void> speak(String text) async {
    try {
      final voiceString = _generateVoiceString();
      if (voiceString.isEmpty) {
        throw TTSException('No voices selected for Kokoro TTS');
      }

      final response = await _dio.post(
        '$endpointUrl/audio/speech',
        data: {
          'model': 'kokoro',
          'input': text,
          'voice': voiceString,
          'response_format': audioFormat,
          'speed': speed,
        },
        options: Options(responseType: ResponseType.bytes),
      );

      final audioBytes = response.data as List<int>;
      await _audioPlayer.play(BytesSource(Uint8List.fromList(audioBytes)));
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException(
          'Failed to connect to Kokoro server at $endpointUrl',
        );
      }
      throw TTSException('Kokoro TTS request failed: ${e.message}');
    } catch (e) {
      throw TTSException('Failed to speak with Kokoro TTS: $e');
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    try {
      // Already-fetched audio: straight to the platform player, no request.
      await _audioPlayer.play(BytesSource(bytes));
    } catch (e) {
      throw TTSException('Failed to play Kokoro TTS audio: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      // No release() here. release() tears down the platform MediaPlayer, so
      // every sentence change paid to build a new one; that setup cost landed
      // squarely in the gap between two sentences. dispose() frees it.
      await _audioPlayer.stop();
    } catch (e) {
      throw TTSException('Failed to stop Kokoro TTS: $e');
    }
  }

  @override
  Future<void> setLanguage(String languageCode) async {}

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {}

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    try {
      final response = await _dio.get('$endpointUrl/audio/voices');
      final data = response.data;
      if (data is Map && data.containsKey('voices')) {
        return (data['voices'] as List)
            .map((v) => TTSVoice(name: v.toString(), locale: ''))
            .toList();
      }
      return [];
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException(
          'Failed to connect to Kokoro server at $endpointUrl',
        );
      }
      throw TTSException('Failed to fetch available voices: ${e.message}');
    } catch (e) {
      throw TTSException('Failed to get available voices: $e');
    }
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _playerStateController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    final voiceString = _generateVoiceString();
    if (voiceString.isEmpty) {
      throw TTSException('No voices selected for Kokoro TTS');
    }

    final response = await _dio.post(
      '$endpointUrl/audio/speech',
      data: {
        'model': 'kokoro',
        'input': text,
        'voice': voiceString,
        'response_format': audioFormat,
        'speed': speed,
      },
      options: Options(responseType: ResponseType.bytes),
    );

    final audioBytes = response.data as List<int>;
    return Uint8List.fromList(audioBytes);
  }

  @override
  bool get supportsBytesOutput => true;

  @override
  Future<void> setPlaybackRate(double rate) async {
    // `speed` shapes the request, but the synthesized mp3 is played back by an
    // AudioPlayer -- so the rate can be applied to the audio itself without
    // paying for a second synthesis.
    await _audioPlayer.setPlaybackRate(rate);
  }
}

class OpenAITTSService implements TTSService {
  final String apiKey;
  final String? model;
  final String? voice;

  final Dio _dio = Dio();
  late final AudioPlayer _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  OpenAITTSService({required this.apiKey, this.model, this.voice}) {
    _audioPlayer = AudioPlayer()
      ..setReleaseMode(ReleaseMode.stop)
      ..onPlayerStateChanged.listen((state) {
        _playerStateController.add(state);
      });
  }

  @override
  Future<void> speak(String text) async {
    try {
      final response = await _dio.post(
        'https://api.openai.com/v1/audio/speech',
        data: {
          'model': model ?? 'tts-1',
          'input': text,
          'voice': voice ?? 'alloy',
          'response_format': 'mp3',
        },
        options: Options(
          responseType: ResponseType.bytes,
          headers: {
            'Authorization': 'Bearer $apiKey',
            'Content-Type': 'application/json',
          },
        ),
      );

      final audioBytes = response.data as List<int>;
      await _audioPlayer.play(BytesSource(Uint8List.fromList(audioBytes)));
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw TTSException('Invalid OpenAI API key');
      }
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException('Failed to connect to OpenAI API');
      }
      throw TTSException('OpenAI TTS request failed: ${e.message}');
    } catch (e) {
      throw TTSException('Failed to speak with OpenAI TTS: $e');
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    try {
      // Already-fetched audio: straight to the platform player, no request.
      await _audioPlayer.play(BytesSource(bytes));
    } catch (e) {
      throw TTSException('Failed to play OpenAI TTS audio: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      // No release() here. release() tears down the platform MediaPlayer, so
      // every sentence change paid to build a new one; that setup cost landed
      // squarely in the gap between two sentences. dispose() frees it.
      await _audioPlayer.stop();
    } catch (e) {
      throw TTSException('Failed to stop OpenAI TTS: $e');
    }
  }

  @override
  Future<void> setLanguage(String languageCode) async {}

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {}

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    return [
      'alloy',
      'echo',
      'fable',
      'onyx',
      'nova',
      'shimmer',
    ].map((v) => TTSVoice(name: v, locale: 'en-US')).toList();
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _playerStateController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    final response = await _dio.post(
      'https://api.openai.com/v1/audio/speech',
      data: {
        'model': model ?? 'tts-1',
        'input': text,
        'voice': voice ?? 'alloy',
        'response_format': 'mp3',
      },
      options: Options(
        responseType: ResponseType.bytes,
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
        },
      ),
    );

    final audioBytes = response.data as List<int>;
    return Uint8List.fromList(audioBytes);
  }

  @override
  bool get supportsBytesOutput => true;

  @override
  Future<void> setPlaybackRate(double rate) async {
    // The OpenAI speech API has no speed parameter, so the rate is applied to
    // the returned audio instead of being silently dropped.
    await _audioPlayer.setPlaybackRate(rate);
  }
}

class LocalOpenAITTSService implements TTSService {
  final String endpointUrl;
  final String? model;
  final String? voice;
  final String? apiKey;

  final Dio _dio = Dio();
  late final AudioPlayer _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  LocalOpenAITTSService({
    required this.endpointUrl,
    this.model,
    this.voice,
    this.apiKey,
  }) {
    _audioPlayer = AudioPlayer()
      ..setReleaseMode(ReleaseMode.stop)
      ..onPlayerStateChanged.listen((state) {
        _playerStateController.add(state);
      });
  }

  @override
  Future<void> speak(String text) async {
    try {
      final headers = <String, String>{'Content-Type': 'application/json'};

      if (apiKey != null && apiKey!.isNotEmpty) {
        headers['Authorization'] = 'Bearer $apiKey';
      }

      final response = await _dio.post(
        '$endpointUrl/audio/speech',
        data: {
          'model': model ?? 'tts-1',
          'input': text,
          'voice': voice ?? 'alloy',
          'response_format': 'mp3',
        },
        options: Options(responseType: ResponseType.bytes, headers: headers),
      );

      final audioBytes = response.data as List<int>;
      await _audioPlayer.play(BytesSource(Uint8List.fromList(audioBytes)));
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException(
          'Failed to connect to local endpoint at $endpointUrl',
        );
      }
      if (e.response?.statusCode == 401) {
        throw TTSException('Invalid API key for local endpoint');
      }
      throw TTSException('Local OpenAI TTS request failed: ${e.message}');
    } catch (e) {
      throw TTSException('Failed to speak with local OpenAI TTS: $e');
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    try {
      // Already-fetched audio: straight to the platform player, no request.
      await _audioPlayer.play(BytesSource(bytes));
    } catch (e) {
      throw TTSException('Failed to play Local OpenAI TTS audio: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      // No release() here. release() tears down the platform MediaPlayer, so
      // every sentence change paid to build a new one; that setup cost landed
      // squarely in the gap between two sentences. dispose() frees it.
      await _audioPlayer.stop();
    } catch (e) {
      throw TTSException('Failed to stop local OpenAI TTS: $e');
    }
  }

  @override
  Future<void> setLanguage(String languageCode) async {}

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {}

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    return [
      'alloy',
      'echo',
      'fable',
      'onyx',
      'nova',
      'shimmer',
    ].map((v) => TTSVoice(name: v, locale: 'en-US')).toList();
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _playerStateController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    final headers = <String, String>{'Content-Type': 'application/json'};

    if (apiKey != null && apiKey!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $apiKey';
    }

    final response = await _dio.post(
      '$endpointUrl/audio/speech',
      data: {
        'model': model ?? 'tts-1',
        'input': text,
        'voice': voice ?? 'alloy',
        'response_format': 'mp3',
      },
      options: Options(responseType: ResponseType.bytes, headers: headers),
    );

    final audioBytes = response.data as List<int>;
    return Uint8List.fromList(audioBytes);
  }

  @override
  bool get supportsBytesOutput => true;

  @override
  Future<void> setPlaybackRate(double rate) async {
    // Same reason as OpenAITTSService: the local endpoint takes no speed.
    await _audioPlayer.setPlaybackRate(rate);
  }
}

class SupertonicFastApiTTSService implements TTSService {
  final String endpointUrl;
  final String voice;
  final String languageCode;
  final int totalSteps;
  final double speed;

  final Dio _dio = Dio();
  late final AudioPlayer _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  SupertonicFastApiTTSService({
    required this.endpointUrl,
    required this.voice,
    required this.languageCode,
    required this.totalSteps,
    required this.speed,
  }) {
    _audioPlayer = AudioPlayer()
      ..setReleaseMode(ReleaseMode.stop)
      ..onPlayerStateChanged.listen((state) {
        _playerStateController.add(state);
      });
  }

  String get _synthesizeUrl => '$endpointUrl/synthesize';

  @override
  Future<void> speak(String text) async {
    try {
      final audioBytes = await getAudioBytes(text);
      await _audioPlayer.play(BytesSource(audioBytes));
    } catch (e) {
      if (e is TTSException) {
        rethrow;
      }
      throw TTSException('Failed to speak with Supertonic FastAPI TTS: $e');
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    try {
      // Already-fetched audio: straight to the platform player, no request.
      await _audioPlayer.play(BytesSource(bytes));
    } catch (e) {
      throw TTSException('Failed to play Supertonic FastAPI TTS audio: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      // No release() here. release() tears down the platform MediaPlayer, so
      // every sentence change paid to build a new one; that setup cost landed
      // squarely in the gap between two sentences. dispose() frees it.
      await _audioPlayer.stop();
    } catch (e) {
      throw TTSException('Failed to stop Supertonic FastAPI TTS: $e');
    }
  }

  @override
  Future<void> setLanguage(String languageCode) async {}

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {}

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    try {
      final response = await _dio.get('$endpointUrl/voices');
      final data = response.data;

      if (data is Map && data['voices'] is List) {
        return (data['voices'] as List)
            .map((v) => TTSVoice(name: v.toString(), locale: languageCode))
            .toList();
      }

      return [];
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException(
          'Failed to connect to Supertonic FastAPI at $endpointUrl',
        );
      }
      throw TTSException(
        'Failed to fetch Supertonic FastAPI voices: ${e.message}',
      );
    } catch (e) {
      throw TTSException('Failed to load Supertonic FastAPI voices: $e');
    }
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _playerStateController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    try {
      final response = await _dio.post(
        _synthesizeUrl,
        data: {
          'text': text,
          'voice': voice,
          'lang': languageCode,
          'total_steps': totalSteps,
          'speed': speed,
        },
        options: Options(
          responseType: ResponseType.bytes,
          headers: {'Content-Type': 'application/json'},
        ),
      );

      final audioBytes = response.data as List<int>;
      return Uint8List.fromList(audioBytes);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException(
          'Failed to connect to Supertonic FastAPI at $endpointUrl',
        );
      }
      throw TTSException('Supertonic FastAPI TTS request failed: ${e.message}');
    } catch (e) {
      throw TTSException(
        'Failed to fetch audio from Supertonic FastAPI TTS: $e',
      );
    }
  }

  @override
  bool get supportsBytesOutput => true;

  @override
  Future<void> setPlaybackRate(double rate) async {
    await _audioPlayer.setPlaybackRate(rate);
  }
}

/// Edge TTS via the Song server's /tts/<lang>/<text> endpoint.
///
/// The server synthesizes speech using edge-tts and returns an mp3 (cached on
/// the server). The Song server may require Basic Auth, so credentials are
/// passed through so requests don't fail with a 401.
class EdgeTTSService implements TTSService {
  final String serverUrl;

  /// 当前朗读用的语言标签（如 `ja-JP`），会拼进 `/tts/<lang>/<text>`，
  /// 服务端据此选语音。
  ///
  /// 故意不是 final：它要随「当前书」的语言变化，见 [setLanguage]。
  /// 旧实现把它在构造时定死、调用方又默认传 `'en'`，结果任何日文书都被丢给
  /// 英文语音合成 —— edge-tts 返回 NoAudioReceived，服务端留下 0 字节缓存，
  /// 之后每次请求都是 200 + 空响应体，朗读永久失败。
  String _languageCode;

  /// 朗读音色（edge-tts voice 名，如 `ja-JP-KeitaNeural`）。null/空 = 服务端
  /// 按语言选默认音色。请求以 `?voice=` 追加；服务端对名字做同语言校验，
  /// 非法值会被忽略回落默认 —— 客户端因此不需要为陈旧的配置值做特殊处理。
  final String? voice;

  final String basicAuthUser;
  final String basicAuthPassword;

  final Dio _dio = Dio();
  late final AudioPlayer _audioPlayer;
  final _playerStateController = StreamController<PlayerState>.broadcast();

  EdgeTTSService({
    required this.serverUrl,
    String languageCode = 'en',
    this.voice,
    this.basicAuthUser = '',
    this.basicAuthPassword = '',
  }) : _languageCode = languageCode {
    _audioPlayer = AudioPlayer()
      ..setReleaseMode(ReleaseMode.stop)
      ..onPlayerStateChanged.listen((state) {
        _playerStateController.add(state);
      });

    // Multi-user session cookie (and stored Basic Auth, if configured).
    _dio.options.headers.addAll(SessionManager.authHeaders());
    if (basicAuthUser.isNotEmpty) {
      _dio.options.headers['Authorization'] =
          'Basic ${base64Encode(utf8.encode('$basicAuthUser:$basicAuthPassword'))}';
    }
  }

  /// 当前生效的语言标签。设置页的「Test Speech」用它挑同语种的例句 ——
  /// 拿英文句子去喂日文语音会直接 NoAudioReceived。
  String get languageCode => _languageCode;

  /// Whether *response* is the server saying "this text cannot be voiced".
  ///
  /// The server answers **422** with `{"error": "tts synthesis failed"}` for a
  /// fragment edge-tts refuses to voice. A 4xx is deliberate: this deployment
  /// sits behind Cloudflare, and Cloudflare discards an origin **5xx** body and
  /// substitutes its own `error code: 502` page. So the JSON marker that used
  /// to identify this case is *not* readable through the public domain -- a
  /// client that only looked for the marker rethrew a generic HTTP error, which
  /// surfaced a raw Dio message to the user and left the read-aloud player
  /// stuck on the fragment instead of skipping it.
  ///
  /// The **502 + marker** form is still accepted so a new client can talk to a
  /// server that has not been updated yet (directly, or through a proxy that
  /// does not rewrite the body).
  ///
  /// Exposed for tests on purpose: this status-code mapping is the contract
  /// with the server and breaks silently if someone "simplifies" it back to a
  /// body sniff.
  @visibleForTesting
  static bool isSynthesisFailureResponse(Response<dynamic>? response) {
    final status = response?.statusCode;
    if (status == 422) return true;
    if (status != 502) return false;

    final body = response?.data;
    String? text;
    if (body is List<int>) {
      try {
        text = utf8.decode(body);
      } catch (_) {}
    } else if (body is String) {
      text = body;
    }
    return text != null && text.contains('"tts synthesis failed"');
  }

  Future<Uint8List> _fetchAudio(String text) async {
    final encodedText = Uri.encodeComponent(text);
    var url = '$serverUrl/tts/$_languageCode/$encodedText';
    final voiceName = voice?.trim() ?? '';
    if (voiceName.isNotEmpty) {
      url = '$url?voice=${Uri.encodeComponent(voiceName)}';
    }
    try {
      final response = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          // Fresh per request: the session cookie can be renewed at any time.
          headers: SessionManager.authHeaders(),
        ),
      );
      final bytes = response.data;
      if (bytes == null || bytes.isEmpty) {
        throw TTSException('Empty audio returned from Edge TTS server');
      }
      return Uint8List.fromList(bytes);
    } on DioException catch (e) {
      // "Cannot voice this fragment" is a skip, not a failure: callers must
      // surface neither an error banner nor a stuck player. Anything else
      // (a real outage, a 401, ...) still bubbles up as an error.
      if (isSynthesisFailureResponse(e.response)) {
        throw TTSUnpronounceableFragmentException(
          'edge-tts cannot synthesize this fragment',
        );
      }
      rethrow;
    }
  }

  @override
  Future<void> speak(String text) async {
    try {
      final audioBytes = await _fetchAudio(text);
      await _audioPlayer.play(BytesSource(audioBytes));
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw TTSException(
          'Server authentication failed. Check your server credentials.',
        );
      }
      if (e.type == DioExceptionType.connectionError) {
        throw TTSException('Failed to connect to Song server at $serverUrl');
      }
      throw TTSException('Edge TTS request failed: ${e.message}');
    } catch (e) {
      if (e is TTSException) {
        // TTSUnpronounceableFragmentException (422 "tts synthesis failed")
        // is rethrown here so the caller -- e.g. ttsPlayerProvider -- can treat
        // it as "sentence done, advance" instead of a hard error. We do NOT
        // inject a synthetic PlayerState.completed into the broadcast stream,
        // because that event can be dropped if the caller re-subscribes between
        // the emit and delivery (race), which left playback stuck on fragments
        // that the server cannot voice.
        rethrow;
      }
      throw TTSException('Failed to speak with Edge TTS: $e');
    }
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    try {
      // Already-fetched audio: straight to the platform player, no request.
      await _audioPlayer.play(BytesSource(bytes));
    } catch (e) {
      throw TTSException('Failed to play Edge TTS audio: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      // No release() here. release() tears down the platform MediaPlayer, so
      // every sentence change paid to build a new one; that setup cost landed
      // squarely in the gap between two sentences. dispose() frees it.
      await _audioPlayer.stop();
    } catch (e) {
      throw TTSException('Failed to stop Edge TTS: $e');
    }
  }

  /// 切换朗读语言。由 [TTSNotifier] 在「当前书」变化时调用，
  /// 保证 `/tts/<lang>/<text>` 里的语言与正在读的书一致。
  @override
  Future<void> setLanguage(String languageCode) async {
    final next = languageCode.trim();
    if (next.isEmpty || next == _languageCode) return;
    _languageCode = next;
  }

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {}

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    // Curated same-language voices; the server still validates whatever is
    // requested and falls back to its default on anything it won't voice.
    final curated = edgeVoicesForLanguage(_languageCode);
    if (curated.isNotEmpty) {
      return curated
          .map((v) => TTSVoice(name: v.name, locale: _languageCode))
          .toList();
    }
    return [TTSVoice(name: 'Server voice', locale: _languageCode)];
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _playerStateController.close();
  }

  @override
  Stream<PlayerState> get playerStateStream => _playerStateController.stream;

  @override
  Future<Uint8List> getAudioBytes(String text) async => _fetchAudio(text);

  @override
  bool get supportsBytesOutput => true;

  @override
  Future<void> setPlaybackRate(double rate) async {
    // The server's `/tts/<lang>/<text>` route has no rate parameter -- the
    // voice, and so the tempo the server synthesizes at, is fixed.  The rate
    // is therefore applied to the returned mp3 by the AudioPlayer, which is
    // exactly what the web player's `/tts/` fallback does with
    // `audio.playbackRate`.
    await _audioPlayer.setPlaybackRate(rate);
  }
}

class NoTTSService implements TTSService {
  @override
  Future<void> speak(String text) async {
    debugPrint('TTS is disabled');
  }

  @override
  Future<void> speakBytes(Uint8List bytes) async {
    debugPrint('TTS is disabled');
  }

  @override
  Future<void> stop() async {
    debugPrint('TTS is disabled');
  }

  @override
  Future<void> setLanguage(String languageCode) async {
    debugPrint('TTS is disabled');
  }

  @override
  Future<void> setSettings(TTSSettingsConfig config) async {
    debugPrint('TTS is disabled');
  }

  @override
  Future<void> setPlaybackRate(double rate) async {
    // TTS is off; the player bar's rate control has nothing to act on.
  }

  @override
  Future<List<TTSVoice>> getAvailableVoices() async {
    return [];
  }

  @override
  void dispose() {}

  @override
  Stream<PlayerState> get playerStateStream =>
      Stream.value(PlayerState.completed);

  @override
  Future<Uint8List> getAudioBytes(String text) async {
    throw TTSException('TTS is disabled');
  }

  @override
  bool get supportsBytesOutput => false;
}

class TTSException implements Exception {
  final String message;
  TTSException(this.message);

  @override
  String toString() => message;
}

/// The server answered 422 with `{"error": "tts synthesis failed"}`: the
/// sentence cannot be synthesized (typically because it was split down to a
/// single punctuation mark that edge-tts will not voice). Callers should
/// treat this as "skip this fragment and move on", not as a hard error to
/// surface to the user.
///
/// See [EdgeTTSService.isSynthesisFailureResponse] for why this is a 422 and
/// not the 502 it used to be.
class TTSUnpronounceableFragmentException extends TTSException {
  TTSUnpronounceableFragmentException(super.message);
}

/// 设备上没有目标语言的 TTS 语音（通常是没装离线语音包）。
///
/// 与 [TTSUnpronounceableFragmentException] 一样不该走重试：重试不会让
/// 语音包长出来，只会拖 3 秒再报一次同样的错。调用方收到它就提示用户
/// 去系统 TTS 设置里装语音，而不是让系统默认 locale 念出别国语言。
class TTSVoiceUnavailableException extends TTSException {
  TTSVoiceUnavailableException(super.message);
}

/// 引擎收下了这句话，但始终没有开口（onStart 没来，或后台合成报错）。
///
/// 典型是「voice 声称离线可用、实际要走网络」：Google TTS 的
/// `ko-KR-language` 映射到 `ko-kr-x-ism-server`，离线合成失败只打系统日志，
/// 不抛给调用方。点词发音必须把它翻成可见提示，否则就是「点了没声音」。
class TTSPlaybackException extends TTSException {
  TTSPlaybackException(super.message);
}
