import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../theme/lotus_theme.dart';
import '../widgets/lotus_widgets.dart';

enum LotusAppUpdatePhase {
  idle,
  downloading,
  readyToInstall,
  failed,
}

class LotusAppUpdateState {
  final LotusAppUpdatePhase phase;
  final String version;
  final int downloadId;
  final String? filePath;
  final double progress;
  final String statusText;

  const LotusAppUpdateState({
    this.phase = LotusAppUpdatePhase.idle,
    this.version = '',
    this.downloadId = -1,
    this.filePath,
    this.progress = 0.0,
    this.statusText = '',
  });

  bool get isDownloading => phase == LotusAppUpdatePhase.downloading;
  bool get isReadyToInstall => phase == LotusAppUpdatePhase.readyToInstall;
}

/// Service managing remote update detection, native Android DownloadManager
/// background downloading, and native PackageInstaller dispatch for Lotus Player.
class LotusUpdateService {
  static String currentVersion = '3.2.4';
  static int currentBuildNumber = 3000;
  static bool _hasLoadedAppInfo = false;
  static bool _channelHandlerBound = false;

  static final ValueNotifier<LotusAppUpdateState> updateStateNotifier =
      ValueNotifier<LotusAppUpdateState>(const LotusAppUpdateState());

  /// Dynamic build architecture label reflecting the exact running version
  static String get buildArchitecture => 'Rise & Bloom v$currentVersion';

  static const String versionEndpoint =
      'https://lotusplayer.github.io/lotus_player/version.json';

  static const MethodChannel _updaterChannel =
      MethodChannel('com.souljalazian.lotus_player/updater');

  static bool _isChecking = false;
  static Timer? _pollTimer;
  static int _installerLaunchedForId = -1;
  static BuildContext? _progressDialogContext;

  /// Queries Android Package Manager for installed version and binds native
  /// background download callbacks / resumes any active background update.
  static Future<void> initAppVersion() async {
    _bindUpdaterCallbacks();
    if (_hasLoadedAppInfo) return;
    try {
      final dynamic result = await _updaterChannel.invokeMethod('getAppInfo');
      if (result is Map) {
        final String? v = result['version']?.toString();
        final int? b = (result['buildNumber'] as num?)?.toInt();
        if (v != null && v.isNotEmpty) {
          currentVersion = v;
        }
        if (b != null && b > 0) {
          currentBuildNumber = b;
        }
        _hasLoadedAppInfo = true;
      }
      await _syncExistingBackgroundDownload();
    } catch (_) {
      // Fallback to defaults (e.g. non-Android or unit tests)
    }
  }

  static void _bindUpdaterCallbacks() {
    if (_channelHandlerBound) return;
    _channelHandlerBound = true;
    try {
      _updaterChannel.setMethodCallHandler((MethodCall call) async {
        if (call.method == 'onBackgroundDownloadFinished' &&
            call.arguments is Map) {
          final Map<dynamic, dynamic> args =
              call.arguments as Map<dynamic, dynamic>;
          final int downloadId = (args['downloadId'] as num?)?.toInt() ?? -1;
          final String status = (args['status'] ?? '').toString();
          final String? filePath = args['filePath']?.toString();
          final String version = updateStateNotifier.value.version;

          if (status == 'successful' && filePath != null) {
            _handleBackgroundDownloadSuccess(
              downloadId: downloadId,
              version: version,
              filePath: filePath,
            );
          } else if (status == 'failed') {
            _stopPolling();
            updateStateNotifier.value = LotusAppUpdateState(
              phase: LotusAppUpdatePhase.failed,
              version: version,
              downloadId: downloadId,
              statusText: 'Background download failed.',
            );
            _dismissProgressDialogIfOpen();
          }
        }
      });
    } catch (_) {}
  }

  static Future<void> _syncExistingBackgroundDownload() async {
    try {
      final dynamic active =
          await _updaterChannel.invokeMethod('getActiveBackgroundUpdate');
      if (active is! Map) return;

      final int downloadId = (active['downloadId'] as num?)?.toInt() ?? -1;
      final String version = (active['version'] ?? '').toString();
      final String status = (active['status'] ?? '').toString();
      final String? filePath = active['filePath']?.toString();
      final int bytesDownloaded =
          (active['bytesDownloaded'] as num?)?.toInt() ?? 0;
      final int totalBytes = (active['totalBytes'] as num?)?.toInt() ?? 0;

      // Clear stale update artifacts if already running that version or higher
      if (version.isNotEmpty && !_isVersionHigher(version, currentVersion) && version == currentVersion) {
        await _updaterChannel.invokeMethod(
          'cancelBackgroundDownload',
          <String, dynamic>{'downloadId': downloadId},
        );
        updateStateNotifier.value = const LotusAppUpdateState();
        return;
      }

      if (status == 'running' || status == 'pending' || status == 'paused') {
        updateStateNotifier.value = LotusAppUpdateState(
          phase: LotusAppUpdatePhase.downloading,
          version: version,
          downloadId: downloadId,
          filePath: filePath,
          progress: totalBytes > 0
              ? (bytesDownloaded / totalBytes).clamp(0.0, 1.0)
              : 0.0,
          statusText: _formatDownloadProgress(
            bytesDownloaded,
            totalBytes,
            status: status,
          ),
        );
        _startPolling(downloadId: downloadId, version: version);
      } else if (status == 'successful' &&
          filePath != null &&
          File(filePath).existsSync()) {
        updateStateNotifier.value = LotusAppUpdateState(
          phase: LotusAppUpdatePhase.readyToInstall,
          version: version,
          downloadId: downloadId,
          filePath: filePath,
          progress: 1.0,
          statusText: 'Update v$version ready to install',
        );
      }
    } catch (_) {}
  }

  /// Checks for updates. If [isManual] is true (e.g. tapped from Settings),
  /// feedback is shown even if the app is already on the latest edition.
  static Future<void> checkForUpdates(
    BuildContext context, {
    bool isManual = false,
  }) async {
    final LotusAppUpdateState currentState = updateStateNotifier.value;
    if (currentState.isDownloading) {
      if (isManual && context.mounted) {
        showProgressDialog(context);
      }
      return;
    }
    if (currentState.isReadyToInstall &&
        currentState.filePath != null &&
        File(currentState.filePath!).existsSync()) {
      if (context.mounted) {
        await installDownloadedUpdate(context);
      }
      return;
    }

    if (_isChecking) return;
    _isChecking = true;

    try {
      await initAppVersion();
      final Uri uri = Uri.parse(
        '$versionEndpoint?t=${DateTime.now().millisecondsSinceEpoch}',
      );
      final response = await http.get(uri).timeout(const Duration(seconds: 8));

      if (response.statusCode != 200) {
        if (isManual && context.mounted) {
          LotusSnackBar.show(
            context,
            message:
                'Unable to check for updates (server status ${response.statusCode}).',
            icon: Icons.cloud_off_rounded,
          );
        }
        return;
      }

      final Map<String, dynamic> data =
          jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;

      final String remoteVersion =
          (data['version'] ?? currentVersion).toString();
      final int remoteBuildNumber =
          (data['build_number'] as num?)?.toInt() ?? 0;
      final String downloadUrl = (data['download_url'] ?? '').toString();
      final String changelog =
          (data['changelog'] ?? 'Stability and UI enhancements.').toString();

      final bool hasUpdate = remoteBuildNumber > currentBuildNumber ||
          _isVersionHigher(remoteVersion, currentVersion);

      if (!context.mounted) return;

      if (hasUpdate && downloadUrl.isNotEmpty) {
        _showUpdateDialog(
          context,
          remoteVersion: remoteVersion,
          remoteBuildNumber: remoteBuildNumber,
          downloadUrl: downloadUrl,
          changelog: changelog,
        );
      } else if (isManual) {
        LotusSnackBar.show(
          context,
          message: 'Lotus Player is up to date! (v$currentVersion)',
          icon: Icons.check_circle_rounded,
        );
      }
    } catch (_) {
      if (isManual && context.mounted) {
        LotusSnackBar.show(
          context,
          message: 'Could not connect to update server. Check your connection.',
          icon: Icons.wifi_off_rounded,
        );
      }
    } finally {
      _isChecking = false;
    }
  }

  /// Launches the native Android package installer for an already-downloaded APK.
  static Future<void> installDownloadedUpdate(BuildContext context) async {
    final String? filePath = updateStateNotifier.value.filePath;
    if (filePath == null || !File(filePath).existsSync()) {
      updateStateNotifier.value = const LotusAppUpdateState();
      if (context.mounted) {
        await checkForUpdates(context, isManual: true);
      }
      return;
    }
    try {
      await _updaterChannel.invokeMethod(
        'installApk',
        <String, dynamic>{'filePath': filePath},
      );
    } catch (e) {
      if (context.mounted) {
        LotusSnackBar.show(
          context,
          message: 'Unable to open installer: $e',
          icon: Icons.error_outline_rounded,
        );
      }
    }
  }

  static bool _isVersionHigher(String remote, String current) {
    try {
      final List<int> rParts =
          remote.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      final List<int> cParts =
          current.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      for (int i = 0; i < rParts.length && i < cParts.length; i++) {
        if (rParts[i] > cParts[i]) return true;
        if (rParts[i] < cParts[i]) return false;
      }
      return rParts.length > cParts.length;
    } catch (_) {
      return false;
    }
  }

  static void _showUpdateDialog(
    BuildContext context, {
    required String remoteVersion,
    required int remoteBuildNumber,
    required String downloadUrl,
    required String changelog,
  }) {
    final theme = LotusThemeController.instance;
    final isWhitaniana = theme.isWhitanianaActive;
    final primaryAccent = theme.primaryAccent;
    final cardBg = isWhitaniana
        ? LotusColors.whitanianaPureWhiteCard
        : theme.containerHighColor;
    final textColor =
        isWhitaniana ? LotusColors.whitanianaTextPrimary : Colors.white;
    final subtitleColor =
        isWhitaniana ? LotusColors.whitanianaTextSecondary : Colors.white70;

    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: cardBg,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: BorderSide(
                color: primaryAccent.withValues(alpha: 0.4), width: 1.5),
          ),
          titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 10),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: primaryAccent.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.system_update_rounded,
                    color: primaryAccent, size: 24),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Update Available',
                      style: TextStyle(
                        color: textColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 18,
                      ),
                    ),
                    Text(
                      'Version $remoteVersion (Build $remoteBuildNumber)',
                      style: TextStyle(
                        color: primaryAccent,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'A new edition of Lotus Player is ready. Downloads smoothly in the background while you listen:',
                style: TextStyle(color: subtitleColor, fontSize: 12.5),
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: primaryAccent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border:
                      Border.all(color: primaryAccent.withValues(alpha: 0.2)),
                ),
                child: Text(
                  changelog,
                  style: TextStyle(
                    color: textColor,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(
                'LATER',
                style: TextStyle(
                  color: subtitleColor,
                  fontWeight: FontWeight.bold,
                  fontSize: 12,
                ),
              ),
            ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryAccent,
                foregroundColor: isWhitaniana ? Colors.white : Colors.black,
                elevation: 4,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              ),
              onPressed: () {
                Navigator.of(ctx).pop();
                _startBackgroundDownloadAndInstall(
                  context,
                  downloadUrl,
                  remoteVersion,
                );
              },
              icon: const Icon(Icons.download_rounded, size: 18),
              label: const Text(
                'UPDATE NOW',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
              ),
            ),
          ],
        );
      },
    );
  }

  static Future<void> _startBackgroundDownloadAndInstall(
    BuildContext context,
    String downloadUrl,
    String version,
  ) async {
    _bindUpdaterCallbacks();
    _installerLaunchedForId = -1;

    try {
      final dynamic res = await _updaterChannel.invokeMethod(
        'startBackgroundDownload',
        <String, dynamic>{
          'url': downloadUrl,
          'version': version,
        },
      );

      final Map<dynamic, dynamic> payload =
          res is Map ? res : <dynamic, dynamic>{};
      final int downloadId = (payload['downloadId'] as num?)?.toInt() ?? -1;
      final String? filePath = payload['filePath']?.toString();

      updateStateNotifier.value = LotusAppUpdateState(
        phase: LotusAppUpdatePhase.downloading,
        version: version,
        downloadId: downloadId,
        filePath: filePath,
        progress: 0.0,
        statusText: 'Starting background download...',
      );

      if (context.mounted) {
        showProgressDialog(context);
      }
      _startPolling(downloadId: downloadId, version: version);
    } catch (e) {
      updateStateNotifier.value = LotusAppUpdateState(
        phase: LotusAppUpdatePhase.failed,
        version: version,
        statusText: 'Unable to start update: $e',
      );
      if (context.mounted) {
        LotusSnackBar.show(
          context,
          message: 'Download failed to start: $e',
          icon: Icons.error_outline_rounded,
        );
      }
    }
  }

  /// Opens the minimizable update progress dialog so users can monitor,
  /// send to background, or cancel the active background download.
  static void showProgressDialog(BuildContext context) {
    if (_progressDialogContext != null) return;
    final theme = LotusThemeController.instance;
    final isWhitaniana = theme.isWhitanianaActive;
    final primaryAccent = theme.primaryAccent;
    final cardBg = isWhitaniana
        ? LotusColors.whitanianaPureWhiteCard
        : theme.containerHighColor;
    final textColor =
        isWhitaniana ? LotusColors.whitanianaTextPrimary : Colors.white;
    final subtitleColor =
        isWhitaniana ? LotusColors.whitanianaTextSecondary : Colors.white70;

    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) {
        _progressDialogContext = dialogCtx;
        return PopScope(
          canPop: true,
          onPopInvokedWithResult: (bool didPop, _) {
            if (didPop) {
              _progressDialogContext = null;
            }
          },
          child: AlertDialog(
            backgroundColor: cardBg,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(
                  color: primaryAccent.withValues(alpha: 0.4), width: 1.5),
            ),
            titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 10),
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            title: Row(
              children: [
                Icon(Icons.downloading_rounded, color: primaryAccent, size: 26),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Downloading Update',
                    style: TextStyle(
                      color: textColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                ),
              ],
            ),
            content: ValueListenableBuilder<LotusAppUpdateState>(
              valueListenable: updateStateNotifier,
              builder: (ctx, state, _) {
                final double progress = state.progress;
                final int percent = (progress * 100).clamp(0, 100).toInt();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Continues safely in background even if you minimize or keep listening.',
                      style: TextStyle(color: subtitleColor, fontSize: 11.5),
                    ),
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: LinearProgressIndicator(
                        value: progress > 0 ? progress : null,
                        minHeight: 8,
                        backgroundColor: primaryAccent.withValues(alpha: 0.15),
                        valueColor:
                            AlwaysStoppedAnimation<Color>(primaryAccent),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            state.statusText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: subtitleColor,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                        Text(
                          '$percent%',
                          style: TextStyle(
                            color: primaryAccent,
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  final int downloadId = updateStateNotifier.value.downloadId;
                  _stopPolling();
                  _progressDialogContext = null;
                  if (dialogCtx.mounted) {
                    Navigator.of(dialogCtx).pop();
                  }
                  updateStateNotifier.value = const LotusAppUpdateState();
                  try {
                    await _updaterChannel.invokeMethod(
                      'cancelBackgroundDownload',
                      <String, dynamic>{'downloadId': downloadId},
                    );
                  } catch (_) {}
                },
                child: Text(
                  'CANCEL',
                  style: TextStyle(
                    color: subtitleColor,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                ),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryAccent,
                  foregroundColor: isWhitaniana ? Colors.white : Colors.black,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14)),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                ),
                onPressed: () {
                  _progressDialogContext = null;
                  if (dialogCtx.mounted) {
                    Navigator.of(dialogCtx).pop();
                  }
                  if (context.mounted) {
                    LotusSnackBar.show(
                      context,
                      message:
                          'Downloading v${updateStateNotifier.value.version} in background...',
                      icon: Icons.cloud_download_rounded,
                    );
                  }
                },
                child: const Text(
                  'BACKGROUND',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                ),
              ),
            ],
          ),
        );
      },
    ).whenComplete(() {
      _progressDialogContext = null;
    });
  }

  static void _dismissProgressDialogIfOpen() {
    final BuildContext? dialogCtx = _progressDialogContext;
    _progressDialogContext = null;
    if (dialogCtx != null && dialogCtx.mounted) {
      try {
        Navigator.of(dialogCtx).pop();
      } catch (_) {}
    }
  }

  static void _startPolling({
    required int downloadId,
    required String version,
  }) {
    _stopPolling();
    if (downloadId <= 0) return;

    _pollTimer = Timer.periodic(const Duration(milliseconds: 600), (_) async {
      try {
        final dynamic res = await _updaterChannel.invokeMethod(
          'getDownloadProgress',
          <String, dynamic>{'downloadId': downloadId},
        );
        if (res is! Map) return;

        final String status = (res['status'] ?? '').toString();
        final int bytesDownloaded =
            (res['bytesDownloaded'] as num?)?.toInt() ?? 0;
        final int totalBytes = (res['totalBytes'] as num?)?.toInt() ?? 0;
        final String? filePath = res['filePath']?.toString();

        if (status == 'successful' && filePath != null) {
          await _handleBackgroundDownloadSuccess(
            downloadId: downloadId,
            version: version,
            filePath: filePath,
          );
          return;
        }

        if (status == 'failed' || status == 'missing') {
          _stopPolling();
          updateStateNotifier.value = LotusAppUpdateState(
            phase: LotusAppUpdatePhase.failed,
            version: version,
            downloadId: downloadId,
            statusText: 'Background download interrupted.',
          );
          _dismissProgressDialogIfOpen();
          return;
        }

        final double progress =
            totalBytes > 0 ? (bytesDownloaded / totalBytes).clamp(0.0, 1.0) : 0.0;
        updateStateNotifier.value = LotusAppUpdateState(
          phase: LotusAppUpdatePhase.downloading,
          version: version,
          downloadId: downloadId,
          filePath: filePath ?? updateStateNotifier.value.filePath,
          progress: progress,
          statusText: _formatDownloadProgress(
            bytesDownloaded,
            totalBytes,
            status: status,
          ),
        );
      } catch (_) {}
    });
  }

  static Future<void> _handleBackgroundDownloadSuccess({
    required int downloadId,
    required String version,
    required String filePath,
  }) async {
    _stopPolling();
    updateStateNotifier.value = LotusAppUpdateState(
      phase: LotusAppUpdatePhase.readyToInstall,
      version: version,
      downloadId: downloadId,
      filePath: filePath,
      progress: 1.0,
      statusText: 'Ready to install v$version',
    );
    _dismissProgressDialogIfOpen();

    if (_installerLaunchedForId == downloadId) return;
    _installerLaunchedForId = downloadId;

    try {
      await _updaterChannel.invokeMethod(
        'installApk',
        <String, dynamic>{'filePath': filePath},
      );
    } catch (_) {}
  }

  static void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  static String _formatDownloadProgress(
    int receivedBytes,
    int totalBytes, {
    required String status,
  }) {
    if (status == 'paused') {
      return 'Paused — waiting for network...';
    }
    if (status == 'pending' && receivedBytes == 0) {
      return 'Queued in background downloader...';
    }
    final double mbReceived = receivedBytes / (1024 * 1024);
    if (totalBytes > 0) {
      final double mbTotal = totalBytes / (1024 * 1024);
      return '${mbReceived.toStringAsFixed(1)} MB / ${mbTotal.toStringAsFixed(1)} MB';
    }
    return '${mbReceived.toStringAsFixed(1)} MB downloaded';
  }
}
