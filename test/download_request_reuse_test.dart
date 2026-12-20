import 'dart:io';

import 'package:fetchy/core/engine/downloader_engine.dart';
import 'package:fetchy/core/platform/platform_channels.dart';
import 'package:fetchy/features/downloader/download_job.dart';
import 'package:fetchy/features/downloader/download_job_request.dart';
import 'package:fetchy/features/downloader/download_options.dart';
import 'package:fetchy/features/downloader/downloader_service.dart';
import 'package:fetchy/features/media/format_parser.dart';
import 'package:fetchy/features/media/format_selector.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:fetchy/features/media/media_selection_catalog.dart';
import 'package:fetchy/features/media/presentation/media_preview.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The download request built from a selection must be exactly what it was
/// before extraction reuse existed, plus the extraction token — and building
/// it must never trigger a second extraction.
///
/// Whether native then reuses the extraction or falls back to extracting from
/// the URL is decided (and unit-tested) on the Kotlin side:
/// android/app/src/test/.../ExtractionReuseTest.kt.

/// Records every argument the downloader layer hands to the engine.
class _RecordingEngine implements DownloaderEngine {
  final List<Map<String, Object?>> starts = <Map<String, Object?>>[];
  int extractCalls = 0;

  Map<String, Object?> get last => starts.last;

  @override
  Future<void> cancelExtraction(String url) async {}

  @override
  Future<MediaInfo> extract(String url, {String? timingRunId}) async {
    extractCalls += 1;
    throw UnimplementedError('Starting a download must never extract.');
  }

  @override
  Stream<DownloadEvent> get downloadEvents => const Stream<DownloadEvent>.empty();

  @override
  Future<void> startDownload({
    required String downloadId,
    required String url,
    required String formatId,
    String? audioFormatId,
    Map<String, Object?>? storage,
    Map<String, Object?>? downloadOptions,
    int? playlistIndex,
    String? title,
    bool resume = false,
    String? extractionToken,
    String? selectionKey,
  }) async {
    starts.add(<String, Object?>{
      'downloadId': downloadId,
      'url': url,
      'formatId': formatId,
      'storage': storage,
      'downloadOptions': downloadOptions,
      'playlistIndex': playlistIndex,
      'title': title,
      'resume': resume,
      'extractionToken': extractionToken,
    });
  }

  @override
  Future<bool> cancelDownload(String downloadId) async => true;

  @override
  Future<Set<String>> activeDownloadIds() async => const <String>{};

  @override
  Future<void> discardDownload(String downloadId) async {}

  @override
  Future<void> reportInterrupted({
    required String downloadId,
    String? title,
    required bool resumable,
  }) async {}

  @override
  Future<List<DownloadEvent>> takeDownloadOutcomes(List<String> downloadIds) async =>
      const <DownloadEvent>[];

  @override
  Future<({String? owner, String? displaced})> claimSelection({
    required String selectionKey,
    required String downloadId,
    bool confirmed = false,
  }) async => (owner: null, displaced: null);

  @override
  Future<void> releaseSelection(String downloadId) async {}

  @override
  Future<bool> pauseDownload(String downloadId) async => true;

  @override
  Stream<String> get resumeRequests => const Stream<String>.empty();

  @override
  Future<int> pruneOrphanWorkspaces(List<String> knownJobIds) async => 0;
}

const String _token = 'tok-123';

MediaInfo _info({String? token = _token, int? playlistIndex}) => MediaInfo(
  sourceUrl: 'https://youtu.be/abc',
  webpageUrl: 'https://www.youtube.com/watch?v=abc',
  title: 'Source title',
  thumbnailUrl: 'https://i.ytimg.com/vi/abc/hq.jpg',
  playlistIndex: playlistIndex,
  extractionToken: token,
);

ParsedFormat _video(String id, {int height = 1080, double? fps, String protocol = 'https'}) =>
    ParsedFormat(
      raw: MediaFormat(
        formatId: id,
        extension: 'mp4',
        height: height,
        fps: fps,
        protocol: protocol,
        filesize: 1000,
      ),
      kind: FormatKind.videoOnly,
    );

ParsedFormat _audio(String id, {String ext = 'm4a'}) => ParsedFormat(
  raw: MediaFormat(formatId: id, extension: ext, protocol: 'https', filesize: 500),
  kind: FormatKind.audioOnly,
);

DownloadSelection _mergedVideo({MediaInfo? info, DownloadOptions? options}) =>
    DownloadSelection(
      mediaInfo: info ?? _info(),
      candidate: FormatCandidate.merge(video: _video('137'), audio: _audio('140')),
      downloadOptions: options,
    );

DownloadSelection _audioOnly({MediaInfo? info, DownloadOptions? options, AudioOutputKind kind = AudioOutputKind.nativePassthrough}) {
  final FormatCandidate source = FormatCandidate.audioOnly(_audio('251', ext: 'webm'));
  return DownloadSelection(
    mediaInfo: info ?? _info(),
    candidate: source,
    audioOutput: AudioOutputOption(label: 'OPUS', kind: kind, source: source),
    downloadOptions: options,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _RecordingEngine engine;
  late DownloaderService service;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    engine = _RecordingEngine();
    service = DownloaderService(engine: engine);
  });

  /// Starts [selection] and returns the engine arguments.
  Future<Map<String, Object?>> start(DownloadSelection selection, {String id = 'dl_1'}) async {
    final DownloadStartResult result = await startDownloadForSelection(
      service,
      downloadId: id,
      selection: selection,
    );
    expect(result, isA<DownloadAccepted>());
    return engine.last;
  }

  /// Everything except the token must be byte-for-byte what the same selection
  /// produces without reuse.
  Future<void> expectParityWithoutReuse(DownloadSelection Function(MediaInfo info) build) async {
    final Map<String, Object?> reused = Map<String, Object?>.of(await start(build(_info()), id: 'a'));
    final Map<String, Object?> plain = Map<String, Object?>.of(await start(build(_info(token: null)), id: 'a'));

    expect(reused['extractionToken'], _token);
    expect(plain['extractionToken'], isNull);

    reused.remove('extractionToken');
    plain.remove('extractionToken');
    expect(reused, plain);
  }

  group('the request carries the preview extraction', () {
    test('MediaInfo reads the token native returns with the preview', () {
      final MediaInfo info = MediaInfo.fromMap(<Object?, Object?>{
        'sourceUrl': 'https://youtu.be/abc',
        'title': 'Clip',
        'extractionToken': 'native-token',
      });
      expect(info.extractionToken, 'native-token');
    });

    test('an older payload without a token still parses, and downloads from the URL', () async {
      final MediaInfo info = MediaInfo.fromMap(<Object?, Object?>{
        'sourceUrl': 'https://youtu.be/abc',
        'title': 'Clip',
      });
      expect(info.extractionToken, isNull);

      final Map<String, Object?> args = await start(_mergedVideo(info: info));
      expect(args['extractionToken'], isNull);
    });

    test('starting a download never performs a second extraction', () async {
      await start(_mergedVideo());
      await start(_audioOnly(), id: 'dl_2');

      expect(engine.extractCalls, 0);
      expect(engine.starts, hasLength(2));
      expect(engine.starts.every((Map<String, Object?> s) => s['extractionToken'] == _token), isTrue);
    });
  });

  group('every selection and option survives unchanged', () {
    test('1. video: quality and URL', () async {
      final Map<String, Object?> args = await start(_mergedVideo());
      expect(args['url'], 'https://www.youtube.com/watch?v=abc');
      expect(args['formatId'], startsWith('137'));
      await expectParityWithoutReuse((MediaInfo i) => _mergedVideo(info: i));
    });

    test('2. audio selection', () async {
      final Map<String, Object?> args = await start(_audioOnly());
      expect(args['formatId'], '251');
      await expectParityWithoutReuse((MediaInfo i) => _audioOnly(info: i));
    });

    test('3. merged video + audio stays a merge', () async {
      final Map<String, Object?> args = await start(_mergedVideo());
      // The audio of the kind it was paired with (M4A for an MP4 video), with
      // any audio as the fallback.
      expect(args['formatId'], '137+bestaudio[ext=m4a]/137+bestaudio/best');
      // And written as the MP4 the app showed.
      final Map<Object?, Object?> video =
          (args['downloadOptions']! as Map<Object?, Object?>)['video']! as Map<Object?, Object?>;
      expect(video['mergeFormat'], 'mp4');
    });

    test('4. no-audio stays video-only', () async {
      DownloadSelection noAudio(MediaInfo info) => DownloadSelection(
        mediaInfo: info,
        candidate: FormatCandidate.videoOnly(_video('137')),
        downloadOptions: const DownloadOptions(
          video: VideoDownloadOptions(includeAudio: false),
        ),
      );

      final Map<String, Object?> args = await start(noAudio(_info()));
      expect(args['formatId'], '137');
      expect(args['formatId'], isNot(contains('+')));
      await expectParityWithoutReuse(noAudio);
    });

    test('5. subtitles', () async {
      DownloadSelection withSubs(MediaInfo info) => _mergedVideo(
        info: info,
        options: const DownloadOptions(
          video: VideoDownloadOptions(
            subtitle: SubtitleSelection(language: 'ar', kind: SubtitleTrackKind.automatic),
          ),
        ),
      );

      final Map<String, Object?> args = await start(withSubs(_info()));
      final Map<Object?, Object?> video =
          (args['downloadOptions']! as Map<Object?, Object?>)['video']! as Map<Object?, Object?>;
      expect(video['subtitleLanguage'], 'ar');
      expect(video['subtitleIsAutomatic'], isTrue);
      await expectParityWithoutReuse(withSubs);
    });

    test('6. FPS — carried by the chosen format itself', () async {
      DownloadSelection sixty(MediaInfo info) => DownloadSelection(
        mediaInfo: info,
        candidate: FormatCandidate.merge(video: _video('299', fps: 60), audio: _audio('140')),
      );

      final Map<String, Object?> args = await start(sixty(_info()));
      expect(args['formatId'], '299+bestaudio[ext=m4a]/299+bestaudio/best');
      await expectParityWithoutReuse(sixty);
    });

    test('7. audio output choice (conversion kind) produces the same request', () async {
      await expectParityWithoutReuse(
        (MediaInfo i) => _audioOnly(info: i, kind: AudioOutputKind.conversion),
      );
    });

    test('8. audio metadata: title, artist, album', () async {
      DownloadSelection tagged(MediaInfo info) => _audioOnly(
        info: info,
        options: const DownloadOptions(
          audio: AudioDownloadOptions(title: 'Song', artist: 'Artist', album: 'Album'),
        ),
      );

      final Map<String, Object?> args = await start(tagged(_info()));
      final Map<Object?, Object?> audio =
          (args['downloadOptions']! as Map<Object?, Object?>)['audio']! as Map<Object?, Object?>;
      expect(audio, <String, Object?>{'title': 'Song', 'artist': 'Artist', 'album': 'Album'});
      expect(args['title'], 'Song');
      await expectParityWithoutReuse(tagged);
    });

    test('9. artwork', () async {
      DownloadSelection withArt(MediaInfo info) => _audioOnly(
        info: info,
        options: const DownloadOptions(
          artwork: ArtworkSelection(kind: ArtworkKind.custom, localPath: '/data/art.jpg'),
        ),
      );

      final Map<String, Object?> args = await start(withArt(_info()));
      final Map<Object?, Object?> artwork =
          (args['downloadOptions']! as Map<Object?, Object?>)['artwork']! as Map<Object?, Object?>;
      expect(artwork['path'], '/data/art.jpg');
      await expectParityWithoutReuse(withArt);
    });

    test('10. download location', () async {
      final Map<String, Object?> args = await start(_mergedVideo());
      expect(args['storage'], isA<Map<String, Object?>>());
      expect((args['storage']! as Map<String, Object?>).containsKey('base'), isTrue);
      await expectParityWithoutReuse((MediaInfo i) => _mergedVideo(info: i));
    });

    test('custom filename and the previewed playlist entry', () async {
      DownloadSelection named(MediaInfo info) => _mergedVideo(
        info: MediaInfo(
          sourceUrl: info.sourceUrl,
          webpageUrl: info.webpageUrl,
          title: info.title,
          playlistIndex: 4,
          extractionToken: info.extractionToken,
        ),
        options: const DownloadOptions(video: VideoDownloadOptions(filename: 'My clip')),
      );

      final Map<String, Object?> args = await start(named(_info()));
      expect(args['playlistIndex'], 4);
      expect(args['title'], 'My clip');
      await expectParityWithoutReuse(named);
    });
  });

  group('11–12. share and clipboard use the same path', () {
    // Share renders MediaPreviewPage inside the share panel; a clipboard link
    // is fetched from Home. Both screens must start downloads through
    // startDownloadForSelection, and nothing else may build a request itself.

    String read(String path) => File(path).readAsStringSync();

    test('MediaPreviewPage (Share, and Fetch from the preview page) uses the shared path', () {
      final String source = read('lib/features/media/presentation/pages/media_preview_page.dart');
      expect(source, contains('startDownloadForSelection('));
      expect(source, isNot(contains('.startDownload(')));
    });

    test('Home (normal Fetch and clipboard) uses the shared path', () {
      final String source = read('lib/features/home/presentation/pages/home_page.dart');
      expect(source, contains('startDownloadForSelection('));
      expect(source, isNot(contains('.startDownload(')));
    });

    test('the share panel hosts MediaPreviewPage rather than its own downloader', () {
      final String source = read('lib/features/share/presentation/share_panel_page.dart');
      expect(source, contains('MediaPreviewPage('));
      expect(source, isNot(contains('startDownload')));
    });

    test('no other code in lib/ starts a download from a selection by hand', () {
      final List<String> offenders = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.endsWith('.dart'))
          .where((File f) {
            final String path = f.path.replaceAll(r'\', '/');
            if (path.endsWith('features/downloader/downloader_service.dart')) return false;
            if (path.endsWith('features/downloader/download_job_request.dart')) return false;
            return f.readAsStringSync().contains('.startDownload(');
          })
          .map((File f) => f.path)
          .toList();
      expect(offenders, isEmpty);
    });
  });

  group('13–14. fallback stays possible and bounded', () {
    test('13. a resume never claims a reusable extraction, so native extracts from the URL', () async {
      await service.resumeDownload(
        downloadId: 'dl_r',
        request: const DownloadResumeRequest(
          url: 'https://www.youtube.com/watch?v=abc',
          formatId: '137+bestaudio/best',
        ),
      );
      expect(engine.last['resume'], isTrue);
      expect(engine.last['extractionToken'], isNull);
    });

    test('14. the channel sends the token once, as data — never a retry instruction', () async {
      final List<MethodCall> calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(PlatformChannels.engineChannel, (MethodCall call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(PlatformChannels.engineChannel, null);
      });

      await PlatformDownloaderEngine.instance.startDownload(
        downloadId: 'dl_c',
        url: 'https://www.youtube.com/watch?v=abc',
        formatId: '137+bestaudio/best',
        extractionToken: _token,
      );

      final Iterable<MethodCall> starts =
          calls.where((MethodCall c) => c.method == PlatformChannels.startDownload);
      expect(starts, hasLength(1));
      final Map<Object?, Object?> arguments = starts.single.arguments as Map<Object?, Object?>;
      expect(arguments['extractionToken'], _token);
      // The retry decision and its one-attempt bound live natively; Dart sends
      // no flag that could ask for, or repeat, a fallback.
      expect(arguments.keys, isNot(contains('fallback')));
    });
  });

  group('15. job identity', () {
    test('reuse does not change job identity or what is persisted', () {
      final DownloadJob reused = jobFromSelection(id: 'dl_1', selection: _mergedVideo());
      final DownloadJob plain = jobFromSelection(id: 'dl_1', selection: _mergedVideo(info: _info(token: null)));

      expect(reused.sourceUrl, plain.sourceUrl);
      expect(reused.mediaType, plain.mediaType);
      expect(reused.qualityLabel, plain.qualityLabel);
      Map<String, Object?> comparable(DownloadJob job) => job.toJson()
        ..remove('startedAt')
        ..remove('updatedAt');
      expect(comparable(reused), comparable(plain));
      // The token is process-scoped and must never reach persistent storage.
      expect(reused.toJson().toString(), isNot(contains(_token)));
    });
  });

  group('16. continuing a paused download', () {
    test('a Continue in the same process is offered the same extraction, '
        'without the token ever being persisted', () async {
      final _RecordingEngine engine = _RecordingEngine();
      final DownloaderService service = DownloaderService(engine: engine);
      final DownloadSelection selection = _mergedVideo();

      await startDownloadForSelection(
        service,
        downloadId: 'dl_1',
        selection: selection,
      );
      expect(engine.last['extractionToken'], _token);

      final DownloadJob job = jobFromSelection(id: 'dl_1', selection: selection);
      // The persisted record is still free of it, which is the invariant
      // group 15 guards.
      expect(job.toJson().toString(), isNot(contains(_token)));

      await service.resumeDownload(
        downloadId: 'dl_1',
        request: job.request!,
        title: job.title,
      );

      // Same extraction, from the process-scoped side table — so Continue
      // does not pay for a second extraction of the same URL.
      expect(engine.last['extractionToken'], _token);
      expect(engine.last['resume'], isTrue);
    });

    test('a Continue of a job this process did not start has no token',
        () async {
      final _RecordingEngine engine = _RecordingEngine();
      final DownloaderService service = DownloaderService(engine: engine);

      await service.resumeDownload(
        downloadId: 'dl_unknown',
        request: const DownloadResumeRequest(
          url: 'https://www.youtube.com/watch?v=abc',
          formatId: '137+bestaudio/best',
        ),
        title: 'Clip',
      );

      // Nothing invented: it extracts from the URL as it always has.
      expect(engine.last['extractionToken'], isNull);
    });
  });

  group('17. selection identity', () {
    /// The fingerprint keys the process-wide claim, and the store compares the
    /// same four parts. They have to agree exactly: a looser key would let two
    /// isolates start the same download, a stricter one would refuse a
    /// download the store considers different.
    String fp({
      String sourceUrl = 'https://youtu.be/abc',
      String mediaType = 'video',
      String? qualityLabel = '1080p',
      String? formatId = '137+bestaudio/best',
    }) => selectionFingerprint(
      sourceUrl: sourceUrl,
      mediaType: mediaType,
      qualityLabel: qualityLabel,
      formatId: formatId,
    );

    test('the same selection always gives the same key', () {
      expect(fp(), fp());
      // Determinism is the whole point: both engines must agree without
      // sharing anything.
      expect(fp().length, 16);
    });

    test('each part changes the key', () {
      expect(fp(sourceUrl: 'https://youtu.be/xyz'), isNot(fp()));
      expect(fp(mediaType: 'audio'), isNot(fp()));
      expect(fp(qualityLabel: '1440p'), isNot(fp()));
      expect(fp(formatId: '271+bestaudio/best'), isNot(fp()));
    });

    test('a codec or dynamic-range difference is a different selection', () {
      // Same height, same label: only the resolved format tells them apart,
      // which is exactly why it is part of the key.
      expect(fp(formatId: '399+bestaudio/best'), isNot(fp()));
      expect(fp(formatId: '337+bestaudio/best'), isNot(fp()));
    });

    test('audio-only selections key on their own output', () {
      expect(
        fp(mediaType: 'audio', qualityLabel: '128 kbps', formatId: '140'),
        isNot(fp(mediaType: 'audio', qualityLabel: '256 kbps', formatId: '141')),
      );
    });

    test('a missing format or quality is its own value, not a wildcard', () {
      expect(fp(formatId: null), isNot(fp()));
      expect(fp(qualityLabel: null), isNot(fp()));
      // And null and empty agree, so a job that stored one or the other keys
      // the same way.
      expect(fp(formatId: null), fp(formatId: ''));
      expect(fp(qualityLabel: null), fp(qualityLabel: ''));
    });

    test('the parts cannot run into each other', () {
      // Without a separator these two would be one string.
      expect(
        fp(mediaType: 'video', qualityLabel: '1080p'),
        isNot(fp(mediaType: 'video1080p', qualityLabel: '')),
      );
    });

    test('the key never contains the URL', () {
      final String key = fp(sourceUrl: 'https://youtu.be/SECRET_ID');
      expect(key, isNot(contains('SECRET')));
      expect(key, isNot(contains('youtu')));
      expect(RegExp(r'^[0-9a-f]{16}$').hasMatch(key), isTrue);
    });
  });
}
