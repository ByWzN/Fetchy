/// One download, independent of whichever screen started it.
///
/// A job is created when the user presses Download and outlives every UI that
/// might observe it: the compact share panel, MediaPreview, Home, or nothing
/// at all. It is the record History is eventually written from, the record the
/// notification describes, and the record a later launch reads to find out
/// what happened while the app was gone.
library;

import 'dart:convert';

/// Every state a job can be in.
///
/// `resuming` and `resumeFailed` exist only because resume is now genuinely
/// implemented (see [DownloadResumeRequest]); nothing here is aspirational.
enum DownloadJobState {
  /// Accepted, not yet started by the engine.
  queued,

  downloading,

  /// Continuing an interrupted job from its surviving partial data. Distinct
  /// from [downloading] so the UI can say "Resuming…" rather than implying a
  /// fresh start, and so a resume that never produces a byte is recognisable.
  resuming,

  /// The file was published successfully. Only set once the engine reports an
  /// output location, never merely because the job started.
  completed,

  failed,
  cancelled,

  /// The user pressed Pause. The yt-dlp process really was stopped and the
  /// partial data really is on disk; this is the state Continue resumes from.
  ///
  /// Deliberately distinct from [interrupted]: both are "stopped, resumable",
  /// but one was asked for and the other was not, and the UI owes the user
  /// that difference.
  paused,

  /// The process died while this job was running — an OEM task kill, a
  /// low-memory kill, a crash. Detected when the app next asks the native
  /// registry which downloads are genuinely running and this one is not.
  interrupted,

  /// Continue was pressed and the engine could not pick the partial up again.
  /// Separate from [interrupted] so the user is told the truth — "couldn't
  /// resume" — instead of being offered the same failing button forever.
  resumeFailed;

  bool get isTerminal => !isActive;

  /// Whether this job still owns work. Used to decide what Home shows and
  /// what counts toward "already downloading".
  bool get isActive =>
      this == DownloadJobState.queued ||
      this == DownloadJobState.downloading ||
      this == DownloadJobState.resuming;

  /// Whether the job is finished for good. [interrupted] and [resumeFailed]
  /// are terminal for the *engine* but still recoverable by the user, which is
  /// why they are listed separately from this.
  bool get isFinished =>
      this == DownloadJobState.completed ||
      this == DownloadJobState.failed ||
      this == DownloadJobState.cancelled;

  /// Shown in Home's active section: either working, or waiting for the user
  /// to decide what to do about it.
  bool get isRecoverable =>
      this == DownloadJobState.paused ||
      this == DownloadJobState.interrupted ||
      this == DownloadJobState.resumeFailed;

  static DownloadJobState fromWire(String? raw) => switch (raw) {
    'queued' => DownloadJobState.queued,
    'downloading' => DownloadJobState.downloading,
    'resuming' => DownloadJobState.resuming,
    'completed' => DownloadJobState.completed,
    'failed' => DownloadJobState.failed,
    'cancelled' => DownloadJobState.cancelled,
    'paused' => DownloadJobState.paused,
    'interrupted' => DownloadJobState.interrupted,
    'resumeFailed' => DownloadJobState.resumeFailed,
    _ => DownloadJobState.interrupted,
  };
}

/// Exactly what the engine needs to run this job again without a second
/// extraction — the whole point of Continue.
///
/// This is the resolved request, not the user's selection: the format
/// expression has already been decided, so continuing cannot silently pick a
/// different stream than the one whose partial is on disk.
///
/// Deliberately carries no credentials. Cookies and session state are read
/// from the existing encrypted session store at download time, exactly as they
/// are for a fresh download; nothing authentication-related is ever written
/// here.
class DownloadResumeRequest {
  const DownloadResumeRequest({
    required this.url,
    required this.formatId,
    this.playlistIndex,
    this.options,
  });

  /// The URL the engine is actually given, which is the webpage URL when the
  /// extraction reported one — not necessarily the job's [DownloadJob.sourceUrl].
  final String url;

  /// The resolved yt-dlp format expression, e.g. `137+bestaudio/best`.
  final String formatId;

  final int? playlistIndex;

  /// The Download Options channel map, already in the shape the native side
  /// expects. Null when the user never opened the sheet.
  ///
  /// Deliberately no extraction token: that handle is process-scoped and must
  /// never reach persistent storage, which
  /// `download_request_reuse_test.dart` asserts. Continue is offered one from
  /// a process-scoped side table instead — see
  /// [DownloaderService.resumeDownload].
  final Map<String, Object?>? options;

  Map<String, Object?> toJson() => <String, Object?>{
    'url': url,
    'formatId': formatId,
    'playlistIndex': playlistIndex,
    'options': options,
  };

  static DownloadResumeRequest? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Map<String, Object?> json = raw.cast<String, Object?>();

    final String? url = json['url'] as String?;
    final String? formatId = json['formatId'] as String?;
    if (url == null || url.isEmpty || formatId == null || formatId.isEmpty) {
      return null;
    }

    final Object? options = json['options'];

    return DownloadResumeRequest(
      url: url,
      formatId: formatId,
      playlistIndex: (json['playlistIndex'] as num?)?.toInt(),
      options: options is Map ? options.cast<String, Object?>() : null,
    );
  }
}

class DownloadJob {
  DownloadJob({
    required this.id,
    required this.sourceUrl,
    required this.title,
    required this.mediaType,
    this.thumbnailUrl,
    this.qualityLabel,
    this.expectedSizeBytes,
    this.request,
    this.protocol,
    this.state = DownloadJobState.queued,
    this.progress,
    this.totalBytes,
    this.speedBytesPerSecond,
    this.outputPath,
    this.outputUri,
    this.errorCode,
    this.errorMessage,
    DateTime? startedAt,
    DateTime? updatedAt,
    this.completedAt,
  }) : startedAt = startedAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  /// The same id the engine, the workspace directory and the notification
  /// use, so every layer is talking about one thing.
  final String id;

  /// Needed to offer "start over" after an interruption, and to write
  /// History. Not a secret — it is the link the user pasted or shared. No
  /// cookie, header, or session value is ever stored on a job.
  final String sourceUrl;

  final String title;
  final String mediaType; // 'video' | 'audio'

  /// The thumbnail the extraction already reported. Stored as the URL only:
  /// the card reuses whatever the image cache already holds from the preview,
  /// so showing it costs no new request on the common path.
  final String? thumbnailUrl;

  final String? qualityLabel;

  /// What the format said the size would be, known before any byte arrives.
  final int? expectedSizeBytes;

  /// Present for any job started since resume existed. Absent for jobs
  /// persisted by an older build, which is why [canResume] checks it.
  final DownloadResumeRequest? request;

  /// yt-dlp's transport for the chosen format, which is what decides whether a
  /// partial file can be picked up again. See [resumableProtocol].
  final String? protocol;

  DownloadJobState state;
  double? progress;
  int? totalBytes;
  int? speedBytesPerSecond;

  /// Whether the download is done and its audio is being converted (MP3),
  /// and how far that has got (0–1, null when unknown). Live only, never
  /// saved: [progress] keeps the download's own progress throughout.
  bool converting = false;
  double? conversionProgress;
  String? outputPath;
  String? outputUri;
  String? errorCode;
  String? errorMessage;

  final DateTime startedAt;
  DateTime updatedAt;
  DateTime? completedAt;

  /// Bytes actually transferred, derived from the two values the engine
  /// really reports. Null unless both are known — never an estimate.
  int? get downloadedBytes {
    final double? fraction = progress;
    final int? total = totalBytes;
    if (fraction == null || total == null || total <= 0) return null;
    return (total * fraction).round().clamp(0, total);
  }

  /// Whether Continue may be offered.
  ///
  /// Every condition here is load-bearing:
  ///  - only an interrupted job has a partial worth continuing; a resume that
  ///    already failed is not offered a second identical attempt,
  ///  - without a saved [request] there is nothing to re-run without going
  ///    back through extraction, which is precisely what Continue must avoid,
  ///  - and the transport has to be one yt-dlp can genuinely pick up again.
  /// Whether Continue can genuinely pick this job's partial up again.
  ///
  /// [DownloadJobState.paused] and [DownloadJobState.interrupted] differ only
  /// in how the process stopped — on purpose or not. What a resume needs is
  /// identical in both: the workspace is intact, the saved request names the
  /// same stream, and the transport supports continuing. So both are resumable
  /// through exactly one path.
  bool get canResume =>
      (state == DownloadJobState.paused ||
          state == DownloadJobState.interrupted) &&
      request != null &&
      resumableProtocol(protocol);

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'sourceUrl': sourceUrl,
    'title': title,
    'mediaType': mediaType,
    'thumbnailUrl': thumbnailUrl,
    'qualityLabel': qualityLabel,
    'expectedSizeBytes': expectedSizeBytes,
    'request': request?.toJson(),
    'protocol': protocol,
    'state': state.name,
    'progress': progress,
    'totalBytes': totalBytes,
    'speedBytesPerSecond': speedBytesPerSecond,
    'outputPath': outputPath,
    'outputUri': outputUri,
    'errorCode': errorCode,
    'errorMessage': errorMessage,
    'startedAt': startedAt.millisecondsSinceEpoch,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'completedAt': completedAt?.millisecondsSinceEpoch,
  };

  static DownloadJob? tryFromJson(Map<String, Object?> json) {
    final String? id = json['id'] as String?;
    final String? sourceUrl = json['sourceUrl'] as String?;
    if (id == null || id.isEmpty || sourceUrl == null) return null;

    DateTime? at(Object? raw) {
      final int? ms = (raw as num?)?.toInt();
      return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
    }

    return DownloadJob(
      id: id,
      sourceUrl: sourceUrl,
      title: (json['title'] as String?) ?? '',
      mediaType: (json['mediaType'] as String?) ?? 'video',
      thumbnailUrl: json['thumbnailUrl'] as String?,
      qualityLabel: json['qualityLabel'] as String?,
      expectedSizeBytes: (json['expectedSizeBytes'] as num?)?.toInt(),
      request: DownloadResumeRequest.tryFromJson(json['request']),
      protocol: json['protocol'] as String?,
      state: DownloadJobState.fromWire(json['state'] as String?),
      progress: (json['progress'] as num?)?.toDouble(),
      totalBytes: (json['totalBytes'] as num?)?.toInt(),
      speedBytesPerSecond: (json['speedBytesPerSecond'] as num?)?.toInt(),
      outputPath: json['outputPath'] as String?,
      outputUri: json['outputUri'] as String?,
      errorCode: json['errorCode'] as String?,
      errorMessage: json['errorMessage'] as String?,
      startedAt: at(json['startedAt']),
      updatedAt: at(json['updatedAt']),
      completedAt: at(json['completedAt']),
    );
  }
}

/// Whether yt-dlp can continue a partially-downloaded stream of this
/// transport, rather than silently starting it again from zero.
///
/// Resumable:
///  - `http`/`https` — a byte-range request against the existing `.part` file.
///    If the server refuses ranges yt-dlp restarts that stream itself, so the
///    worst case is a wasted continue, not a corrupt file.
///  - `m3u8_native`, `dash`/`http_dash_segments` — fragmented, and yt-dlp
///    records the fragment index in its sidecar `.ytdl` file next to the
///    `.part`. Both live in the job workspace, so the next run picks up at the
///    fragment boundary it reached.
///
/// Not resumable:
///  - `m3u8` and `ffmpeg` — handed to FFmpeg, which streams straight to the
///    output with no partial state yt-dlp can reason about.
///  - `rtmp`, `f4m`, `ism`, `websocket_frag`, and anything unrecognised —
///    either no resume support or no way to verify it, and a Continue button
///    that silently restarts from zero is exactly the lie this avoids.
///
/// A merge expression carries two streams; yt-dlp keeps a separate partial per
/// stream, so the same rule applies to each and the protocol recorded is that
/// of the primary (video) stream.
/// The opaque, process-wide name of one download selection.
///
/// Exactly the identity [DownloadJobStore] compares — the media, its type, the
/// quality label and the resolved format expression — reduced to a single short
/// string, so the native side can key a claim on it without ever being handed
/// a URL and without having to know what any of the parts mean.
///
/// ## Why all four parts, always
///
/// This has to be an *equality*: a key either matches or it does not.
/// `DownloadJobStore`'s own comparison skips the format when either side
/// lacks one, which is not an equivalence relation — "no format" would match
/// both H.264 and AV1 while those two do not match each other — so no hash
/// can express it. This is the total version of the same identity: all four
/// parts, every time, with a missing part as its own value.
///
/// The two coincide exactly where this is used. A claim is only ever made at
/// the start boundary, and there the resolved format expression is always
/// known: a selection that cannot name one produces a job with no request,
/// which `startDownload` rejects before it can run and which `canResume` can
/// never accept. The conditional case belongs to callers that ask without a
/// format — "is anything like this downloading?" — and those never key a
/// claim.
///
/// ## The hash
///
/// 64 bits, as two FNV-1a passes over the same bytes from two different offset
/// bases. FNV-1a because every step is specified — both Flutter engines must
/// derive the same key for the same selection, and Dart's own `hashCode` is
/// not stable across isolates or runs. Two 32-bit passes rather than one
/// 64-bit one so all the arithmetic stays inside a masked 32-bit range, with
/// no reliance on how a 64-bit multiply wraps.
///
/// Width matters because of what a collision would do: two *different*
/// selections sharing a key means the second is wrongly refused — a download
/// the user is entitled to, silently reported as already running. At 32 bits
/// that is around one in a million per session; 64 bits makes it not worth
/// reasoning about, and costs one more pass over a short string.
String selectionFingerprint({
  required String sourceUrl,
  required String mediaType,
  String? qualityLabel,
  String? formatId,
}) {
  // A separator that cannot occur in any of the parts, so "ab" + "c" and
  // "a" + "bc" cannot collide.
  final List<int> bytes = utf8.encode(
    <String>[
      sourceUrl,
      mediaType,
      qualityLabel ?? '',
      formatId ?? '',
    ].join('\u0000'),
  );

  final String high = _fnv1a(bytes, 0x811C9DC5);
  final String low = _fnv1a(bytes, 0x01000193);
  return '$high$low';
}

String _fnv1a(List<int> bytes, int offsetBasis) {
  int hash = offsetBasis;
  for (final int byte in bytes) {
    hash ^= byte;
    // Kept inside 32 bits; Dart ints are 64-bit and would otherwise grow.
    hash = (hash * 0x01000193) & 0xFFFFFFFF;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

bool resumableProtocol(String? protocol) {
  final String? normalized = protocol?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return false;

  return const <String>{
    'http',
    'https',
    'm3u8_native',
    'dash',
    'http_dash_segments',
  }.contains(normalized);
}
