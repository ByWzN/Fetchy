import 'dart:async';
import 'dart:convert';

import 'package:fetchy/core/engine/downloader_engine.dart';
import 'package:fetchy/features/downloader/download_job.dart';
import 'package:fetchy/features/downloader/download_job_store.dart';
import 'package:fetchy/features/downloader/downloader_service.dart';
import 'package:fetchy/features/history/history_entry.dart';
import 'package:fetchy/features/history/history_service.dart';
import 'package:fetchy/features/media/media_info.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stands in for the native download engine.
///
/// Only the lifecycle surface matters here: which downloads it claims to be
/// running, whether it accepts a resume, and what it was asked to clean up.
/// Nothing about extraction, format selection or publishing is simulated,
/// because none of that is what this store decides.
/// The process-wide selection claims, as `SelectionClaims` keeps them.
///
/// Deliberately static: the two Flutter engines share one native object, so a
/// fake that gave each store its own map would not be modelling the thing
/// under test at all. The two-phase lifecycle is mirrored here — pending until
/// confirmed, and a pending claim takeable once its grace has passed — so the
/// abandoned-claim handoff can be driven from a test without a device.
class FakeSelectionClaims {
  FakeSelectionClaims._();

  /// Mirrors SelectionClaims.PENDING_GRACE_MS.
  static const Duration pendingGrace = Duration(seconds: 30);

  static final Map<String, FakeClaim> owners = <String, FakeClaim>{};

  /// Stands in for the clock, so a test can age a claim instead of waiting.
  static DateTime now = DateTime(2026, 1, 1);

  static void reset() {
    owners.clear();
    now = DateTime(2026, 1, 1);
  }

  /// Moves the clock on, which is how a test abandons a pending claim.
  static void elapse(Duration d) => now = now.add(d);

  /// Mirrors SelectionClaims.claim, including the displacement report: a
  /// grant that took over a lapsed claim says what it displaced, so the store
  /// knows to check the record before acting on it.
  static ({String? owner, String? displaced}) claim(
    String key,
    String downloadId, {
    bool confirmed = false,
  }) {
    final FakeClaim? held = owners[key];
    String? displaced;

    // A confirmed claim asserts rather than asks — see SelectionClaims.
    if (confirmed && held != null && held.downloadId != downloadId) {
      displaced = held.downloadId;
    } else if (held != null && held.downloadId != downloadId) {
      final bool abandoned =
          !held.confirmed && now.difference(held.claimedAt) >= pendingGrace;
      if (!abandoned) return (owner: held.downloadId, displaced: null);
      displaced = held.downloadId;
    }

    owners[key] = FakeClaim(
      downloadId: downloadId,
      claimedAt: held?.downloadId == downloadId ? held!.claimedAt : now,
      confirmed:
          confirmed || (held?.downloadId == downloadId && held!.confirmed),
    );
    return (owner: null, displaced: displaced);
  }

  static void confirm(String downloadId) {
    for (final MapEntry<String, FakeClaim> entry in owners.entries.toList()) {
      if (entry.value.downloadId != downloadId) continue;
      owners[entry.key] = FakeClaim(
        downloadId: downloadId,
        claimedAt: entry.value.claimedAt,
        confirmed: true,
      );
    }
  }

  static void release(String downloadId) =>
      owners.removeWhere((_, FakeClaim c) => c.downloadId == downloadId);

  static bool isConfirmed(String downloadId) =>
      owners.values.any((FakeClaim c) => c.downloadId == downloadId && c.confirmed);
}

class FakeClaim {
  FakeClaim({
    required this.downloadId,
    required this.claimedAt,
    required this.confirmed,
  });

  final String downloadId;
  final DateTime claimedAt;
  final bool confirmed;
}

class FakeEngine implements DownloaderEngine {
  FakeEngine(this.events);

  final Stream<DownloadEvent> events;

  /// What the engine reports as genuinely in flight — the live truth the
  /// store must consult instead of trusting its own persisted state.
  Set<String> live = <String>{};

  bool rejectResume = false;

  final List<String> started = <String>[];
  final List<String> resumed = <String>[];

  /// The extraction token each resume was offered, in call order. Null means
  /// the resume had none and will extract from the URL.
  final List<String?> resumeTokens = <String?>[];

  /// The selection key each resume named, in call order.
  final List<String> resumeKeys = <String>[];
  final List<String> discarded = <String>[];
  final List<String> reportedInterrupted = <String>[];

  /// Terminal events recorded natively while nothing was listening.
  final Map<String, DownloadEvent> outcomes = <String, DownloadEvent>{};

  @override
  Stream<DownloadEvent> get downloadEvents => events;

  @override
  Future<Set<String>> activeDownloadIds() async => live;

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
    // Mirrors EngineChannelHandler's start: a resume restores this download's
    // claim on its selection first — the step every Continue goes through —
    // and is refused rather than duplicate a selection another download
    // legitimately owns.
    if (resume && selectionKey != null) {
      resumeKeys.add(selectionKey);
      if (FakeSelectionClaims.claim(selectionKey, downloadId).owner != null) {
        throw const EngineException(
          EngineErrorCode.downloadFailed,
          'This selection is already being downloaded.',
        );
      }
    }

    // And, as there, the call that actually starts a download is what makes
    // its claim on the selection final.
    FakeSelectionClaims.confirm(downloadId);

    if (resume) {
      if (rejectResume) {
        throw const EngineException(
          EngineErrorCode.downloadFailed,
          'Nothing to continue.',
        );
      }
      resumed.add(downloadId);
      resumeTokens.add(extractionToken);
    } else {
      started.add(downloadId);
    }
    live = <String>{...live, downloadId};
  }

  /// Ids Cancel was routed to the engine for. A cancel the store handles
  /// itself, because nothing is running, must not appear here.
  final List<String> canceled = <String>[];

  /// Whether the native cancel recognises a download that is not running —
  /// true for a paused one it has a partial or saved request for, false for
  /// an id it has no trace of.
  bool cancelsStopped = true;

  @override
  Future<bool> cancelDownload(String downloadId) async {
    canceled.add(downloadId);
    final bool wasLive = live.contains(downloadId);
    live = live.where((String id) => id != downloadId).toSet();
    return wasLive || cancelsStopped;
  }

  @override
  Future<void> discardDownload(String downloadId) async =>
      discarded.add(downloadId);

  @override
  Future<void> reportInterrupted({
    required String downloadId,
    String? title,
    required bool resumable,
  }) async => reportedInterrupted.add(downloadId);

  @override
  Future<List<DownloadEvent>> takeDownloadOutcomes(
    List<String> downloadIds,
  ) async => <DownloadEvent>[
    for (final String id in downloadIds)
      if (outcomes.remove(id) case final DownloadEvent event) event,
  ];

  /// The ids the store offered for the orphan sweep, in call order.
  final List<List<String>> pruneCalls = <List<String>>[];

  /// Ids Pause was asked about, in call order.
  final List<String> paused = <String>[];

  /// Lets a test deliver a Continue tapped on a notification.
  final StreamController<String> resumeRequestController =
      StreamController<String>.broadcast();

  /// Makes the claim gate unreachable, as a platform channel that is not up
  /// yet would be. The real engine retries and then throws; this throws
  /// straight away, which is the same thing from the store's side.
  bool claimGateDown = false;

  @override
  Future<({String? owner, String? displaced})> claimSelection({
    required String selectionKey,
    required String downloadId,
    bool confirmed = false,
  }) async {
    if (claimGateDown) throw const ClaimUnavailable();
    return FakeSelectionClaims.claim(
      selectionKey,
      downloadId,
      confirmed: confirmed,
    );
  }

  @override
  Future<void> releaseSelection(String downloadId) async =>
      FakeSelectionClaims.release(downloadId);

  @override
  Future<bool> pauseDownload(String downloadId) async {
    paused.add(downloadId);
    return true;
  }

  @override
  Stream<String> get resumeRequests => resumeRequestController.stream;

  @override
  Future<int> pruneOrphanWorkspaces(List<String> knownJobIds) async {
    pruneCalls.add(List<String>.unmodifiable(knownJobIds));
    return 0;
  }

  @override
  Future<void> cancelExtraction(String url) async {}

  @override
  Future<MediaInfo> extract(String url, {String? timingRunId}) =>
      throw UnimplementedError('The store never extracts.');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late StreamController<DownloadEvent> events;
  late FakeEngine engine;
  late DownloadJobStore store;

  DownloadJob job(
    String id, {
    String url = 'https://example.com/watch?v=abc',
    String mediaType = 'video',
    String? quality = '1080p',
    String? protocol = 'https',
    bool withRequest = true,
  }) => DownloadJob(
    id: id,
    sourceUrl: url,
    title: 'Clip $id',
    mediaType: mediaType,
    thumbnailUrl: 'https://example.com/$id.jpg',
    qualityLabel: quality,
    protocol: protocol,
    request: withRequest
        ? const DownloadResumeRequest(
            url: 'https://example.com/watch?v=abc',
            formatId: '137+bestaudio/best',
          )
        : null,
  );

  /// Re-creates the store the way a second Flutter engine would see it: same
  /// storage, same native engine, empty memory.
  Future<void> restartStore({Stream<DownloadEvent>? feed}) async {
    await store.resetForTesting();
    store.downloaderForTesting = DownloaderService(engine: engine);
    await store.start(events: feed ?? events.stream);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    FakeSelectionClaims.reset();
    events = StreamController<DownloadEvent>.broadcast();
    engine = FakeEngine(events.stream);
    store = DownloadJobStore.instance;
    await store.resetForTesting();
    await HistoryService.instance.resetForTesting();
    store.downloaderForTesting = DownloaderService(engine: engine);
    await store.start(events: events.stream);
  });

  tearDown(() async {
    await events.close();
    await store.resetForTesting();
  });

  /// Lets the store listener and its unawaited persistence run.
  Future<void> settle() async {
    for (int i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  group('lifecycle', () {
    test('a registered job is visible before the engine says anything', () async {
      await store.register(job('a'));

      expect(store.jobs.value.single.id, 'a');
      expect(store.activeJobs, hasLength(1));
      expect(store.byId('a')!.state, DownloadJobState.queued);
    });

    test('progress events move the job to downloading', () async {
      await store.register(job('a'));

      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.25,
          totalBytes: 1000,
          speedBytesPerSecond: 50,
        ),
      );
      await settle();

      final DownloadJob updated = store.byId('a')!;
      expect(updated.state, DownloadJobState.downloading);
      expect(updated.progress, 0.25);
      expect(updated.downloadedBytes, 250);
    });

    test('an MP3 conversion has its own progress, and leaves the download\'s alone', () async {
      await store.register(job('mp3', mediaType: 'audio', quality: 'MP3'));

      events.add(
        const DownloadEvent(
          downloadId: 'mp3',
          status: DownloadStatus.running,
          progress: 1,
          totalBytes: 3000,
          speedBytesPerSecond: 50,
        ),
      );
      events.add(
        const DownloadEvent(downloadId: 'mp3', status: DownloadStatus.converting, progress: 0.4),
      );
      await settle();

      DownloadJob updated = store.byId('mp3')!;
      expect(updated.state, DownloadJobState.downloading);
      expect(updated.converting, isTrue);
      expect(updated.conversionProgress, 0.4);
      expect(updated.progress, 1, reason: 'the download itself is complete');
      expect(updated.speedBytesPerSecond, isNull, reason: 'no transfer is happening');

      // Done converting: the size becomes the MP3's.
      events.add(
        const DownloadEvent(
          downloadId: 'mp3',
          status: DownloadStatus.converting,
          progress: 1,
          totalBytes: 5760000,
        ),
      );
      await settle();
      expect(store.byId('mp3')!.totalBytes, 5760000);

      events.add(
        const DownloadEvent(
          downloadId: 'mp3',
          status: DownloadStatus.completed,
          outputPath: 'Music/Fetchy/clip.mp3',
        ),
      );
      await settle();
      updated = store.byId('mp3')!;
      expect(updated.state, DownloadJobState.completed);
      expect(updated.converting, isFalse);
      expect(updated.conversionProgress, isNull);
    });

    test('failure and cancellation are distinct terminal states', () async {
      await store.register(job('f'));
      await store.register(job('c', quality: '720p'));

      events.add(
        const DownloadEvent(
          downloadId: 'f',
          status: DownloadStatus.failed,
          errorMessage: 'Network unreachable',
        ),
      );
      events.add(
        const DownloadEvent(downloadId: 'c', status: DownloadStatus.canceled),
      );
      await settle();

      expect(store.byId('f')!.state, DownloadJobState.failed);
      expect(store.byId('c')!.state, DownloadJobState.cancelled);
      expect(HistoryService.instance.entries.value, isEmpty);
    });

    test('finished jobs never linger in the active section', () async {
      await store.register(job('done'));
      events.add(
        const DownloadEvent(
          downloadId: 'done',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      expect(store.visibleJobs, isEmpty);
    });

    test('dismiss drops a finished job, throws away its partial, and leaves a '
        'running one alone', () async {
      await store.register(job('running'));
      await store.register(job('done', quality: '480p'));
      events.add(
        const DownloadEvent(
          downloadId: 'running',
          status: DownloadStatus.running,
        ),
      );
      events.add(
        const DownloadEvent(
          downloadId: 'done',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      await store.dismiss('done');
      await store.dismiss('running');
      await settle();

      expect(store.byId('done'), isNull);
      expect(store.byId('running'), isNotNull);
      expect(engine.discarded, <String>['done']);
    });
  });

  group('History is written centrally, exactly once', () {
    test('a job started elsewhere reaches History with nothing on screen',
        () async {
      // The share-panel case: the widget that started it is already gone.
      await store.register(job('share-1'));

      events.add(
        const DownloadEvent(
          downloadId: 'share-1',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      expect(store.byId('share-1')!.state, DownloadJobState.completed);
      final List<HistoryEntry> entries = HistoryService.instance.entries.value;
      expect(entries, hasLength(1));
      expect(entries.single.id, 'share-1');
      expect(entries.single.fileName, 'clip.mp4');
    });

    test('audio is recorded the same way video is', () async {
      await store.register(
        job('audio-1', mediaType: 'audio', quality: '128 kbps • MP3'),
      );

      events.add(
        const DownloadEvent(
          downloadId: 'audio-1',
          status: DownloadStatus.completed,
          outputPath: 'Music/Fetchy/song.mp3',
        ),
      );
      await settle();

      final List<HistoryEntry> entries = HistoryService.instance.entries.value;
      expect(entries, hasLength(1));
      expect(entries.single.mediaType, 'audio');
      expect(entries.single.qualityLabel, '128 kbps • MP3');
      expect(entries.single.fileName, 'song.mp3');
    });

    test('the same completion observed twice still yields one record', () async {
      // Both Flutter engines subscribe to the same native fan-out, so the
      // same terminal event genuinely can be handled twice.
      await store.register(job('a'));

      const DownloadEvent done = DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.completed,
        outputPath: 'Download/Fetchy/clip.mp4',
      );
      events.add(done);
      await settle();
      events.add(done);
      await settle();

      expect(HistoryService.instance.entries.value, hasLength(1));
    });

    test('a completion with no published file is a failure, not History',
        () async {
      await store.register(job('a'));

      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.completed),
      );
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.failed);
      expect(store.byId('a')!.errorCode, 'storage_publish_failed');
      expect(HistoryService.instance.entries.value, isEmpty);
    });
  });

  group('one job across two Flutter engines', () {
    test('an event for a job this isolate never registered is adopted, not '
        'dropped', () async {
      // What the share panel's isolate does: register and persist.
      await store.register(job('shared'));
      await settle();

      // What the main app's isolate looks like — same storage, empty memory.
      await restartStore();
      expect(store.byId('shared')!.state, DownloadJobState.interrupted);

      // The native registry fans this out to every attached engine.
      events.add(
        const DownloadEvent(
          downloadId: 'shared',
          status: DownloadStatus.running,
          progress: 0.5,
          totalBytes: 2000,
        ),
      );
      await settle();

      final DownloadJob adopted = store.byId('shared')!;
      expect(adopted.state, DownloadJobState.downloading);
      expect(adopted.title, 'Clip shared');
      expect(adopted.thumbnailUrl, 'https://example.com/shared.jpg');
      expect(adopted.downloadedBytes, 1000);
    });

    test('a live job is not falsely reported as interrupted on launch',
        () async {
      await store.register(job('running'));
      events.add(
        const DownloadEvent(
          downloadId: 'running',
          status: DownloadStatus.running,
          progress: 0.2,
          totalBytes: 1000,
        ),
      );
      await settle();

      // The engine is still working on it — started by the other isolate.
      engine.live = <String>{'running'};
      await restartStore();

      // Storage says "downloading" and so does the engine, so it stays that
      // way. Assuming a process death here is what made a live share-started
      // download flip to interrupted the moment Home opened.
      expect(store.byId('running')!.state, DownloadJobState.downloading);
      expect(store.byId('running')!.progress, 0.2);
      expect(store.interruptedJobs, isEmpty);
      expect(engine.reportedInterrupted, isEmpty);
    });

    test('persisting does not erase a job the other isolate registered',
        () async {
      await store.register(job('mine'));
      await settle();

      // The other isolate writes its own job straight into shared storage.
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<Object?> stored =
          jsonDecode(prefs.getString('fetchy.downloads.jobs.v1')!) as List<Object?>;
      stored.add(job('theirs').toJson());
      await prefs.setString('fetchy.downloads.jobs.v1', jsonEncode(stored));

      // Anything that makes this isolate write again.
      await store.register(job('mine2', quality: '720p'));
      await settle();

      final List<Object?> merged =
          jsonDecode(prefs.getString('fetchy.downloads.jobs.v1')!) as List<Object?>;
      final Set<String> ids = merged
          .map((Object? e) => (e! as Map<String, Object?>)['id'] as String)
          .toSet();
      expect(ids, containsAll(<String>['mine', 'mine2', 'theirs']));
    });

    test('a dismissed job is not resurrected by the other isolate\'s copy',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.canceled),
      );
      await settle();

      await store.dismiss('a');
      await store.refresh();
      await settle();

      expect(store.byId('a'), isNull);
    });
  });

  group('orphan workspace sweep', () {
    test('every persisted job is offered to the sweep, so none is reclaimed',
        () async {
      await store.register(job('a'));
      await settle();

      // A second process: the job comes back from storage as interrupted,
      // which is exactly the state whose partial must be kept.
      await restartStore();
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.interrupted);
      expect(
        engine.pruneCalls.last,
        contains('a'),
        reason: 'an interrupted job must be named, or its partial is at risk',
      );
    });

    test('the sweep is offered the ids of jobs in every state', () async {
      await store.register(job('a'));
      await store.register(job('b'));
      events.add(
        const DownloadEvent(downloadId: 'b', status: DownloadStatus.failed),
      );
      await settle();

      await restartStore();
      await settle();

      expect(engine.pruneCalls.last, containsAll(<String>['a', 'b']));
    });

    test('it runs once per isolate, not on every refresh', () async {
      final int afterStart = engine.pruneCalls.length;
      expect(afterStart, 1);

      await store.refresh();
      await store.refresh();
      await settle();

      expect(
        engine.pruneCalls.length,
        afterStart,
        reason: 'refresh is an edge, not an invitation to delete anything',
      );
    });
  });

  group('pause and continue', () {
    test('pause stops the process and the engine event is what pauses the job',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 40,
        ),
      );
      await settle();
      expect(store.byId('a')?.state, DownloadJobState.downloading);

      await store.pause('a');
      await settle();

      // The request reached the engine...
      expect(engine.paused, <String>['a']);
      // ...and the state is NOT claimed until the process is really gone.
      expect(store.byId('a')?.state, DownloadJobState.downloading);

      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      final DownloadJob paused = store.byId('a')!;
      expect(paused.state, DownloadJobState.paused);
      expect(paused.canResume, isTrue);
      expect(paused.speedBytesPerSecond, isNull);
      // Still on screen, waiting for the user.
      expect(store.visibleJobs.map((DownloadJob j) => j.id), contains('a'));
    });

    test('a paused job survives a restart and is still resumable', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      // A new process: nothing in memory, everything from storage.
      await restartStore();
      await settle();

      final DownloadJob restored = store.byId('a')!;
      expect(restored.state, DownloadJobState.paused);
      expect(restored.canResume, isTrue);
      expect(restored.request, isNotNull);
      // Reconciliation must not mistake a deliberate pause for a process death.
      expect(engine.reportedInterrupted, isNot(contains('a')));
    });

    test('pause is ignored for a job that is not running', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      // Second pause, on an already paused job.
      expect(await store.pause('a'), isFalse);
      expect(engine.paused, isEmpty);
      expect(store.byId('a')?.state, DownloadJobState.paused);

      // And for a job that does not exist at all.
      expect(await store.pause('nope'), isFalse);
    });

    test('continue reuses the same job and starts no second download',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      expect(await store.resume('a'), isTrue);
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.resuming);
      expect(engine.resumed, <String>['a']);

      // Continue again while it is already going: no second yt-dlp process.
      expect(await store.resume('a'), isFalse);
      expect(engine.resumed, <String>['a']);
    });

    test('continue from a notification goes through the same resume path',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      engine.resumeRequestController.add('a');
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.resuming);
      expect(engine.resumed, <String>['a']);
    });

    test('cancel while paused goes through the engine cancel, not discard',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      expect(await store.cancel('a'), isTrue);
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.cancelled);
      // The engine's cancel discards the partial *and* reports the
      // cancellation, which is what turns the notification into "Download
      // cancelled". discardDownload takes the notification away instead —
      // which is how a paused download cancelled in the app used to vanish.
      expect(engine.canceled, <String>['a']);
      expect(engine.discarded, isEmpty);
    });

    test('a stopped job the engine has no trace of is discarded instead',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();
      engine.cancelsStopped = false;

      expect(await store.cancel('a'), isTrue);
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.cancelled);
      expect(engine.discarded, <String>['a']);
    });

    test('cancel while downloading still goes to the engine', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 10,
        ),
      );
      await settle();

      await store.cancel('a');
      await settle();

      expect(engine.canceled, <String>['a']);
      expect(engine.discarded, isEmpty);
    });

    test('a completion after a pause request is still a completion', () async {
      await store.register(job('a'));
      await settle();

      // The race: Pause was pressed, but the download had already finished.
      await store.pause('a');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.completed);
    });

    test('a resume of a job this process never started extracts from the URL',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      await store.resume('a');
      await settle();

      // No extraction handle: this job was never started through the service
      // in this process, which is also the shape of a resume after a restart.
      // It extracts from the URL, exactly as it did before any of this.
      expect(engine.resumeTokens, <String?>[null]);
    });

    test('a paused job keeps the progress it had, for the UI to show',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          // A 0–1 fraction, as DownloadEvent.fromMap produces in production.
          progress: 0.47,
          totalBytes: 1000,
          speedBytesPerSecond: 500,
        ),
      );
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      final DownloadJob paused = store.byId('a')!;
      expect(paused.state, DownloadJobState.paused);
      // The percentage survives, so the card can show "Paused • 47%" instead
      // of an indeterminate "starting" state.
      expect(paused.progress, closeTo(0.47, 0.001));
      expect(paused.totalBytes, 1000);
      // Speed does not: nothing is moving.
      expect(paused.speedBytesPerSecond, isNull);
    });

    test('a cancel recorded while the app was gone is applied to a paused job',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      // Cancel tapped on the paused notification with no app running: native
      // discards the partial and records the cancellation.
      engine.outcomes['a'] = const DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.canceled,
      );

      await restartStore();
      await settle();

      expect(store.byId('a')?.state, DownloadJobState.cancelled);
    });

    test('a paused job with no recorded outcome stays paused and resumable',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      await restartStore();
      await settle();

      final DownloadJob restored = store.byId('a')!;
      expect(restored.state, DownloadJobState.paused);
      expect(restored.canResume, isTrue);
      expect(engine.reportedInterrupted, isNot(contains('a')));
    });

    test('a paused job is named to the orphan sweep, so its partial stays',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      await restartStore();
      await settle();

      expect(engine.pruneCalls.last, contains('a'));
    });
  });

  group('transient network failure', () {
    test('a network failure becomes interrupted, keeping Continue', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 55,
        ),
      );
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.failed,
          errorCode: EngineErrorCode.network,
          errorMessage: 'Unable to download webpage: timed out',
        ),
      );
      await settle();

      final DownloadJob job_ = store.byId('a')!;
      expect(job_.state, DownloadJobState.interrupted);
      expect(job_.canResume, isTrue);
      // The reason is kept, so the card can still say what happened.
      expect(job_.errorCode, 'network');
    });

    test('a permanent failure is still a failure', () async {
      for (final EngineErrorCode code in <EngineErrorCode>[
        EngineErrorCode.unsupportedUrl,
        EngineErrorCode.botProtection,
        EngineErrorCode.extractionFailed,
        EngineErrorCode.downloadFailed,
        EngineErrorCode.storagePublishFailed,
        EngineErrorCode.ffmpegUnavailable,
      ]) {
        await store.register(job(code.name));
        events.add(
          DownloadEvent(
            downloadId: code.name,
            status: DownloadStatus.failed,
            errorCode: code,
            errorMessage: 'nope',
          ),
        );
        await settle();

        expect(
          store.byId(code.name)?.state,
          DownloadJobState.failed,
          reason: '${code.name} must not be offered as resumable',
        );
      }
    });

    test('a network failure during a resume is still a failed resume',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();
      await store.resume('a');
      await settle();

      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.failed,
          errorCode: EngineErrorCode.network,
          errorMessage: 'connection reset',
        ),
      );
      await settle();

      // Told the truth: continuing is what just failed.
      expect(store.byId('a')?.state, DownloadJobState.resumeFailed);
    });
  });

  group('one job per selection', () {
    /// jobFromSelection records the resolved format expression, so the helper
    /// here mirrors a real job: same URL, same quality, same format.
    DownloadJob selectionJob(String id, {String quality = '1080p', String format = '137+bestaudio/best'}) =>
        DownloadJob(
          id: id,
          sourceUrl: 'https://youtu.be/abc',
          title: 'Clip',
          mediaType: 'video',
          qualityLabel: quality,
          protocol: 'https',
          request: DownloadResumeRequest(
            url: 'https://youtu.be/abc',
            formatId: format,
          ),
        );

    test('a paused job is offered for continuing, not duplicated', () async {
      final DownloadJob first = selectionJob('a');
      expect((await store.claimSelection(first, formatId: '137+bestaudio/best')).claimed, isTrue);

      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();
      expect(store.byId('a')?.state, DownloadJobState.paused);

      // The same media, the same quality, the same format: Download pressed
      // again must find the paused job rather than start a second one.
      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );

      expect(claim.existing?.id, 'a');
      expect(claim.resumable, isTrue);
      expect(store.byId('b'), isNull);
      expect(store.jobs.value.length, 1);
    });

    test('an interrupted job is offered for continuing too', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      await settle();

      // Process death: comes back interrupted and resumable.
      await restartStore();
      await settle();
      expect(store.byId('a')?.state, DownloadJobState.interrupted);

      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.existing?.id, 'a');
      expect(claim.resumable, isTrue);
    });

    test('a different quality is still its own download', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      final claim = await store.claimSelection(
        selectionJob('b', quality: '1440p', format: '271+bestaudio/best'),
        formatId: '271+bestaudio/best',
      );

      expect(claim.claimed, isTrue, reason: '1440p is not the paused 1080p job');
      expect(store.jobs.value.length, 2);
    });

    test('the same quality in a different codec is its own download', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      // Same 1080p label, a different resolved format: different stream,
      // different partial, so not the same download.
      final claim = await store.claimSelection(
        selectionJob('b', format: '399+bestaudio/best'),
        formatId: '399+bestaudio/best',
      );

      expect(claim.claimed, isTrue);
      expect(store.jobs.value.length, 2);
    });

    test('a running job is reported as running, not as resumable', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.2,
        ),
      );
      await settle();

      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.existing?.id, 'a');
      expect(claim.resumable, isFalse);
      expect(store.byId('b'), isNull);
    });

    test('two claims racing cannot both create a job', () async {
      // Both submitted before either is awaited — the double tap.
      final List<({bool claimed, DownloadJob? existing, bool resumable})>
          results = await Future.wait(
              <Future<({bool claimed, DownloadJob? existing, bool resumable})>>[
        store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best'),
        store.claimSelection(selectionJob('b'), formatId: '137+bestaudio/best'),
      ]);
      await settle();

      expect(
        results.where((r) => r.claimed).length,
        1,
        reason: 'exactly one claim may win',
      );
      expect(store.jobs.value.length, 1);
    });

    test('a cancelled job does not block starting over', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.canceled),
      );
      await settle();

      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.claimed, isTrue);
    });

    test('a completed job does not block downloading it again', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();

      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.claimed, isTrue);
    });
  });

  group('two isolates, one selection', () {
    /// The share panel's store: a second, independent instance that shares
    /// nothing with [store] but the persisted record and the native engine —
    /// exactly the arrangement the two Flutter engines are in. Its memory
    /// starts empty, so its own job list cannot tell it about anything Home
    /// has just claimed.
    late DownloadJobStore other;
    late StreamController<DownloadEvent> otherEvents;

    DownloadJob selectionJob(String id) => DownloadJob(
      id: id,
      sourceUrl: 'https://youtu.be/abc',
      title: 'Clip',
      mediaType: 'video',
      qualityLabel: '1080p',
      protocol: 'https',
      request: const DownloadResumeRequest(
        url: 'https://youtu.be/abc',
        formatId: '137+bestaudio/best',
      ),
    );

    /// The key both stores derive for [selectionJob], so a test can plant a
    /// claim the way a dead isolate would have left one.
    final String ghostKey = selectionFingerprint(
      sourceUrl: 'https://youtu.be/abc',
      mediaType: 'video',
      qualityLabel: '1080p',
      formatId: '137+bestaudio/best',
    );

    setUp(() async {
      otherEvents = StreamController<DownloadEvent>.broadcast();
      other = DownloadJobStore.separateIsolate();
      other.downloaderForTesting = DownloaderService(
        engine: FakeEngine(otherEvents.stream),
      );
      await other.start(events: otherEvents.stream);
    });

    tearDown(() async {
      await otherEvents.close();
      await other.resetForTesting();
    });

    test('starting the download is what confirms its claim', () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      // Provisional until the download actually starts: confirmation is not a
      // message of its own, so it cannot fail while the download succeeds.
      expect(FakeSelectionClaims.isConfirmed('home'), isFalse);

      events.add(
        const DownloadEvent(downloadId: 'home', status: DownloadStatus.paused),
      );
      await settle();
      await store.resume('home');
      await settle();

      expect(FakeSelectionClaims.isConfirmed('home'), isTrue);
    });

    test('a persisted job keeps its selection even when its claim lapsed',
        () async {
      // The hole this closes: the claim is granted, the job IS persisted, and
      // then confirmation never lands — a channel fault, a crash after the
      // write, anything. The claim stays provisional through no fault of the
      // job.
      final claim = await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.claimed, isTrue);
      expect(store.byId('home'), isNotNull, reason: 'the job is persisted');
      expect(FakeSelectionClaims.isConfirmed('home'), isFalse);

      events.add(
        const DownloadEvent(
          downloadId: 'home',
          status: DownloadStatus.running,
          progress: 0.4,
        ),
      );
      await settle();

      // Well past the grace: native will now let the claim be taken over.
      FakeSelectionClaims.elapse(const Duration(seconds: 31));

      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      // The grant is checked against the record before it is acted on, and
      // the record says this selection is being downloaded right now.
      expect(second.claimed, isFalse, reason: 'no duplicate for a live job');
      expect(second.existing?.id, 'home');
      expect(other.byId('share'), isNull);
      expect(store.byId('share'), isNull);
    });

    test('a lapsed claim is handed back confirmed, so it cannot lapse twice',
        () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(downloadId: 'home', status: DownloadStatus.paused),
      );
      await settle();
      // Undo the confirmation the pause path would normally have left, so the
      // claim is provisional with a persisted job behind it.
      FakeSelectionClaims.release('home');
      expect(FakeSelectionClaims.claim(ghostKey, 'home').owner, isNull);
      expect(FakeSelectionClaims.isConfirmed('home'), isFalse);

      FakeSelectionClaims.elapse(const Duration(seconds: 31));
      final first = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(first.claimed, isFalse);
      expect(
        FakeSelectionClaims.isConfirmed('home'),
        isTrue,
        reason: 'the real owner is no longer provisional',
      );

      // A third attempt much later must not get another takeover either.
      FakeSelectionClaims.elapse(const Duration(days: 1));
      final again = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(again.claimed, isFalse);
      expect(again.existing?.id, 'home');
    });

    test('a lapsed claim whose job has finished does not block a new download',
        () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(
          downloadId: 'home',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();
      FakeSelectionClaims.elapse(const Duration(seconds: 31));

      // The record says the owner is finished, so downloading it again is
      // legitimate and the verification must not stand in the way.
      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(second.claimed, isTrue);
    });

    test('a claim whose owner never persists stops blocking the selection',
        () async {
      // The gate grants it, and then that isolate dies before registering
      // anything: no job record, so nothing will ever release it. Claimed
      // under the selection's real key, which is what the stores will derive.
      expect(FakeSelectionClaims.claim(ghostKey, 'ghost').owner, isNull);

      // Right away, the selection is still protected — this is the window
      // that keeps two simultaneous starters apart.
      final blocked = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(
        blocked.claimed,
        isFalse,
        reason: 'a fresh claim is honoured even before it is confirmed',
      );

      // Once the grace has passed with nothing persisted, it is abandoned.
      FakeSelectionClaims.elapse(FakeSelectionClaims.pendingGrace);
      FakeSelectionClaims.elapse(const Duration(seconds: 1));

      final recovered = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(recovered.claimed, isTrue);
      expect(other.byId('share'), isNotNull);
    });

    test('an abandoned claim is handed to exactly one of two waiting callers',
        () async {
      expect(FakeSelectionClaims.claim(ghostKey, 'ghost').owner, isNull);
      FakeSelectionClaims.elapse(const Duration(seconds: 31));

      final List<({bool claimed, DownloadJob? existing, bool resumable})>
          results = await Future.wait(
              <Future<({bool claimed, DownloadJob? existing, bool resumable})>>[
        store.claimSelection(selectionJob('home'), formatId: '137+bestaudio/best'),
        other.claimSelection(selectionJob('share'), formatId: '137+bestaudio/best'),
      ]);
      await settle();

      expect(
        results.where((r) => r.claimed).length,
        1,
        reason: 'the handoff must not produce a duplicate either',
      );
    });

    test('a confirmed owner keeps the selection no matter how long it waits',
        () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(downloadId: 'home', status: DownloadStatus.paused),
      );
      await settle();

      // Far beyond any grace: a paused download still owns its selection.
      FakeSelectionClaims.elapse(const Duration(days: 7));

      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(second.claimed, isFalse);
      expect(second.existing?.id, 'home');
      expect(second.resumable, isTrue);
    });

    test('an unreachable gate refuses rather than granting', () async {
      final FakeEngine down = FakeEngine(otherEvents.stream);
      down.claimGateDown = true;
      other.downloaderForTesting = DownloaderService(engine: down);

      final refused = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      // Granting here is what would reopen the cross-isolate race: both
      // isolates would be told the selection is free.
      expect(refused.claimed, isFalse);
      expect(other.byId('share'), isNull);
    });

    test('an unreachable gate is not remembered, so retrying works', () async {
      final FakeEngine down = FakeEngine(otherEvents.stream);
      down.claimGateDown = true;
      other.downloaderForTesting = DownloaderService(engine: down);
      await other.claimSelection(selectionJob('share'), formatId: '137+bestaudio/best');

      // The channel comes up.
      down.claimGateDown = false;
      final retried = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      expect(retried.claimed, isTrue);
      expect(other.byId('share'), isNotNull);
    });

    /// The owner of [ghostKey] as native holds it, or null.
    String? ownerOfSelection() => FakeSelectionClaims.owners[ghostKey]?.downloadId;
    bool ownerConfirmed() => FakeSelectionClaims.owners[ghostKey]?.confirmed ?? false;

    /// What a process death does to claims: they are in native memory, so
    /// every one of them goes, while the jobs on disk stay.
    Future<void> killProcess() async {
      FakeSelectionClaims.reset();
      await restartStore();
      await settle();
    }

    test('a restart restores the claim of a paused job', () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();
      expect(ownerOfSelection(), 'A');

      await killProcess();

      // Restored as soon as the record is loaded — before anyone presses
      // anything — and confirmed, because a persisted job's ownership is not
      // provisional and must not lapse while it waits.
      expect(ownerOfSelection(), 'A');
      expect(ownerConfirmed(), isTrue);
    });

    test('continuing from the app after a restart claims the same selection',
        () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();
      await killProcess();

      // Even if the restore had not happened, the resume itself carries the
      // claim: this is the path that used to run unclaimed.
      FakeSelectionClaims.reset();
      expect(ownerOfSelection(), isNull);

      expect(await store.resume('A'), isTrue);
      await settle();

      expect(engine.resumeKeys, <String>[ghostKey], reason: 'same identity');
      expect(ownerOfSelection(), 'A');
      expect(store.jobs.value.length, 1, reason: 'no new job');
    });

    test('repeated pause and continue keeps the claim throughout', () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');

      for (int round = 0; round < 3; round++) {
        events.add(
          const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
        );
        await settle();
        expect(ownerOfSelection(), 'A', reason: 'paused, round $round');

        await store.resume('A');
        events.add(
          const DownloadEvent(
            downloadId: 'A',
            status: DownloadStatus.running,
            progress: 0.5,
          ),
        );
        await settle();
        expect(ownerOfSelection(), 'A', reason: 'running, round $round');
      }
    });

    test('the full sequence never leaves A unclaimed or duplicated', () async {
      // Download A, pause it.
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'A',
          status: DownloadStatus.running,
          progress: 0.2,
        ),
      );
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();

      // Kill the process, reopen Fetchy.
      await killProcess();
      expect(ownerOfSelection(), 'A', reason: 'restored on reopen');

      // Select the same media and selection: it resolves to A, not a new job.
      final reopened = await store.claimSelection(
        selectionJob('fresh-1'),
        formatId: '137+bestaudio/best',
      );
      expect(reopened.claimed, isFalse);
      expect(reopened.existing?.id, 'A');
      expect(reopened.resumable, isTrue);

      // Continue A.
      expect(await store.resume('A'), isTrue);
      events.add(
        const DownloadEvent(
          downloadId: 'A',
          status: DownloadStatus.running,
          progress: 0.4,
        ),
      );
      await settle();
      expect(ownerOfSelection(), 'A');

      // Kill / pause A again — a process death, so every claim goes.
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();
      FakeSelectionClaims.reset();

      // Continue A from its notification. Native replays the saved request
      // with the selection key it recorded, through the same start step every
      // resume goes through.
      await engine.startDownload(
        downloadId: 'A',
        url: 'https://youtu.be/abc',
        formatId: '137+bestaudio/best',
        resume: true,
        selectionKey: ghostKey,
      );
      expect(ownerOfSelection(), 'A', reason: 'restored by the notification path');

      // Then try the same selection as a brand-new download, from the other
      // isolate, which has never seen A in memory.
      final duplicate = await other.claimSelection(
        selectionJob('fresh-2'),
        formatId: '137+bestaudio/best',
      );
      expect(duplicate.claimed, isFalse, reason: 'no second download of A');
      expect(other.byId('fresh-2'), isNull);
      expect(store.byId('fresh-1'), isNull);
    });

    test('another job cannot take the selection while A can be continued',
        () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();
      await killProcess();

      final second = await other.claimSelection(
        selectionJob('B'),
        formatId: '137+bestaudio/best',
      );
      expect(second.claimed, isFalse);
      expect(second.existing?.id, 'A');
      expect(second.resumable, isTrue);
      expect(ownerOfSelection(), 'A');
    });

    test('a resume never takes the selection from a download that owns it',
        () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.paused),
      );
      await settle();

      // B legitimately owns this selection now — confirmed and running.
      FakeSelectionClaims.reset();
      FakeSelectionClaims.claim(ghostKey, 'B', confirmed: true);

      expect(await store.resume('A'), isFalse);
      await settle();

      expect(ownerOfSelection(), 'B', reason: 'not stolen');
      expect(store.byId('A')?.state, DownloadJobState.resumeFailed);
    });

    test('a finished A releases its selection', () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'A',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();

      expect(ownerOfSelection(), isNull);
      final again = await other.claimSelection(
        selectionJob('B'),
        formatId: '137+bestaudio/best',
      );
      expect(again.claimed, isTrue);
    });

    test('a restart does not restore the claim of a finished job', () async {
      await store.claimSelection(selectionJob('A'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'A', status: DownloadStatus.canceled),
      );
      await settle();

      await killProcess();

      expect(ownerOfSelection(), isNull, reason: 'cancelled is terminal');
    });

    test('the second isolate cannot create a job for a claimed selection',
        () async {
      // Home claims it. The other store has never heard of this job, and its
      // own in-memory list stays empty.
      final claim = await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.claimed, isTrue);

      // The share panel submits the same media, same quality, same format,
      // under an id of its own — the race that used to produce two jobs.
      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      expect(second.claimed, isFalse, reason: 'the selection is already owned');
      expect(other.byId('share'), isNull);
      expect(store.byId('share'), isNull);
    });

    test('the loser is pointed at the job that already owns the selection',
        () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(
          downloadId: 'home',
          status: DownloadStatus.running,
          progress: 0.3,
        ),
      );
      await settle();

      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      // Re-read from the shared record, not from its own memory.
      expect(second.existing?.id, 'home');
      expect(second.resumable, isFalse, reason: 'it is running, not resumable');
    });

    test('a paused job in the other isolate resolves to Continue', () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(downloadId: 'home', status: DownloadStatus.paused),
      );
      await settle();

      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );

      expect(second.claimed, isFalse);
      expect(second.existing?.id, 'home');
      expect(second.resumable, isTrue);
      expect(other.byId('share'), isNull);
    });

    test('a different selection is still allowed through', () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );

      final second = await other.claimSelection(
        DownloadJob(
          id: 'share',
          sourceUrl: 'https://youtu.be/abc',
          title: 'Clip',
          mediaType: 'video',
          qualityLabel: '1440p',
          protocol: 'https',
          request: const DownloadResumeRequest(
            url: 'https://youtu.be/abc',
            formatId: '271+bestaudio/best',
          ),
        ),
        formatId: '271+bestaudio/best',
      );

      expect(second.claimed, isTrue, reason: '1440p is its own download');
      expect(other.byId('share'), isNotNull);
    });

    test('a finished download stops owning its selection', () async {
      await store.claimSelection(
        selectionJob('home'),
        formatId: '137+bestaudio/best',
      );
      events.add(
        const DownloadEvent(
          downloadId: 'home',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();

      // Downloading the same thing again is legitimate once it has finished.
      final second = await other.claimSelection(
        selectionJob('share'),
        formatId: '137+bestaudio/best',
      );
      expect(second.claimed, isTrue);
    });

    test('both isolates submitting at once produce exactly one job', () async {
      final List<({bool claimed, DownloadJob? existing, bool resumable})>
          results = await Future.wait(
              <Future<({bool claimed, DownloadJob? existing, bool resumable})>>[
        store.claimSelection(selectionJob('home'), formatId: '137+bestaudio/best'),
        other.claimSelection(selectionJob('share'), formatId: '137+bestaudio/best'),
      ]);
      await settle();

      expect(results.where((r) => r.claimed).length, 1);
      expect(
        <DownloadJob?>[store.byId('home'), store.byId('share')]
            .where((DownloadJob? j) => j != null)
            .length,
        1,
        reason: 'one selection, one job, whichever isolate won',
      );
    });
  });

  group('the job behind the current selection', () {
    DownloadJob selectionJob(
      String id, {
      String quality = '1080p',
      String format = '137+bestaudio/best',
    }) => DownloadJob(
      id: id,
      sourceUrl: 'https://youtu.be/abc',
      title: 'Clip',
      mediaType: 'video',
      qualityLabel: quality,
      protocol: 'https',
      request: DownloadResumeRequest(
        url: 'https://youtu.be/abc',
        formatId: format,
      ),
    );

    DownloadJob? resolve({String format = '137+bestaudio/best', String quality = '1080p'}) =>
        store.jobForSelection(
          sourceUrl: 'https://youtu.be/abc',
          mediaType: 'video',
          qualityLabel: quality,
          formatId: format,
        );

    test('nothing resolves when no job owns the selection', () async {
      expect(resolve(), isNull);
    });

    test('a paused job resolves, and says it can be continued', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      final DownloadJob? owner = resolve();
      expect(owner?.id, 'a');
      expect(owner!.canResume, isTrue, reason: 'the label must read Continue');
      expect(owner.state.isActive, isFalse);
    });

    test('a downloading job resolves as active, so the UI shows progress',
        () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.47,
          totalBytes: 260,
          speedBytesPerSecond: 2,
        ),
      );
      await settle();

      final DownloadJob? owner = resolve();
      expect(owner?.id, 'a');
      expect(owner!.state.isActive, isTrue);
      expect(owner.canResume, isFalse, reason: 'nothing to continue yet');
      // The progress the screen seeds its card from.
      expect(owner.progress, closeTo(0.47, 0.001));
      expect(owner.totalBytes, 260);
    });

    test('a resumed job keeps resolving, so the UI does not fall back to '
        'Download', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.47,
        ),
      );
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();
      expect(resolve()?.canResume, isTrue);

      await store.resume('a');
      await settle();

      // Continuing must not leave the selection unowned — that is what put
      // the screen back on the Download state.
      final DownloadJob? owner = resolve();
      expect(owner?.id, 'a');
      expect(owner?.state, DownloadJobState.resuming);
      expect(owner!.state.isActive, isTrue);
      expect(owner.progress, closeTo(0.47, 0.001), reason: 'progress is kept');
    });

    test('continuing resumes the same job and creates no second one', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      await store.resume(resolve()!.id);
      await settle();

      expect(engine.resumed, <String>['a']);
      expect(engine.started, isEmpty, reason: 'no fresh download was begun');
      expect(store.jobs.value.length, 1);
    });

    test('a finished or cancelled job leaves the selection free', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: '/storage/emulated/0/Movies/a.mp4',
        ),
      );
      await settle();
      expect(resolve(), isNull, reason: 'Download, not Continue');

      await store.claimSelection(selectionJob('b'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'b', status: DownloadStatus.canceled),
      );
      await settle();
      expect(resolve(), isNull);
    });

    test('another selection of the same media resolves separately', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.paused),
      );
      await settle();

      expect(resolve()?.id, 'a');
      expect(
        resolve(quality: '1440p', format: '271+bestaudio/best'),
        isNull,
        reason: '1440p is its own download',
      );
    });

    test('a startup failure frees the selection again', () async {
      await store.claimSelection(selectionJob('a'), formatId: '137+bestaudio/best');
      // Native could not start the run at all and reported it, which is what
      // stops a confirmed claim from deadlocking the selection.
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.failed,
          errorCode: EngineErrorCode.downloadFailed,
          errorMessage: 'The download could not be started.',
        ),
      );
      await settle();

      expect(resolve(), isNull);
      final claim = await store.claimSelection(
        selectionJob('b'),
        formatId: '137+bestaudio/best',
      );
      expect(claim.claimed, isTrue);
    });
  });

  group('process death', () {
    test('a job the process died during comes back interrupted', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.4,
          totalBytes: 1000,
          speedBytesPerSecond: 99,
        ),
      );
      await settle();

      // Nothing is running any more.
      engine.live = <String>{};
      await restartStore();

      final DownloadJob reloaded = store.byId('a')!;
      expect(reloaded.state, DownloadJobState.interrupted);
      expect(reloaded.progress, 0.4);
      // No stale speed: nothing is transferring.
      expect(reloaded.speedBytesPerSecond, isNull);
      expect(store.activeJobs, isEmpty);
      expect(store.interruptedJobs, hasLength(1));
    });

    test('the frozen notification is reported for replacement', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();

      await restartStore();

      expect(engine.reportedInterrupted, <String>['a']);
    });

    test('a finished job is not resurrected as interrupted', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      await restartStore();

      expect(store.byId('a')!.state, DownloadJobState.completed);
      expect(store.interruptedJobs, isEmpty);
    });
  });

  group('resume', () {
    test('Continue is offered only when the partial can really be continued',
        () async {
      Future<DownloadJob> interrupted(DownloadJob seed) async {
        await store.register(seed);
        events.add(
          DownloadEvent(downloadId: seed.id, status: DownloadStatus.running),
        );
        await settle();
        await restartStore();
        return store.byId(seed.id)!;
      }

      expect((await interrupted(job('http'))).canResume, isTrue);
      expect(
        (await interrupted(job('hls', protocol: 'm3u8_native'))).canResume,
        isTrue,
      );
      // FFmpeg-driven HLS leaves no partial yt-dlp can reason about.
      expect(
        (await interrupted(job('ffmpeg', protocol: 'm3u8'))).canResume,
        isFalse,
      );
      expect(
        (await interrupted(job('rtmp', protocol: 'rtmp'))).canResume,
        isFalse,
      );
      expect(
        (await interrupted(job('unknown', protocol: null))).canResume,
        isFalse,
      );
      // Persisted by an older build, so there is no request to re-run.
      expect(
        (await interrupted(job('legacy', withRequest: false))).canResume,
        isFalse,
      );
    });

    test('continuing reuses the same job and does not re-extract', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.3,
          totalBytes: 1000,
        ),
      );
      await settle();
      await restartStore();

      expect(await store.resume('a'), isTrue);

      // Same id, resumed rather than started afresh, and the partial kept.
      expect(engine.resumed, <String>['a']);
      expect(engine.started, isEmpty);
      expect(engine.discarded, isEmpty);
      expect(store.jobs.value, hasLength(1));
      expect(store.byId('a')!.state, DownloadJobState.resuming);
      expect(store.byId('a')!.progress, 0.3);
    });

    test('a resumed job becomes downloading once bytes actually move',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();
      await restartStore();
      await store.resume('a');

      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.6,
          totalBytes: 1000,
        ),
      );
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.downloading);
    });

    test('completing a resumed job writes one History record, not a second',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();
      await restartStore();
      await store.resume('a');

      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      expect(HistoryService.instance.entries.value, hasLength(1));
      expect(store.byId('a')!.state, DownloadJobState.completed);
    });

    test('a refused resume lands on resumeFailed, not stuck resuming',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();
      await restartStore();

      engine.rejectResume = true;
      expect(await store.resume('a'), isFalse);

      final DownloadJob failed = store.byId('a')!;
      expect(failed.state, DownloadJobState.resumeFailed);
      expect(failed.state.isRecoverable, isTrue);
      // Offering the same failing button again would be pointless.
      expect(failed.canResume, isFalse);
      // The partial is left alone: starting over is the user's call.
      expect(engine.discarded, isEmpty);
    });

    test('a resume that fails mid-transfer is reported as a failed resume',
        () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();
      await restartStore();
      await store.resume('a');

      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.failed,
          errorMessage: 'Connection lost',
        ),
      );
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.resumeFailed);
    });

    test('a job that cannot be resumed refuses to pretend', () async {
      await store.register(job('a', protocol: 'm3u8'));
      events.add(
        const DownloadEvent(downloadId: 'a', status: DownloadStatus.running),
      );
      await settle();
      await restartStore();

      expect(await store.resume('a'), isFalse);
      expect(engine.resumed, isEmpty);
      expect(store.byId('a')!.state, DownloadJobState.interrupted);
    });
  });

  group('duplicate identity', () {
    test('same URL, type and quality is a duplicate', () async {
      await store.register(job('a'));

      expect(
        store
            .activeDuplicateOf(
              sourceUrl: 'https://example.com/watch?v=abc',
              mediaType: 'video',
              qualityLabel: '1080p',
            )
            ?.id,
        'a',
      );
    });

    test('the same URL as audio or at another quality is not', () async {
      await store.register(job('a'));

      expect(
        store.activeDuplicateOf(
          sourceUrl: 'https://example.com/watch?v=abc',
          mediaType: 'video',
          qualityLabel: '720p',
        ),
        isNull,
      );
      expect(
        store.activeDuplicateOf(
          sourceUrl: 'https://example.com/watch?v=abc',
          mediaType: 'audio',
          qualityLabel: '1080p',
        ),
        isNull,
      );
    });

    test('starting a second download does not disturb the first', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.running,
          progress: 0.5,
          totalBytes: 1000,
        ),
      );
      await settle();

      await store.register(job('b', quality: '720p'));
      events.add(
        const DownloadEvent(
          downloadId: 'b',
          status: DownloadStatus.running,
          progress: 0.1,
          totalBytes: 500,
        ),
      );
      await settle();

      expect(store.activeJobs, hasLength(2));
      expect(store.byId('a')!.progress, 0.5);
      expect(store.byId('a')!.totalBytes, 1000);
      expect(store.byId('b')!.progress, 0.1);
    });

    test('a finished job no longer blocks a fresh one', () async {
      await store.register(job('a'));
      events.add(
        const DownloadEvent(
          downloadId: 'a',
          status: DownloadStatus.completed,
          outputPath: 'Download/Fetchy/clip.mp4',
        ),
      );
      await settle();

      expect(
        store.activeDuplicateOf(
          sourceUrl: 'https://example.com/watch?v=abc',
          mediaType: 'video',
          qualityLabel: '1080p',
        ),
        isNull,
      );
    });
  });

  group('a download that ended while no Flutter engine was listening', () {
    // Share -> Download -> close the panel. The panel's engine is gone, the
    // download finishes minutes later, and the native side records how it
    // ended. The next store to start must use that, not guess.

    Future<void> startedThenOrphaned(DownloadJob seed) async {
      await store.register(seed);
      events.add(
        DownloadEvent(
          downloadId: seed.id,
          status: DownloadStatus.running,
          progress: 0.9,
          totalBytes: 1000,
        ),
      );
      await settle();
    }

    test('a completion is applied and recorded in History, not reported as '
        'interrupted', () async {
      await startedThenOrphaned(job('a'));

      engine.live = <String>{};
      engine.outcomes['a'] = const DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.completed,
        outputPath: 'Download/Fetchy/clip.mp4',
      );
      await restartStore();
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.completed);
      expect(store.interruptedJobs, isEmpty);
      expect(engine.reportedInterrupted, isEmpty);
      expect(HistoryService.instance.entries.value, hasLength(1));
      expect(HistoryService.instance.entries.value.single.id, 'a');
    });

    test('a post-processing failure lands on failed, matching the '
        'notification', () async {
      await startedThenOrphaned(job('a'));

      engine.live = <String>{};
      engine.outcomes['a'] = const DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.failed,
        errorMessage: 'ERROR: Postprocessing: Conversion failed!',
      );
      await restartStore();
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.failed);
      expect(store.byId('a')!.errorMessage, contains('Conversion failed'));
      // A failed job is finished, not offered on Home as recoverable.
      expect(store.visibleJobs, isEmpty);
      expect(engine.reportedInterrupted, isEmpty);
      expect(HistoryService.instance.entries.value, isEmpty);
    });

    test('an outcome is consumed once', () async {
      await startedThenOrphaned(job('a'));

      engine.live = <String>{};
      engine.outcomes['a'] = const DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.completed,
        outputPath: 'Download/Fetchy/clip.mp4',
      );
      await restartStore();
      await settle();

      expect(engine.outcomes, isEmpty);

      // A second engine starting later sees a finished job and changes
      // nothing — in particular, no second History row.
      await restartStore();
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.completed);
      expect(HistoryService.instance.entries.value, hasLength(1));
    });

    test('with no recorded outcome it is still honestly interrupted', () async {
      await startedThenOrphaned(job('a'));

      engine.live = <String>{};
      await restartStore();
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.interrupted);
      expect(engine.reportedInterrupted, <String>['a']);
    });

    test('a job still running is neither settled nor interrupted', () async {
      await startedThenOrphaned(job('a'));

      engine.live = <String>{'a'};
      // Even a stale outcome for the id must not override a live download.
      engine.outcomes['a'] = const DownloadEvent(
        downloadId: 'a',
        status: DownloadStatus.failed,
      );
      await restartStore();
      await settle();

      expect(store.byId('a')!.state, DownloadJobState.downloading);
      expect(engine.outcomes, contains('a'));
    });
  });
}
