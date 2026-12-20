import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/format_selector.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

/// Protocol tie-break in the video-quality comparator.
///
/// A fragmented format's `tbr` is the manifest's advertised peak bandwidth; a
/// direct format's is the stream's real average. The fixtures below are the
/// measured values from one YouTube video, taken with this project's own
/// bundled engine, where that difference made Fetchy pick the slower delivery
/// of identical media.
MediaFormat _format({
  required String id,
  required String protocol,
  required int height,
  required int width,
  double fps = 25,
  String vcodec = 'avc1.4d401e',
  String acodec = 'none',
  double? tbr,
  int? filesize,
  int? filesizeApprox,
  String? dynamicRange = 'SDR',
  String extension = 'mp4',
}) => MediaFormat(
  formatId: id,
  extension: extension,
  height: height,
  width: width,
  fps: fps,
  videoCodec: vcodec,
  audioCodec: acodec,
  totalBitrate: tbr,
  filesize: filesize,
  filesizeApprox: filesizeApprox,
  dynamicRange: dynamicRange,
  protocol: protocol,
);

// ---------------------------------------------------------------- fixtures
// Exactly as reported by yt-dlp 2026.08.19 for the benchmarked video.

final MediaFormat f135 = _format(
  id: '135', protocol: 'https', height: 480, width: 854,
  vcodec: 'avc1.4d401e', tbr: 155.024,
  filesize: 33582862, filesizeApprox: 33582849,
);
final MediaFormat f137 = _format(
  id: '137', protocol: 'https', height: 1080, width: 1920,
  vcodec: 'avc1.640028', tbr: 806.243,
  filesize: 174656427, filesizeApprox: 174656421,
);
final MediaFormat f231 = _format(
  id: '231', protocol: 'm3u8_native', height: 480, width: 854,
  vcodec: 'avc1.4D401E', tbr: 700.633,
);
final MediaFormat f270 = _format(
  id: '270', protocol: 'm3u8_native', height: 1080, width: 1920,
  vcodec: 'avc1.640028', tbr: 2257.982,
);
final MediaFormat f397 = _format(
  id: '397', protocol: 'https', height: 480, width: 854,
  vcodec: 'av01.0.04M.08', tbr: 117.031, filesize: 25352559,
);
final MediaFormat f399 = _format(
  id: '399', protocol: 'https', height: 1080, width: 1920,
  vcodec: 'av01.0.08M.08', tbr: 467.651, filesize: 101307243,
);
final MediaFormat audio140 = MediaFormat(
  formatId: '140', extension: 'm4a', protocol: 'https',
  videoCodec: 'none', audioCodec: 'mp4a.40.2',
  audioBitrate: 129.5, filesize: 28000000,
);

ParsedFormatCollection _parse(List<MediaFormat> formats) =>
    FormatParser.parse(formats);

String? _chosenAt(List<MediaFormat> formats, int height) =>
    FormatSelector.selectAroundHeight(_parse(formats), height)?.primary.formatId;

void main() {
  group('the measured YouTube case', () {
    final List<MediaFormat> real = <MediaFormat>[
      f135, f137, f231, f270, f397, f399, audio140,
    ];

    test('480p picks direct HTTPS 135 over HLS 231', () {
      expect(_chosenAt(real, 480), '135');
    });

    test('1080p picks direct HTTPS 137 over HLS 270', () {
      expect(_chosenAt(real, 1080), '137');
    });

    test('best quality picks 137, not the louder-advertising HLS 270', () {
      final FormatCandidate? best = FormatSelector.selectBest(_parse(real));
      expect(best?.primary.formatId, '137');
      // Still the normal merge path, and the audio half is untouched.
      expect(best?.kind, FormatSourceKind.merge);
      expect(best?.audio?.formatId, '140');
    });

    test('AV1 does not replace its AVC counterpart at either height', () {
      expect(_chosenAt(real, 480), isNot('397'));
      expect(_chosenAt(real, 1080), isNot('399'));
    });

    test('the catalog exposes the same tiers, now backed by direct formats', () {
      final MediaSelectionCatalog catalog =
          MediaSelectionCatalog.from(_parse(real));

      expect(catalog.resolutionForHeight(480)?.candidate.primary.formatId, '135');
      expect(catalog.resolutionForHeight(1080)?.candidate.primary.formatId, '137');
      expect(catalog.best?.height, 1080);

      // Nothing was removed from the advanced browser: every real format is
      // still explicitly choosable.
      final Set<String?> advanced = catalog.advancedVideoEntries
          .map((ResolutionOption o) => o.candidate.primary.formatId)
          .toSet();
      expect(advanced, containsAll(<String>['135', '137', '231', '270', '397', '399']));
    });

    test('the chosen direct formats carry an exact size', () {
      final MediaSelectionCatalog catalog =
          MediaSelectionCatalog.from(_parse(real));
      expect(catalog.resolutionForHeight(480)?.candidate.primary.filesize, 33582862);
      expect(catalog.resolutionForHeight(1080)?.candidate.primary.filesize, 174656427);
    });
  });

  group('when the preference applies', () {
    test('1. equivalent AVC HLS vs HTTPS: HTTPS wins', () {
      expect(_chosenAt(<MediaFormat>[f231, f135, audio140], 480), '135');
    });

    test('2. equivalent AVC HLS vs plain HTTP: the direct one wins', () {
      final MediaFormat http135 = _format(
        id: '135-http', protocol: 'http', height: 480, width: 854,
        tbr: 155.024, filesize: 33582862,
      );
      expect(_chosenAt(<MediaFormat>[f231, http135, audio140], 480), '135-http');
    });

    test('order of the format list does not change the outcome', () {
      expect(_chosenAt(<MediaFormat>[f135, f231, audio140], 480), '135');
      expect(_chosenAt(<MediaFormat>[f231, f135, audio140], 480), '135');
    });
  });

  group('when the preference must NOT apply', () {
    test('3. same protocol: the existing bitrate ranking still decides', () {
      final MediaFormat louder = _format(
        id: '135-hi', protocol: 'https', height: 480, width: 854,
        tbr: 300, filesize: 40000000,
      );
      expect(_chosenAt(<MediaFormat>[f135, louder, audio140], 480), '135-hi');

      // And within HLS only, likewise unchanged.
      final MediaFormat hlsQuiet = _format(
        id: '231-lo', protocol: 'm3u8_native', height: 480, width: 854,
        tbr: 100,
      );
      expect(_chosenAt(<MediaFormat>[f231, hlsQuiet, audio140], 480), '231');
    });

    test('4. different codec family: no preference, bitrate decides', () {
      // AV1 397 (117 kbps) vs AVC HLS 231 (700 kbps advertised).
      expect(_chosenAt(<MediaFormat>[f397, f231, audio140], 480), '231');
    });

    test('5. fps outranks protocol', () {
      final MediaFormat hls60 = _format(
        id: '270-60', protocol: 'm3u8_native', height: 1080, width: 1920,
        fps: 60, vcodec: 'avc1.640028', tbr: 2257.982,
      );
      final MediaFormat https30 = _format(
        id: '137-30', protocol: 'https', height: 1080, width: 1920,
        fps: 30, vcodec: 'avc1.640028', tbr: 806.243, filesize: 174656427,
      );
      expect(_chosenAt(<MediaFormat>[https30, hls60, audio140], 1080), '270-60');
    });

    test('6. HDR must never be traded for SDR', () {
      final MediaFormat hlsHdr = _format(
        id: '337', protocol: 'm3u8_native', height: 1080, width: 1920,
        vcodec: 'vp09.02.51.10.01.09.16.09.00', tbr: 3000, dynamicRange: 'HDR10',
      );
      final MediaFormat httpsSdr = _format(
        id: '248', protocol: 'https', height: 1080, width: 1920,
        vcodec: 'vp09.00.50.08', tbr: 1500, filesize: 90000000,
      );
      // Different range, so the rule stands aside and bitrate decides.
      expect(_chosenAt(<MediaFormat>[httpsSdr, hlsHdr, audio140], 1080), '337');
    });

    test('an unreported dynamic range on one side only also stands aside', () {
      final MediaFormat hlsUnknown = _format(
        id: '231-x', protocol: 'm3u8_native', height: 480, width: 854,
        tbr: 700.633, dynamicRange: null,
      );
      expect(_chosenAt(<MediaFormat>[f135, hlsUnknown, audio140], 480), '231-x');
    });

    test('7. a higher resolution always wins first', () {
      expect(_chosenAt(<MediaFormat>[f135, f270, audio140], 1080), '270');
      final FormatCandidate? best =
          FormatSelector.selectBest(_parse(<MediaFormat>[f135, f270, audio140]));
      expect(best?.primary.formatId, '270');
    });

    test('8. an HLS-only set is unchanged', () {
      final MediaFormat other = _format(
        id: '232', protocol: 'm3u8_native', height: 480, width: 854, tbr: 900,
      );
      expect(_chosenAt(<MediaFormat>[f231, other, audio140], 480), '232');
    });

    test('9. an HTTPS-only set is unchanged', () {
      expect(_chosenAt(<MediaFormat>[f135, f397, audio140], 480), '135');
    });

    test('10. live media: a direct format with no known size is not preferred', () {
      // A live edge advertises no size on either side, which is the signal
      // this uses in the absence of an is_live flag.
      final MediaFormat liveDirect = _format(
        id: 'live-https', protocol: 'https', height: 480, width: 854, tbr: 100,
      );
      final MediaFormat liveHls = _format(
        id: 'live-hls', protocol: 'm3u8_native', height: 480, width: 854, tbr: 700,
      );
      expect(_chosenAt(<MediaFormat>[liveDirect, liveHls, audio140], 480), 'live-hls');
    });

    test('an unknown protocol takes no part', () {
      final MediaFormat weird = _format(
        id: 'rtmp-1', protocol: 'rtmp', height: 480, width: 854,
        tbr: 900, filesize: 1000,
      );
      expect(_chosenAt(<MediaFormat>[f135, weird, audio140], 480), 'rtmp-1');
    });
  });

  group('the rest of the chain is untouched', () {
    test('11. filesize still breaks a bitrate tie within one protocol', () {
      final MediaFormat small = _format(
        id: 'a', protocol: 'https', height: 720, width: 1280,
        tbr: 500, filesize: 10,
      );
      final MediaFormat large = _format(
        id: 'b', protocol: 'https', height: 720, width: 1280,
        tbr: 500, filesize: 20,
      );
      expect(_chosenAt(<MediaFormat>[small, large, audio140], 720), 'b');
    });

    test('12. formatId remains the final deterministic tie-break', () {
      final MediaFormat a = _format(
        id: 'aaa', protocol: 'https', height: 720, width: 1280,
        tbr: 500, filesize: 10,
      );
      final MediaFormat b = _format(
        id: 'bbb', protocol: 'https', height: 720, width: 1280,
        tbr: 500, filesize: 10,
      );
      expect(_chosenAt(<MediaFormat>[a, b, audio140], 720), 'bbb');
    });

    test('audio selection is not affected', () {
      final MediaFormat hlsAudio = MediaFormat(
        formatId: '233', extension: 'mp4', protocol: 'm3u8_native',
        videoCodec: 'none', audioCodec: 'mp4a.40.2', audioBitrate: 200,
      );
      final FormatCandidate? audio = FormatSelector.selectAudioOnly(
        _parse(<MediaFormat>[audio140, hlsAudio]),
      );
      // Still purely by audio bitrate — no protocol preference here.
      expect(audio?.primary.formatId, '233');
    });
  });
}
