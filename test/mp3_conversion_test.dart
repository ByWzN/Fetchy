import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/engine/downloader_engine.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/features/downloader/download_job.dart';
import 'package:fetchy/features/downloader/download_job_request.dart';
import 'package:fetchy/features/downloader/download_options.dart';
import 'package:fetchy/features/downloader/presentation/download_status_cards.dart';
import 'package:fetchy/l10n/generated/app_localizations_en.dart';
import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';

const String _noticeTitle = 'MP3 takes a little longer';
const String _dontShowAgain = "Don't show this again";

MediaInfo _info({List<MediaFormat>? formats}) => MediaInfo(
  sourceUrl: 'https://youtu.be/abc',
  webpageUrl: 'https://www.youtube.com/watch?v=abc',
  title: 'A song',
  duration: const Duration(minutes: 4),
  formats: formats ??
      const <MediaFormat>[
        MediaFormat(
          formatId: '140',
          extension: 'm4a',
          audioCodec: 'mp4a.40.2',
          videoCodec: 'none',
          audioBitrate: 129,
          filesize: 3000000,
          protocol: 'https',
        ),
        MediaFormat(
          formatId: '251',
          extension: 'webm',
          audioCodec: 'opus',
          videoCodec: 'none',
          audioBitrate: 160,
          filesize: 3500000,
          protocol: 'https',
        ),
      ],
);

MediaSelectionCatalog _catalog(MediaInfo info, {AudioProcessingCapabilities? capabilities}) =>
    MediaSelectionCatalog.from(
      FormatParser.parse(info.formats),
      capabilities: capabilities ?? AudioProcessingCapabilities.bundled,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MP3 sits with the other audio formats', () {
    test('offered after the source formats, as a conversion of the best one', () {
      final List<AudioOutputOption> outputs = _catalog(_info()).audioOutputs;
      expect(outputs.map((AudioOutputOption o) => o.label), <String>['M4A', 'OPUS', 'MP3']);

      final AudioOutputOption mp3 = outputs.last;
      expect(mp3.requiresProcessing, isTrue);
      expect(mp3.outputBitrateKbps, 192);
      expect(mp3.bitrate, 192);
      // 192 kbps for four minutes, stated as an estimate.
      expect(mp3.size(const Duration(minutes: 4)).bytes, 192 * 125 * 240);
      expect(mp3.size(const Duration(minutes: 4)).isApproximate, isTrue);
      expect(mp3.size(null).isKnown, isFalse);
    });

    test('a source that already is MP3 is offered as itself, not converted', () {
      final MediaInfo info = _info(formats: const <MediaFormat>[
        MediaFormat(
          formatId: 'http_mp3',
          extension: 'mp3',
          audioCodec: 'mp3',
          videoCodec: 'none',
          protocol: 'https',
        ),
      ]);
      final List<AudioOutputOption> outputs = _catalog(info).audioOutputs;
      expect(outputs, hasLength(1));
      expect(outputs.single.label, 'MP3');
      expect(outputs.single.requiresProcessing, isFalse);
    });

    test('without the capability nothing is offered that cannot be made', () {
      final List<AudioOutputOption> outputs =
          _catalog(_info(), capabilities: AudioProcessingCapabilities.none).audioOutputs;
      expect(outputs.map((AudioOutputOption o) => o.label), isNot(contains('MP3')));
    });
  });

  group('the conversion travels with the request', () {
    DownloadSelection select(String label, {DownloadOptions? options}) {
      final MediaInfo info = _info();
      final AudioOutputOption output = _catalog(info)
          .audioOutputs
          .firstWhere((AudioOutputOption o) => o.label == label);
      return DownloadSelection(
        mediaInfo: info,
        candidate: output.source,
        audioOutput: output,
        downloadOptions: options,
      );
    }

    test('MP3 asks native to convert, at the stated bitrate', () {
      final Map<String, Object?> audio =
          select('MP3').requestOptions!.toChannelArgument()!['audio']! as Map<String, Object?>;
      expect(audio['convert'], <String, Object?>{'format': 'mp3', 'bitrateKbps': 192, 'durationSeconds': 240});
    });

    test('the saved resume request converts too', () {
      final DownloadJob job = jobFromSelection(id: 'dl', selection: select('MP3'));
      final Map<String, Object?> audio =
          job.request!.options!['audio']! as Map<String, Object?>;
      expect(audio['convert'], <String, Object?>{'format': 'mp3', 'bitrateKbps': 192, 'durationSeconds': 240});
      expect(job.qualityLabel, 'MP3', reason: 'an MP3 is a different download from its source');
    });

    test("the user's own tags are kept alongside the conversion", () {
      final DownloadSelection selection = select(
        'MP3',
        options: const DownloadOptions(
          audio: AudioDownloadOptions(title: 'Song', artist: 'Artist'),
        ),
      );
      final Map<String, Object?> audio =
          selection.requestOptions!.toChannelArgument()!['audio']! as Map<String, Object?>;
      expect(audio['title'], 'Song');
      expect(audio['artist'], 'Artist');
      expect(audio['convert'], isNotNull);
      expect(selection.downloadOptions!.audio!.conversion, isNull,
          reason: 'the sheet state itself is untouched');
    });

    test('a source format sends exactly what it did before', () {
      final DownloadSelection selection = select('OPUS');
      expect(selection.requestOptions, isNull);
      expect(jobFromSelection(id: 'dl', selection: selection).request!.options, isNull);
    });
  });

  group('the first-time note', () {
    Future<void> pumpPreview(WidgetTester tester) async {
      tester.view.devicePixelRatio = 2.75;
      tester.view.physicalSize = const Size(400 * 2.75, 2000 * 2.75);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        supportedLocales: LocalizationConfig.supportedLocales,
        localizationsDelegates: LocalizationConfig.delegates,
        home: Scaffold(
          body: SingleChildScrollView(
            child: MediaPreview(mediaInfo: _info(), onDownloadRequested: (_) {}),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    Future<void> tapMp3(WidgetTester tester) async {
      await tester.tap(find.text('MP3'));
      // The tap first reads a saved setting, which completes asynchronously.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
    }

    testWidgets('says MP3 takes longer, and stays away once told to', (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await pumpPreview(tester);

      expect(find.text('Converted'), findsOneWidget);
      await tapMp3(tester);
      expect(find.text(_noticeTitle), findsOneWidget);
      expect(find.textContaining('can stay at 100%'), findsOneWidget);

      await tester.tap(find.text(_dontShowAgain));
      await tester.pump();
      await tester.tap(find.text('OK'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.text(_noticeTitle), findsNothing);
      expect(find.text('Convert to MP3'), findsOneWidget, reason: 'the choice stands');

      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('fetchy.settings.conversionNoticeDismissed'), isTrue);

      await tester.tap(find.text('OPUS'));
      await tester.pumpAndSettle();
      await tapMp3(tester);
      expect(find.text(_noticeTitle), findsNothing);
    });

    testWidgets('without the tick it shows again next time', (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await pumpPreview(tester);

      await tapMp3(tester);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('OPUS'));
      await tester.pumpAndSettle();
      await tapMp3(tester);
      expect(find.text(_noticeTitle), findsOneWidget);
    });

    testWidgets('a source format never shows it', (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await pumpPreview(tester);

      await tester.tap(find.text('OPUS'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pumpAndSettle();
      expect(find.text(_noticeTitle), findsNothing);
    });
  });

  group('progress while converting', () {
    test('the engine says converting, with the conversion percentage', () {
      final DownloadEvent event = DownloadEvent.fromMap(<Object?, Object?>{
        'downloadId': 'dl',
        'status': 'converting',
        'progress': 40.0,
      });
      expect(event.status, DownloadStatus.converting);
      expect(event.progress, 0.4);
      expect(event.isTerminal, isFalse);
    });

    Future<void> pumpCard(WidgetTester tester, DownloadEvent event) async {
      final MediaInfo info = _info();
      final AudioOutputOption mp3 = _catalog(info).audioOutputs.last;
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: DownloadProgressCard(
            strings: AppLocalizationsEn(),
            event: event,
            selection: DownloadSelection(
              mediaInfo: info,
              candidate: mp3.source,
              audioOutput: mp3,
            ),
            onCancel: () {},
          ),
        ),
      ));
    }

    testWidgets('the card shows the conversion, not a frozen 100%', (WidgetTester tester) async {
      await pumpCard(
        tester,
        const DownloadEvent(downloadId: 'dl', status: DownloadStatus.converting, progress: 0.4),
      );
      expect(find.text('40%'), findsOneWidget);
      expect(find.text('Converting to MP3…'), findsOneWidget);
      expect(find.textContaining('/s'), findsNothing, reason: 'no speed while converting');
    });

    testWidgets('without a known length it still says what is happening', (WidgetTester tester) async {
      await pumpCard(tester, const DownloadEvent(downloadId: 'dl', status: DownloadStatus.converting));
      expect(find.text('Converting to MP3…'), findsOneWidget);
      expect(find.text('Download will start soon'), findsNothing);
    });
  });
}
