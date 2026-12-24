import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/providers/lotus_playback_provider.dart';
import '../../core/services/lotus_youtube_service.dart';
import '../../core/theme/lotus_theme.dart';
import '../../core/widgets/lotus_mood_matrix_backdrop.dart';
import '../../core/widgets/lotus_starry_night_backdrop.dart';
import '../../core/widgets/lotus_widgets.dart';
import 'youtube_download_sheet.dart';
import 'youtube_share_sheet.dart';

/// In-app YouTube browser and MP3 downloader synced to the active Lotus Player theme.
class YouTubeScreen extends StatefulWidget {
  const YouTubeScreen({super.key});

  @override
  State<YouTubeScreen> createState() => _YouTubeScreenState();
}

class _YouTubeScreenState extends State<YouTubeScreen> {
  static const String _homeUrl = 'https://m.youtube.com';
  static const String _mobileUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  final LotusThemeController _theme = LotusThemeController.instance;
  final LotusYouTubeService _ytService = LotusYouTubeService.instance;

  InAppWebViewController? _webViewController;
  PullToRefreshController? _pullToRefreshController;

  String _pageTitle = 'YouTube';
  String _currentUrl = _homeUrl;
  String? _detectedVideoId;
  double _loadProgress = 0.0;
  bool _isLoading = false;
  String? _loadErrorMessage;
  bool? _lastAppliedWebDark;
  String? _lastAppliedThemeSignature;
  bool _sawAuthFlow = false;
  Timer? _authRedirectTimer;
  Timer? _videoResumeTimer;
  bool _isRetryingDownload = false;
  DateTime? _lastShareOpenedAt;
  final Map<
      String,
      ({
        IOSink sink,
        int expectedBytes,
        int writtenBytes,
        Completer<bool> completer,
        void Function(double) onProgress,
        bool Function() isCancelled,
      })> _webViewTransfers = <String,
      ({
        IOSink sink,
        int expectedBytes,
        int writtenBytes,
        Completer<bool> completer,
        void Function(double) onProgress,
        bool Function() isCancelled,
      })>{};

  bool get _hasWebViewPlatform => InAppWebViewPlatform.instance != null;

  @override
  void initState() {
    super.initState();
    _theme.addListener(_onThemeChanged);
    _ytService.webViewFetchDownloader = _fetchStreamInsideWebView;
    unawaited(_ytService.ensureLotusFoldersExist());

    if (_hasWebViewPlatform) {
      _pullToRefreshController = PullToRefreshController(
        settings: PullToRefreshSettings(
          color: _theme.primaryAccent,
          backgroundColor: _theme.isWhitanianaActive
              ? LotusColors.whitanianaPureWhiteCard
              : LotusColors.modalShieldSurface,
        ),
        onRefresh: () async {
          await _webViewController?.reload();
        },
      );
    }
  }

  @override
  void dispose() {
    _authRedirectTimer?.cancel();
    _videoResumeTimer?.cancel();
    unawaited(LotusPlaybackProvider.instance.resumeAfterVideo());
    if (_ytService.webViewFetchDownloader == _fetchStreamInsideWebView) {
      _ytService.webViewFetchDownloader = null;
    }
    for (final transfer in _webViewTransfers.values.toList()) {
      if (!transfer.completer.isCompleted) {
        transfer.completer.complete(false);
      }
      unawaited(transfer.sink.close());
    }
    _webViewTransfers.clear();
    _theme.removeListener(_onThemeChanged);
    _pullToRefreshController?.dispose();
    super.dispose();
  }

  void _onThemeChanged() {
    if (!mounted) return;
    unawaited(_syncWebViewThemeIfNeeded());
    setState(() {});
  }

  String _toCssRgba(Color color, {double? alphaOverride}) {
    final int r = (color.r * 255.0).round().clamp(0, 255);
    final int g = (color.g * 255.0).round().clamp(0, 255);
    final int b = (color.b * 255.0).round().clamp(0, 255);
    final double a = (alphaOverride ?? color.a).clamp(0.0, 1.0);
    return 'rgba($r, $g, $b, ${a.toStringAsFixed(3)})';
  }

  Future<void> _syncYouTubePrefCookie({required bool isDark}) async {
    if (!_hasWebViewPlatform) return;
    try {
      final CookieManager cm = CookieManager.instance();
      final List<Cookie> cookies = await cm.getCookies(url: WebUri(_homeUrl));
      String existingPref = '';
      for (final Cookie c in cookies) {
        if (c.name == 'PREF') {
          existingPref = c.value?.toString() ?? '';
          break;
        }
      }
      final Map<String, String> pairs = <String, String>{};
      if (existingPref.isNotEmpty) {
        for (final String part in existingPref.split('&')) {
          final int idx = part.indexOf('=');
          if (idx > 0) {
            pairs[part.substring(0, idx)] = part.substring(idx + 1);
          }
        }
      }
      // f6=400 forces YouTube Mobile dark assets; f6=80000 forces light assets.
      pairs['f6'] = isDark ? '400' : '80000';
      final String updatedPref = pairs.entries
          .map((MapEntry<String, String> e) => '${e.key}=${e.value}')
          .join('&');
      await cm.setCookie(
        url: WebUri(_homeUrl),
        name: 'PREF',
        value: updatedPref,
        domain: '.youtube.com',
        path: '/',
        isSecure: true,
      );
    } catch (_) {}
  }

  Future<void> _syncWebViewThemeIfNeeded({bool forceCss = false}) async {
    final InAppWebViewController? controller = _webViewController;
    if (controller == null) return;
    final ThemeData theme = _theme.currentThemeData;
    final bool isDark = theme.brightness == Brightness.dark;
    final String sig =
        '${_theme.selectedThemeId}_${isDark}_${_theme.primaryAccent.toARGB32()}';

    final bool darkChanged =
        _lastAppliedWebDark != null && _lastAppliedWebDark != isDark;
    final bool themeChanged = _lastAppliedThemeSignature != sig;
    if (!forceCss && !darkChanged && !themeChanged) return;

    _lastAppliedWebDark = isDark;
    _lastAppliedThemeSignature = sig;

    try {
      await _syncYouTubePrefCookie(isDark: isDark);
      if (darkChanged) {
        await controller.setSettings(
          settings: _buildWebViewSettings(isDark: isDark),
        );
        await _pullToRefreshController?.setColor(_theme.primaryAccent);
        await _pullToRefreshController?.setBackgroundColor(
          _theme.isWhitanianaActive
              ? LotusColors.whitanianaPureWhiteCard
              : LotusColors.modalShieldSurface,
        );
        // Reload YouTube when switching Light <-> Dark polarity so server-side SVG sprites match.
        final Uri? currentUri = Uri.tryParse(_currentUrl);
        if (currentUri != null &&
            currentUri.host.toLowerCase().contains('youtube.com')) {
          await controller.reload();
          return;
        }
      }
      await _injectYouTubeThemeCss(controller: controller, isDark: isDark);
    } catch (_) {}
  }

  Future<void> _injectYouTubeThemeCss({
    required InAppWebViewController controller,
    required bool isDark,
  }) async {
    final Uri? currentUri = Uri.tryParse(_currentUrl);
    final String host = currentUri?.host.toLowerCase() ?? 'm.youtube.com';
    if (!host.contains('youtube.com') && !host.contains('youtu.be')) {
      return;
    }

    final ColorScheme cs = _theme.currentThemeData.colorScheme;
    final bool isWhitaniana = _theme.isWhitanianaActive;
    final bool isStarryOrMatrix =
        _theme.isStarryNightActive || _theme.isMoodMatrixActive;

    // Force crystal-clear high-contrast colors in every theme, especially Whitaniana, Starry Night & Lotus Mood.
    final Color primaryText = isWhitaniana
        ? LotusColors.whitanianaTextPrimary
        : Colors.white;
    final Color secondaryText = isWhitaniana
        ? LotusColors.whitanianaTextSecondary
        : const Color(0xFFCBD5E1);
    final Color accent = cs.primary;
    final Color onAccent = cs.onPrimary;
    final Color ctaTextColor =
        accent.computeLuminance() > 0.36 ? Colors.black : Colors.white;

    final Color barSurface = isWhitaniana
        ? LotusColors.whitanianaBottomBarBg
        : (_theme.isStarryNightActive
            ? const Color(0xE6120A24)
            : (_theme.isMoodMatrixActive
                ? const Color(0xE6080B14)
                : _theme.surfaceColor));

    final Color chipBg = isWhitaniana
        ? LotusColors.whitanianaCardContainer
        : (_theme.isStarryNightActive
            ? const Color(0xCC1E113C)
            : (_theme.isMoodMatrixActive
                ? const Color(0xCC131824)
                : cs.surfaceContainer));

    final Color cardOverlayBg = isWhitaniana
        ? LotusColors.whitanianaPureWhiteCard
        : (_theme.isStarryNightActive
            ? const Color(0xE6180E30)
            : (_theme.isMoodMatrixActive
                ? const Color(0xE60D111A)
                : cs.surfaceContainerHigh));

    final Color borderOutline = isWhitaniana
        ? LotusColors.whitanianaCardBorder
        : accent.withValues(alpha: 0.30);

    final String pageBgCss = isStarryOrMatrix
        ? 'transparent'
        : _toCssRgba(_theme.backgroundColor, alphaOverride: 1.0);

    final String css = '''
      :root, html, body, ytm-app, .ytm-app, ytm-section-list-renderer, ytm-browse {
        background: $pageBgCss !important;
        background-color: $pageBgCss !important;
        color: ${_toCssRgba(primaryText)} !important;
        --yt-spec-base-background: $pageBgCss !important;
        --yt-spec-brand-background-solid: ${_toCssRgba(barSurface, alphaOverride: 0.96)} !important;
        --yt-spec-brand-background-primary: ${_toCssRgba(barSurface, alphaOverride: 0.94)} !important;
        --yt-spec-general-background-a: $pageBgCss !important;
        --yt-spec-general-background-b: ${_toCssRgba(chipBg)} !important;
        --yt-spec-general-background-c: ${_toCssRgba(cardOverlayBg)} !important;
        --yt-spec-raised-background: ${_toCssRgba(cardOverlayBg)} !important;
        --yt-spec-menu-background: ${_toCssRgba(cardOverlayBg, alphaOverride: 0.98)} !important;
        --yt-spec-text-primary: ${_toCssRgba(primaryText)} !important;
        --yt-spec-text-secondary: ${_toCssRgba(secondaryText)} !important;
        --yt-spec-text-disabled: ${_toCssRgba(secondaryText, alphaOverride: 0.65)} !important;
        --yt-spec-call-to-action: ${_toCssRgba(accent)} !important;
        --yt-spec-call-to-action-inverse: ${_toCssRgba(ctaTextColor)} !important;
        --yt-spec-text-primary-inverse: ${_toCssRgba(ctaTextColor)} !important;
        --yt-spec-badge-chip-background: ${_toCssRgba(chipBg)} !important;
        --yt-spec-10-percent-layer: ${_toCssRgba(borderOutline, alphaOverride: 0.28)} !important;
        --yt-spec-outline: ${_toCssRgba(borderOutline)} !important;
      }
      ytm-mobile-topbar-renderer,
      .mobile-topbar-header,
      ytm-feed-filter-chip-bar-renderer,
      .chip-bar-contents {
        background: ${_toCssRgba(barSurface, alphaOverride: 0.96)} !important;
        background-color: ${_toCssRgba(barSurface, alphaOverride: 0.96)} !important;
        color: ${_toCssRgba(primaryText)} !important;
        border-color: ${_toCssRgba(borderOutline)} !important;
      }
      ytm-pivot-bar-renderer {
        background: ${_toCssRgba(barSurface, alphaOverride: 0.98)} !important;
        background-color: ${_toCssRgba(barSurface, alphaOverride: 0.98)} !important;
        color: ${_toCssRgba(primaryText)} !important;
        border-top: 1px solid ${_toCssRgba(borderOutline)} !important;
        min-height: 60px !important;
        padding-top: 4px !important;
        padding-bottom: 4px !important;
      }
      /* Feed, watch metadata, comments & nav titles — exclude video player & CTA buttons */
      ytm-rich-item-renderer h3,
      ytm-rich-item-renderer .media-item-headline,
      ytm-rich-item-renderer .yt-core-attributed-string,
      ytm-video-with-context-renderer h3,
      ytm-video-with-context-renderer .media-item-headline,
      ytm-video-with-context-renderer .yt-core-attributed-string,
      ytm-compact-video-renderer h4,
      ytm-compact-video-renderer .compact-media-item-headline,
      ytm-compact-video-renderer .yt-core-attributed-string,
      ytm-slim-video-metadata-section-renderer h2,
      ytm-slim-video-metadata-section-renderer .yt-core-attributed-string,
      ytm-slim-owner-renderer .slim-owner-channel-name,
      ytm-slim-owner-renderer .slim-owner-channel-name *,
      ytm-slim-video-action-bar-renderer .yt-core-attributed-string,
      ytm-comments-entry-point-header-renderer .yt-core-attributed-string,
      ytm-comment-teaser-renderer .yt-core-attributed-string,
      ytm-comment-thread-renderer .yt-core-attributed-string,
      ytm-playlist-panel-renderer .yt-core-attributed-string,
      ytm-pivot-bar-item-renderer,
      ytm-pivot-bar-item-renderer .pivot-bar-item-title,
      .pivot-bar-item-title,
      input.searchbox-input {
        color: ${_toCssRgba(primaryText)} !important;
      }
      .subhead,
      .media-item-metadata .subhead,
      .ytm-badge-and-byline-renderer,
      ytm-badge-and-byline-renderer,
      ytm-slim-video-metadata-section-renderer .secondary-text,
      .slim-owner-bylines,
      .ytm-comment-renderer-header,
      ytm-background-promo-renderer .promo-body-text,
      ytm-sign-in-promo-with-background-renderer .promo-subtitle,
      ytm-sign-in-promo-with-background-renderer p {
        color: ${_toCssRgba(secondaryText)} !important;
      }
      ytm-background-promo-renderer .promo-title,
      ytm-background-promo-renderer h1,
      ytm-background-promo-renderer h2,
      ytm-sign-in-promo-with-background-renderer .promo-headline,
      ytm-sign-in-promo-with-background-renderer h1,
      ytm-sign-in-promo-with-background-renderer h2 {
        color: ${_toCssRgba(primaryText)} !important;
      }
      ytm-sign-in-promo-with-background-renderer,
      ytm-background-promo-renderer {
        background: transparent !important;
        background-color: transparent !important;
        color: ${_toCssRgba(primaryText)} !important;
      }
      /* Always keep video player UI, seekbar, CC & captions crisp over dark video */
      .html5-video-player,
      .html5-video-player .ytp-caption-segment,
      .html5-video-player .captions-text,
      .html5-video-player .ytp-time-display,
      .html5-video-player .ytp-time-display span,
      .html5-video-player button,
      .player-controls-content,
      .player-controls-content span {
        color: #FFFFFF !important;
      }
      .html5-video-player .ytp-caption-segment {
        background-color: rgba(8, 8, 8, 0.78) !important;
      }
      /* Subscribe, Sign In & filled CTA buttons must ALWAYS have unmistakable solid contrast */
      ytm-subscribe-button-renderer button,
      ytm-subscribe-button-renderer a,
      ytm-subscribe-button-renderer c3-material-button,
      yt-subscribe-button-view-model button,
      yt-subscribe-button-view-model a,
      ytm-slim-owner-renderer button,
      button[aria-label*="Subscribe" i],
      button[aria-label*="Subscribed" i],
      ytm-sign-in-promo-with-background-renderer ytm-button-renderer button,
      ytm-sign-in-promo-with-background-renderer ytm-button-renderer a,
      ytm-sign-in-promo-with-background-renderer button,
      ytm-sign-in-promo-with-background-renderer a,
      ytm-sign-in-promo-with-background-renderer c3-material-button,
      ytm-sign-in-promo-with-background-renderer .ytSpecButtonShapeNextHost,
      ytm-background-promo-renderer ytm-button-renderer button,
      ytm-background-promo-renderer ytm-button-renderer a,
      ytm-background-promo-renderer button,
      ytm-background-promo-renderer a,
      ytm-background-promo-renderer c3-material-button,
      ytm-sign-in-promo-renderer button,
      ytm-sign-in-promo-renderer a,
      ytm-button-renderer a[href*="ServiceLogin" i],
      ytm-button-renderer a[href*="accounts.google" i],
      a[href*="ServiceLogin" i],
      a[href*="accounts.google.com" i],
      .button-renderer[data-style="STYLE_PRIMARY"],
      button[aria-label*="Sign in" i],
      a[aria-label*="Sign in" i],
      button.yt-spec-button-shape-next--filled,
      a.yt-spec-button-shape-next--filled,
      button.yt-spec-button-shape-next--call-to-action,
      a.yt-spec-button-shape-next--call-to-action,
      button.yt-spec-button-shape-next--mono.yt-spec-button-shape-next--filled,
      a.yt-spec-button-shape-next--mono.yt-spec-button-shape-next--filled,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextFilled,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextCallToAction,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextMono.ytSpecButtonShapeNextFilled,
      .ytSpecButtonShapeNextCallToAction.ytSpecButtonShapeNextFilled,
      .ytSpecButtonShapeNextMono.ytSpecButtonShapeNextFilled {
        background: ${_toCssRgba(accent)} !important;
        background-color: ${_toCssRgba(accent)} !important;
        color: ${_toCssRgba(ctaTextColor)} !important;
        -webkit-text-fill-color: ${_toCssRgba(ctaTextColor)} !important;
        border: none !important;
        opacity: 1 !important;
      }
      ytm-subscribe-button-renderer button *,
      ytm-subscribe-button-renderer a *,
      ytm-subscribe-button-renderer c3-material-button *,
      yt-subscribe-button-view-model button *,
      yt-subscribe-button-view-model a *,
      ytm-slim-owner-renderer button *,
      button[aria-label*="Subscribe" i] *,
      button[aria-label*="Subscribed" i] *,
      ytm-sign-in-promo-with-background-renderer ytm-button-renderer button *,
      ytm-sign-in-promo-with-background-renderer ytm-button-renderer a *,
      ytm-sign-in-promo-with-background-renderer button *,
      ytm-sign-in-promo-with-background-renderer a *,
      ytm-sign-in-promo-with-background-renderer c3-material-button *,
      ytm-sign-in-promo-with-background-renderer .ytSpecButtonShapeNextHost *,
      ytm-background-promo-renderer ytm-button-renderer button *,
      ytm-background-promo-renderer ytm-button-renderer a *,
      ytm-background-promo-renderer button *,
      ytm-background-promo-renderer a *,
      ytm-background-promo-renderer c3-material-button *,
      ytm-sign-in-promo-renderer button *,
      ytm-sign-in-promo-renderer a *,
      ytm-button-renderer a[href*="ServiceLogin" i] *,
      ytm-button-renderer a[href*="accounts.google" i] *,
      a[href*="ServiceLogin" i] *,
      a[href*="accounts.google.com" i] *,
      .button-renderer[data-style="STYLE_PRIMARY"] *,
      button[aria-label*="Sign in" i] *,
      a[aria-label*="Sign in" i] *,
      button.yt-spec-button-shape-next--filled *,
      a.yt-spec-button-shape-next--filled *,
      button.yt-spec-button-shape-next--call-to-action *,
      a.yt-spec-button-shape-next--call-to-action *,
      button.yt-spec-button-shape-next--mono.yt-spec-button-shape-next--filled *,
      a.yt-spec-button-shape-next--mono.yt-spec-button-shape-next--filled *,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextFilled *,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextCallToAction *,
      .ytSpecButtonShapeNextHost.ytSpecButtonShapeNextMono.ytSpecButtonShapeNextFilled *,
      .ytSpecButtonShapeNextCallToAction.ytSpecButtonShapeNextFilled *,
      .ytSpecButtonShapeNextMono.ytSpecButtonShapeNextFilled *,
      .ytSpecButtonShapeNextFilled .ytSpecButtonShapeNextButtonTextContent,
      .ytSpecButtonShapeNextFilled .ytSpecButtonShapeNextElevatedContent {
        color: ${_toCssRgba(ctaTextColor)} !important;
        -webkit-text-fill-color: ${_toCssRgba(ctaTextColor)} !important;
        fill: ${_toCssRgba(ctaTextColor)} !important;
        opacity: 1 !important;
      }
      /* Outlined / tonal buttons like Like, Dislike, Share, Comments */
      button.yt-spec-button-shape-next--tonal,
      button.yt-spec-button-shape-next--outline,
      a.yt-spec-button-shape-next--tonal {
        background-color: ${_toCssRgba(chipBg)} !important;
        color: ${_toCssRgba(primaryText)} !important;
      }
      button.yt-spec-button-shape-next--tonal *,
      button.yt-spec-button-shape-next--outline *,
      a.yt-spec-button-shape-next--tonal * {
        color: ${_toCssRgba(primaryText)} !important;
      }
      /* Icons in topbar (excluding YouTube logo), bottom nav, and action bars */
      ytm-mobile-topbar-renderer .topbar-menu-button-avatar-button,
      ytm-mobile-topbar-renderer button:not(:has(ytm-home-logo)):not(:has(ytm-topbar-logo-renderer)):not([aria-label*="YouTube"]),
      ytm-pivot-bar-renderer c3-icon,
      ytm-pivot-bar-renderer yt-icon,
      ytm-pivot-bar-renderer .pivot-bar-item-tab,
      ytm-feed-filter-chip-bar-renderer c3-icon,
      ytm-menu-renderer c3-icon,
      ytm-slim-video-action-bar-renderer button,
      ytm-slim-video-action-bar-renderer c3-icon {
        color: ${_toCssRgba(primaryText)} !important;
        opacity: 1 !important;
      }
      ytm-mobile-topbar-renderer button:not(:has(ytm-home-logo)):not(:has(ytm-topbar-logo-renderer)):not([aria-label*="YouTube"]) svg,
      ytm-mobile-topbar-renderer button:not(:has(ytm-home-logo)):not(:has(ytm-topbar-logo-renderer)):not([aria-label*="YouTube"]) svg path:not([fill="none"]),
      ytm-pivot-bar-renderer svg,
      ytm-pivot-bar-renderer svg path:not([fill="none"]),
      ytm-pivot-bar-renderer svg circle:not([fill="none"]),
      ytm-feed-filter-chip-bar-renderer svg path:not([fill="none"]),
      ytm-menu-renderer svg path:not([fill="none"]),
      ytm-slim-video-action-bar-renderer svg path:not([fill="none"]) {
        fill: ${_toCssRgba(primaryText)} !important;
      }
      ytm-pivot-bar-renderer svg path[stroke]:not([stroke="none"]),
      ytm-mobile-topbar-renderer button:not(:has(ytm-home-logo)):not(:has(ytm-topbar-logo-renderer)):not([aria-label*="YouTube"]) svg path[stroke]:not([stroke="none"]) {
        stroke: ${_toCssRgba(primaryText)} !important;
      }
      /* Preserve YouTube Play red rectangle + white triangle; recolor only wordmark text paths */
      ytm-home-logo svg path[fill="#282828"],
      ytm-home-logo svg path[fill="#212121"],
      ytm-home-logo svg path[fill="#0f0f0f"],
      ytm-home-logo [id*="youtube-paths"] path,
      ytm-topbar-logo-renderer svg path[fill="#282828"],
      ytm-topbar-logo-renderer svg path[fill="#212121"],
      ytm-topbar-logo-renderer [id*="youtube-paths"] path {
        fill: ${_toCssRgba(primaryText)} !important;
      }
      ytm-chip-cloud-chip-renderer[chip-style="STYLE_HOME_FILTER"] .chip-container,
      ytm-chip-cloud-chip-renderer .chip-container {
        background-color: ${_toCssRgba(chipBg)} !important;
        color: ${_toCssRgba(primaryText)} !important;
        border: 1px solid ${_toCssRgba(borderOutline)} !important;
      }
      ytm-chip-cloud-chip-renderer[selected] .chip-container {
        background-color: ${_toCssRgba(accent)} !important;
        color: ${_toCssRgba(onAccent)} !important;
      }
      ytm-chip-cloud-chip-renderer[selected] .chip-container span {
        color: ${_toCssRgba(onAccent)} !important;
      }
      .ytm-autonav-bar,
      ytm-engagement-panel-section-list-renderer,
      ytm-comment-teaser-renderer,
      .comments-entry-point-card,
      dialog,
      .modern-dialog {
        background-color: ${_toCssRgba(cardOverlayBg)} !important;
        color: ${_toCssRgba(primaryText)} !important;
      }
      ytm-video-with-context-renderer,
      ytm-rich-item-renderer,
      ytm-compact-video-renderer,
      ytm-slim-video-metadata-section-renderer,
      ytm-slim-owner-renderer {
        background-color: transparent !important;
      }
    ''';

    final String js = '''
      (function() {
        try {
          var root = document.documentElement;
          if (${isDark ? 'true' : 'false'}) {
            root.setAttribute('dark', '');
            root.style.colorScheme = 'dark';
          } else {
            root.removeAttribute('dark');
            root.style.colorScheme = 'light';
          }

          var cssText = ${jsonEncode(css)};
          var styleId = 'lotus-yt-theme';
          var style = document.getElementById(styleId);
          if (!style) {
            style = document.createElement('style');
            style.id = styleId;
          }
          style.textContent = cssText;
          var mount = document.body || document.documentElement;
          if (style.parentNode !== mount || mount.lastElementChild !== style) {
            mount.appendChild(style);
          }

          window.__lotusThemeTokens = {
            accent: ${jsonEncode(_toCssRgba(accent))},
            ctaText: ${jsonEncode(_toCssRgba(ctaTextColor))},
            primaryText: ${jsonEncode(_toCssRgba(primaryText))},
            secondaryText: ${jsonEncode(_toCssRgba(secondaryText))},
            cssText: cssText
          };

          function styleButtonContrast(btn, bg, fg) {
            if (!btn || !btn.style) return;
            btn.style.setProperty('background', bg, 'important');
            btn.style.setProperty('background-color', bg, 'important');
            btn.style.setProperty('color', fg, 'important');
            btn.style.setProperty('-webkit-text-fill-color', fg, 'important');
            btn.style.setProperty('border', 'none', 'important');
            btn.style.setProperty('opacity', '1', 'important');
            var inner = btn.querySelectorAll('*');
            for (var i = 0; i < inner.length; i++) {
              var ch = inner[i];
              if (!ch || !ch.style) continue;
              var cls = (ch.className && typeof ch.className === 'string') ? ch.className : '';
              if (cls.indexOf('TouchFeedback') !== -1 || cls.indexOf('touch-feedback') !== -1) {
                ch.style.setProperty('background-color', 'transparent', 'important');
                ch.style.setProperty('z-index', '0', 'important');
                continue;
              }
              ch.style.setProperty('color', fg, 'important');
              ch.style.setProperty('-webkit-text-fill-color', fg, 'important');
              ch.style.setProperty('fill', fg, 'important');
              ch.style.setProperty('opacity', '1', 'important');
              if (cls.indexOf('ButtonTextContent') !== -1 || cls.indexOf('ElevatedContent') !== -1) {
                ch.style.setProperty('position', 'relative', 'important');
                ch.style.setProperty('z-index', '2', 'important');
              }
            }
          }

          window.__lotusApplyThemeContrast = function() {
            try {
              var t = window.__lotusThemeTokens;
              if (!t) return;

              var selectors = [
                'ytm-sign-in-promo-with-background-renderer button',
                'ytm-sign-in-promo-with-background-renderer a',
                'ytm-sign-in-promo-with-background-renderer c3-material-button',
                'ytm-sign-in-promo-with-background-renderer .ytSpecButtonShapeNextHost',
                'ytm-background-promo-renderer button',
                'ytm-background-promo-renderer a',
                'ytm-sign-in-promo-renderer button',
                'ytm-sign-in-promo-renderer a',
                'ytm-subscribe-button-renderer button',
                'ytm-subscribe-button-renderer a',
                'ytm-subscribe-button-renderer c3-material-button',
                'yt-subscribe-button-view-model button',
                'yt-subscribe-button-view-model a',
                '.ytSpecButtonShapeNextFilled',
                '.yt-spec-button-shape-next--filled',
                '.button-renderer[data-style="STYLE_PRIMARY"]',
                'a[href*="ServiceLogin"]',
                'a[href*="accounts.google.com"]',
                'button[aria-label*="Sign in" i]',
                'a[aria-label*="Sign in" i]'
              ].join(',');

              var matched = document.querySelectorAll(selectors);
              for (var i = 0; i < matched.length; i++) {
                var el = matched[i];
                if (el.closest && el.closest('ytm-mobile-topbar-renderer')) continue;
                styleButtonContrast(el, t.accent, t.ctaText);
              }

              // Also inspect shadow roots on promo / button web components if present.
              var shadowHosts = document.querySelectorAll(
                'ytm-sign-in-promo-with-background-renderer, ytm-background-promo-renderer, yt-button-shape, c3-material-button, ytm-subscribe-button-renderer, yt-subscribe-button-view-model'
              );
              for (var j = 0; j < shadowHosts.length; j++) {
                var hostEl = shadowHosts[j];
                if (!hostEl.shadowRoot) continue;
                var sr = hostEl.shadowRoot;
                var srStyle = sr.getElementById('lotus-shadow-theme');
                if (!srStyle) {
                  srStyle = document.createElement('style');
                  srStyle.id = 'lotus-shadow-theme';
                  sr.appendChild(srStyle);
                }
                srStyle.textContent = t.cssText;
                var srBtns = sr.querySelectorAll('button, a, .ytSpecButtonShapeNextHost, .ytSpecButtonShapeNextFilled');
                for (var k = 0; k < srBtns.length; k++) {
                  styleButtonContrast(srBtns[k], t.accent, t.ctaText);
                }
              }
            } catch (e) {}
          };

          window.__lotusApplyThemeContrast();

          if (!window.__lotusThemeObserverInstalled) {
            window.__lotusThemeObserverInstalled = true;
            var scheduled = false;
            var themeObs = new MutationObserver(function() {
              if (scheduled) return;
              scheduled = true;
              requestAnimationFrame(function() {
                scheduled = false;
                if (window.__lotusApplyThemeContrast) {
                  window.__lotusApplyThemeContrast();
                }
              });
            });
            themeObs.observe(document.documentElement || document.body, {
              childList: true,
              subtree: true
            });
          }
        } catch (e) {}
      })();
    ''';

    try {
      await controller.evaluateJavascript(source: js);
      await _injectYouTubeShareBridge(controller);
    } catch (_) {}
  }

  static const String _earlyStreamCaptureJs = r'''
    (function() {
      if (window.__lotusEarlyCaptureInstalled) return;
      window.__lotusEarlyCaptureInstalled = true;

      window.__lotusSeenStreams = window.__lotusSeenStreams || {};
      window.__lotusForwardStream = function(rawUrl, pageHref) {
        try {
          if (!rawUrl || typeof rawUrl !== 'string') return;
          if (rawUrl.indexOf('googlevideo.com/videoplayback') === -1) return;
          if (rawUrl.indexOf('sabr=') !== -1) return;
          var hasAudioMime = rawUrl.indexOf('mime=audio') !== -1 ||
              rawUrl.indexOf('mime%3Daudio') !== -1;
          var hasItag18 = rawUrl.indexOf('itag=18') !== -1 ||
              rawUrl.indexOf('itag%3D18') !== -1;
          var hasAudioItag = /itag(?:%3D|=)(139|140|141|171|249|250|251|258|325|326)(&|$)/.test(rawUrl);
          var hasPot = rawUrl.indexOf('pot=') !== -1;
          if (!hasAudioMime && !hasItag18 && !hasAudioItag && !hasPot) {
            return;
          }
          var key = rawUrl.split('&range=')[0].split('&rn=')[0];
          if (window.__lotusSeenStreams[key]) return;
          window.__lotusSeenStreams[key] = true;
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            window.flutter_inappwebview.callHandler('lotusCaptureStream', {
              url: rawUrl,
              pageUrl: pageHref || window.location.href
            });
          }
        } catch (e) {}
      };

      // Passively report audible in-page video play/pause/ended transitions so
      // Lotus Player pauses music during videos and resumes when they stop.
      var lastReportedVideoPlaying = null;
      function checkVideoAudioState() {
        try {
          var vids = document.querySelectorAll('video');
          var playingAudible = false;
          for (var i = 0; i < vids.length; i++) {
            var v = vids[i];
            if (!v.paused && !v.ended && !v.muted && v.volume > 0) {
              playingAudible = true;
              break;
            }
          }
          if (playingAudible !== lastReportedVideoPlaying) {
            lastReportedVideoPlaying = playingAudible;
            if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
              window.flutter_inappwebview.callHandler('lotusVideoPlaybackState', {
                playing: playingAudible
              });
            }
          }
        } catch (e) {}
      }
      ['play', 'playing', 'pause', 'ended', 'emptied', 'volumechange'].forEach(function(evt) {
        document.addEventListener(evt, checkVideoAudioState, true);
      });

      if (window.fetch) {
        var origFetch = window.fetch;
        window.fetch = function(input, init) {
          try {
            var u = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
            window.__lotusForwardStream(u, window.location.href);
          } catch (e) {}
          return origFetch.apply(this, arguments);
        };
      }

      if (window.XMLHttpRequest && window.XMLHttpRequest.prototype) {
        var origOpen = window.XMLHttpRequest.prototype.open;
        window.XMLHttpRequest.prototype.open = function(method, url) {
          try {
            window.__lotusForwardStream(url, window.location.href);
          } catch (e) {}
          return origOpen.apply(this, arguments);
        };
      }

      try {
        var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (desc && desc.set) {
          var origSet = desc.set;
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: desc.enumerable,
            get: desc.get,
            set: function(val) {
              try {
                if (typeof val === 'string' && val.indexOf('blob:') !== 0) {
                  window.__lotusForwardStream(val, window.location.href);
                }
              } catch (e) {}
              return origSet.call(this, val);
            }
          });
        }
      } catch (e) {}
    })();
  ''';

  Future<void> _injectYouTubeShareBridge(
    InAppWebViewController controller,
  ) async {
    const String bridgeJs = r'''
      (function() {
        if (window.__lotusShareHookInstalled) return;
        window.__lotusShareHookInstalled = true;

        var lastDispatchedKey = '';
        var lastDispatchedTime = 0;

        function notifyLotusShare(rawUrl, rawTitle) {
          var url = (rawUrl || window.location.href || '').trim();
          if (!url || (url.indexOf('#bottom-sheet') !== -1 && window.location.href === url)) {
            var canon = document.querySelector('link[rel="canonical"]');
            if (canon && canon.href) url = canon.href;
          }
          var now = Date.now();
          if (url === lastDispatchedKey && (now - lastDispatchedTime) < 800) return;
          lastDispatchedKey = url;
          lastDispatchedTime = now;
          try {
            if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
              window.flutter_inappwebview.callHandler('lotusOpenShare', {
                url: url,
                title: (rawTitle || document.title || 'YouTube').trim()
              });
            }
          } catch (e) {}
        }

        try {
          Object.defineProperty(navigator, 'share', {
            configurable: true,
            writable: true,
            value: function(data) {
              var d = data || {};
              notifyLotusShare(
                d.url || window.location.href,
                d.title || d.text || document.title
              );
              return Promise.resolve();
            }
          });
        } catch (e) {}

        var lastContextUrl = '';
        var lastContextTitle = '';
        document.addEventListener('click', function(ev) {
          try {
            var el = ev.target;
            if (!el || !el.closest) return;
            var card = el.closest(
              'ytm-video-with-context-renderer, ytm-rich-item-renderer, ' +
              'ytm-compact-video-renderer, ytm-reel-item-renderer, ' +
              'ytm-playlist-video-renderer'
            );
            if (card) {
              var a = card.querySelector('a[href*="/watch"], a[href*="/shorts/"], a[href*="youtu.be/"]');
              if (a && a.href) lastContextUrl = a.href;
              var h = card.querySelector('h3, h4, .media-item-headline, .compact-media-item-headline');
              if (h && h.innerText) lastContextTitle = h.innerText.trim();
            }
          } catch (e) {}
        }, true);

        var lastPanelHandled = 0;
        function extractYouTubeUrlFromContainer(rootEl) {
          if (!rootEl) return '';
          var linkEl = rootEl.querySelector(
            'input[value*="youtu"], a[href*="youtu.be/"], a[href*="youtube.com/watch"], a[href*="youtube.com/shorts"]'
          );
          if (linkEl) {
            return (linkEl.value || linkEl.href || '').trim();
          }
          var txt = rootEl.innerText || rootEl.textContent || '';
          var m = txt.match(/https?:\/\/(?:youtu\.be\/|(?:www\.|m\.)?youtube\.com\/(?:watch|shorts|live))[^\s"'<>]+/i);
          return (m && m[0]) ? m[0].trim() : '';
        }

        function checkAndInterceptSharePanel() {
          try {
            var now = Date.now();
            if ((now - lastPanelHandled) < 700) return;

            var candidatePanels = document.querySelectorAll(
              'ytm-unified-share-panel-renderer, .ytm-unified-share-panel-renderer, ' +
              'ytm-share-sheet-renderer, bottom-sheet-container, dialog, .modern-dialog, [role="dialog"]'
            );

            var targetPanel = null;
            var shareLink = '';
            for (var i = 0; i < candidatePanels.length; i++) {
              var p = candidatePanels[i];
              var text = (p.innerText || '').trim();
              if (!text) continue;
              var foundLink = extractYouTubeUrlFromContainer(p);
              var isUnified = p.matches && p.matches('ytm-unified-share-panel-renderer, .ytm-unified-share-panel-renderer, ytm-share-sheet-renderer');
              var hasShareLinkOrTargets =
                  /youtu\.be\//i.test(foundLink) ||
                  /^(?:Share|مشاركة)\b/i.test(text) ||
                  /(whatsapp|facebook|reddit|copy link|نسخ الرابط)/i.test(text);
              if (isUnified || hasShareLinkOrTargets) {
                targetPanel = p;
                shareLink = foundLink;
                break;
              }
            }

            if (!targetPanel) return;
            if (!shareLink) {
              shareLink = lastContextUrl || window.location.href;
            }

            var shareTitle = lastContextTitle || document.title || 'YouTube';
            lastPanelHandled = now;

            var closeBtn = document.querySelector(
              'c3-overlay.bottom-sheet-overlay, .dialog-scrim, c3-overlay, .bottom-sheet-scrim, bottom-sheet-container .close-button, button[aria-label="Close" i]'
            );
            if (closeBtn) {
              closeBtn.click();
            } else if ((window.location.hash || '').indexOf('bottom-sheet') !== -1) {
              window.history.back();
            }

            notifyLotusShare(shareLink, shareTitle);
          } catch (e) {}
        }

        window.addEventListener('hashchange', function() {
          setTimeout(checkAndInterceptSharePanel, 120);
        });

        var obs = new MutationObserver(function() {
          checkAndInterceptSharePanel();
        });
        obs.observe(document.documentElement || document.body, {
          childList: true,
          subtree: true
        });

        // Periodically scan active media elements & performance entries for googlevideo.com URLs.
        function scanLoadedResources() {
          try {
            var fwd = window.__lotusForwardStream;
            if (!fwd) return;
            var vids = document.querySelectorAll('video, audio');
            for (var i = 0; i < vids.length; i++) {
              var s = vids[i].currentSrc || vids[i].src;
              if (s && s.indexOf('blob:') !== 0) fwd(s, window.location.href);
            }
            if (window.performance && performance.getEntriesByType) {
              var entries = performance.getEntriesByType('resource');
              for (var j = 0; j < entries.length; j++) {
                fwd(entries[j].name, window.location.href);
              }
            }
          } catch (e) {}
        }
        window.__lotusScanStreamsNow = scanLoadedResources;
        scanLoadedResources();
        setInterval(scanLoadedResources, 1500);
      })();
    ''';

    try {
      await controller.evaluateJavascript(source: _earlyStreamCaptureJs);
      await controller.evaluateJavascript(source: bridgeJs);
    } catch (_) {}
  }

  void _openLotusShareSheet({String? rawUrl, String? title}) {
    if (!mounted) return;
    final DateTime now = DateTime.now();
    if (_lastShareOpenedAt != null &&
        now.difference(_lastShareOpenedAt!).inMilliseconds < 650) {
      return;
    }
    _lastShareOpenedAt = now;

    final String effectiveUrl = (rawUrl != null && rawUrl.trim().isNotEmpty)
        ? rawUrl.trim()
        : (_detectedVideoId != null
            ? 'https://youtu.be/$_detectedVideoId'
            : _currentUrl);
    final String effectiveTitle =
        (title != null && title.trim().isNotEmpty) ? title.trim() : _pageTitle;

    unawaited(
      LotusYouTubeShareSheet.show(
        context,
        url: effectiveUrl,
        title: effectiveTitle,
      ),
    );
  }

  InAppWebViewSettings _buildWebViewSettings({required bool isDark}) {
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      domStorageEnabled: true,
      databaseEnabled: true,
      mediaPlaybackRequiresUserGesture: false,
      allowsInlineMediaPlayback: true,
      thirdPartyCookiesEnabled: true,
      sharedCookiesEnabled: true,
      javaScriptCanOpenWindowsAutomatically: true,
      supportMultipleWindows: true,
      useShouldOverrideUrlLoading: true,
      useShouldInterceptRequest: true,
      useHybridComposition: true,
      transparentBackground: true,
      underPageBackgroundColor: _theme.isWhitanianaActive
          ? LotusColors.whitanianaPureWhite
          : const Color(0xFF060812),
      builtInZoomControls: false,
      displayZoomControls: false,
      mixedContentMode: MixedContentMode.MIXED_CONTENT_COMPATIBILITY_MODE,
      userAgent: _mobileUserAgent,
      algorithmicDarkeningAllowed: isDark,
    );
  }

  Future<void> _configureCookiesAndLoad({
    required InAppWebViewController controller,
    required bool isDark,
  }) async {
    try {
      await _syncYouTubePrefCookie(isDark: isDark);
      await CookieManager.instance().getCookies(url: WebUri(_homeUrl));
    } catch (_) {}
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(_homeUrl)),
      );
    } catch (_) {}
  }

  bool _isAuthHost(Uri? uri) {
    if (uri == null) return false;
    final String host = uri.host.toLowerCase();
    return host.contains('accounts.google.') ||
        host.contains('accounts.youtube.') ||
        host.contains('myaccount.google.');
  }

  Future<void> _maybeHandlePostSignInRedirect(
    InAppWebViewController controller,
    WebUri? rawUri,
  ) async {
    if (rawUri == null) return;
    final Uri uri = rawUri;
    final String host = uri.host.toLowerCase();
    final String path = uri.path.toLowerCase();

    if (_isAuthHost(uri)) {
      _sawAuthFlow = true;
    }

    try {
      await CookieManager.instance().getCookies(url: WebUri(_homeUrl));
    } catch (_) {}

    if (_sawAuthFlow &&
        ((host.contains('accounts.youtube.') && path.contains('setsid')) ||
            (host.contains('accounts.google.') &&
                (path.contains('checkcookie') ||
                    path.contains('signin/confirm'))))) {
      final String? continueParam = uri.queryParameters['continue'];
      final String target = (continueParam != null &&
              continueParam.startsWith('http') &&
              continueParam.contains('youtube.com'))
          ? continueParam
          : _homeUrl;
      _authRedirectTimer?.cancel();
      _authRedirectTimer = Timer(const Duration(milliseconds: 450), () async {
        if (!mounted || _webViewController == null) return;
        try {
          final WebUri? latest = await _webViewController?.getUrl();
          if (latest != null && _isAuthHost(latest)) {
            _sawAuthFlow = false;
            await _webViewController?.loadUrl(
              urlRequest: URLRequest(url: WebUri(target)),
            );
          }
        } catch (_) {}
      });
      return;
    }

    if (_sawAuthFlow && host.contains('youtube.com') && !_isAuthHost(uri)) {
      _sawAuthFlow = false;
      _authRedirectTimer?.cancel();
      if (path.contains('signin') ||
          uri.queryParameters.containsKey('persist_app')) {
        unawaited(
          controller.loadUrl(urlRequest: URLRequest(url: WebUri(_homeUrl))),
        );
      } else {
        try {
          final List<Cookie> ytCookies =
              await CookieManager.instance().getCookies(url: WebUri(_homeUrl));
          final bool hasSessionCookie = ytCookies.any(
            (Cookie c) =>
                c.name == 'SID' ||
                c.name == 'SAPISID' ||
                c.name == 'LOGIN_INFO' ||
                c.name == '__Secure-3PSID',
          );
          if (hasSessionCookie) {
            if (mounted) setState(() {});
            final dynamic stillShowsSignIn =
                await controller.evaluateJavascript(
              source: '''
                (function() {
                  var btn = document.querySelector('a[href*="ServiceLogin"], ytm-topbar-menu-button-renderer a[href*="accounts.google"]');
                  return btn !== null;
                })();
              ''',
            );
            if (stillShowsSignIn == true) {
              await controller.loadUrl(
                urlRequest: URLRequest(url: WebUri(_homeUrl)),
              );
            }
          }
        } catch (_) {}
      }
    }
  }

  Future<void> _updateNavigationSnapshot(String? rawUrl) async {
    final String nextUrl =
        (rawUrl != null && rawUrl.isNotEmpty) ? rawUrl : _currentUrl;
    final bool isShorts = LotusYouTubeService.isShortsUrl(nextUrl);
    final String? videoId =
        isShorts ? null : LotusYouTubeService.extractVideoId(nextUrl);

    if (!mounted) return;
    setState(() {
      _currentUrl = nextUrl;
      _detectedVideoId = videoId;
    });
  }

  /// Device system back button goes back in WebView history before leaving YouTubeScreen.
  Future<void> _handleSystemBackNavigation() async {
    HapticFeedback.lightImpact();
    final InAppWebViewController? controller = _webViewController;
    if (controller != null) {
      try {
        if (await controller.canGoBack()) {
          await controller.goBack();
          return;
        }
      } catch (_) {}
    }
    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  /// Top-bar Home icon confirms exit and returns immediately to Lotus Player Home screen.
  Future<void> _confirmAndExitToLotusHome() async {
    HapticFeedback.lightImpact();
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ThemeData theme = Theme.of(dialogContext);
        final ColorScheme colorScheme = theme.colorScheme;
        final TextTheme textTheme = theme.textTheme;
        final Color accent = colorScheme.primary;
        final bool isWhitaniana = _theme.isWhitanianaActive;

        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(horizontal: 28),
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(
                color: isWhitaniana
                    ? colorScheme.outline
                    : accent.withValues(alpha: 0.45),
                width: 1.1,
              ),
              boxShadow: isWhitaniana
                  ? LotusDecorations.whitanianaCardShadow()
                  : LotusDecorations.glowShadow(
                      accent,
                      intensity: 0.22,
                      blur: 20,
                    ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    SizedBox(
                      width: 28,
                      height: 28,
                      child: Image.asset(
                        'assets/icons/home_icon.png',
                        fit: BoxFit.contain,
                        errorBuilder: (BuildContext _, Object __,
                                StackTrace? ___) =>
                            Icon(Icons.home_rounded, color: accent, size: 24),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Exit YouTube?',
                        style: textTheme.titleLarge?.copyWith(
                          color: colorScheme.onSurface,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  'Return to Lotus Player home screen?',
                  style: textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      onPressed: () => Navigator.of(dialogContext).pop(false),
                      style: TextButton.styleFrom(
                        foregroundColor: colorScheme.onSurfaceVariant,
                      ),
                      child: const Text('Stay'),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      onPressed: () => Navigator.of(dialogContext).pop(true),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: colorScheme.onPrimary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      child: const Text('Exit'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    if (confirmed == true && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _handleRefresh() async {
    HapticFeedback.selectionClick();
    if (mounted) {
      setState(() {
        _loadErrorMessage = null;
        _isLoading = true;
        _loadProgress = 0.15;
      });
    }
    try {
      await _webViewController?.reload();
    } catch (_) {}
  }

  Future<void> _handleGoHome() async {
    HapticFeedback.selectionClick();
    if (mounted) {
      setState(() {
        _loadErrorMessage = null;
        _currentUrl = _homeUrl;
        _detectedVideoId = null;
      });
    }
    try {
      await _webViewController?.loadUrl(
        urlRequest: URLRequest(url: WebUri(_homeUrl)),
      );
    } catch (_) {}
  }

  Future<void> _handleOpenDownloadSheet() async {
    if (LotusYouTubeService.isShortsUrl(_currentUrl)) return;
    final String? videoId = _detectedVideoId;
    if (videoId == null) return;
    HapticFeedback.mediumImpact();
    try {
      await _webViewController?.evaluateJavascript(
        source:
            'if (window.__lotusScanStreamsNow) window.__lotusScanStreamsNow();',
      );
    } catch (_) {}
    if (!mounted) return;
    LotusYouTubeDownloadSheet.show(
      context,
      videoId: videoId,
      fallbackTitle: _pageTitle,
    );
  }

  /// Streams a passively captured `googlevideo.com` URL using Chromium's own
  /// `fetch()` inside the active WebView so TLS/HTTP2 and origin match cleanly.
  Future<bool> _fetchStreamInsideWebView({
    required String url,
    required File destination,
    required int expectedBytes,
    required void Function(double fraction) onProgress,
    required bool Function() isCancelled,
  }) async {
    final InAppWebViewController? controller = _webViewController;
    if (controller == null || isCancelled()) return false;

    final String transferId =
        'tx_${DateTime.now().microsecondsSinceEpoch}';
    final Completer<bool> completer = Completer<bool>();
    final IOSink sink = destination.openWrite(mode: FileMode.writeOnly);
    _webViewTransfers[transferId] = (
      sink: sink,
      expectedBytes: expectedBytes,
      writtenBytes: 0,
      completer: completer,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );

    final String js = '''
      (function() {
        var txId = ${jsonEncode(transferId)};
        var targetUrl = ${jsonEncode(url)};
        var post = function(payload) {
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            return window.flutter_inappwebview.callHandler('lotusFetchChunk', payload);
          }
          return Promise.resolve(false);
        };
        var toB64 = function(bytes) {
          var binary = '';
          for (var i = 0; i < bytes.length; i += 0x8000) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          }
          return btoa(binary);
        };
        (async function() {
          try {
            var res = await fetch(targetUrl, { credentials: 'omit' });
            if (!res.ok || !res.body) {
              await post({ id: txId, done: true, ok: false, status: res.status });
              return;
            }
            var totalHdr = parseInt(res.headers.get('content-length') || '0', 10) || 0;
            var reader = res.body.getReader();
            var acc = new Uint8Array(0);
            var CHUNK = 49152;
            while (true) {
              var step = await reader.read();
              if (step.done) break;
              var part = step.value;
              var merged = new Uint8Array(acc.length + part.length);
              merged.set(acc, 0);
              merged.set(part, acc.length);
              acc = merged;
              while (acc.length >= CHUNK) {
                var slice = acc.subarray(0, CHUNK);
                acc = acc.subarray(CHUNK);
                var keepGoing = await post({
                  id: txId,
                  b64: toB64(slice),
                  total: totalHdr,
                  done: false
                });
                if (keepGoing === false) {
                  try { await reader.cancel(); } catch (_) {}
                  return;
                }
              }
            }
            if (acc.length > 0) {
              await post({ id: txId, b64: toB64(acc), total: totalHdr, done: false });
            }
            await post({ id: txId, done: true, ok: true, total: totalHdr });
          } catch (e) {
            await post({ id: txId, done: true, ok: false, error: String(e) });
          }
        })();
      })();
    ''';

    try {
      await controller.evaluateJavascript(source: js);
      return await completer.future.timeout(
        const Duration(minutes: 4),
        onTimeout: () => false,
      );
    } catch (_) {
      return false;
    } finally {
      final transfer = _webViewTransfers.remove(transferId);
      if (transfer != null) {
        try {
          await transfer.sink.close();
        } catch (_) {}
      }
    }
  }

  /// Opens the Google sign-in flow inside the in-app WebView so the service can
  /// attach session cookies / SAPISIDHASH to media requests.
  Future<void> _openAccountSignIn() async {
    final InAppWebViewController? controller = _webViewController;
    if (controller == null) return;
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(
          url: WebUri(
            'https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fm.youtube.com%2F',
          ),
        ),
      );
    } catch (_) {}
  }

  bool _isAllowedInAppUrl(Uri uri) {
    final String scheme = uri.scheme.toLowerCase();
    if (scheme == 'about' || scheme == 'blob' || scheme == 'data') {
      return true;
    }
    if (scheme != 'http' && scheme != 'https') {
      return false;
    }
    final String host = uri.host.toLowerCase();
    if (_isExternalShareUri(uri)) {
      return false;
    }
    return host.contains('youtube.') ||
        host.contains('youtu.be') ||
        host.contains('youtube-nocookie.') ||
        host == 'google.com' ||
        host.contains('.google.') ||
        host.contains('gstatic.com') ||
        host.contains('googleusercontent.com') ||
        host.contains('googleapis.com') ||
        host.contains('ggpht.com') ||
        host == 'g.co' ||
        host.endsWith('.withgoogle.com');
  }

  bool _isExternalShareUri(Uri uri) {
    final String scheme = uri.scheme.toLowerCase();
    if (scheme == 'whatsapp' ||
        scheme == 'tg' ||
        scheme == 'mailto' ||
        scheme == 'sms' ||
        scheme == 'fb-messenger') {
      return true;
    }
    final String host = uri.host.toLowerCase();
    final String path = uri.path.toLowerCase();
    return host == 'wa.me' ||
        host.endsWith('whatsapp.com') ||
        host == 't.me' ||
        (host.contains('facebook.com') &&
            (path.contains('sharer') || path.contains('dialog/share'))) ||
        host.contains('twitter.com') ||
        host == 'x.com' ||
        host.contains('linkedin.com') ||
        host.contains('pinterest.com') ||
        (host.contains('reddit.com') && path.contains('submit'));
  }

  Future<bool> _tryLaunchExternalShareUri(Uri uri) async {
    try {
      if (_isExternalShareUri(uri)) {
        return await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      if (uri.scheme.toLowerCase() == 'intent') {
        final String? fallback = _extractFallbackHttpFromIntentUri(uri.toString());
        if (fallback != null) {
          final Uri? fallbackUri = Uri.tryParse(fallback);
          if (fallbackUri != null && _isExternalShareUri(fallbackUri)) {
            return await launchUrl(
              fallbackUri,
              mode: LaunchMode.externalApplication,
            );
          }
        }
      }
    } catch (_) {}
    return false;
  }

  String? _extractFallbackHttpFromIntentUri(String raw) {
    final RegExp fallbackRegex = RegExp(r'S\.browser_fallback_url=([^;]+)');
    final Match? m = fallbackRegex.firstMatch(raw);
    if (m != null) {
      final String decoded = Uri.decodeComponent(m.group(1) ?? '');
      if (decoded.startsWith('http://') || decoded.startsWith('https://')) {
        return decoded;
      }
    }
    if (raw.startsWith('vnd.youtube:')) {
      final String idPart = raw
          .replaceFirst('vnd.youtube://', '')
          .replaceFirst('vnd.youtube:', '')
          .split('?')
          .first
          .split('/')
          .last;
      if (idPart.isNotEmpty) {
        return 'https://m.youtube.com/watch?v=$idPart';
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final double bottomSystemInset = MediaQuery.paddingOf(context).bottom;
    final double safeBottomPadding =
        bottomSystemInset > 0 ? bottomSystemInset + 6.0 : 16.0;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        unawaited(_handleSystemBackNavigation());
      },
      child: ListenableBuilder(
        listenable: _theme,
        builder: (BuildContext context, _) {
          final ThemeData theme = Theme.of(context);
          final ColorScheme colorScheme = theme.colorScheme;
          final TextTheme textTheme = theme.textTheme;
          final bool isDark = theme.brightness == Brightness.dark;
          final bool isWhitaniana = _theme.isWhitanianaActive;
          final Color accent = colorScheme.primary;
          final Color secondaryAccent = colorScheme.secondary;
          final LinearGradient activeGradient = _theme.activeGradient;
          final bool isShortsPage = LotusYouTubeService.isShortsUrl(_currentUrl);
          final bool showDownloadBar =
              !isShortsPage && (_detectedVideoId != null || !_hasWebViewPlatform);
          final double dockedBarHeight = 46.0 + 8.0 + safeBottomPadding;

          final SystemUiOverlayStyle overlayStyle = SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness:
                isDark ? Brightness.light : Brightness.dark,
            statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
            systemNavigationBarColor: isWhitaniana
                ? LotusColors.whitanianaBottomBarBg
                : Colors.black,
            systemNavigationBarIconBrightness:
                isDark ? Brightness.light : Brightness.dark,
            systemNavigationBarDividerColor: isWhitaniana
                ? LotusColors.whitanianaBottomBarBorder
                : Colors.transparent,
          );

          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: overlayStyle,
            child: LotusStarryNightBackdrop(
              child: LotusMoodMatrixBackdrop(
                child: Scaffold(
                  backgroundColor: _theme.backgroundColor,
                  body: Stack(
                    children: <Widget>[
                      Column(
                        children: <Widget>[
                          SafeArea(
                            bottom: false,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                _buildHeader(
                                  colorScheme: colorScheme,
                                  textTheme: textTheme,
                                  isWhitaniana: isWhitaniana,
                                ),
                                _buildProgressIndicator(
                                  colorScheme: colorScheme,
                                  activeGradient: activeGradient,
                                ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: Padding(
                              padding: EdgeInsets.only(
                                bottom: showDownloadBar
                                    ? dockedBarHeight
                                    : bottomSystemInset,
                              ),
                              child: Stack(
                                children: <Widget>[
                                  Positioned.fill(
                                    child: _hasWebViewPlatform
                                        ? _buildLiveWebView(isDark: isDark)
                                        : _buildFallbackTestSurface(
                                            colorScheme: colorScheme,
                                            textTheme: textTheme,
                                            accent: accent,
                                            secondaryAccent: secondaryAccent,
                                            isWhitaniana: isWhitaniana,
                                          ),
                                  ),
                                  if (_loadErrorMessage != null)
                                    Positioned.fill(
                                      child: _buildOfflineErrorOverlay(
                                        colorScheme: colorScheme,
                                        textTheme: textTheme,
                                        accent: accent,
                                        isWhitaniana: isWhitaniana,
                                      ),
                                    ),
                                  Positioned(
                                    left: 12,
                                    right: 12,
                                    bottom: 8,
                                    child: ValueListenableBuilder<
                                        LotusYouTubeDownloadState>(
                                      valueListenable:
                                          _ytService.downloadStateNotifier,
                                      builder: (
                                        BuildContext context,
                                        LotusYouTubeDownloadState dlState,
                                        _,
                                      ) {
                                        if (dlState.phase ==
                                            LotusYouTubeDownloadPhase.idle) {
                                          return const SizedBox.shrink();
                                        }
                                        return _buildDownloadStatusCard(
                                          dlState: dlState,
                                          colorScheme: colorScheme,
                                          textTheme: textTheme,
                                          activeGradient: activeGradient,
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
                        ],
                      ),
                      if (showDownloadBar)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: _buildDockedDownloadBar(
                            colorScheme: colorScheme,
                            activeGradient: activeGradient,
                            accent: accent,
                            isWhitaniana: isWhitaniana,
                            safeBottomPadding: safeBottomPadding,
                            hasDetectedVideo: _detectedVideoId != null,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildHeader({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required bool isWhitaniana,
  }) {
    final Color accent = colorScheme.primary;

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: _theme.surfaceColor,
        border: Border(
          bottom: BorderSide(
            color: isWhitaniana
                ? colorScheme.outline
                : accent.withValues(alpha: 0.22),
            width: 0.9,
          ),
        ),
      ),
      child: Row(
        children: <Widget>[
          _LotusHomeExitButton(
            onTap: () => unawaited(_confirmAndExitToLotusHome()),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainer,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: _detectedVideoId != null
                      ? accent.withValues(alpha: 0.55)
                      : colorScheme.outline,
                  width: 0.9,
                ),
                boxShadow: isWhitaniana
                    ? LotusDecorations.whitanianaCardShadow()
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const LotusYouTubeIcon(size: 16),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _pageTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleMedium?.copyWith(
                            color: colorScheme.onSurface,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: <Widget>[
                      Icon(
                        _detectedVideoId != null
                            ? Icons.check_circle_rounded
                            : Icons.lock_outline_rounded,
                        size: 11,
                        color: accent,
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          _detectedVideoId != null
                              ? 'Video Ready • $_currentUrl'
                              : _currentUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          _HeaderActionButton(
            icon: Icons.home_rounded,
            tooltip: 'YouTube Home',
            onTap: _handleGoHome,
          ),
          const SizedBox(width: 6),
          _HeaderActionButton(
            icon: Icons.refresh_rounded,
            tooltip: 'Refresh Page',
            onTap: _handleRefresh,
          ),
        ],
      ),
    );
  }

  Widget _buildProgressIndicator({
    required ColorScheme colorScheme,
    required LinearGradient activeGradient,
  }) {
    if (!_isLoading) {
      return const SizedBox(height: 2.5);
    }

    return SizedBox(
      height: 2.5,
      width: double.infinity,
      child: Stack(
        children: <Widget>[
          Container(color: colorScheme.surfaceContainerHighest),
          FractionallySizedBox(
            widthFactor: _loadProgress.clamp(0.05, 1.0),
            child: Container(
              decoration: BoxDecoration(
                gradient: activeGradient,
                boxShadow: LotusDecorations.glowShadow(
                  colorScheme.primary,
                  intensity: 0.45,
                  blur: 8,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLiveWebView({required bool isDark}) {
    _lastAppliedWebDark = isDark;
    _lastAppliedThemeSignature ??=
        '${_theme.selectedThemeId}_${isDark}_${_theme.primaryAccent.toARGB32()}';

    return InAppWebView(
      initialSettings: _buildWebViewSettings(isDark: isDark),
      initialUserScripts: UnmodifiableListView<UserScript>(<UserScript>[
        UserScript(
          source: _earlyStreamCaptureJs,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        ),
      ]),
      pullToRefreshController: _pullToRefreshController,
      onWebViewCreated: (InAppWebViewController controller) {
        _webViewController = controller;
        controller.addJavaScriptHandler(
          handlerName: 'lotusOpenShare',
          callback: (List<dynamic> args) {
            String? rawUrl;
            String? title;
            if (args.isNotEmpty && args.first is Map) {
              final Map<dynamic, dynamic> payload =
                  args.first as Map<dynamic, dynamic>;
              rawUrl = payload['url']?.toString();
              title = payload['title']?.toString();
            }
            _openLotusShareSheet(rawUrl: rawUrl, title: title);
          },
        );
        controller.addJavaScriptHandler(
          handlerName: 'lotusCaptureStream',
          callback: (List<dynamic> args) {
            if (args.isEmpty || args.first is! Map) return;
            final Map<dynamic, dynamic> payload =
                args.first as Map<dynamic, dynamic>;
            final String? streamUrl = payload['url']?.toString();
            final String? pageUrl = payload['pageUrl']?.toString();
            final String? vid =
                LotusYouTubeService.extractVideoId(pageUrl ?? _currentUrl) ??
                    _detectedVideoId;
            if (vid != null && streamUrl != null && streamUrl.isNotEmpty) {
              unawaited(
                _ytService.registerLiveWebViewStream(
                  videoId: vid,
                  rawUrl: streamUrl,
                  userAgent: _mobileUserAgent,
                ),
              );
            }
          },
        );
        controller.addJavaScriptHandler(
          handlerName: 'lotusFetchChunk',
          callback: (List<dynamic> args) async {
            if (args.isEmpty || args.first is! Map) return false;
            final Map<dynamic, dynamic> payload =
                args.first as Map<dynamic, dynamic>;
            final String? id = payload['id']?.toString();
            final transfer = id == null ? null : _webViewTransfers[id];
            if (transfer == null) return false;
            if (transfer.isCancelled()) {
              if (!transfer.completer.isCompleted) {
                transfer.completer.complete(false);
              }
              return false;
            }
            final String? b64 = payload['b64']?.toString();
            if (b64 != null && b64.isNotEmpty) {
              final Uint8List bytes = base64Decode(b64);
              transfer.sink.add(bytes);
              final int nextWritten = transfer.writtenBytes + bytes.length;
              final int hdrTotal =
                  int.tryParse(payload['total']?.toString() ?? '') ?? 0;
              final int effectiveTotal =
                  hdrTotal > 0 ? hdrTotal : transfer.expectedBytes;
              _webViewTransfers[id!] = (
                sink: transfer.sink,
                expectedBytes: effectiveTotal,
                writtenBytes: nextWritten,
                completer: transfer.completer,
                onProgress: transfer.onProgress,
                isCancelled: transfer.isCancelled,
              );
              if (effectiveTotal > 0) {
                transfer.onProgress(
                    (nextWritten / effectiveTotal).clamp(0.0, 1.0));
              }
            }
            if (payload['done'] == true) {
              final bool ok = payload['ok'] == true;
              try {
                await transfer.sink.flush();
              } catch (_) {}
              if (!transfer.completer.isCompleted) {
                transfer.completer.complete(ok);
              }
            }
            return true;
          },
        );
        controller.addJavaScriptHandler(
          handlerName: 'lotusVideoPlaybackState',
          callback: (List<dynamic> args) {
            if (args.isEmpty || args.first is! Map) return;
            final bool videoPlaying =
                (args.first as Map<dynamic, dynamic>)['playing'] == true;
            if (videoPlaying) {
              _videoResumeTimer?.cancel();
              _videoResumeTimer = null;
              unawaited(LotusPlaybackProvider.instance.pauseForVideo());
            } else {
              _videoResumeTimer?.cancel();
              _videoResumeTimer = Timer(
                const Duration(milliseconds: 450),
                () {
                  if (!mounted) return;
                  unawaited(LotusPlaybackProvider.instance.resumeAfterVideo());
                },
              );
            }
          },
        );
        unawaited(_configureCookiesAndLoad(controller: controller, isDark: isDark));
      },
      onLoadStart: (InAppWebViewController controller, WebUri? url) {
        if (!mounted) return;
        setState(() {
          _isLoading = true;
          _loadProgress = 0.12;
          _loadErrorMessage = null;
        });
        unawaited(_updateNavigationSnapshot(url?.toString()));
      },
      onPageCommitVisible: (InAppWebViewController controller, WebUri? url) {
        unawaited(_updateNavigationSnapshot(url?.toString()));
        unawaited(_injectYouTubeThemeCss(controller: controller, isDark: isDark));
      },
      onProgressChanged: (InAppWebViewController controller, int progress) {
        if (!mounted) return;
        final double frac = (progress / 100.0).clamp(0.0, 1.0);
        setState(() {
          _loadProgress = frac;
          _isLoading = progress < 100;
        });
        if (progress == 100) {
          _pullToRefreshController?.endRefreshing();
        }
      },
      onTitleChanged: (InAppWebViewController controller, String? title) {
        if (!mounted || title == null || title.trim().isEmpty) return;
        setState(() => _pageTitle = title.trim());
      },
      onUpdateVisitedHistory: (
        InAppWebViewController controller,
        WebUri? url,
        bool? androidIsReload,
      ) {
        unawaited(_updateNavigationSnapshot(url?.toString()));
        unawaited(_injectYouTubeThemeCss(controller: controller, isDark: isDark));
      },
      onLoadStop: (InAppWebViewController controller, WebUri? url) async {
        _pullToRefreshController?.endRefreshing();
        if (mounted) {
          setState(() {
            _isLoading = false;
            _loadProgress = 1.0;
          });
        }
        await _updateNavigationSnapshot(url?.toString());
        await _injectYouTubeThemeCss(controller: controller, isDark: isDark);
        await _maybeHandlePostSignInRedirect(controller, url);
      },
      onReceivedError: (
        InAppWebViewController controller,
        WebResourceRequest request,
        WebResourceError error,
      ) {
        if (request.isForMainFrame != true) return;
        _pullToRefreshController?.endRefreshing();
        if (!mounted) return;
        setState(() {
          _isLoading = false;
          _loadErrorMessage = error.description.isNotEmpty
              ? error.description
              : 'Unable to reach YouTube. Check your connection and retry.';
        });
      },
      shouldInterceptRequest:
          (InAppWebViewController controller, WebResourceRequest request) async {
        // Native observer for every media request (including service-worker
        // and MSE fetches the JavaScript hooks cannot see). Returning null
        // lets YouTube load the resource normally; we only record the URL.
        final Uri uri = request.url;
        if (uri.host.contains('googlevideo.com') &&
            uri.path.contains('videoplayback')) {
          final Map<String, String> qp = uri.queryParameters;
          final String mime = (qp['mime'] ?? '').toLowerCase();
          final String itag = qp['itag'] ?? '';
          const Set<String> audioItags = <String>{
            '139', '140', '141', '171',
            '249', '250', '251', '258',
            '325', '326',
          };
          if (mime.startsWith('audio/') ||
              itag == '18' ||
              audioItags.contains(itag) ||
              qp.containsKey('pot')) {
            final String? vid =
                LotusYouTubeService.extractVideoId(_currentUrl) ??
                    _detectedVideoId;
            if (vid != null && vid.isNotEmpty) {
              final String ua = request.headers?['User-Agent'] ??
                  request.headers?['user-agent'] ??
                  _mobileUserAgent;
              unawaited(
                _ytService.registerNativeCapturedStream(
                  videoId: vid,
                  rawUrl: uri.toString(),
                  userAgent: ua,
                  headers: request.headers,
                  isMuxed: itag == '18',
                ),
              );
            }
          }
        }
        return null;
      },
      onCreateWindow: (
        InAppWebViewController controller,
        CreateWindowAction createWindowAction,
      ) async {
        final WebUri? target = createWindowAction.request.url;
        if (target != null) {
          if (await _tryLaunchExternalShareUri(target)) {
            return false;
          }
          if (_isAllowedInAppUrl(target)) {
            await controller.loadUrl(urlRequest: URLRequest(url: target));
          }
        }
        return false;
      },
      shouldOverrideUrlLoading: (
        InAppWebViewController controller,
        NavigationAction navigationAction,
      ) async {
        final WebUri? uri = navigationAction.request.url;
        if (uri == null) return NavigationActionPolicy.ALLOW;
        final String raw = uri.toString();

        if (_isAuthHost(uri)) {
          _sawAuthFlow = true;
        }

        if (await _tryLaunchExternalShareUri(uri)) {
          return NavigationActionPolicy.CANCEL;
        }

        if (!_isAllowedInAppUrl(uri)) {
          final String? fallback = _extractFallbackHttpFromIntentUri(raw);
          if (fallback != null) {
            await controller.loadUrl(
              urlRequest: URLRequest(url: WebUri(fallback)),
            );
          }
          // Keep external YouTube app intents canceled so surfing stays in Lotus Player.
          return NavigationActionPolicy.CANCEL;
        }

        return NavigationActionPolicy.ALLOW;
      },
    );
  }

  Widget _buildOfflineErrorOverlay({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required bool isWhitaniana,
  }) {
    return Container(
      color: _theme.backgroundColor,
      padding: const EdgeInsets.all(24),
      child: Center(
        child: Container(
          padding: const EdgeInsets.all(22),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: isWhitaniana
                  ? colorScheme.outline
                  : accent.withValues(alpha: 0.42),
            ),
            boxShadow: isWhitaniana
                ? LotusDecorations.whitanianaCardShadow()
                : LotusDecorations.glowShadow(accent, intensity: 0.14, blur: 18),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.wifi_off_rounded, size: 42, color: accent),
              const SizedBox(height: 12),
              Text(
                'YouTube Connection Interrupted',
                textAlign: TextAlign.center,
                style: textTheme.titleLarge?.copyWith(
                  color: colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _loadErrorMessage ?? 'Please check your internet connection.',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  ElevatedButton.icon(
                    onPressed: _handleRefresh,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: accent,
                      foregroundColor: colorScheme.onPrimary,
                    ),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('Retry'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: _handleGoHome,
                    icon: const Icon(Icons.home_rounded, size: 18),
                    label: const Text('Home'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDownloadStatusCard({
    required LotusYouTubeDownloadState dlState,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required LinearGradient activeGradient,
    required Color accent,
    required bool isWhitaniana,
  }) {
    final bool isFailed = dlState.phase == LotusYouTubeDownloadPhase.failed;
    final bool isDone = dlState.phase == LotusYouTubeDownloadPhase.completed;
    final bool isCancelled =
        dlState.phase == LotusYouTubeDownloadPhase.cancelled;
    final Color statusAccent = isFailed
        ? colorScheme.error
        : (isDone ? colorScheme.secondary : accent);

    // Always render solid opaque card backing so Starry Night & Lotus Mood never bleed through.
    final Color solidCardBg = isWhitaniana
        ? LotusColors.whitanianaPureWhiteCard
        : (_theme.isStarryNightActive
            ? const Color(0xFF170D2E)
            : (_theme.isMoodMatrixActive
                ? LotusColors.modalShieldContainer
                : colorScheme.surfaceContainerHigh.withValues(alpha: 1.0)));

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      decoration: BoxDecoration(
        color: solidCardBg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: isWhitaniana
              ? colorScheme.outline
              : statusAccent.withValues(alpha: 0.45),
        ),
        boxShadow: isWhitaniana
            ? LotusDecorations.whitanianaCardShadow()
            : LotusDecorations.glowShadow(statusAccent,
                intensity: 0.16, blur: 16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                isFailed
                    ? Icons.error_outline_rounded
                    : (isDone
                        ? Icons.check_circle_rounded
                        : (isCancelled
                            ? Icons.cancel_outlined
                            : Icons.downloading_rounded)),
                size: 18,
                color: statusAccent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  dlState.title.isNotEmpty
                      ? '${dlState.title} • ${dlState.qualityLabel}'
                      : dlState.statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelLarge?.copyWith(
                    color: colorScheme.onSurface,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (dlState.isActive)
                TextButton(
                  onPressed: () => unawaited(_ytService.cancelActiveDownload()),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: colorScheme.error,
                  ),
                  child: const Text('Cancel'),
                )
              else
                IconButton(
                  iconSize: 18,
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Dismiss',
                  onPressed: _ytService.dismissDownloadBanner,
                  icon: Icon(
                    Icons.close_rounded,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            isFailed && dlState.errorMessage != null
                ? dlState.errorMessage!
                : (isDone && dlState.savedPath != null
                    ? dlState.savedPath!
                    : dlState.statusText),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          if (isFailed) ...<Widget>[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                ElevatedButton.icon(
                  onPressed: _isRetryingDownload
                      ? null
                      : () async {
                          setState(() => _isRetryingDownload = true);
                          try {
                            LotusYouTubeService.logDiagnostic(
                              'LOTUS_403_RETRY_TAPPED hasLast=${_ytService.hasLastDownload()}',
                            );
                            if (_ytService.hasLastDownload()) {
                              await _ytService.retryLastDownload();
                            } else {
                              await _handleOpenDownloadSheet();
                            }
                            LotusYouTubeService.logDiagnostic(
                              'LOTUS_403_RETRY_DONE',
                            );
                          } finally {
                            if (mounted) {
                              setState(() => _isRetryingDownload = false);
                            }
                          }
                        },
                  icon: _isRetryingDownload
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.refresh_rounded, size: 16),
                  label: Text(_isRetryingDownload ? 'Retrying...' : 'Retry'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: colorScheme.onPrimary,
                    visualDensity: VisualDensity.compact,
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                ),
                FutureBuilder<bool>(
                  future: _ytService.hasSignedInSession(),
                  builder:
                      (BuildContext context, AsyncSnapshot<bool> snapshot) {
                    if (snapshot.data == true) {
                      return const SizedBox.shrink();
                    }
                    return OutlinedButton.icon(
                      onPressed: () => unawaited(_openAccountSignIn()),
                      icon: const Icon(Icons.account_circle_rounded, size: 16),
                      label: const Text('Sign in'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colorScheme.onSurfaceVariant,
                        visualDensity: VisualDensity.compact,
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                    );
                  },
                ),
              ],
            ),
          ],
          if (dlState.isActive) ...<Widget>[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: SizedBox(
                height: 5,
                width: double.infinity,
                child: Stack(
                  children: <Widget>[
                    Container(color: colorScheme.surfaceContainerHighest),
                    FractionallySizedBox(
                      widthFactor: dlState.progress.clamp(0.03, 1.0),
                      child: Container(
                        decoration: BoxDecoration(gradient: activeGradient),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Docked edge-to-edge bottom bar matching the Home screen bottom navigation bar
  /// size, spacing, background, border, and shadows.
  Widget _buildDockedDownloadBar({
    required ColorScheme colorScheme,
    required LinearGradient activeGradient,
    required Color accent,
    required bool isWhitaniana,
    required double safeBottomPadding,
    required bool hasDetectedVideo,
  }) {
    final Color solidBarBg = isWhitaniana
        ? LotusColors.whitanianaBottomBarBg
        : (_theme.isAmoled
            ? const Color(0xFF04060A)
            : const Color(0xFF0A0F1D));

    final Color barBorderColor = isWhitaniana
        ? LotusColors.whitanianaBottomBarBorder
        : accent.withValues(alpha: 0.35);

    final Color glowAnchor = activeGradient.colors.first;

    return Container(
      padding: EdgeInsets.fromLTRB(16, 8, 16, safeBottomPadding),
      decoration: BoxDecoration(
        color: solidBarBg,
        border: Border(
          top: BorderSide(
            color: barBorderColor,
            width: 1.0,
          ),
        ),
        boxShadow: isWhitaniana
            ? <BoxShadow>[
                BoxShadow(
                  color: const Color(0xFF0E141B).withValues(alpha: 0.08),
                  blurRadius: 18,
                  offset: const Offset(0, -3),
                ),
              ]
            : <BoxShadow>[
                const BoxShadow(
                  color: Colors.black87,
                  blurRadius: 18,
                  offset: Offset(0, -3),
                ),
                ...LotusDecorations.glowShadow(
                  accent,
                  intensity: 0.16,
                  blur: 16,
                ),
              ],
      ),
      child: Container(
        height: 46,
        decoration: BoxDecoration(
          gradient: activeGradient,
          borderRadius: BorderRadius.circular(16),
          boxShadow: LotusDecorations.glowShadow(
            glowAnchor,
            intensity: 0.28,
            blur: 12,
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: hasDetectedVideo ? _handleOpenDownloadSheet : null,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(
                  Icons.download_rounded,
                  size: 20,
                  color: colorScheme.onPrimary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Download',
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: colorScheme.onPrimary,
                        fontWeight: FontWeight.w800,
                      ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Headless test / non-WebView platform fallback preserving live theme inspection.
  Widget _buildFallbackTestSurface({
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required Color accent,
    required Color secondaryAccent,
    required bool isWhitaniana,
  }) {
    final List<BoxShadow> cardShadow = isWhitaniana
        ? LotusDecorations.whitanianaCardShadow()
        : LotusDecorations.glowShadow(accent, intensity: 0.14, blur: 18);

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      children: <Widget>[
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: isWhitaniana
                  ? colorScheme.outline
                  : accent.withValues(alpha: 0.42),
              width: 1.1,
            ),
            boxShadow: cardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const LotusYouTubeIcon(size: 26),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Lotus YouTube Downloader',
                          style: textTheme.titleLarge?.copyWith(
                            color: colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Theme: ${_theme.currentThemeOption.name} • Real-time Sync Active',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            color: accent,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'WebView mounts live on Android (${LotusYouTubeService.musicOutputDirectory}).',
                style: textTheme.bodyMedium?.copyWith(
                  color: secondaryAccent,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LotusHomeExitButton extends StatelessWidget {
  final VoidCallback onTap;

  const _LotusHomeExitButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final bool isWhitaniana = LotusThemeController.instance.isWhitanianaActive;

    return Tooltip(
      message: 'Exit YouTube to Lotus Home',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            shape: BoxShape.circle,
            border: Border.all(color: colorScheme.outline, width: 1.0),
            boxShadow: isWhitaniana
                ? LotusDecorations.whitanianaCardShadow()
                : null,
          ),
          child: Center(
            child: Image.asset(
              'assets/icons/home_icon.png',
              width: 21,
              height: 21,
              fit: BoxFit.contain,
              errorBuilder: (BuildContext _, Object __, StackTrace? ___) =>
                  Icon(
                Icons.home_rounded,
                size: 19,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HeaderActionButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _HeaderActionButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final bool isWhitaniana = LotusThemeController.instance.isWhitanianaActive;

    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            shape: BoxShape.circle,
            border: Border.all(color: colorScheme.outline, width: 1.0),
            boxShadow: isWhitaniana
                ? LotusDecorations.whitanianaCardShadow()
                : null,
          ),
          child: Center(
            child: Icon(
              icon,
              size: 18,
              color: colorScheme.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}
