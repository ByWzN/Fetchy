import 'package:flutter/material.dart';

import '../../../app/theme/app_dimens.dart';
import '../../../app/widgets/fetchy_buttons.dart';
import '../../../app/widgets/fetchy_progress.dart';
import '../../../app/widgets/fetchy_surface.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../history/format_helpers.dart';
import '../../media/presentation/widgets/media_thumbnail.dart';
import '../download_job.dart';
import '../download_job_store.dart';

/// Shows what Fetchy is downloading, wherever it was started from.
///
/// Reads [DownloadJobStore] rather than any screen's own state, which is the
/// whole point: a download begun in the compact share panel appears here too,
/// live, because the job never belonged to the panel. Jobs a previous process
/// was killed mid-way through appear as interrupted rather than not at all.
///
/// Renders nothing when there is nothing to say, so Home is unchanged in the
/// ordinary case. Completed, failed and cancelled jobs are deliberately absent
/// — History is where a finished download belongs, and a stale card on Home
/// would only be clutter.
class ActiveDownloadsSection extends StatelessWidget {
  const ActiveDownloadsSection({
    super.key,
    required this.onStartOver,
  });

  /// Re-runs a job from scratch through the normal path: the URL goes back
  /// into the Home field and the ordinary Fetch runs. Restarting is not a
  /// second downloader — it is the same journey the user took the first time.
  final void Function(DownloadJob job) onStartOver;

  @override
  Widget build(BuildContext context) {
    final AppLocalizations strings = AppLocalizations.of(context);

    return ValueListenableBuilder<List<DownloadJob>>(
      valueListenable: DownloadJobStore.instance.jobs,
      builder: (BuildContext context, List<DownloadJob> jobs, _) {
        final List<DownloadJob> shown = jobs
            .where(
              (DownloadJob j) => j.state.isActive || j.state.isRecoverable,
            )
            .toList();

        if (shown.isEmpty) return const SizedBox.shrink();

        final int active =
            shown.where((DownloadJob j) => j.state.isActive).length;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            FetchySectionHeader(
              title: active > 0
                  ? strings.downloadsActiveTitle(active)
                  : strings.downloadsInterruptedTitle,
            ),
            for (final DownloadJob job in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: _JobCard(
                  job: job,
                  strings: strings,
                  onStartOver: onStartOver,
                ),
              ),
            const SizedBox(height: AppSpacing.md),
          ],
        );
      },
    );
  }
}

class _JobCard extends StatelessWidget {
  const _JobCard({
    required this.job,
    required this.strings,
    required this.onStartOver,
  });

  final DownloadJob job;
  final AppLocalizations strings;
  final void Function(DownloadJob job) onStartOver;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;

    return FetchyCard(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          // The picture the preview already loaded — same URL, so the image
          // cache serves it and no second request is made. Audio without one
          // falls back to the media-type glyph.
          MediaThumbnail(
            url: job.thumbnailUrl,
            isAudio: job.mediaType == 'audio',
            size: 48,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  job.title.isEmpty ? strings.appName : job.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (job.qualityLabel != null) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    job.qualityLabel!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.md),
                if (job.state.isRecoverable)
                  _RecoveryBody(
                    job: job,
                    strings: strings,
                    onStartOver: onStartOver,
                  )
                else
                  _ProgressBody(job: job, strings: strings),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A job the engine is working on: queued, downloading, or being resumed.
class _ProgressBody extends StatelessWidget {
  const _ProgressBody({required this.job, required this.strings});

  final DownloadJob job;
  final AppLocalizations strings;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);

    // The engine reports a 0–1 fraction, which is also what downloadedBytes
    // assumes; the percentage exists only for display. Left indeterminate
    // while queueing or resuming, when no percentage is meaningful yet.
    final double? fraction = job.state == DownloadJobState.downloading
        ? (job.converting ? job.conversionProgress : job.progress)?.clamp(0.0, 1.0)
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        FetchyProgressBar(value: fraction),
        const SizedBox(height: AppSpacing.sm),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _statusLine(),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            // Pause only where there is a process to stop. Queued jobs have
            // not started one yet, so the button would do nothing.
            if (job.state == DownloadJobState.downloading ||
                job.state == DownloadJobState.resuming) ...<Widget>[
              FetchyTonalButton(
                label: strings.downloadPause,
                expand: false,
                height: 38,
                onPressed: () => DownloadJobStore.instance.pause(job.id),
              ),
              const SizedBox(width: AppSpacing.sm),
            ],
            FetchyTonalButton(
              label: strings.commonCancel,
              expand: false,
              height: 38,
              onPressed: () => DownloadJobStore.instance.cancel(job.id),
            ),
          ],
        ),
      ],
    );
  }

  String _statusLine() {
    switch (job.state) {
      case DownloadJobState.queued:
        return strings.downloadQueued;
      case DownloadJobState.resuming:
        return strings.downloadResuming;
      // Not reachable while paused is recoverable, and stated anyway: of
      // every line this method can return, "Starting download..." is the one
      // a paused job must never show.
      case DownloadJobState.paused:
        return strings.downloadPaused;
      default:
        break;
    }

    // "Converting to MP3… • 40%": the download is done, its bytes and speed
    // no longer mean anything.
    if (job.converting) {
      return <String>[
        strings.downloadConvertingTo(job.qualityLabel ?? 'MP3'),
        if (job.conversionProgress != null) '${(job.conversionProgress! * 100).round()}%',
      ].join('  •  ');
    }

    // "Downloading • 47% • 120 MB / 260 MB • 2.8 MB/s", with each part left
    // out until it is genuinely known.
    //
    // It used to fall back to "Starting download..." whenever none of them was
    // known yet, which then stood in for the ordinary downloading state for as
    // long as the engine took to report its first byte. The state is
    // downloading; saying so without numbers is honest, and the numbers appear
    // as they arrive.
    return <String>[
      strings.downloadDownloading,
      if (job.progress != null) '${(job.progress! * 100).round()}%',
      if (transferredOf(job) != null) transferredOf(job)!,
      if ((job.speedBytesPerSecond ?? 0) > 0)
        '${formatFileSize(job.speedBytesPerSecond!)}/s',
    ].join('  •  ');
  }
}

/// A job waiting on the user: the process died under it, or a resume of it
/// did not work.
class _RecoveryBody extends StatelessWidget {
  const _RecoveryBody({
    required this.job,
    required this.strings,
    required this.onStartOver,
  });

  final DownloadJob job;
  final AppLocalizations strings;
  final void Function(DownloadJob job) onStartOver;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;

    final bool paused = job.state == DownloadJobState.paused;
    final String? transferred = transferredOf(job);

    // Everything this job had reached is still true: the bytes are on disk and
    // Continue starts from them. So the bar stays where it stopped rather than
    // being replaced by an indeterminate one, which would read as "starting".
    // Null when no progress was ever reported — no invented 0%.
    final double? lastKnown = paused ? job.progress?.clamp(0.0, 1.0) : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (paused && lastKnown != null) ...<Widget>[
          FetchyProgressBar(value: lastKnown),
          const SizedBox(height: AppSpacing.sm),
        ],
        Text(
          switch (job.state) {
            // "Paused • 47%" when there is a percentage to stand on, plain
            // "Paused" when there is not.
            DownloadJobState.paused when lastKnown != null =>
              '${strings.downloadPaused}  •  ${(lastKnown * 100).round()}%',
            DownloadJobState.paused => strings.downloadPaused,
            DownloadJobState.resumeFailed => strings.downloadResumeFailed,
            _ => strings.downloadInterrupted,
          },
          style: theme.textTheme.bodyMedium?.copyWith(
            // Pausing is a choice the user made, not something that went
            // wrong, so it is not dressed as an error.
            color: paused ? colorScheme.onSurfaceVariant : colorScheme.error,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (transferred != null) ...<Widget>[
          const SizedBox(height: 2),
          Text(
            transferred,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.md),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: <Widget>[
            // Continue appears only when the partial can genuinely be picked
            // up again — the right transport, a saved request to re-run, and
            // a resume that has not already failed. Anything less and this
            // button would quietly restart from zero, which is the lie the
            // whole resume path exists to avoid.
            if (job.canResume)
              FetchyTonalButton(
                label: strings.downloadContinue,
                icon: DownloadActionIcons.resume,
                expand: false,
                height: 42,
                emphasis: true,
                onPressed: () => DownloadJobStore.instance.resume(job.id),
              ),
            // A paused download is not a problem to be recovered from, so it
            // is not offered the recovery choices. Cancel is the one way out,
            // and it means what it always has: the partial goes too.
            if (paused)
              FetchyTonalButton(
                label: strings.commonCancel,
                expand: false,
                height: 42,
                onPressed: () => DownloadJobStore.instance.cancel(job.id),
              )
            else ...<Widget>[
              FetchyTonalButton(
                label: strings.downloadStartOver,
                icon: Icons.refresh_rounded,
                expand: false,
                height: 42,
                emphasis: !job.canResume,
                onPressed: () => onStartOver(job),
              ),
              FetchyTonalButton(
                label: strings.downloadDismiss,
                expand: false,
                height: 42,
                onPressed: () => DownloadJobStore.instance.dismiss(job.id),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// "120 MB / 260 MB", only when both halves are genuinely known.
String? transferredOf(DownloadJob job) {
  final int? done = job.downloadedBytes;
  final int? total = job.totalBytes;
  if (done == null || total == null) return null;
  return '${formatFileSize(done)} / ${formatFileSize(total)}';
}
