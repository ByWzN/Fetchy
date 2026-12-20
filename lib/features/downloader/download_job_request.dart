import '../media/presentation/media_preview.dart';
import 'download_job.dart';
import 'download_job_store.dart';
import 'downloader_service.dart';

/// Builds the job record for a selection the user has just committed to.
///
/// Kept in one place on purpose, for two reasons.
///
/// Media type and quality label are not only display text: they are two thirds
/// of a job's identity in [DownloadJobStore.activeDuplicateOf]. Deriving them
/// differently in Home and in the share panel would make the same download
/// look like two different ones, which is precisely the duplicate this is
/// meant to catch.
///
/// And the resume request recorded here must describe exactly what
/// [DownloaderService.startDownload] is about to run — same URL, same resolved
/// format expression, same options — or Continue would resume a different
/// stream than the partial on disk belongs to.
DownloadJob jobFromSelection({
  required String id,
  required DownloadSelection selection,
}) {
  final String? formatId = formatExpressionFor(selection.candidate);

  return DownloadJob(
    id: id,
    sourceUrl: selection.mediaInfo.sourceUrl,
    title: selection.effectiveTitle,
    mediaType: selection.isAudioOnly ? 'audio' : 'video',
    thumbnailUrl: selection.mediaInfo.thumbnailUrl,
    qualityLabel: selection.isAudioOnly
        ? selection.audioOutput?.label
        : (selection.candidate.height != null
              ? '${selection.candidate.height}p'
              : null),
    expectedSizeBytes: selection.candidate.filesize,
    // The transport of the stream that will actually be fetched, which is
    // what decides whether this job can ever be continued.
    protocol: selection.candidate.primary.protocol,
    // Null only when the selection has no usable format id, in which case
    // startDownload rejects it anyway and the job never runs.
    request: formatId == null
        ? null
        : DownloadResumeRequest(
            // The same URL startDownload is given: the webpage URL when the
            // extraction reported one, otherwise the source link.
            url: selection.mediaInfo.webpageUrl ?? selection.mediaInfo.sourceUrl,
            formatId: formatId,
            playlistIndex: selection.mediaInfo.playlistIndex,
            // Including a conversion, so Continue converts too.
            options: selection.requestOptions?.toChannelArgument(),
          ),
  );
}

/// The job that owns this selection, in any state that still matters.
///
/// Thin on purpose: it exists so that every screen asks the question the same
/// way, through [jobFromSelection]'s identity and the store's own comparison,
/// rather than assembling the parts itself.
DownloadJob? jobForSelection(DownloadSelection selection) {
  final DownloadJob probe = jobFromSelection(id: '_probe', selection: selection);
  return DownloadJobStore.instance.jobForSelection(
    sourceUrl: probe.sourceUrl,
    mediaType: probe.mediaType,
    qualityLabel: probe.qualityLabel,
    formatId: formatExpressionFor(selection.candidate),
  );
}

/// Starts the download for a selection the user has just committed to.
///
/// The single place a selection becomes an engine request, used by Home and by
/// MediaPreviewPage — and through MediaPreviewPage by the share panel and the
/// clipboard flow — so every entry point sends the same request.
///
/// Everything the user chose travels exactly as before: the candidate (and
/// with it the resolved format expression, including merges and the
/// no-audio case), every Download Options value, the previewed playlist entry
/// and the display title. The one addition is [MediaInfo.extractionToken],
/// which lets native reuse the preview's extraction; it changes where yt-dlp
/// starts from, never what it downloads.
Future<DownloadStartResult> startDownloadForSelection(
  DownloaderService service, {
  required String downloadId,
  required DownloadSelection selection,
}) {
  return service.startDownload(
    downloadId: downloadId,
    url: selection.mediaInfo.webpageUrl ?? selection.mediaInfo.sourceUrl,
    candidate: selection.candidate,
    downloadOptions: selection.requestOptions,
    // Download exactly the entry that was previewed, for URLs that resolved
    // to several.
    playlistIndex: selection.mediaInfo.playlistIndex,
    title: selection.effectiveTitle,
    extractionToken: selection.mediaInfo.extractionToken,
  );
}
