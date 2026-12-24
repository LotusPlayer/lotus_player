import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lotus_player/core/providers/lotus_playback_provider.dart';
import 'package:lotus_player/core/services/lotus_youtube_service.dart';
import 'package:lotus_player/core/theme/lotus_theme.dart';
import 'package:lotus_player/features/youtube/youtube_screen.dart';
import 'package:lotus_player/features/youtube/youtube_share_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    messenger.setMockMethodCallHandler(
      const MethodChannel('com.souljalazian.lotus_player/youtube_storage'),
      (MethodCall call) async => <String, dynamic>{'success': true},
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.souljalazian.lotus_player/media3_controls'),
      (MethodCall call) async => true,
    );
    messenger.setMockStreamHandler(
      const EventChannel('com.souljalazian.lotus_player/media3_events'),
      MockStreamHandler.inline(
        onListen: (Object? arguments, MockStreamHandlerEventSink events) {},
      ),
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.souljalazian.lotus_player/dsp_equalizer'),
      (MethodCall call) async => true,
    );
  });

  group('Phase 2 & 3: YouTube URL extraction & filename sanitization', () {
    test('extractVideoId handles watch, shorts, youtu.be, embed, and live URLs',
        () {
      expect(
        LotusYouTubeService.extractVideoId(
            'https://m.youtube.com/watch?v=dQw4w9WgXcQ&list=RD123'),
        'dQw4w9WgXcQ',
      );
      expect(
        LotusYouTubeService.extractVideoId('https://youtu.be/dQw4w9WgXcQ?t=42'),
        'dQw4w9WgXcQ',
      );
      expect(
        LotusYouTubeService.extractVideoId(
            'https://m.youtube.com/shorts/dQw4w9WgXcQ?si=share123'),
        'dQw4w9WgXcQ',
      );
      expect(
        LotusYouTubeService.extractVideoId(
            'https://www.youtube.com/embed/dQw4w9WgXcQ'),
        'dQw4w9WgXcQ',
      );
      expect(
        LotusYouTubeService.extractVideoId(
            'https://www.youtube.com/live/dQw4w9WgXcQ?feature=share'),
        'dQw4w9WgXcQ',
      );
      expect(
        LotusYouTubeService.extractVideoId('https://m.youtube.com/feed/music'),
        isNull,
      );
    });

    test('isShortsUrl identifies YouTube Shorts URLs cleanly', () {
      expect(
        LotusYouTubeService.isShortsUrl(
            'https://m.youtube.com/shorts/dQw4w9WgXcQ'),
        isTrue,
      );
      expect(
        LotusYouTubeService.isShortsUrl('https://www.youtube.com/shorts'),
        isTrue,
      );
      expect(
        LotusYouTubeService.isShortsUrl(
            'https://m.youtube.com/watch?v=dQw4w9WgXcQ'),
        isFalse,
      );
    });

    test('sanitizeFileName removes reserved path characters safely', () {
      expect(
        LotusYouTubeService.sanitizeFileName(
            'Artist / Track: "Live" <2026> *Best* |HQ|?'),
        'Artist Track Live 2026 Best HQ',
      );
      expect(
        LotusYouTubeService.sanitizeFileName('///...///'),
        'Lotus_YouTube_Media',
      );
    });

    test('requestLibraryRescan increments libraryScanRevisionNotifier', () {
      final LotusPlaybackProvider playback = LotusPlaybackProvider.instance;
      final int initial = playback.libraryScanRevisionNotifier.value;
      playback.requestLibraryRescan();
      expect(playback.libraryScanRevisionNotifier.value, initial + 1);
    });
  });

  group('Phase 2 & 3: YouTubeScreen download banner & live theme updates', () {
    testWidgets('Download banner reflects active progress and theme changes',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

      LotusYouTubeService.instance.downloadStateNotifier.value =
          const LotusYouTubeDownloadState(
        phase: LotusYouTubeDownloadPhase.downloading,
        title: 'Lotus Sample Song',
        qualityLabel: '320 kbps MP3',
        progress: 0.45,
        statusText: 'Downloading audio (45%)...',
      );
      addTearDown(() {
        LotusYouTubeService.instance.downloadStateNotifier.value =
            const LotusYouTubeDownloadState();
      });

      await tester.pumpWidget(
        ListenableBuilder(
          listenable: themeController,
          builder: (BuildContext context, _) {
            return MaterialApp(
              theme: themeController.currentThemeData,
              home: const YouTubeScreen(),
            );
          },
        ),
      );
      await tester.pump();

      expect(find.textContaining('Lotus Sample Song'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Download'), findsOneWidget);
      expect(find.textContaining('Play in Background'), findsNothing);
      expect(find.byIcon(Icons.palette_outlined), findsNothing);
      expect(find.byIcon(Icons.graphic_eq_rounded), findsNothing);
      expect(find.byTooltip('Exit YouTube to Lotus Home'), findsOneWidget);

      await themeController.setThemePreset('whitaniana', force: true);
      await tester.pump();
      expect(find.textContaining('Theme: Whitaniana'), findsOneWidget);
    });

    testWidgets('Failed download banner omits Play & capture button',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

      LotusYouTubeService.instance.downloadStateNotifier.value =
          const LotusYouTubeDownloadState(
        phase: LotusYouTubeDownloadPhase.failed,
        title: 'BIG DAWG',
        qualityLabel: '320 kbps MP3',
        statusText: 'MP3 download failed',
        errorMessage: 'HTTP 403',
      );
      addTearDown(() {
        LotusYouTubeService.instance.downloadStateNotifier.value =
            const LotusYouTubeDownloadState();
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: themeController.currentThemeData,
          home: const YouTubeScreen(),
        ),
      );
      await tester.pump();

      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Play & capture'), findsNothing);
    });

    testWidgets('Home exit button shows confirmation dialog before popping',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: themeController.currentThemeData,
          home: Builder(
            builder: (BuildContext context) {
              return Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const YouTubeScreen(),
                        ),
                      );
                    },
                    child: const Text('OpenYT'),
                  ),
                ),
              );
            },
          ),
        ),
      );

      await tester.tap(find.text('OpenYT'));
      await tester.pumpAndSettle();
      expect(find.byType(YouTubeScreen), findsOneWidget);

      await tester.tap(find.byTooltip('Exit YouTube to Lotus Home'));
      await tester.pumpAndSettle();
      expect(find.text('Exit YouTube?'), findsOneWidget);

      await tester.tap(find.text('Exit'));
      await tester.pumpAndSettle();
      expect(find.byType(YouTubeScreen), findsNothing);
      expect(find.text('OpenYT'), findsOneWidget);
    });

    testWidgets('LotusYouTubeShareSheet normalizes URL, renders platforms, and copies link',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      String? copiedText;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform,
          (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map<dynamic, dynamic>)['text']?.toString();
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });

      expect(
        LotusYouTubeShareSheet.normalizeShareUrl(
          'https://m.youtube.com/watch?v=701lYadhha4&pp=yg',
        ),
        'https://youtu.be/701lYadhha4',
      );

      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

      await tester.pumpWidget(
        MaterialApp(
          theme: themeController.currentThemeData,
          home: const Scaffold(
            body: LotusYouTubeShareSheet(
              rawUrl: 'https://m.youtube.com/watch?v=701lYadhha4',
              title: 'Flutter Localization - YouTube',
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Flutter Localization'), findsOneWidget);
      expect(find.text('https://youtu.be/701lYadhha4'), findsOneWidget);
      expect(find.text('Copy Link'), findsOneWidget);
      expect(find.text('WhatsApp'), findsOneWidget);
      expect(find.text('Facebook'), findsOneWidget);
      expect(find.text('X'), findsOneWidget);
      expect(find.text('Telegram'), findsOneWidget);
      expect(find.text('Reddit'), findsOneWidget);
      expect(find.text('Messages'), findsOneWidget);
      expect(find.text('Email'), findsOneWidget);
      expect(find.text('More Apps'), findsOneWidget);

      await tester.tap(find.text('Copy Link'));
      await tester.pump();
      expect(copiedText, 'https://youtu.be/701lYadhha4');
      expect(find.text('Copied'), findsOneWidget);
    });

    test('pauseForVideo and resumeAfterVideo automatically toggle active music',
        () async {
      final List<String> media3Calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.souljalazian.lotus_player/media3_controls'),
        (MethodCall call) async {
          media3Calls.add(call.method);
          if (call.method == 'getPlaybackSnapshot') {
            return <String, dynamic>{'playbackState': 3};
          }
          return true;
        },
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel('com.souljalazian.lotus_player/media3_controls'),
          (MethodCall call) async => true,
        );
      });

      final LotusPlaybackProvider playback = LotusPlaybackProvider.instance;
      final SongModel song = SongModel(<String, dynamic>{
        '_id': 77,
        '_data': '/storage/emulated/0/Music/sample.mp3',
        'title': 'Sample',
        'artist': 'Lotus',
        'album': 'Single',
        'duration': 180000,
        'file_extension': 'mp3',
      });

      await playback.playSong(song);
      expect(playback.isPlaying, isTrue);

      await playback.pauseForVideo();
      expect(playback.isPlaying, isFalse);
      expect(media3Calls, contains('pause'));

      media3Calls.clear();
      await playback.resumeAfterVideo();
      expect(playback.isPlaying, isTrue);
      expect(media3Calls, contains('play'));

      // If music was already manually paused, stopping a video must not start it.
      await playback.pause();
      media3Calls.clear();
      await playback.pauseForVideo();
      await playback.resumeAfterVideo();
      expect(playback.isPlaying, isFalse);
      expect(media3Calls, isNot(contains('play')));
    });
  });
}
