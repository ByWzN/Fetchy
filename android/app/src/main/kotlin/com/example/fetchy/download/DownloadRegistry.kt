// android/app/src/main/kotlin/com/example/fetchy/download/DownloadRegistry.kt
package com.example.fetchy.download

import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import com.example.fetchy.EngineChannelHandler
import io.flutter.plugin.common.MethodChannel
import java.util.Collections

/// Process-scoped owner of downloading.
///
/// Before this existed, each Activity built its own [EngineChannelHandler]
/// with its own thread pool, and tearing the Activity down called
/// `downloadExecutor.shutdownNow()` — which *interrupted the running
/// download*. Closing the compact share panel therefore cancelled the very
/// download it had just started, silently, because the Flutter engine was
/// being destroyed at the same moment and the CANCELED event reached nobody.
///
/// So the engine now lives here, for the lifetime of the process, and
/// Activities only attach and detach their event channel. A download belongs
/// to the app, not to whichever window happened to start it.
///
/// This owns no download logic: `runYtDlpDownload`, `publishAndFinish` and
/// `MediaStorePublisher` are untouched. It owns lifetime, fan-out, and the
/// notification/service plumbing around them.
object DownloadRegistry {

    private const val TAG = "FetchyDownloads"

    @Volatile
    private var engineHandler: EngineChannelHandler? = null

    @Volatile
    private var notifier: DownloadNotifier? = null

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var outcomes: DownloadOutcomeStore? = null

    /// Every Flutter engine currently interested in download events. There
    /// can be two at once (Home and the share panel), or zero while the app
    /// is fully backgrounded — a download keeps running either way.
    private val sinks: MutableSet<MethodChannel> =
        Collections.synchronizedSet(mutableSetOf())

    /// Live state per running download, used for the notification and for
    /// telling a newly-attached UI what is already in flight.
    private val jobs: MutableMap<String, DownloadJob> =
        Collections.synchronizedMap(linkedMapOf())

    /// Downloads that have already reached a terminal state, newest last.
    /// Bounded: it only has to outlive a racing duplicate event.
    private val finished: MutableSet<String> = linkedSetOf()

    /// Downloads paused in this process, id to title, newest last.
    ///
    /// Three jobs at once:
    ///
    /// * it lets the paused notification be re-posted after the foreground
    ///   service has gone, which is what makes it survive (see [onPaused]);
    /// * it identifies events belonging to the run that was just stopped, so
    ///   a progress line already in flight cannot repaint a "downloading"
    ///   notification over a paused one;
    /// * it tells [cancel] that an id with no process is a paused job whose
    ///   partial still has to be thrown away.
    ///
    /// Durable paused state lives in the Dart job store, as all job state
    /// does. This is only what the notifications need, and it is bounded.
    private val pausedJobs: MutableMap<String, DownloadProgress> = linkedMapOf()

    /// The one engine for the whole process.
    fun engine(context: Context): EngineChannelHandler {
        engineHandler?.let { return it }

        synchronized(this) {
            engineHandler?.let { return it }

            val app = context.applicationContext
            appContext = app
            notifier = DownloadNotifier(app)
            outcomes = DownloadOutcomeStore(app)

            // A previous process may have been killed mid-download (an OEM
            // task kill is the common case). Its foreground notification can
            // outlive it and sit there frozen, still claiming a download is
            // running. This is the first moment we know that process is gone,
            // so the stale notification goes with it. Dart follows up through
            // [reportInterrupted] with a dismissible notice naming the job
            // and saying whether it can be continued.

            val created = EngineChannelHandler(app)
            engineHandler = created

            // Ordered after the handler exists so nothing can observe a
            // half-built registry while the notifications are being cleared.
            clearOrphanedNotification()

            return created
        }
    }

    // ------------------------------------------------------------- channels

    fun attach(channel: MethodChannel) {
        sinks.add(channel)
    }

    /// Called when an Activity's engine goes away. Deliberately does **not**
    /// stop anything: the download continues, it simply has one fewer place
    /// to report to.
    fun detach(channel: MethodChannel) {
        sinks.remove(channel)
    }

    // --------------------------------------------------------------- events

    /// The single funnel every download event passes through, on the main
    /// thread. Fans out to whatever UI is attached, updates job state, and
    /// drives the notification and the foreground service.
    fun dispatch(payload: Map<String, Any?>) {
        val id = payload["downloadId"] as? String ?: return
        val status = payload["status"] as? String ?: return

        updateJob(id, status, payload)

        // A detached sink throws rather than silently dropping, so a torn-down
        // engine is removed instead of breaking the fan-out for everyone else.
        val snapshot = synchronized(sinks) { sinks.toList() }
        for (sink in snapshot) {
            try {
                sink.invokeMethod(EngineChannelHandler.METHOD_ON_DOWNLOAD_EVENT, payload)
            } catch (throwable: Throwable) {
                Log.d(TAG, "Dropping a dead event sink", throwable)
                sinks.remove(sink)
            }
        }
    }

    private fun updateJob(id: String, status: String, payload: Map<String, Any?>) {
        /// This download as it looked when it was paused, when it was. The one
        /// record of its title and progress once it has left the live set.
        var pausedSnapshot: DownloadProgress? = null

        // Deliberately not folded in with the terminal states below. A paused
        // download has stopped running, so it leaves the live set and releases
        // the service exactly as a finished one does — but it is *expected
        // back*, so it must not be recorded as finished. Were it remembered in
        // [finished], the completion of the very same job after Continue would
        // be discarded as a duplicate and the user would watch a download
        // reach 100% and never announce itself.
        if (status == "paused") {
            onPaused(id, jobs.remove(id))
            return
        }

        // A progress line from the run that was just stopped can still be in
        // flight when the pause lands. Taking it would put this job back in
        // the live set and repaint a frozen "downloading" notification over
        // the paused one. The id is forgotten the moment a *new* run starts
        // (EngineChannelHandler's startDownload calls [forgetPaused] before
        // anything can be emitted), so anything arriving while it is still
        // remembered belongs to the old run.
        if (pausedJobs.containsKey(id) && status != "paused") {
            val terminalNow =
                status == "completed" || status == "failed" || status == "canceled"
            if (!terminalNow) {
                Log.d(TAG, "ignoring a late $status event for paused $id")
                return
            }
            // A terminal state for a paused job is real — a cancel, say — so
            // it is not ignored, and the job stops being paused. Its snapshot
            // is kept for the notification, which still has to say which
            // download this was.
            pausedSnapshot = pausedJobs.remove(id)
        }

        val terminal = status == "completed" || status == "failed" || status == "canceled"

        if (terminal) {
            val job = jobs.remove(id)

            // Exactly one terminal state per download reaches the
            // notifications. A second terminal event for the same id — a
            // cancel landing as the download completes, a duplicate action, a
            // retry of an event — is recorded for Dart and otherwise ignored
            // here, so the first outcome stands and no zombie replaces it.
            val alreadyFinished = !rememberTerminal(id)
            if (alreadyFinished) {
                Log.d(TAG, "ignoring a second terminal state for $id ($status)")
            } else {
                onTerminal(id, job, status, payload, pausedSnapshot)
            }
        } else {
            val job = (jobs[id] ?: DownloadJob(id)).apply {
                this.status = status
                val reported = (payload["progress"] as? Number)?.toDouble()
                if (status == STATUS_CONVERTING) {
                    // The conversion's own progress. The download's stays as
                    // it was, so a pause still says how far the bytes got.
                    conversion = reported
                    speed = null
                    eta = null
                } else {
                    conversion = null
                    reported?.let { progress = it }
                }
                (payload["totalBytes"] as? Number)?.let { totalBytes = it.toLong() }
                (payload["speedBytesPerSecond"] as? Number)?.let { speed = it.toLong() }
                (payload["etaSeconds"] as? Number)?.let { eta = it.toLong() }
            }
            jobs[id] = job

            // Keyed on "have we asked for the service for this job", NOT on
            // "is this the first time the job is in the map".
            //
            // It used to be `if (existing == null) startService()`. But
            // startDownload calls [setTitle] before the engine emits anything,
            // and setTitle creates the map entry — so by the time the first
            // event arrived, `existing` was never null and the foreground
            // service was never started for any download that had a title,
            // which is every download. The progress notification still
            // appeared (updateNotification posts it directly), which is what
            // made it look as though the service was running. It was not:
            // the process had no foreground protection at all, and the
            // "ongoing" notification was a plain one that nothing removed when
            // the process died.
            val firstEvent = !job.serviceRequested
            if (firstEvent) {
                job.serviceRequested = true
                startService()
            }

            // This download's own notification, throttled per job so one
            // chatty download cannot starve another's updates.
            val now = System.currentTimeMillis()
            if (firstEvent || now - job.lastNotifiedAtMs >= NOTIFICATION_INTERVAL_MS) {
                job.lastNotifiedAtMs = now
                notifier?.showProgress(progressOf(job))
            }

            // The summary only states how many are running, so it needs
            // rewriting when that count changes, not on every tick.
            if (firstEvent) updateSummary()
        }
    }

    private fun onTerminal(
        id: String,
        job: DownloadJob?,
        status: String,
        payload: Map<String, Any?>,
        pausedSnapshot: DownloadProgress?,
    ) {
        val n = notifier
        val state = when (status) {
            "completed" -> DownloadNotifier.TerminalState.COMPLETED
            "canceled" -> DownloadNotifier.TerminalState.CANCELED
            else -> DownloadNotifier.TerminalState.FAILED
        }

        // A short, localized reason only. The raw message is yt-dlp/FFmpeg's
        // own stderr tail ("WARNING: --paths is ignored … ERROR:
        // Postprocessing: Conversion failed!") — it stays in the event payload
        // for the in-app technical details and in logcat, never in the
        // notification body.
        val reason = if (state == DownloadNotifier.TerminalState.FAILED) {
            n?.failureReason(
                payload["errorCode"] as? String,
                payload["errorMessage"] as? String,
            )
        } else {
            null
        }

        // What this download was, for the notification to keep saying. A
        // cancelled *paused* job has already left the live set, so its
        // snapshot comes from the paused record instead — without it, Cancel
        // produced a notification with no title and no progress.
        // Three sources, in order of how close they are to the truth: the
        // snapshot taken when this job paused, the live job, and — for a
        // cancellation that arrives after a restart, when neither exists — the
        // notification's own record of itself. Without the last one, Cancel on
        // a paused notification that outlived the app produced a bare
        // "Download cancelled" with nothing to say which video it was.
        val context = pausedSnapshot
            ?: job?.let { progressOf(it) }
            ?: n?.postedContextOf(id)
            ?: DownloadProgress(id, null, null, null)

        // A cancellation is an update of the notification the user acted on:
        // same id, same channel, nothing cancelled first. A completion or
        // failure moves to the result channel so it can surface, which Android
        // implements as a replacement — unavoidable, and right for news the
        // user did not ask for.
        if (state != DownloadNotifier.TerminalState.CANCELED) {
            n?.clearProgress(id)
        }

        // Recorded whether or not a Flutter engine is attached right now: on
        // the share path there frequently is none by the time a download
        // ends, and the job store must still learn the real outcome instead
        // of later guessing "interrupted".
        outcomes?.record(payload)

        // Completed, failed or cancelled: this selection may be downloaded
        // again, so it stops being claimed. Done here rather than only in Dart
        // so a claim cannot outlive the isolate that made it.
        releaseSelection(id)

        // Written before the service is released, so a cancellation is a
        // genuine in-place update of the notification that is on screen. It
        // survives the release because the summary now declines to go while
        // any child of the group is posted — see
        // DownloadNotifier.clearSummary.
        n?.showTerminal(id, context, state, reason)

        // A finished download can leave paused ones behind, and those still
        // need the group's anchor — so this is the same decision as a pause.
        releaseService(childRemains = true)
    }

    /// Records the user-facing title for a job, supplied when the download is
    /// requested. Only a media title the user already chose — never a URL.
    fun setTitle(id: String, title: String?) {
        val clean = title?.trim()?.takeIf { it.isNotEmpty() } ?: return
        jobs.getOrPut(id) { DownloadJob(id) }.title = clean
    }

    fun activeCount(): Int = jobs.size

    fun isActive(id: String): Boolean = jobs.containsKey(id)

    /// The downloads this process is genuinely running.
    ///
    /// The authoritative answer to a question Dart cannot answer for itself.
    /// Both Flutter engines — the main app's and the share panel's — keep
    /// their own isolate's copy of the job store, and a job persisted as
    /// "downloading" may be running here, or may belong to a process Android
    /// killed. This map is the only thing that knows.
    fun activeJobIds(): Set<String> = synchronized(jobs) { jobs.keys.toSet() }

    fun hasLiveJobs(): Boolean = synchronized(jobs) { jobs.isNotEmpty() }

    /// Swaps a dead job's frozen progress notification for an honest,
    /// dismissible one. Driven by Dart, which is the side that knows — from
    /// its persisted record — which jobs were running when the last process
    /// ended and whether each can be continued.
    fun reportInterrupted(id: String, title: String?, resumable: Boolean) {
        if (isActive(id)) return
        // This job's own frozen progress notification, and the summary that
        // outlived the dead process with it. Other downloads — if this process
        // has any — keep theirs.
        notifier?.clearProgress(id)
        if (!hasLiveJobs()) notifier?.clearSummary()
        notifier?.showInterrupted(id, title, resumable)
    }

    /// Clears notifications stranded by a process that died mid-download:
    /// the group summary and every per-download progress notification it left
    /// behind. Safe to call at any time — with a live job it does nothing.
    fun clearOrphanedNotification() {
        if (hasLiveJobs()) return
        // Progress notifications first: the sweep spares paused ones, and
        // clearing the summary then declines while any of those remain, so a
        // download paused before the process died keeps its notification.
        notifier?.clearOrphanedProgress()
        notifier?.clearSummary()
    }

    // -------------------------------------------------------- notification

    /// A download the user stopped and means to continue.
    ///
    /// Replaces its progress notification with a paused one at the same id, so
    /// there is never a frozen progress bar for a job that is not running, and
    /// releases the foreground service when it was the last live job.
    private fun onPaused(id: String, job: DownloadJob?) {
        // The whole snapshot, not just the title: once this job leaves the
        // live set its progress is nowhere else, and a Cancel pressed on the
        // paused notification still has to be able to say which download it
        // was and how far it had got.
        rememberPaused(id, pausedProgressOf(id, job))

        // The notification first, and as an update: this download's own
        // notification is still posted, so writing the paused state to the
        // same id changes the entry the user is looking at. Nothing is
        // cancelled — a clear here was what produced a visible disappear and
        // reappear — and nothing is re-posted afterwards.
        notifier?.showPaused(pausedJobs.getValue(id))

        releaseService(childRemains = true)
    }

    /// Decides what the foreground service and its summary do now that the
    /// set of running downloads has changed.
    ///
    /// The summary is not only the service's notification, it is the group's
    /// anchor: on a real device, removing it takes the group's children with
    /// it. That is what made a paused download's notification disappear the
    /// instant the last active download stopped — the child was never
    /// cancelled by any code, it went with the summary.
    ///
    /// So the summary is removed only when nothing is left that needs a
    /// notification. While a paused download still does, it is rewritten to
    /// say so and then *detached* from the service rather than removed: the
    /// service stops, the notification stays, and the group keeps its anchor.
    private fun releaseService(childRemains: Boolean) {
        // Always rewritten before anything else happens to the service, so
        // what remains on screen is true the moment it is left behind.
        updateSummary()

        // Decided from what this registry knows it has just done, never from
        // the system's list of posted notifications: a notification posted a
        // moment ago may not be in that list yet, and reading it at that
        // instant is how a fresh "Download cancelled" could be judged absent
        // and lose its summary — and, with it, itself.
        when (NotificationLifecycle.release(jobs.size, pausedJobs.size, childRemains)) {
            NotificationLifecycle.Release.KEEP_RUNNING -> Unit
            // Nothing is running — no process, no transfer, no battery or
            // network work — and the service does not stay alive. Only its
            // notification does, as the anchor for what is still on screen.
            NotificationLifecycle.Release.STAND_DOWN_KEEP_SUMMARY -> standDownKeepingSummary()
            NotificationLifecycle.Release.STOP_AND_REMOVE_SUMMARY -> stopService()
        }
    }

    /// The paused notification's content: this download exactly as it was when
    /// it stopped, so the bar holds its real position instead of resetting.
    private fun pausedProgressOf(id: String, job: DownloadJob?): DownloadProgress =
        if (job != null) progressOf(job) else DownloadProgress(id, null, null, null)

    /// Forgets that a download was paused, because a new run of it is starting.
    ///
    /// Called from the engine before the run can emit anything, so the handover
    /// from "paused" to "running" has no window in which an event could be
    /// mistaken for the old run's.
    fun forgetPaused(downloadId: String) {
        pausedJobs.remove(downloadId)
    }

    private fun rememberPaused(id: String, progress: DownloadProgress) {
        pausedJobs[id] = progress
        while (pausedJobs.size > MAX_REMEMBERED_PAUSED) {
            val oldest = pausedJobs.keys.firstOrNull() ?: break
            pausedJobs.remove(oldest)
        }
    }

    private fun updateSummary() {
        notifier?.updateSummary(summarize())
    }

    /// One live download as its own notification shows it.
    private fun progressOf(job: DownloadJob): DownloadProgress {
        // The parts are kept apart as well as joined: the running notification
        // shows "498 MB / 972 MB  •  5.1 MB/s" exactly as before, while a
        // terminal state can show the bytes on their own and leave out a speed
        // that no longer means anything. Both from the values the engine
        // really reported — never an estimate.
        val transferred = ProgressText.transferred(job.progress, job.totalBytes)
        val speed = ProgressText.speed(job.speed)
        return DownloadProgress(
            id = job.id,
            title = job.title,
            percent = job.progress?.let { p -> if (p < 0) null else p.coerceIn(0.0, 100.0).toInt() },
            detail = ProgressText.detail(transferred, speed),
            transferred = transferred,
            size = ProgressText.size(job.totalBytes),
            speed = speed,
            etaSeconds = job.eta,
            converting = job.status == STATUS_CONVERTING,
            conversionPercent = job.conversion?.let { c -> c.coerceIn(0.0, 100.0).toInt() },
        )
    }

    /// Records a download as finished. False when it already was, which is
    /// what makes a duplicate terminal event a no-op.
    private fun rememberTerminal(id: String): Boolean = synchronized(finished) {
        if (!finished.add(id)) return@synchronized false
        while (finished.size > MAX_REMEMBERED_TERMINALS) {
            val oldest = finished.iterator()
            if (!oldest.hasNext()) break
            val first = oldest.next()
            finished.remove(first)
        }
        true
    }

    fun summarize(): DownloadSummary {
        val snapshot = synchronized(jobs) { jobs.values.toList() }
        val primary = snapshot.firstOrNull()

        // The summary states only how many downloads are running; per-download
        // progress lives on each download's own notification. The primary
        // fields are kept for callers that still describe "a" download.
        return DownloadSummary(
            activeCount = snapshot.size,
            pausedCount = pausedJobs.size,
            primaryId = primary?.id,
            primaryTitle = primary?.title,
            percent = null,
            detail = null,
        )
    }

    // ------------------------------------------------------------- service

    private fun startService() {
        val ctx = appContext ?: return
        try {
            val intent = Intent(ctx, DownloadService::class.java).apply {
                action = DownloadService.ACTION_START
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ctx.startForegroundService(intent)
            } else {
                ctx.startService(intent)
            }
        } catch (throwable: Throwable) {
            // A refused foreground start (background-start restrictions) must
            // not stop the download — it only loses the process protection
            // and the notification.
            Log.w(TAG, "Could not start the download foreground service", throwable)
        }
    }

    /// Stops the service but leaves its notification posted, as the group
    /// anchor for the paused downloads that remain.
    ///
    /// Uses the platform's own mechanism for exactly this —
    /// `stopForeground(STOP_FOREGROUND_DETACH)`, documented since API 24 to
    /// leave the notification in place and detach it from the service's
    /// lifecycle — rather than removing the notification and posting it again,
    /// which is what produced the visible flicker.
    private fun standDownKeepingSummary() {
        val ctx = appContext ?: return

        // Nothing to stand down: the summary is simply left posted. Sending
        // this to a service that has not promoted yet would also risk the
        // "did not then call startForeground()" crash.
        if (!DownloadService.isForeground) return

        try {
            ctx.startService(
                Intent(ctx, DownloadService::class.java).apply {
                    action = DownloadService.ACTION_STAND_DOWN
                }
            )
        } catch (throwable: Throwable) {
            // Background-start restrictions can refuse this. The service then
            // keeps running until Android stops it, which is the safe way for
            // this to fail: the notification stays either way.
            Log.w(TAG, "Could not ask the service to stand down", throwable)
        }
    }

    private fun stopService() {
        val ctx = appContext ?: return

        // Only stop a service that has actually entered the foreground.
        // Stopping one that was started with startForegroundService() but has
        // not reached onStartCommand yet makes Android raise "did not then
        // call startForeground()". That window is real now that the service
        // genuinely starts: a download that fails within milliseconds emits
        // its terminal event before the service is up. In that case the
        // service stops itself right after promoting — see
        // DownloadService.onStartCommand.
        if (DownloadService.isForeground) {
            try {
                ctx.stopService(Intent(ctx, DownloadService::class.java))
            } catch (throwable: Throwable) {
                Log.w(TAG, "Could not stop the download service", throwable)
            }
        }
        notifier?.clearSummary()
    }

    /// Claims [selectionKey] for [downloadId], or reports who already has it.
    ///
    /// Atomic across both Flutter engines because there is only one
    /// [SelectionClaims] in the process and the whole read-then-write is
    /// inside one `synchronized` block there. Two isolates asking at the same
    /// moment are serialised: exactly one sees a free selection.
    ///
    /// The claim is provisional until the download is actually started — see
    /// [SelectionClaims] for why that matters and what it protects against.
    ///
    /// [confirmed] is for a caller re-asserting the claim of a job it has read
    /// from the shared record, whose ownership is not provisional.
    internal fun claimSelection(
        selectionKey: String,
        downloadId: String,
        confirmed: Boolean = false,
    ): SelectionClaims.Outcome = SelectionClaims.claim(
        selectionKey,
        downloadId,
        System.currentTimeMillis(),
        confirmed,
    )

    /// The selection this download holds, if any — recorded with its saved
    /// request so a background Continue re-establishes the same claim.
    fun selectionKeyOf(downloadId: String): String? = SelectionClaims.keyOf(downloadId)

    /// Records that this download has started, so its claim is final.
    fun confirmSelection(downloadId: String) = SelectionClaims.confirm(downloadId)

    /// Gives up whatever selection [downloadId] had claimed. Idempotent.
    fun releaseSelection(downloadId: String) = SelectionClaims.release(downloadId)

    /// How many Flutter engines are listening right now. Diagnostics only.
    fun sinkCount(): Int = sinks.size

    /// Returns and forgets the recorded outcomes for these jobs. See
    /// [DownloadOutcomeStore].
    fun takeOutcomes(ids: Collection<String>): List<Map<String, Any?>> =
        outcomes?.take(ids).orEmpty()

    /// Routed from one download's Pause action.
    ///
    /// Addressed only, like [cancel], and for the same reason: a pause that
    /// fell back to "whichever job is first" would stop a download the user
    /// never touched.
    ///
    /// Everything about idempotency is handled where the process actually is
    /// — see `EngineChannelHandler.pauseDownloadById`. Here it is enough that
    /// a job which is not running cannot be paused, and that an id with no
    /// engine in this process only has its stale notification cleared.
    fun pause(downloadId: String?) {
        val id = downloadId?.trim()
        if (id.isNullOrEmpty()) {
            Log.w(TAG, "pause action carried no download id; ignoring")
            return
        }

        if (!isActive(id)) {
            // Already paused: a Pause that lost the race with the pause it is
            // repeating. The paused notification is the correct state and the
            // one the user is looking at, so it is left exactly as it is —
            // clearing it here would take away the notification this whole
            // path exists to keep.
            if (pausedJobs.containsKey(id)) {
                Log.i(TAG, "pause for an already paused download; nothing to do")
                return
            }

            // Finished, or left over from a process that is gone. Nothing to
            // stop, so nothing is touched on disk.
            Log.i(TAG, "pause for a download that is not running; clearing it")
            notifier?.clearProgress(id)
            return
        }

        val handler = engineHandler
        if (handler == null) {
            Log.w(TAG, "no engine in this process; clearing the stale notification")
            notifier?.clearProgress(id)
            return
        }

        handler.pauseDownloadById(id)
    }

    /// Whether this process paused [downloadId] and is holding its snapshot.
    fun isPaused(downloadId: String): Boolean = pausedJobs.containsKey(downloadId)

    /// Continues a download in the background, from its notification.
    ///
    /// No Activity, no Flutter engine and no job store are involved: the
    /// request comes from the native record the engine kept when the download
    /// first started, and goes back through the engine's own start path — the
    /// same download id, workspace, partial data and notification.
    ///
    /// When it cannot be done — no saved request, or the selection already
    /// owned by another download — the notification says so in place and
    /// nothing is started. The app is never opened on its own.
    ///
    /// Returns whether a download is now running for [downloadId].
    fun resumeInBackground(downloadId: String?): Boolean {
        val id = downloadId?.trim()
        if (id.isNullOrEmpty()) {
            Log.w(TAG, "continue action carried no download id; ignoring")
            return false
        }

        val handler = engineHandler ?: return false
        return when (handler.resumeFromRecord(id)) {
            EngineChannelHandler.BackgroundResume.STARTED,
            EngineChannelHandler.BackgroundResume.ALREADY_RUNNING -> true
            EngineChannelHandler.BackgroundResume.UNAVAILABLE -> {
                Log.i(TAG, "continue unavailable for $id; saying so in its notification")
                notifier?.showResumeUnavailable(id)
                false
            }
        }
    }

    /// Removes one download's notification, for a job that has been discarded
    /// rather than finished — a dismissed interrupted job, a cancelled paused
    /// one. Never touches a live job's notification.
    fun forgetNotification(downloadId: String) {
        if (isActive(downloadId)) return
        pausedJobs.remove(downloadId)
        notifier?.clearProgress(downloadId)
    }

    /// Routed from one download's Cancel action.
    ///
    /// Addressed only: an action with no id cancels nothing. It used to fall
    /// back to `jobs.keys.first()`, which meant a Cancel whose extra went
    /// missing would stop an unrelated download.
    ///
    /// Idempotent by construction. Cancelling an id that is already finished,
    /// unknown, or from a previous process reaches a `destroyProcessById` that
    /// simply reports false; the only visible effect is that the stale
    /// notification for that id is cleared.
    fun cancel(downloadId: String?) {
        val id = downloadId?.trim()
        if (id.isNullOrEmpty()) {
            Log.w(TAG, "cancel action carried no download id; ignoring")
            return
        }

        if (!isActive(id)) {
            // No process to stop. That does not make this a no-op: Cancel has
            // always meant "and throw the partial away", and a paused download
            // is the case where there is a partial but nothing running. The
            // engine discards the workspace and reports the cancellation, so
            // the job store learns it exactly as it would for a live cancel.
            val handler = engineHandler
            if (handler != null && handler.cancelStoppedDownload(id)) {
                // The paused record is left for the terminal event to consume:
                // it is the best description of this download there is, and
                // the cancelled notification is built from it. Removing it
                // here, before that event is processed, left the notification
                // to fall back on weaker sources.
                Log.i(TAG, "cancelled a stopped download and discarded its partial")
                return
            }

            // Nothing on record anywhere — no partial, no saved request, no
            // pause — so this is a notification left behind by a job that no
            // longer exists, and taking it away is the honest outcome.
            Log.i(TAG, "cancel for a download that no longer exists: clearing it")
            pausedJobs.remove(id)
            notifier?.clearProgress(id)
            return
        }

        val handler = engineHandler
        if (handler == null) {
            Log.w(TAG, "no engine in this process; clearing the stale notification")
            notifier?.clearProgress(id)
            return
        }

        handler.cancelDownloadById(id)
    }

    private const val NOTIFICATION_INTERVAL_MS = 700L

    private const val STATUS_CONVERTING = "converting"

    private const val MAX_REMEMBERED_TERMINALS = 32

    private const val MAX_REMEMBERED_PAUSED = 32
}

/// Live state for one running download. Durable state lives in the Dart job
/// store; this is only what the notification and service need.
class DownloadJob(val id: String) {
    var title: String? = null

    /// Whether the foreground service has been requested for this job.
    var serviceRequested: Boolean = false

    /// When this job's own notification was last rewritten. Per job, so two
    /// downloads cannot throttle each other.
    var lastNotifiedAtMs: Long = 0L
    var status: String = "started"
    var progress: Double? = null
    var totalBytes: Long? = null
    var speed: Long? = null
    var eta: Long? = null

    /// While the audio is converted (MP3): how far that has got, 0–100.
    var conversion: Double? = null
}
