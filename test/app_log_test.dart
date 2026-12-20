import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/diagnostics/app_log.dart';
import 'package:fetchy/core/engine/downloader_engine.dart';
import 'package:fetchy/features/downloader/downloader_service.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/features/diagnostics/presentation/pages/app_log_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('what is recorded', () {
    test('credentials and link parameters never reach the log', () {
      final String clean = AppLog.sanitize(
        'ERROR: request failed\n'
        'Cookie: SID=abc123; HSID=xyz\n'
        'Authorization: Bearer eyJhbGciOi.secret\n'
        'GET https://rr1.googlevideo.com/videoplayback?expire=1&sig=SECRET&key=yt8\n'
        'see https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10 for details\n'
        'retry with access_token=tok456 and password=hunter2',
      );

      for (final String secret in <String>[
        'abc123',
        'xyz',
        'eyJhbGciOi',
        'SECRET',
        'yt8',
        'tok456',
        'hunter2',
        'dQw4w9WgXcQ',
      ]) {
        expect(clean, isNot(contains(secret)), reason: secret);
      }
      // Where each link went is kept.
      expect(clean, contains('https://rr1.googlevideo.com/videoplayback?…'));
      expect(clean, contains('https://www.youtube.com/watch?…'));
      expect(clean, contains('ERROR: request failed'));
    });

    test('a very long detail is cut short', () {
      expect(AppLog.sanitize('x' * 10000).length, lessThan(4100));
    });
  });

  group('the log on disk', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('fetchy_log_test'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('newest first, and still there after a restart', () async {
      final AppLog log = AppLog.forTesting(dir);
      await log.add(LogLevel.info, LogSource.download, 'Downloaded: A');
      await log.add(LogLevel.error, LogSource.fetch, "Couldn't fetch", details: 'Code: network');

      final List<LogEntry> again = await AppLog.forTesting(dir).entries();
      expect(again.map((LogEntry e) => e.message), <String>["Couldn't fetch", 'Downloaded: A']);
      expect(again.first.level, LogLevel.error);
      expect(again.first.source, LogSource.fetch);
      expect(again.first.details, 'Code: network');
    });

    /// The main app and the share panel both see a download finish.
    test('an event seen twice is recorded once', () async {
      final AppLog app = AppLog.forTesting(dir);
      final AppLog sharePanel = AppLog.forTesting(dir);
      await app.add(LogLevel.info, LogSource.download, 'Downloaded: A', key: 'download:1:completed:');
      await sharePanel.add(LogLevel.info, LogSource.download, 'Downloaded: A', key: 'download:1:completed:');

      expect(await app.entries(), hasLength(1));
    });

    test('only the newest entries are kept', () async {
      final AppLog log = AppLog.forTesting(dir);
      for (int i = 0; i < AppLog.maxEntries + 80; i++) {
        await log.add(LogLevel.info, LogSource.app, 'entry $i');
      }
      final List<LogEntry> entries = await log.entries();
      expect(entries.length, lessThanOrEqualTo(AppLog.maxEntries + 60));
      expect(entries.first.message, 'entry ${AppLog.maxEntries + 79}');
      expect(entries.any((LogEntry e) => e.message == 'entry 0'), isFalse);
    });

    test('clearing empties it', () async {
      final AppLog log = AppLog.forTesting(dir);
      await log.add(LogLevel.error, LogSource.app, 'boom');
      await log.clear();
      expect(await log.entries(), isEmpty);
    });

    test('a damaged line is skipped, not fatal', () async {
      final AppLog log = AppLog.forTesting(dir);
      await log.add(LogLevel.info, LogSource.app, 'kept');
      File('${dir.path}${Platform.pathSeparator}fetchy_log.jsonl')
          .writeAsStringSync('{not json\n', mode: FileMode.append);
      expect((await log.entries()).single.message, 'kept');
    });
  });

  test('as text: oldest first, with details indented', () {
    final String text = AppLog.asText(<LogEntry>[
      LogEntry(
        time: DateTime(2026, 10, 18, 12, 5),
        level: LogLevel.error,
        source: LogSource.fetch,
        message: 'second',
        details: 'line one\nline two',
      ),
      LogEntry(
        time: DateTime(2026, 10, 18, 12),
        level: LogLevel.info,
        source: LogSource.download,
        message: 'first',
      ),
    ], header: 'Fetchy app log');

    final List<String> lines = text.trim().split('\n');
    expect(lines.first, 'Fetchy app log');
    expect(lines[1], contains('INFO'));
    expect(lines[1], contains('[download]  first'));
    expect(lines[2], contains('ERROR'));
    expect(lines[3], '    line one');
    expect(lines[4], '    line two');
  });

  group('the App log screen', () {
    Future<AppLog> show(WidgetTester tester) async {
      final AppLog log = AppLog.forTesting(null);
      await tester.runAsync(() async {
        await log.add(LogLevel.info, LogSource.download, 'Downloaded: A clip');
        await log.add(LogLevel.error, LogSource.fetch, "Couldn't fetch from youtube.com", details: 'Code: network');
      });
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        supportedLocales: LocalizationConfig.supportedLocales,
        localizationsDelegates: LocalizationConfig.delegates,
        home: AppLogPage(log: log),
      ));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      return log;
    }

    testWidgets('lists entries, newest first, and filters them', (WidgetTester tester) async {
      await show(tester);

      expect(find.text("Couldn't fetch from youtube.com"), findsOneWidget);
      expect(find.text('Downloaded: A clip'), findsOneWidget);
      expect(
        tester.getTopLeft(find.text("Couldn't fetch from youtube.com")).dy,
        lessThan(tester.getTopLeft(find.text('Downloaded: A clip')).dy),
      );

      await tester.tap(find.text('Errors'));
      await tester.pumpAndSettle();
      expect(find.text('Downloaded: A clip'), findsNothing);
      expect(find.text("Couldn't fetch from youtube.com"), findsOneWidget);
    });

    testWidgets('an entry opens to its details', (WidgetTester tester) async {
      await show(tester);
      expect(find.text('Code: network'), findsNothing);

      await tester.tap(find.text("Couldn't fetch from youtube.com"));
      await tester.pumpAndSettle();
      expect(find.text('Code: network'), findsOneWidget);
      expect(find.text('Copy entry'), findsOneWidget);
    });

    testWidgets('clearing asks first, then empties it', (WidgetTester tester) async {
      final AppLog log = await show(tester);

      await tester.tap(find.byTooltip('Clear log'));
      await tester.pumpAndSettle();
      expect(find.text('Clear the log?'), findsOneWidget);

      await tester.tap(find.text('Clear'));
      // The dialog closes first; the clear starts once it has.
      await tester.pumpAndSettle();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(await tester.runAsync(log.entries), isEmpty);
      expect(find.text('Nothing here yet'), findsOneWidget);
    });
  });

  /// The hooks feed the shared log; a failed fetch is the commonest entry.
  test('a failed fetch is recorded, scrubbed, with its category', () async {
    final DownloaderService service = DownloaderService(engine: _FailingEngine());
    await AppLog.instance.clear();

    await service.extract('https://www.youtube.com/watch?v=abc&token=secret');

    final LogEntry entry = (await AppLog.instance.entries()).first;
    expect(entry.level, LogLevel.error);
    expect(entry.source, LogSource.fetch);
    expect(entry.message, contains('www.youtube.com'));
    expect(entry.details, contains('Category: platformRestricted'));
    expect(entry.details, isNot(contains('secret')));
  });

  /// The phone can hide the engine's own timing output; this is where a slow
  /// fetch can still be explained.
  test('a successful fetch records where its time went, and only the host', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      PlatformChannels.engineChannel,
      (MethodCall call) async => <Object?, Object?>{
        'sourceUrl': 'https://www.youtube.com/watch?v=abc&token=secret',
        'title': 'A clip',
        'timing': <Object?, Object?>{
          'engineWaitMs': 3200,
          'extractionMs': 4100,
          'passes': 2,
          'hasCookies': false,
          'engineVersion': '2026.09.01',
        },
      },
    );
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(PlatformChannels.engineChannel, null));
    await AppLog.instance.clear();

    await PlatformDownloaderEngine.instance.extract('https://www.youtube.com/watch?v=abc&token=secret');
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final LogEntry entry = (await AppLog.instance.entries()).first;
    expect(entry.level, LogLevel.info);
    expect(entry.source, LogSource.fetch);
    expect(entry.message, startsWith('Fetched from www.youtube.com in '));
    expect(entry.details, contains('Waiting for the engine: 3.2 s'));
    expect(entry.details, contains('yt-dlp: 4.1 s (2 passes'));
    expect(entry.details, contains('yt-dlp version: 2026.09.01'));
    expect('${entry.message}${entry.details}', isNot(contains('secret')));
  });
}

class _FailingEngine implements DownloaderEngine {
  @override
  Future<MediaInfo> extract(String url, {String? timingRunId}) async => throw const EngineException(
    EngineErrorCode.extractionFailed,
    'ERROR: [youtube] abc: Video unavailable https://www.youtube.com/watch?v=abc&token=secret',
  );

  @override
  Future<void> cancelExtraction(String url) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
