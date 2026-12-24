import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'lotus_youtube_service.dart';

/// Resolves and downloads PO-token-protected YouTube audio via a temporary,
/// muted `HeadlessInAppWebView` with MSE disabled so mobile YouTube falls
/// back from SABR/UMP to a progressive `itag=18` or direct audio stream.
class LotusYouTubeHeadlessDownloader {
  LotusYouTubeHeadlessDownloader._();

  static const String _mobileUserAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  static const Set<String> _audioItags = <String>{
    '139',
    '140',
    '141',
    '171',
    '249',
    '250',
    '251',
    '258',
    '325',
    '326',
  };

  /// Loads `m.youtube.com/watch?v=[videoId]` off-screen with MSE disabled,
  /// captures the deciphered `googlevideo.com` URL carrying Chromium's BotGuard
  /// `pot=` token, and streams it cleanly into [destination] via `fetch()`.
  static Future<bool> downloadViaHeadlessWebView({
    required String videoId,
    required Duration expectedDuration,
    required File destination,
    required void Function(double fraction) onProgress,
    required bool Function() isCancelled,
  }) async {
    if (InAppWebViewPlatform.instance == null || isCancelled()) {
      return false;
    }

    final Completer<String?> urlCompleter = Completer<String?>();
    final Completer<bool> downloadCompleter = Completer<bool>();
    final IOSink sink = destination.openWrite(mode: FileMode.writeOnly);
    HeadlessInAppWebView? headless;
    InAppWebViewController? activeController;
    Timer? triggerTimer;
    int writtenBytes = 0;
    int totalBytes = 0;
    bool capturedUrlAccepted = false;

    void completeUrl(String? rawUrl) {
      if (capturedUrlAccepted || urlCompleter.isCompleted || rawUrl == null) {
        return;
      }
      if (!_isEligibleStreamUrl(rawUrl, expectedDuration)) return;
      capturedUrlAccepted = true;
      urlCompleter.complete(_stripRangeParams(rawUrl));
    }

    final String earlyInitJs = _buildEarlyInterceptorJs();

    try {
      headless = HeadlessInAppWebView(
        initialSize: const Size(360, 640),
        initialUrlRequest: URLRequest(
          url: WebUri('https://m.youtube.com/watch?v=$videoId'),
        ),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          databaseEnabled: true,
          mediaPlaybackRequiresUserGesture: false,
          allowsInlineMediaPlayback: true,
          thirdPartyCookiesEnabled: true,
          sharedCookiesEnabled: true,
          useOnLoadResource: true,
          userAgent: _mobileUserAgent,
          mixedContentMode: MixedContentMode.MIXED_CONTENT_COMPATIBILITY_MODE,
        ),
        initialUserScripts: UnmodifiableListView<UserScript>(<UserScript>[
          UserScript(
            source: earlyInitJs,
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          ),
        ]),
        onWebViewCreated: (InAppWebViewController controller) {
          activeController = controller;
          controller.addJavaScriptHandler(
            handlerName: 'lotusHeadlessStream',
            callback: (List<dynamic> args) {
              if (args.isNotEmpty) {
                completeUrl(args.first?.toString());
              }
            },
          );
          controller.addJavaScriptHandler(
            handlerName: 'lotusHeadlessChunk',
            callback: (List<dynamic> args) async {
              if (args.isEmpty || args.first is! Map) return false;
              if (isCancelled()) {
                if (!downloadCompleter.isCompleted) {
                  downloadCompleter.complete(false);
                }
                return false;
              }
              final Map<dynamic, dynamic> payload =
                  args.first as Map<dynamic, dynamic>;
              final String? b64 = payload['b64']?.toString();
              if (b64 != null && b64.isNotEmpty) {
                final Uint8List bytes = base64Decode(b64);
                sink.add(bytes);
                writtenBytes += bytes.length;
                final int hdrTotal =
                    int.tryParse(payload['total']?.toString() ?? '') ?? 0;
                if (hdrTotal > 0) totalBytes = hdrTotal;
                if (totalBytes > 0) {
                  onProgress((writtenBytes / totalBytes).clamp(0.0, 1.0));
                }
              }
              if (payload['done'] == true) {
                final bool ok = payload['ok'] == true && writtenBytes > 4096;
                if (!ok) {
                  LotusYouTubeService.logDiagnostic(
                    'LOTUS_403_HEADLESS_FETCH: ok=${payload['ok']} status=${payload['status']} err=${payload['error']} written=$writtenBytes',
                  );
                }
                try {
                  await sink.flush();
                } catch (_) {}
                if (!downloadCompleter.isCompleted) {
                  downloadCompleter.complete(ok);
                }
              }
              return true;
            },
          );
        },
        onLoadResource: (
          InAppWebViewController controller,
          LoadedResource resource,
        ) {
          final String? urlStr = resource.url?.toString();
          if (urlStr == null || urlCompleter.isCompleted) return;
          if (_isEligibleStreamUrl(urlStr, expectedDuration)) {
            unawaited(() async {
              bool isAdShowing = false;
              try {
                final dynamic res = await controller.evaluateJavascript(
                  source:
                      "document.querySelector('.html5-video-player.ad-showing') !== null",
                );
                isAdShowing = res == true || res?.toString() == 'true';
              } catch (_) {}
              if (!isAdShowing) {
                completeUrl(urlStr);
              }
            }());
          }
        },
        onLoadStop: (InAppWebViewController controller, WebUri? url) async {
          if (isCancelled() || urlCompleter.isCompleted) return;
          await _kickPlayerGently(controller);
        },
      );

      await headless.run();

      int polls = 0;
      triggerTimer =
          Timer.periodic(const Duration(milliseconds: 1100), (Timer t) async {
        polls++;
        if (isCancelled() || urlCompleter.isCompleted || polls > 14) {
          t.cancel();
          if (!urlCompleter.isCompleted) {
            urlCompleter.complete(null);
          }
          return;
        }
        final InAppWebViewController? ctrl = activeController;
        if (ctrl != null) {
          await _kickPlayerGently(ctrl);
        }
      });

      final String? streamUrl = await urlCompleter.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => null,
      );
      triggerTimer.cancel();

      if (streamUrl == null ||
          streamUrl.isEmpty ||
          isCancelled() ||
          activeController == null) {
        LotusYouTubeService.logDiagnostic(
            'LOTUS_403_HEADLESS: resolve missed for $videoId');
        return false;
      }

      LotusYouTubeService.logDiagnostic(
          'LOTUS_403_HEADLESS: captured stream for $videoId');

      // Silence and detach the `<video>` element before streaming via fetch().
      try {
        await activeController!.evaluateJavascript(
          source: '''
            (function() {
              try {
                var v = document.querySelector('video');
                if (v) {
                  v.muted = true;
                  v.pause();
                  v.removeAttribute('src');
                  v.load();
                }
              } catch (e) {}
            })();
          ''',
        );
      } catch (_) {}

      final int expectedCl = _extractContentLength(streamUrl);
      if (expectedCl > 0) totalBytes = expectedCl;

      await activeController!.evaluateJavascript(
        source: _buildFetchStreamJs(streamUrl),
      );

      final bool fetchedOk = await downloadCompleter.future.timeout(
        const Duration(minutes: 4),
        onTimeout: () => false,
      );
      if (!fetchedOk) return false;
      if (expectedCl > 0 && writtenBytes < expectedCl - 4096) {
        LotusYouTubeService.logDiagnostic(
            'LOTUS_403_HEADLESS: fetch truncated $writtenBytes / $expectedCl');
        return false;
      }
      return await destination.exists() && await destination.length() > 4096;
    } catch (e, stack) {
      LotusYouTubeService.logDiagnostic('LOTUS_403_HEADLESS_ERROR: $e');
      LotusYouTubeService.logDiagnostic('LOTUS_403_HEADLESS_STACK: $stack');
      return false;
    } finally {
      triggerTimer?.cancel();
      if (!urlCompleter.isCompleted) urlCompleter.complete(null);
      if (!downloadCompleter.isCompleted) downloadCompleter.complete(false);
      try {
        await sink.close();
      } catch (_) {}
      try {
        await headless?.dispose();
      } catch (_) {}
    }
  }

  static Future<void> _kickPlayerGently(InAppWebViewController ctrl) async {
    const String js = r'''
      (function() {
        try {
          var v = document.querySelector('video');
          var player = document.querySelector('.html5-video-player, #movie_player');
          var isAd = player && player.classList.contains('ad-showing');
          if (v) {
            v.muted = true;
            try { v.volume = 0; } catch (e) {}
            var s = v.currentSrc || v.src || '';
            if (!isAd && s && s.indexOf('googlevideo.com/videoplayback') !== -1 &&
                s.indexOf('sabr=') === -1 && window.__lotusHeadlessReport) {
              window.__lotusHeadlessReport(s);
              return;
            }
            if (v.paused) {
              var p = v.play();
              if (p && typeof p.catch === 'function') p.catch(function(){});
            }
          }
          if (player && typeof player.playVideo === 'function') {
            try {
              if (typeof player.mute === 'function') player.mute();
              player.playVideo();
            } catch (e) {}
          }
          if (!v || (!v.currentSrc && !v.src)) {
            var playBtn = document.querySelector(
              'button.ytp-large-play-button, button[aria-label*="Play" i], ' +
              '.player-control-play-pause-icon, ytm-custom-control .icon-button'
            );
            if (playBtn && (!v || v.paused)) {
              try { playBtn.click(); } catch (e) {}
            }
          }
        } catch (e) {}
      })();
    ''';
    try {
      await ctrl.evaluateJavascript(source: js);
    } catch (_) {}
  }

  static bool _isEligibleStreamUrl(String rawUrl, Duration expectedDuration) {
    final Uri? parsed = Uri.tryParse(rawUrl);
    if (parsed == null || !parsed.host.contains('googlevideo.com')) {
      return false;
    }
    if (!parsed.path.contains('videoplayback')) return false;
    final Map<String, String> qp = parsed.queryParameters;
    if (qp.containsKey('sabr')) return false;

    final String mime = (qp['mime'] ?? '').toLowerCase();
    final String itag = qp['itag'] ?? '';
    final bool isAudioOrProgressive =
        mime.startsWith('audio/') || itag == '18' || _audioItags.contains(itag);
    if (!isAudioOrProgressive) return false;

    if (expectedDuration.inSeconds > 30) {
      final double? dur = double.tryParse(qp['dur'] ?? '');
      if (dur != null && dur > 0 && dur < expectedDuration.inSeconds * 0.45) {
        return false;
      }
    }
    return true;
  }

  static String _stripRangeParams(String rawUrl) {
    final Uri? parsed = Uri.tryParse(rawUrl);
    if (parsed == null) return rawUrl;
    final Map<String, String> qp = Map<String, String>.from(parsed.queryParameters);
    qp.remove('range');
    qp.remove('rn');
    qp.remove('rbuf');
    return parsed.replace(queryParameters: qp).toString();
  }

  static int _extractContentLength(String rawUrl) {
    final Uri? parsed = Uri.tryParse(rawUrl);
    if (parsed == null) return 0;
    return int.tryParse(parsed.queryParameters['clen'] ?? '') ?? 0;
  }

  static String _buildEarlyInterceptorJs() => r'''
    (function() {
      if (window.__lotusHeadlessInstalled) return;
      window.__lotusHeadlessInstalled = true;

      // Force YouTube mobile player out of MSE/SABR onto progressive HTML5 MP4.
      var disableProp = function(name) {
        try {
          Object.defineProperty(window, name, {
            configurable: true,
            get: function() { return undefined; },
            set: function() {}
          });
        } catch (e) {}
      };
      disableProp('MediaSource');
      disableProp('ManagedMediaSource');
      disableProp('WebKitMediaSource');

      var silenceMedia = function(el) {
        if (!el) return;
        try {
          el.muted = true;
          el.volume = 0;
        } catch (e) {}
      };

      document.addEventListener('play', function(ev) {
        silenceMedia(ev.target);
      }, true);

      window.__lotusHeadlessReport = function(rawUrl) {
        try {
          if (!rawUrl || typeof rawUrl !== 'string') return;
          if (rawUrl.indexOf('googlevideo.com/videoplayback') === -1) return;
          if (rawUrl.indexOf('sabr=') !== -1) return;
          var player = document.querySelector('.html5-video-player');
          if (player && player.classList.contains('ad-showing')) return;
          var hasAudioMime = rawUrl.indexOf('mime=audio') !== -1 ||
              rawUrl.indexOf('mime%3Daudio') !== -1;
          var hasItag18 = rawUrl.indexOf('itag=18') !== -1 ||
              rawUrl.indexOf('itag%3D18') !== -1;
          var hasAudioItag = /itag(?:%3D|=)(139|140|141|171|249|250|251|258|325|326)(&|$)/.test(rawUrl);
          if (!hasAudioMime && !hasItag18 && !hasAudioItag) return;
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            window.flutter_inappwebview.callHandler('lotusHeadlessStream', rawUrl);
          }
        } catch (e) {}
      };

      try {
        var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (desc && desc.set) {
          var origSet = desc.set;
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            enumerable: desc.enumerable,
            get: desc.get,
            set: function(val) {
              silenceMedia(this);
              if (typeof val === 'string' && val.indexOf('blob:') !== 0) {
                window.__lotusHeadlessReport(val);
              }
              return origSet.call(this, val);
            }
          });
        }
      } catch (e) {}

      if (window.fetch) {
        var origFetch = window.fetch;
        window.fetch = function(input) {
          try {
            var u = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
            window.__lotusHeadlessReport(u);
          } catch (e) {}
          return origFetch.apply(this, arguments);
        };
      }
    })();
  ''';

  static String _buildFetchStreamJs(String streamUrl) => '''
    (function() {
      var targetUrl = ${jsonEncode(streamUrl)};
      var post = function(payload) {
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          return window.flutter_inappwebview.callHandler('lotusHeadlessChunk', payload);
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
            await post({ done: true, ok: false, status: res.status });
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
              var keepGoing = await post({ b64: toB64(slice), total: totalHdr, done: false });
              if (keepGoing === false) {
                try { await reader.cancel(); } catch (_) {}
                return;
              }
            }
          }
          if (acc.length > 0) {
            await post({ b64: toB64(acc), total: totalHdr, done: false });
          }
          await post({ done: true, ok: true, total: totalHdr });
        } catch (e) {
          await post({ done: true, ok: false, error: String(e) });
        }
      })();
    })();
  ''';
}
