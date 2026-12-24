import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:ffmpeg_kit_flutter_new/statistics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../providers/lotus_playback_provider.dart';
import 'lotus_youtube_headless_resolver.dart';

enum LotusYouTubeDownloadPhase {
  idle,
  resolving,
  downloading,
  converting,
  saving,
  completed,
  cancelled,
  failed,
}

class LotusYouTubeStreamCandidate {
  final String url;
  final String containerExt;
  final int bitrateBps;
  final int totalBytes;
  final bool isMuxed;
  final String userAgent;
  final Map<String, String> headers;
  final String sourceClient;

  const LotusYouTubeStreamCandidate({
    required this.url,
    required this.containerExt,
    required this.bitrateBps,
    required this.totalBytes,
    required this.isMuxed,
    required this.userAgent,
    this.headers = const <String, String>{},
    required this.sourceClient,
  });
}

class LotusYouTubeAudioOption {
  final int bitrateKbps;
  final int estimatedBytes;

  const LotusYouTubeAudioOption({
    required this.bitrateKbps,
    required this.estimatedBytes,
  });

  String get label => '$bitrateKbps kbps MP3';
  String get subtitle =>
      'High-compat ID3 MP3 • ${_formatBytes(estimatedBytes)}';
}

class LotusYouTubeStreamBundle {
  final String videoId;
  final String title;
  final String author;
  final Duration duration;
  final String thumbnailUrl;
  final List<LotusYouTubeStreamCandidate> candidateStreams;
  final List<LotusYouTubeAudioOption> audioOptions;

  const LotusYouTubeStreamBundle({
    required this.videoId,
    required this.title,
    required this.author,
    required this.duration,
    required this.thumbnailUrl,
    required this.candidateStreams,
    required this.audioOptions,
  });
}

class LotusYouTubeDownloadState {
  final LotusYouTubeDownloadPhase phase;
  final String title;
  final String qualityLabel;
  final double progress;
  final String statusText;
  final String? savedPath;
  final String? errorMessage;

  const LotusYouTubeDownloadState({
    this.phase = LotusYouTubeDownloadPhase.idle,
    this.title = '',
    this.qualityLabel = '',
    this.progress = 0.0,
    this.statusText = '',
    this.savedPath,
    this.errorMessage,
  });

  bool get isActive =>
      phase == LotusYouTubeDownloadPhase.resolving ||
      phase == LotusYouTubeDownloadPhase.downloading ||
      phase == LotusYouTubeDownloadPhase.converting ||
      phase == LotusYouTubeDownloadPhase.saving;

  LotusYouTubeDownloadState copyWith({
    LotusYouTubeDownloadPhase? phase,
    String? title,
    String? qualityLabel,
    double? progress,
    String? statusText,
    String? savedPath,
    String? errorMessage,
  }) {
    return LotusYouTubeDownloadState(
      phase: phase ?? this.phase,
      title: title ?? this.title,
      qualityLabel: qualityLabel ?? this.qualityLabel,
      progress: progress ?? this.progress,
      statusText: statusText ?? this.statusText,
      savedPath: savedPath ?? this.savedPath,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return 'Unknown size';
  const int kb = 1024;
  const int mb = 1024 * 1024;
  const int gb = 1024 * 1024 * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
  return '${(bytes / kb).round()} KB';
}

typedef LotusWebViewStreamFetcher = Future<bool> Function({
  required String url,
  required File destination,
  required int expectedBytes,
  required void Function(double fraction) onProgress,
  required bool Function() isCancelled,
});

class LotusYouTubeService {
  static final LotusYouTubeService instance = LotusYouTubeService._();
  LotusYouTubeService._();

  LotusWebViewStreamFetcher? webViewFetchDownloader;

  /// Writes diagnostic traces to both Flutter logs and Android `Log.e` so
  /// error details remain visible in `adb logcat` on WARN/ERROR-filtered phones.
  static void logDiagnostic(String message) {
    debugPrint(message);
    unawaited(
      _storageChannel.invokeMethod<dynamic>('logError', <String, String>{
        'tag': 'LOTUS_403',
        'message': message,
      }).catchError((_) => null),
    );
  }

  static const MethodChannel _storageChannel =
      MethodChannel('com.souljalazian.lotus_player/youtube_storage');

  static const String musicOutputDirectory =
      '/storage/emulated/0/Download/Lotus Player/music';

  static final RegExp _shortsRegex = RegExp(
    r'youtube(?:-nocookie)?\..+?/shorts/([A-Za-z0-9_-]{11})(?:[/?&#]|$)',
    caseSensitive: false,
  );
  static final RegExp _liveRegex = RegExp(
    r'youtube(?:-nocookie)?\..+?/live/([A-Za-z0-9_-]{11})(?:[/?&#]|$)',
    caseSensitive: false,
  );
  static final RegExp _watchParamRegex = RegExp(
    r'[?&]v=([A-Za-z0-9_-]{11})(?:[&#]|$)',
    caseSensitive: false,
  );
  static final RegExp _shortLinkRegex = RegExp(
    r'youtu\.be/([A-Za-z0-9_-]{11})(?:[/?&#]|$)',
    caseSensitive: false,
  );
  static final RegExp _embedRegex = RegExp(
    r'youtube(?:-nocookie)?\..+?/embed/([A-Za-z0-9_-]{11})(?:[/?&#]|$)',
    caseSensitive: false,
  );
  static final RegExp _invalidFilenameChars = RegExp(r'[/\\:*?"<>|\x00-\x1F]');

  final ValueNotifier<LotusYouTubeDownloadState> downloadStateNotifier =
      ValueNotifier<LotusYouTubeDownloadState>(const LotusYouTubeDownloadState());

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 25),
      receiveTimeout: const Duration(minutes: 5),
      followRedirects: true,
      headers: const <String, String>{
        'User-Agent':
            'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
      },
    ),
  );

  CancelToken? _activeCancelToken;
  int? _activeFfmpegSessionId;
  bool _cancelRequested = false;
  String? _cachedVisitorData;
  String? lastFailedVideoId;
  LotusYouTubeStreamBundle? _lastBundle;
  LotusYouTubeAudioOption? _lastOption;
  final Map<String, List<LotusYouTubeStreamCandidate>> _liveCapturedStreams =
      <String, List<LotusYouTubeStreamCandidate>>{};

  static const String _explodeUserAgent =
      'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip';

  /// Records a live playback URL intercepted from the in-app Chromium WebView
  /// (which already carries a browser-minted PO token and deciphered signature).
  Future<void> registerLiveWebViewStream({
    required String videoId,
    required String rawUrl,
    required String userAgent,
    bool isMuxed = false,
    Map<String, String>? nativeHeaders,
  }) async {
    if (videoId.isEmpty || rawUrl.isEmpty) return;
    final Uri? parsed = Uri.tryParse(rawUrl);
    if (parsed == null || !parsed.host.contains('googlevideo.com')) return;
    if (parsed.queryParameters.containsKey('sabr')) return;

    // Strip chunk range/sequencing query params so downloads stream cleanly from byte 0.
    final Map<String, String> qp = Map<String, String>.from(parsed.queryParameters);
    qp.remove('range');
    qp.remove('rn');
    qp.remove('rbuf');
    final String cleanUrl = parsed.replace(queryParameters: qp).toString();

    final String mime = (qp['mime'] ?? '').toLowerCase();
    final bool hasPot =
        qp.containsKey('pot') && (qp['pot'] ?? '').isNotEmpty;
    final String clientName = (qp['c'] ?? '').toUpperCase();
    final bool looksAudio =
        mime.startsWith('audio/') || qp['itag'] == '18' || isMuxed;
    if (!looksAudio) {
      if (kDebugMode) {
        debugPrint(
            '[LotusYT] capture skip non-audio c=$clientName itag=${qp['itag']} mime=$mime');
      }
      return;
    }
    if (kDebugMode) {
      debugPrint(
          '[LotusYT] capture store videoId=$videoId c=$clientName pot=$hasPot itag=${qp['itag']} mime=$mime clen=${qp['clen']}');
    }

    final Map<String, String> safeHeaders = _sanitizeBrowserCdnHeaders(
      nativeHeaders,
      defaultOrigin: 'https://m.youtube.com',
    );
    final int cl = int.tryParse(qp['clen'] ?? '') ?? 0;
    final String ext = mime.contains('webm')
        ? 'webm'
        : (mime.contains('audio/mp4') ? 'm4a' : 'mp4');

    final List<LotusYouTubeStreamCandidate> bucket =
        _liveCapturedStreams.putIfAbsent(
      videoId,
      () => <LotusYouTubeStreamCandidate>[],
    );
    bucket.removeWhere((LotusYouTubeStreamCandidate c) => c.url == cleanUrl);
    bucket.insert(
      0,
      LotusYouTubeStreamCandidate(
        url: cleanUrl,
        containerExt: ext,
        bitrateBps: isMuxed ? 128000 : 160000,
        totalBytes: cl,
        isMuxed: isMuxed || qp['itag'] == '18',
        userAgent: userAgent,
        headers: safeHeaders,
        sourceClient: 'WEBVIEW_LIVE',
      ),
    );
    if (bucket.length > 6) {
      bucket.removeRange(6, bucket.length);
    }
  }

  /// Returns true when [rawUrl] points to the YouTube Shorts feed or a Short video.
  static bool isShortsUrl(String? rawUrl) {
    if (rawUrl == null) return false;
    final String url = rawUrl.trim();
    if (url.isEmpty) return false;
    final Uri? uri = Uri.tryParse(url);
    if (uri != null) {
      final String path = uri.path.toLowerCase();
      if (path == '/shorts' || path.startsWith('/shorts/')) {
        return true;
      }
    }
    return _shortsRegex.hasMatch(url);
  }

  /// Extracts a valid 11-character YouTube video ID from watch, shorts, live, embed, or youtu.be URLs.
  static String? extractVideoId(String? rawUrl) {
    if (rawUrl == null) return null;
    final String url = rawUrl.trim();
    if (url.isEmpty) return null;

    final List<RegExp> patterns = <RegExp>[
      _watchParamRegex,
      _shortsRegex,
      _shortLinkRegex,
      _liveRegex,
      _embedRegex,
    ];
    for (final RegExp pattern in patterns) {
      final Match? match = pattern.firstMatch(url);
      final String? candidate = match?.group(1);
      if (candidate != null && VideoId.validateVideoId(candidate)) {
        return candidate;
      }
    }
    return VideoId.parseVideoId(url);
  }

  /// Sanitizes a YouTube video title into a safe Android filename.
  static String sanitizeFileName(String rawTitle) {
    String cleaned = rawTitle.replaceAll(_invalidFilenameChars, ' ').trim();
    cleaned = cleaned.replaceAll(RegExp(r'\s+'), ' ');
    cleaned = cleaned.replaceAll(RegExp(r'^\.+|\.+$'), '').trim();
    if (cleaned.length > 110) {
      cleaned = cleaned.substring(0, 110).trim();
    }
    return cleaned.isEmpty ? 'Lotus_YouTube_Media' : cleaned;
  }

  Future<void> ensureLotusFoldersExist() async {
    if (!Platform.isAndroid) return;
    try {
      await _storageChannel.invokeMethod<dynamic>('ensureLotusFolders');
    } catch (e) {
      debugPrint('LotusYouTubeService ensureLotusFolders failed: $e');
    }
  }

  Future<bool> _ensureLegacyStoragePermissionIfNeeded() async {
    if (!Platform.isAndroid) return true;
    try {
      // On Android 10+ (API 29+), MediaStore.Downloads saves files without WRITE_EXTERNAL_STORAGE.
      // Check/request Permission.storage harmlessly if denied on older APIs.
      final PermissionStatus storageStatus = await Permission.storage.status;
      if (storageStatus.isGranted) return true;
      final PermissionStatus audioStatus = await Permission.audio.status;
      if (audioStatus.isGranted) {
        // On Android 13+, READ_MEDIA_AUDIO is used; MediaStore.Downloads handles writes natively.
        return true;
      }
      final PermissionStatus requested = await Permission.storage.request();
      return requested.isGranted || await Permission.audio.isGranted;
    } catch (_) {
      return true;
    }
  }

  Future<Map<String, String>> _buildVrAuthHeadersIfSignedIn({
    String origin = 'https://www.youtube.com',
  }) async {
    if (InAppWebViewPlatform.instance == null) return const <String, String>{};
    try {
      final CookieManager cm = CookieManager.instance();
      final Map<String, String> cookieMap = <String, String>{};
      for (final String url in const <String>[
        'https://www.youtube.com',
        'https://m.youtube.com',
      ]) {
        final List<Cookie> list = await cm.getCookies(url: WebUri(url));
        for (final Cookie c in list) {
          final String val = c.value?.toString() ?? '';
          if (c.name.isNotEmpty && val.isNotEmpty) {
            cookieMap[c.name] = val;
          }
        }
      }
      final String? sapisid = cookieMap['SAPISID'] ??
          cookieMap['__Secure-3PAPISID'] ??
          cookieMap['__Secure-1PAPISID'];
      final bool hasSession = cookieMap.containsKey('SID') ||
          cookieMap.containsKey('__Secure-3PSID');
      if (sapisid == null || sapisid.isEmpty || !hasSession) {
        return const <String, String>{};
      }

      final String cookieHeader = cookieMap.entries
          .map((MapEntry<String, String> e) => '${e.key}=${e.value}')
          .join('; ');
      final int ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final String digest =
          sha1.convert(utf8.encode('$ts $sapisid $origin')).toString();
      return <String, String>{
        'Cookie': cookieHeader,
        'Authorization': 'SAPISIDHASH ${ts}_$digest',
        'Origin': origin,
        'X-Origin': origin,
        'X-Goog-AuthUser': '0',
      };
    } catch (_) {
      return const <String, String>{};
    }
  }

  /// True when the WebView holds a signed-in YouTube session (SID/SAPISID).
  Future<bool> hasSignedInSession() async =>
      (await _buildVrAuthHeadersIfSignedIn()).isNotEmpty;

  /// True when a browser-minted (PO-token bearing) stream was already captured
  /// for this video during in-WebView playback.
  bool hasLiveCapturedStream(String videoId) =>
      (_liveCapturedStreams[videoId]?.isNotEmpty ?? false);

  /// Records a stream intercepted natively by the Android WebView
  /// `shouldInterceptRequest` hook (covers fetches issued from service workers
  /// and MSE pipelines that the JavaScript hooks cannot observe).
  Future<void> registerNativeCapturedStream({
    required String videoId,
    required String rawUrl,
    required String userAgent,
    Map<String, String>? headers,
    bool isMuxed = false,
  }) async {
    await registerLiveWebViewStream(
      videoId: videoId,
      rawUrl: rawUrl,
      userAgent: userAgent,
      isMuxed: isMuxed,
      nativeHeaders: headers,
    );
  }

  /// True when a previous MP3 download can be retried with the same options.
  bool hasLastDownload() => _lastBundle != null && _lastOption != null;

  /// Re-runs the most recent MP3 download request with freshly resolved streams
  /// (so newly signed-in WebView cookies and fresh URLs take effect on Retry).
  Future<void> retryLastDownload() async {
    logDiagnostic('LOTUS_403_RETRY_START');
    final LotusYouTubeStreamBundle? bundle = _lastBundle;
    final LotusYouTubeAudioOption? option = _lastOption;
    if (bundle == null || option == null) return;
    if (downloadStateNotifier.value.isActive) return;

    _cancelRequested = false;
    _updateState(
      LotusYouTubeDownloadState(
        phase: LotusYouTubeDownloadPhase.resolving,
        title: bundle.title,
        qualityLabel: '${option.bitrateKbps} kbps MP3',
        progress: 0.04,
        statusText: 'Retrying — refreshing audio source...',
      ),
    );

    LotusYouTubeStreamBundle targetBundle = bundle;
    try {
      targetBundle = await fetchStreamBundle(bundle.videoId);
    } catch (e, stack) {
      logDiagnostic('LOTUS_403_ERROR: $e');
      logDiagnostic('LOTUS_403_STACK: $stack');
      // Fall back to the cached bundle if metadata refresh itself fails transiently.
    }

    if (_cancelRequested) return;
    await downloadMp3(
      bundle: targetBundle,
      option: option,
      allowDuringResolving: true,
    );
  }

  /// Keeps only CDN-safe headers (`Origin`, `Referer`, client-hints); never leaks
  /// `.youtube.com` `Cookie` or `SAPISIDHASH` `Authorization` onto `googlevideo.com`.
  Map<String, String> _sanitizeBrowserCdnHeaders(
    Map<String, String>? raw, {
    required String defaultOrigin,
  }) {
    final Map<String, String> out = <String, String>{
      'Origin': defaultOrigin,
      'Referer': '$defaultOrigin/',
    };
    if (raw == null || raw.isEmpty) return out;
    for (final MapEntry<String, String> entry in raw.entries) {
      final String lower = entry.key.toLowerCase();
      if (lower == 'cookie' ||
          lower == 'authorization' ||
          lower == 'range' ||
          lower == 'host' ||
          lower == 'content-length' ||
          lower == 'x-origin' ||
          lower == 'x-goog-authuser' ||
          lower == 'user-agent') {
        continue;
      }
      if (entry.value.isNotEmpty) {
        out[entry.key] = entry.value;
      }
    }
    return out;
  }

  /// Builds clean CDN headers matched to the source client identity.
  Map<String, String> _buildMediaRequestHeaders({
    required String sourceClient,
    required String userAgent,
    Map<String, String> extraHeaders = const <String, String>{},
  }) {
    if (sourceClient == 'WEBVIEW_LIVE' ||
        sourceClient == 'MWEB' ||
        sourceClient == 'TVHTML5') {
      final String defaultOrigin = sourceClient == 'TVHTML5'
          ? 'https://www.youtube.com'
          : 'https://m.youtube.com';
      return <String, String>{
        'User-Agent': userAgent,
        ..._sanitizeBrowserCdnHeaders(extraHeaders, defaultOrigin: defaultOrigin),
      };
    }
    // Native Innertube clients (ANDROID_VR, ANDROID_SDKLESS, IOS, ANDROID_MUSIC)
    // require matching client User-Agent only; injecting web Origin/Cookie/SAPISIDHASH
    // triggers HTTP 403 on googlevideo.com.
    return <String, String>{
      'User-Agent': userAgent,
    };
  }

  Future<String?> _getVisitorData() async {
    if (_cachedVisitorData != null && _cachedVisitorData!.isNotEmpty) {
      return _cachedVisitorData;
    }
    try {
      final Response<dynamic> resp = await _dio
          .get<dynamic>(
            'https://www.youtube.com/sw.js_data',
            options: Options(
              responseType: ResponseType.plain,
              headers: const <String, String>{
                'User-Agent':
                    'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
                'Content-Type': 'application/json',
              },
            ),
          )
          .timeout(const Duration(seconds: 6));
      String body = resp.data?.toString() ?? '';
      if (body.startsWith(")]}'")) {
        body = body.substring(4);
      }
      final dynamic parsed = jsonDecode(body);
      if (parsed is List &&
          parsed.isNotEmpty &&
          parsed[0] is List &&
          (parsed[0] as List).length > 2) {
        final dynamic v = parsed[0][2][0][0][13];
        if (v is String && v.isNotEmpty) {
          _cachedVisitorData = v;
          return v;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<
      ({
        List<LotusYouTubeStreamCandidate> candidates,
        String title,
        String author,
        Duration duration,
        String thumbnailUrl,
        String? lastPlayabilityReason,
      })> _fetchDirectInnertubeStreams(String videoId) async {
    final Map<String, String> tvAuthHeaders =
        await _buildVrAuthHeadersIfSignedIn(origin: 'https://www.youtube.com');
    final Map<String, String> mwebAuthHeaders =
        await _buildVrAuthHeadersIfSignedIn(origin: 'https://m.youtube.com');
    final String? visitorData = await _getVisitorData();

    const YoutubeApiClient androidVr160 = YoutubeApiClient(
      <String, dynamic>{
        'context': <String, dynamic>{
          'client': <String, dynamic>{
            'clientName': 'ANDROID_VR',
            'clientVersion': '1.60.19',
            'deviceMake': 'Oculus',
            'deviceModel': 'Quest 3',
            'osVersion': '12L',
            'osName': 'Android',
            'androidSdkVersion': '32',
            'userAgent':
                'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
            'hl': 'en',
            'timeZone': 'UTC',
            'gl': 'US',
            'utcOffsetMinutes': 0,
          },
        },
      },
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
    );

    final List<({String name, YoutubeApiClient client, String? defaultUa, Map<String, String> extraHeaders})>
        clientsToQuery = <({
      String name,
      YoutubeApiClient client,
      String? defaultUa,
      Map<String, String> extraHeaders,
    })>[
      (
        name: 'ANDROID_VR',
        client: androidVr160,
        defaultUa:
            'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
        extraHeaders: const <String, String>{},
      ),
      (
        name: 'ANDROID_VR',
        client: YoutubeApiClient.androidVr,
        defaultUa:
            'com.google.android.apps.youtube.vr.oculus/1.56.21 (Linux; U; Android 12; Quest 3) gzip',
        extraHeaders: const <String, String>{},
      ),
      if (tvAuthHeaders.isNotEmpty)
        (
          name: 'TVHTML5',
          client: YoutubeApiClient.tv,
          defaultUa:
              'Mozilla/5.0 (SMART-TV; LINUX; Tizen 7.0) AppleWebKit/537.36 (KHTML, like Gecko) 94.0.4606.31/7.0 TV Safari/537.36',
          extraHeaders: tvAuthHeaders,
        ),
      (
        name: 'ANDROID_SDKLESS',
        client: YoutubeApiClient.androidSdkless,
        defaultUa: null,
        extraHeaders: const <String, String>{},
      ),
      (
        name: 'ANDROID_MUSIC',
        client: YoutubeApiClient.androidMusic,
        defaultUa: null,
        extraHeaders: const <String, String>{},
      ),
      (
        name: 'IOS',
        client: YoutubeApiClient.ios,
        defaultUa: null,
        extraHeaders: const <String, String>{},
      ),
      (
        name: 'MWEB',
        client: YoutubeApiClient.mweb,
        defaultUa:
            'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
        extraHeaders: mwebAuthHeaders,
      ),
      (
        name: 'ANDROID',
        client: YoutubeApiClient.android,
        defaultUa: null,
        extraHeaders: const <String, String>{},
      ),
    ];

    final List<LotusYouTubeStreamCandidate> found =
        <LotusYouTubeStreamCandidate>[];
    final Set<String> seenUrls = <String>{};
    String title = '';
    String author = '';
    Duration duration = Duration.zero;
    String thumbUrl = '';
    String? lastReason;

    for (final entry in clientsToQuery) {
      try {
        final Map<String, dynamic> payload = jsonDecode(
          jsonEncode(entry.client.payload),
        ) as Map<String, dynamic>;
        final Map<String, dynamic> clientCtx =
            (payload['context'] as Map<String, dynamic>)['client']
                as Map<String, dynamic>;
        if ((entry.name == 'IOS' ||
                entry.name == 'ANDROID_VR' ||
                entry.name == 'MWEB') &&
            visitorData != null &&
            visitorData.isNotEmpty) {
          clientCtx['visitorData'] = visitorData;
        }

        final String ua = (clientCtx['userAgent'] as String?) ??
            entry.defaultUa ??
            _explodeUserAgent;
        final Map<String, String> reqHeaders = <String, String>{
          'User-Agent': ua,
          'Content-Type': 'application/json',
          'X-Youtube-Client-Name': '${clientCtx['clientName']}',
          'X-Youtube-Client-Version': '${clientCtx['clientVersion']}',
          'Origin': entry.name == 'MWEB'
              ? 'https://m.youtube.com'
              : 'https://www.youtube.com',
          ...entry.extraHeaders,
        };

        final Response<dynamic> resp = await _dio
            .post<dynamic>(
              entry.client.apiUrl,
              data: <String, dynamic>{...payload, 'videoId': videoId},
              options: Options(headers: reqHeaders),
            )
            .timeout(const Duration(seconds: 9));

        final dynamic raw = resp.data;
        final Map<String, dynamic>? json = raw is Map<String, dynamic>
            ? raw
            : (raw is String
                ? jsonDecode(raw) as Map<String, dynamic>?
                : null);
        if (json == null) continue;

        final Map<String, dynamic>? vd =
            json['videoDetails'] as Map<String, dynamic>?;
        if (vd != null) {
          title = title.isNotEmpty
              ? title
              : (vd['title']?.toString().trim() ?? '');
          author = author.isNotEmpty
              ? author
              : (vd['author']?.toString().trim() ?? '');
          if (duration == Duration.zero) {
            final int secs =
                int.tryParse(vd['lengthSeconds']?.toString() ?? '') ?? 0;
            if (secs > 0) duration = Duration(seconds: secs);
          }
          if (thumbUrl.isEmpty) {
            final List<dynamic>? thumbs =
                (vd['thumbnail'] as Map<String, dynamic>?)?['thumbnails']
                    as List<dynamic>?;
            if (thumbs != null && thumbs.isNotEmpty) {
              thumbUrl =
                  (thumbs.last as Map<String, dynamic>)['url']?.toString() ??
                      '';
            }
          }
        }

        final Map<String, dynamic>? ps =
            json['playabilityStatus'] as Map<String, dynamic>?;
        final String status = ps?['status']?.toString() ?? '';
        if (status != 'OK') {
          lastReason = ps?['reason']?.toString() ?? status;
          if (kDebugMode) {
            debugPrint(
                '[LotusYT] client ${entry.name} playability=$status reason=$lastReason');
          }
          continue;
        }

        final Map<String, dynamic>? sd =
            json['streamingData'] as Map<String, dynamic>?;
        if (sd == null) continue;

        void collectFromList(List<dynamic>? items, {required bool isMuxed}) {
          if (items == null) return;
          for (final dynamic item in items) {
            if (item is! Map<String, dynamic>) continue;
            final String streamUrl = item['url']?.toString() ?? '';
            if (streamUrl.isEmpty) continue;
            final String mime =
                (item['mimeType']?.toString() ?? '').toLowerCase();
            if (!isMuxed && !mime.startsWith('audio/')) continue;
            if (!seenUrls.add(streamUrl)) continue;

            final int bps =
                int.tryParse(item['averageBitrate']?.toString() ?? '') ??
                    int.tryParse(item['bitrate']?.toString() ?? '') ??
                    128000;
            final int cl =
                int.tryParse(item['contentLength']?.toString() ?? '') ?? 0;
            final String ext = isMuxed
                ? (mime.contains('webm') ? 'webm' : 'mp4')
                : (mime.contains('mp4') ? 'm4a' : 'webm');

            found.add(
              LotusYouTubeStreamCandidate(
                url: streamUrl,
                containerExt: ext,
                bitrateBps: bps,
                totalBytes: cl,
                isMuxed: isMuxed,
                userAgent: ua,
                headers: entry.extraHeaders,
                sourceClient: entry.name,
              ),
            );
          }
        }

        collectFromList(sd['formats'] as List<dynamic>?, isMuxed: true);
        collectFromList(
          sd['adaptiveFormats'] as List<dynamic>?,
          isMuxed: false,
        );

        if (kDebugMode) {
          debugPrint(
              '[LotusYT] client ${entry.name} OK streams=${found.length} muxed=${found.where((c) => c.isMuxed).length}');
        }

        // Stop early once we already have a progressive muxed stream.
        if (found.any((LotusYouTubeStreamCandidate c) => c.isMuxed)) {
          break;
        }
      } catch (e) {
        lastReason = e.toString();
      }
    }

    return (
      candidates: found,
      title: title,
      author: author,
      duration: duration,
      thumbnailUrl: thumbUrl,
      lastPlayabilityReason: lastReason,
    );
  }

  Future<({String title, String author, String thumbnailUrl})>
      _fetchOEmbedMetadata(String videoId) async {
    final String defaultThumb = 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg';
    try {
      final Response<dynamic> resp = await _dio
          .get<dynamic>(
            'https://www.youtube.com/oembed',
            queryParameters: <String, dynamic>{
              'url': 'https://www.youtube.com/watch?v=$videoId',
              'format': 'json',
            },
          )
          .timeout(const Duration(seconds: 6));
      final dynamic raw = resp.data;
      final Map<String, dynamic>? map = raw is Map<String, dynamic>
          ? raw
          : (raw is String ? jsonDecode(raw) as Map<String, dynamic>? : null);
      if (map != null) {
        final String title = map['title']?.toString().trim() ?? '';
        final String author = map['author_name']?.toString().trim() ?? '';
        final String thumb = map['thumbnail_url']?.toString().trim() ?? '';
        return (
          title: title.isNotEmpty ? title : 'YouTube Track',
          author: author.isNotEmpty ? author : 'YouTube',
          thumbnailUrl: thumb.isNotEmpty ? thumb : defaultThumb,
        );
      }
    } catch (_) {}
    return (
      title: 'YouTube Track',
      author: 'YouTube',
      thumbnailUrl: defaultThumb,
    );
  }

  List<LotusYouTubeStreamCandidate> _prioritizeCandidates(
    String videoId,
    List<LotusYouTubeStreamCandidate> innertubeCandidates,
  ) {
    final List<LotusYouTubeStreamCandidate> combined =
        <LotusYouTubeStreamCandidate>[
      ...?_liveCapturedStreams[videoId],
      ...innertubeCandidates,
    ];

    int rank(LotusYouTubeStreamCandidate c) {
      if (c.sourceClient == 'WEBVIEW_LIVE') return 500;
      if (c.sourceClient == 'ANDROID_VR') return 400 + (c.isMuxed ? 20 : 10);
      if (c.isMuxed) return 300;
      if (c.containerExt == 'm4a') return 200;
      return 100;
    }

    combined.sort((LotusYouTubeStreamCandidate a, LotusYouTubeStreamCandidate b) {
      final int rankDiff = rank(b).compareTo(rank(a));
      if (rankDiff != 0) return rankDiff;
      return b.bitrateBps.compareTo(a.bitrateBps);
    });

    final Set<String> seen = <String>{};
    return combined
        .where((LotusYouTubeStreamCandidate c) => seen.add(c.url))
        .toList(growable: false);
  }

  Future<LotusYouTubeStreamBundle> fetchStreamBundle(String videoId) async {
    final direct = await _fetchDirectInnertubeStreams(videoId);
    final List<LotusYouTubeStreamCandidate> orderedCandidates =
        _prioritizeCandidates(videoId, direct.candidates);

    String title = direct.title;
    String author = direct.author;
    Duration duration = direct.duration;
    String thumb = direct.thumbnailUrl;

    if (orderedCandidates.isEmpty) {
      // Fallback to default youtube_explode_dart metadata + manifest if direct Innertube failed.
      final YoutubeExplode yt = YoutubeExplode();
      try {
        final StreamManifest manifest = await yt.videos.streamsClient
            .getManifest(videoId)
            .timeout(const Duration(seconds: 12));
        final List<LotusYouTubeStreamCandidate> fallbackList =
            <LotusYouTubeStreamCandidate>[
          for (final MuxedStreamInfo mx in manifest.muxed.sortByBitrate())
            LotusYouTubeStreamCandidate(
              url: mx.url.toString(),
              containerExt: mx.container.name,
              bitrateBps: mx.bitrate.bitsPerSecond,
              totalBytes: mx.size.totalBytes,
              isMuxed: true,
              userAgent:
                  'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
              sourceClient: 'EXPLODE_FALLBACK',
            ),
          for (final AudioOnlyStreamInfo a in manifest.audioOnly.sortByBitrate())
            LotusYouTubeStreamCandidate(
              url: a.url.toString(),
              containerExt: a.container.name,
              bitrateBps: a.bitrate.bitsPerSecond,
              totalBytes: a.size.totalBytes,
              isMuxed: false,
              userAgent:
                  'com.google.android.youtube/20.10.38 (Linux; U; Android 11) gzip',
              sourceClient: 'EXPLODE_FALLBACK',
            ),
        ];
        if (fallbackList.isNotEmpty) {
          final List<LotusYouTubeStreamCandidate> merged =
              _prioritizeCandidates(videoId, fallbackList);
          if (title.isEmpty || author.isEmpty || thumb.isEmpty) {
            final fallbackMeta = await _fetchOEmbedMetadata(videoId);
            if (title.isEmpty) title = fallbackMeta.title;
            if (author.isEmpty) author = fallbackMeta.author;
            if (thumb.isEmpty) thumb = fallbackMeta.thumbnailUrl;
          }
          final int durationSecs =
              duration.inSeconds > 0 ? duration.inSeconds : 180;
          const List<int> bitrates = <int>[128, 192, 320];
          return LotusYouTubeStreamBundle(
            videoId: videoId,
            title: title,
            author: author,
            duration: duration,
            thumbnailUrl: thumb,
            candidateStreams: merged,
            audioOptions: bitrates
                .map(
                  (int kbps) => LotusYouTubeAudioOption(
                    bitrateKbps: kbps,
                    estimatedBytes: ((durationSecs * kbps * 1000) / 8).round(),
                  ),
                )
                .toList(growable: false),
          );
        }
      } catch (e) {
        if (direct.lastPlayabilityReason != null) {
          throw StateError(
            'Could not load audio streams (${direct.lastPlayabilityReason}).',
          );
        }
        rethrow;
      } finally {
        yt.close();
      }
      throw StateError(
        direct.lastPlayabilityReason != null
            ? 'No audio streams available (${direct.lastPlayabilityReason}).'
            : 'No audio streams available for this video.',
      );
    }

    if (title.isEmpty || author.isEmpty || thumb.isEmpty) {
      final fallbackMeta = await _fetchOEmbedMetadata(videoId);
      if (title.isEmpty) title = fallbackMeta.title;
      if (author.isEmpty) author = fallbackMeta.author;
      if (thumb.isEmpty) thumb = fallbackMeta.thumbnailUrl;
    }

    final int durationSecs =
        duration.inSeconds > 0 ? duration.inSeconds : 180;
    const List<int> bitrates = <int>[128, 192, 320];
    final List<LotusYouTubeAudioOption> audioOptions = bitrates
        .map(
          (int kbps) => LotusYouTubeAudioOption(
            bitrateKbps: kbps,
            estimatedBytes: ((durationSecs * kbps * 1000) / 8).round(),
          ),
        )
        .toList(growable: false);

    return LotusYouTubeStreamBundle(
      videoId: videoId,
      title: title,
      author: author,
      duration: duration,
      thumbnailUrl: thumb,
      candidateStreams: orderedCandidates,
      audioOptions: audioOptions,
    );
  }

  Future<void> cancelActiveDownload() async {
    _cancelRequested = true;
    try {
      _activeCancelToken?.cancel('Cancelled by user');
    } catch (_) {}
    final int? sessionId = _activeFfmpegSessionId;
    if (sessionId != null) {
      try {
        await FFmpegKit.cancel(sessionId);
      } catch (_) {}
    }
    _updateState(
      downloadStateNotifier.value.copyWith(
        phase: LotusYouTubeDownloadPhase.cancelled,
        statusText: 'Download cancelled',
      ),
    );
  }

  void dismissDownloadBanner() {
    if (!downloadStateNotifier.value.isActive) {
      downloadStateNotifier.value = const LotusYouTubeDownloadState();
    }
  }

  void _updateState(LotusYouTubeDownloadState state) {
    downloadStateNotifier.value = state;
  }

  Future<void> downloadMp3({
    required LotusYouTubeStreamBundle bundle,
    required LotusYouTubeAudioOption option,
    bool allowDuringResolving = false,
  }) async {
    final bool activeBlocked = allowDuringResolving
        ? (downloadStateNotifier.value.phase !=
                LotusYouTubeDownloadPhase.resolving &&
            downloadStateNotifier.value.isActive)
        : downloadStateNotifier.value.isActive;
    if (activeBlocked) {
      throw StateError('Another download is already in progress.');
    }
    await _ensureLegacyStoragePermissionIfNeeded();
    await ensureLotusFoldersExist();

    _cancelRequested = false;
    lastDownloadError = null;
    final Directory tempDir = await getTemporaryDirectory();
    final int stamp = DateTime.now().millisecondsSinceEpoch;
    final String baseName = sanitizeFileName(bundle.title);
    final List<File> downloadedTempFiles = <File>[];
    final File coverFile = File('${tempDir.path}/yt_cover_$stamp.jpg');
    final File mp3OutFile = File('${tempDir.path}/yt_out_$stamp.mp3');

    try {
      _updateState(
        LotusYouTubeDownloadState(
          phase: LotusYouTubeDownloadPhase.downloading,
          title: bundle.title,
          qualityLabel: '${option.bitrateKbps} kbps MP3',
          progress: 0.02,
          statusText: 'Downloading audio stream...',
        ),
      );

      final List<LotusYouTubeStreamCandidate> candidates =
          _prioritizeCandidates(bundle.videoId, bundle.candidateStreams);
      if (candidates.isEmpty) {
        throw StateError('No downloadable audio streams found for this video.');
      }

      lastFailedVideoId = bundle.videoId;
      _lastBundle = bundle;
      _lastOption = option;

      final bool signedIn = await hasSignedInSession();
      final int live =
          _liveCapturedStreams[bundle.videoId]?.length ?? 0;
      logDiagnostic(
          'LOTUS_403_START videoId=${bundle.videoId} signedIn=$signedIn liveCaptured=$live primary=${candidates.length}');

      ({File? file, bool blockedAny, DioException? last403}) primary =
          await _downloadFirstAvailable(
        candidates: candidates,
        tempDir: tempDir,
        stamp: stamp,
        downloadedTempFiles: downloadedTempFiles,
        onProgress: (double fraction) {
          _updateState(
            downloadStateNotifier.value.copyWith(
              progress: (fraction * 0.60).clamp(0.02, 0.60),
              statusText:
                  'Downloading audio (${(fraction * 100).round()}%)...',
            ),
          );
        },
      );
      File? sourceInputFile = primary.file;
      bool blockedAny = primary.blockedAny;

      // Anonymous manifest URLs frequently answer HTTP 403 (or a ~1.2 MB
      // truncation cap) even when the player API lists them. On blockage,
      // refresh the visitor identity and retry with alternate Innertube
      // clients plus the manifest fallback before surfacing the error.
      if (sourceInputFile == null && !_cancelRequested && blockedAny) {
        _cachedVisitorData = null;
        _updateState(
          downloadStateNotifier.value.copyWith(
            progress: 0.06,
            statusText: 'Retrying with an alternate audio source...',
          ),
        );
        final Set<String> triedUrls = candidates
            .map((LotusYouTubeStreamCandidate c) => c.url)
            .toSet();
        final List<LotusYouTubeStreamCandidate> fallbackCandidates =
            (await _collectFallbackCandidates(bundle.videoId))
                .where(
                    (LotusYouTubeStreamCandidate c) => !triedUrls.contains(c.url))
                .toList(growable: false);
        if (fallbackCandidates.isNotEmpty) {
          final ({File? file, bool blockedAny, DioException? last403}) fb =
              await _downloadFirstAvailable(
            candidates: fallbackCandidates,
            tempDir: tempDir,
            stamp: stamp,
            downloadedTempFiles: downloadedTempFiles,
            onProgress: (double fraction) {
              _updateState(
                downloadStateNotifier.value.copyWith(
                  progress: (0.08 + fraction * 0.52).clamp(0.02, 0.60),
                  statusText:
                      'Downloading audio (${(fraction * 100).round()}%)...',
                ),
              );
            },
          );
          sourceInputFile = fb.file;
          blockedAny = blockedAny || fb.blockedAny;
        }
      }

      // If Dio still received 403 on a passively captured browser stream, fetch
      // that URL directly through Chromium WebView's live network stack.
      if (sourceInputFile == null &&
          !_cancelRequested &&
          webViewFetchDownloader != null) {
        final List<LotusYouTubeStreamCandidate> liveCandidates =
            _liveCapturedStreams[bundle.videoId] ??
                const <LotusYouTubeStreamCandidate>[];
        for (int i = 0; i < liveCandidates.length && !_cancelRequested; i++) {
          final LotusYouTubeStreamCandidate cand = liveCandidates[i];
          final File wvFile = File(
              '${tempDir.path}/yt_wv_${stamp}_$i.${cand.containerExt}');
          downloadedTempFiles.add(wvFile);
          try {
            final bool ok = await webViewFetchDownloader!(
              url: cand.url,
              destination: wvFile,
              expectedBytes: cand.totalBytes,
              onProgress: (double fraction) {
                _updateState(
                  downloadStateNotifier.value.copyWith(
                    progress: (0.08 + fraction * 0.52).clamp(0.02, 0.60),
                    statusText:
                        'Downloading audio (${(fraction * 100).round()}%)...',
                  ),
                );
              },
              isCancelled: () => _cancelRequested,
            );
            if (ok && await wvFile.exists() && await wvFile.length() > 0) {
              final int len = await wvFile.length();
              if (cand.totalBytes <= 0 || len >= cand.totalBytes - 4096) {
                logDiagnostic('LOTUS_403_WV_FETCH_ACCEPTED len=$len');
                sourceInputFile = wvFile;
                break;
              }
              logDiagnostic(
                  'LOTUS_403_WV_FETCH_TRUNCATED len=$len total=${cand.totalBytes}');
            } else {
              logDiagnostic('LOTUS_403_WV_FETCH_FAILED ok=$ok');
            }
          } catch (e) {
            logDiagnostic('LOTUS_403_WV_FETCH_ERR: $e');
          }
          await _safeDeleteTempFiles(<File>[wvFile]);
        }
      }

      // Final Chromium fallback: resolve & stream via a temporary headless
      // WebView with MSE disabled (progressive `itag=18` with BotGuard `pot=`).
      if (sourceInputFile == null && !_cancelRequested && blockedAny) {
        logDiagnostic('LOTUS_403_HEADLESS_START videoId=${bundle.videoId}');
        _updateState(
          downloadStateNotifier.value.copyWith(
            progress: 0.08,
            statusText: 'Authorizing YouTube audio stream...',
          ),
        );
        final File headlessFile =
            File('${tempDir.path}/yt_hl_$stamp.mp4');
        downloadedTempFiles.add(headlessFile);
        final bool hlOk =
            await LotusYouTubeHeadlessDownloader.downloadViaHeadlessWebView(
          videoId: bundle.videoId,
          expectedDuration: bundle.duration,
          destination: headlessFile,
          onProgress: (double fraction) {
            _updateState(
              downloadStateNotifier.value.copyWith(
                progress: (0.10 + fraction * 0.50).clamp(0.02, 0.60),
                statusText:
                    'Downloading audio (${(fraction * 100).round()}%)...',
              ),
            );
          },
          isCancelled: () => _cancelRequested,
        );
        if (hlOk) {
          sourceInputFile = headlessFile;
        } else {
          await _safeDeleteTempFiles(<File>[headlessFile]);
        }
      }

      if (_cancelRequested) return;
      if (sourceInputFile == null) {
        final bool signedIn = await hasSignedInSession();
        final int liveCount =
            _liveCapturedStreams[bundle.videoId]?.length ?? 0;
        logDiagnostic(
            'LOTUS_403_GIVE_UP blockedAny=$blockedAny signedIn=$signedIn liveCaptured=$liveCount');
        if (blockedAny) {
          final String guidance = signedIn
              ? 'Play the video briefly inside the YouTube tab, then tap Retry.'
              : 'Sign in inside the YouTube tab or play the video briefly, then tap Retry.';
          throw StateError(
            'YouTube restricted full audio streaming (HTTP 403). $guidance',
          );
        }
        throw StateError('Unable to download a complete audio stream.');
      }

      bool hasCover = false;
      final List<String> coverCandidates = <String>[
        if (bundle.thumbnailUrl.isNotEmpty) bundle.thumbnailUrl,
        'https://i.ytimg.com/vi/${bundle.videoId}/hqdefault.jpg',
      ];
      for (final String thumbUrl in coverCandidates) {
        if (_cancelRequested) break;
        try {
          await _dio.download(
            thumbUrl,
            coverFile.path,
            cancelToken: _activeCancelToken,
          );
          hasCover = await coverFile.exists() && await coverFile.length() > 0;
          if (hasCover) break;
        } catch (_) {
          hasCover = false;
        }
      }

      if (_cancelRequested) return;

      _updateState(
        downloadStateNotifier.value.copyWith(
          phase: LotusYouTubeDownloadPhase.converting,
          progress: 0.62,
          statusText: 'Encoding ${option.bitrateKbps} kbps MP3...',
        ),
      );

      final List<String> args = <String>[
        '-y',
        '-i',
        sourceInputFile.path,
        if (hasCover) ...<String>['-i', coverFile.path],
        if (hasCover) ...<String>['-map', '0:a', '-map', '1:v'],
        '-c:a',
        'libmp3lame',
        '-b:a',
        '${option.bitrateKbps}k',
        '-ar',
        '44100',
        if (hasCover) ...<String>[
          '-c:v',
          'mjpeg',
          '-id3v2_version',
          '3',
          '-disposition:v:0',
          'attached_pic',
          '-metadata:s:v',
          'title=Album cover',
          '-metadata:s:v',
          'comment=Cover (front)',
        ] else
          '-vn',
        '-metadata',
        'title=${bundle.title}',
        '-metadata',
        'artist=${bundle.author}',
        '-metadata',
        'album=YouTube Downloads',
        mp3OutFile.path,
      ];

      bool encoded = await _runFfmpegWithProgress(
        args: args,
        durationMs: bundle.duration.inMilliseconds,
        progressStart: 0.62,
        progressSpan: 0.30,
        statusPrefix: 'Encoding ${option.bitrateKbps} kbps MP3',
      );

      // Fallback retry without cover art in case YouTube thumbnail uses WebP or unsupported APIC format.
      if (!encoded && !_cancelRequested && hasCover) {
        if (await mp3OutFile.exists()) {
          await mp3OutFile.delete();
        }
        final List<String> fallbackArgs = <String>[
          '-y',
          '-i',
          sourceInputFile.path,
          '-vn',
          '-c:a',
          'libmp3lame',
          '-b:a',
          '${option.bitrateKbps}k',
          '-ar',
          '44100',
          '-id3v2_version',
          '3',
          '-metadata',
          'title=${bundle.title}',
          '-metadata',
          'artist=${bundle.author}',
          '-metadata',
          'album=YouTube Downloads',
          mp3OutFile.path,
        ];
        encoded = await _runFfmpegWithProgress(
          args: fallbackArgs,
          durationMs: bundle.duration.inMilliseconds,
          progressStart: 0.62,
          progressSpan: 0.30,
          statusPrefix: 'Encoding ${option.bitrateKbps} kbps MP3',
        );
      }

      if (_cancelRequested) return;
      if (!encoded || !await mp3OutFile.exists()) {
        throw StateError('FFmpeg failed to encode MP3 file.');
      }

      _updateState(
        downloadStateNotifier.value.copyWith(
          phase: LotusYouTubeDownloadPhase.saving,
          progress: 0.94,
          statusText: 'Saving to Lotus Player/music...',
        ),
      );

      final Map<dynamic, dynamic>? saveResult =
          await _storageChannel.invokeMethod<Map<dynamic, dynamic>>(
        'saveToPublicDownloads',
        <String, dynamic>{
          'sourceFilePath': mp3OutFile.path,
          'fileName': '$baseName.mp3',
          'isAudio': true,
          'mimeType': 'audio/mpeg',
        },
      );

      if (saveResult == null || saveResult['success'] != true) {
        throw StateError('Could not save MP3 into Lotus Player/music');
      }

      final String savedPath =
          saveResult['savedPath']?.toString() ?? '$musicOutputDirectory/$baseName.mp3';

      // Refresh Lotus Player's library & Vault folders so new MP3s show up immediately.
      LotusPlaybackProvider.instance.requestLibraryRescan();

      _updateState(
        downloadStateNotifier.value.copyWith(
          phase: LotusYouTubeDownloadPhase.completed,
          progress: 1.0,
          statusText: 'Saved MP3 to Lotus Player/music',
          savedPath: savedPath,
        ),
      );
    } on DioException catch (e, stack) {
      if (_cancelRequested || e.type == DioExceptionType.cancel) {
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.cancelled,
            statusText: 'Download cancelled',
          ),
        );
      } else {
        logDiagnostic('LOTUS_403_ERROR: $e');
        logDiagnostic('LOTUS_403_STACK: $stack');
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.failed,
            statusText: 'Download failed',
            errorMessage: _friendlyDioError(e),
          ),
        );
      }
    } catch (e, stack) {
      if (_cancelRequested) {
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.cancelled,
            statusText: 'Download cancelled',
          ),
        );
      } else {
        logDiagnostic('LOTUS_403_ERROR: $e');
        logDiagnostic('LOTUS_403_STACK: $stack');
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.failed,
            statusText: 'MP3 download failed',
            errorMessage: e.toString(),
          ),
        );
      }
    } finally {
      _activeCancelToken = null;
      _activeFfmpegSessionId = null;
      await _safeDeleteTempFiles(
        <File>[...downloadedTempFiles, coverFile, mp3OutFile],
      );
    }
  }

  /// Tries candidates in order with byte-probing and chunked fallback.
  /// Returns the first usable complete file, plus a blockage flag (403 /
  /// truncated anonymous stream) so the caller can trigger the retry round.
  Object? lastDownloadError;

  Future<({File? file, bool blockedAny, DioException? last403})>
      _downloadFirstAvailable({
    required List<LotusYouTubeStreamCandidate> candidates,
    required Directory tempDir,
    required int stamp,
    required List<File> downloadedTempFiles,
    required void Function(double fraction) onProgress,
  }) async {
    DioException? last403;
    bool blockedAny = false;

    for (int i = 0; i < candidates.length; i++) {
      if (_cancelRequested) {
        return (file: null, blockedAny: blockedAny, last403: last403);
      }
      final LotusYouTubeStreamCandidate cand = candidates[i];
      final bool hasMoreFallbacks = i < candidates.length - 1;
      final bool tokenUrl = cand.url.contains('pot=') ||
          cand.sourceClient == 'WEBVIEW_LIVE';
      logDiagnostic(
          'LOTUS_403_TRY #$i client=${cand.sourceClient} muxed=${cand.isMuxed} ext=${cand.containerExt} bytes=${cand.totalBytes} pot=${cand.url.contains('pot=')}');

      // Probe near 1.5 MB + tail when fallbacks exist so we immediately skip
      // unauthenticated streams capped by YouTube around ~1.2 MB. Skip the
      // probe for browser-minted PO-token URLs (Range probes can be rejected
      // even when the real GET works).
      if (hasMoreFallbacks &&
          !tokenUrl &&
          cand.totalBytes > 1600000) {
        final int probeOffset =
            cand.totalBytes > 1650000 ? 1572864 : cand.totalBytes - 4096;
        final bool accessible = await _probeByteAccess(
          cand.url,
          offset: probeOffset,
          sourceClient: cand.sourceClient,
          userAgent: cand.userAgent,
          extraHeaders: cand.headers,
        );
        if (!accessible) {
          blockedAny = true;
          logDiagnostic('LOTUS_403_PROBE_BLOCKED #$i client=${cand.sourceClient}');
          continue;
        }
      }

      final File candFile =
          File('${tempDir.path}/yt_src_${stamp}_$i.${cand.containerExt}');
      downloadedTempFiles.add(candFile);

      try {
        await _downloadStreamToFile(
          streamUrl: cand.url,
          destination: candFile,
          totalHintBytes: cand.totalBytes,
          preferChunkedRange: !cand.isMuxed &&
              cand.sourceClient != 'WEBVIEW_LIVE',
          forceFullGet: cand.sourceClient == 'WEBVIEW_LIVE',
          sourceClient: cand.sourceClient,
          userAgent: cand.userAgent,
          extraHeaders: cand.headers,
          onProgress: onProgress,
        );
        if (await candFile.exists() && await candFile.length() > 0) {
          final int len = await candFile.length();
          // Server-capped anonymous streams finish well before the declared
          // size; drop the partial file and mark this source as blocked.
          if (cand.totalBytes > 0 && len < cand.totalBytes - 4096) {
            logDiagnostic(
                'LOTUS_403_TRUNCATED #$i client=${cand.sourceClient} len=$len total=${cand.totalBytes}');
            await _safeDeleteTempFiles(<File>[candFile]);
            blockedAny = true;
            continue;
          }
          logDiagnostic(
              'LOTUS_403_ACCEPTED #$i client=${cand.sourceClient} len=$len');
          return (file: candFile, blockedAny: blockedAny, last403: last403);
        }
      } on DioException catch (e) {
        await _safeDeleteTempFiles(<File>[candFile]);
        logDiagnostic(
            'LOTUS_403_DIO_ERR #$i client=${cand.sourceClient} status=${e.response?.statusCode} type=${e.type}');
        if (_cancelRequested) {
          return (file: null, blockedAny: blockedAny, last403: last403);
        }
        lastDownloadError ??= e;
        if (_isHttp403(e)) {
          last403 = e;
        }
        // A blocked/failed candidate must move on to the next source; a
        // transient 429/5xx on one URL must not abort the whole round.
        blockedAny = true;
        continue;
      } catch (e) {
        await _safeDeleteTempFiles(<File>[candFile]);
        lastDownloadError ??= e;
        blockedAny = true;
        logDiagnostic(
            'LOTUS_403_CAND_ERR #$i client=${cand.sourceClient}: $e');
        continue;
      }
    }
    return (file: null, blockedAny: blockedAny, last403: last403);
  }

  /// Alternate-source round used when primary manifest candidates are blocked
  /// (HTTP 403 / truncated): a refreshed direct Innertube query plus the
  /// youtube_explode_dart manifest under different client identities.
  Future<List<LotusYouTubeStreamCandidate>> _collectFallbackCandidates(
    String videoId,
  ) async {
    final List<LotusYouTubeStreamCandidate> out =
        <LotusYouTubeStreamCandidate>[];
    final Set<String> seen = <String>{};
    void add(LotusYouTubeStreamCandidate c) {
      if (c.url.isEmpty || !seen.add(c.url)) return;
      out.add(c);
    }

    // Reuse any browser-minted stream captured so far; it outranks every
    // anonymous manifest URL because it already carries a valid PO token.
    for (final LotusYouTubeStreamCandidate c
        in _liveCapturedStreams[videoId] ?? const <LotusYouTubeStreamCandidate>[]) {
      add(c);
    }

    try {
      final direct = await _fetchDirectInnertubeStreams(videoId);
      for (final LotusYouTubeStreamCandidate c in direct.candidates) {
        add(c);
      }
      logDiagnostic(
          'LOTUS_403_FALLBACK_DIRECT candidates=${direct.candidates.length}');
    } catch (e) {
      logDiagnostic('LOTUS_403_FALLBACK_DIRECT_ERR: $e');
    }

    try {
      final YoutubeExplode yt = YoutubeExplode();
      try {
        final StreamManifest manifest = await yt.videos.streamsClient
            .getManifest(videoId)
            .timeout(const Duration(seconds: 12));
        int explodeCount = 0;
        for (final MuxedStreamInfo mx in manifest.muxed.sortByBitrate()) {
          add(
            LotusYouTubeStreamCandidate(
              url: mx.url.toString(),
              containerExt: mx.container.name,
              bitrateBps: mx.bitrate.bitsPerSecond,
              totalBytes: mx.size.totalBytes,
              isMuxed: true,
              userAgent: _explodeUserAgent,
              sourceClient: 'EXPLODE_FALLBACK',
            ),
          );
          explodeCount++;
        }
        for (final AudioOnlyStreamInfo a
            in manifest.audioOnly.sortByBitrate()) {
          add(
            LotusYouTubeStreamCandidate(
              url: a.url.toString(),
              containerExt: a.container.name,
              bitrateBps: a.bitrate.bitsPerSecond,
              totalBytes: a.size.totalBytes,
              isMuxed: false,
              userAgent: _explodeUserAgent,
              sourceClient: 'EXPLODE_FALLBACK',
            ),
          );
          explodeCount++;
        }
        logDiagnostic('LOTUS_403_EXPLODE items=$explodeCount');
      } finally {
        yt.close();
      }
    } catch (e) {
      logDiagnostic('LOTUS_403_EXPLODE_ERR: $e');
    }

    out.sort((LotusYouTubeStreamCandidate a, LotusYouTubeStreamCandidate b) {
      int rankOf(LotusYouTubeStreamCandidate c) {
        if (c.sourceClient == 'WEBVIEW_LIVE') return 4;
        if (c.isMuxed) return 2;
        if (c.containerExt == 'm4a') return 1;
        return 0;
      }

      final int cmp = rankOf(b).compareTo(rankOf(a));
      if (cmp != 0) return cmp;
      return b.bitrateBps.compareTo(a.bitrateBps);
    });
    return out;
  }

  bool _isHttp403(DioException e) => e.response?.statusCode == 403;

  String _friendlyDioError(DioException e) {
    final int? status = e.response?.statusCode;
    if (status == 403) {
      return 'YouTube restricted this stream (HTTP 403). Sign in inside the '
          'YouTube tab or play the video briefly, then tap Retry.';
    }
    return e.message ?? 'Network error while downloading media';
  }

  Future<bool> _probeByteAccess(
    String streamUrl, {
    required int offset,
    required String sourceClient,
    required String userAgent,
    Map<String, String> extraHeaders = const <String, String>{},
  }) async {
    try {
      final Map<String, String> mediaHeaders = _buildMediaRequestHeaders(
        sourceClient: sourceClient,
        userAgent: userAgent,
        extraHeaders: extraHeaders,
      );
      final Response<List<int>> resp = await _dio.get<List<int>>(
        streamUrl,
        options: Options(
          responseType: ResponseType.bytes,
          headers: <String, String>{
            ...mediaHeaders,
            'Range': 'bytes=$offset-$offset',
          },
        ),
      );
      return resp.statusCode == 206 || resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> _downloadStreamToFile({
    required String streamUrl,
    required File destination,
    required int totalHintBytes,
    required bool preferChunkedRange,
    bool forceFullGet = false,
    required String sourceClient,
    required String userAgent,
    Map<String, String> extraHeaders = const <String, String>{},
    required void Function(double fraction) onProgress,
  }) async {
    final CancelToken cancelToken = CancelToken();
    _activeCancelToken = cancelToken;
    final Map<String, String> baseHeaders = _buildMediaRequestHeaders(
      sourceClient: sourceClient,
      userAgent: userAgent,
      extraHeaders: extraHeaders,
    );

    Future<void> fullGet() async {
      await _dio.download(
        streamUrl,
        destination.path,
        cancelToken: cancelToken,
        deleteOnError: true,
        options: Options(headers: baseHeaders),
        onReceiveProgress: (int received, int total) {
          final int effectiveTotal = total > 0 ? total : totalHintBytes;
          if (effectiveTotal > 0) {
            onProgress((received / effectiveTotal).clamp(0.0, 1.0));
          }
        },
      );
    }

    if (forceFullGet || !preferChunkedRange || totalHintBytes <= 0) {
      await fullGet();
      return;
    }

    const int chunkSize = 512 * 1024;
    final IOSink sink = destination.openWrite(mode: FileMode.writeOnly);
    int offset = 0;
    try {
      while (offset < totalHintBytes && !_cancelRequested) {
        final int end = (offset + chunkSize - 1) >= totalHintBytes
            ? totalHintBytes - 1
            : offset + chunkSize - 1;
        final Response<List<int>> resp = await _dio.get<List<int>>(
          streamUrl,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            headers: <String, String>{
              ...baseHeaders,
              'Range': 'bytes=$offset-$end',
            },
          ),
        );
        final List<int>? bytes = resp.data;
        if (bytes == null || bytes.isEmpty) break;
        sink.add(bytes);
        offset += bytes.length;
        onProgress((offset / totalHintBytes).clamp(0.0, 1.0));
      }
      await sink.flush();
    } on DioException catch (e) {
      await sink.close();
      // PO-token / browser-minted URLs sometimes reject Range but accept a
      // plain GET; fall back once instead of discarding the candidate.
      if (_isHttp403(e) && !_cancelRequested) {
        await fullGet();
        return;
      }
      rethrow;
    } finally {
      await sink.close();
    }
  }

  Future<bool> _runFfmpegWithProgress({
    required List<String> args,
    required int durationMs,
    required double progressStart,
    required double progressSpan,
    required String statusPrefix,
  }) async {
    final Completer<bool> completer = Completer<bool>();
    final FFmpegSession session = await FFmpegKit.executeWithArgumentsAsync(
      args,
      (FFmpegSession completedSession) async {
        final ReturnCode? code = await completedSession.getReturnCode();
        final bool ok = ReturnCode.isSuccess(code);
        if (!completer.isCompleted) {
          completer.complete(ok);
        }
      },
      null,
      (Statistics stats) {
        if (_cancelRequested || durationMs <= 0) return;
        final int timeMs = stats.getTime();
        if (timeMs > 0) {
          final double frac = (timeMs / durationMs).clamp(0.0, 1.0);
          _updateState(
            downloadStateNotifier.value.copyWith(
              progress: (progressStart + frac * progressSpan).clamp(0.0, 0.99),
              statusText: '$statusPrefix (${(frac * 100).round()}%)...',
            ),
          );
        }
      },
    );
    _activeFfmpegSessionId = session.getSessionId();
    return completer.future;
  }

  Future<void> _safeDeleteTempFiles(List<File> files) async {
    for (final File file in files) {
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }
}
