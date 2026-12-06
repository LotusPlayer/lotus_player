import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/lotus_youtube_service.dart';
import '../../core/theme/lotus_theme.dart';
import '../../core/widgets/lotus_widgets.dart';

/// Theme-matched Bottom Sheet listing MP3 audio download bitrates.
class LotusYouTubeDownloadSheet extends StatefulWidget {
  final String videoId;
  final String? fallbackTitle;

  const LotusYouTubeDownloadSheet({
    super.key,
    required this.videoId,
    this.fallbackTitle,
  });

  static Future<void> show(
    BuildContext context, {
    required String videoId,
    String? fallbackTitle,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.80),
      isScrollControlled: true,
      builder: (_) => LotusYouTubeDownloadSheet(
        videoId: videoId,
        fallbackTitle: fallbackTitle,
      ),
    );
  }

  @override
  State<LotusYouTubeDownloadSheet> createState() =>
      _LotusYouTubeDownloadSheetState();
}

class _LotusYouTubeDownloadSheetState extends State<LotusYouTubeDownloadSheet> {
  final LotusThemeController _theme = LotusThemeController.instance;
  final LotusYouTubeService _ytService = LotusYouTubeService.instance;

  late Future<LotusYouTubeStreamBundle> _bundleFuture;

  @override
  void initState() {
    super.initState();
    _bundleFuture = _ytService.fetchStreamBundle(widget.videoId);
  }

  void _retryManifest() {
    HapticFeedback.selectionClick();
    setState(() {
      _bundleFuture = _ytService.fetchStreamBundle(widget.videoId);
    });
  }

  void _startAudioDownload(
    LotusYouTubeStreamBundle bundle,
    LotusYouTubeAudioOption option,
  ) {
    HapticFeedback.mediumImpact();
    if (_ytService.downloadStateNotifier.value.isActive) {
      LotusSnackBar.show(
        context,
        message: 'A download is already active. Cancel it first to start another.',
        icon: Icons.hourglass_top_rounded,
      );
      return;
    }
    Navigator.of(context).pop();
    unawaited(_ytService.downloadMp3(bundle: bundle, option: option));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _theme,
      builder: (BuildContext context, _) {
        final ThemeData theme = Theme.of(context);
        final ColorScheme colorScheme = theme.colorScheme;
        final TextTheme textTheme = theme.textTheme;
        final Color accent = colorScheme.primary;
        final bool isWhitaniana = _theme.isWhitanianaActive;
        final double maxHeight = MediaQuery.sizeOf(context).height * 0.84;

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            decoration: _theme.modalSheetDecoration(accent: accent),
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const SizedBox(height: 10),
                  Center(
                    child: Container(
                      width: 42,
                      height: 4,
                      decoration: BoxDecoration(
                        color: colorScheme.outline,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
                    child: Row(
                      children: <Widget>[
                        const LotusYouTubeIcon(size: 22),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Download MP3',
                            style: textTheme.titleLarge?.copyWith(
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(
                            Icons.close_rounded,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(
                    height: 1,
                    color: colorScheme.outline.withValues(alpha: 0.45),
                  ),
                  Flexible(
                    child: FutureBuilder<LotusYouTubeStreamBundle>(
                      future: _bundleFuture,
                      builder: (
                        BuildContext context,
                        AsyncSnapshot<LotusYouTubeStreamBundle> snapshot,
                      ) {
                        if (snapshot.connectionState ==
                            ConnectionState.waiting) {
                          return _buildLoadingView(
                            colorScheme: colorScheme,
                            textTheme: textTheme,
                            accent: accent,
                          );
                        }
                        if (snapshot.hasError || !snapshot.hasData) {
                          return _buildErrorView(
                            colorScheme: colorScheme,
                            textTheme: textTheme,
                            accent: accent,
                            errorText: snapshot.error?.toString() ??
                                'Unable to read audio streams.',
                          );
                        }
                        return _buildOptionsContent(
                          bundle: snapshot.data!,
                          colorScheme: colorScheme,
                          textTheme: textTheme,
                          accent: accent,
                          isWhitaniana: isWhitaniana,
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLoadingView({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 38),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            width: 34,
            height: 34,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            'Resolving available MP3 audio formats...',
            textAlign: TextAlign.center,
            style: textTheme.titleMedium?.copyWith(
              color: colorScheme.onSurface,
            ),
          ),
          if (widget.fallbackTitle != null &&
              widget.fallbackTitle!.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              widget.fallbackTitle!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildErrorView({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required String errorText,
  }) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            Icons.cloud_off_rounded,
            size: 38,
            color: colorScheme.error,
          ),
          const SizedBox(height: 12),
          Text(
            'Could not load audio formats',
            style: textTheme.titleMedium?.copyWith(
              color: colorScheme.onSurface,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            errorText,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: _retryManifest,
            style: ElevatedButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: colorScheme.onPrimary,
            ),
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Retry'),
          ),
        ],
      ),
    );
  }

  Widget _buildOptionsContent({
    required LotusYouTubeStreamBundle bundle,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required bool isWhitaniana,
  }) {
    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildVideoMetaHeader(
            bundle: bundle,
            colorScheme: colorScheme,
            textTheme: textTheme,
            accent: accent,
            isWhitaniana: isWhitaniana,
          ),
          const SizedBox(height: 18),
          _buildSectionHeader(
            icon: Icons.audiotrack_rounded,
            title: 'Audio (MP3)',
            folderSubtitle: 'Saves to Download/Lotus Player/music',
            accentColor: accent,
            colorScheme: colorScheme,
            textTheme: textTheme,
          ),
          const SizedBox(height: 10),
          ...bundle.audioOptions.map(
            (LotusYouTubeAudioOption opt) => Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _DownloadOptionTile(
                icon: Icons.music_note_rounded,
                title: opt.label,
                subtitle: opt.subtitle,
                badge: '${opt.bitrateKbps}k',
                accentColor: accent,
                isWhitaniana: isWhitaniana,
                onTap: () => _startAudioDownload(bundle, opt),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildVideoMetaHeader({
    required LotusYouTubeStreamBundle bundle,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required bool isWhitaniana,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isWhitaniana
              ? colorScheme.outline
              : accent.withValues(alpha: 0.35),
        ),
        boxShadow:
            isWhitaniana ? LotusDecorations.whitanianaCardShadow() : null,
      ),
      child: Row(
        children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 86,
              height: 54,
              color: colorScheme.surfaceContainerHighest,
              child: bundle.thumbnailUrl.isNotEmpty
                  ? Image.network(
                      bundle.thumbnailUrl,
                      fit: BoxFit.cover,
                      errorBuilder: (BuildContext _, Object __,
                              StackTrace? ___) =>
                          Icon(
                        Icons.ondemand_video_rounded,
                        color: accent,
                      ),
                    )
                  : Icon(Icons.ondemand_video_rounded, color: accent),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  bundle.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleMedium?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${bundle.author} • ${_formatDuration(bundle.duration)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionHeader({
    required IconData icon,
    required String title,
    required String folderSubtitle,
    required Color accentColor,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
  }) {
    return Row(
      children: <Widget>[
        Icon(icon, size: 18, color: accentColor),
        const SizedBox(width: 8),
        Text(
          title,
          style: textTheme.titleMedium?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w800,
          ),
        ),
        const Spacer(),
        Flexible(
          child: Text(
            folderSubtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }

  String _formatDuration(Duration duration) {
    final int mins = duration.inMinutes;
    final int secs = duration.inSeconds.remainder(60);
    return '$mins:${secs.toString().padLeft(2, '0')}';
  }
}

class _DownloadOptionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String badge;
  final Color accentColor;
  final bool isWhitaniana;
  final VoidCallback onTap;

  const _DownloadOptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.badge,
    required this.accentColor,
    required this.isWhitaniana,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final TextTheme textTheme = theme.textTheme;

    return Material(
      color: colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: isWhitaniana
                  ? colorScheme.outline
                  : accentColor.withValues(alpha: 0.30),
            ),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, size: 19, color: accentColor),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: textTheme.titleSmall?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      badge,
                      style: textTheme.labelMedium?.copyWith(
                        color: accentColor,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.download_rounded,
                      size: 15,
                      color: accentColor,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
