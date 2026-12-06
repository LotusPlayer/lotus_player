import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:ffmpeg_kit_flutter_new/statistics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import '../providers/lotus_playback_provider.dart';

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

class LotusYouTubeAudioOption {
  final int bitrateKbps;
  final StreamInfo sourceStream;
  final int estimatedBytes;

  const LotusYouTubeAudioOption({
    required this.bitrateKbps,
    required this.sourceStream,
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
  final StreamInfo bestAudioStream;
  final MuxedStreamInfo? bestMuxedStream;
  final List<LotusYouTubeAudioOption> audioOptions;

  const LotusYouTubeStreamBundle({
    required this.videoId,
    required this.title,
    required this.author,
    required this.duration,
    required this.thumbnailUrl,
    required this.bestAudioStream,
    this.bestMuxedStream,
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

class LotusYouTubeService {
  static final LotusYouTubeService instance = LotusYouTubeService._();
  LotusYouTubeService._();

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

  StreamInfo _selectBestAudioStream(StreamManifest manifest) {
    final List<AudioOnlyStreamInfo> allAudio =
        manifest.audioOnly.sortByBitrate();
    if (allAudio.isNotEmpty) {
      // Prefer MP4/M4A AAC when near top bitrate for wide Android & Media3 compatibility.
      final List<AudioOnlyStreamInfo> mp4Audio = allAudio
          .where((AudioOnlyStreamInfo s) => s.container == StreamContainer.mp4)
          .toList();
      if (mp4Audio.isNotEmpty) {
        final int topMp4 = mp4Audio.first.bitrate.bitsPerSecond;
        final int topAny = allAudio.first.bitrate.bitsPerSecond;
        if (topMp4 >= (topAny * 0.72)) {
          return mp4Audio.first;
        }
      }
      return allAudio.first;
    }

    if (manifest.muxed.isNotEmpty) {
      return manifest.muxed.sortByBitrate().first;
    }
    throw StateError('No audio streams available for this video.');
  }

  Future<Video?> _fetchVideoMetadataSafe(
    YoutubeExplode yt,
    String videoId,
  ) async {
    try {
      return await yt.videos.get(videoId).timeout(const Duration(seconds: 10));
    } catch (_) {
      return null;
    }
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

  Future<StreamManifest> _fetchAudioManifest(
    YoutubeExplode yt,
    String videoId,
  ) async {
    final List<YoutubeApiClient> clientsToTry = <YoutubeApiClient>[
      YoutubeApiClient.androidSdkless,
      YoutubeApiClient.android,
      YoutubeApiClient.ios,
      YoutubeApiClient.tv,
      YoutubeApiClient.mweb,
    ];

    final List<StreamInfo> collected = <StreamInfo>[];
    final Set<String> seenKeys = <String>{};
    Object? lastError;

    for (final YoutubeApiClient client in clientsToTry) {
      try {
        final StreamManifest m = await yt.videos.streamsClient
            .getManifest(
              videoId,
              ytClients: <YoutubeApiClient>[client],
              requireWatchPage: false,
            )
            .timeout(const Duration(seconds: 10));
        for (final AudioOnlyStreamInfo a in m.audioOnly) {
          final String key =
              'a_${a.tag}_${a.url.queryParameters['c'] ?? ''}';
          if (seenKeys.add(key)) collected.add(a);
        }
        for (final MuxedStreamInfo mx in m.muxed) {
          final String key =
              'm_${mx.tag}_${mx.url.queryParameters['c'] ?? ''}';
          if (seenKeys.add(key)) collected.add(mx);
        }
        if (m.audioOnly.isNotEmpty && m.muxed.isNotEmpty) {
          break;
        }
      } catch (e) {
        lastError = e;
      }
    }

    if (collected.isNotEmpty) {
      return StreamManifest(collected);
    }
    try {
      return await yt.videos.streamsClient.getManifest(videoId);
    } catch (_) {
      if (lastError != null) throw lastError;
      rethrow;
    }
  }

  Future<LotusYouTubeStreamBundle> fetchStreamBundle(String videoId) async {
    final YoutubeExplode yt = YoutubeExplode();
    try {
      final Future<Video?> videoFuture = _fetchVideoMetadataSafe(yt, videoId);
      final StreamManifest manifest = await _fetchAudioManifest(yt, videoId);
      final Video? video = await videoFuture;

      final StreamInfo bestAudio = _selectBestAudioStream(manifest);
      final MuxedStreamInfo? bestMuxed = manifest.muxed.isNotEmpty
          ? manifest.muxed.sortByBitrate().first
          : null;

      final Duration duration = video?.duration ?? Duration.zero;
      final int durationSecs =
          duration.inSeconds > 0 ? duration.inSeconds : 180;

      const List<int> bitrates = <int>[128, 192, 320];
      final List<LotusYouTubeAudioOption> audioOptions = bitrates
          .map(
            (int kbps) => LotusYouTubeAudioOption(
              bitrateKbps: kbps,
              sourceStream: bestAudio,
              estimatedBytes: ((durationSecs * kbps * 1000) / 8).round(),
            ),
          )
          .toList(growable: false);

      String title = video?.title.trim() ?? '';
      String author = video?.author.trim() ?? '';
      String thumb = video == null
          ? ''
          : (video.thumbnails.highResUrl.isNotEmpty
              ? video.thumbnails.highResUrl
              : video.thumbnails.mediumResUrl);

      if (title.isEmpty || author.isEmpty || thumb.isEmpty) {
        final fallback = await _fetchOEmbedMetadata(videoId);
        if (title.isEmpty) title = fallback.title;
        if (author.isEmpty) author = fallback.author;
        if (thumb.isEmpty) thumb = fallback.thumbnailUrl;
      }

      return LotusYouTubeStreamBundle(
        videoId: videoId,
        title: title,
        author: author,
        duration: duration,
        thumbnailUrl: thumb,
        bestAudioStream: bestAudio,
        bestMuxedStream: bestMuxed,
        audioOptions: audioOptions,
      );
    } finally {
      yt.close();
    }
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
  }) async {
    if (downloadStateNotifier.value.isActive) {
      throw StateError('Another download is already in progress.');
    }
    await _ensureLegacyStoragePermissionIfNeeded();
    await ensureLotusFoldersExist();

    _cancelRequested = false;
    final Directory tempDir = await getTemporaryDirectory();
    final int stamp = DateTime.now().millisecondsSinceEpoch;
    final String baseName = sanitizeFileName(bundle.title);
    final String rawExt = option.sourceStream.container.name;
    final File rawAudioFile = File('${tempDir.path}/yt_raw_$stamp.$rawExt');
    final File muxedFallbackFile = File(
      '${tempDir.path}/yt_muxed_$stamp.${bundle.bestMuxedStream?.container.name ?? 'mp4'}',
    );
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

      File sourceInputFile = rawAudioFile;
      final MuxedStreamInfo? fallbackMuxed = bundle.bestMuxedStream;
      bool canUseAudioOnly = true;
      if (fallbackMuxed != null &&
          option.sourceStream.size.totalBytes > 1048576) {
        canUseAudioOnly = await _probeByteAccess(
          option.sourceStream.url.toString(),
          offset: 1048576,
        );
      }

      if (canUseAudioOnly) {
        try {
          await _downloadStreamToFile(
            streamUrl: option.sourceStream.url.toString(),
            destination: rawAudioFile,
            totalHintBytes: option.sourceStream.size.totalBytes,
            preferChunkedRange: true,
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
        } on DioException catch (e) {
          if (_isHttp403(e) && fallbackMuxed != null && !_cancelRequested) {
            canUseAudioOnly = false;
          } else {
            rethrow;
          }
        }
      }

      if (!canUseAudioOnly && fallbackMuxed != null) {
        sourceInputFile = muxedFallbackFile;
        await _downloadStreamToFile(
          streamUrl: fallbackMuxed.url.toString(),
          destination: muxedFallbackFile,
          totalHintBytes: fallbackMuxed.size.totalBytes,
          preferChunkedRange: false,
          onProgress: (double fraction) {
            _updateState(
              downloadStateNotifier.value.copyWith(
                progress: (fraction * 0.60).clamp(0.02, 0.60),
                statusText:
                    'Downloading audio stream (${(fraction * 100).round()}%)...',
              ),
            );
          },
        );
      }

      if (_cancelRequested) return;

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
    } on DioException catch (e) {
      if (_cancelRequested || e.type == DioExceptionType.cancel) {
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.cancelled,
            statusText: 'Download cancelled',
          ),
        );
      } else {
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.failed,
            statusText: 'Download failed',
            errorMessage: _friendlyDioError(e),
          ),
        );
      }
    } catch (e) {
      if (_cancelRequested) {
        _updateState(
          downloadStateNotifier.value.copyWith(
            phase: LotusYouTubeDownloadPhase.cancelled,
            statusText: 'Download cancelled',
          ),
        );
      } else {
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
          <File>[rawAudioFile, muxedFallbackFile, coverFile, mp3OutFile]);
    }
  }

  bool _isHttp403(DioException e) => e.response?.statusCode == 403;

  String _friendlyDioError(DioException e) {
    final int? status = e.response?.statusCode;
    if (status == 403) {
      return 'YouTube restricted direct access to this stream (HTTP 403).';
    }
    return e.message ?? 'Network error while downloading media';
  }

  Future<bool> _probeByteAccess(String streamUrl, {required int offset}) async {
    try {
      final Response<List<int>> resp = await _dio.get<List<int>>(
        streamUrl,
        options: Options(
          responseType: ResponseType.bytes,
          headers: <String, String>{'Range': 'bytes=$offset-$offset'},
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
    required void Function(double fraction) onProgress,
  }) async {
    final CancelToken cancelToken = CancelToken();
    _activeCancelToken = cancelToken;

    if (!preferChunkedRange || totalHintBytes <= 0) {
      try {
        await _dio.download(
          streamUrl,
          destination.path,
          cancelToken: cancelToken,
          deleteOnError: true,
          onReceiveProgress: (int received, int total) {
            final int effectiveTotal = total > 0 ? total : totalHintBytes;
            if (effectiveTotal > 0) {
              onProgress((received / effectiveTotal).clamp(0.0, 1.0));
            }
          },
        );
        return;
      } on DioException catch (e) {
        if (!_isHttp403(e) || totalHintBytes <= 0 || _cancelRequested) {
          rethrow;
        }
      }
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
            headers: <String, String>{'Range': 'bytes=$offset-$end'},
          ),
        );
        final List<int>? bytes = resp.data;
        if (bytes == null || bytes.isEmpty) break;
        sink.add(bytes);
        offset += bytes.length;
        onProgress((offset / totalHintBytes).clamp(0.0, 1.0));
      }
      await sink.flush();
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
