import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/app.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/core/settings/app_settings_service.dart';
import 'package:fetchy/core/settings/locale_controller.dart';
import 'package:fetchy/core/settings/theme_controller.dart';
import 'package:fetchy/features/history/presentation/pages/history_page.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';
import 'package:fetchy/features/media/preview_choice.dart';
import 'package:fetchy/features/settings/presentation/pages/settings_page.dart';

int _links = 0;

/// Starts the app with [clipboard] on the clipboard, in English.
Future<void> _launch(
  WidgetTester tester, {
  String? clipboard,
  Map<String, Object> settings = const <String, Object>{},
  Future<Object?> Function(MethodCall call)? engine,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{
    'fetchy.settings.languageMode': 'english',
    ...settings,
  });
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (MethodCall call) async {
      if (call.method == 'Clipboard.getData') {
        return clipboard == null ? null : <String, Object?>{'text': clipboard};
      }
      if (call.method == 'Clipboard.hasStrings') {
        return <String, Object?>{'value': clipboard != null};
      }
      return null;
    },
  );
  // The native side of every channel Home touches at launch: empty answers.
  for (final String name in <String>[
    PlatformChannels.sessionsChannelName,
    PlatformChannels.engineChannelName,
    PlatformChannels.quickFetchChannelName,
    PlatformChannels.launchChannelName,
  ]) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      MethodChannel(name),
      (MethodCall call) async => call.method == 'listSessions' ? <Object?>[] : null,
    );
  }
  if (engine != null) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.engineChannel,
      engine,
    );
  }
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.625;
  addTearDown(tester.view.reset);

  final ThemeController theme = ThemeController();
  final LocaleController locale = LocaleController();
  await tester.runAsync(() async {
    await theme.load();
    await locale.load();
  });
  await tester.pumpWidget(FetchyApp(themeController: theme, localeController: locale));
  for (int i = 0; i < 8; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// The clipboard service never offers the same link twice in one process,
/// so each test copies its own.
String _freshLink() => 'https://www.youtube.com/watch?v=clip${_links++}';

void main() {
  const String bannerTitle = 'Link added from your clipboard';

  group('clipboard banner', () {
    testWidgets('appears above the field when Fetchy fills it in', (WidgetTester tester) async {
      final String link = _freshLink();
      await _launch(tester, clipboard: link);

      expect(find.text(bannerTitle), findsOneWidget);
      final TextField field = tester.widget<TextField>(find.byType(TextField).first);
      expect(field.controller!.text, link);
      expect(
        tester.getTopLeft(find.text(bannerTitle)).dy,
        lessThan(tester.getTopLeft(find.byType(TextField).first).dy),
        reason: 'read before the link it describes',
      );
    });

    testWidgets('nothing copied, no banner', (WidgetTester tester) async {
      await _launch(tester);
      expect(find.text(bannerTitle), findsNothing);
    });

    testWidgets('editing the link retires it', (WidgetTester tester) async {
      await _launch(tester, clipboard: _freshLink());
      expect(find.text(bannerTitle), findsOneWidget);

      await tester.enterText(find.byType(TextField).first, 'https://example.com/other');
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.text(bannerTitle), findsNothing);
    });

    testWidgets('clearing the link retires it', (WidgetTester tester) async {
      await _launch(tester, clipboard: _freshLink());
      await tester.enterText(find.byType(TextField).first, '');
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(find.text(bannerTitle), findsNothing);
    });

    testWidgets('it can be dismissed, and the link stays', (WidgetTester tester) async {
      final String link = _freshLink();
      await _launch(tester, clipboard: link);

      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pumpAndSettle(const Duration(milliseconds: 50));

      expect(find.text(bannerTitle), findsNothing);
      expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, link);
    });
  });

  /// Launch builds Home only: History and Settings load their data, and
  /// Settings starts a yt-dlp version check, so they wait for a visit.
  testWidgets('tabs are built on first visit and kept after', (WidgetTester tester) async {
    await _launch(tester);
    expect(find.byType(SettingsPage, skipOffstage: false), findsNothing);
    expect(find.byType(HistoryPage, skipOffstage: false), findsNothing);

    await tester.tap(find.text('Settings').last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SettingsPage, skipOffstage: false), findsOneWidget);

    await tester.tap(find.text('Home').last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byType(SettingsPage, skipOffstage: false),
      findsOneWidget,
      reason: 'a visited tab keeps its state',
    );
    expect(find.byType(HistoryPage, skipOffstage: false), findsNothing);
  });

  group('launch screen theme', () {
    late List<Object?> calls;

    setUp(() {
      calls = <Object?>[];
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformChannels.launchChannel, (MethodCall call) async {
            calls.add(call.arguments);
            return null;
          });
    });

    test('follows the system until a theme is picked', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final ThemeController controller = ThemeController();
      await controller.load();
      await controller.syncLaunchTheme();
      expect(calls, isEmpty);
    });

    test('matches a picked theme', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final ThemeController controller = ThemeController();
      await controller.load();
      await controller.setMode(
        controller.mode == AppThemeMode.dark ? AppThemeMode.light : AppThemeMode.dark,
      );
      expect(calls, hasLength(1));
      expect((calls.single! as Map<Object?, Object?>)['theme'], controller.mode.name);
    });

    test('a pick saved earlier is applied after launch', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'fetchy.settings.themeMode': 'dark',
      });
      final ThemeController controller = ThemeController();
      await controller.load();
      await controller.syncLaunchTheme();
      expect((calls.single! as Map<Object?, Object?>)['theme'], 'dark');
    });
  });

  testWidgets('copied links are left alone when detection is switched off', (
    WidgetTester tester,
  ) async {
    await _launch(
      tester,
      clipboard: _freshLink(),
      settings: <String, Object>{'fetchy.settings.clipboardDetectionEnabled': false},
    );
    expect(find.text(bannerTitle), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, isEmpty);
  });

  group('cancelling a fetch', () {
    testWidgets('stops it at once, keeps the link, and ignores the late result', (
      WidgetTester tester,
    ) async {
      final Completer<Object?> extraction = Completer<Object?>();
      final List<String> cancelled = <String>[];
      await _launch(
        tester,
        engine: (MethodCall call) async {
          switch (call.method) {
            case 'extractMedia':
              return extraction.future;
            case 'cancelExtraction':
              cancelled.add((call.arguments as Map<Object?, Object?>)['url']! as String);
              return null;
          }
          return null;
        },
      );

      const String link = 'https://www.youtube.com/watch?v=slow';
      await tester.enterText(find.byType(TextField).first, link);
      await tester.pump();
      expect(find.text('Cancel'), findsNothing, reason: 'nothing to cancel yet');

      await tester.tap(find.text('Fetch'));
      // One frame to start the button's grow-in, then let it run.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Cancel'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(cancelled, <String>[link]);
      expect(find.text('Cancel'), findsNothing);
      expect(find.text('Fetch'), findsOneWidget, reason: 'ready to fetch again');
      expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, link);

      // The stopped extraction still answers, with a cancellation.
      extraction.completeError(
        PlatformException(code: 'extraction_canceled', message: 'Cancelled.'),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text("Couldn't fetch this link"), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  group('a link shared to Fetchy', () {
    testWidgets('is shown and fetched when the app opens, ahead of the clipboard', (
      WidgetTester tester,
    ) async {
      const String shared = 'https://www.youtube.com/watch?v=shared';
      final List<String> extracted = <String>[];
      int takes = 0;
      await _launch(
        tester,
        clipboard: _freshLink(),
        engine: (MethodCall call) async {
          switch (call.method) {
            case 'takeShareHandoff':
              takes++;
              return takes == 1
                  ? <String, Object?>{
                      'url': shared,
                      'choice': <String, Object?>{'audioOnly': true, 'audioLabel': 'MP3'},
                    }
                  : null;
            case 'extractMedia':
              final String url = (call.arguments as Map<Object?, Object?>)['url']! as String;
              extracted.add(url);
              return <Object?, Object?>{'sourceUrl': url, 'title': 'Shared clip', 'formats': <Object?>[]};
          }
          return null;
        },
      );

      expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, shared);
      expect(extracted, <String>[shared]);
      expect(find.text('Fetched'), findsOneWidget);
      expect(find.text(bannerTitle), findsNothing, reason: 'the share wins over the clipboard');
      expect(
        tester.widget<MediaPreview>(find.byType(MediaPreview)).initialChoice,
        const PreviewChoice(audioOnly: true, audioLabel: 'MP3'),
        reason: 'the quality picked in the share panel comes with it',
      );
    });

    testWidgets('cancelling it only stops waiting, never the shared extraction', (
      WidgetTester tester,
    ) async {
      const String shared = 'https://www.youtube.com/watch?v=sharedslow';
      final Completer<Object?> extraction = Completer<Object?>();
      final List<String> cancelled = <String>[];
      int takes = 0;
      await _launch(
        tester,
        engine: (MethodCall call) async {
          switch (call.method) {
            case 'takeShareHandoff':
              takes++;
              return takes == 1 ? <String, Object?>{'url': shared} : null;
            case 'extractMedia':
              return extraction.future;
            case 'cancelExtraction':
              cancelled.add((call.arguments as Map<Object?, Object?>)['url']! as String);
              return null;
          }
          return null;
        },
      );

      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Cancel'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(cancelled, isEmpty);
      expect(find.text('Fetch'), findsOneWidget);
      extraction.complete(null);
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('brings Home to the front when the app resumes on another tab', (
      WidgetTester tester,
    ) async {
      const String shared = 'https://www.youtube.com/watch?v=sharedlater';
      String? pending;
      await _launch(
        tester,
        engine: (MethodCall call) async {
          switch (call.method) {
            case 'takeShareHandoff':
              final String? url = pending;
              pending = null;
              return url == null ? null : <String, Object?>{'url': url};
            case 'extractMedia':
              final String url = (call.arguments as Map<Object?, Object?>)['url']! as String;
              return <Object?, Object?>{'sourceUrl': url, 'title': 'Shared clip', 'formats': <Object?>[]};
          }
          return null;
        },
      );

      await tester.tap(find.text('Settings').last);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(TextField), findsNothing, reason: 'Home is offstage');

      pending = shared;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (int i = 0; i < 8; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, shared);
      expect(find.text('Fetched'), findsOneWidget);
    });
  });

  group('the Fetch button', () {
    testWidgets('reads Fetched and cannot be pressed once the link is fetched', (
      WidgetTester tester,
    ) async {
      int extractions = 0;
      await _launch(
        tester,
        engine: (MethodCall call) async {
          if (call.method != 'extractMedia') return null;
          extractions++;
          return <Object?, Object?>{
            'sourceUrl': (call.arguments as Map<Object?, Object?>)['url'],
            'title': 'A clip',
            'formats': <Object?>[],
          };
        },
      );

      const String link = 'https://www.youtube.com/watch?v=done';
      await tester.enterText(find.byType(TextField).first, link);
      await tester.pump();
      await tester.tap(find.text('Fetch'));
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(find.text('Fetched'), findsOneWidget);
      expect(find.text('Fetch'), findsNothing);
      await tester.tap(find.text('Fetched'), warnIfMissed: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(extractions, 1, reason: 'pressing it again does nothing');

      // A different link can be fetched again.
      await tester.enterText(find.byType(TextField).first, '$link&t=1');
      await tester.pump();
      expect(find.text('Fetch'), findsOneWidget);
      expect(find.text('Fetched'), findsNothing);
    });

    testWidgets('stays Fetch after a failed fetch, to try again', (WidgetTester tester) async {
      await _launch(
        tester,
        engine: (MethodCall call) async {
          if (call.method != 'extractMedia') return null;
          throw PlatformException(code: 'network', message: 'offline');
        },
      );

      await tester.enterText(find.byType(TextField).first, 'https://www.youtube.com/watch?v=x');
      await tester.pump();
      await tester.tap(find.text('Fetch'));
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('Fetched'), findsNothing);
      expect(find.text('Fetch'), findsOneWidget);
    });
  });
}
