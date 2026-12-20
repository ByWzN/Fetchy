import '../../core/diagnostics/app_log.dart';
import '../diagnostics/last_extraction_error.dart';
import 'extraction_error_mapper.dart';
import 'package:flutter/foundation.dart';

import '../../core/diagnostics/fetch_timing.dart';
import '../../core/engine/downloader_engine.dart';
import '../../core/storage/storage_settings.dart';
import '../../core/storage/storage_settings_service.dart';
import '../media/format_selector.dart';
import '../media/media_info.dart';
import 'download_job.dart';
import 'download_options.dart';

sealed class ExtractionResult {
  const ExtractionResult();
}

final class ExtractionSuccess extends ExtractionResult {
  const ExtractionSuccess(this.mediaInfo);

  final MediaInfo mediaInfo;
}

final class ExtractionFailure extends ExtractionResult {
  const ExtractionFailure(this.code, this.message);

  final EngineErrorCode code;
  final String message;
}

sealed class DownloadStartResult {
  const DownloadStartResult();
}

final class DownloadAccepted extends DownloadStartResult {
  const DownloadAccepted(this.downloadId);

  final String downloadId;
}

final class DownloadRejected extends DownloadStartResult {
  const DownloadRejected(this.code, this.message);

  final EngineErrorCode code;
  final String message;
}

class DownloaderService {
  DownloaderService({DownloaderEngine? engine})
    : _engine = engine ?? PlatformDownloaderEngine.instance;

  final DownloaderEngine _engine;

  Stream<DownloadEvent> get downloadEvents => _engine.downloadEvents;

  /// Allocates a download id up front so a caller can start filtering
  /// [downloadEvents] before any native call is made. Without this, the
  /// first event can be emitted before the caller knows the id and is
  /// silently dropped.
  String newDownloadId() => 'dl_${DateTime.now().microsecondsSinceEpoch}';

  /// [timing], when supplied, is TEMPORARY diagnostic-only plumbing — see
  /// core/diagnostics/fetch_timing.dart. It logs ENGINE_REQUEST_SENT here
  /// (right before the platform channel is actually invoked) and threads
  /// its run id down to native so both sides' logs can be correlated.
  Future<ExtractionResult> extract(String url, {FetchTiming? timing}) async {
    final String trimmed = url.trim();

    if (trimmed.isEmpty) {
      return const ExtractionFailure(
        EngineErrorCode.unsupportedUrl,
        'No URL provided.',
      );
    }

    final Uri? uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      return const ExtractionFailure(
        EngineErrorCode.unsupportedUrl,
        'That does not look like a valid link.',
      );
    }

    timing?.checkpoint('ENGINE_REQUEST_SENT');
    try {
      final MediaInfo info = await _engine.extract(trimmed, timingRunId: timing?.runId);
      return ExtractionSuccess(info);
    } on EngineException catch (error) {
      _logFetchFailure(trimmed, error);
      return ExtractionFailure(error.code, error.message);
    }
  }

  /// Records a failed or cancelled fetch in the app log, and as the failure
  /// Developer information describes.
  void _logFetchFailure(String url, EngineException error) {
    final String host = Uri.tryParse(url)?.host ?? 'this link';
    if (error.code == EngineErrorCode.extractionCanceled) {
      AppLog.instance.info(LogSource.fetch, 'Fetch cancelled ($host)');
      return;
    }
    final String? platform = ExtractionErrorMapper.platformForUrl(url);
    final MappedExtractionError mapped = ExtractionErrorMapper.map(
      error.message,
      platform: platform,
    );
    LastExtractionError.instance.record(mapped, platform: platform);
    AppLog.instance.add(
      mapped.kind == ExtractionFailureKind.networkError ||
              mapped.kind == ExtractionFailureKind.timedOut
          ? LogLevel.warning
          : LogLevel.error,
      LogSource.fetch,
      "Couldn't fetch from $host: ${mapped.message}",
      details: 'Category: ${mapped.kind.name}\nCode: ${error.code.name}\n${mapped.details}',
    );
  }

  /// Stops a [extract] still running for [url].
  Future<void> cancelExtraction(String url) => _engine.cancelExtraction(url.trim());

  /// Starts a single download using an id obtained from [newDownloadId].
  ///
  /// Converts the selected [FormatCandidate] into one final yt-dlp format
  /// expression: what Fetchy shows the user is what gets requested.
  ///
  /// - [FormatSourceKind.combined] / [FormatSourceKind.audioOnly]: the
  ///   exact selected format id, unchanged.
  /// - [FormatSourceKind.merge]: the exact selected video format id, paired
  ///   with yt-dlp's own "bestaudio" resolution rather than
  ///   [FormatSelector]'s specific audio pick — yt-dlp is best placed to
  ///   choose an audio track that is actually mergeable with this video
  ///   format, and merging is now yt-dlp's own responsibility, not ours.
  /// - [FormatSourceKind.videoOnly]: rejected — no audio to pair with, so
  ///   publishing would produce a silent video.
  /// [playlistIndex] is the 1-based position of the entry that was actually
  /// previewed, when the extraction returned several. It is passed straight
  /// through so the download targets that one entry instead of re-resolving
  /// the URL and matching every entry it finds. Null for ordinary
  /// single-video URLs, and then nothing about the invocation changes.
  Future<DownloadStartResult> startDownload({
    required String downloadId,
    required String url,
    required FormatCandidate candidate,
    DownloadOptions? downloadOptions,
    int? playlistIndex,
    String? title,
    String? extractionToken,
  }) async {
    // The safety rule stays in force everywhere except one explicit path:
    // the Advanced "Include audio: OFF" toggle, which only ever reaches
    // here paired with a user-picked video-only format from
    // MediaSelectionCatalog.advancedVideoOnlyEntries. Every other caller —
    // Quick Fetch included — never sets includeAudio to false, so this
    // bypass is inert for them and the rejection below still applies.
    final bool explicitlyAllowedSilentVideo =
        candidate.kind == FormatSourceKind.videoOnly &&
        downloadOptions?.video?.includeAudio == false;

    if (candidate.kind == FormatSourceKind.videoOnly &&
        !explicitlyAllowedSilentVideo) {
      return const DownloadRejected(
        EngineErrorCode.mergeNotSupported,
        'This quality has no matching audio track available to combine '
        'it with. Pick a different quality.',
      );
    }

    final String? primaryFormatId = candidate.primary.formatId;
    if (primaryFormatId == null || primaryFormatId.trim().isEmpty) {
      return const DownloadRejected(
        EngineErrorCode.downloadFailed,
        'The selected format has no usable identifier.',
      );
    }

    final String formatExpression = formatExpressionFor(candidate)!;

    // DIAGNOSTIC — remove once the 1080p merge/download path is confirmed
    // working.
    debugPrint(
      'Fetchy[download]: downloadId=$downloadId '
      'kind=${candidate.kind} '
      'primaryFormatId=$primaryFormatId '
      'formatExpression=$formatExpression',
    );

    // Read fresh every time rather than cached: the user may have changed
    // Download Location since the app started, and this is cheap local
    // SharedPreferences access, not a storage scan.
    final StorageSettings storageSettings = await StorageSettingsService.instance.load();

    try {
      await _engine.startDownload(
        downloadId: downloadId,
        url: url,
        formatId: formatExpression,
        storage: storageSettings.toChannelArgument(),
        downloadOptions: downloadOptions?.toChannelArgument(),
        playlistIndex: playlistIndex,
        title: title,
        extractionToken: extractionToken,
      );
      // Remembered for a Continue of this same job, and nowhere else. See
      // [_extractionTokens].
      if (extractionToken != null && extractionToken.isNotEmpty) {
        _rememberExtractionToken(downloadId, extractionToken);
      }
      return DownloadAccepted(downloadId);
    } on EngineException catch (error) {
      _logRejected(title, error);
      return DownloadRejected(error.code, error.message);
    }
  }

  void _logRejected(String? title, EngineException error) {
    AppLog.instance.error(
      LogSource.download,
      "Download couldn't start${title == null ? '' : ': $title'}",
      details: 'Code: ${error.code.name}\n${error.message}',
    );
  }

  /// Continues an interrupted job from the partial data still in its
  /// workspace.
  ///
  /// Runs the *saved* request rather than rebuilding one: no extraction, no
  /// format re-selection, no second id. The only thing read fresh is the
  /// Download Location, because the finished file must land wherever the user
  /// wants it *now* — it plays no part in the transfer itself.
  Future<DownloadStartResult> resumeDownload({
    required String downloadId,
    required DownloadResumeRequest request,
    String? title,
    String? selectionKey,
  }) async {
    final StorageSettings storageSettings =
        await StorageSettingsService.instance.load();

    try {
      await _engine.startDownload(
        downloadId: downloadId,
        url: request.url,
        formatId: request.formatId,
        storage: storageSettings.toChannelArgument(),
        downloadOptions: request.options,
        playlistIndex: request.playlistIndex,
        title: title,
        resume: true,
        // The selection this job already owns, so its claim is restored
        // before it runs — after a restart there is none until this.
        selectionKey: selectionKey,
        // Offered, not assumed. The native cache is itself in-memory and
        // process-scoped, and it still applies to a resume every rule it
        // applies to a fresh download: a changed URL, a dict over an hour
        // old, or signed media URLs within ten minutes of expiring all miss,
        // and the resume then extracts from the URL exactly as it did before.
        // What it saves, when it does hit, is one full extraction before the
        // first resumed byte.
        extractionToken: _extractionTokens[downloadId],
      );
      return DownloadAccepted(downloadId);
    } on EngineException catch (error) {
      _logRejected(title, error);
      return DownloadRejected(error.code, error.message);
    }
  }

  Future<bool> cancelDownload(String downloadId) {
    return _engine.cancelDownload(downloadId);
  }

  /// Extraction handles for downloads started in this process, by job id.
  ///
  /// Kept here, outside the job record, on purpose. The token indexes an
  /// in-memory native cache that dies with the process, so persisting it would
  /// save a value that can never be valid again — and
  /// `download_request_reuse_test.dart` asserts that it never reaches storage,
  /// because two otherwise identical jobs must persist identically whether or
  /// not a reusable extraction happened to exist.
  ///
  /// This table has exactly the native cache's lifetime, which is what makes
  /// it the right place: when it is empty, so is the cache, and Continue
  /// extracts from the URL as it always did. Bounded, and an entry is dropped
  /// once its job can no longer be continued.
  final Map<String, String> _extractionTokens = <String, String>{};

  void _rememberExtractionToken(String downloadId, String token) {
    _extractionTokens[downloadId] = token;
    if (_extractionTokens.length > _maxRememberedTokens) {
      _extractionTokens.remove(_extractionTokens.keys.first);
    }
  }

  /// Called when a job is discarded, so its handle does not outlive it.
  void forgetExtractionToken(String downloadId) =>
      _extractionTokens.remove(downloadId);

  static const int _maxRememberedTokens = 8;

  /// Stops the running process for one download without touching its partial
  /// data. False when there was nothing to stop.
  Future<bool> pauseDownload(String downloadId) =>
      _engine.pauseDownload(downloadId);

  /// Claims one download selection across the whole process. Null means the
  /// claim was granted; otherwise it is the id that already owns it.
  Future<({String? owner, String? displaced})> claimSelection({
    required String selectionKey,
    required String downloadId,
    bool confirmed = false,
  }) => _engine.claimSelection(
    selectionKey: selectionKey,
    downloadId: downloadId,
    confirmed: confirmed,
  );

  /// Gives up the selection a download claimed.
  Future<void> releaseSelection(String downloadId) =>
      _engine.releaseSelection(downloadId);

  /// Continue requests arriving from notification actions.
  Stream<String> get resumeRequests => _engine.resumeRequests;

  Future<Set<String>> activeDownloadIds() => _engine.activeDownloadIds();

  Future<void> discardDownload(String downloadId) =>
      _engine.discardDownload(downloadId);

  /// Reclaims partial-download workspaces no job claims. [knownJobIds] must be
  /// every persisted job id, so nothing that still has a record is considered.
  Future<int> pruneOrphanWorkspaces(List<String> knownJobIds) =>
      _engine.pruneOrphanWorkspaces(knownJobIds);

  Future<List<DownloadEvent>> takeDownloadOutcomes(List<String> downloadIds) =>
      _engine.takeDownloadOutcomes(downloadIds);

  Future<void> reportInterrupted({
    required String downloadId,
    String? title,
    required bool resumable,
  }) => _engine.reportInterrupted(
    downloadId: downloadId,
    title: title,
    resumable: resumable,
  );
}


/// The yt-dlp format expression [candidate] is downloaded with, or null when
/// it has no usable format id.
///
/// Shared between starting a download and recording how to resume it, so a
/// saved resume request can never name a different stream than the one whose
/// partial is sitting on disk.
///
/// A merge asks for the best audio of the kind the candidate was paired with
/// (`bestaudio[ext=m4a]` for an MP4), which is what makes the merged file the
/// container the app showed. yt-dlp still picks the specific track, so it
/// stays mergeable; and if no such track exists any more by the time it runs,
/// the expression falls back to any audio rather than failing.
String? formatExpressionFor(FormatCandidate candidate) {
  final String? primaryFormatId = candidate.primary.formatId?.trim();
  if (primaryFormatId == null || primaryFormatId.isEmpty) return null;
  if (candidate.kind != FormatSourceKind.merge) return primaryFormatId;

  final String? audioExtension = candidate.audio?.extension?.trim().toLowerCase();
  if (audioExtension != null && RegExp(r'^[a-z0-9]+$').hasMatch(audioExtension)) {
    return '$primaryFormatId+bestaudio[ext=$audioExtension]'
        '/$primaryFormatId+bestaudio/best';
  }
  return '$primaryFormatId+bestaudio/best';
}
