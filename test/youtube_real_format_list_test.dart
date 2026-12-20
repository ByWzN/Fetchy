// The real format list of one YouTube video (yt-dlp -F, Nov 2026). Each
// height has H.264 and VP9 both direct and over HLS, plus AV1 — and the HLS
// VP9 copy is labelled "mp4". 720p and 480p used to come out as the VP9 WEBM
// beside a real H.264 MP4, because the comparison went round in a circle.
import 'package:flutter_test/flutter_test.dart';

import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/format_selector.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';

const int _mib = 1048576;

MediaFormat _v(String id, String ext, int w, int h, double fps, String vcodec, double tbr,
        {double? mib, double? approxMib, required String proto, String? range}) =>
    MediaFormat(
      formatId: id, extension: ext, width: w, height: h, fps: fps,
      videoCodec: vcodec, audioCodec: 'none', totalBitrate: tbr,
      filesize: mib == null ? null : (mib * _mib).round(),
      filesizeApprox: approxMib == null ? null : (approxMib * _mib).round(),
      protocol: proto, dynamicRange: range,
    );

MediaFormat _a(String id, String ext, String acodec, double abr, double mib) => MediaFormat(
      formatId: id, extension: ext, videoCodec: 'none', audioCodec: acodec,
      audioBitrate: abr, totalBitrate: abr, filesize: (mib * _mib).round(), protocol: 'https',
    );

List<MediaFormat> list({String? hlsRange}) {
  MediaFormat h(String id, int w, int ht, String c, double tbr, double mib) =>
      _v(id, 'mp4', w, ht, 25, c, tbr, approxMib: mib, proto: 'm3u8_native', range: hlsRange);
  MediaFormat d(String id, String ext, int w, int ht, String c, double tbr, double mib) =>
      _v(id, ext, w, ht, 25, c, tbr, mib: mib, proto: 'https', range: 'SDR');
  return <MediaFormat>[
    _a('139', 'm4a', 'mp4a.40.5', 49, 2.02),
    _a('249', 'webm', 'opus', 52, 2.13),
    _a('250', 'webm', 'opus', 68, 2.80),
    _a('140', 'm4a', 'mp4a.40.2', 129, 5.35),
    _a('251', 'webm', 'opus', 132, 5.47),
    h('230', 640, 360, 'avc1.4D401E', 803, 33.22),
    d('134', 'mp4', 640, 360, 'avc1.4D401E', 360, 14.89),
    h('605', 640, 360, 'vp09.00.21.08', 546, 22.57),
    d('243', 'webm', 640, 360, 'vp9', 260, 10.73),
    d('396', 'mp4', 640, 360, 'av01.0.01M.08', 206, 8.53),
    h('231', 854, 480, 'avc1.4D401E', 1356, 56.08),
    d('135', 'mp4', 854, 480, 'avc1.4D401E', 720, 29.74),
    h('606', 854, 480, 'vp09.00.30.08', 853, 35.28),
    d('244', 'webm', 854, 480, 'vp9', 421, 17.38),
    d('397', 'mp4', 854, 480, 'av01.0.04M.08', 314, 12.98),
    h('232', 1280, 720, 'avc1.4D401F', 2574, 106.48),
    d('136', 'mp4', 1280, 720, 'avc1.4D401F', 1378, 56.96),
    h('609', 1280, 720, 'vp09.00.31.08', 1545, 63.90),
    d('247', 'webm', 1280, 720, 'vp9', 748, 30.91),
    d('398', 'mp4', 1280, 720, 'av01.0.05M.08', 558, 23.08),
    h('270', 1920, 1080, 'avc1.640028', 4561, 188.68),
    d('137', 'mp4', 1920, 1080, 'avc1.640028', 2623, 108.42),
    h('614', 1920, 1080, 'vp09.00.40.08', 2566, 106.14),
    d('248', 'webm', 1920, 1080, 'vp9', 1176, 48.59),
    d('399', 'mp4', 1920, 1080, 'av01.0.08M.08', 873, 36.07),
  ];
}

void main() {
  for (final bool reversed in <bool>[false, true]) {
    final String order = reversed ? 'reversed' : 'as listed';

    test('every height is the direct H.264 MP4 with AAC ($order)', () {
      final MediaSelectionCatalog catalog = _catalog(list(hlsRange: 'SDR'), reversed);
      const Map<int, String> expected = <int, String>{
        1080: '137', 720: '136', 480: '135', 360: '134',
      };
      expected.forEach((int height, String id) {
        final FormatCandidate candidate = catalog.resolutionForHeight(height)!.candidate;
        expect(candidate.primary.formatId, id, reason: '${height}p');
        expect(candidate.audio!.formatId, '140', reason: '${height}p');
        expect(FormatSelector.outputContainerOf(candidate), 'mp4', reason: '${height}p');
      });
    });

    // An unreported range on one side keeps the same-picture rules out of
    // it on purpose (format_selector_protocol_test); the result must still
    // be H.264 in an MP4, never a VP9 WEBM.
    test('without a range on the HLS side it is still H.264 MP4 ($order)', () {
      final MediaSelectionCatalog catalog = _catalog(list(), reversed);
      for (final int height in <int>[1080, 720, 480, 360]) {
        final FormatCandidate candidate = catalog.resolutionForHeight(height)!.candidate;
        expect(FormatSelector.codecFamilyOf(candidate.primary.videoCodec), 'avc',
            reason: '${height}p');
        expect(FormatSelector.outputContainerOf(candidate), 'mp4', reason: '${height}p');
      }
    });
  }
}

MediaSelectionCatalog _catalog(List<MediaFormat> formats, bool reversed) =>
    MediaSelectionCatalog.from(
      FormatParser.parse(reversed ? formats.reversed.toList() : formats),
    );
