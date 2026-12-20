import '../../core/diagnostics/app_log.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/engine/downloader_engine.dart';
import '../history/history_entry.dart';
import '../history/history_service.dart';
import 'download_job.dart';
import 'downloader_service.dart';

/// The one place that knows what Fetchy is downloading.
///
/// Before this existed, download state lived in whichever widget happened to
/// start it: `_activeDownloadId` on HomePage and again on MediaPreviewPage,
/// each ignoring any event whose id it did not recognise, and each writing
/// History itself. So the job now lives here — one store, one subscription,
/// for the whole app. Screens observe it; none of them own it.
///
/// ## Two Flutter engines, one process
///
/// ShareActivity runs its **own** FlutterEngine, so there are two Dart
/// isolates and therefore two instances of this singleton, each with its own
/// in-memory map. That is what made a share-started download invisible on
/// Home even though the notification showed it: Home's instance had never
/// heard of the job, and dropped its events as unknown.
///
/// Two mechanisms fix that, and neither is polling:
///
///  - **Native is the live truth.** `DownloadRegistry` is a process-scoped
///    Kotlin object shared by both engines. It fans every event out to every
///    attached channel, and [DownloaderService.activeDownloadIds] answers
///    which downloads are genuinely running. Persisted state alone cannot
///    answer that — a job left `downloading` in storage might be running right
///    now in the other engine, or might belong to a process the OS killed.
///  - **Storage is the shared record.** An event for an unknown id means the
///    other isolate registered it, so this one reloads and adopts it rather
///    than dropping it. Writes merge instead of overwriting, so two isolates
///    persisting at once cannot erase each other's jobs.
///
/// It executes nothing: starting, resuming and cancelling all still go through
/// [DownloaderService] and the native engine, untouched.
class DownloadJobStore {
  DownloadJobStore._();

  static final DownloadJobStore instance = DownloadJobStore._();

  /// A second, independent store — what the share panel's isolate has.
  ///
  /// Test seam only. Production has exactly one per isolate, reached through
  /// [instance]; this exists so the cross-isolate claim can be exercised with
  /// two stores that share nothing but storage and the engine, which is
  /// precisely the arrangement the two Flutter engines are in.
  @visibleForTesting
  factory DownloadJobStore.separateIsolate() => DownloadJobStore._();

  static const String _storageKey = 'fetchy.downloads.jobs.v1';

  /// Finished jobs are kept only long enough to be reported; History is the
  /// permanent record, and this is not a second copy of it.
  static const int _maxRetained = 40;

  DownloaderService _downloader = DownloaderService();
  final HistoryService _history = HistoryService.instance;

  /// Test seam: swaps in a service backed by a fake engine, so the
  /// reconcile-against-the-live-engine logic can be exercised without a
  /// platform channel. Production never calls this.
  @visibleForTesting
  set downloaderForTesting(DownloaderService value) => _downloader = value;

  final Map<String, DownloadJob> _jobs = <String, DownloadJob>{};

  /// Ids the user dismissed in this session. Held so a merge-on-write cannot
  /// resurrect them from the copy the other isolate still has on disk.
  final Set<String> _dismissed = <String>{};

  /// Every job, newest first. Widgets listen to this instead of tracking an
  /// id of their own.
  final ValueNotifier<List<DownloadJob>> jobs =
      ValueNotifier<List<DownloadJob>>(const <DownloadJob>[]);

  StreamSubscription<DownloadEvent>? _subscription;
  StreamSubscription<String>? _resumeRequests;
  _LifecycleBridge? _lifecycle;
  bool _started = false;

  /// Serialises the read-merge-write cycle in [_persist] against itself. Two
  /// overlapping persists in the same isolate could otherwise interleave and
  /// write a stale merge.
  Future<void> _persistChain = Future<void>.value();

  /// Jobs still doing work, newest first.
  List<DownloadJob> get activeJobs =>
      jobs.value.where((DownloadJob j) => j.state.isActive).toList();

  /// Interrupted jobs the user has not dealt with yet — what a launch after a
  /// process kill has to surface instead of silence.
  List<DownloadJob> get interruptedJobs => jobs.value
      .where((DownloadJob j) => j.state == DownloadJobState.interrupted)
      .toList();

  /// What Home's active section shows: work in flight, plus anything waiting
  /// on the user to continue, restart or dismiss it.
  List<DownloadJob> get visibleJobs => jobs.value
      .where((DownloadJob j) => j.state.isActive || j.state.isRecoverable)
      .toList();

  DownloadJob? byId(String id) => _jobs[id];

  /// Subscribes once for the lifetime of the app and reconciles whatever the
  /// last run left behind. Safe to call more than once.
  ///
  /// [events] is a test seam only: production always passes nothing and gets
  /// the real engine stream.
  Future<void> start({@visibleForTesting Stream<DownloadEvent>? events}) async {
    if (_started) return;
    _started = true;

    await _load();
    await _reconcileWithEngine();

    // One subscription for the process. Never cancelled by a screen.
    _subscription = (events ?? _downloader.downloadEvents).listen(_onEvent);

    // Continue, tapped on a notification. It arrives as a request rather than
    // an action because the saved request lives here, not natively — so it
    // goes through [resume], the same path the button on the card uses.
    _resumeRequests = _downloader.resumeRequests.listen((String id) {
      unawaited(_continueFromNotification(id));
    });

    // Claims are in native memory and do not survive a process restart; the
    // continuable jobs they protected do. Restored here, once the record is
    // loaded and reconciled, so no such job is ever left owning nothing.
    unawaited(_restoreClaims());

    // Deliberately last, and only here: the records have been loaded and
    // reconciled by this point, which is exactly what makes "no job claims
    // this workspace" a safe thing to conclude. Not on refresh, not on a
    // timer — once per isolate, at the one lifecycle point where the answer
    // is known.
    unawaited(_pruneOrphanWorkspaces());

    // Coming back to the foreground is the moment this isolate may be stale:
    // the share panel's isolate may have started, finished or cancelled a job
    // while Home was in the background. Re-reading then is what makes Home
    // correct on resume without polling.
    _lifecycle = _LifecycleBridge(refresh);
  }

  /// Continues a download the user asked about from its notification.
  ///
  /// Re-reads the record first: the job may have been paused by the *other*
  /// Flutter engine, so this isolate's copy can be stale, and resuming
  /// something it does not know about would silently do nothing.
  Future<void> _continueFromNotification(String id) async {
    if (!_jobs.containsKey(id)) await _load();
    await resume(id);
  }

  /// The process-wide selection key [job] owns, from its persisted record.
  ///
  /// The same derivation the start boundary used when it claimed the
  /// selection, so a restored claim is the original one, not a new identity.
  /// Null only for a job with no saved request, which cannot be continued.
  String? _selectionKeyOf(DownloadJob job) {
    final String? formatId = job.request?.formatId;
    if (formatId == null) return null;
    return selectionFingerprint(
      sourceUrl: job.sourceUrl,
      mediaType: job.mediaType,
      qualityLabel: job.qualityLabel,
      formatId: formatId,
    );
  }

  /// Puts every continuable job back in possession of its selection.
  ///
  /// Claims live in native memory, so a process restart takes all of them,
  /// while the jobs they protected are still on disk, paused or interrupted
  /// and waiting to be continued. Until something restored them, such a job
  /// owned nothing natively: another download of the same selection could
  /// start beside it. Run once the record is loaded and reconciled, for the
  /// jobs that genuinely can continue — never for finished ones.
  ///
  /// A plain claim first, so another download that legitimately owns the
  /// selection is never displaced; only a claim actually granted to this job
  /// is then confirmed, because a persisted job's ownership is not
  /// provisional and must not lapse while it waits.
  Future<void> _restoreClaims() async {
    for (final DownloadJob job in _jobs.values.toList()) {
      if (!job.canResume) continue;
      final String? key = _selectionKeyOf(job);
      if (key == null) continue;

      try {
        final ({String? owner, String? displaced}) gate =
            await _downloader.claimSelection(selectionKey: key, downloadId: job.id);
        if (gate.owner != null && gate.owner != job.id) continue;

        await _downloader.claimSelection(
          selectionKey: key,
          downloadId: job.id,
          confirmed: true,
        );
      } on ClaimUnavailable {
        // The gate cannot be reached; the next resume restores the claim
        // through the start path instead. Never a reason to fail the launch.
        return;
      }
    }
  }

  /// Reclaims partial-download workspaces that belong to no job at all.
  ///
  /// The only case this exists for is a job record that has vanished while
  /// its partial data has not — realistically, storage cleared from Android's
  /// settings. Every ordinary ending already removes its own workspace, and a
  /// job that still exists in any state keeps its partial: this passes the ids
  /// of *all* of them, failed and interrupted included, so their retention is
  /// untouched.
  ///
  /// Best-effort by construction: nothing depends on the result, and a failure
  /// is dropped rather than retried.
  Future<void> _pruneOrphanWorkspaces() async {
    try {
      final int removed = await _downloader.pruneOrphanWorkspaces(
        _jobs.keys.toList(growable: false),
      );
      if (removed > 0) {
        debugPrint('Fetchy[downloads]: reclaimed $removed orphaned workspace(s)');
      }
    } catch (_) {
      // Housekeeping must never be able to affect a download.
    }
  }

  /// Re-reads the shared record and re-checks it against the live engine.
  ///
  /// Called on resume, and whenever an event arrives for a job this isolate
  /// has not seen. Not a poll: both triggers are edges, not a timer.
  Future<void> refresh() async {
    await _load();
    await _reconcileWithEngine();
    unawaited(_history.reload());
  }

  /// Records a job the moment the user commits to it, before the engine has
  /// reported anything. A job that never produces a single event is still a
  /// job that existed, and still shows up as interrupted rather than
  /// vanishing.
  Future<void> register(DownloadJob job) async {
    _jobs[job.id] = job;
    _dismissed.remove(job.id);
    _publish();
    await _persist();
  }

  /// True when this exact media and selection is already being downloaded, so
  /// a second identical request can be refused rather than duplicated.
  ///
  /// Identity is deliberately source URL **plus** media type and quality: one
  /// URL legitimately produces different jobs for 1080p video and for audio,
  /// and those must not collide.
  DownloadJob? activeDuplicateOf({
    required String sourceUrl,
    required String mediaType,
    String? qualityLabel,
    String? formatId,
  }) {
    for (final DownloadJob job in activeJobs) {
      if (_isSameSelection(
        job,
        sourceUrl: sourceUrl,
        mediaType: mediaType,
        qualityLabel: qualityLabel,
        formatId: formatId,
      )) {
        return job;
      }
    }
    return null;
  }

  /// A job for this exact media and selection that the user can continue.
  ///
  /// Paused and interrupted jobs are not *active*, so they were invisible to
  /// [activeDuplicateOf] — which is why choosing the same quality again
  /// created a second job alongside the paused one instead of offering to
  /// continue it. [DownloadJob.canResume] is the existing answer to "can this
  /// one really be picked up again", and it is the whole test here: it already
  /// requires a paused or interrupted state, a saved request, and a transport
  /// that supports continuing.
  DownloadJob? resumableMatchOf({
    required String sourceUrl,
    required String mediaType,
    String? qualityLabel,
    String? formatId,
  }) {
    for (final DownloadJob job in _jobs.values) {
      if (!job.canResume) continue;
      if (_isSameSelection(
        job,
        sourceUrl: sourceUrl,
        mediaType: mediaType,
        qualityLabel: qualityLabel,
        formatId: formatId,
      )) {
        return job;
      }
    }
    return null;
  }

  /// Whether [job] is this media downloaded this way.
  ///
  /// The media, its type and the quality label are the identity this store has
  /// always used, and the resolved format expression is compared alongside
  /// them: the same 1080p picked as H.264 and as AV1 are two different
  /// downloads with two different partials, and so are SDR and HDR.
  ///
  /// [formatId] strengthens the test when both sides have one, and is skipped
  /// when either does not — because a caller that does not supply one is
  /// saying "I do not know", not "the empty format". That is deliberately
  /// *not* an equivalence relation, which is why it cannot be a hash key; see
  /// [selectionFingerprint] for how the process-wide claim expresses the same
  /// identity totally, and why the two coincide everywhere it matters.
  bool _isSameSelection(
    DownloadJob job, {
    required String sourceUrl,
    required String mediaType,
    String? qualityLabel,
    String? formatId,
  }) {
    if (job.sourceUrl != sourceUrl) return false;
    if (job.mediaType != mediaType) return false;
    if (job.qualityLabel != qualityLabel) return false;

    final String? mine = job.request?.formatId;
    if (mine != null && formatId != null && mine != formatId) return false;

    return true;
  }

  /// The job that owns this selection, whatever state it is in.
  ///
  /// The single question the UI asks: a label, a progress card and the action
  /// behind them all resolve through this, so they cannot disagree about which
  /// download the user is looking at. Identity is [_isSameSelection] — the
  /// same rule the start boundary and the process-wide claim use, never a
  /// second one.
  ///
  /// Only states that still mean something for this selection are returned:
  /// one that is running (so the action is "already downloading"), and one
  /// that can be continued (so the action is Continue). A completed,
  /// cancelled or unrecoverably failed job is finished business and leaves the
  /// selection free, which is why it is not reported here.
  DownloadJob? jobForSelection({
    required String sourceUrl,
    required String mediaType,
    String? qualityLabel,
    String? formatId,
  }) =>
      activeDuplicateOf(
        sourceUrl: sourceUrl,
        mediaType: mediaType,
        qualityLabel: qualityLabel,
        formatId: formatId,
      ) ??
      resumableMatchOf(
        sourceUrl: sourceUrl,
        mediaType: mediaType,
        qualityLabel: qualityLabel,
        formatId: formatId,
      );

  /// Claims a selection for [job], or hands back the job that already owns it.
  ///
  /// The single start boundary: every path that begins a download — Home, the
  /// media preview, and through it the share panel and the clipboard flow —
  /// comes through here, so "is this already downloading?" and "record it"
  /// cannot be separated.
  ///
  /// Two gates, in order of cost:
  ///
  /// 1. This isolate's own record, synchronously. A paused job sitting right
  ///    here needs no channel hop to be recognised.
  /// 2. The process-wide claim in `DownloadRegistry`. This isolate's memory is
  ///    *not* the authority: Home and the share panel each have their own
  ///    store, and both could look at their own jobs, see nothing, and start
  ///    the same download under two different ids. Only the native object both
  ///    engines share can settle that, and it keys the claim on the selection
  ///    rather than the download id precisely because the racing callers
  ///    invent different ids.
  ///
  /// [claimed] is the answer to "may I start this?". When it is false the
  /// selection belongs to [existing] — to be continued when [resumable], and
  /// otherwise already downloading. [existing] can be null even then: the
  /// owner may be a claim the other isolate has made but not yet persisted,
  /// which is still a reason not to start a second one.
  Future<({bool claimed, DownloadJob? existing, bool resumable})>
  claimSelection(DownloadJob job, {String? formatId}) async {
    final ({DownloadJob? existing, bool resumable})? local = _localOwnerOf(
      job,
      formatId: formatId,
    );
    if (local != null) {
      return (claimed: false, existing: local.existing, resumable: local.resumable);
    }

    final String key = selectionFingerprint(
      sourceUrl: job.sourceUrl,
      mediaType: job.mediaType,
      qualityLabel: job.qualityLabel,
      formatId: formatId,
    );

    ({String? owner, String? displaced}) gate;
    try {
      gate = await _downloader.claimSelection(
        selectionKey: key,
        downloadId: job.id,
      );
    } on ClaimUnavailable {
      // The gate could not be asked, so nothing may be assumed. Granting
      // would be the dangerous answer: both isolates would be told the
      // selection is free and both would start it, which is the race the gate
      // exists to prevent. Refused instead, and not remembered — every
      // download uses this same channel, so if it is truly down the start
      // would fail anyway, and once it is up the next attempt proceeds.
      debugPrint('Fetchy[downloads]: claim gate unreachable; not starting');
      return (claimed: false, existing: null, resumable: false);
    }

    String? owner = gate.owner;

    // Granted by taking over a claim whose grace had run out. Native cannot
    // know whether that claimant got as far as persisting a job, and the grace
    // is only meant to cover the window *before* it did — so the record is
    // consulted before this grant is acted on. This is what makes a lapsed
    // claim cost one check instead of a duplicate download, however the claim
    // came to lapse.
    if (owner == null && gate.displaced != null) {
      await _load();

      final ({DownloadJob? existing, bool resumable})? real = _localOwnerOf(
        job,
        formatId: formatId,
      );
      if (real != null) {
        // The displaced claimant did persist a job, and it is still one that
        // owns this selection. Its claim is handed straight back, and
        // confirmed this time: the job is on disk, so its ownership was never
        // provisional and no clock should be able to take it again.
        final DownloadJob keeper = (real.existing ?? job);
        await _downloader.claimSelection(
          selectionKey: key,
          downloadId: keeper.id,
          confirmed: true,
        );
        return (
          claimed: false,
          existing: real.existing,
          resumable: real.resumable,
        );
      }
    }

    if (owner != null && owner != job.id) {
      // Refused. Re-read the shared record first:
      // the owner is most likely a job the other isolate registered and this
      // one has never seen.
      await _load();

      final ({DownloadJob? existing, bool resumable})? adopted = _localOwnerOf(
        job,
        formatId: formatId,
      );
      if (adopted != null) {
        return (
          claimed: false,
          existing: adopted.existing,
          resumable: adopted.resumable,
        );
      }

      // The record says the owner is finished, or gone. A claim must never
      // outlive the download it was made for, so it is released and asked for
      // again — once. A claim whose owner is simply not persisted *yet* is
      // left alone, which is why this is conditional rather than automatic.
      final DownloadJob? stale = _jobs[owner];
      if (stale != null && !stale.state.isActive && !stale.canResume) {
        await _downloader.releaseSelection(owner);
        try {
          owner = (await _downloader.claimSelection(
            selectionKey: key,
            downloadId: job.id,
          )).owner;
        } on ClaimUnavailable {
          return (claimed: false, existing: null, resumable: false);
        }
      }

      if (owner != null && owner != job.id) {
        // Still held, by a download this isolate cannot account for. Refusing
        // is the only safe answer: starting now is what produces two jobs for
        // one selection.
        return (claimed: false, existing: _jobs[owner], resumable: false);
      }
    }

    await register(job);

    // The claim is still provisional here, and deliberately so: it becomes
    // final in the channel call that actually starts the download, so
    // confirmation cannot fail while the download succeeds. Until then it is
    // covered twice — by the grace period, and by the record check a
    // displacing grant triggers above.
    return (claimed: true, existing: null, resumable: false);
  }

  /// The job in *this* isolate's record that owns this selection, if any.
  ///
  /// Synchronous on purpose: the check and the registration that follows it
  /// must not be separated by an await, or two taps could both pass it.
  ({DownloadJob? existing, bool resumable})? _localOwnerOf(
    DownloadJob job, {
    String? formatId,
  }) {
    final DownloadJob? running = activeDuplicateOf(
      sourceUrl: job.sourceUrl,
      mediaType: job.mediaType,
      qualityLabel: job.qualityLabel,
      formatId: formatId,
    );
    if (running != null) return (existing: running, resumable: false);

    final DownloadJob? recoverable = resumableMatchOf(
      sourceUrl: job.sourceUrl,
      mediaType: job.mediaType,
      qualityLabel: job.qualityLabel,
      formatId: formatId,
    );
    if (recoverable != null) return (existing: recoverable, resumable: true);

    return null;
  }

  /// Cancels a download: the process stops and the partial data goes.
  ///
  /// For a running job this is unchanged — the engine stops the process, which
  /// clears the workspace and reports `canceled`, and the event transitions
  /// the job. For a job with no live process (paused, interrupted) there is no
  /// process to stop and therefore no event to wait for, so the same promise
  /// is kept directly: the job becomes cancelled and its partial is
  /// discarded. Without this, Cancel on a paused download did nothing at all.
  Future<bool> cancel(String id) async {
    final DownloadJob? job = _jobs[id];
    if (job == null || job.state.isActive) {
      return _downloader.cancelDownload(id);
    }

    job.state = DownloadJobState.cancelled;
    job.speedBytesPerSecond = null;
    job.updatedAt = DateTime.now();
    _publish();
    await _persist();

    // Through the engine's own cancel, which handles a stopped download the
    // same way the notification's Cancel does: the partial is discarded and a
    // cancellation is reported, and that report is what turns the
    // notification into "Download cancelled" in place.
    //
    // This used to call discardDownload, which also discards the partial but
    // takes the notification away — so a paused download cancelled here
    // simply vanished from the shade. It remains the fallback for a job the
    // engine has no trace of, where there is no notification worth keeping.
    final bool handled = await _downloader.cancelDownload(id);
    if (!handled) unawaited(_downloader.discardDownload(id));
    return true;
  }

  /// Stops a running download, keeping everything it has downloaded.
  ///
  /// The state is not set here: the engine reports `paused` once the process
  /// is genuinely gone, and that event is what moves the job. Claiming the
  /// state up front would show "Paused" over a process that was still writing
  /// bytes — the cosmetic pause this deliberately is not.
  ///
  /// Returns whether anything was stopped. False for a job that is not
  /// running, including a second Pause on one already paused, and nothing
  /// happens in that case.
  Future<bool> pause(String id) async {
    final DownloadJob? job = _jobs[id];
    if (job == null || !job.state.isActive) return false;

    return _downloader.pauseDownload(id);
  }

  /// Continues a paused or interrupted job from the bytes already on disk.
  ///
  /// Keeps the same job id, the same saved request and the same workspace, so
  /// this is the original download carrying on — not a new one. History is
  /// untouched until it actually completes, so continuing can never produce a
  /// second record.
  ///
  /// Returns false when the job cannot be resumed, leaving its partial alone.
  Future<bool> resume(String id) async {
    final DownloadJob? job = _jobs[id];
    if (job == null || !job.canResume) return false;

    final DownloadResumeRequest request = job.request!;

    job.state = DownloadJobState.resuming;
    job.errorCode = null;
    job.errorMessage = null;
    job.speedBytesPerSecond = null;
    job.updatedAt = DateTime.now();
    _publish();
    await _persist();

    final DownloadStartResult result = await _downloader.resumeDownload(
      downloadId: id,
      request: request,
      title: job.title,
      // This job's own selection, derived from its persisted record — the
      // same fingerprint it was claimed under. Native restores the claim
      // under it before the download runs, and refuses the resume rather
      // than duplicate a selection another download legitimately owns.
      selectionKey: _selectionKeyOf(job),
    );

    if (result is DownloadRejected) {
      // The engine refused before a single byte moved, so nothing about the
      // partial has changed and starting over is still available.
      job.state = DownloadJobState.resumeFailed;
      job.errorCode = result.code.name;
      job.errorMessage = result.message;
      job.updatedAt = DateTime.now();
      _publish();
      await _persist();
      return false;
    }

    return true;
  }

  /// Drops a finished or recoverable job from the active list once the user
  /// has seen it, and throws away whatever partial data it left behind.
  /// Never touches History.
  Future<void> dismiss(String id) async {
    final DownloadJob? job = _jobs[id];
    if (job == null || job.state.isActive) return;

    _jobs.remove(id);
    _dismissed.add(id);
    // Let go of the selection as well, or the media the user just dismissed
    // could not be downloaded again until the process restarted.
    unawaited(_downloader.releaseSelection(id));
    _publish();
    await _persist();

    // The partial is worthless once the user has let the job go.
    unawaited(_downloader.discardDownload(id));
  }

  // ------------------------------------------------------------------ events

  void _onEvent(DownloadEvent event) {
    final DownloadJob? job = _jobs[event.downloadId];

    if (job == null) {
      // Not noise: this is the ordinary shape of a download the *other*
      // Flutter engine started. The native registry fans events out to every
      // attached channel, so this isolate hears about a job it has never
      // loaded. The share panel already persisted it, so re-reading adopts
      // it — which is exactly how a share-started download becomes visible on
      // Home while it is still running.
      unawaited(_adoptAndApply(event));
      return;
    }

    _apply(job, event);
    _publish();
    unawaited(_persist());
  }

  Future<void> _adoptAndApply(DownloadEvent event) async {
    await _load();

    final DownloadJob? job = _jobs[event.downloadId];
    // Still unknown after re-reading: the job belongs to a process that died
    // before persisting, or to a build before this store existed. Inventing a
    // record from a progress tick would produce a job with no title, no
    // source and nothing to resume, so it is dropped instead.
    if (job == null) return;

    _apply(job, event);
    _publish();
    await _persist();
  }

  void _apply(DownloadJob job, DownloadEvent event) {
    job.updatedAt = DateTime.now();
    job.converting = event.status == DownloadStatus.converting;
    if (!job.converting) job.conversionProgress = null;

    switch (event.status) {
      case DownloadStatus.started:
      case DownloadStatus.running:
      case DownloadStatus.merging:
        // A resume stays "resuming" until real bytes arrive, so the UI does
        // not claim the transfer is going again before it is.
        final bool movedBytes = (event.progress ?? 0) > 0;
        if (job.state != DownloadJobState.resuming || movedBytes) {
          job.state = DownloadJobState.downloading;
        }
        if (event.progress != null) job.progress = event.progress;
        if (event.totalBytes != null) job.totalBytes = event.totalBytes;
        if (event.speedBytesPerSecond != null) {
          job.speedBytesPerSecond = event.speedBytesPerSecond;
        }

      case DownloadStatus.converting:
        // Every byte is in; [progress] stays where the download left it.
        job.state = DownloadJobState.downloading;
        job.conversionProgress = event.progress;
        job.speedBytesPerSecond = null;
        // Reported once the conversion is done: the size of the file the
        // user actually gets.
        if (event.totalBytes != null) job.totalBytes = event.totalBytes;

      case DownloadStatus.completed:
        // Only a real publication counts. The engine reports an output
        // location once MediaStorePublisher has actually placed the file; a
        // completed event without one is treated as a failure rather than
        // written to History as a success.
        final bool published =
            (event.outputPath?.isNotEmpty ?? false) ||
            (event.outputUri?.isNotEmpty ?? false);

        if (published) {
          job.state = DownloadJobState.completed;
          job.progress = 1; // 0–1 fraction, as the engine reports it.
          job.speedBytesPerSecond = null;
          job.outputPath = event.outputPath;
          job.outputUri = event.outputUri;
          job.completedAt = DateTime.now();
          unawaited(_writeHistory(job));
        } else {
          job.state = DownloadJobState.failed;
          job.errorCode = 'storage_publish_failed';
          job.errorMessage = event.errorMessage;
        }

      case DownloadStatus.paused:
        // The process is already gone and the workspace is already intact by
        // the time this arrives — see EngineChannelHandler.finishStoppedDownload.
        // All that is left is to record it, which is also what makes the
        // state survive process death and reboot.
        job.state = DownloadJobState.paused;
        job.speedBytesPerSecond = null;
        job.errorCode = null;
        job.errorMessage = null;

      case DownloadStatus.failed:
        // A failure during a resume is a failed resume, not a failed
        // download: the partial is still there and starting over is still
        // possible, so the user is told which of the two happened.
        //
        // A transport failure is different again. The download did not fail
        // on its merits — it lost the network — and its partial is retained
        // exactly as an interrupted job's is. Treating it as interrupted is
        // what turns "Failed, start over" into "Continue", with no second
        // resume mechanism: it joins the one that already exists. Only the
        // engine's own network code qualifies; every other code, including
        // unsupported URLs, bot protection, extractor and post-processing
        // failures, stays a failure.
        final bool transient = event.errorCode == EngineErrorCode.network;

        job.state = switch (job.state) {
          DownloadJobState.resuming => DownloadJobState.resumeFailed,
          _ when transient => DownloadJobState.interrupted,
          _ => DownloadJobState.failed,
        };
        job.errorCode = event.errorCode?.name;
        job.errorMessage = event.errorMessage;
        job.speedBytesPerSecond = null;

      case DownloadStatus.canceled:
        job.state = DownloadJobState.cancelled;
        job.speedBytesPerSecond = null;
    }

    _logOutcome(job);

    // Finished, cancelled, or failed in a way Continue cannot recover: this
    // media at this quality may be downloaded again, so it stops being
    // claimed. Native releases on its own terminal events too — this covers
    // the states only Dart decides, such as a failed resume.
    if (!job.state.isActive && !job.canResume) {
      unawaited(_downloader.releaseSelection(job.id));
    }
  }

  /// Records how a download ended in the app log. Keyed by job and outcome:
  /// the main app and the share panel both see the same event.
  void _logOutcome(DownloadJob job) {
    final String title = job.title.trim().isEmpty ? 'a download' : job.title;
    final String key = 'download:${job.id}:${job.state.name}:${job.errorCode ?? ''}';
    final String? details = job.errorCode == null && job.errorMessage == null
        ? null
        : 'Code: ${job.errorCode ?? 'none'}\n${job.errorMessage ?? ''}';

    switch (job.state) {
      case DownloadJobState.completed:
        AppLog.instance.info(LogSource.download, 'Downloaded: $title', key: key);
      case DownloadJobState.cancelled:
        AppLog.instance.info(LogSource.download, 'Download cancelled: $title', key: key);
      case DownloadJobState.failed:
        AppLog.instance.error(LogSource.download, 'Download failed: $title', details: details, key: key);
      case DownloadJobState.resumeFailed:
        AppLog.instance.error(LogSource.download, "Couldn't continue: $title", details: details, key: key);
      case DownloadJobState.interrupted:
        AppLog.instance.warning(
          LogSource.download,
          'Download interrupted: $title',
          details: details,
          key: key,
        );
      default:
        break;
    }
  }

  /// The single place History is written from, for every entry point and both
  /// media types.
  ///
  /// Reached only from the completed transition above, which happens in
  /// whichever isolate is listening — never from a widget that may already be
  /// gone. [HistoryService.add] is keyed by the job id, so even if both
  /// isolates observed the same completion the entry cannot be duplicated.
  Future<void> _writeHistory(DownloadJob job) async {
    final String? fileName = job.outputPath
        ?.split(RegExp(r'[\\/]'))
        .where((String s) => s.isNotEmpty)
        .lastOrNull;

    await _history.add(
      HistoryEntry(
        id: job.id,
        title: job.title,
        sourceUrl: job.sourceUrl,
        downloadedAt: job.completedAt ?? DateTime.now(),
        thumbnailUrl: job.thumbnailUrl,
        fileName: fileName,
        outputPath: job.outputPath,
        outputUri: job.outputUri,
        mediaType: job.mediaType,
        qualityLabel: job.qualityLabel,
        fileSizeBytes: job.totalBytes ?? job.expectedSizeBytes,
      ),
    );
  }

  // ------------------------------------------------------------- persistence

  /// Settles every job that claims to be running against what the engine is
  /// actually doing.
  ///
  /// A job marked active in storage is in one of two situations, and only the
  /// native registry can tell them apart:
  ///
  ///  - the engine is running it right now — in this process, possibly
  ///    started by the other Flutter engine — so leave it alone; its events
  ///    are already on their way here, or
  ///  - no engine is running it, so the process that was died. The honest
  ///    state is interrupted, and that is what replaces a job silently
  ///    disappearing.
  ///
  /// Asking the engine rather than assuming is what stops a live
  /// share-started download being falsely reported as interrupted the moment
  /// the user opens Home.
  ///
  /// And a job the engine is no longer running has not necessarily died: it
  /// may simply have *finished* while no Flutter engine was attached — share,
  /// Download, close the panel, and the download completes minutes later with
  /// Fetchy closed. The native side records every terminal outcome for that
  /// reason, and it is consulted before concluding "interrupted". Without it,
  /// a download the notification had already announced as complete came back
  /// on Home as interrupted, and never reached History.
  Future<void> _reconcileWithEngine() async {
    final List<DownloadJob> claimedActive = _jobs.values
        .where((DownloadJob j) => j.state.isActive)
        .toList();

    // Paused jobs are not active and are never reclassified here — a pause is
    // a decision, not a failure. They are collected only because something
    // *can* have happened to them while the app was not running: Cancel,
    // tapped on the paused notification, discards the partial and records the
    // cancellation natively. Without this, that outcome would sit unclaimed
    // and the job would come back paused with its partial already gone.
    final List<DownloadJob> pausedJobs = _jobs.values
        .where((DownloadJob j) => j.state == DownloadJobState.paused)
        .toList();

    if (claimedActive.isEmpty && pausedJobs.isEmpty) return;

    final Set<String> live = await _downloader.activeDownloadIds();

    final List<String> ended = <String>[
      for (final DownloadJob job in claimedActive)
        if (!live.contains(job.id)) job.id,
      for (final DownloadJob job in pausedJobs) job.id,
    ];
    final Map<String, DownloadEvent> outcomes = <String, DownloadEvent>{
      for (final DownloadEvent event
          in await _downloader.takeDownloadOutcomes(ended))
        event.downloadId: event,
    };

    bool changed = false;

    for (final DownloadJob job in pausedJobs) {
      final DownloadEvent? outcome = outcomes[job.id];
      // No outcome is the ordinary case: still paused, still resumable, its
      // partial untouched. Only a recorded outcome moves it.
      if (outcome == null) continue;
      _apply(job, outcome);
      changed = true;
    }
    for (final DownloadJob job in claimedActive) {
      if (live.contains(job.id)) continue;

      final DownloadEvent? outcome = outcomes[job.id];
      if (outcome != null) {
        // Applied through the same transition a live event takes, so a
        // completion is verified as published and written to History (once —
        // History is keyed by job id) exactly as if it had been heard live.
        _apply(job, outcome);
        changed = true;
        continue;
      }

      // A resume that never reached the engine is a failed resume, so the
      // user gets "couldn't resume" rather than the same interrupted card.
      job.state = job.state == DownloadJobState.resuming
          ? DownloadJobState.resumeFailed
          : DownloadJobState.interrupted;
      job.speedBytesPerSecond = null;
      job.updatedAt = DateTime.now();
      changed = true;

      // The notification for this job is, right now, a frozen progress bar
      // left behind by the process that died. This is the first moment
      // anything in the app knows that; native is told so it can replace it
      // with something true and dismissible.
      unawaited(
        _downloader.reportInterrupted(
          downloadId: job.id,
          title: job.title,
          resumable: job.canResume,
        ),
      );
    }

    if (changed) {
      _publish();
      await _persist();
    }
  }

  /// Reads the shared record and merges it into memory.
  ///
  /// Merges rather than replaces, and per job keeps whichever copy was
  /// updated last: this isolate may hold a job the other one has not seen yet
  /// (just registered) while the other holds progress this one has not.
  Future<void> _load() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      // The other isolate may have written since this one last read.
      await prefs.reload();

      final String? raw = prefs.getString(_storageKey);
      if (raw == null || raw.isEmpty) return;

      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return;

      for (final Object? entry in decoded) {
        if (entry is! Map) continue;
        final DownloadJob? stored = DownloadJob.tryFromJson(
          entry.cast<String, Object?>(),
        );
        if (stored == null || _dismissed.contains(stored.id)) continue;

        final DownloadJob? mine = _jobs[stored.id];
        if (mine == null || stored.updatedAt.isAfter(mine.updatedAt)) {
          _jobs[stored.id] = stored;
        }
      }
      _publish();
    } catch (_) {
      // Unreadable state is not worth failing a launch over: the app starts
      // with no known jobs, which is the same as a fresh install.
    }
  }

  /// Writes this isolate's view back, without trampling the other's.
  ///
  /// Read-merge-write rather than a plain overwrite. Home and the share panel
  /// both persist to the same key; a blind write from whichever ran last
  /// would delete the job the other had just registered.
  Future<void> _persist() {
    final Future<void> next = _persistChain.then((_) => _persistNow());
    // Keeps the chain alive even if one write throws.
    _persistChain = next.catchError((_) {});
    return next;
  }

  Future<void> _persistNow() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.reload();

      final Map<String, DownloadJob> merged = <String, DownloadJob>{};

      final String? raw = prefs.getString(_storageKey);
      if (raw != null && raw.isNotEmpty) {
        final Object? decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final Object? entry in decoded) {
            if (entry is! Map) continue;
            final DownloadJob? stored = DownloadJob.tryFromJson(
              entry.cast<String, Object?>(),
            );
            // A job this session dismissed must not come back from the copy
            // the other isolate still has.
            if (stored == null || _dismissed.contains(stored.id)) continue;
            merged[stored.id] = stored;
          }
        }
      }

      for (final DownloadJob mine in _jobs.values) {
        final DownloadJob? theirs = merged[mine.id];
        if (theirs == null || !theirs.updatedAt.isAfter(mine.updatedAt)) {
          merged[mine.id] = mine;
        }
      }

      final List<DownloadJob> ordered = merged.values.toList()
        ..sort(
          (DownloadJob a, DownloadJob b) => b.startedAt.compareTo(a.startedAt),
        );

      await prefs.setString(
        _storageKey,
        jsonEncode(
          ordered.take(_maxRetained).map((DownloadJob j) => j.toJson()).toList(),
        ),
      );
    } catch (_) {
      // Losing durability costs interruption detection on the next launch,
      // never the running download.
    }
  }

  void _publish() {
    final List<DownloadJob> ordered = _jobs.values.toList()
      ..sort(
        (DownloadJob a, DownloadJob b) => b.startedAt.compareTo(a.startedAt),
      );
    jobs.value = List<DownloadJob>.unmodifiable(ordered);
  }

  @visibleForTesting
  Future<void> resetForTesting() async {
    await _subscription?.cancel();
    _subscription = null;
    await _resumeRequests?.cancel();
    _resumeRequests = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    _started = false;
    _jobs.clear();
    _dismissed.clear();
    _persistChain = Future<void>.value();
    jobs.value = const <DownloadJob>[];
  }
}

/// Turns "the app came back to the foreground" into a single refresh call.
///
/// A separate object so the store itself stays free of widget-layer types
/// beyond this one seam, and so it can be dropped cleanly in tests.
class _LifecycleBridge with WidgetsBindingObserver {
  _LifecycleBridge(this._onResumed) {
    WidgetsBinding.instance.addObserver(this);
  }

  final Future<void> Function() _onResumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_onResumed());
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
  }
}
