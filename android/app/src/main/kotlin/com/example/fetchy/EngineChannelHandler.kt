// android/app/src/main/kotlin/com/example/fetchy/EngineChannelHandler.kt
package com.example.fetchy

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.SystemClock
import android.os.Looper
import android.util.Log
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLException
import com.yausername.youtubedl_android.YoutubeDLRequest
import com.yausername.youtubedl_android.YoutubeDLResponse
import com.example.fetchy.download.DownloadRegistry
import com.example.fetchy.download.ExtractionCache
import com.example.fetchy.download.ReuseDecision
import com.example.fetchy.download.shouldFallBackToReExtraction
import com.example.fetchy.download.PostprocessDiagnostics
import com.example.fetchy.download.WorkspaceJanitor
import com.example.fetchy.download.ResumeRequestStore
import com.example.fetchy.engine.AutoUpdateSchedule
import com.example.fetchy.engine.CollectionLinkException
import com.example.fetchy.engine.EngineUpdateGate
import com.example.fetchy.download.ConversionProgress
import com.example.fetchy.engine.ExtractionDeadline
import com.example.fetchy.engine.ExtractionLimits
import com.example.fetchy.engine.ExtractionTimedOutException
import com.example.fetchy.engine.EngineVersionCheck
import com.example.fetchy.engine.ZipappVersion
import com.example.fetchy.sessions.CookieTempFiles
import com.example.fetchy.engine.ExtractionRequests
import com.example.fetchy.engine.ShareChoice
import com.example.fetchy.engine.ShareHandoff
import com.example.fetchy.engine.ShareUrl
import com.example.fetchy.engine.YtDlpRuntime
import com.example.fetchy.sessions.CustomCookieStore
import com.example.fetchy.sessions.PlatformSessionStore
import com.example.fetchy.sessions.SessionPlatform
import com.example.fetchy.storage.StorageSettings
import com.example.fetchy.timing.FetchyTiming
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Collections
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future

class EngineChannelHandler(
    private val appContext: Context
) : MethodChannel.MethodCallHandler {

    // Connected Accounts/Sessions: optional, per-request, per-platform. No
    // session for a URL's platform means zero behavior change from before
    // this existed — see attachSessionCookiesIfAny().
    private val sessionStore = PlatformSessionStore(appContext)

    // General Cookie Manager: optional, per-request, per-arbitrary-domain.
    // Only ever consulted when the URL does not belong to one of the four
    // built-in platforms above — see attachSessionCookiesIfAny().
    private val customCookieStore = CustomCookieStore(appContext)

    /// Every run's plaintext cookie file — see [CookieTempFiles].
    private val cookieTempFiles = CookieTempFiles.of(appContext)

    /// Keeps an engine update and a running download from overlapping — see
    /// [EngineUpdateGate].
    private val engineUpdateGate = EngineUpdateGate()

    private val extractExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    /// Stops an extraction that runs past [ExtractionLimits.TIME_LIMIT_MS].
    private val extractionDeadline = ExtractionDeadline(
        Executors.newSingleThreadScheduledExecutor(),
    )

    // Separate pool so a running download never blocks extraction.
    private val downloadExecutor: ExecutorService = Executors.newCachedThreadPool()

    private val mainHandler = Handler(Looper.getMainLooper())

    private val activeDownloads: MutableSet<String> =
        Collections.synchronizedSet(mutableSetOf<String>())

    /// Downloads whose process is being stopped *on purpose, to be continued*.
    ///
    /// This is the whole of the difference between Pause and Cancel. Both stop
    /// the yt-dlp process the same way — there is only one way to stop it —
    /// and both surface as the same `CanceledException`. Membership here is
    /// what tells the catch block which of the two the user asked for, and so
    /// whether the workspace is kept or thrown away.
    ///
    /// An id is removed the moment it is read, and also when the stop request
    /// turns out to have stopped nothing, so a pause that lost its race can
    /// never leak into a later run of the same job.
    private val pauseRequested: MutableSet<String> =
        Collections.synchronizedSet(mutableSetOf<String>())

    /// Each continuable download's start request, kept natively so Continue
    /// can resume it from a notification without the app. See
    /// [ResumeRequestStore] for what is and is not kept.
    private val resumeRequests = ResumeRequestStore(appContext)

    /// Extraction tokens of downloads started in this process, by id.
    ///
    /// In memory only, with exactly the lifetime of the cache they index: a
    /// background Continue in the same process reuses the extraction, one
    /// after a restart finds nothing here and extracts as it always did. Never
    /// written to disk, so no token outlives the process it means something in.
    private val extractionTokens: MutableMap<String, String> =
        Collections.synchronizedMap(mutableMapOf<String, String>())

    /// One extraction per link, whoever asks. Shared by the share prefetch and
    /// by Dart's own `extractMedia` call — see [ExtractionRequests].
    private val extractionRequests = ExtractionRequests()

    /// The last share's extraction, kept for the main app — see [ShareHandoff].
    private val shareHandoff = ShareHandoff()

    // Single dedicated thread for the one-time engine warm-up (native init
    // + the automatic yt-dlp update check). Kept separate from
    // extractExecutor/downloadExecutor so warm-up itself is never queued
    // behind — or ahead of — an unrelated extraction/download task.
    private val warmupExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    /// Started the moment this handler is constructed (see MainActivity),
    /// i.e. at app/engine startup — not lazily on the user's first Fetch
    /// tap. By the time they actually paste a URL and tap Fetch, this has
    /// usually already finished during ordinary think-time on Home, so
    /// [ensureEngineReady]'s `.get()` returns immediately instead of
    /// blocking. See FetchyTiming checkpoints inside [performEngineWarmup]
    /// (run id "WARMUP" — this is a one-time, process-level operation, not
    /// tied to any single Fetch).
    private val engineWarmup: Future<*> = run {
        FetchyTiming.start(WARMUP_RUN_ID)
        FetchyTiming.checkpoint(WARMUP_RUN_ID, "ENGINE_WARMUP_TASK_CREATED")
        warmupExecutor.submit { performEngineWarmup() }
    }

    @Volatile
    private var engineReady = false

    /// Logged at most once per process — see ENGINE_RUNTIME_VERSION in
    /// [extractAsync].
    @Volatile
    private var runtimeVersionLogged = false

    /// Set by MainActivity so Kotlin can push events back to Dart.
    @Volatile
    var channel: MethodChannel? = null

    /// The share panel's engine channel. Identical to [onMethodCall], except
    /// that every extraction it asks for becomes the share the main app picks
    /// up (see [ShareHandoff]): not just the prefetch, but a retry after a
    /// failure or a link the panel's Dart found itself.
    fun onShareMethodCall(call: MethodCall, result: MethodChannel.Result) {
        // The quality picked in the panel, for Home to open with.
        if (call.method == METHOD_SET_SHARE_CHOICE) {
            ShareChoice.from(call.argument<Any?>("choice"))?.let { (token, choice) ->
                shareHandoff.setChoice(token, choice)
            }
            result.success(null)
            return
        }
        if (call.method == METHOD_EXTRACT_MEDIA) {
            val url = call.argument<String>("url")?.trim()
            if (!url.isNullOrEmpty()) {
                extractAsync(url, call.argument<String>("timingRunId"), result, fromShare = true)
                return
            }
        }
        onMethodCall(call, result)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            METHOD_EXTRACT_MEDIA -> {
                val url = call.argument<String>("url")?.trim()
                if (url.isNullOrEmpty()) {
                    result.error(ERROR_UNSUPPORTED_URL, "No URL provided.", null)
                    return
                }
                val timingRunId = call.argument<String>("timingRunId")
                extractAsync(url, timingRunId, result)
            }

            // Where the app log lives: the no-backup directory, so a log of
            // this device's errors never travels to another one in a backup.
            METHOD_GET_LOG_DIRECTORY -> {
                val dir = File(appContext.noBackupFilesDir, LOG_DIRECTORY)
                result.success(if (dir.isDirectory || dir.mkdirs()) dir.absolutePath else null)
            }

            // Home, coming to the foreground: the link just shared to Fetchy,
            // if any, once. Its Fetch is then served by the share's own
            // extraction (see extractAsync).
            METHOD_TAKE_SHARE_HANDOFF -> {
                result.success(shareHandoff.take(SystemClock.elapsedRealtime()))
            }

            METHOD_CANCEL_EXTRACTION -> {
                val url = call.argument<String>("url")?.trim()
                if (!url.isNullOrEmpty()) cancelExtraction(url)
                result.success(null)
            }

            METHOD_START_DOWNLOAD -> {
                val downloadId = call.argument<String>("downloadId")?.trim()
                val url = call.argument<String>("url")?.trim()
                // May be a plain format id ("22") or a yt-dlp format
                // expression ("137+bestaudio/best"). Dart decides which.
                val formatId = call.argument<String>("formatId")?.trim()

                if (downloadId.isNullOrEmpty() || url.isNullOrEmpty() || formatId.isNullOrEmpty()) {
                    result.error(ERROR_DOWNLOAD_FAILED, "Missing download parameters.", null)
                    return
                }

                // Every resume, from every entry point — Continue on a card,
                // in the preview, on Home, or on the notification — arrives
                // here with resume set. So this is where the download's claim
                // on its selection is restored, once, for all of them.
                //
                // It has to be: claims are held in memory, so after a process
                // restart none exist, and a download continued from the app
                // used to run with its selection unclaimed — free for another
                // job to start the same media alongside it.
                //
                // Same download id, same selection key — the one Dart derives
                // from the persisted job, or failing that the one recorded with
                // the saved request. A plain claim, so it is idempotent while
                // this download already holds it and never takes the selection
                // from another download that legitimately owns it; the start
                // then confirms it, exactly as for a fresh start.
                if (call.argument<Boolean>("resume") == true) {
                    val key = call.argument<String>("selectionKey")?.trim()?.takeIf { it.isNotEmpty() }
                        ?: resumeRequests.load(downloadId)?.selectionKey
                    if (key != null && !DownloadRegistry.claimSelection(key, downloadId).granted) {
                        result.error(
                            ERROR_DOWNLOAD_FAILED,
                            "This selection is already being downloaded.",
                            null,
                        )
                        return
                    }
                }

                if (!activeDownloads.add(downloadId)) {
                    result.error(ERROR_DOWNLOAD_FAILED, "Download already running.", null)
                    return
                }

                // Before a single event of the new run can be emitted, so no
                // event of it is ever mistaken for the paused run's. Covers
                // both Continue and a fresh start of the same id.
                DownloadRegistry.forgetPaused(downloadId)

                // What a background Continue will need, recorded at the one
                // moment the engine has accepted exactly these arguments for
                // this id. Best-effort: a write that fails costs only the
                // ability to continue from the notification, never this start.
                rememberStartRequest(downloadId, call)

                // Whichever screen started it, the shared media is now being
                // downloaded; Home should not open its preview again.
                shareHandoff.downloadStarted(
                    key = ShareUrl.keyFor(url),
                    extractionToken = call.argument<String>("extractionToken")?.trim(),
                )

                // Where the user wants the finished file to land. Absent or
                // malformed input degrades to the plain Android default —
                // see StorageSettings.fromArgument.
                val storageSettings = StorageSettings.fromArgument(call.argument<Any?>("storage"))

                // Optional Download Options (filename override, audio
                // metadata). Absent/malformed input degrades to
                // DownloadOptions.NONE — the exact same as today's
                // behavior with no options at all.
                val downloadOptions = DownloadOptions.fromArgument(call.argument<Any?>("downloadOptions"))

                // 1-based position of the entry the user actually previewed,
                // when extraction returned several. Absent for ordinary
                // single-video URLs — and then the yt-dlp invocation below is
                // left exactly as it was. Read as Number because the channel
                // codec may deliver a Dart int as either Int or Long.
                val playlistIndex = (call.argument<Number>("playlistIndex"))
                    ?.toInt()
                    ?.takeIf { it >= 1 }

                // A display title for the notification. Only the media title
                // the user already chose to download — never the URL.
                DownloadRegistry.setTitle(
                    downloadId,
                    call.argument<String>("title")?.trim(),
                )

                // Acknowledge immediately; the download reports via events.
                // Dart has already armed its event filter with this id
                // before invoking, so a STARTED event emitted before this
                // ack resolves cannot be lost.
                result.success(null)
                downloadAsync(
                    downloadId,
                    url,
                    formatId,
                    storageSettings,
                    downloadOptions,
                    playlistIndex,
                    // Continue an interrupted job: its workspace is kept and
                    // yt-dlp picks the partial back up, rather than the
                    // workspace being cleared for a fresh start.
                    resume = call.argument<Boolean>("resume") == true,
                    // Opaque handle to the extraction the preview came from.
                    // Absent (older caller, or a resume) means the download
                    // extracts from the URL exactly as it always has.
                    extractionToken = call.argument<String>("extractionToken")?.trim()
                )
            }

            METHOD_CANCEL_DOWNLOAD -> {
                val downloadId = call.argument<String>("downloadId")?.trim()
                if (downloadId.isNullOrEmpty()) {
                    result.success(false)
                    return
                }
                val canceled = try {
                    YoutubeDL.getInstance().destroyProcessById(downloadId)
                } catch (throwable: Throwable) {
                    Log.e(TAG, "cancel failed", throwable)
                    false
                }
                // Nothing running under that id: it may be a paused download,
                // which is cancelled the same way the notification cancels it
                // — partial discarded, and a cancellation reported so its
                // notification turns into "Download cancelled" in place
                // rather than simply vanishing.
                result.success(canceled || cancelStoppedDownload(downloadId))
            }

            METHOD_CLAIM_SELECTION -> {
                val key = call.argument<String>("selectionKey")?.trim()
                val downloadId = call.argument<String>("downloadId")?.trim()
                if (key.isNullOrEmpty() || downloadId.isNullOrEmpty()) {
                    // Without both there is nothing to claim. Reported as
                    // granted so a missing argument can never block a
                    // download; the Dart store's own check still applies.
                    result.success(mapOf("owner" to null, "displaced" to null))
                    return
                }
                val outcome = DownloadRegistry.claimSelection(
                    key,
                    downloadId,
                    confirmed = call.argument<Boolean>("confirmed") == true,
                )
                // A map rather than a bare owner id: a grant that displaced an
                // expired claim has to say so, because the caller — not this
                // side — can tell whether the displaced claimant left a job
                // behind.
                result.success(
                    mapOf(
                        "owner" to outcome.owner,
                        "displaced" to outcome.displaced,
                    )
                )
            }

            METHOD_RELEASE_SELECTION -> {
                val downloadId = call.argument<String>("downloadId")?.trim()
                if (!downloadId.isNullOrEmpty()) {
                    DownloadRegistry.releaseSelection(downloadId)
                }
                result.success(null)
            }

            METHOD_PAUSE_DOWNLOAD -> {
                val downloadId = call.argument<String>("downloadId")?.trim()
                if (downloadId.isNullOrEmpty()) {
                    result.success(false)
                    return
                }
                result.success(pauseDownloadById(downloadId))
            }

            METHOD_ACTIVE_DOWNLOADS -> {
                // The live truth, straight from the process-scoped registry.
                // Dart cannot work this out from its own persisted state:
                // a job left "downloading" in storage may be running right
                // now (possibly started by the share panel's Flutter engine,
                // whose store instance is a different isolate) or may belong
                // to a process Android killed.
                result.success(DownloadRegistry.activeJobIds().toList())
            }

            METHOD_REPORT_INTERRUPTED -> {
                // Dart has worked out, from its persisted record, that this
                // job was running when a previous process ended. Native is
                // the only side that can act on the notification, and Dart is
                // the only side that knows the job existed at all.
                val downloadId = call.argument<String>("downloadId")?.trim()
                if (!downloadId.isNullOrEmpty()) {
                    DownloadRegistry.reportInterrupted(
                        downloadId,
                        call.argument<String>("title")?.trim(),
                        call.argument<Boolean>("resumable") == true,
                    )
                }
                result.success(null)
            }

            METHOD_TAKE_OUTCOMES -> {
                // How these jobs actually ended, recorded natively at the
                // time. Lets Dart settle a job that finished while no Flutter
                // engine was attached, instead of calling it interrupted.
                val ids = call.argument<List<String>>("downloadIds").orEmpty()
                result.success(DownloadRegistry.takeOutcomes(ids))
            }

            METHOD_DISCARD_DOWNLOAD -> {
                val downloadId = call.argument<String>("downloadId")?.trim()
                // Never under a running download. Dart only dismisses jobs it
                // believes finished, but a second Flutter engine can briefly
                // hold a stale view of a job the other one just started.
                val running = downloadId != null &&
                    (activeDownloads.contains(downloadId) || DownloadRegistry.isActive(downloadId))
                if (!downloadId.isNullOrEmpty() && !running) {
                    discardWorkspace(downloadId)
                    forgetStartRequest(downloadId)
                    // The job is gone, so its notification is now a lie. This
                    // covers dismissing an interrupted job and cancelling a
                    // paused one: neither has a process whose exit would
                    // otherwise have cleared it.
                    DownloadRegistry.forgetNotification(downloadId)
                }
                result.success(null)
            }

            METHOD_PRUNE_WORKSPACES -> {
                // The argument is the whole point: it carries the ids of
                // every persisted job, so its *presence* is the proof that
                // Dart has loaded its records. A call without it is a call
                // whose safety cannot be established, and it prunes nothing.
                val knownJobIds = call.argument<List<String>>("knownJobIds")
                if (knownJobIds == null) {
                    Log.w(TAG, "prune called without a job list; ignoring")
                    result.success(0)
                } else {
                    result.success(pruneOrphanWorkspaces(knownJobIds))
                }
            }

            METHOD_UPDATE_YTDLP -> updateYtDlpAsync(result)
            METHOD_GET_YTDLP_VERSION -> getYtDlpVersionAsync(result)

            else -> result.notImplemented()
        }
    }

    // ---------------------------------------------------------------- download

    private fun downloadAsync(
        downloadId: String,
        url: String,
        formatId: String,
        storageSettings: StorageSettings,
        downloadOptions: DownloadOptions,
        playlistIndex: Int?,
        resume: Boolean,
        extractionToken: String?
    ) {
        try {
        downloadExecutor.execute {
            // Waits while an engine update is replacing yt-dlp, and keeps any
            // update out for as long as this run is using it.
            engineUpdateGate.whileDownloading {
            try {
                // This download is genuinely under way now, which is what
                // makes its claim on the selection final. Confirmed here
                // rather than in the channel call that asked for it, so that
                // everything which could still go wrong between the two —
                // argument parsing, a rejected submission, a shut-down
                // executor — leaves the claim provisional and lapsing, not
                // confirmed with nothing behind it.
                DownloadRegistry.confirmSelection(downloadId)

                // A fresh start must not inherit a previous attempt's
                // partial: the format may differ, and yt-dlp would happily
                // continue the wrong stream. A resume must keep it — that
                // partial is the entire point.
                if (!resume) clearWorkspace(downloadId)
                // Emitted before engine init on purpose: the first cold-start
                // init unzips Python and FFmpeg, which can take several
                // seconds with no other feedback otherwise.
                emit(downloadId, STATUS_STARTED)

                ensureEngineReady()

                // TEMPORARY: one line each at start and at yt-dlp's exit, so a
                // cold share-started run can be compared with a warm in-app
                // one even when both succeed.
                PostprocessDiagnostics.logProcessState(appContext, "download-start", downloadId)

                downloadFormat(
                    downloadId,
                    url,
                    formatId,
                    storageSettings,
                    downloadOptions,
                    playlistIndex,
                    extractionToken
                )
            } catch (canceled: YoutubeDL.CanceledException) {
                // The process was stopped on purpose. Which purpose decides
                // what happens to the bytes on disk, and only the user knows:
                // Pause keeps them, Cancel does not.
                finishStoppedDownload(downloadId)
            } catch (interrupted: InterruptedException) {
                finishStoppedDownload(downloadId)
                Thread.currentThread().interrupt()
            } catch (throwable: Throwable) {
                // A pause that surfaced as something other than
                // CanceledException is still a pause. Checked before the
                // failure path so stopping the process is never reported as
                // "Download failed", and — far more importantly — so the
                // partial the user expects to continue from is kept.
                if (takePauseRequest(downloadId)) {
                    Log.i(TAG, "paused via ${throwable.javaClass.simpleName}")
                    emit(downloadId, STATUS_PAUSED)
                } else {
                    Log.e(TAG, "download failed", throwable)
                    emit(
                        downloadId,
                        STATUS_FAILED,
                        errorCode = classify(throwable),
                        errorMessage = throwable.message ?: "Download failed."
                    )
                }
            } finally {
                activeDownloads.remove(downloadId)
                // Nothing of this run may outlive it. A flag still set here
                // belongs to a pause that arrived too late to stop anything.
                pauseRequested.remove(downloadId)
            }
            }
        }
        } catch (throwable: Throwable) {
            // The run never started — a rejected submission, an executor shut
            // down for process exit. Nothing else will clean up after it, so
            // the id is released here and the failure is reported, which is
            // also what frees the selection for another attempt.
            Log.e(TAG, "could not start the download", throwable)
            activeDownloads.remove(downloadId)
            pauseRequested.remove(downloadId)
            DownloadRegistry.releaseSelection(downloadId)
            emit(
                downloadId,
                STATUS_FAILED,
                errorCode = ERROR_DOWNLOAD_FAILED,
                errorMessage = "The download could not be started.",
            )
        }
    }

    /// One yt-dlp process for the whole job. When [formatId] is a "+"
    /// expression, yt-dlp downloads the streams and merges them internally
    /// using its own FFmpeg — we never orchestrate that ourselves.
    private fun downloadFormat(
        downloadId: String,
        url: String,
        formatId: String,
        storageSettings: StorageSettings,
        downloadOptions: DownloadOptions,
        playlistIndex: Int?,
        extractionToken: String?
    ) {
        // A custom filename replaces only the base name — %(ext)s is kept
        // so yt-dlp still picks the correct extension itself. A literal
        // "%" in the user's text is escaped first so it can never be
        // misread as the start of a yt-dlp template reference.
        //
        // Video mode has a dedicated "Filename" field (downloadOptions
        // .filename). Audio mode has no separate filename field — the
        // "Song title" the user edits doubles as the output name too,
        // exactly like the video field does; falling back to it here is
        // what makes that happen (previously this only ever looked at
        // .filename, so an audio-only title edit never renamed the file).
        val customBaseName = downloadOptions.filename ?: downloadOptions.audioTitle
        val baseName = customBaseName?.replace("%", "%%") ?: "%(title)s"

        // One directory per job, so a partial belongs unambiguously to the
        // job that can resume it, and two downloads whose titles collide
        // cannot overwrite each other's work.
        val workspace = resolveJobWorkspace(downloadId)
        val template = File(workspace, "$baseName.%(ext)s").absolutePath

        val result = runWithExtractionReuse(
            downloadId,
            url,
            formatId,
            template,
            workspace,
            downloadOptions,
            playlistIndex,
            extractionToken
        )

        PostprocessDiagnostics.logProcessState(appContext, "ytdlp-finished", downloadId)

        when (result) {
            is YtDlpDownloadResult.Success ->
                publishAndFinish(downloadId, result.file, storageSettings, downloadOptions)

            is YtDlpDownloadResult.Failure -> {
                PostprocessDiagnostics.captureIfPostprocessing(
                    appContext,
                    downloadId,
                    workspace,
                    formatId,
                    lastStageLine = null,
                    mergedDestination = null,
                    rawError = result.message,
                )
                emit(
                    downloadId,
                    STATUS_FAILED,
                    errorCode = ERROR_DOWNLOAD_FAILED,
                    errorMessage = result.message
                )
            }
        }
    }

    private sealed class YtDlpDownloadResult {
        data class Success(val file: File) : YtDlpDownloadResult()
        data class Failure(val message: String) : YtDlpDownloadResult()
    }

    private fun runYtDlpDownload(
        downloadId: String,
        url: String,
        formatId: String,
        outputTemplate: String,
        workspace: File,
        downloadOptions: DownloadOptions,
        playlistIndex: Int?,
        reusedInfoJson: String? = null
    ): YtDlpDownloadResult {
        // DIAGNOSTIC — kept from the previous investigation, unrelated to
        // this change.
        Log.d(TAG, "starting yt-dlp format=$formatId")

        var intermediateDestination: String? = null
        var mergedDestination: String? = null
        var convertedDestination: String? = null
        // Reports the conversion's progress once yt-dlp starts it.
        var conversionWatch: ConversionProgress.Watch? = null
        var lastEmit = 0L
        var lastProgress = -1f
        var lastTotalBytes: Long? = null
        var lastSpeedBytesPerSecond: Long? = null

        // The last yt-dlp post-processor line seen ("[Merger] Merging formats
        // into …"). Only used to say *which* post-processor failed.
        var lastStageLine: String? = null

        var sessionCookieFile: File? = null
        var reusedInfoJsonFile: File? = null

        // The only difference between the two paths is what yt-dlp starts
        // from. Every option below — format expression, output template,
        // playlist item, subtitles, the session cookie file — is added
        // identically either way, so no download setting can diverge.
        //
        // With a reused info dict there is no positional URL: yt-dlp ignores
        // URLs alongside --load-info-json anyway, and omitting it avoids a
        // warning in stderr (which feeds error classification).
        val request = (
            if (reusedInfoJson != null) YoutubeDLRequest(emptyList<String>())
            else YoutubeDLRequest(url)
        ).apply {
            applyTikTokAppApiWorkaround(url)
            // Kept on the reuse path too: the cookie jar still has to carry
            // the user's session for the media requests themselves.
            sessionCookieFile = attachSessionCookiesIfAny(this, url)
            if (reusedInfoJson != null) {
                val file = writeReusedInfoJson(downloadId, reusedInfoJson)
                reusedInfoJsonFile = file
                addOption("--load-info-json", file.absolutePath)
            }
            addOption("-f", formatId)
            addOption("-o", outputTemplate)
            // The container the app showed for this merge, so the file is that
            // format rather than whatever yt-dlp would pick for the pair.
            // Ignored by yt-dlp when nothing is merged.
            downloadOptions.mergeOutputFormat?.let { addOption("--merge-output-format", it) }
            // Strips characters invalid on FAT/exFAT while preserving
            // non-Latin titles, unlike --restrict-filenames which would
            // flatten Arabic to nothing.
            addOption("--windows-filenames")
            addOption("--trim-filenames", TRIM_FILENAME_LENGTH.toString())
            addOption("--no-playlist")
            // --no-playlist is only honored by extractors that check it.
            // Generic-style extractors return every entry they found in the
            // page regardless, and when those entries share one format id
            // (Snapchat does: all "0"), `-f <id>` matches all of them and a
            // single failing entry fails the whole job. Naming the exact
            // entry the user previewed is what makes the download resolve to
            // that one item.
            //
            // Only ever set from a playlist_index the extraction itself
            // reported, so a single-video URL — where it is absent — is
            // downloaded with the identical arguments as before.
            if (playlistIndex != null) {
                addOption("--playlist-items", playlistIndex.toString())
            }
            addOption("--no-mtime")
            // Direct yt-dlp's own intermediate files — the .part file,
            // fragments, the .ytdl fragment index, subtitle intermediates —
            // into this job's workspace. Two reasons, both load-bearing:
            //
            // 1. Python's tempfile otherwise falls back to /tmp, a read-only
            //    filesystem root on Android:
            //      [Errno 30] Read-only file system: '/tmpXXXXXX.tmp'
            //    which is why this option existed in the first place.
            // 2. It used to point at cacheDir, and cacheDir is the first
            //    thing Android reclaims under storage pressure. A partial
            //    that can evaporate between the process dying and the user
            //    pressing Continue is not something resume can be built on.
            //    getExternalFilesDir is app-private, survives process death,
            //    and is cleared only when Fetchy or the user clears it.
            //
            // This does NOT affect the final output path, which -o controls.
            addOption("--paths", "temp:${workspace.absolutePath}")

            // yt-dlp resumes by default; stating it makes that a decision
            // rather than a default that could change underneath us. With the
            // partial and its sidecar index both in the workspace, a repeat
            // invocation continues where the last one stopped.
            addOption("--continue")

            // Fragmented streams (HLS/DASH) are otherwise fetched one fragment
            // at a time, and each fragment costs a full request round trip —
            // which, not bandwidth, is what limits them. Benchmarked on device
            // with this exact bundled yt-dlp, same video, same reused
            // extraction, both orders: a 316-fragment 480p HLS stream took 42-55s
            // at 1, 22-23s at 2, 14s at 4, and 14s at 8. Four is where the gain
            // stops; eight only added CPU. Every run produced a byte-identical
            // file (same MD5) with no retries, HTTP errors or 429s.
            //
            // Applied unconditionally on purpose: yt-dlp uses this only in its
            // dash/hlsnative fragment downloaders, so a single-file HTTPS
            // download is untouched — confirmed by a control run whose output
            // and speed were identical with 1 and with 8. Leaving it
            // unconditional avoids Fetchy having to second-guess the protocol
            // of the selected format.
            addOption("--concurrent-fragments", "4")

            // Audio conversion (MP3), only when the user picked a conversion
            // output: yt-dlp's own extract-audio post-processor, run with the
            // bundled FFmpeg after the download finishes. See
            // DownloadOptions.conversionArguments.
            for ((option, value) in downloadOptions.conversionArguments()) {
                if (value == null) addOption(option) else addOption(option, value)
            }

            // Advanced Download Options: Subtitles. Only ever set from a
            // real language code this exact media's own `subtitles`/
            // `automatic_captions` reported — see DownloadOptions.kt and
            // the Dart-side subtitle picker. --embed-subs is yt-dlp's own
            // well-established mechanism (requires ffmpeg, which is
            // already bundled and already used for merging); it embeds the
            // track into mp4/mkv/webm outputs and removes the standalone
            // subtitle file it downloads as an intermediate step, so the
            // publish step below still sees exactly one final file, same
            // as every other download. Nothing here re-encodes video or
            // audio — this is a container-level mux, identical in kind to
            // yt-dlp's own existing merge step.
            downloadOptions.subtitleLanguage?.let { language ->
                if (downloadOptions.subtitleIsAutomatic) {
                    addOption("--write-auto-subs")
                } else {
                    addOption("--write-subs")
                }
                addOption("--sub-langs", language)
                addOption("--embed-subs")
            }
        }

        try {
        // Four positional args: the two execute() overloads both end in
        // `callback`, so a trailing lambda is ambiguous.
        val response = try {
        YoutubeDL.getInstance().execute(
            request,
            downloadId,
            false
        ) { progress: Float, etaSeconds: Long, line: String ->
            // DIAGNOSTIC — kept from the previous investigation, unrelated
            // to this change.
            Log.d(TAG, "yt-dlp: $line")
            if (PostprocessDiagnostics.isStageLine(line)) lastStageLine = line.trim()

            DESTINATION_REGEX.find(line)?.let { intermediateDestination = it.groupValues[1].trim() }
            ALREADY_DOWNLOADED_REGEX.find(line)?.let { intermediateDestination = it.groupValues[1].trim() }
            // For a "+" format expression, this line reports the true final
            // file after yt-dlp merges the intermediate streams. It must win
            // over any [download] Destination: line seen before or after it —
            // those point at streams yt-dlp deletes post-merge.
            MERGER_REGEX.find(line)?.let { mergedDestination = it.groupValues[1].trim() }
            // After a conversion, the converted file is the only one left.
            DownloadOptions.EXTRACT_AUDIO_DESTINATION_REGEX.find(line)?.let {
                val converted = it.groupValues[1].trim()
                convertedDestination = converted
                if (conversionWatch == null) {
                    conversionWatch = ConversionProgress.Watch(
                        File(converted),
                        downloadOptions.expectedConvertedBytes,
                    ) { percent ->
                        emit(downloadId, STATUS_CONVERTING, progress = percent?.toFloat())
                    }.start()
                }
            }
            // From here on the download is done; a progress line would put
            // the bar back to "downloading 100%" over the conversion.
            if (conversionWatch != null) return@execute

            // The raw line already carries the byte totals and the transfer
            // rate that the library's callback does not expose, so they are
            // read from it rather than measured or estimated here.
            TOTAL_SIZE_REGEX.find(line)?.let {
                parseByteSize(it.groupValues[1], it.groupValues[2])?.let { bytes ->
                    lastTotalBytes = bytes
                }
            }
            SPEED_REGEX.find(line)?.let {
                lastSpeedBytesPerSecond =
                    parseByteSize(it.groupValues[1], it.groupValues[2])
            }

            val now = System.currentTimeMillis()
            val movedEnough = progress - lastProgress >= PROGRESS_STEP
            val waitedEnough = now - lastEmit >= PROGRESS_INTERVAL_MS

            if (movedEnough || waitedEnough) {
                lastEmit = now
                lastProgress = progress
                emit(
                    downloadId,
                    STATUS_RUNNING,
                    progress = progress,
                    etaSeconds = etaSeconds,
                    totalBytes = lastTotalBytes,
                    speedBytesPerSecond = lastSpeedBytesPerSecond
                )
            }
        }
        } catch (failure: YoutubeDLException) {
            // Observed, then rethrown untouched: the failure is reported
            // exactly as before. yt-dlp keeps only FFmpeg's last line
            // ("Conversion failed!"); this records the evidence that says why.
            PostprocessDiagnostics.captureIfPostprocessing(
                appContext,
                downloadId,
                workspace,
                formatId,
                lastStageLine,
                mergedDestination,
                failure.message,
            )
            throw failure
        }

        if (mergedDestination == null) {
            mergedDestination = MERGER_REGEX.find(response.out)?.groupValues?.get(1)?.trim()
        }
        if (convertedDestination == null) {
            convertedDestination = DownloadOptions.EXTRACT_AUDIO_DESTINATION_REGEX
                .find(response.out)?.groupValues?.get(1)?.trim()
        }
        if (intermediateDestination == null) {
            intermediateDestination = DESTINATION_REGEX.find(response.out)
                ?.groupValues?.get(1)?.trim()
                ?: ALREADY_DOWNLOADED_REGEX.find(response.out)
                    ?.groupValues?.get(1)?.trim()
        }

        // The merger line, when present, is always the authoritative final
        // file — this is what prevents an intermediate video-only or
        // audio-only file from ever being published. A conversion comes
        // after everything else, so its output outranks both. When the
        // source is already in the target format yt-dlp converts nothing and
        // prints no such line; the downloaded file is then the result.
        val destination = convertedDestination ?: mergedDestination ?: intermediateDestination

        // DIAGNOSTIC — kept from the previous investigation, unrelated to
        // this change.
        Log.d(
            TAG,
            "yt-dlp finished: exitCode=${response.exitCode} " +
                "intermediateDestination=$intermediateDestination " +
                "mergedDestination=$mergedDestination " +
                "convertedDestination=$convertedDestination"
        )
        Log.d(TAG, "yt-dlp response.out:\n${response.out}")
        Log.d(TAG, "yt-dlp response.err:\n${response.err}")

        val failure = describeFailure(response, destination)
        return when {
            failure != null -> YtDlpDownloadResult.Failure(failure)
            destination == null -> YtDlpDownloadResult.Failure(
                "The download finished but its output file could not be located."
            )
            else -> {
                // The conversion is done; the size is now the converted
                // file's, which is what the finished download should state.
                if (convertedDestination != null) {
                    emit(
                        downloadId,
                        STATUS_CONVERTING,
                        progress = 100f,
                        totalBytes = File(destination).length().takeIf { it > 0 },
                    )
                }
                YtDlpDownloadResult.Success(File(destination))
            }
        }
        } finally {
            conversionWatch?.stop()
            cookieTempFiles.release(sessionCookieFile)
            // Can carry request cookies captured during extraction; it exists
            // only for the lifetime of this one yt-dlp run.
            reusedInfoJsonFile?.delete()
        }
    }

    /// Runs the download from the preview's own extraction when that is safe,
    /// and from the URL otherwise — at most once each.
    ///
    /// Tracked in logcat under [TAG] as `download-source=OPTIMIZED` or
    /// `download-source=FALLBACK_REEXTRACTION reason=…`, for later
    /// measurement. Never shown to the user.
    private fun runWithExtractionReuse(
        downloadId: String,
        url: String,
        formatId: String,
        outputTemplate: String,
        workspace: File,
        downloadOptions: DownloadOptions,
        playlistIndex: Int?,
        extractionToken: String?
    ): YtDlpDownloadResult {
        val decision = ExtractionCache.lookup(extractionToken, url)

        if (decision !is ReuseDecision.Hit) {
            val reason = (decision as ReuseDecision.Miss).reason
            Log.i(TAG, "[$downloadId] download-source=FALLBACK_REEXTRACTION reason=$reason")
            return runYtDlpDownload(
                downloadId, url, formatId, outputTemplate, workspace, downloadOptions, playlistIndex
            )
        }

        Log.i(TAG, "[$downloadId] download-source=OPTIMIZED")

        val failureMessage: String = try {
            when (val optimized = runYtDlpDownload(
                downloadId, url, formatId, outputTemplate, workspace, downloadOptions, playlistIndex,
                reusedInfoJson = decision.entry.infoJson
            )) {
                is YtDlpDownloadResult.Success -> return optimized
                is YtDlpDownloadResult.Failure -> {
                    if (!shouldFallBackToReExtraction(optimized.message)) return optimized
                    optimized.message
                }
            }
        } catch (failure: YoutubeDLException) {
            // Cancellation is YoutubeDL.CanceledException, a different type,
            // so it propagates past this untouched and is never retried.
            if (!shouldFallBackToReExtraction(failure.message)) throw failure
            failure.message.orEmpty()
        }

        // Exactly one retry, from the URL — the path every download took
        // before reuse existed. It cannot loop: the entry is evicted first, and
        // this path never consults the cache again.
        ExtractionCache.evict(extractionToken)
        Log.w(
            TAG,
            "[$downloadId] download-source=FALLBACK_REEXTRACTION reason=optimized-failed " +
                "detail=${failureMessage.lineSequence().lastOrNull { it.isNotBlank() }?.take(160)}"
        )

        // A clean start: whatever the optimized attempt left may belong to
        // links that are no longer valid.
        clearWorkspace(downloadId)
        resolveJobWorkspace(downloadId)

        return runYtDlpDownload(
            downloadId, url, formatId, outputTemplate, workspace, downloadOptions, playlistIndex
        )
    }

    /// App-private internal storage, never the shared-storage workspace.
    private fun writeReusedInfoJson(downloadId: String, infoJson: String): File {
        val dir = File(appContext.cacheDir, REUSED_INFO_DIR).apply { mkdirs() }
        val file = File(dir, "${sanitizeJobDirectoryName(downloadId)}.info.json")
        file.writeText(infoJson, Charsets.UTF_8)
        return file
    }

    /// Copies the completed temporary file into shared storage, per
    /// [storageSettings], and only then removes the temporary source. On any
    /// publication failure the temporary file is deliberately left in place
    /// so nothing is lost.
    private fun publishAndFinish(
        downloadId: String,
        tempFile: File,
        storageSettings: StorageSettings,
        downloadOptions: DownloadOptions
    ) {
        // Optional, local, and a no-op unless downloadOptions actually
        // carries audio metadata or artwork — see DownloadPostProcessor.
        // Runs on the private temp copy, before publishing, so the file
        // that reaches shared storage already has it.
        val postProcessResult = DownloadPostProcessor.applyIfNeeded(appContext, tempFile, downloadOptions)
        val processedFile = postProcessResult.file

        when (val outcome = MediaStorePublisher.publish(appContext, processedFile, storageSettings)) {
            is PublishOutcome.Success -> {
                if (!processedFile.delete()) {
                    Log.w(TAG, "Published but could not delete ${processedFile.absolutePath}")
                }

                // The job is finished and its bytes are in shared storage;
                // anything left in the workspace is now dead weight, and there
                // is nothing left to continue.
                clearWorkspace(downloadId)
                forgetStartRequest(downloadId)

                emit(
                    downloadId,
                    STATUS_COMPLETED,
                    progress = 100f,
                    outputPath = outcome.displayPath,
                    outputUri = outcome.uri,
                    // The download itself always succeeded by this point —
                    // this is only ever a soft, non-fatal note (e.g.
                    // artwork not supported for this container), never an
                    // error. Null on the common path where nothing needs
                    // explaining.
                    warningMessage = postProcessResult.artworkWarning
                )
            }

            is PublishOutcome.Failure -> {
                Log.e(TAG, "publication failed: ${outcome.message}")
                emit(
                    downloadId,
                    STATUS_FAILED,
                    errorCode = ERROR_STORAGE_PUBLISH_FAILED,
                    errorMessage = outcome.message
                )
            }
        }
    }

    /// Returns null when the download genuinely succeeded, otherwise a
    /// human-readable reason. execute() normally throws on a non-zero exit,
    /// but ignoreErrors can let one through, so it is checked explicitly.
    private fun describeFailure(
        response: YoutubeDLResponse,
        destination: String?
    ): String? {
        if (response.exitCode != 0) {
            val detail = response.err.trim().ifEmpty { response.out.trim() }
            return if (detail.isEmpty()) {
                "yt-dlp exited with code ${response.exitCode}."
            } else {
                detail.takeLast(MAX_ERROR_CHARS)
            }
        }

        if (destination == null) return null

        val file = File(destination)
        if (!file.exists()) {
            return "Download reported success but no file was written to $destination"
        }
        if (file.length() <= 0L) {
            return "Download reported success but the file is empty: $destination"
        }

        return null
    }

    /// App-private staging area. yt-dlp needs a real filesystem path, so the
    /// file is written here first and copied into MediaStore afterwards.
    private fun resolveTempDirectory(): File {
        val base = appContext.getExternalFilesDir(null) ?: appContext.filesDir
        val dir = File(base, "downloads")
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    /// This job's own directory inside the staging area.
    ///
    /// Deterministic from the download id alone, which is what lets a later
    /// process — after an OEM task kill — find the partial belonging to a job
    /// it has only read back from storage.
    private fun resolveJobWorkspace(downloadId: String): File {
        val dir = File(resolveTempDirectory(), sanitizeJobDirectoryName(downloadId))
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    /// Download ids are generated by Fetchy itself, but this becomes a
    /// filesystem path: anything not plainly safe is replaced rather than
    /// trusted.
    private fun sanitizeJobDirectoryName(downloadId: String): String =
        downloadId
            .map { if (it.isLetterOrDigit() || it == '_' || it == '-') it else '_' }
            .joinToString("")
            .take(64)
            .ifEmpty { "job" }

    /// Throws away everything a job left behind.
    ///
    /// Called when a download is published, cancelled, restarted or dismissed
    /// by the user — never merely because a process died, which is the one
    /// case where the partial is the thing worth keeping.
    private fun clearWorkspace(downloadId: String) {
        try {
            val dir = File(resolveTempDirectory(), sanitizeJobDirectoryName(downloadId))
            if (dir.exists()) dir.deleteRecursively()
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not clear the workspace for $downloadId", throwable)
        }
    }

    /// Channel-facing name for [clearWorkspace], used when Dart drops a job.
    private fun discardWorkspace(downloadId: String) = clearWorkspace(downloadId)

    /// Stops a running download, intending to continue it later.
    ///
    /// Not a cosmetic state: this stops the real yt-dlp process, exactly as
    /// Cancel does, because a paused download that kept downloading would be
    /// a lie. What makes it a pause rather than a cancel is the flag set
    /// first, which the catch block reads to decide the partial's fate.
    ///
    /// Idempotent. A second Pause, a Pause after the download has finished, a
    /// Pause for an id that was never running: `destroyProcessById` reports
    /// that it stopped nothing, the flag is withdrawn again, and the answer is
    /// false. Nothing is emitted and nothing on disk is touched.
    fun pauseDownloadById(downloadId: String): Boolean {
        pauseRequested.add(downloadId)

        val stopped = try {
            YoutubeDL.getInstance().destroyProcessById(downloadId)
        } catch (throwable: Throwable) {
            Log.e(TAG, "pause failed", throwable)
            false
        }

        if (!stopped) {
            // Stopped nothing, so no catch block will run for this request and
            // the flag would otherwise sit there waiting to turn an unrelated
            // later failure into a pause.
            pauseRequested.remove(downloadId)
            Log.i(TAG, "pause had nothing to stop")
        }
        return stopped
    }

    /// Reads and clears this download's pause intent. True at most once per
    /// request, which is what makes the paused/cancelled decision unambiguous
    /// even when two stop requests race.
    private fun takePauseRequest(downloadId: String): Boolean =
        pauseRequested.remove(downloadId)

    /// The end of a download whose process was stopped deliberately.
    ///
    /// The only place in the whole lifecycle where a partial's fate depends on
    /// intent rather than on outcome.
    private fun finishStoppedDownload(downloadId: String) {
        if (takePauseRequest(downloadId)) {
            // Paused: everything on disk is exactly what Continue needs.
            Log.i(TAG, "paused, keeping the workspace")
            emit(downloadId, STATUS_PAUSED)
        } else {
            // Cancelled: the user is not coming back to this partial, so it
            // goes now rather than sitting in app storage indefinitely.
            clearWorkspace(downloadId)
            forgetStartRequest(downloadId)
            emit(downloadId, STATUS_CANCELED)
        }
    }

    /// Removes workspaces whose job no longer exists anywhere.
    ///
    /// A workspace normally goes away with its job: on cancel, on restart, on
    /// publish, on dismissal. What this covers is the one case none of those
    /// reach — a job record that is simply gone, by far most plausibly because
    /// the user cleared Fetchy's storage while a partial sat in its
    /// app-private files. Nothing addresses that directory by id ever again,
    /// so without this it would stay for the lifetime of the install.
    ///
    /// Scans exactly one directory, Fetchy's own staging root, non-recursively,
    /// and delegates every decision to [WorkspaceJanitor]. Entirely
    /// best-effort: any failure is logged and abandoned, because reclaiming
    /// storage is never worth interfering with a download.
    ///
    /// Returns how many directories were removed, for the caller's log.
    private fun pruneOrphanWorkspaces(knownJobIds: List<String>): Int {
        return try {
            val root = resolveTempDirectory()
            val entries = root.listFiles()
            if (entries == null) {
                // Unreadable root: an unknown state, so nothing is touched.
                Log.w(TAG, "could not list the download staging root")
                return 0
            }

            val known = knownJobIds.toSet()
            // Live jobs come from both of the places that know: this handler's
            // own in-flight set and the process-wide registry, which also sees
            // downloads the share panel's engine started.
            val active = activeDownloads.toSet() + DownloadRegistry.activeJobIds()
            val now = System.currentTimeMillis()

            var removed = 0
            for (entry in entries) {
                if (!entry.isDirectory) continue
                val orphan = WorkspaceJanitor.isOrphan(
                    directoryName = entry.name,
                    knownJobIds = known,
                    activeJobIds = active,
                    lastModifiedAtMs = entry.lastModified(),
                    nowMs = now,
                )
                if (!orphan) continue

                if (entry.deleteRecursively()) {
                    // A workspace with no job has no continuation either.
                    forgetStartRequest(entry.name)
                    removed++
                    Log.i(TAG, "removed an orphaned workspace: ${entry.name}")
                } else {
                    Log.w(TAG, "could not remove the orphaned workspace ${entry.name}")
                }
            }
            removed
        } catch (throwable: Throwable) {
            Log.w(TAG, "orphan workspace sweep failed", throwable)
            0
        }
    }

    private fun emit(
        downloadId: String,
        status: String,
        progress: Float? = null,
        etaSeconds: Long? = null,
        totalBytes: Long? = null,
        speedBytesPerSecond: Long? = null,
        outputPath: String? = null,
        outputUri: String? = null,
        errorCode: String? = null,
        errorMessage: String? = null,
        warningMessage: String? = null
    ) {
        val payload = mapOf(
            "downloadId" to downloadId,
            "status" to status,
            "progress" to progress?.toDouble(),
            "etaSeconds" to etaSeconds,
            "totalBytes" to totalBytes,
            "speedBytesPerSecond" to speedBytesPerSecond,
            "outputPath" to outputPath,
            "outputUri" to outputUri,
            "errorCode" to errorCode,
            "errorMessage" to errorMessage,
            "warningMessage" to warningMessage
        )

        // Routed through the registry rather than straight to one channel:
        // a download outlives the Activity that started it, so its events
        // must reach whatever UI is attached *now* — possibly none, possibly
        // both Home and the share panel — plus the notification.
        mainHandler.post {
            DownloadRegistry.dispatch(payload)
        }
    }

    // --------------------------------------------------------------- extract

    /// Starts extracting a shared link the moment the Intent arrives, without
    /// waiting for the Flutter engine that will ask for it a moment later.
    ///
    /// Called from ShareActivity.onCreate. Does nothing when the share carries
    /// no usable URL, and nothing when that link is already being extracted —
    /// the claim below is what guarantees the Flutter request which follows
    /// attaches to this work instead of starting a second yt-dlp process.
    fun prefetchSharedText(text: String?) {
        val url = ShareUrl.firstIn(text) ?: return

        val key = ShareUrl.keyFor(url)
        val nowMs = SystemClock.elapsedRealtime()
        val claim = extractionRequests.claim(key, prefetch = true, nowMs = nowMs)

        // Either way this is now the share the main app may pick up.
        val pending = when (claim) {
            is ExtractionRequests.Claim.Start -> claim.pending
            is ExtractionRequests.Claim.Reuse -> claim.pending
        }
        shareHandoff.record(url, key, pending, nowMs, newShare = true)

        // Already in flight, or already extracted a moment ago.
        if (claim !is ExtractionRequests.Claim.Start) return

        FetchyTiming.start(PREFETCH_RUN_ID)
        FetchyTiming.checkpoint(
            PREFETCH_RUN_ID,
            "SHARE_PREFETCH_STARTED",
            "platform=${FetchyTiming.sanitizedHost(url)}",
        )
        extractExecutor.execute { runExtraction(url, PREFETCH_RUN_ID, claim.pending) }
    }

    private fun extractAsync(
        url: String,
        timingRunId: String?,
        result: MethodChannel.Result,
        fromShare: Boolean = false,
    ) {
        // Falls back to a locally-generated id so native's own logs stay
        // usable even if Dart didn't supply one (e.g. an older build, or
        // diagnostics disabled on the Dart side only).
        val runId = timingRunId ?: "N${System.nanoTime() % 100000}"
        FetchyTiming.start(runId)
        val platform = FetchyTiming.sanitizedHost(url)
        FetchyTiming.checkpoint(runId, "NATIVE_REQUEST_RECEIVED", "platform=$platform")

        val key = ShareUrl.keyFor(url)
        val nowMs = SystemClock.elapsedRealtime()
        // The link shared a moment ago, asked for again by Home: join the
        // share's extraction, running or finished, rather than start another.
        val claim = shareHandoff.reusableFor(key, nowMs)
            ?.let { ExtractionRequests.Claim.Reuse(it) }
            ?: extractionRequests.claim(key, prefetch = false, nowMs = nowMs)
        val pending = when (claim) {
            is ExtractionRequests.Claim.Reuse -> claim.pending
            is ExtractionRequests.Claim.Start -> claim.pending
        }
        if (fromShare) shareHandoff.record(url, key, pending, nowMs)

        // Registered before the work is submitted, so a result that lands
        // immediately still reaches this caller.
        extractionRequests.await(pending) { finished -> deliverExtraction(finished, runId, result) }

        when (claim) {
            is ExtractionRequests.Claim.Reuse -> FetchyTiming.checkpoint(
                runId,
                "EXTRACTION_REUSED",
                "inFlight=${!claim.pending.isComplete} prefetched=${claim.pending.prefetched}",
            )

            is ExtractionRequests.Claim.Start ->
                extractExecutor.execute { runExtraction(url, runId, claim.pending) }
        }
    }

    /// Stops getting the media info for [url], if that is still going.
    ///
    /// Everyone waiting on it is answered at once with a cancellation, the
    /// yt-dlp process is stopped, and work still queued never starts. The
    /// request is forgotten, so fetching the same link again starts afresh.
    private fun cancelExtraction(url: String) {
        val pending = extractionRequests.cancel(ShareUrl.keyFor(url)) ?: return
        pending.processId?.let { YoutubeDL.getInstance().destroyProcessById(it) }
        extractionRequests.complete(
            pending,
            payload = null,
            errorCode = ERROR_EXTRACTION_CANCELED,
            errorMessage = "Cancelled.",
            nowMs = SystemClock.elapsedRealtime(),
        )
    }

    /// Hands one finished extraction to one caller. Always on the main thread,
    /// exactly as the channel contract requires.
    private fun deliverExtraction(
        pending: ExtractionRequests.Pending,
        runId: String,
        result: MethodChannel.Result,
    ) {
        mainHandler.post {
            val payload = pending.payload
            if (payload != null) {
                result.success(payload)
                FetchyTiming.checkpoint(runId, "ENGINE_RESULT_DELIVERED_TO_DART")
            } else {
                result.error(
                    pending.errorCode ?: ERROR_EXTRACTION_FAILED,
                    pending.errorMessage ?: "Extraction failed.",
                    null,
                )
            }
        }
    }

    /// The extraction itself, unchanged in what it runs and in what it reports;
    /// it now publishes its outcome through [pending] rather than straight to
    /// one channel result, so every caller attached to that request is served
    /// by this single yt-dlp process.
    private fun runExtraction(
        url: String,
        runId: String,
        pending: ExtractionRequests.Pending,
    ) {
        val platform = FetchyTiming.sanitizedHost(url)
        run {
            val sessionCookieFiles = mutableListOf<File>()
            // One limit for the whole extraction, including the retry below.
            val deadlineAtMs = SystemClock.elapsedRealtime() + ExtractionLimits.TIME_LIMIT_MS
            try {
                val readyWaitStartMs = FetchyTiming.elapsedMs(runId)
                ensureEngineReady(runId)
                val warmupWaitMs = FetchyTiming.elapsedMs(runId) - readyWaitStartMs

                // Logged at most once per process — reuses the cached
                // SharedPrefs value the update writes, never spawns a
                // yt-dlp process just for this log line.
                if (!runtimeVersionLogged) {
                    runtimeVersionLogged = true
                    val cachedVersion = try {
                        YoutubeDL.version(appContext)
                    } catch (throwable: Throwable) {
                        null
                    } ?: "unknown"
                    FetchyTiming.checkpoint(runId, "ENGINE_RUNTIME_VERSION", "version=$cachedVersion")
                }

                val sessionPrepStartMs = FetchyTiming.elapsedMs(runId)
                FetchyTiming.checkpoint(runId, "SESSION_CHECK_STARTED")
                val request = YoutubeDLRequest(url).apply {
                    applyTikTokAppApiWorkaround(url)
                    attachSessionCookiesIfAny(this, url)?.let { sessionCookieFiles += it }
                }
                FetchyTiming.checkpoint(
                    runId,
                    "SESSION_COOKIES_ATTACHED",
                    "hasCookies=${sessionCookieFiles.isNotEmpty()}",
                )
                val sessionPrepMs = FetchyTiming.elapsedMs(runId) - sessionPrepStartMs
                FetchyTiming.checkpoint(runId, "SESSION_CHECK_FINISHED")

                FetchyTiming.checkpoint(runId, "METADATA_EXTRACTION_STARTED")
                val extractionStartMs = FetchyTiming.elapsedMs(runId)
                // Equivalent to YoutubeDL.getInstance().getInfo(request), which
                // internally does exactly this (addOption("--dump-json") +
                // execute() + a Jackson parse) then throws the raw JSON away.
                // Calling execute() ourselves and parsing that same stdout
                // costs nothing extra — it is the same single yt-dlp process —
                // and lets RawMediaInfoParser read fields (dynamic_range,
                // subtitles, audio_channels, artist/album/track, ...) that the
                // bundled wrapper's VideoInfo/VideoFormat classes never parse.
                request.addOption("--dump-json")
                request.addListingLimits()
                var response = executeExtraction(request, deadlineAtMs, pending)
                var passes = 1

                // A list of links to other pages. Either a video opened from
                // inside a playlist (watch?v=…&list=…), which --no-playlist
                // narrows to that video, or a channel, profile or playlist,
                // which nothing narrows: Fetchy downloads single posts.
                if (ExtractionLimits.listsOtherPages(response.out)) {
                    FetchyTiming.checkpoint(runId, "EXTRACTION_LISTED_PAGES_RETRY")
                    val single = YoutubeDLRequest(url).apply {
                        applyTikTokAppApiWorkaround(url)
                        attachSessionCookiesIfAny(this, url)?.let { sessionCookieFiles += it }
                        addOption("--dump-json")
                        addListingLimits()
                        addOption("--no-playlist")
                    }
                    response = executeExtraction(single, deadlineAtMs, pending)
                    passes = 2
                    if (ExtractionLimits.listsOtherPages(response.out)) {
                        throw CollectionLinkException()
                    }
                }
                val extractionMs = FetchyTiming.elapsedMs(runId) - extractionStartMs
                FetchyTiming.checkpoint(runId, "METADATA_EXTRACTION_FINISHED")

                // An opaque handle to this extraction. Dart carries only this
                // — never the info dict, which can hold request cookies — and
                // hands it back when the user presses Download.
                val extractionToken = ExtractionCache.newToken()
                // Where the time went, for the app log: the phone may hide
                // the timing lines above. Durations and counts only.
                val timing = mapOf(
                    "engineWaitMs" to warmupWaitMs,
                    "extractionMs" to extractionMs,
                    "passes" to passes,
                    "hasCookies" to sessionCookieFiles.isNotEmpty(),
                    "engineVersion" to try {
                        YoutubeDL.version(appContext)
                    } catch (throwable: Throwable) {
                        null
                    },
                )
                val payload = RawMediaInfoParser.parseMediaInfoPayload(response.out, url) +
                    ("extractionToken" to extractionToken) +
                    ("timing" to timing)
                extractionRequests.complete(
                    pending,
                    payload = payload,
                    errorCode = null,
                    errorMessage = null,
                    nowMs = SystemClock.elapsedRealtime(),
                )

                // After the preview is on its way, so it costs the preview
                // nothing. A Download pressed before this lands just misses
                // the cache and extracts from the URL, as before.
                val cached = ExtractionCache.put(
                    extractionToken,
                    RawMediaInfoParser.previewedEntryJsonLine(response.out),
                    url,
                )
                FetchyTiming.checkpoint(runId, "EXTRACTION_CACHED", "reusable=$cached")

                FetchyTiming.summary(
                    runId = runId,
                    platform = platform,
                    success = true,
                    warmupWaitMs = warmupWaitMs,
                    sessionPrepMs = sessionPrepMs,
                    extractionMs = extractionMs,
                )
            } catch (throwable: Throwable) {
                val code = if (pending.cancelled) ERROR_EXTRACTION_CANCELED else classify(throwable)
                // Sanitized: exception class + coarse code only — never
                // the raw exception message or request/response bodies
                // (which may carry cookies).
                FetchyTiming.checkpoint(
                    runId,
                    "EXTRACTION_FAILED",
                    "code=$code type=${throwable::class.simpleName}",
                )
                FetchyTiming.summary(
                    runId = runId,
                    platform = platform,
                    success = false,
                    failedStage = "METADATA_EXTRACTION",
                    errorCategory = code,
                )
                // Dropped from the request registry by complete(), so the next
                // explicit Fetch retries instead of inheriting this failure.
                extractionRequests.complete(
                    pending,
                    payload = null,
                    errorCode = code,
                    errorMessage = throwable.message ?: "Extraction failed.",
                    nowMs = SystemClock.elapsedRealtime(),
                )
            } finally {
                sessionCookieFiles.forEach { cookieTempFiles.release(it) }
            }
        }
    }

    /// Lists a multi-entry link instead of opening every entry, and stops
    /// after [ExtractionLimits.MAX_LISTED_ENTRIES]. A post's own media are
    /// unaffected; a channel or playlist comes back as a short list of links
    /// in seconds instead of being extracted video by video.
    private fun YoutubeDLRequest.addListingLimits() {
        addOption("--flat-playlist")
        addOption("--playlist-items", "1:${ExtractionLimits.MAX_LISTED_ENTRIES}")
    }

    /// Runs one extraction, stopping its yt-dlp process if it is still going
    /// at [deadlineAtMs] — or as soon as [pending] is cancelled.
    private fun executeExtraction(
        request: YoutubeDLRequest,
        deadlineAtMs: Long,
        pending: ExtractionRequests.Pending,
    ): YoutubeDLResponse {
        val processId = "extract_${System.nanoTime()}"
        // Published before the cancel flag is read; a cancel sets the flag
        // before reading this. Whichever side moves second sees the other.
        pending.processId = processId
        if (pending.cancelled) throw YoutubeDL.CanceledException()

        val response = extractionDeadline.guard(
            timeoutMs = deadlineAtMs - SystemClock.elapsedRealtime(),
            stop = { YoutubeDL.getInstance().destroyProcessById(processId) },
        ) {
            YoutubeDL.getInstance().execute(request, processId, false, null)
        }
        // A cancel that landed just before the process was registered could
        // not stop it; its result is not wanted either way.
        if (pending.cancelled) throw YoutubeDL.CanceledException()
        return response
    }

    // ---------------------------------------------------- yt-dlp runtime version

    /// The single source of truth for the yt-dlp version.
    ///
    /// Runs `yt-dlp --version` through the same YoutubeDL engine instance
    /// used for extraction and downloads, rather than trusting
    /// YoutubeDL.version(appContext) — which only reflects a SharedPrefs
    /// value written after a successful update, not the actual installed
    /// runtime, and returns null until an update has ever run.
    private fun executeRuntimeVersionCheck(): String {
        Log.d(TAG, "checking runtime yt-dlp version")

        ensureEngineReady()

        // YoutubeDLRequest requires a URL even though --version never
        // reaches it (yt-dlp prints the version and exits before parsing
        // positionals). ".invalid" is the RFC 2606-reserved TLD reserved
        // exactly for placeholders that must never resolve or be contacted.
        val request = YoutubeDLRequest(VERSION_PROBE_URL).apply {
            addOption("--version")
        }

        val response = YoutubeDL.getInstance().execute(request, null, false, null)

        // Last non-blank line: yt-dlp may print update notices before the
        // version string itself.
        val version = response.out
            .trim()
            .lineSequence()
            .lastOrNull { it.isNotBlank() }
            ?.trim()
            .orEmpty()

        if (response.exitCode != 0 || version.isEmpty()) {
            val detail = response.err.trim().ifEmpty { response.out.trim() }
            throw YoutubeDLException(
                "yt-dlp --version exited with code ${response.exitCode}" +
                    if (detail.isNotEmpty()) ": $detail" else "."
            )
        }

        Log.d(TAG, "runtime yt-dlp version: $version")
        return version
    }

    /// A manual "Check for updates".
    ///
    /// Refused while downloads are running or pending — an update replaces the
    /// engine they are using — and otherwise run with every download held off
    /// until it is done; see [EngineUpdateGate].
    ///
    /// Then judged by what is really installed and running, not by the
    /// library's word: see [EngineVersionCheck]. A record that disagrees with
    /// the binary is cleared first, so the library downloads instead of
    /// calling a stale engine current; and a result where the running engine
    /// still is not the recorded version is repaired once and otherwise
    /// reported as unverified — never as "up to date".
    private fun updateYtDlpAsync(result: MethodChannel.Result) {
        extractExecutor.execute {
            try {
                val outcome = engineUpdateGate.tryUpdate(
                    downloadsPending = {
                        activeDownloads.isNotEmpty() || DownloadRegistry.hasLiveJobs()
                    },
                    update = ::performVerifiedUpdate,
                )

                val payload = when (outcome) {
                    is EngineUpdateGate.Outcome.Ran -> outcome.value
                    is EngineUpdateGate.Outcome.DeferredForDownloads -> {
                        Log.i(TAG, "engine update deferred: downloads are active")
                        mapOf("status" to null, "version" to null, "verdict" to VERDICT_DEFERRED)
                    }
                }
                mainHandler.post { result.success(payload) }
            } catch (throwable: Throwable) {
                Log.e(TAG, "yt-dlp update failed", throwable)
                mainHandler.post {
                    result.error(
                        ERROR_UPDATE_FAILED,
                        throwable.message ?: "Failed to update yt-dlp.",
                        null
                    )
                }
            }
        }
    }

    /// One update attempt, a single repair if the result is inconsistent, and
    /// a verdict on what is actually running.
    private fun performVerifiedUpdate(): Map<String, Any?> {
        ensureEngineReady()

        var attempt = runUpdateAndVerify()
        if (attempt.verdict == EngineVersionCheck.Verdict.INCONSISTENT) {
            // The running engine is not what the library has on record. Clear
            // the record so the library downloads rather than trusting it, and
            // look again — once.
            Log.w(TAG, "engine does not match its recorded version; reinstalling")
            clearRecordedEngineVersion()
            attempt = runUpdateAndVerify()
        }

        return mapOf(
            "status" to attempt.status,
            "version" to attempt.running,
            "verdict" to attempt.verdict.wire,
        )
    }

    private class UpdateAttempt(
        val status: String?,
        val running: String?,
        val verdict: EngineVersionCheck.Verdict,
    )

    private fun runUpdateAndVerify(): UpdateAttempt {
        reconcileRecordedEngineVersion()

        val status = YoutubeDL.getInstance().updateYoutubeDL(
            appContext,
            YoutubeDL.UpdateChannel.STABLE
        )?.name
        // A manual check reached upstream too, so the automatic one can wait.
        if (status != null) recordAutoUpdateCheck()

        // Before the version is read, not after: the version check runs the
        // engine the library is currently pointed at, and until the unpacked
        // runtime is rebuilt from the new file that is still the old one. Read
        // first, a successful update reported the old version.
        YtDlpRuntime.install(appContext)

        val running = try {
            executeRuntimeVersionCheck()
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not read the running yt-dlp version: ${throwable.javaClass.simpleName}")
            null
        }

        val verdict = EngineVersionCheck.decide(status, running, recordedEngineVersion())
        Log.i(TAG, "engine update: status=$status running=$running verdict=$verdict")
        return UpdateAttempt(status, running, verdict)
    }

    /// The version youtubedl-android has on record for the binary it installed.
    private fun recordedEngineVersion(): String? =
        libraryPrefs().getString(LIBRARY_KEY_VERSION, null)

    /// Clears that record so the library's next update downloads instead of
    /// comparing against it. Only the record — never the binary.
    private fun clearRecordedEngineVersion() {
        libraryPrefs().edit()
            .remove(LIBRARY_KEY_VERSION)
            .remove(LIBRARY_KEY_VERSION_NAME)
            .commit()
    }

    /// Clears the record when it does not describe the binary actually
    /// installed — read from the file itself, in milliseconds, without running
    /// it. Cheap enough for every warm-up, which is where a restored backup is
    /// first noticed.
    private fun reconcileRecordedEngineVersion() {
        val recorded = recordedEngineVersion() ?: return
        val installed = ZipappVersion.read(YtDlpRuntime.installedZipapp(appContext))
        if (!EngineVersionCheck.recordIsTrustworthy(recorded, installed)) {
            Log.w(TAG, "recorded engine version $recorded does not match the installed $installed; clearing")
            clearRecordedEngineVersion()
        }
    }

    private fun libraryPrefs() =
        appContext.getSharedPreferences(LIBRARY_PREFS, Context.MODE_PRIVATE)

    /// When an update check last reached upstream, or null if none has.
    /// Kept in Fetchy's own preferences, not the library's: the library owns
    /// that file. A copy restored from a backup is harmless: the library's
    /// version record is never backed up, and without it the check is always
    /// due (see AutoUpdateSchedule).
    private fun lastAutoUpdateCheckMs(): Long? {
        val prefs = appContext.getSharedPreferences(ENGINE_UPDATE_PREFS, Context.MODE_PRIVATE)
        return if (prefs.contains(KEY_LAST_UPDATE_CHECK_MS)) {
            prefs.getLong(KEY_LAST_UPDATE_CHECK_MS, 0L)
        } else {
            null
        }
    }

    private fun recordAutoUpdateCheck() {
        try {
            appContext.getSharedPreferences(ENGINE_UPDATE_PREFS, Context.MODE_PRIVATE)
                .edit()
                .putLong(KEY_LAST_UPDATE_CHECK_MS, System.currentTimeMillis())
                .apply()
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not record the update check: ${throwable.javaClass.simpleName}")
        }
    }

    /// Runs on the warm-up thread, not the extraction thread. It waits for the
    /// warm-up anyway, and then starts a Python process; on the single
    /// extraction thread that queued every Fetch behind it — and Settings
    /// asks for the version as soon as it is built.
    private fun getYtDlpVersionAsync(result: MethodChannel.Result) {
        warmupExecutor.execute {
            try {
                val version = executeRuntimeVersionCheck()
                mainHandler.post { result.success(version) }
            } catch (throwable: Throwable) {
                Log.e(TAG, "Failed to get yt-dlp runtime version", throwable)
                mainHandler.post {
                    result.error(
                        ERROR_ENGINE_UNAVAILABLE,
                        throwable.message ?: "Unable to determine yt-dlp version.",
                        null
                    )
                }
            }
        }
    }

    /// Waits for the one-time engine warm-up ([engineWarmup], started at
    /// construction time — see MainActivity) to finish, then returns
    /// immediately. Called at the top of every extract/download so neither
    /// can ever run against a not-yet-initialized engine or a yt-dlp binary
    /// that is still mid-update; in the common case this warm-up already
    /// finished during the user's own think-time on Home, so this blocks
    /// for ~0ms. This is the single initialization path shared by
    /// extraction, downloads, and the runtime version check.
    ///
    /// [runId], when provided, brackets the wait with
    /// ENGINE_READY_WAIT_STARTED/ENGINE_READY checkpoints under that run's
    /// own id — comparing their delta against the WARMUP timeline's own
    /// ENGINE_WARMUP_FINISHED wall-clock time shows whether warm-up had
    /// already finished before this Fetch (wait ~0ms) or was still running
    /// (wait = however many ms were left).
    private fun ensureEngineReady(runId: String? = null) {
        if (runId != null) FetchyTiming.checkpoint(runId, "ENGINE_READY_WAIT_STARTED")
        engineWarmup.get()
        if (runId != null) FetchyTiming.checkpoint(runId, "ENGINE_READY")
    }

    /// Runs exactly once per process, on [warmupExecutor], starting the
    /// instant this handler is constructed. Native init is local/fast;
    /// updateYoutubeDL() is a network call and was the dominant cost of a
    /// cold start — see TIMING logs.
    ///
    /// Every extraction and download waits for ALL of this to finish
    /// ([ensureEngineReady] waits on the whole Future, not on [engineReady]),
    /// update check included. That is deliberate: an update replaces the
    /// yt-dlp file and the unpacked runtime, which must not happen under a
    /// running process. So the check runs only when [AutoUpdateSchedule]
    /// says it is due, at most once a day. An update failure must not block
    /// the app from using the bundled runtime, so it is caught and logged
    /// rather than rethrown.
    private fun performEngineWarmup() {
        FetchyTiming.checkpoint(WARMUP_RUN_ID, "ENGINE_WARMUP_STARTED")

        FetchyTiming.checkpoint(WARMUP_RUN_ID, "ENGINE_INIT_STARTED")
        YoutubeDL.getInstance().init(appContext)
        FetchyTiming.checkpoint(WARMUP_RUN_ID, "ENGINE_INIT_FINISHED")

        FetchyTiming.checkpoint(WARMUP_RUN_ID, "FFMPEG_INIT_STARTED")
        FFmpeg.getInstance().init(appContext)
        FetchyTiming.checkpoint(WARMUP_RUN_ID, "FFMPEG_INIT_FINISHED")

        engineReady = true

        // Cookie files a dead process left behind. Nothing can own one yet:
        // every extraction and download waits for this warm-up to finish
        // before it creates its own.
        try {
            val swept = cookieTempFiles.sweep(CookieTempFiles.legacyDirs(appContext))
            if (swept > 0) Log.i(TAG, "removed $swept leftover cookie file(s)")
        } catch (throwable: Throwable) {
            Log.w(TAG, "cookie file sweep failed: ${throwable.javaClass.simpleName}")
        }

        // Before the update is asked for, so a record restored from a backup —
        // or left behind by an incomplete update — cannot make the library
        // call a stale engine current.
        try {
            reconcileRecordedEngineVersion()
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not reconcile the engine version: ${throwable.javaClass.simpleName}")
        }

        // At most once a day (see AutoUpdateSchedule): every extraction waits
        // for this warm-up, so an update check here is a network round trip in
        // front of the first Fetch of the launch.
        val updateDue = try {
            AutoUpdateSchedule.isDue(
                lastCheckMs = lastAutoUpdateCheckMs(),
                nowMs = System.currentTimeMillis(),
                hasRecordedVersion = recordedEngineVersion() != null,
            )
        } catch (throwable: Throwable) {
            true
        }

        if (!updateDue) {
            FetchyTiming.checkpoint(WARMUP_RUN_ID, "YTDLP_UPDATE_SKIPPED", "reason=checked_recently")
        } else try {
            FetchyTiming.checkpoint(WARMUP_RUN_ID, "YTDLP_UPDATE_STARTED")
            val status = YoutubeDL.getInstance().updateYoutubeDL(
                appContext,
                YoutubeDL.UpdateChannel.STABLE
            )
            if (status != null) recordAutoUpdateCheck()
            FetchyTiming.checkpoint(WARMUP_RUN_ID, "YTDLP_UPDATE_FINISHED", "status=$status")
        } catch (throwable: Throwable) {
            Log.e(TAG, "automatic yt-dlp update failed", throwable)
            FetchyTiming.checkpoint(
                WARMUP_RUN_ID,
                "YTDLP_UPDATE_FINISHED",
                "status=FAILED type=${throwable::class.simpleName}",
            )
        }

        // Unpack the runtime yt-dlp once per installed version and run that
        // instead of the zipapp: Python cannot cache bytecode inside a zip, so
        // the archive costs ~1.5s of module loading on *every* extraction and
        // download. Placed after the update above so the unpacked copy always
        // matches the version the updater just installed. Purely an
        // optimisation — on any failure the library keeps using the zipapp.
        YtDlpRuntime.install(appContext)

        FetchyTiming.checkpoint(WARMUP_RUN_ID, "ENGINE_WARMUP_FINISHED")
    }

    /// Converts a yt-dlp size token ("26.90", "MiB") into bytes. Returns null
    /// for anything unparseable, so an unrecognised unit shows as "unknown"
    /// rather than a wrong number.
    private fun parseByteSize(value: String, unit: String): Long? {
        val amount = value.toDoubleOrNull() ?: return null
        if (amount <= 0.0) return null

        val multiplier = when (unit) {
            "B" -> 1L
            "KiB" -> 1024L
            "MiB" -> 1024L * 1024
            "GiB" -> 1024L * 1024 * 1024
            "TiB" -> 1024L * 1024 * 1024 * 1024
            else -> return null
        }

        return (amount * multiplier).toLong()
    }

    /// yt-dlp's TikTok extractor normally scrapes the web page, which now
    /// sits behind an anti-bot challenge that fails without browser
    /// impersonation (unavailable in this bundle — see the "impersonate
    /// target" warning). The extractor also has a separate, built-in
    /// mobile-app-API path that avoids that page entirely, but only tries
    /// it when a "device_id" is configured — otherwise it goes straight to
    /// the web page. Supplying one costs nothing: the API path is only
    /// ever attempted *before* the existing web-scraping fallback, so a
    /// request that would have failed before still falls through to the
    /// same behavior as today if the API path also fails.
    private fun YoutubeDLRequest.applyTikTokAppApiWorkaround(url: String) {
        if (!isTikTokUrl(url)) return
        val deviceId = (7_250_000_000_000_000_000L..7_325_099_899_999_994_577L).random()
        addOption("--extractor-args", "tiktok:device_id=$deviceId")
    }

    private fun isTikTokUrl(url: String): Boolean {
        val host = Uri.parse(url).host?.lowercase() ?: return false
        return host == "tiktok.com" || host.endsWith(".tiktok.com")
    }

    /// Connected Accounts/Sessions, Phase 2 — plus the General Cookie
    /// Manager: if [url] belongs to one of the four built-in platforms
    /// with a stored session, materializes that session's cookies exactly
    /// as before. Otherwise, falls back to checking the General Cookie
    /// Manager's arbitrary-domain store for a domain matching [url]'s
    /// host. Either way, at most one cookie file is ever attached, and a
    /// URL matching neither returns null with the request untouched: the
    /// public/no-session path is bit-for-bit what it was before either
    /// system existed. The returned file (if any) must be deleted by the
    /// caller once the yt-dlp invocation that needed it has finished; it
    /// is never left on disk longer than that single request.
    ///
    /// Domain isolation is structural, not just a filtering rule: a
    /// built-in platform's own session is looked up by the fixed
    /// [SessionPlatform] the URL resolves to (never by host string
    /// matching), and the custom store is only ever consulted at all once
    /// that lookup has already returned null — so a built-in platform's
    /// session can never be shadowed by a custom entry, and a custom
    /// domain's cookies can never be handed to an unrelated built-in
    /// platform's request or vice versa.
    private fun attachSessionCookiesIfAny(request: YoutubeDLRequest, url: String): File? {
        val platform = SessionPlatform.fromUrl(url)
        val cookieFile = if (platform != null) {
            sessionStore.materializeCookiesFile(platform)
        } else {
            val host = try {
                Uri.parse(url).host?.lowercase()
            } catch (throwable: Throwable) {
                null
            }
            customCookieStore.materializeCookiesFileForHost(host)
        } ?: return null

        request.addOption("--cookies", cookieFile.absolutePath)
        return cookieFile
    }

    private fun classify(throwable: Throwable): String {
        when (throwable) {
            is CollectionLinkException -> return ERROR_COLLECTION_LINK
            is ExtractionTimedOutException -> return ERROR_EXTRACTION_TIMED_OUT
        }
        val text = (throwable.message ?: "").lowercase()
        return when {
            // Checked first: by the time yt-dlp is post-processing, the media
            // was extracted and fully downloaded. It used to fall through to
            // ERROR_EXTRACTION_FAILED, so the app described a finished
            // download that FFmpeg could not assemble as a link it could not
            // fetch.
            text.contains("postprocessing:") -> ERROR_DOWNLOAD_FAILED

            text.contains("javascript runtime") ||
                text.contains("yt-dlp-ejs") -> ERROR_JS_RUNTIME_REQUIRED

            text.contains("sign in to confirm") ||
                text.contains("not a bot") ||
                text.contains("403") -> ERROR_BOT_PROTECTION

            text.contains("unsupported url") ||
                text.contains("is not a valid url") -> ERROR_UNSUPPORTED_URL

            text.contains("unable to download webpage") ||
                text.contains("timed out") ||
                text.contains("network") ||
                text.contains("connection") -> ERROR_NETWORK

            text.contains("instance not initialized") -> ERROR_ENGINE_UNAVAILABLE

            text.contains("no space left") ||
                text.contains("permission denied") -> ERROR_DOWNLOAD_FAILED

            else -> ERROR_EXTRACTION_FAILED
        }
    }

    /// Detaches this handler from a dying Activity.
    ///
    /// It deliberately does NOT shut the executors down. It used to call
    /// `downloadExecutor.shutdownNow()`, which interrupted the running
    /// download — so closing the compact share panel silently cancelled the
    /// download it had just started. The engine is process-scoped now (see
    /// DownloadRegistry), so an Activity going away is not a reason to stop
    /// any work.
    fun dispose() {
        channel = null
    }

    /// Real teardown, for process exit only. Nothing in the Activity
    /// lifecycle may call this.
    fun shutdownForProcessExit() {
        channel = null
        extractExecutor.shutdownNow()
        downloadExecutor.shutdownNow()
        warmupExecutor.shutdownNow()
    }

    /// Cancels a download that has no process: a paused one.
    ///
    /// Cancel means the same thing here as everywhere else — the partial is
    /// discarded — but there is nothing to stop, so it cannot be reached
    /// through `destroyProcessById`. The cancellation is emitted so the job
    /// store transitions exactly as it does for a live cancel, and is recorded
    /// natively when no Flutter engine is attached to hear it.
    ///
    /// Refuses a download that is genuinely running; that is
    /// [cancelDownloadById]'s job. Returns whether anything was cancelled.
    fun cancelStoppedDownload(downloadId: String): Boolean {
        if (activeDownloads.contains(downloadId) || DownloadRegistry.isActive(downloadId)) {
            return false
        }

        // Is there a stopped download here at all? Any one of these says so.
        // The partial on its own was not enough: a download paused before its
        // first byte reached disk has an empty workspace, and was treated as a
        // stale notification and simply cleared — no "cancelled", nothing.
        val stopped = hasWorkspace(downloadId) ||
            resumeRequests.has(downloadId) ||
            DownloadRegistry.isPaused(downloadId)
        if (!stopped) return false

        clearWorkspace(downloadId)
        forgetStartRequest(downloadId)
        emit(downloadId, STATUS_CANCELED)
        return true
    }

    /// The outcome of a Continue tapped on a notification.
    enum class BackgroundResume { STARTED, ALREADY_RUNNING, UNAVAILABLE }

    /// Resumes [downloadId] from its saved request, with no Flutter involved.
    ///
    /// Replays the arguments the engine originally accepted for this id
    /// through [onMethodCall] itself, so every check and every step of a normal
    /// start applies unchanged — nothing is reimplemented here. `resume` is set,
    /// so the workspace is kept and yt-dlp continues the partial.
    ///
    /// The selection claim is the one this download was made under, restored
    /// by the start itself — the same step every resume goes through. If
    /// another download owns the selection, nothing starts: that would be a
    /// duplicate.
    fun resumeFromRecord(downloadId: String): BackgroundResume {
        if (activeDownloads.contains(downloadId) || DownloadRegistry.isActive(downloadId)) {
            // Continue tapped twice, or after Dart already resumed it.
            return BackgroundResume.ALREADY_RUNNING
        }

        val record = resumeRequests.load(downloadId)
        if (record == null) {
            Log.w(TAG, "no usable saved request to continue from")
            return BackgroundResume.UNAVAILABLE
        }

        val arguments = HashMap<String, Any?>(record.arguments).apply {
            put("resume", true)
            // Claimed by the start itself, the same way every other resume is
            // — this path no longer claims on its own. A refusal there (the
            // selection owned by another download) comes back as an error and
            // is reported as unavailable below.
            record.selectionKey?.let { put("selectionKey", it) }
            // Reused only while this process still holds the extraction it
            // names; otherwise absent, and the download extracts as before.
            extractionTokens[downloadId]?.let { put("extractionToken", it) }
        }

        var refused: String? = null
        onMethodCall(
            MethodCall(METHOD_START_DOWNLOAD, arguments),
            object : MethodChannel.Result {
                override fun success(value: Any?) = Unit
                override fun error(code: String, message: String?, details: Any?) {
                    refused = message ?: code
                }
                override fun notImplemented() {
                    refused = "not implemented"
                }
            },
        )

        return if (refused == null) {
            BackgroundResume.STARTED
        } else {
            Log.w(TAG, "background continue refused: $refused")
            BackgroundResume.UNAVAILABLE
        }
    }

    /// Records this start's arguments for a later background Continue, and
    /// keeps its extraction token in memory beside them.
    private fun rememberStartRequest(downloadId: String, call: MethodCall) {
        call.argument<String>("extractionToken")?.trim()?.takeIf { it.isNotEmpty() }?.let {
            extractionTokens[downloadId] = it
        }
        val arguments = call.arguments as? Map<*, *> ?: return
        val key = call.argument<String>("selectionKey")?.trim()?.takeIf { it.isNotEmpty() }
            ?: DownloadRegistry.selectionKeyOf(downloadId)
        try {
            resumeRequests.save(downloadId, arguments, key)
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not save the request for background continue", throwable)
        }
    }

    /// The download is finished with, one way or another: nothing to continue.
    private fun forgetStartRequest(downloadId: String) {
        extractionTokens.remove(downloadId)
        try {
            resumeRequests.remove(downloadId)
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not remove a saved request", throwable)
        }
    }

    /// Whether this job still has a staging directory with anything in it.
    private fun hasWorkspace(downloadId: String): Boolean = try {
        val dir = File(resolveTempDirectory(), sanitizeJobDirectoryName(downloadId))
        dir.isDirectory && (dir.list()?.isNotEmpty() ?: false)
    } catch (throwable: Throwable) {
        false
    }

    /// Cancels by id, for the notification's Cancel action. Mirrors exactly
    /// what the cancelDownload channel method does.
    fun cancelDownloadById(downloadId: String): Boolean = try {
        YoutubeDL.getInstance().destroyProcessById(downloadId)
    } catch (throwable: Throwable) {
        Log.e(TAG, "cancel failed", throwable)
        false
    }

    companion object {
        private const val TAG = "FetchyEngine"

        /// Pseudo run-id for the one-time, process-level engine warm-up —
        /// it isn't tied to any single Fetch, so it doesn't get an F00N id.
        /// TEMPORARY, part of the Fetch timing diagnostics — see
        /// com.example.fetchy.timing.FetchyTiming.
        private const val WARMUP_RUN_ID = "WARMUP"

        /// FetchyTiming run id for a share prefetch, so its stages are
        /// attributable in logs even though no Dart run asked for it yet.
        private const val PREFETCH_RUN_ID = "SHARE_PREFETCH"

        const val ENGINE_CHANNEL = "app.fetchy/engine"

        private const val METHOD_EXTRACT_MEDIA = "extractMedia"
        private const val METHOD_CANCEL_EXTRACTION = "cancelExtraction"
        private const val METHOD_TAKE_SHARE_HANDOFF = "takeShareHandoff"
        private const val METHOD_SET_SHARE_CHOICE = "setShareChoice"
        private const val METHOD_GET_LOG_DIRECTORY = "getLogDirectory"
        private const val LOG_DIRECTORY = "logs"
        private const val METHOD_START_DOWNLOAD = "startDownload"
        private const val METHOD_CANCEL_DOWNLOAD = "cancelDownload"
        private const val METHOD_PAUSE_DOWNLOAD = "pauseDownload"
        private const val METHOD_CLAIM_SELECTION = "claimDownloadSelection"

        /// youtubedl-android's own preferences, and the version it records.
        /// Read here so "up to date" can be checked against the real binary.
        const val LIBRARY_PREFS = "youtubedl-android"
        private const val LIBRARY_KEY_VERSION = "dlpVersion"
        private const val LIBRARY_KEY_VERSION_NAME = "dlpVersionName"
        private const val ENGINE_UPDATE_PREFS = "fetchy_engine_update"
        private const val KEY_LAST_UPDATE_CHECK_MS = "lastCheckMs"

        /// The manual update was not run because downloads are active.
        private const val VERDICT_DEFERRED = "deferred_downloads"
        private const val METHOD_RELEASE_SELECTION = "releaseDownloadSelection"
        private const val METHOD_ACTIVE_DOWNLOADS = "activeDownloadIds"
        private const val METHOD_DISCARD_DOWNLOAD = "discardDownload"
        private const val METHOD_REPORT_INTERRUPTED = "reportInterrupted"
        private const val METHOD_TAKE_OUTCOMES = "takeDownloadOutcomes"
        private const val METHOD_PRUNE_WORKSPACES = "pruneOrphanWorkspaces"

        /// cacheDir subdirectory for the short-lived info dict a reused
        /// download reads. See [runWithExtractionReuse].
        private const val REUSED_INFO_DIR = "reused_info"
        const val METHOD_ON_DOWNLOAD_EVENT = "onDownloadEvent"

        /// Native asking the app to continue one download, from a Continue
        /// action tapped on its notification.
        const val METHOD_ON_RESUME_REQUEST = "onResumeRequest"
        private const val METHOD_UPDATE_YTDLP = "updateYtDlp"
        private const val METHOD_GET_YTDLP_VERSION = "getYtDlpVersion"

        private const val STATUS_STARTED = "started"
        private const val STATUS_RUNNING = "running"
        private const val STATUS_CONVERTING = "converting"
        private const val STATUS_COMPLETED = "completed"
        private const val STATUS_FAILED = "failed"
        private const val STATUS_CANCELED = "canceled"

        /// Stopped by the user with its partial data intact. Deliberately not
        /// terminal: the job continues through the existing resume path.
        private const val STATUS_PAUSED = "paused"

        private const val ERROR_UPDATE_FAILED = "update_failed"
        private const val ERROR_ENGINE_UNAVAILABLE = "engine_unavailable"
        private const val ERROR_UNSUPPORTED_URL = "unsupported_url"
        private const val ERROR_NETWORK = "network"
        private const val ERROR_JS_RUNTIME_REQUIRED = "js_runtime_required"
        private const val ERROR_BOT_PROTECTION = "bot_protection"
        private const val ERROR_EXTRACTION_FAILED = "extraction_failed"
        private const val ERROR_DOWNLOAD_FAILED = "download_failed"
        private const val ERROR_STORAGE_PUBLISH_FAILED = "storage_publish_failed"
        private const val ERROR_COLLECTION_LINK = "collection_link"
        private const val ERROR_EXTRACTION_TIMED_OUT = "extraction_timed_out"
        private const val ERROR_EXTRACTION_CANCELED = "extraction_canceled"

        private const val PROGRESS_INTERVAL_MS = 250L
        private const val PROGRESS_STEP = 0.5f
        private const val MAX_ERROR_CHARS = 500
        private const val TRIM_FILENAME_LENGTH = 120

        /// Never resolved or contacted — .invalid is reserved by RFC 2606
        /// specifically for placeholders like this. --version exits before
        /// yt-dlp would ever use it.
        private const val VERSION_PROBE_URL = "https://version-check.invalid"

        /// "[download]  4.2% of ~ 26.90MiB at 2.41MiB/s ETA 00:11"
        /// The optional "~" marks an approximate total, which yt-dlp reports
        /// for fragmented streams; it is still a real reported figure.
        private val TOTAL_SIZE_REGEX =
            Regex("""of\s+~?\s*([\d.]+)\s*(B|KiB|MiB|GiB|TiB)""")
        private val SPEED_REGEX =
            Regex("""at\s+([\d.]+)\s*(B|KiB|MiB|GiB|TiB)/s""")

        private val DESTINATION_REGEX =
            Regex("""\[download]\s+Destination:\s+(.+)""")
        private val ALREADY_DOWNLOADED_REGEX =
            Regex("""\[download]\s+(.+?)\s+has already been downloaded""")
        private val MERGER_REGEX =
            Regex("""\[Merger]\s+Merging formats into\s+"(.+)"""")
    }
}