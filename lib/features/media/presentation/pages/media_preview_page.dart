import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../app/theme/app_dimens.dart';
import '../../../../app/widgets/fetchy_buttons.dart';
import '../../../../app/widgets/fetchy_rows.dart';
import '../../../../app/widgets/fetchy_surface.dart';
import '../../../../core/diagnostics/fetch_timing.dart';
import '../../../../core/engine/downloader_engine.dart';
import '../../../../l10n/generated/app_localizations.dart';
import '../../../downloader/downloader_service.dart';
import '../../../downloader/duplicate_check_dialog.dart';
import '../../../downloader/download_job.dart';
import '../../../downloader/download_job_request.dart';
import '../../../downloader/download_job_store.dart';
import '../../../history/history_service.dart';
import '../../../downloader/extraction_error_mapper.dart';
import '../../../downloader/extraction_error_presentation.dart';
import '../../../downloader/presentation/download_status_cards.dart';
import '../../../sessions/platform_session.dart';
import '../../../sessions/presentation/pages/connected_accounts_page.dart';
import '../../../sessions/session_service.dart';
import '../../preview_choice.dart';
import '../media_preview.dart';

/// A standalone page that takes a URL and goes straight to quality selection.
///
/// This is the Quick Fetch landing screen: it deliberately skips Home, but it
/// runs the *same* pipeline — [DownloaderService.extract], the shared
/// [MediaPreview] widget, [DownloaderService.startDownload], and
/// [HistoryService]. No extraction, format, or download logic is duplicated
/// here; only the page scaffolding around them is new.
class MediaPreviewPage extends StatefulWidget {
  const MediaPreviewPage({
    super.key,
    required this.url,
    this.embedded = false,
    this.onChoiceChanged,
  });

  final String url;

  /// The quality the user picks here, each time they change it. The share
  /// panel hands it to Home (see ShareHandoffService).
  final ValueChanged<PreviewChoice>? onChoiceChanged;

  /// Renders just the content, sized to it, with no app bar of its own.
  ///
  /// Used by the compact share panel, which supplies its own header and
  /// needs the body to shrink-wrap so the panel is as tall as its content
  /// rather than the whole screen. Presentation only — extraction, options,
  /// and the download path are identical either way.
  final bool embedded;

  @override
  State<MediaPreviewPage> createState() => _MediaPreviewPageState();
}

class _MediaPreviewPageState extends State<MediaPreviewPage> {
  final DownloaderService _downloaderService = DownloaderService();
  final HistoryService _historyService = HistoryService.instance;

  StreamSubscription<DownloadEvent>? _downloadSubscription;

  bool _isExtracting = true;
  ExtractionResult? _result;

  /// Mirrors HomePage's generic slow-fetch message — fires 6s into an
  /// extraction that's still running, for any site. Cancelled and nulled
  /// out the moment extraction ends or a new one begins.
  Timer? _slowFetchTimer;
  bool _showSlowFetchMessage = false;

  String? _activeDownloadId;
  DownloadEvent? _downloadEvent;
  String? _downloadRejection;
  DownloadSelection? _activeSelection;

  List<PlatformSession> _sessions = const <PlatformSession>[];

  /// Anchors the download section so the compact share panel can bring it
  /// into view when it first appears. Unused in the full-screen flow, where
  /// there is room for it already.
  final GlobalKey _downloadSectionKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _historyService.load();
    _downloadSubscription = _downloaderService.downloadEvents.listen(
      _onDownloadEvent,
    );
    _loadSessions();
    _extract();
  }

  Future<void> _loadSessions() async {
    final List<PlatformSession> sessions = await SessionService.instance
        .listSessions();
    if (!mounted) return;
    setState(() => _sessions = sessions);
  }

  bool _hasSessionFor(String? platformDisplayName) {
    final SessionPlatform? platform = SessionPlatformInfo.fromDisplayName(
      platformDisplayName,
    );
    if (platform == null) return false;
    return _sessions.any(
      (PlatformSession s) => s.platform == platform && s.isConnected,
    );
  }

  Future<void> _openConnectedAccounts(SessionPlatform platform) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => const ConnectedAccountsPage(),
      ),
    );
    await _loadSessions();
  }

  @override
  void dispose() {
    _slowFetchTimer?.cancel();
    _downloadSubscription?.cancel();
    super.dispose();
  }

  Future<void> _extract() async {
    // TIMING — temporary diagnostic instrumentation for the Fetch-latency
    // investigation; mirrors HomePage._onFetchPressed so Quick Fetch's
    // landing extraction is just as measurable. See
    // core/diagnostics/fetch_timing.dart. "FETCH_CLICK" here means
    // "extraction initiated" — Quick Fetch has no separate button tap of
    // its own, extraction starts as soon as this page opens.
    final FetchTiming timing = FetchTiming.start();
    final String? platform = ExtractionErrorMapper.platformForUrl(widget.url);
    timing.checkpoint('FETCH_CLICK', extra: platform == null ? null : 'platform=$platform');
    timing.checkpoint('FETCH_INPUT_VALIDATED');

    // A repeat extraction must never let a previous request's timer
    // surface its message against this new one.
    _slowFetchTimer?.cancel();

    setState(() {
      _isExtracting = true;
      _result = null;
      _showSlowFetchMessage = false;
    });

    // Purely informational UX — reuses this same extraction's own
    // lifecycle rather than a second fetch state system. Applies to any
    // site: only after 6s of this exact request still being in flight,
    // and only if it hasn't already finished.
    _slowFetchTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _isExtracting) {
        setState(() => _showSlowFetchMessage = true);
      }
    });

    final int clickToRequestMs = timing.mark();
    final ExtractionResult result = await _downloaderService.extract(
      widget.url,
      timing: timing,
    );
    final int roundTripMs = timing.mark() - clickToRequestMs;
    timing.checkpoint('ENGINE_RESPONSE_RECEIVED', extra: 'success=${result is ExtractionSuccess}');

    _slowFetchTimer?.cancel();
    _slowFetchTimer = null;

    if (!mounted) return;

    final int beforeSetStateMs = timing.mark();
    setState(() {
      _isExtracting = false;
      _result = result;
      _showSlowFetchMessage = false;
    });
    timing.checkpoint('MEDIA_PREVIEW_BUILD_SCHEDULED');

    WidgetsBinding.instance.addPostFrameCallback((_) {
      timing.checkpoint('MEDIA_PREVIEW_SHOWN');
      final int responseToShownMs = timing.mark() - beforeSetStateMs;

      if (result is ExtractionSuccess) {
        timing.summary(
          success: true,
          platform: platform,
          clickToNativeRequestMs: clickToRequestMs,
          nativeRoundTripMs: roundTripMs,
          responseToPreviewShownMs: responseToShownMs,
        );
      } else if (result is ExtractionFailure) {
        timing.summary(
          success: false,
          platform: platform,
          clickToNativeRequestMs: clickToRequestMs,
          nativeRoundTripMs: roundTripMs,
          failedStage: 'METADATA_EXTRACTION',
          errorCategory: result.code.name,
        );
      }
    });
  }

  Future<void> _onDownloadRequested(DownloadSelection selection) async {
    if (_activeDownloadId != null) return;

    final DuplicateAction? duplicateAction =
        await DuplicateCheckHelper.checkAndPrompt(
          context: context,
          selection: selection,
          historyService: _historyService,
        );

    if (duplicateAction == DuplicateAction.cancel ||
        duplicateAction == DuplicateAction.open) {
      return;
    }

    final String downloadId = _downloaderService.newDownloadId();

    // Registered centrally before the engine is touched, so the job exists
    // independently of this screen from the very first moment. Whatever
    // happens to this widget afterwards — closed panel, killed process — the
    // job is still known, still shown, and still written to History.
    final DownloadJob job = jobFromSelection(
      id: downloadId,
      selection: selection,
    );

    // One boundary decides whether this selection is free, already running,
    // or waiting to be continued — and registers it if it is free, without
    // yielding in between. A second job for the same media and selection
    // cannot be created here.
    final ({bool claimed, DownloadJob? existing, bool resumable}) claim =
        await DownloadJobStore.instance.claimSelection(
      job,
      formatId: formatExpressionFor(selection.candidate),
    );

    if (!claim.claimed) {
      final DownloadJob? existing = claim.existing;
      if (claim.resumable && existing != null) {
        // Paused or interrupted: the partial on disk belongs to this exact
        // selection, so this continues that job — same id, same workspace,
        // same notification — instead of starting a second one.
        _revealDownloadSection();
        await DownloadJobStore.instance.resume(existing.id);
        return;
      }

      // Already running, most often started from the share panel, which this
      // screen cannot see any other way.
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context).downloadAlreadyRunning),
          ),
        );
      }
      return;
    }

    _revealDownloadSection();

    setState(() {
      _activeDownloadId = downloadId;
      _activeSelection = selection;
      _downloadEvent = null;
      _downloadRejection = null;
    });

    final DownloadStartResult start = await startDownloadForSelection(
      _downloaderService,
      downloadId: downloadId,
      selection: selection,
    );

    if (!mounted) return;

    if (start is DownloadRejected) {
      setState(() {
        _activeDownloadId = null;
        _downloadRejection = start.message;
      });
    }
  }

  /// Gently brings the download progress card into view in the compact share
  /// panel, where it appears below the fold and would otherwise go unnoticed.
  ///
  /// Called once, from the Download tap — never from a progress event, so it
  /// cannot fight the user's own scrolling as the download runs. Deferred to
  /// after the frame that first builds the card, since there is nothing to
  /// scroll to before that.
  ///
  /// `showOnScreen` scrolls the minimum distance needed and does nothing at
  /// all when the card is already visible, so this never jumps to the bottom
  /// and never moves a panel that does not need moving.
  void _revealDownloadSection() {
    if (!widget.embedded) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;

      final BuildContext? anchor = _downloadSectionKey.currentContext;
      final RenderObject? target = anchor?.findRenderObject();
      if (target == null || !target.attached) return;

      target.showOnScreen(
        duration: AppMotion.medium,
        curve: AppMotion.emphasized,
      );
    });
  }

  Future<void> _onCancelPressed() async {
    final String? id = _activeDownloadId;
    if (id == null) return;
    await _downloaderService.cancelDownload(id);
  }

  void _onDownloadEvent(DownloadEvent event) {
    if (!mounted) return;
    if (event.downloadId != _activeDownloadId) return;

    setState(() {
      _downloadEvent = event;
      // A pause hands this download over to the active downloads section,
      // which owns every stopped-but-resumable state and offers Continue.
      // Releasing it here is what stops this screen from holding a download
      // it is no longer showing — the state that left the one-off card
      // rendering "Starting download..." over a paused job.
      if (event.isTerminal || event.status == DownloadStatus.paused) {
        _activeDownloadId = null;
      }
    });

  }


  @override
  Widget build(BuildContext context) {
    final AppLocalizations strings = AppLocalizations.of(context);

    final List<Widget> downloadSection = widget.embedded
        ? _buildDownloadSection(strings)
        : const <Widget>[];

    final Widget content = ListView(
      // Embedded, the list is only as tall as what it holds, so the panel
      // around it can be too; it still scrolls once it hits the panel's cap.
      shrinkWrap: widget.embedded,
      physics: widget.embedded ? const ClampingScrollPhysics() : null,
      padding: EdgeInsets.fromLTRB(
        AppSpacing.page,
        AppSpacing.md,
        AppSpacing.page,
        widget.embedded ? AppSpacing.lg : AppSpacing.xxxl,
      ),
      children: <Widget>[
        ..._buildSlowFetchMessage(strings),
        ..._buildResultSection(strings),
        // The full-screen flow keeps the section exactly as it was; only the
        // compact panel wraps it, so it has something to scroll to.
        if (!widget.embedded)
          ..._buildDownloadSection(strings)
        else if (downloadSection.isNotEmpty)
          KeyedSubtree(
            key: _downloadSectionKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: downloadSection,
            ),
          ),
      ],
    );

    if (widget.embedded) return content;

    return FetchyScaffold(title: strings.appName, body: content);
  }

  /// Purely reassuring, never an error — some sites genuinely take longer
  /// to extract than others. Mirrors HomePage's identical message.
  List<Widget> _buildSlowFetchMessage(AppLocalizations strings) {
    if (!_showSlowFetchMessage) return const <Widget>[];

    return <Widget>[
      FetchyBanner(message: strings.homeSlowFetchMessage),
      const SizedBox(height: AppSpacing.md),
    ];
  }

  List<Widget> _buildResultSection(AppLocalizations strings) {
    if (_isExtracting) {
      return <Widget>[_ExtractingCard(message: strings.fetching)];
    }

    final ExtractionResult? result = _result;
    if (result == null) return const <Widget>[];

    if (result is ExtractionFailure) {
      final String? platform = ExtractionErrorMapper.platformForUrl(widget.url);
      final MappedExtractionError mapped = ExtractionErrorMapper.map(
        result.message,
        platform: platform,
        hasSession: _hasSessionFor(platform),
      );
      return <Widget>[
        DownloadMessageCard(
          title: strings.fetchFailed,
          message: extractionMessageFor(mapped, strings, platform: platform),
          isError: true,
          errorDetails: mapped,
          platform: platform,
          onRetry: _extract,
          onConnectAccount: _openConnectedAccounts,
        ),
        const SizedBox(height: AppSpacing.md),
        FetchyTonalButton(
          label: strings.commonTryAgain,
          icon: Icons.refresh_rounded,
          emphasis: true,
          onPressed: _extract,
        ),
      ];
    }

    if (result is ExtractionSuccess) {
      return <Widget>[
        MediaPreview(
          key: ValueKey<String>(result.mediaInfo.sourceUrl),
          mediaInfo: result.mediaInfo,
          onDownloadRequested: _onDownloadRequested,
          isDownloading: _activeDownloadId != null,
          onChoiceChanged: widget.onChoiceChanged,
        ),
      ];
    }

    return const <Widget>[];
  }

  List<Widget> _buildDownloadSection(AppLocalizations strings) {
    final String? rejection = _downloadRejection;
    if (rejection != null) {
      return <Widget>[
        const SizedBox(height: AppSpacing.md),
        DownloadMessageCard(
          title: strings.downloadFailed,
          message: rejection,
          isError: true,
        ),
      ];
    }

    final DownloadEvent? event = _downloadEvent;
    final DownloadSelection? selection = _activeSelection;

    if (event == null) {
      if (_activeDownloadId == null) return const <Widget>[];
      return <Widget>[
        const SizedBox(height: AppSpacing.md),
        DownloadProgressCard(
          strings: strings,
          event: null,
          selection: selection,
          onCancel: _onCancelPressed,
        ),
      ];
    }

    switch (event.status) {
      case DownloadStatus.started:
      case DownloadStatus.running:
      case DownloadStatus.converting:
        return <Widget>[
          const SizedBox(height: AppSpacing.md),
          DownloadProgressCard(
            strings: strings,
            event: event,
            selection: selection,
            onCancel: _onCancelPressed,
          ),
        ];

      case DownloadStatus.paused:
        // Nothing inline. A paused download belongs to the active downloads
        // section, which is where Continue lives — a second card here would
        // mean two places offering to continue the same job.
        return const <Widget>[];

      case DownloadStatus.merging:
        return <Widget>[
          const SizedBox(height: AppSpacing.md),
          DownloadMergingCard(strings: strings),
        ];

      case DownloadStatus.completed:
        return <Widget>[
          const SizedBox(height: AppSpacing.md),
          DownloadCompletedCard(event: event, selection: selection),
        ];

      case DownloadStatus.canceled:
        return <Widget>[
          const SizedBox(height: AppSpacing.md),
          DownloadMessageCard(
            title: strings.downloadCanceled,
            message: '',
            isError: false,
          ),
        ];

      case DownloadStatus.failed:
        final String? platform = ExtractionErrorMapper.platformForUrl(widget.url);
        final MappedExtractionError mapped = ExtractionErrorMapper.map(
          event.errorMessage,
          platform: platform,
          hasSession: _hasSessionFor(platform),
        );
        return <Widget>[
          const SizedBox(height: AppSpacing.md),
          DownloadMessageCard(
            title: strings.downloadFailed,
            message: extractionMessageFor(mapped, strings, platform: platform),
            isError: true,
            errorDetails: mapped,
            platform: platform,
            onConnectAccount: _openConnectedAccounts,
          ),
        ];
    }
  }
}

/// The single extraction-in-progress state for this page.
class _ExtractingCard extends StatelessWidget {
  const _ExtractingCard({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);

    return FetchyCard(
      child: Row(
        children: <Widget>[
          // Sized to sit alongside the label as an equal, not as an
          // afterthought — this is the only thing happening on the screen
          // while an extraction runs.
          const SizedBox(
            width: 34,
            height: 34,
            child: CircularProgressIndicator(strokeWidth: 3.2),
          ),
          const SizedBox(width: AppSpacing.lg),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
