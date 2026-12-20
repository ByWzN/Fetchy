import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../features/media/media_info.dart';
import '../diagnostics/app_log.dart';
import '../diagnostics/fetch_timing.dart';
import '../platform/platform_channels.dart';

enum EngineErrorCode {
  engineUnavailable,
  unsupportedUrl,
  network,
  jsRuntimeRequired,
  botProtection,
  extractionFailed,
  mergeNotSupported,
  downloadFailed,
  storagePublishFailed,
  videoDownloadFailed,
  audioDownloadFailed,
  ffmpegUnavailable,
  mergeFailed,
  outputMissing,

  /// The extraction was stopped on request — see
  /// [DownloaderEngine.cancelExtraction]. Not a failure.
  extractionCanceled,
  unknown,
}

/// The process-wide claim gate could not be reached.
///
/// Deliberately distinct from a refusal: a refusal means another download owns
/// the selection, while this means the question could not be asked at all. The
/// store turns it into "not claimed", so no download starts on a guess.
class ClaimUnavailable implements Exception {
  const ClaimUnavailable();

  @override
  String toString() => 'ClaimUnavailable: the download claim gate is unreachable';
}

class EngineException implements Exception {
  const EngineException(this.code, this.message);

  final EngineErrorCode code;
  final String message;

  @override
  String toString() => 'EngineException(${code.name}): $message';
}

/// Attempts and spacing for reaching the claim gate. Three tries over ~200ms
/// covers a channel that is still being installed without being noticeable.
const int _claimAttempts = 3;
const Duration _claimRetryDelay = Duration(milliseconds: 80);

enum DownloadStatus {
  started,
  running,
  merging,

  /// The download finished and the audio is being converted (MP3).
  /// [DownloadEvent.progress] is then the conversion's own progress, or null
  /// when it cannot be worked out.
  converting,
  completed,
  failed,
  canceled,

  /// The user stopped the download and its partial data was kept. Not a
  /// terminal status: the same job is expected to continue.
  paused,
}

class DownloadEvent {
  const DownloadEvent({
    required this.downloadId,
    required this.status,
    this.progress,
    this.etaSeconds,
    this.totalBytes,
    this.speedBytesPerSecond,
    this.outputPath,
    this.outputUri,
    this.errorCode,
    this.errorMessage,
    this.warningMessage,
  });

  final String downloadId;
  final DownloadStatus status;

  /// 0.0–1.0, or null when unknown. During [DownloadStatus.merging] this is
  /// always null — FFmpeg statistics are not wired to the UI yet, so no
  /// percentage is invented for that phase.
  final double? progress;

  final int? etaSeconds;

  /// Total size of the stream currently being transferred, as reported by
  /// yt-dlp itself. Null when yt-dlp did not report one (some fragmented
  /// streams), in which case no total is shown rather than a guess.
  final int? totalBytes;

  /// Current transfer rate reported by yt-dlp, in bytes per second. Null
  /// while yt-dlp has not printed a rate yet.
  final int? speedBytesPerSecond;

  /// Bytes transferred so far, derived from the two real reported values
  /// (percentage x total). Null unless both are known.
  int? get downloadedBytes {
    final double? fraction = progress;
    final int? total = totalBytes;
    if (fraction == null || total == null || total <= 0) return null;
    return (total * fraction).round().clamp(0, total);
  }

  /// User-facing location, e.g. "Download/Fetchy/clip.mp4". Present only
  /// once the file has been published to shared storage.
  final String? outputPath;

  /// MediaStore content URI (or file:// on API < 29) for the published file.
  final String? outputUri;

  final EngineErrorCode? errorCode;
  final String? errorMessage;

  /// A soft, non-fatal note about this otherwise-successful download (e.g.
  /// "this file type does not support embedded artwork"). Never set
  /// together with [errorCode] — a warning only ever accompanies
  /// [DownloadStatus.completed].
  final String? warningMessage;

  bool get isTerminal =>
      status == DownloadStatus.completed ||
      status == DownloadStatus.failed ||
      status == DownloadStatus.canceled;

  static DownloadEvent fromMap(Map<Object?, Object?> map) {
    final double? rawProgress = (map['progress'] as num?)?.toDouble();
    final int? rawEta = (map['etaSeconds'] as num?)?.toInt();

    return DownloadEvent(
      downloadId: (map['downloadId'] as String?) ?? '',
      status: _statusFrom(map['status'] as String?),
      progress: (rawProgress == null || rawProgress < 0)
          ? null
          : (rawProgress / 100.0).clamp(0.0, 1.0),
      etaSeconds: (rawEta == null || rawEta < 0) ? null : rawEta,
      totalBytes: _positiveOrNull(map['totalBytes']),
      speedBytesPerSecond: _positiveOrNull(map['speedBytesPerSecond']),
      outputPath: map['outputPath'] as String?,
      outputUri: map['outputUri'] as String?,
      errorCode: _errorCodeFrom(map['errorCode'] as String?),
      errorMessage: map['errorMessage'] as String?,
      warningMessage: map['warningMessage'] as String?,
    );
  }

  static int? _positiveOrNull(Object? raw) {
    final int? value = (raw as num?)?.toInt();
    return (value == null || value <= 0) ? null : value;
  }

  static DownloadStatus _statusFrom(String? raw) {
    switch (raw) {
      case 'started':
        return DownloadStatus.started;
      case 'running':
        return DownloadStatus.running;
      case 'merging':
        return DownloadStatus.merging;
      case 'converting':
        return DownloadStatus.converting;
      case 'completed':
        return DownloadStatus.completed;
      case 'canceled':
        return DownloadStatus.canceled;
      case 'paused':
        return DownloadStatus.paused;
      default:
        return DownloadStatus.failed;
    }
  }

  static EngineErrorCode? _errorCodeFrom(String? raw) {
    if (raw == null) return null;
    return mapEngineErrorCode(raw);
  }
}

EngineErrorCode mapEngineErrorCode(String code) {
  switch (code) {
    case 'engine_unavailable':
      return EngineErrorCode.engineUnavailable;
    case 'unsupported_url':
    // A channel or playlist: not something Fetchy downloads as one item.
    case 'collection_link':
      return EngineErrorCode.unsupportedUrl;
    case 'extraction_timed_out':
      return EngineErrorCode.extractionFailed;
    case 'extraction_canceled':
      return EngineErrorCode.extractionCanceled;
    case 'network':
      return EngineErrorCode.network;
    case 'js_runtime_required':
      return EngineErrorCode.jsRuntimeRequired;
    case 'bot_protection':
      return EngineErrorCode.botProtection;
    case 'extraction_failed':
      return EngineErrorCode.extractionFailed;
    case 'merge_not_supported':
      return EngineErrorCode.mergeNotSupported;
    case 'download_failed':
      return EngineErrorCode.downloadFailed;
    case 'storage_publish_failed':
      return EngineErrorCode.storagePublishFailed;
    case 'video_download_failed':
      return EngineErrorCode.videoDownloadFailed;
    case 'audio_download_failed':
      return EngineErrorCode.audioDownloadFailed;
    case 'ffmpeg_unavailable':
      return EngineErrorCode.ffmpegUnavailable;
    case 'merge_failed':
      return EngineErrorCode.mergeFailed;
    case 'output_missing':
      return EngineErrorCode.outputMissing;
    default:
      return EngineErrorCode.unknown;
  }
}

abstract class DownloaderEngine {
  /// [timingRunId] is TEMPORARY diagnostic-only plumbing — see
  /// core/diagnostics/fetch_timing.dart. It only tags native's own
  /// FetchyTiming log lines so they can be correlated with this Fetch
  /// attempt's Dart-side logs; it never affects extraction itself.
  Future<MediaInfo> extract(String url, {String? timingRunId});

  /// Stops getting the media info for [url]. The [extract] call for it then
  /// ends with a cancellation, which the caller has already stopped waiting
  /// for. Does nothing if that extraction has finished.
  Future<void> cancelExtraction(String url);

  Stream<DownloadEvent> get downloadEvents;

  /// Starts a download. When [audioFormatId] is provided, the native side
  /// downloads both streams separately and merges them with FFmpeg before
  /// publishing; otherwise a single format is downloaded directly.
  ///
  /// [storage] is the current Download Location configuration (see
  /// `StorageSettings.toChannelArgument`) — it only affects where the
  /// finished file is published, never how it is extracted or downloaded.
  ///
  /// [downloadOptions] is the optional Download Options payload (see
  /// `DownloadOptions.toChannelArgument`) — null/omitted behaves exactly
  /// like a download with no options ever existed.
  Future<void> startDownload({
    required String downloadId,
    required String url,
    required String formatId,
    String? audioFormatId,
    Map<String, Object?>? storage,
    Map<String, Object?>? downloadOptions,
    int? playlistIndex,
    String? title,
    bool resume,
    String? extractionToken,
    String? selectionKey,
  });

  Future<bool> cancelDownload(String downloadId);

  /// The ids the native registry is actually running, right now.
  ///
  /// Persisted job state cannot answer this: a job left `downloading` in
  /// storage may be running in this very process (started by the share
  /// panel's engine) or may belong to a process the OS killed. Only the
  /// native side knows which.
  Future<Set<String>> activeDownloadIds();

  /// Throws away a job's partial-download workspace.
  Future<void> discardDownload(String downloadId);

  /// Replaces the stale progress notification of a job that died with the
  /// process with an honest, dismissible one.
  Future<void> reportInterrupted({
    required String downloadId,
    String? title,
    required bool resumable,
  });

  /// The terminal events recorded natively for these jobs, removed as they
  /// are returned. Empty when none of them has ended.
  Future<List<DownloadEvent>> takeDownloadOutcomes(List<String> downloadIds);

  /// Stops the running process for one download, keeping its partial data.
  ///
  /// Deliberately distinct from [cancelDownload], which also deletes the
  /// workspace. Returns false when nothing was running — the job had already
  /// finished, was already paused, or was never live — in which case nothing
  /// happened at all.
  Future<bool> pauseDownload(String downloadId);

  /// Claims [selectionKey] for [downloadId] against the whole process.
  ///
  /// [owner] is set when the claim was refused, and names the download that
  /// holds the selection. [displaced] is set when the claim was granted by
  /// taking over a claim whose grace had run out, and names what it displaced
  /// — such a grant must be checked against the shared record before it is
  /// acted on, because native cannot tell whether that claimant had already
  /// persisted a job.
  ///
  /// Asking again for a claim already held is granted, so it is safe to retry.
  /// [confirmed] claims outright, for re-asserting the claim of a job that has
  /// been read back from storage and is therefore not provisional.
  Future<({String? owner, String? displaced})> claimSelection({
    required String selectionKey,
    required String downloadId,
    bool confirmed,
  });

  /// Gives up whatever selection [downloadId] claimed. Idempotent.
  Future<void> releaseSelection(String downloadId);

  /// Download ids the user asked to continue from a notification action.
  ///
  /// Only ever a request: the engine holds no saved request of its own, so
  /// continuing is still done by the app's own resume path.
  Stream<String> get resumeRequests;

  /// Throws away partial-download workspaces that belong to no job at all.
  ///
  /// [knownJobIds] must be every persisted job id, in every state, read after
  /// the records have loaded — a workspace is only ever removed when nothing
  /// in that list claims it and nothing is running under it. Returns how many
  /// were removed, which is almost always zero.
  Future<int> pruneOrphanWorkspaces(List<String> knownJobIds);
}

class PlatformDownloaderEngine implements DownloaderEngine {
  PlatformDownloaderEngine._();

  static final PlatformDownloaderEngine instance = PlatformDownloaderEngine._();

  final StreamController<DownloadEvent> _eventsController =
      StreamController<DownloadEvent>.broadcast();

  bool _handlerInstalled = false;

  @override
  Stream<DownloadEvent> get downloadEvents {
    _ensureHandlerInstalled();
    return _eventsController.stream;
  }

  void _ensureHandlerInstalled() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    PlatformChannels.engineChannel.setMethodCallHandler(_handleNativeCall);
  }

  final StreamController<String> _resumeRequestsController =
      StreamController<String>.broadcast();

  @override
  Stream<String> get resumeRequests {
    _ensureHandlerInstalled();
    return _resumeRequestsController.stream;
  }

  Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method == PlatformChannels.onResumeRequest) {
      final Object? id = call.arguments;
      if (id is String && id.isNotEmpty && !_resumeRequestsController.isClosed) {
        _resumeRequestsController.add(id);
      }
      return;
    }

    if (call.method != PlatformChannels.onDownloadEvent) return;

    final Object? arguments = call.arguments;
    if (arguments is! Map<Object?, Object?>) return;
    if (_eventsController.isClosed) return;

    _eventsController.add(DownloadEvent.fromMap(arguments));
  }

  @override
  Future<void> cancelExtraction(String url) async {
    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.cancelExtraction,
        <String, Object?>{'url': url},
      );
    } on MissingPluginException {
      // Nothing running natively to stop.
    } on PlatformException {
      // The caller has already moved on; a failed stop only means the
      // process runs to its own end, bounded by the native time limit.
    }
  }

  @override
  Future<MediaInfo> extract(String url, {String? timingRunId}) async {
    final Stopwatch watch = Stopwatch()..start();
    try {
      final Map<Object?, Object?>? result = await PlatformChannels.engineChannel
          .invokeMapMethod<Object?, Object?>(
            PlatformChannels.extractMedia,
            <String, Object?>{
              'url': url,
              if (kFetchTimingDiagnostics && timingRunId != null)
                'timingRunId': timingRunId,
            },
          );

      if (result == null) {
        throw const EngineException(
          EngineErrorCode.extractionFailed,
          'Engine returned no data.',
        );
      }

      _logFetchTiming(url, result['timing'], watch.elapsedMilliseconds);
      return MediaInfo.fromMap(result);
    } on MissingPluginException {
      throw const EngineException(
        EngineErrorCode.engineUnavailable,
        'Native engine is not registered on this build.',
      );
    } on PlatformException catch (error) {
      throw EngineException(
        mapEngineErrorCode(error.code),
        error.message ?? 'Extraction failed.',
      );
    }
  }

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
    _ensureHandlerInstalled();

    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.startDownload,
        <String, Object?>{
          'downloadId': downloadId,
          'url': url,
          'formatId': formatId,
          'storage': storage,
          'downloadOptions': downloadOptions,
          // Omitted (null) for ordinary single-video URLs, which is what
          // keeps their command line byte-for-byte unchanged.
          'playlistIndex': playlistIndex,
          // Shown in the download notification. The media title the user is
          // already looking at — nothing sensitive crosses here.
          'title': title,
          // Continue rather than restart: the job's workspace is kept and
          // yt-dlp picks up the partial already in it.
          'resume': resume,
          // Lets native start from the preview's extraction instead of
          // extracting again. Omitted when there is none.
          'extractionToken': extractionToken,
          // The selection this download owns. On a resume, native restores
          // the claim under it before the download runs — the one step every
          // Continue goes through, wherever it was pressed.
          'selectionKey': selectionKey,
        },
      );
    } on MissingPluginException {
      throw const EngineException(
        EngineErrorCode.engineUnavailable,
        'Native engine is not registered on this build.',
      );
    } on PlatformException catch (error) {
      throw EngineException(
        mapEngineErrorCode(error.code),
        error.message ?? 'Download failed to start.',
      );
    }
  }

  @override
  Future<Set<String>> activeDownloadIds() async {
    try {
      final List<Object?>? ids = await PlatformChannels.engineChannel
          .invokeListMethod<Object?>(PlatformChannels.activeDownloadIds);
      return ids?.whereType<String>().toSet() ?? const <String>{};
    } on PlatformException {
      return const <String>{};
    } on MissingPluginException {
      // An older native side, or a test harness. Treated as "nothing is
      // running", which is the safe direction: a job is reported interrupted
      // rather than falsely shown as live.
      return const <String>{};
    }
  }

  @override
  Future<void> discardDownload(String downloadId) async {
    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.discardDownload,
        <String, Object?>{'downloadId': downloadId},
      );
    } on PlatformException {
      // Leftover bytes in app-private storage are not worth surfacing.
    } on MissingPluginException {
      // Same.
    }
  }

  @override
  Future<({String? owner, String? displaced})> claimSelection({
    required String selectionKey,
    required String downloadId,
    bool confirmed = false,
  }) async {
    // A few attempts, because the only realistic failure is asking before the
    // channel is up — a handler installed microseconds later. The delay is
    // short enough to be invisible next to the extraction that preceded it.
    for (int attempt = 0; attempt < _claimAttempts; attempt++) {
      try {
        final Map<Object?, Object?>? result = await PlatformChannels
            .engineChannel
            .invokeMapMethod<Object?, Object?>(
              PlatformChannels.claimDownloadSelection,
              <String, Object?>{
                'selectionKey': selectionKey,
                'downloadId': downloadId,
                'confirmed': confirmed,
              },
            );
        return (
          owner: result?['owner'] as String?,
          displaced: result?['displaced'] as String?,
        );
      } on PlatformException catch (error) {
        debugPrint('Fetchy[claim]: gate unavailable (${error.code})');
      } on MissingPluginException {
        debugPrint('Fetchy[claim]: gate not installed');
      }

      if (attempt < _claimAttempts - 1) {
        await Future<void>.delayed(_claimRetryDelay);
      }
    }

    // Out of attempts. Reporting this as granted is what would be dangerous:
    // both isolates would be told the selection is free and both would start
    // it, which is the exact race the gate exists to prevent — and a channel
    // fault is no reason to accept a duplicate. So the claim is refused.
    //
    // Nothing is lost by refusing. Every download goes through this same
    // channel, so a gate that cannot be reached means `startDownload` cannot
    // be reached either; this only fails earlier and more quietly. The refusal
    // is per attempt, never remembered, so pressing again once the channel is
    // up starts the download normally.
    throw const ClaimUnavailable();
  }

  @override
  Future<void> releaseSelection(String downloadId) async {
    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.releaseDownloadSelection,
        <String, Object?>{'downloadId': downloadId},
      );
    } on PlatformException {
      // Nothing to surface: the claim is in-memory and goes with the process.
    } on MissingPluginException {
      // Same.
    }
  }

  @override
  Future<bool> pauseDownload(String downloadId) async {
    try {
      final bool? paused = await PlatformChannels.engineChannel
          .invokeMethod<bool>(
            PlatformChannels.pauseDownload,
            <String, Object?>{'downloadId': downloadId},
          );
      return paused ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<int> pruneOrphanWorkspaces(List<String> knownJobIds) async {
    try {
      final int? removed = await PlatformChannels.engineChannel
          .invokeMethod<int>(
            PlatformChannels.pruneOrphanWorkspaces,
            <String, Object?>{'knownJobIds': knownJobIds},
          );
      return removed ?? 0;
    } on PlatformException {
      // Housekeeping in app-private storage: never worth surfacing, and
      // never worth retrying on a schedule.
      return 0;
    } on MissingPluginException {
      return 0;
    }
  }

  @override
  Future<void> reportInterrupted({
    required String downloadId,
    String? title,
    required bool resumable,
  }) async {
    try {
      await PlatformChannels.engineChannel.invokeMethod<void>(
        PlatformChannels.reportInterrupted,
        <String, Object?>{
          'downloadId': downloadId,
          // The media title the user chose. Never a URL.
          'title': title,
          'resumable': resumable,
        },
      );
    } on PlatformException {
      // A notification that cannot be corrected is not worth failing over;
      // the in-app state is already right.
    } on MissingPluginException {
      // Same.
    }
  }

  @override
  Future<List<DownloadEvent>> takeDownloadOutcomes(
    List<String> downloadIds,
  ) async {
    if (downloadIds.isEmpty) return const <DownloadEvent>[];
    try {
      final List<Object?>? raw = await PlatformChannels.engineChannel
          .invokeListMethod<Object?>(
            PlatformChannels.takeDownloadOutcomes,
            <String, Object?>{'downloadIds': downloadIds},
          );
      return <DownloadEvent>[
        for (final Object? entry in raw ?? const <Object?>[])
          if (entry is Map<Object?, Object?>) DownloadEvent.fromMap(entry),
      ];
    } on PlatformException {
      return const <DownloadEvent>[];
    } on MissingPluginException {
      // No record to consult: reconciliation falls back to "interrupted",
      // exactly as it behaved before outcomes were recorded.
      return const <DownloadEvent>[];
    }
  }

  @override
  Future<bool> cancelDownload(String downloadId) async {
    try {
      final bool? canceled = await PlatformChannels.engineChannel
          .invokeMethod<bool>(
            PlatformChannels.cancelDownload,
            <String, Object?>{'downloadId': downloadId},
          );
      return canceled ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// Records where a successful fetch spent its time, in the app log.
///
/// The phone may hide the engine's own timing output, so this is what tells a
/// slow fetch apart: waiting for the engine to finish starting up (which
/// includes its online update check), yt-dlp itself, or a second pass for a
/// link that first listed other pages. Only the host and durations — never
/// the link itself.
void _logFetchTiming(String url, Object? timing, int totalMs) {
  final Map<Object?, Object?> t = timing is Map ? timing : const <Object?, Object?>{};
  String seconds(Object? ms) => ms is num ? '${(ms / 1000).toStringAsFixed(1)} s' : '?';
  final String host = Uri.tryParse(url)?.host ?? 'link';
  AppLog.instance.info(
    LogSource.fetch,
    'Fetched from $host in ${seconds(totalMs)}',
    details: <String>[
      'Waiting for the engine: ${seconds(t['engineWaitMs'])}',
      'yt-dlp: ${seconds(t['extractionMs'])}'
          '${t['passes'] == 2 ? ' (2 passes: the link listed other pages first)' : ''}',
      if (t['hasCookies'] == true) 'Used a saved session',
      if (t['engineVersion'] is String) 'yt-dlp version: ${t['engineVersion']}',
    ].join('\n'),
  );
}
