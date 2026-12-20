import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/app/widgets/fetchy_selectors.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';
import 'package:fetchy/features/media/preview_choice.dart';

MediaFormat _video(String id, int height, double tbr) => MediaFormat(
  formatId: id,
  extension: 'mp4',
  height: height,
  width: height * 16 ~/ 9,
  fps: 30,
  videoCodec: 'avc1.640028',
  audioCodec: 'none',
  totalBitrate: tbr,
  filesize: (tbr * 1000).round(),
  protocol: 'https',
);

const MediaFormat _aac = MediaFormat(
  formatId: '140', extension: 'm4a', videoCodec: 'none', audioCodec: 'mp4a.40.2',
  audioBitrate: 129, filesize: 3000000, protocol: 'https',
);
const MediaFormat _opus = MediaFormat(
  formatId: '251', extension: 'webm', videoCodec: 'none', audioCodec: 'opus',
  audioBitrate: 135, filesize: 3200000, protocol: 'https',
);

final List<MediaFormat> _formats = <MediaFormat>[
  _video('137', 1080, 4400),
  _video('136', 720, 2400),
  _video('401', 2160, 18000),
  _aac,
  _opus,
];

MediaInfo _info() => MediaInfo(
  sourceUrl: 'https://youtu.be/abc',
  title: 'A clip',
  duration: const Duration(minutes: 3),
  formats: _formats,
  extractionToken: 'tok-1',
);

/// Pumps a preview and returns what it reports.
Future<({List<DownloadSelection?> selections, List<PreviewChoice> choices})> _pump(
  WidgetTester tester, {
  PreviewChoice? initialChoice,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  tester.view.devicePixelRatio = 2.75;
  tester.view.physicalSize = const Size(400 * 2.75, 2000 * 2.75);
  addTearDown(tester.view.reset);

  final List<DownloadSelection?> selections = <DownloadSelection?>[];
  final List<PreviewChoice> choices = <PreviewChoice>[];
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    supportedLocales: LocalizationConfig.supportedLocales,
    localizationsDelegates: LocalizationConfig.delegates,
    home: Scaffold(
      body: SingleChildScrollView(
        child: MediaPreview(
          mediaInfo: _info(),
          onDownloadRequested: (_) {},
          onSelectionChanged: selections.add,
          initialChoice: initialChoice,
          onChoiceChanged: choices.add,
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return (selections: selections, choices: choices);
}

void main() {
  group('PreviewChoice', () {
    test('survives the channel', () {
      const PreviewChoice choice = PreviewChoice(
        audioOnly: false,
        height: 1080,
        audioLabel: 'M4A',
        extractionToken: 'tok',
      );
      expect(PreviewChoice.fromMap(choice.toMap()), choice);
    });

    test('anything malformed is no choice', () {
      expect(PreviewChoice.fromMap(null), isNull);
      expect(PreviewChoice.fromMap('x'), isNull);
      expect(PreviewChoice.fromMap(<String, Object?>{'height': 1080}), isNull);
      expect(
        PreviewChoice.fromMap(<String, Object?>{'audioOnly': false, 'height': -1})!.height,
        isNull,
      );
    });
  });

  group('a preview opened with a choice', () {
    testWidgets('opens on the chosen quality', (WidgetTester tester) async {
      final reports = await _pump(
        tester,
        initialChoice: const PreviewChoice(audioOnly: false, height: 1080),
      );
      expect(reports.selections.last!.candidate.primary.height, 1080);
      expect(reports.choices, isEmpty, reason: 'only the user\'s own changes are reported');
    });

    testWidgets('keeps the default when that quality is not offered', (WidgetTester tester) async {
      final reports = await _pump(
        tester,
        initialChoice: const PreviewChoice(audioOnly: false, height: 480),
      );
      expect(reports.selections.last!.candidate.primary.height, 2160);
    });

    testWidgets('ignores a choice made on another extraction', (WidgetTester tester) async {
      final reports = await _pump(
        tester,
        initialChoice: const PreviewChoice(audioOnly: false, height: 1080, extractionToken: 'tok-0'),
      );
      expect(reports.selections.last!.candidate.primary.height, 2160);
    });

    testWidgets('opens audio only, on the chosen format', (WidgetTester tester) async {
      final List<AudioOutputOption> outputs = MediaSelectionCatalog.from(
        FormatParser.parse(_formats),
        capabilities: AudioProcessingCapabilities.bundled,
      ).audioOutputs;
      expect(outputs.length, greaterThan(1));
      final String notDefault = outputs.last.label;

      final reports = await _pump(
        tester,
        initialChoice: PreviewChoice(audioOnly: true, audioLabel: notDefault),
      );
      final DownloadSelection selection = reports.selections.last!;
      expect(selection.isAudioOnly, isTrue);
      expect(selection.audioOutput!.label, notDefault);
    });
  });

  testWidgets('reports the quality the user picks, with its extraction', (WidgetTester tester) async {
    final reports = await _pump(tester);
    expect(reports.choices, isEmpty);

    await tester.tap(find.widgetWithText(FetchyChoiceChip, '1080p'));
    await tester.pumpAndSettle();

    expect(reports.choices.single.height, 1080);
    expect(reports.choices.single.audioOnly, isFalse);
    expect(reports.choices.single.extractionToken, 'tok-1');

    // The same pick again is not a change.
    await tester.tap(find.widgetWithText(FetchyChoiceChip, '1080p'));
    await tester.pumpAndSettle();
    expect(reports.choices, hasLength(1));
  });
}
