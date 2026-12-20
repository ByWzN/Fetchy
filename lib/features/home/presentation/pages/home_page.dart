import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../app/theme/app_dimens.dart';
import '../../../../app/theme/fetchy_tokens.dart';
import '../../../../app/theme/fetchy_wordmark.dart';
import '../../../../app/widgets/fetchy_buttons.dart';
import '../../../../app/widgets/fetchy_rows.dart';
import '../../../../app/widgets/fetchy_surface.dart';
import '../../../../core/diagnostics/fetch_timing.dart';
import '../../../../core/engine/downloader_engine.dart';
import '../../../../core/settings/app_settings_service.dart';
import '../../../../l10n/generated/app_localizations.dart';
import '../../../../features/downloader/downloader_service.dart';
import '../../../downloader/duplicate_check_dialog.dart';
import '../../../downloader/extraction_error_mapper.dart';
import '../../../downloader/extraction_error_presentation.dart';
import '../../../downloader/presentation/active_downloads_section.dart';
import '../../../downloader/presentation/download_status_cards.dart';
import '../../../history/history_entry.dart';
import '../../../downloader/download_job.dart';
import '../../../downloader/download_job_request.dart';
import '../../../downloader/download_job_store.dart';
import '../../../history/history_service.dart';
import '../../../history/presentation/pages/history_detail_page.dart';
import '../../../history/presentation/widgets/history_list_tile.dart';
import '../../../media/presentation/media_preview.dart';
import '../../../media/preview_choice.dart';
import '../../../sessions/platform_session.dart';
import '../../../sessions/presentation/pages/connected_accounts_page.dart';
import '../../../sessions/session_service.dart';
import '../../../share/clipboard_link_service.dart';
import '../../../share/share_handoff_service.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, this.onShowRequested});

  /// Asks the shell to bring Home to the front. Called when Home takes over a
  /// link just shared to Fetchy, so its result is not left on a hidden tab.
  final VoidCallback? onShowRequested;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final TextEditingController _linkController = TextEditingController();
  final DownloaderService _downloaderService = DownloaderService();
  final HistoryService _historyService = HistoryService.instance;
  final ClipboardLinkService _clipboard = ClipboardLinkService.instance;
  final ShareHandoffService _shareHandoff = ShareHandoffService.instance;

  /// One foreground check at a time: the first frame and a resume can land
  /// together, and the share handoff and the clipboard must not both fill
  /// the field.
  bool _foregroundCheckRunning = false;

  /// The link whose Fetch was taken over from the share panel. That Fetch is
  /// attached to the share's own extraction, so cancelling it here must only
  /// stop waiting, never stop the extraction the panel may still be showing.
  String? _handoffUrl;

  /// Set by [_takeShareHandoff] for the one Fetch it starts.
  bool _nextFetchIsHandoff = false;

  /// The quality picked in the share panel, waiting for that Fetch.
  PreviewChoice? _nextFetchChoice;

  /// The quality the preview on screen opens with: the share panel's pick
  /// when this result came from a share, then whatever the user picks here.
  /// The preview sits in a lazy list and is rebuilt after scrolling far
  /// away; following the latest pick means it comes back as the user left
  /// it, never on the share's older choice. Null means the defaults.
  PreviewChoice? _resultChoice;

  StreamSubscription<DownloadEvent>? _downloadSubscription;

  /// The URL a copied link put into the field, or null. Drives the "we found
  /// a link you copied" note next to the input, which explains why the field
  /// filled itself. Comparing against the live text means the note clears
  /// itself the moment the user edits or replaces the link — no flag to
  /// reset by hand.
  String? _clipboardFilledUrl;

  bool _hasLink = false;
  bool _isExtracting = false;

  /// Which Fetch is current. Cancelling moves it on, so the cancelled fetch's
  /// result — which still arrives — is recognised as stale and dropped.
  int _fetchGeneration = 0;
  ExtractionResult? _result;

  /// The exact text that produced [_result]. Compared against the field on
  /// every keystroke so an edited or cleared link takes its own preview
  /// down with it — see [_onLinkChanged].
  String? _fetchedUrl;

  /// Fires 6s into any extraction that's still running — see
  /// _onFetchPressed. Cancelled and nulled out the moment extraction ends
  /// (success or failure) or a new Fetch begins, so a stale timer from a
  /// previous request can never surface its message against a different
  /// one.
  Timer? _slowFetchTimer;
  bool _showSlowFetchMessage = false;

  String? _activeDownloadId;
  DownloadEvent? _downloadEvent;
  String? _downloadRejection;

  DownloadSelection? _activeSelection;

  /// The selection the preview below is currently showing, reported by it.
  ///
  /// The link between the URL in the field and the job record: with it this
  /// screen can resolve which download the user is looking at and show that
  /// download, instead of only ever offering to start a new one.
  DownloadSelection? _previewSelection;

  List<PlatformSession> _sessions = const <PlatformSession>[];

  /// Anchors the download section so it can be brought into view when a
  /// download starts — on Home it sits below the preview and the options,
  /// well under the fold on a phone.
  final GlobalKey _downloadSectionKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _linkController.addListener(_onLinkChanged);
    _historyService.load();
    _downloadSubscription = _downloaderService.downloadEvents.listen(
      _onDownloadEvent,
    );

    // The record, not the event stream: a download continued from the card or
    // from its notification is announced by the store, and this screen has to
    // take it up wherever the press happened.
    DownloadJobStore.instance.jobs.addListener(_syncWithJobStore);

    // A link copied before Fetchy was opened: handled on the first frame,
    // by which point the Activity is genuinely foregrounded and Android
    // will let the clipboard be read.
    //
    // The connected-session list waits for the same moment. It only phrases
    // a failed Fetch, and reading it opens the encrypted store — work the
    // first frame has no use for.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _onForeground();
      _loadSessions();
    });
  }

  @override
  void dispose() {
    DownloadJobStore.instance.jobs.removeListener(_syncWithJobStore);
    WidgetsBinding.instance.removeObserver(this);
    _slowFetchTimer?.cancel();
    _downloadSubscription?.cancel();
    _linkController.removeListener(_onLinkChanged);
    _linkController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The app's only clipboard trigger. Android permits the read solely
    // while Fetchy holds the foreground, which is exactly this moment —
    // there is no polling and nothing runs in the background.
    if (state == AppLifecycleState.resumed) unawaited(_onForeground());
  }

  /// What Fetchy does on coming to the foreground: show the link just shared
  /// to it, if there is one, and otherwise offer a newly copied link.
  Future<void> _onForeground() async {
    if (_foregroundCheckRunning) return;
    _foregroundCheckRunning = true;
    try {
      if (await _takeShareHandoff()) return;
      await _checkClipboard();
    } finally {
      _foregroundCheckRunning = false;
    }
  }

  /// Whether Home can take over a shared link right now without disturbing
  /// anything: no Fetch or download of its own under way, and no other page
  /// pushed on top (its result would land out of sight). Checked before the
  /// link is taken, since taking it uses it up.
  bool get _canTakeShareHandoff {
    if (!mounted || _isExtracting || _activeDownloadId != null) return false;
    return ModalRoute.of(context)?.isCurrent ?? true;
  }

  /// Shows the link just shared to Fetchy, as if it had been pasted and
  /// fetched here. The Fetch is the ordinary one; native answers it from the
  /// share's own extraction, still running or already done, so nothing is
  /// fetched twice. Returns whether a link was taken.
  ///
  /// The share is the newer, explicit request, so it replaces whatever link
  /// or result Home was showing.
  Future<bool> _takeShareHandoff() async {
    if (!_canTakeShareHandoff) return false;
    final SharedLinkHandoff? handoff = await _shareHandoff.take();
    if (handoff == null || !_canTakeShareHandoff) return false;
    final String url = handoff.url;

    _linkController.text = url;
    _linkController.selection = TextSelection.collapsed(offset: url.length);
    _nextFetchIsHandoff = true;
    _nextFetchChoice = handoff.choice;
    widget.onShowRequested?.call();
    unawaited(_onFetchPressed());
    return true;
  }

  /// Fills the URL field from a newly copied supported link, and stops there.
  ///
  /// Deliberately does **not** fetch. Opening Fetchy with something in the
  /// clipboard is not a request to spend several seconds extracting it — the
  /// user may have copied the link for another reason entirely. So the field is
  /// filled, a quiet note says why, and the existing Fetch button stays the
  /// only thing that starts an extraction.
  ///
  /// Nothing is prefetched either: the share path is the only one that starts
  /// work before the user asks (see ShareActivity), because there the user
  /// explicitly chose Fetchy.
  Future<void> _checkClipboard() async {
    if (!mounted) return;

    // Never interrupt work already in progress, and never overwrite text the
    // user has started entering themselves.
    if (_isExtracting || _activeDownloadId != null) return;
    if (_linkController.text.trim().isNotEmpty) return;

    // Switched off in Settings: the clipboard is not read at all, so nothing
    // is filled in and no link is remembered as already offered.
    if (!await AppSettingsService.instance.loadClipboardDetectionEnabled()) return;
    if (!mounted) return;

    // The field is already known to be empty by the guard above; passing it
    // anyway keeps the "same link already in the field" judgement in the one
    // place that owns clipboard identity.
    final String? url = await _clipboard.consumeNewLink(
      currentFieldText: _linkController.text,
    );
    if (url == null || !mounted) return;

    _linkController.text = url;
    _linkController.selection = TextSelection.collapsed(offset: url.length);
    setState(() => _clipboardFilledUrl = url);
  }

  /// Restarts an interrupted job through the ordinary path: the link goes
  /// back in the field and the normal Fetch runs, exactly as if the user had
  /// pasted it. No second download route.
  void _startOver(DownloadJob job) {
    if (_isExtracting) return;

    // The old job and its partial are finished with: starting over produces a
    // fresh id, and leaving the abandoned workspace behind would only occupy
    // storage for a download nobody is going to continue.
    unawaited(DownloadJobStore.instance.dismiss(job.id));

    _linkController.text = job.sourceUrl;
    _linkController.selection =
        TextSelection.collapsed(offset: job.sourceUrl.length);
    unawaited(_onFetchPressed());
  }

  /// Keeps the page honest about which link the result on screen belongs to.
  ///
  /// Clearing or editing the field means whatever is previewed below no
  /// longer describes what is typed above, so the preview goes with it —
  /// otherwise an empty box can sit over a media card, as it could before.
  ///
  /// An in-flight or finished **download** is deliberately left alone: that
  /// is work the user already committed to, and tearing its card away
  /// because they touched the text field would lose them the progress and
  /// the Open/Share actions.
  void _onLinkChanged() {
    final String text = _linkController.text.trim();
    final bool hasLink = text.isNotEmpty;
    final bool staleResult =
        (_result != null || _downloadRejection != null) && text != _fetchedUrl;

    // The clipboard banner describes one specific link. Once the field holds
    // anything else — edited, cleared, replaced — it no longer applies.
    final bool bannerStale =
        _clipboardFilledUrl != null && text != _clipboardFilledUrl;

    if (hasLink == _hasLink && !staleResult && !bannerStale) return;

    setState(() {
      _hasLink = hasLink;
      if (bannerStale) _clipboardFilledUrl = null;
      if (staleResult) {
        _result = null;
        _downloadRejection = null;
        _showSlowFetchMessage = false;
        _fetchedUrl = null;
      }
    });
  }

  /// The explicit paste action, which is a different thing from the passive
  /// clipboard check above.
  ///
  /// The user asked for this, so nothing may refuse it: a link already offered
  /// automatically still pastes, however many times. It reads through the
  /// clipboard service's explicit path, which applies no deduplication and
  /// remembers nothing — see [ClipboardLinkService.readForPaste].
  ///
  /// Pastes the URL out of the clipboard when there is one (so a copied
  /// sentence containing a link still yields the link), otherwise the raw text,
  /// which is what any paste button does. Starts no extraction either way.
  Future<void> _onPastePressed() async {
    final ({String? url, String? text}) clip = await _clipboard.readForPaste();
    if (!mounted) return;

    final String value = clip.url ?? clip.text?.trim() ?? '';
    if (value.isEmpty) return;

    _linkController.text = value;
    _linkController.selection = TextSelection.collapsed(offset: value.length);

    // A paste is never passive detection, so the "Fetchy found a link"
    // note must not appear — not even when this is the same link that was
    // once detected automatically and whose note is still remembered here.
    if (_clipboardFilledUrl != null) {
      setState(() => _clipboardFilledUrl = null);
    }
  }

  /// Stops the Fetch in progress. The page returns to where it was before
  /// Fetch was pressed — the link stays in the field — and the engine is told
  /// to stop the extraction rather than run it to the end.
  void _onCancelFetchPressed() {
    if (!_isExtracting) return;
    final String? url = _fetchedUrl;

    _fetchGeneration++;
    _slowFetchTimer?.cancel();
    _slowFetchTimer = null;
    setState(() {
      _isExtracting = false;
      _showSlowFetchMessage = false;
      _result = null;
      _fetchedUrl = null;
    });

    // A Fetch taken over from the share panel shares its extraction, which
    // the panel may still be showing: stop waiting for it, nothing more.
    if (url != null && url != _handoffUrl) {
      unawaited(_downloaderService.cancelExtraction(url));
    }
  }

  void _onClearPressed() {
    _linkController.clear();
  }

  Future<void> _loadSessions() async {
    // Background context only — it phrases a failed fetch. If the store
    // cannot be read right now, Home carries on without it rather than
    // surfacing an error nobody asked for.
    final List<PlatformSession> sessions;
    try {
      sessions = await SessionService.instance.listSessions();
    } on PlatformException {
      return;
    } on MissingPluginException {
      return;
    }
    if (!mounted) return;
    setState(() => _sessions = sessions);
  }

  /// Whether a session is currently connected for the platform an error
  /// mapper detected — used to phrase the error honestly (session-expired
  /// vs. plain sign-in-required) and to decide whether the "Connect
  /// account" action makes sense at all.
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

  Future<void> _onFetchPressed() async {
    final String url = _linkController.text.trim();
    final bool fromHandoff = _nextFetchIsHandoff;
    final PreviewChoice? handoffChoice = _nextFetchChoice;
    _nextFetchIsHandoff = false;
    _nextFetchChoice = null;
    if (url.isEmpty || _isExtracting) {
      return;
    }
    _handoffUrl = fromHandoff ? url : null;

    // TIMING — temporary diagnostic instrumentation for the Fetch-latency
    // investigation; see core/diagnostics/fetch_timing.dart. Every
    // checkpoint for this attempt carries the same run id, including the
    // ones logged natively, so `adb logcat` output for concurrent/repeat
    // test runs never gets mixed up. Do not remove until the bottleneck
    // this was added to find has been identified and fixed.
    final FetchTiming timing = FetchTiming.start();
    final String? platform = ExtractionErrorMapper.platformForUrl(url);
    timing.checkpoint('FETCH_CLICK', extra: platform == null ? null : 'platform=$platform');
    timing.checkpoint('FETCH_INPUT_VALIDATED');

    // A repeat Fetch must never let a previous request's timer surface its
    // message against this new one.
    _slowFetchTimer?.cancel();

    setState(() {
      _isExtracting = true;
      _clipboardFilledUrl = null;
      _result = null;
      _resultChoice = fromHandoff ? handoffChoice : null;
      // The old preview's selection belongs to the old result; left set, the
      // job-store sync could briefly show that selection's download here.
      _previewSelection = null;
      _fetchedUrl = url;
      _downloadEvent = null;
      _activeDownloadId = null;
      _activeSelection = null;
      _downloadRejection = null;
      _showSlowFetchMessage = false;
    });

    // Purely informational UX — reuses this same extraction's own
    // lifecycle (started above, ended below) rather than a second fetch
    // state system. Applies to any site now (previously YouTube-only):
    // only after 6s of this exact request still being in flight, and only
    // if it hasn't already finished.
    _slowFetchTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && _isExtracting) {
        setState(() => _showSlowFetchMessage = true);
      }
    });

    final int generation = ++_fetchGeneration;
    final int clickToRequestMs = timing.mark();
    final ExtractionResult result = await _downloaderService.extract(url, timing: timing);
    final int roundTripMs = timing.mark() - clickToRequestMs;
    timing.checkpoint('ENGINE_RESPONSE_RECEIVED', extra: 'success=${result is ExtractionSuccess}');

    // Cancelled while it ran: the page has already moved on, possibly to a
    // newer fetch whose timer and state this must not touch.
    if (generation != _fetchGeneration) return;

    _slowFetchTimer?.cancel();
    _slowFetchTimer = null;

    if (!mounted) {
      return;
    }

    final int beforeSetStateMs = timing.mark();
    setState(() {
      _isExtracting = false;
      _result = result;
      _showSlowFetchMessage = false;
    });
    timing.checkpoint('MEDIA_PREVIEW_BUILD_SCHEDULED');

    // Fires after the frame that renders the just-scheduled rebuild (the
    // MediaPreview card on success, or the error card on failure) has
    // actually been laid out and painted — this is genuinely "shown", not
    // just "scheduled".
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

    // Check for duplicate before starting network-heavy download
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
    // yielding in between. See DownloadJobStore.claimSelection.
    final ({bool claimed, DownloadJob? existing, bool resumable}) claim =
        await DownloadJobStore.instance.claimSelection(
      job,
      formatId: formatExpressionFor(selection.candidate),
    );

    if (!claim.claimed) {
      final DownloadJob? existing = claim.existing;
      if (claim.resumable && existing != null) {
        // Paused or interrupted: continue that job — same id, same workspace,
        // same partial — rather than starting a second one beside it. This
        // screen takes it up at once, on the progress it already had, so
        // Continue returns to the download rather than to the start state.
        setState(() {
          _activeDownloadId = existing.id;
          _activeSelection = selection;
          _downloadEvent = _eventFromJob(existing);
          _downloadRejection = null;
        });
        _revealDownloadSection();
        await DownloadJobStore.instance.resume(existing.id);
        return;
      }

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

  Future<void> _onCancelPressed() async {
    final String? id = _activeDownloadId;
    if (id == null) return;
    await _downloaderService.cancelDownload(id);
  }

  /// Takes up the download that owns the selection on screen, if this screen
  /// is not already showing one.
  ///
  /// Driven by the record rather than by whoever pressed Continue, so it
  /// covers every entry point at once: the card in the active downloads
  /// section, the notification action, and the preview's own button. Without
  /// it, continuing a paused download left this screen on the Download state
  /// while the job was running again.
  void _syncWithJobStore() {
    if (!mounted) return;
    if (_activeDownloadId != null) return;

    final DownloadSelection? selection = _previewSelection;
    if (selection == null) return;

    final DownloadJob? owner = jobForSelection(selection);
    // Only a download that is actually going: a paused or interrupted one
    // belongs to the active downloads section, which offers Continue.
    if (owner == null || !owner.state.isActive) return;

    setState(() {
      _activeDownloadId = owner.id;
      _activeSelection = selection;
      _downloadRejection = null;
      // Seeded from the record so the card opens on the real progress instead
      // of claiming the download is starting.
      _downloadEvent = _eventFromJob(owner);
    });
  }

  /// The job's own progress, in the shape the progress card reads.
  ///
  /// Not a second source of truth: it is a view of the record, used until the
  /// next live event arrives — which is immediately, for a running download.
  DownloadEvent _eventFromJob(DownloadJob job) => DownloadEvent(
    downloadId: job.id,
    status: job.converting ? DownloadStatus.converting : DownloadStatus.running,
    progress: job.converting ? job.conversionProgress : job.progress,
    totalBytes: job.totalBytes,
    speedBytesPerSecond: job.speedBytesPerSecond,
  );

  void _onPreviewSelectionChanged(DownloadSelection? selection) {
    if (!mounted) return;
    _previewSelection = selection;
    _syncWithJobStore();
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
    final List<Widget> downloadSection = _buildDownloadSection(strings);

    // Home has no app bar. The name belongs *in* the page, directly above
    // the sentence it introduces, rather than pinned to the top of the
    // window: pinned, it sat marooned away from everything else, and the
    // list scrolled underneath it so the tagline slid through the title.
    // As the first item in the list it keeps its place in the group and
    // scrolls away with the rest.
    return FetchyScaffold(
      body: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.xl,
          AppSpacing.page,
          100,
        ),
        children: <Widget>[
          // The brand as one compact lockup in the leading corner — mark
          // and word share a gradient and sit on one baseline — rather than
          // a large centred title. It names the app without competing with
          // the one thing this screen is for.
          //
          // The left corner in Arabic too: it is the logo, placed like an
          // image, not text that follows the reading direction.
          const Align(
            alignment: Alignment.centerLeft,
            child: FetchyWordmark(height: 56),
          ),
          const SizedBox(height: AppSpacing.xxl),
          _HomeTagline(strings: strings),
          const SizedBox(height: AppSpacing.xl),
          // Above the field it filled, so it is read before the link is.
          _ClipboardLinkBanner(
            visible: _showsClipboardBanner,
            strings: strings,
            onDismiss: () => setState(() => _clipboardFilledUrl = null),
          ),
          _LinkInputSection(
            controller: _linkController,
            hasLink: _hasLink,
            isExtracting: _isExtracting,
            isFetched: _isFetched,
            strings: strings,
            onFetchPressed: _onFetchPressed,
            onCancelPressed: _onCancelFetchPressed,
            onPastePressed: _onPastePressed,
            onClearPressed: _onClearPressed,
          ),
          ..._buildSlowFetchMessage(strings),
          ..._buildResultSection(strings),
          if (downloadSection.isNotEmpty)
            KeyedSubtree(
              key: _downloadSectionKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: downloadSection,
              ),
            ),
          const SizedBox(height: AppSpacing.xxl),
          // Every active or interrupted job, whatever started it — including
          // one begun in the compact share panel, which Home could not see
          // before because it only tracked an id it had started itself.
          ActiveDownloadsSection(onStartOver: _startOver),
          FetchySectionHeader(title: strings.recentDownloads),
          _RecentDownloadsSection(historyService: _historyService),
        ],
      ),
    );
  }

  /// Gently brings the download progress card into view when a download
  /// starts, so the newly active content is not left below the fold.
  ///
  /// Called once, from the Download tap — never from a progress event, so it
  /// cannot fight the user's own scrolling while the download runs.
  /// `showOnScreen` scrolls the minimum distance needed and does nothing at
  /// all when the card is already visible.
  void _revealDownloadSection() {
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

  /// A quiet note explaining why the field filled itself, shown only while
  /// the field still holds exactly the copied link. Editing or clearing it
  /// removes the note without any extra bookkeeping.
  /// Whether the preview on screen is for exactly the link in the field.
  /// A failed fetch does not count: Fetch stays available to try again.
  bool get _isFetched =>
      !_isExtracting &&
      _result is ExtractionSuccess &&
      _linkController.text.trim() == _fetchedUrl;

  /// Whether the field still holds exactly the link Fetchy filled in from
  /// the clipboard.
  bool get _showsClipboardBanner {
    final String? filled = _clipboardFilledUrl;
    return filled != null && _linkController.text.trim() == filled;
  }

  /// Purely reassuring, never an error — some sites genuinely take longer
  /// to extract than others, and this just says so once a Fetch has been
  /// running a while. See _onFetchPressed for the 6-second timer that
  /// drives [_showSlowFetchMessage].
  List<Widget> _buildSlowFetchMessage(AppLocalizations strings) {
    if (!_showSlowFetchMessage) return const <Widget>[];

    return <Widget>[
      const SizedBox(height: AppSpacing.md),
      FetchyBanner(message: strings.homeSlowFetchMessage),
    ];
  }

  List<Widget> _buildResultSection(AppLocalizations strings) {
    // Single loading state: The Fetch button already reflects the loading spinner.
    if (_isExtracting) return const <Widget>[];

    final ExtractionResult? result = _result;
    if (result == null) return const <Widget>[];

    if (result is ExtractionFailure) {
      final String? platform = ExtractionErrorMapper.platformForUrl(
        _linkController.text,
      );
      final MappedExtractionError mapped = ExtractionErrorMapper.map(
        result.message,
        platform: platform,
        hasSession: _hasSessionFor(platform),
      );
      return <Widget>[
        const SizedBox(height: AppSpacing.lg),
        DownloadMessageCard(
          title: strings.fetchFailed,
          message: extractionMessageFor(mapped, strings, platform: platform),
          isError: true,
          errorDetails: mapped,
          platform: platform,
          onRetry: _onFetchPressed,
          onConnectAccount: _openConnectedAccounts,
        ),
      ];
    }

    if (result is ExtractionSuccess) {
      return <Widget>[
        const SizedBox(height: AppSpacing.lg),
        MediaPreview(
          key: ValueKey<String>(result.mediaInfo.sourceUrl),
          mediaInfo: result.mediaInfo,
          onDownloadRequested: _onDownloadRequested,
          onSelectionChanged: _onPreviewSelectionChanged,
          isDownloading: _activeDownloadId != null,
          initialChoice: _resultChoice,
          // Not setState: only read when the preview is next built afresh.
          onChoiceChanged: (PreviewChoice choice) => _resultChoice = choice,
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
        final String? platform = ExtractionErrorMapper.platformForUrl(
          _linkController.text,
        );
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

/// Fetchy's slogan, under the logo: "You bring the link. Fetchy brings the
/// media."
///
/// Set in a rounded display face so it reads as the app's voice rather than
/// as one more line of instructions, small enough to stay a tagline — and
/// worded so it does not repeat the link field's own "Paste a link" just
/// below it. One colour, the brand's primary. Latin is Comfortaa; Arabic is
/// Reem Kufi, a geometric Kufi with the same calm, rounded character.
///
/// One fixed size. It previously stepped between two sizes depending on
/// whether the page had a result on it, which meant the slogan — and
/// everything under it — jumped every time a fetch completed.
class _HomeTagline extends StatelessWidget {
  const _HomeTagline({required this.strings});

  final AppLocalizations strings;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool arabic = Localizations.localeOf(context).languageCode == 'ar';

    return Text(
      strings.homeSlogan,
      textAlign: TextAlign.start,
      style: TextStyle(
        fontFamily: arabic ? 'FetchySloganArabic' : 'FetchySlogan',
        // Variable fonts: the weight is set on their own axis.
        fontVariations: const <FontVariation>[FontVariation('wght', 700)],
        fontWeight: FontWeight.w700,
        fontSize: arabic ? 14 : 13,
        height: arabic ? 1.6 : 1.5,
        letterSpacing: 0,
        color: theme.colorScheme.primary,
      ),
    );
  }
}

/// Says that the link in the field came from the clipboard.
///
/// A tinted card directly above the field, so it is read before the link
/// itself: a round brand-coloured icon, a short title and one line of
/// explanation. It slides open when Fetchy fills the field and closes the
/// moment the field holds anything else, the user fetches, or dismisses it.
/// Brand-tinted rather than a warning colour: nothing is wrong, Fetchy has
/// simply done something on the user's behalf.
class _ClipboardLinkBanner extends StatelessWidget {
  const _ClipboardLinkBanner({
    required this.visible,
    required this.strings,
    required this.onDismiss,
  });

  final bool visible;
  final AppLocalizations strings;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final FetchyTokens tokens = FetchyTokens.of(context);

    final Widget banner = Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Semantics(
        liveRegion: true,
        container: true,
        child: FetchySurface(
          color: tokens.surfaceSelected,
          borderRadius: AppShape.group,
          elevated: false,
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.md,
            AppSpacing.md,
            AppSpacing.xs,
            AppSpacing.md,
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: colorScheme.primary,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.content_paste_go_rounded,
                  size: 18,
                  color: colorScheme.onPrimary,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      strings.clipboardBannerTitle,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: tokens.onSurfaceSelected,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      strings.clipboardBannerBody,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: tokens.onSurfaceSelected.withValues(alpha: 0.82),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: onDismiss,
                tooltip: strings.downloadDismiss,
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: tokens.onSurfaceSelected.withValues(alpha: 0.7),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    // Opens and closes in place, so the field below eases down and back up
    // instead of jumping.
    return AnimatedSwitcher(
      duration: AppMotion.medium,
      switchInCurve: AppMotion.emphasized,
      switchOutCurve: AppMotion.standard,
      transitionBuilder: (Widget child, Animation<double> animation) =>
          FadeTransition(
            opacity: animation,
            child: SizeTransition(
              sizeFactor: animation,
              alignment: AlignmentDirectional.topCenter,
              child: child,
            ),
          ),
      child: visible
          ? KeyedSubtree(key: const ValueKey<bool>(true), child: banner)
          : const SizedBox(key: ValueKey<bool>(false), width: double.infinity),
    );
  }
}

/// The link field and the Fetch action.
///
/// Deliberately not wrapped in a card: the two controls sit directly on the
/// page wash so the primary action is the most prominent object on the
/// screen rather than one element inside a box. The field is a recessed
/// well and the button is the only gradient surface in the app, which is
/// the whole visual argument for where to tap first.
class _LinkInputSection extends StatelessWidget {
  const _LinkInputSection({
    required this.controller,
    required this.hasLink,
    required this.isExtracting,
    required this.isFetched,
    required this.strings,
    required this.onFetchPressed,
    required this.onCancelPressed,
    required this.onPastePressed,
    required this.onClearPressed,
  });

  final TextEditingController controller;
  final bool hasLink;
  final bool isExtracting;

  /// The link in the field has been fetched and its preview is showing.
  final bool isFetched;
  final AppLocalizations strings;
  final VoidCallback onFetchPressed;
  final VoidCallback onCancelPressed;
  final VoidCallback onPastePressed;
  final VoidCallback onClearPressed;

  @override
  Widget build(BuildContext context) {
    final bool canFetch = hasLink && !isExtracting && !isFetched;
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;

    return Column(
      children: <Widget>[
        TextField(
          controller: controller,
          enabled: !isExtracting,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.go,
          onSubmitted: (_) => onFetchPressed(),
          style: theme.textTheme.bodyLarge?.copyWith(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            hintText: strings.linkFieldHint,
            prefixIcon: AnimatedContainer(
              duration: AppMotion.medium,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
              child: Icon(
                Icons.link_rounded,
                size: 20,
                color: hasLink
                    ? colorScheme.primary
                    : colorScheme.onSurfaceVariant,
              ),
            ),
            prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
            suffixIcon: isExtracting
                ? null
                : Padding(
                    padding: const EdgeInsetsDirectional.only(end: AppSpacing.sm),
                    child: hasLink
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, size: 19),
                            onPressed: onClearPressed,
                            color: colorScheme.onSurfaceVariant,
                            tooltip: strings.linkFieldClear,
                          )
                        : IconButton(
                            icon: const Icon(
                              Icons.content_paste_rounded,
                              size: 19,
                            ),
                            onPressed: onPastePressed,
                            color: colorScheme.primary,
                            tooltip: strings.linkFieldPaste,
                          ),
                  ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 0,
              vertical: AppSpacing.lg + 2,
            ),
            // The same round shape as the Fetch button under it, so the
            // field and its action read as one control.
            border: const OutlineInputBorder(
              borderRadius: AppShape.hero,
              borderSide: BorderSide.none,
            ),
            enabledBorder: const OutlineInputBorder(
              borderRadius: AppShape.hero,
              borderSide: BorderSide.none,
            ),
            disabledBorder: const OutlineInputBorder(
              borderRadius: AppShape.hero,
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: AppShape.hero,
              borderSide: BorderSide(color: colorScheme.primary, width: 1.6),
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        // "Fetched" and inactive once the link has been fetched, the way
        // Download reads while its file downloads: fetching it again would
        // only repeat what is already on screen. Editing the link makes it
        // Fetch again.
        FetchyPrimaryButton(
          label: isFetched ? strings.fetched : strings.fetch,
          busyLabel: strings.fetching,
          busy: isExtracting,
          showIcon: false,
          onPressed: canFetch ? onFetchPressed : null,
        ),
        // Only while a fetch runs: a link that hangs or takes too long can be
        // abandoned instead of waited out.
        AnimatedSize(
          duration: AppMotion.medium,
          curve: AppMotion.emphasized,
          alignment: AlignmentDirectional.topCenter,
          child: isExtracting
              ? Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.sm),
                  child: FetchyTonalButton(
                    label: strings.commonCancel,
                    icon: Icons.close_rounded,
                    onPressed: onCancelPressed,
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

class _RecentDownloadsSection extends StatelessWidget {
  const _RecentDownloadsSection({required this.historyService});

  final HistoryService historyService;

  /// Home shows only the newest few; the History tab is where the full list
  /// lives, so a long tail here just pushes everything else off the screen.
  static const int _maxShown = 3;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<HistoryEntry>>(
      valueListenable: historyService.entries,
      builder: (BuildContext context, List<HistoryEntry> entries, _) {
        if (entries.isEmpty) {
          return const _EmptyDownloadsState();
        }

        final List<HistoryEntry> shown = entries.take(_maxShown).toList();

        return Column(
          children: <Widget>[
            for (final HistoryEntry entry in shown) ...<Widget>[
              HistoryListTile(
                entry: entry,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => HistoryDetailPage(entry: entry),
                  ),
                ),
              ),
              if (entry != shown.last) const SizedBox(height: AppSpacing.sm),
            ],
          ],
        );
      },
    );
  }
}

class _EmptyDownloadsState extends StatelessWidget {
  const _EmptyDownloadsState();

  @override
  Widget build(BuildContext context) {
    final AppLocalizations strings = AppLocalizations.of(context);

    return FetchyCard(
      padding: const EdgeInsets.symmetric(
        vertical: AppSpacing.xxxl,
        horizontal: AppSpacing.xl,
      ),
      child: FetchyEmptyState(
        // Says what is missing — downloads — rather than showing the logo.
        icon: Icons.file_download_outlined,
        title: strings.noDownloadsYet,
        message: strings.noDownloadsDescription,
      ),
    );
  }
}
