import 'dart:async';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/services/lotus_youtube_service.dart';
import '../../core/theme/lotus_theme.dart';
import '../../core/widgets/lotus_widgets.dart';

/// Theme-matched Lotus share modal with one-tap Copy Link and direct
/// social platform + Android system share targets.
class LotusYouTubeShareSheet extends StatefulWidget {
  final String rawUrl;
  final String title;

  const LotusYouTubeShareSheet({
    super.key,
    required this.rawUrl,
    required this.title,
  });

  static Future<void> show(
    BuildContext context, {
    required String url,
    required String title,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: Theme.of(context).colorScheme.scrim.withValues(alpha: 0.80),
      isScrollControlled: true,
      builder: (_) => LotusYouTubeShareSheet(rawUrl: url, title: title),
    );
  }

  /// Normalizes a YouTube URL into a clean shareable link (`youtu.be/<id>` when possible).
  static String normalizeShareUrl(String rawUrl) {
    final String trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return 'https://m.youtube.com';
    final Uri? parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.host.toLowerCase().contains('youtu.be')) {
      return trimmed;
    }
    final String? videoId = LotusYouTubeService.extractVideoId(trimmed);
    if (videoId != null && videoId.isNotEmpty) {
      return 'https://youtu.be/$videoId';
    }
    return trimmed;
  }

  @override
  State<LotusYouTubeShareSheet> createState() => _LotusYouTubeShareSheetState();
}

class _LotusYouTubeShareSheetState extends State<LotusYouTubeShareSheet> {
  final LotusThemeController _theme = LotusThemeController.instance;
  bool _copied = false;

  late final String _shareUrl =
      LotusYouTubeShareSheet.normalizeShareUrl(widget.rawUrl);
  late final String? _videoId =
      LotusYouTubeService.extractVideoId(_shareUrl) ??
          LotusYouTubeService.extractVideoId(widget.rawUrl);
  late final String _cleanTitle = _sanitizeTitle(widget.title);

  String _sanitizeTitle(String raw) {
    String cleaned = raw.trim();
    if (cleaned.endsWith(' - YouTube')) {
      cleaned = cleaned.substring(0, cleaned.length - ' - YouTube'.length).trim();
    }
    return cleaned.isEmpty ? 'YouTube Video' : cleaned;
  }

  String get _shareMessage =>
      _cleanTitle == 'YouTube Video' ? _shareUrl : '$_cleanTitle\n$_shareUrl';

  Future<void> _copyLink() async {
    HapticFeedback.mediumImpact();
    await Clipboard.setData(ClipboardData(text: _shareUrl));
    if (!mounted) return;
    setState(() => _copied = true);
    LotusSnackBar.show(
      context,
      message: 'Link copied to clipboard',
      icon: Icons.check_circle_rounded,
    );
  }

  Future<void> _launchTarget(List<Uri> candidateUris) async {
    HapticFeedback.lightImpact();
    for (final Uri uri in candidateUris) {
      try {
        final bool launched = await launchUrl(
          uri,
          mode: LaunchMode.externalApplication,
        );
        if (launched) {
          if (mounted && Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
          return;
        }
      } catch (_) {}
    }
    // Fallback cleanly to Android's native system Share chooser if direct app/URL fails.
    await _openSystemShare();
  }

  Future<void> _openSystemShare() async {
    HapticFeedback.mediumImpact();
    final NavigatorState nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
    }
    try {
      await SharePlus.instance.share(
        ShareParams(text: _shareMessage, subject: _cleanTitle),
      );
    } catch (_) {}
  }

  List<_SharePlatformItem> _buildPlatforms(Color accent, Color secondary) {
    final String encodedUrl = Uri.encodeComponent(_shareUrl);
    final String encodedTitle = Uri.encodeComponent(_cleanTitle);
    final String encodedMsg = Uri.encodeComponent(_shareMessage);

    return <_SharePlatformItem>[
      _SharePlatformItem(
        label: 'WhatsApp',
        icon: Icons.chat_rounded,
        accent: const Color(0xFF25D366),
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse('whatsapp://send?text=$encodedMsg'),
            Uri.parse('https://wa.me/?text=$encodedMsg'),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'Facebook',
        icon: Icons.public_rounded,
        accent: const Color(0xFF1877F2),
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse(
              'https://www.facebook.com/sharer/sharer.php?u=$encodedUrl&quote=$encodedTitle',
            ),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'X',
        glyph: '𝕏',
        accent: accent,
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse(
              'https://x.com/intent/tweet?text=$encodedTitle&url=$encodedUrl',
            ),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'Telegram',
        icon: Icons.send_rounded,
        accent: const Color(0xFF229ED9),
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse('tg://msg_url?url=$encodedUrl&text=$encodedTitle'),
            Uri.parse(
              'https://t.me/share/url?url=$encodedUrl&text=$encodedTitle',
            ),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'Reddit',
        icon: Icons.forum_rounded,
        accent: const Color(0xFFFF4500),
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse(
              'https://www.reddit.com/submit?url=$encodedUrl&title=$encodedTitle',
            ),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'Messages',
        icon: Icons.sms_rounded,
        accent: secondary,
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse('sms:?body=$encodedMsg'),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'Email',
        icon: Icons.mail_rounded,
        accent: accent,
        onTap: () => unawaited(
          _launchTarget(<Uri>[
            Uri.parse('mailto:?subject=$encodedTitle&body=$encodedMsg'),
          ]),
        ),
      ),
      _SharePlatformItem(
        label: 'More Apps',
        icon: Icons.share_rounded,
        accent: secondary,
        isHighlighted: true,
        onTap: () => unawaited(_openSystemShare()),
      ),
    ];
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
        final Color secondary = colorScheme.secondary;
        final LinearGradient activeGradient = _theme.activeGradient;
        final bool isWhitaniana = _theme.isWhitanianaActive;
        final double maxHeight = MediaQuery.sizeOf(context).height * 0.86;
        final List<_SharePlatformItem> platforms =
            _buildPlatforms(accent, secondary);

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Container(
            decoration: _theme.modalSheetDecoration(accent: accent),
            child: SafeArea(
              top: false,
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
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
                      padding: const EdgeInsets.fromLTRB(18, 12, 12, 10),
                      child: Row(
                        children: <Widget>[
                          const LotusYouTubeIcon(size: 22),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Share',
                              style: textTheme.titleLarge?.copyWith(
                                color: colorScheme.onSurface,
                                fontWeight: FontWeight.w800,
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
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          _buildPreviewCard(
                            colorScheme: colorScheme,
                            textTheme: textTheme,
                            accent: accent,
                            isWhitaniana: isWhitaniana,
                          ),
                          const SizedBox(height: 14),
                          _buildCopyLinkCard(
                            colorScheme: colorScheme,
                            textTheme: textTheme,
                            accent: accent,
                            activeGradient: activeGradient,
                            isWhitaniana: isWhitaniana,
                          ),
                          const SizedBox(height: 18),
                          Text(
                            'Share to Platform',
                            style: textTheme.labelLarge?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 12),
                          GridView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            itemCount: platforms.length,
                            gridDelegate:
                                const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 4,
                              mainAxisSpacing: 12,
                              crossAxisSpacing: 8,
                              childAspectRatio: 0.88,
                            ),
                            itemBuilder: (BuildContext context, int index) {
                              return _SharePlatformTile(
                                item: platforms[index],
                                colorScheme: colorScheme,
                                textTheme: textTheme,
                                activeGradient: activeGradient,
                                isWhitaniana: isWhitaniana,
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPreviewCard({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required bool isWhitaniana,
  }) {
    final String? thumbUrl = _videoId != null
        ? 'https://i.ytimg.com/vi/$_videoId/hqdefault.jpg'
        : null;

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
        boxShadow: isWhitaniana ? LotusDecorations.whitanianaCardShadow() : null,
      ),
      child: Row(
        children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Container(
              width: 82,
              height: 52,
              color: colorScheme.surfaceContainerHighest,
              child: thumbUrl != null
                  ? Image.network(
                      thumbUrl,
                      fit: BoxFit.cover,
                      errorBuilder:
                          (BuildContext _, Object __, StackTrace? ___) =>
                              Icon(Icons.play_circle_fill_rounded, color: accent),
                    )
                  : Icon(Icons.link_rounded, color: accent, size: 26),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  _cleanTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleSmall?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  'YouTube • Lotus Share',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodySmall?.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCopyLinkCard({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required LinearGradient activeGradient,
    required bool isWhitaniana,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: _copied
              ? accent
              : (isWhitaniana
                  ? colorScheme.outline
                  : accent.withValues(alpha: 0.30)),
        ),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.link_rounded, size: 19, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _shareUrl,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: _copyLink,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                decoration: BoxDecoration(
                  gradient: activeGradient,
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: LotusDecorations.glowShadow(
                    accent,
                    intensity: 0.22,
                    blur: 10,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      _copied ? Icons.check_rounded : Icons.copy_rounded,
                      size: 16,
                      color: colorScheme.onPrimary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _copied ? 'Copied' : 'Copy Link',
                      style: textTheme.labelLarge?.copyWith(
                        color: colorScheme.onPrimary,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SharePlatformItem {
  final String label;
  final IconData? icon;
  final String? glyph;
  final Color accent;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _SharePlatformItem({
    required this.label,
    this.icon,
    this.glyph,
    required this.accent,
    this.isHighlighted = false,
    required this.onTap,
  });
}

class _SharePlatformTile extends StatelessWidget {
  final _SharePlatformItem item;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final LinearGradient activeGradient;
  final bool isWhitaniana;

  const _SharePlatformTile({
    required this.item,
    required this.colorScheme,
    required this.textTheme,
    required this.activeGradient,
    required this.isWhitaniana,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: item.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Container(
                width: 50,
                height: 50,
                decoration: BoxDecoration(
                  gradient: item.isHighlighted ? activeGradient : null,
                  color: item.isHighlighted
                      ? null
                      : item.accent.withValues(alpha: isWhitaniana ? 0.14 : 0.18),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: item.isHighlighted
                        ? Colors.transparent
                        : item.accent.withValues(alpha: 0.42),
                    width: 1.0,
                  ),
                ),
                child: Center(
                  child: item.glyph != null
                      ? Text(
                          item.glyph!,
                          style: textTheme.titleLarge?.copyWith(
                            color: item.isHighlighted
                                ? colorScheme.onPrimary
                                : item.accent,
                            fontWeight: FontWeight.w800,
                          ),
                        )
                      : Icon(
                          item.icon,
                          size: 24,
                          color: item.isHighlighted
                              ? colorScheme.onPrimary
                              : item.accent,
                        ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
