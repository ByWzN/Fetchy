import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fetchy/app/theme/app_theme.dart';
import 'package:fetchy/core/localization/localization_config.dart';
import 'package:fetchy/features/downloader/download_options.dart';
import 'package:fetchy/features/downloader/downloader_service.dart';
import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/format_selector.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';

MediaFormat _video(
  String id, {
  required int height,
  required String ext,
  required String vcodec,
  required double tbr,
  String range = 'SDR',
}) => MediaFormat(
  formatId: id,
  extension: ext,
  height: height,
  width: height * 16 ~/ 9,
  fps: 30,
  videoCodec: vcodec,
  audioCodec: 'none',
  totalBitrate: tbr,
  filesize: (tbr * 1000).round(),
  dynamicRange: range,
  protocol: 'https',
);

const MediaFormat aac140 = MediaFormat(
  formatId: '140', extension: 'm4a', videoCodec: 'none', audioCodec: 'mp4a.40.2',
  audioBitrate: 129, filesize: 3000000, protocol: 'https',
);
const MediaFormat opus251 = MediaFormat(
  formatId: '251', extension: 'webm', videoCodec: 'none', audioCodec: 'opus',
  audioBitrate: 135, filesize: 3200000, protocol: 'https',
);

/// The shape of a real YouTube video: H.264 and VP9 at 1080p (VP9 at the
/// higher bitrate), VP9 alone at 4K, and Opus as the "best" audio.
final List<MediaFormat> youtube = <MediaFormat>[
  _video('137', height: 1080, ext: 'mp4', vcodec: 'avc1.640028', tbr: 4400),
  _video('248', height: 1080, ext: 'webm', vcodec: 'vp9', tbr: 4900),
  _video('313', height: 2160, ext: 'webm', vcodec: 'vp9', tbr: 18000),
  aac140,
  opus251,
];

MediaSelectionCatalog _catalog(
  List<MediaFormat> formats, {
  AudioTrackPreference audioTrack = AudioTrackPreference.automatic,
}) => MediaSelectionCatalog.from(FormatParser.parse(formats), audioTrack: audioTrack);

FormatCandidate _at(MediaSelectionCatalog catalog, int height) =>
    catalog.resolutionForHeight(height)!.candidate;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('a real MP4 by default', () {
    test('1080p is the H.264 MP4 with AAC — no longer VP9 + Opus, or MKV', () {
      final FormatCandidate candidate = _at(_catalog(youtube), 1080);
      expect(candidate.primary.formatId, '137');
      expect(candidate.audio!.formatId, '140');
      expect(FormatSelector.outputContainerOf(candidate), 'mp4');
      expect(formatExpressionFor(candidate), '137+bestaudio[ext=m4a]/137+bestaudio/best');
    });

    test('a quality that only exists as WEBM stays WEBM, and is called that', () {
      final FormatCandidate candidate = _at(_catalog(youtube), 2160);
      expect(candidate.primary.formatId, '313');
      expect(candidate.audio!.formatId, '251', reason: 'WEBM audio keeps the file a WEBM');
      expect(FormatSelector.outputContainerOf(candidate), 'webm');
    });

    test('an MP4 video with no AAC to pair still gets audio, honestly as MKV', () {
      final FormatCandidate candidate = _at(
        _catalog(<MediaFormat>[
          _video('137', height: 1080, ext: 'mp4', vcodec: 'avc1.640028', tbr: 4400),
          opus251,
        ]),
        1080,
      );
      expect(candidate.audio!.formatId, '251');
      expect(FormatSelector.outputContainerOf(candidate), 'mkv');
    });

    test('a single-file format is whatever it is', () {
      final FormatCandidate single = FormatCandidate.combined(
        FormatParser.parse(<MediaFormat>[
          const MediaFormat(
            formatId: 'hd', extension: 'mp4', height: 720, width: 1280,
            videoCodec: 'avc1', audioCodec: 'mp4a.40.2', protocol: 'https',
          ),
        ]).videoAndAudio.single,
      );
      expect(FormatSelector.outputContainerOf(single), 'mp4');
      expect(formatExpressionFor(single), 'hd');
    });
  });

  group('what the MP4 preference must not do', () {
    test('it never trades HDR for SDR', () {
      final FormatCandidate candidate = _at(
        _catalog(<MediaFormat>[
          _video('137', height: 1080, ext: 'mp4', vcodec: 'avc1.640028', tbr: 4400),
          _video('337', height: 1080, ext: 'webm', vcodec: 'vp09.02', tbr: 9000, range: 'HDR10'),
          aac140,
          opus251,
        ]),
        1080,
      );
      expect(candidate.primary.formatId, '337');
    });

    test('AV1 does not beat VP9 just for being MP4 — phones stutter on it', () {
      final FormatCandidate candidate = _at(
        _catalog(<MediaFormat>[
          _video('401', height: 2160, ext: 'mp4', vcodec: 'av01.0.12M.08', tbr: 12000),
          _video('313', height: 2160, ext: 'webm', vcodec: 'vp9', tbr: 18000),
          aac140,
          opus251,
        ]),
        2160,
      );
      expect(candidate.primary.formatId, '313', reason: 'the bitrate decides, as before');
    });
  });

  group('the Advanced "Audio track" option', () {
    test('offers only the kinds this media has', () {
      expect(_catalog(youtube).audioTracks, <AudioTrackPreference>[
        AudioTrackPreference.aac,
        AudioTrackPreference.opus,
      ]);
      expect(
        _catalog(<MediaFormat>[youtube.first, aac140]).audioTracks,
        <AudioTrackPreference>[AudioTrackPreference.aac],
      );
    });

    test('Opus with the H.264 video: the user gets Opus, in an MKV', () {
      final FormatCandidate candidate = _at(
        _catalog(youtube, audioTrack: AudioTrackPreference.opus),
        1080,
      );
      expect(candidate.primary.formatId, '137');
      expect(candidate.audio!.formatId, '251');
      expect(FormatSelector.outputContainerOf(candidate), 'mkv');
      expect(formatExpressionFor(candidate), '137+bestaudio[ext=webm]/137+bestaudio/best');
    });

    test('AAC with the 4K VP9 video: AAC, in an MKV', () {
      final FormatCandidate candidate = _at(
        _catalog(youtube, audioTrack: AudioTrackPreference.aac),
        2160,
      );
      expect(candidate.audio!.formatId, '140');
      expect(FormatSelector.outputContainerOf(candidate), 'mkv');
    });

    test('is saved, and read back, by name', () {
      expect(AudioTrackPreference.aac.wireValue, 'aac');
      expect(AudioTrackPreference.automatic.wireValue, isNull);
      expect(AudioTrackPreference.fromWire('opus'), AudioTrackPreference.opus);
      expect(AudioTrackPreference.fromWire('nonsense'), AudioTrackPreference.automatic);
      expect(AudioTrackPreference.fromWire(null), AudioTrackPreference.automatic);
    });
  });

  group('the file is written in the container that was shown', () {
    MediaInfo info() => MediaInfo(
      sourceUrl: 'https://youtu.be/abc',
      title: 'A clip',
      duration: const Duration(minutes: 3),
      formats: youtube,
    );

    test('a merge sends its container; the user\'s own options are kept', () {
      final DownloadSelection selection = DownloadSelection(
        mediaInfo: info(),
        candidate: _at(_catalog(youtube), 1080),
        downloadOptions: const DownloadOptions(video: VideoDownloadOptions(filename: 'Mine')),
      );
      final Map<String, Object?> video =
          selection.requestOptions!.toChannelArgument()!['video']! as Map<String, Object?>;
      expect(video['mergeFormat'], 'mp4');
      expect(video['filename'], 'Mine');
      expect(selection.downloadOptions!.video!.mergeContainer, isNull,
          reason: 'the sheet\'s own state is untouched');
    });

    test('a single file sends nothing extra', () {
      final DownloadSelection selection = DownloadSelection(
        mediaInfo: info(),
        candidate: FormatCandidate.combined(
          FormatParser.parse(<MediaFormat>[
            const MediaFormat(
              formatId: 'hd', extension: 'mp4', height: 720, width: 1280,
              videoCodec: 'avc1', audioCodec: 'mp4a.40.2', protocol: 'https',
            ),
          ]).videoAndAudio.single,
        ),
      );
      expect(selection.requestOptions, isNull);
    });
  });

  testWidgets('the preview says MP4 for 1080p, and marks 4K as WEBM', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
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
          child: MediaPreview(
            mediaInfo: MediaInfo(
              sourceUrl: 'https://youtu.be/abc',
              title: 'A clip',
              duration: const Duration(minutes: 3),
              formats: youtube,
            ),
            onDownloadRequested: (_) {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // 4K is picked by default: its chip and the summary both say WEBM.
    expect(find.textContaining('WEBM'), findsNWidgets(2));

    await tester.tap(find.text('1080p'));
    await tester.pumpAndSettle();
    expect(find.text('MP4'), findsOneWidget, reason: 'the summary names the real container');
    // The 4K chip still warns; the 1080p one needs no note.
    expect(find.textContaining('WEBM'), findsOneWidget);
  });
}
