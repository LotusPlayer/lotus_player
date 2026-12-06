import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lotus_player/core/providers/lotus_playback_provider.dart';
import 'package:lotus_player/core/services/lotus_equalizer_service.dart';
import 'package:lotus_player/core/theme/lotus_theme.dart';
import 'package:lotus_player/core/widgets/lotus_widgets.dart';
import 'package:lotus_player/features/now_playing/lotus_now_playing_screen.dart';
import 'package:lotus_player/features/youtube/youtube_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final List<int?> sentRepeatModes = <int?>[];

  setUpAll(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    messenger.setMockMethodCallHandler(
      const MethodChannel('com.souljalazian.lotus_player/media3_controls'),
      (MethodCall call) async {
        if (call.method == 'setRepeatMode') {
          final Map<dynamic, dynamic>? args =
              call.arguments as Map<dynamic, dynamic>?;
          sentRepeatModes.add((args?['mode'] as num?)?.toInt());
          return true;
        }
        if (call.method == 'getPlaybackSnapshot') {
          return <String, dynamic>{};
        }
        return true;
      },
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

    messenger.setMockMethodCallHandler(
      const MethodChannel('com.souljalazian.lotus_player/artwork_cache'),
      (MethodCall call) async => null,
    );
  });

  group('Phase 1: Repeat Mode Media3 alignment', () {
    test('LotusRepeatMode rawValue matches AndroidX Media3 Player constants', () {
      // AndroidX Media3 Player: OFF = 0, ONE = 1, ALL = 2
      expect(LotusRepeatMode.off.rawValue, 0);
      expect(LotusRepeatMode.one.rawValue, 1);
      expect(LotusRepeatMode.all.rawValue, 2);

      expect(LotusRepeatMode.fromRaw(0), LotusRepeatMode.off);
      expect(LotusRepeatMode.fromRaw(1), LotusRepeatMode.one);
      expect(LotusRepeatMode.fromRaw(2), LotusRepeatMode.all);
    });

    test('toggleRepeatMode cycles Off -> All (2) -> One (1) -> Off (0)', () async {
      sentRepeatModes.clear();
      final LotusPlaybackProvider playback = LotusPlaybackProvider.instance;
      await playback.setRepeatMode(LotusRepeatMode.off);
      expect(playback.repeatMode, LotusRepeatMode.off);

      await playback.toggleRepeatMode();
      expect(playback.repeatMode, LotusRepeatMode.all);
      expect(sentRepeatModes.last, 2);

      await playback.toggleRepeatMode();
      expect(playback.repeatMode, LotusRepeatMode.one);
      expect(sentRepeatModes.last, 1);

      await playback.toggleRepeatMode();
      expect(playback.repeatMode, LotusRepeatMode.off);
      expect(sentRepeatModes.last, 0);
    });

    testWidgets('LotusNowPlayingScreen shows matching icon and tooltip for Repeat All / One',
        (WidgetTester tester) async {
      final LotusPlaybackProvider playback = LotusPlaybackProvider.instance;
      await playback.setRepeatMode(LotusRepeatMode.off);
      // Use shorter BIT-PERFECT badge under flutter_test's wide Ahem monospace font.
      await LotusEqualizerService.instance.toggleEnabled(false);
      await tester.pump(const Duration(milliseconds: 600));

      final SongModel dummySong = SongModel(<String, dynamic>{
        '_id': 1,
        '_data': '/storage/emulated/0/Music/test.mp3',
        'title': 'Test Track',
        'artist': 'Lotus Artist',
        'album': 'Lotus Album',
        'duration': 180000,
        'file_extension': 'mp3',
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: LotusThemeController.instance.currentThemeData,
          home: LotusNowPlayingScreen(song: dummySong),
        ),
      );
      await tester.pump();

      expect(find.byTooltip('Repeat Off'), findsOneWidget);
      expect(find.byIcon(Icons.repeat_rounded), findsOneWidget);
      expect(find.byIcon(Icons.repeat_one_rounded), findsNothing);

      await tester.tap(find.byTooltip('Repeat Off'));
      await tester.pump();
      expect(playback.repeatMode, LotusRepeatMode.all);
      expect(find.byTooltip('Repeat All'), findsOneWidget);
      expect(find.byIcon(Icons.repeat_rounded), findsOneWidget);
      expect(find.byIcon(Icons.repeat_one_rounded), findsNothing);

      await tester.tap(find.byTooltip('Repeat All'));
      await tester.pump();
      expect(playback.repeatMode, LotusRepeatMode.one);
      expect(find.byTooltip('Repeat One'), findsOneWidget);
      expect(find.byIcon(Icons.repeat_one_rounded), findsOneWidget);

      await tester.tap(find.byTooltip('Repeat One'));
      await tester.pump();
      expect(playback.repeatMode, LotusRepeatMode.off);
    });
  });

  group('Phase 1: Borderless YouTube Icon & YouTubeScreen live theme sync', () {
    testWidgets('LotusYouTubeIconButton is borderless and updates with active theme',
        (WidgetTester tester) async {
      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

      bool tapped = false;
      await tester.pumpWidget(
        ListenableBuilder(
          listenable: themeController,
          builder: (BuildContext context, _) {
            return MaterialApp(
              theme: themeController.currentThemeData,
              home: Scaffold(
                body: Center(
                  child: LotusYouTubeIconButton(
                    onTap: () => tapped = true,
                  ),
                ),
              ),
            );
          },
        ),
      );
      await tester.pump();

      // Verify no Container with a BoxDecoration border surrounds the icon button
      final Iterable<Container> containers = tester.widgetList<Container>(
        find.descendant(
          of: find.byType(LotusYouTubeIconButton),
          matching: find.byType(Container),
        ),
      );
      for (final Container c in containers) {
        final Decoration? dec = c.decoration;
        if (dec is BoxDecoration) {
          expect(dec.border, isNull);
        }
      }

      await tester.tap(find.byType(LotusYouTubeIconButton));
      expect(tapped, isTrue);

      await themeController.setThemePreset('whitaniana', force: true);
      await tester.pump();
      expect(themeController.isWhitanianaActive, isTrue);
    });

    testWidgets('YouTubeScreen updates dynamically when theme preset changes',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final LotusThemeController themeController = LotusThemeController.instance;
      await themeController.setThemePreset('cyber_bloom', force: true);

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

      expect(find.textContaining('Theme: Cyber Bloom'), findsOneWidget);

      await themeController.setThemePreset('whitaniana', force: true);
      await tester.pump();
      expect(find.textContaining('Theme: Whitaniana'), findsOneWidget);

      await themeController.setThemePreset('solar_flare', force: true);
      await tester.pump();
      expect(find.textContaining('Theme: Solar Flare'), findsOneWidget);
    });
  });
}
