import 'package:flutter/services.dart';

class PlatformChannels {
  const PlatformChannels._();

  static const String shareChannelName = 'app.fetchy/share';
  static const String engineChannelName = 'app.fetchy/engine';

  /// Quick Fetch has its own channel so the stable downloader contract above
  /// is never mixed with optional-feature state.
  static const String quickFetchChannelName = 'app.fetchy/quickfetch';

  /// Connected Accounts/Sessions: entirely local, entirely optional. Its
  /// own channel so the stable downloader contract above is never mixed
  /// with session state.
  static const String sessionsChannelName = 'app.fetchy/sessions';

  /// Launch-screen settings. Its own channel: it concerns the app's window,
  /// not any feature.
  static const String launchChannelName = 'app.fetchy/launch';
  static const MethodChannel launchChannel = MethodChannel(launchChannelName);
  static const String setLaunchTheme = 'setLaunchTheme';

  /// Asks for the runtime permissions Fetchy needs and lacks (see
  /// StartupPermissions). Takes the permissions asked before, answers the
  /// ones a system dialog was shown for.
  static const String requestStartupPermissions = 'requestStartupPermissions';

  static const MethodChannel shareChannel = MethodChannel(shareChannelName);
  static const MethodChannel engineChannel = MethodChannel(engineChannelName);
  static const MethodChannel quickFetchChannel = MethodChannel(
    quickFetchChannelName,
  );
  static const MethodChannel sessionsChannel = MethodChannel(
    sessionsChannelName,
  );

  static const String getInitialSharedText = 'getInitialSharedText';
  static const String onSharedText = 'onSharedText';

  static const String extractMedia = 'extractMedia';
  static const String cancelExtraction = 'cancelExtraction';

  /// The link just shared to Fetchy, once (see ShareHandoffService).
  static const String takeShareHandoff = 'takeShareHandoff';

  /// From the share panel: the quality just picked there (see
  /// ShareHandoffService.reportChoice).
  static const String setShareChoice = 'setShareChoice';

  /// Where the app log is kept (see AppLog).
  static const String getLogDirectory = 'getLogDirectory';

  static const String startDownload = 'startDownload';
  static const String cancelDownload = 'cancelDownload';

  /// Stops the running yt-dlp process for one download while keeping its
  /// partial data, so the existing resume path can continue it later. Returns
  /// whether anything was actually stopped.
  static const String pauseDownload = 'pauseDownload';

  /// Claims one download *selection* process-wide, across both Flutter
  /// engines. Keyed by the selection rather than by download id, because the
  /// two racing callers generate different ids for the same selection.
  static const String claimDownloadSelection = 'claimDownloadSelection';

  /// Gives up the selection a download had claimed.
  static const String releaseDownloadSelection = 'releaseDownloadSelection';

  static const String onDownloadEvent = 'onDownloadEvent';

  /// Native asking the app to continue one download, from a Continue action
  /// tapped on its notification.
  static const String onResumeRequest = 'onResumeRequest';

  /// Asks the process-scoped download registry which downloads are genuinely
  /// running right now. This is the only reliable answer to "did the previous
  /// process die mid-download", and the only way a second Flutter engine (the
  /// share panel) can be told about work the first one started.
  static const String activeDownloadIds = 'activeDownloadIds';

  /// Deletes a job's partial-download workspace. Called when the user
  /// dismisses or restarts a job, so abandoned partials do not accumulate.
  static const String discardDownload = 'discardDownload';

  /// Tells the native side that a job it is not running was left mid-download
  /// by a process that died, so the frozen progress notification can be
  /// replaced with a dismissible, accurate one.
  static const String reportInterrupted = 'reportInterrupted';

  /// Returns, and forgets, how the given jobs actually ended, as recorded
  /// natively at the time. Covers a download that finished while no Flutter
  /// engine was attached to hear it — the usual case for a share-started
  /// download whose panel was closed.
  static const String takeDownloadOutcomes = 'takeDownloadOutcomes';

  /// Removes partial-download workspaces whose job record no longer exists.
  ///
  /// Takes the ids of every persisted job: the native side treats that list
  /// as the proof that the records have been loaded, and prunes nothing
  /// without it.
  static const String pruneOrphanWorkspaces = 'pruneOrphanWorkspaces';

  // yt-dlp engine version/update — see EngineUpdateService, the one shared
  // place both the Settings update row and Technical information read
  // this through.
  static const String updateYtDlp = 'updateYtDlp';
  static const String getYtDlpVersion = 'getYtDlpVersion';

  // Never implemented natively; retained only so a stale reference doesn't
  // silently reappear elsewhere.
  static const String getActualYtDlpVersion = 'getActualYtDlpVersion';

  // --- Quick Fetch (optional feature) ---
  static const String quickFetchGetCapabilities = 'getCapabilities';
  static const String quickFetchSetEnabled = 'setEnabled';
  static const String quickFetchSetActionStyle = 'setActionStyle';
  static const String quickFetchRequestNotificationPermission =
      'requestNotificationPermission';
  static const String quickFetchOpenOverlaySettings = 'openOverlaySettings';
  static const String quickFetchOpenNotificationSettings =
      'openNotificationSettings';
  static const String quickFetchOpenAccessibilitySettings =
      'openAccessibilitySettings';

  /// Opens Fetchy's own App Info screen — where Android 13+ surfaces the
  /// "Allow restricted settings" action for apps installed from an APK.
  static const String quickFetchOpenAppInfoSettings = 'openAppInfoSettings';
  static const String quickFetchDismissPending = 'dismissPending';

  /// The single post-tap clipboard read. Native returns a supported URL or
  /// null; it is never called before the user taps a quick action.
  static const String quickFetchConsumeClipboardLink = 'consumeClipboardLink';

  /// Native -> Dart: the user tapped a quick action and the Activity now has
  /// window focus, so the clipboard may legally be read.
  static const String onQuickFetchTap = 'onQuickFetchTap';

  // --- Link Auto-Detect: the single effective watched-domain list, seeded
  // from built-in defaults natively and fully user-editable from then on
  // as free-form, one-domain-per-line text (see WatchedDomainStore). ---
  static const String quickFetchGetWatchedDomainsText = 'getWatchedDomainsText';
  static const String quickFetchSetWatchedDomainsText = 'setWatchedDomainsText';
  static const String quickFetchResetWatchedDomains = 'resetWatchedDomainsToDefault';
  static const String quickFetchIsWatchedUrl = 'isWatchedUrl';

  // --- Connected Accounts/Sessions (optional feature) ---
  static const String sessionsGetCapabilities = 'getCapabilities';
  static const String sessionsListSessions = 'listSessions';
  static const String sessionsPickAndImportCookiesFile =
      'pickAndImportCookiesFile';
  static const String sessionsOpenBrowserLogin = 'openBrowserLogin';
  static const String sessionsRecordValidationResult =
      'recordValidationResult';
  static const String sessionsExportSession = 'exportSession';
  static const String sessionsRemoveSession = 'removeSession';

  // --- General Cookie Manager: cookies for arbitrary (custom) sites, on
  // the same channel as the built-in platform session methods above. ---
  static const String sessionsListCustomCookieSites = 'listCustomCookieSites';
  static const String sessionsPickAndImportCustomCookiesFile =
      'pickAndImportCustomCookiesFile';
  static const String sessionsImportCustomCookiesText = 'importCustomCookiesText';
  static const String sessionsRemoveCustomCookieSite = 'removeCustomCookieSite';

  /// Whether saved sign-ins are readable on this device: 'ok', 'reset' (data
  /// that could not be decrypted here was cleared) or 'unavailable'.
  static const String sessionsGetStoreHealth = 'getSessionStoreHealth';

  // --- Download Location (Storage Access Framework folder picking only;
  // MediaStore/SAF publishing itself is native-internal, invoked from the
  // engine channel's startDownload). ---
  static const String storageChannelName = 'app.fetchy/storage';
  static const MethodChannel storageChannel = MethodChannel(storageChannelName);
  static const String storagePickCustomDirectory = 'pickCustomDirectory';
  static const String storageCheckTreeAccessible = 'checkTreeAccessible';
  static const String storageReleaseTree = 'releaseTree';

  // --- In-app update (GitHub Releases): reads this build's own version,
  // downloads a release APK into app-private cache, and hands it to
  // Android's package installer. Entirely separate from the yt-dlp engine
  // update above, which updates the extractor runtime, not the app. ---
  static const String appUpdateChannelName = 'app.fetchy/app_update';
  static const MethodChannel appUpdateChannel = MethodChannel(
    appUpdateChannelName,
  );
  static const String appUpdateGetInstalledVersion = 'getInstalledVersion';
  static const String appUpdateCanRequestInstalls = 'canRequestPackageInstalls';
  static const String appUpdateOpenInstallSettings =
      'openInstallPermissionSettings';
  static const String appUpdateDownload = 'downloadUpdate';
  static const String appUpdateCancelDownload = 'cancelUpdateDownload';
  static const String appUpdateInstall = 'installUpdate';

  /// Native -> Dart: bytes-so-far for the running update download.
  static const String appUpdateOnDownloadProgress = 'onUpdateDownloadProgress';

  // --- Thumbnail/Artwork: SAF custom image picking + source thumbnail
  // download only. Embedding itself is native-internal, invoked from the
  // engine channel's startDownload via DownloadOptions' artwork path. ---
  static const String artworkChannelName = 'app.fetchy/artwork';
  static const MethodChannel artworkChannel = MethodChannel(artworkChannelName);
  static const String artworkPickCustomImage = 'pickCustomImage';
  static const String artworkDownloadSourceThumbnail = 'downloadSourceThumbnail';
  static const String artworkDeleteArtwork = 'deleteArtwork';
}
