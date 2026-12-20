// android/app/src/main/kotlin/com/example/fetchy/download/DownloadNotifier.kt
package com.example.fetchy.download

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.example.fetchy.MainActivity
import com.example.fetchy.R

/// Everything the user sees about a download while Fetchy is not in front of
/// them.
///
/// ## One notification per download, grouped
///
/// Each running download gets its own notification, with its own title,
/// progress, byte counts and — crucially — its own Cancel action carrying that
/// download's id. They are tied together with [GROUP_KEY], and one summary
/// notification ([NOTIFICATION_SUMMARY]) stands for the set; that summary is
/// also the notification the foreground service runs on, because Android
/// requires a service to hold exactly one.
///
/// This replaced a single synthetic "Downloading 2 items" notification whose
/// Cancel action targeted whichever job happened to be first in the map. With
/// two downloads running, that button could only ever cancel one of them, and
/// which one depended on iteration order. Now the action is addressed, so
/// nothing depends on ordering.
///
/// Every notification here shares one identity: the small icon is always
/// Fetchy's own mark, state is expressed through title, text, progress and
/// actions — never by swapping the icon for a generic glyph.
///
/// Nothing here ever reads or prints a URL, cookie, session value, header, or
/// raw yt-dlp/FFmpeg output. Those stay in the event payload for the in-app
/// technical details and in logcat; a notification only gets a media title the
/// user chose and a short, localized state line.
class DownloadNotifier(private val context: Context) {

    private val manager = NotificationManagerCompat.from(context)

    init {
        ensureChannels()
    }

    /// Two channels so progress can be silent and low-priority while a
    /// completion or failure is allowed to actually surface.
    private fun ensureChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return

        val system = context.getSystemService(NotificationManager::class.java) ?: return

        system.createNotificationChannel(
            NotificationChannel(
                CHANNEL_PROGRESS,
                context.getString(R.string.download_channel_progress),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = context.getString(R.string.download_channel_progress_desc)
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
        )

        system.createNotificationChannel(
            NotificationChannel(
                CHANNEL_RESULT,
                context.getString(R.string.download_channel_result),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = context.getString(R.string.download_channel_result_desc)
            }
        )
    }

    /// Whether the user would actually see anything. On Android 13+ a denied
    /// POST_NOTIFICATIONS makes every post a no-op — the download still runs,
    /// it is simply invisible, which is why nothing downstream treats this as
    /// a failure.
    fun notificationsVisible(): Boolean = try {
        manager.areNotificationsEnabled()
    } catch (throwable: Throwable) {
        false
    }

    /// The words every notification is composed from, in the user's language.
    private val labels = object : NotificationContent.Labels {
        override val downloading get() = context.getString(R.string.download_notification_downloading)
        override val starting get() = context.getString(R.string.download_notification_starting)
        override val finishing get() = context.getString(R.string.download_notification_finishing)
        override val converting get() = context.getString(R.string.download_notification_converting)
        override val paused get() = context.getString(R.string.download_notification_paused_short)
        override fun pausedAt(percent: Int) =
            context.getString(R.string.download_notification_paused_at, percent)
        override val pausedHint get() = context.getString(R.string.download_notification_paused_detail)
        override val complete get() = context.getString(R.string.download_notification_complete)
        override val failed get() = context.getString(R.string.download_notification_failed)
        override val cancelled get() = context.getString(R.string.download_notification_canceled)
        override val interrupted get() = context.getString(R.string.download_notification_interrupted)
        override val interruptedResumable get() =
            context.getString(R.string.download_notification_interrupted_resumable)
        override val interruptedRestart get() =
            context.getString(R.string.download_notification_interrupted_restart)
        override val resumeUnavailable get() =
            context.getString(R.string.download_notification_resume_unavailable_title)
        override val resumeUnavailableHint get() =
            context.getString(R.string.download_notification_resume_unavailable)
        override fun percent(percent: Int) =
            context.getString(R.string.download_notification_percent, percent)
        override fun eta(seconds: Long): String? {
            val (unit, count) = ProgressText.eta(seconds) ?: return null
            val plural = when (unit) {
                ProgressText.EtaUnit.SECONDS -> R.plurals.download_eta_seconds
                ProgressText.EtaUnit.MINUTES -> R.plurals.download_eta_minutes
                ProgressText.EtaUnit.HOURS -> R.plurals.download_eta_hours
            }
            return context.resources.getQuantityString(plural, count, count)
        }
    }

    /// Applies composed [lines]: title, collapsed line, expanded body, header.
    private fun NotificationCompat.Builder.show(lines: NotificationContent.Lines): NotificationCompat.Builder {
        setContentTitle(lines.title)
        setContentText(lines.text)
        setSubText(lines.subText)
        val body = lines.expanded ?: lines.text
        if (!body.isNullOrEmpty()) setStyle(NotificationCompat.BigTextStyle().bigText(body))
        return this
    }

    /// The shared skeleton every Fetchy download notification is built on.
    private fun base(channel: String, heading: String, mediaTitle: String?): NotificationCompat.Builder =
        NotificationCompat.Builder(context, channel)
            .setSmallIcon(SMALL_ICON)
            .setContentTitle(heading)
            .apply { mediaTitle?.let { setContentText(it) } }
            .setGroup(GROUP_KEY)
            .setContentIntent(openAppIntent())

    // ------------------------------------------------------------- summary

    /// The group summary, and the notification the foreground service holds.
    ///
    /// Deliberately carries no per-download progress and no Cancel action:
    /// each download's own notification owns both, so there is never a button
    /// here whose target would have to be guessed.
    ///
    /// It is also the group's **anchor**. On a real device, removing this
    /// notification takes the group's children with it — which is how a paused
    /// download's notification vanished the moment the last active download
    /// stopped. So it outlives the service while any paused download still
    /// needs a notification, and it has to be able to say so truthfully:
    /// hence the paused wording below. It never claims a download is running
    /// when none is.
    ///
    /// Built even when notifications are hidden: a foreground service must
    /// supply one regardless, and Android simply does not display it.
    fun buildSummary(snapshot: DownloadSummary): Notification {
        val active = snapshot.activeCount
        val paused = snapshot.pausedCount

        val heading = when {
            active > 1 ->
                context.getString(R.string.download_notification_multi, active)
            active == 1 ->
                context.getString(R.string.download_notification_downloading)
            paused > 1 ->
                context.getString(R.string.download_notification_paused_multi, paused)
            paused == 1 ->
                context.getString(R.string.download_notification_paused)
            // Nothing running and nothing paused. The summary is still posted
            // only because a finished download's notification is anchored to
            // it — removing it would take that notification too — so it
            // claims nothing about downloading at all.
            else ->
                context.getString(R.string.download_notification_summary_idle)
        }

        // "Downloading 2 items  •  1 paused". Only when both are true, and the
        // active part always comes first because that is the work in progress.
        val line = if (active > 0 && paused > 0) {
            "$heading  •  ${context.getString(R.string.download_notification_paused_count, paused)}"
        } else {
            heading
        }

        return NotificationCompat.Builder(context, CHANNEL_PROGRESS)
            .setSmallIcon(SMALL_ICON)
            .setContentTitle(line)
            .setGroup(GROUP_KEY)
            .setGroupSummary(true)
            // Ongoing only while there is work in flight or waiting. Once only
            // finished downloads are left, the summary is dismissable along
            // with them.
            .setOngoing(active > 0 || paused > 0)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(
                // Nothing is progressing when only paused downloads remain.
                if (active > 0) {
                    NotificationCompat.CATEGORY_PROGRESS
                } else {
                    NotificationCompat.CATEGORY_STATUS
                }
            )
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openAppIntent())
            .build()
    }

    fun updateSummary(snapshot: DownloadSummary) {
        post(NOTIFICATION_SUMMARY, buildSummary(snapshot))
    }

    // ------------------------------------------------- one live download

    /// One running download: its own title, its own progress, and a Cancel
    /// action addressed to [progress.id] alone.
    fun showProgress(progress: DownloadProgress) {
        val lines = NotificationContent.downloading(progress, labels)
        val builder = base(CHANNEL_PROGRESS, lines.title, null)
            .show(lines)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)

        // Carried on the notification itself, so whatever happens to this
        // download later can still say which one it was — see
        // [postedContextOf].
        builder.addExtras(contextExtras(progress))

        // Indeterminate before the first byte — the real gap between
        // "started" and the engine's first report can be several seconds —
        // and while the file is being finished at 100%.
        val percent = if (progress.converting) progress.conversionPercent else progress.percent
        if (lines.indeterminate || percent == null) {
            builder.setProgress(0, 0, true)
        } else {
            builder.setProgress(100, percent, false)
        }

        // Pause first: it is the reversible one, and putting it where the
        // thumb lands makes the destructive action the deliberate choice.
        // Continue is deliberately absent — there is nothing to continue
        // while this download is running.
        builder.addAction(
            ICON_PAUSE,
            context.getString(R.string.download_action_pause),
            pauseIntent(progress.id),
        )
        builder.addAction(
            ICON_CANCEL,
            context.getString(R.string.download_action_cancel),
            cancelIntent(progress.id),
        )

        post(notificationIdFor(progress.id), builder.build())
    }

    /// Removes one download's progress notification, leaving every other one
    /// — and the group — alone.
    fun clearProgress(downloadId: String) {
        try {
            manager.cancel(notificationIdFor(downloadId))
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not clear a progress notification", throwable)
        }
    }

    /// A download the user paused: stopped, with its partial data kept.
    ///
    /// This is an **in-place update of the download's own notification**, not a
    /// replacement for it. Everything that gives a posted notification its
    /// identity is deliberately unchanged — the same per-download id, the same
    /// group, and the same channel as [showProgress] — so Android redraws the
    /// existing entry where it sits instead of removing one notification and
    /// adding another. Nothing is cancelled first; a bare `notify` on an id
    /// that is already posted *is* the update.
    ///
    /// The channel matters as much as the id. A notification cannot be moved
    /// between channels by re-posting: the system drops the old entry and adds
    /// a new one, which is exactly the remove/re-add this avoids. That is why
    /// the paused state stays on the progress channel even though it is not
    /// progressing, and why the orphan sweep recognises it by [EXTRA_PAUSED]
    /// instead of by its channel.
    ///
    /// Carries Continue and Cancel, never Pause, and keeps the progress bar at
    /// the position it really stopped at — the bytes are on disk, so the bar is
    /// true, and keeping it is what makes this read as the same download
    /// changing state.
    fun showPaused(progress: DownloadProgress) {
        val downloadId = progress.id
        val lines = NotificationContent.paused(progress, labels)
        val builder = base(CHANNEL_PROGRESS, lines.title, null)
            .show(lines)
            // Persistent on purpose. A paused download is unfinished work the
            // user has to come back to, and this notification is the way back
            // to it. Not auto-cancelling either, so tapping an action cannot
            // take it away — only Continue or Cancel ends it.
            .setOngoing(true)
            .setAutoCancel(false)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            // Lets the launch-time orphan sweep tell a paused download from a
            // progress notification stranded by a dead process, now that the
            // two share a channel. Cheaper and less intrusive than a third
            // channel, which would also have broken the in-place update.
            .addExtras(
                contextExtras(progress).apply { putBoolean(EXTRA_PAUSED, true) }
            )

        // The real last position, held still. Not indeterminate: nothing is
        // being waited on.
        progress.percent?.let { builder.setProgress(100, it, false) }

        builder.addAction(
            ICON_CONTINUE,
            context.getString(R.string.download_action_continue),
            resumeIntent(downloadId),
        )
        builder.addAction(
            ICON_CANCEL,
            context.getString(R.string.download_action_cancel),
            cancelIntent(downloadId),
        )

        // A plain notify on an id that is already showing: an update, not a
        // post. No cancel precedes it, here or anywhere on the pause path.
        post(notificationIdFor(downloadId), builder.build())
    }

    /// Continue was tapped but this download cannot be resumed from here.
    ///
    /// Its saved request is missing or unreadable, or the same selection is
    /// already being downloaded by another job. Nothing is started and the app
    /// is not opened on its own: the notification says so, in place — same
    /// id, same channel — and offers to open Fetchy, which only happens if the
    /// user asks.
    fun showResumeUnavailable(downloadId: String) {
        val context = postedContextOf(downloadId)
            ?: DownloadProgress(downloadId, null, null, null)
        val lines = NotificationContent.resumeUnavailable(context, labels)

        val builder = base(CHANNEL_PROGRESS, lines.title, null)
            .show(lines)
            .setOngoing(false)
            .setAutoCancel(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .addExtras(contextExtras(context))
            .addAction(
                ICON_OPEN,
                this.context.getString(R.string.download_action_open),
                openAppIntent(),
            )

        post(notificationIdFor(downloadId), builder.build())
    }

    // ---------------------------------------------------------- terminal

    /// A finished job. Replaces that download's progress notification (same
    /// id), is dismissible, and never carries a Cancel action — there is
    /// nothing left to cancel.
    ///
    /// [reason] must already be short and user-facing — see [failureReason].
    fun showTerminal(
        downloadId: String,
        progress: DownloadProgress,
        state: TerminalState,
        reason: String?,
    ) {
        // Each state says only what is true of it now: a finished download
        // shows its size, never the bytes-and-speed line it had a moment ago,
        // and a cancelled one shows nothing about how far it had got.
        val lines = when (state) {
            TerminalState.COMPLETED -> NotificationContent.complete(progress, labels)
            TerminalState.FAILED -> NotificationContent.failed(progress, reason, labels)
            TerminalState.CANCELED -> NotificationContent.cancelled(progress, labels)
        }

        // A cancellation stays on the channel the download was already on, so
        // it is an update of the notification the user is looking at rather
        // than a new one: a notification cannot change channel in place —
        // re-posting on another channel makes the system drop the old entry
        // and add a new one, which is how Cancel produced a second,
        // context-free "Download cancelled". The user asked for this one, so
        // nothing is lost by it staying on the quiet channel.
        //
        // A completion or a failure is news the user did not ask for and has
        // to be allowed to surface, so those keep the result channel and the
        // replacement it implies.
        val channel = if (state == TerminalState.CANCELED) CHANNEL_PROGRESS else CHANNEL_RESULT

        val builder = base(channel, lines.title, null)
            .show(lines)
            .setAutoCancel(true)
            // Not ongoing: this is what tells the orphan sweep it is a result,
            // not a progress bar left behind by a dead process.
            .setOngoing(false)
            // Its own context, so anything that reads it later still knows
            // which download this was.
            .addExtras(contextExtras(progress))
            .setCategory(
                if (state == TerminalState.FAILED) {
                    NotificationCompat.CATEGORY_ERROR
                } else {
                    NotificationCompat.CATEGORY_STATUS
                }
            )

        post(notificationIdFor(downloadId), builder.build())
    }

    /// Replaces a dead job's frozen progress notification with the truth.
    ///
    /// Dismissible, and with no Cancel action: there is no process left to
    /// cancel, and offering the button would be a second lie.
    fun showInterrupted(
        downloadId: String,
        title: String?,
        resumable: Boolean,
    ) {
        val lines = NotificationContent.interrupted(title, resumable, labels)
        val builder = base(CHANNEL_RESULT, lines.title, null)
            .show(lines)
            .setAutoCancel(true)
            .setCategory(NotificationCompat.CATEGORY_STATUS)

        if (resumable) {
            // The same Continue the paused notification offers, and the same
            // one the card in the app offers: one resume path, three entry
            // points. Offered only when the partial can genuinely be picked
            // up again, which is what [resumable] already decides.
            builder.addAction(
                ICON_CONTINUE,
                context.getString(R.string.download_action_continue),
                resumeIntent(downloadId),
            )
            builder.addAction(
                ICON_CANCEL,
                context.getString(R.string.download_action_cancel),
                cancelIntent(downloadId),
            )
        } else {
            // Nothing here can be continued, so the only honest action is to
            // let the user open Fetchy and decide.
            builder.addAction(
                ICON_OPEN,
                context.getString(R.string.download_action_open),
                openAppIntent(),
            )
        }

        post(notificationIdFor(downloadId), builder.build())
    }

    /// The bare minimum needed to satisfy Android's "a foreground service
    /// must show a notification within seconds" contract while the service is
    /// only starting in order to stop again.
    /// Deliberately not the group summary, and not in the group at all.
    ///
    /// It used to be both, posted at [NOTIFICATION_SUMMARY] — so a Cancel
    /// tapped while nothing was running replaced the real summary with this,
    /// and then removed it on the way out, taking the group's children with
    /// it. That is what wiped the notification Cancel was supposed to be
    /// updating. On its own id and outside the group, it can be removed
    /// without touching anything else.
    fun buildCleanup(): Notification =
        NotificationCompat.Builder(context, CHANNEL_PROGRESS)
            .setSmallIcon(SMALL_ICON)
            .setContentTitle(context.getString(R.string.download_notification_cleanup))
            .setSilent(true)
            .setOngoing(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()

    /// A short, localized reason for a failure notification.
    ///
    /// Reuses the engine's existing error codes rather than inventing a
    /// parallel taxonomy. The raw message is consulted only to recognise a
    /// post-processing failure, which the code alone does not distinguish;
    /// it is never itself shown.
    fun failureReason(errorCode: String?, rawMessage: String?): String {
        val raw = rawMessage?.lowercase().orEmpty()
        val resource = when {
            raw.contains("postprocessing") || raw.contains("conversion failed") ->
                R.string.download_failure_processing

            errorCode == ERROR_STORAGE_PUBLISH_FAILED || raw.contains("no space left") ->
                R.string.download_failure_storage

            errorCode == ERROR_NETWORK -> R.string.download_failure_network

            errorCode == ERROR_BOT_PROTECTION -> R.string.download_failure_blocked

            else -> R.string.download_failure_generic
        }
        return context.getString(resource)
    }

    /// Removes the group summary — unless a paused download still needs it.
    ///
    /// The summary is the group's anchor: removing it takes the group's
    /// children with it on a real device. Declining here is the one place that
    /// guarantees it, for every caller and across process restarts, where a
    /// paused notification can still be posted from a previous run while this
    /// process knows nothing about it. The check reads the posted set rather
    /// than any in-memory state, which is what makes that case work.
    fun clearSummary() {
        if (hasGroupChildren()) {
            Log.i(TAG, "keeping the summary: a download notification is anchored to it")
            return
        }
        try {
            manager.cancel(NOTIFICATION_SUMMARY)
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not clear the summary notification", throwable)
        }
    }

    /// This download's own description, carried on its notification.
    ///
    /// What makes a terminal state able to keep its context without the job
    /// being anywhere in memory: the notification is its own record. A
    /// cancellation arriving after the process restarted — the user tapping
    /// Cancel on a paused notification that outlived the app — reads the title
    /// and progress back from the entry it is about to replace, instead of
    /// posting a bare "Download cancelled" with nothing to say which video it
    /// was.
    fun postedContextOf(downloadId: String): DownloadProgress? = try {
        val system = context.getSystemService(NotificationManager::class.java)
        val id = notificationIdFor(downloadId)
        val posted = system?.activeNotifications?.firstOrNull { it.id == id }
        val extras = posted?.notification?.extras

        if (extras == null || !extras.containsKey(EXTRA_JOB_TITLE)) {
            null
        } else {
            DownloadProgress(
                id = downloadId,
                title = extras.getString(EXTRA_JOB_TITLE),
                percent = extras.getInt(EXTRA_JOB_PERCENT, -1).takeIf { it >= 0 },
                detail = extras.getString(EXTRA_JOB_DETAIL),
                transferred = extras.getString(EXTRA_JOB_TRANSFERRED),
            )
        }
    } catch (throwable: Throwable) {
        Log.w(TAG, "Could not read a notification's own context", throwable)
        null
    }

    private fun contextExtras(progress: DownloadProgress): Bundle = Bundle().apply {
        progress.title?.let { putString(EXTRA_JOB_TITLE, it) }
        progress.percent?.let { putInt(EXTRA_JOB_PERCENT, it) }
        progress.detail?.let { putString(EXTRA_JOB_DETAIL, it) }
        progress.transferred?.let { putString(EXTRA_JOB_TRANSFERRED, it) }
    }

    /// Whether any per-download notification of Fetchy's is posted right now.
    ///
    /// Read back from the system, so it is also true of notifications this
    /// process never posted — a download paused before a restart, say. Any of
    /// them is a child anchored to the summary, and removing the summary takes
    /// its children with it, so this is what [clearSummary] waits for.
    fun hasGroupChildren(): Boolean = try {
        val system = context.getSystemService(NotificationManager::class.java)
        system?.activeNotifications?.any { posted ->
            posted.id != NOTIFICATION_SUMMARY &&
                posted.notification.group == GROUP_KEY
        } ?: false
    } catch (throwable: Throwable) {
        // Unreadable: assume one exists, because wrongly keeping a summary is
        // a stray notification while wrongly removing it loses the user's
        // paused download.
        Log.w(TAG, "Could not read the posted notifications", throwable)
        true
    }

    /// Clears progress notifications left behind by a process that died.
    ///
    /// Per-download notifications cannot be cleared by id after a restart —
    /// the ids were derived from jobs this process has never heard of — so the
    /// posted set is read back instead. Only Fetchy's own *progress*
    /// notifications are touched: a completion or failure the user has not
    /// seen yet is theirs to dismiss, and neither is a paused download, whose
    /// job is still there to be continued.
    fun clearOrphanedProgress() {
        try {
            val system = context.getSystemService(NotificationManager::class.java) ?: return
            for (posted in system.activeNotifications) {
                // Never the summary. It lives on this channel and in this
                // group too, and it is the anchor every other member depends
                // on — whether it may go is decided by [clearSummary], which
                // declines while a paused download needs it.
                if (posted.id == NOTIFICATION_SUMMARY) continue

                // Only *ongoing*, unmarked progress is stranded. A Cancelled
                // notification shares the progress channel so that cancelling
                // can update it in place, and this used to sweep it away with
                // everything else on that channel — on the next cancel or
                // pause tapped with nothing running, and on the next launch.
                // It is not ongoing, so it is no longer mistaken for stranded
                // progress. See NotificationLifecycle.isStrandedProgress.
                val notification = posted.notification
                val stranded = NotificationLifecycle.isStrandedProgress(
                    id = posted.id,
                    summaryId = NOTIFICATION_SUMMARY,
                    inGroup = notification.group == GROUP_KEY,
                    onProgressChannel = Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                        notification.channelId == CHANNEL_PROGRESS,
                    ongoing = notification.flags and Notification.FLAG_ONGOING_EVENT != 0,
                    paused = notification.extras?.getBoolean(EXTRA_PAUSED, false) == true,
                )
                if (stranded) system.cancel(posted.id)
            }
        } catch (throwable: Throwable) {
            // Not being able to tidy up is never worth failing a launch over;
            // the summary is cleared separately in any case.
            Log.w(TAG, "Could not clear orphaned progress notifications", throwable)
        }
    }

    /// One stable notification id per download, so an update replaces that
    /// download's notification and nothing else.
    ///
    /// Derived, never allocated — see [DownloadNotificationIds] for why that
    /// matters and why the summary's id is unreachable from here.
    private fun notificationIdFor(downloadId: String): Int =
        DownloadNotificationIds.forDownload(downloadId)

    private fun post(id: Int, notification: Notification) {
        try {
            manager.notify(id, notification)
        } catch (security: SecurityException) {
            // POST_NOTIFICATIONS denied on 13+. Downloads are unaffected.
            Log.d(TAG, "Notification suppressed — permission not granted")
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not post a download notification", throwable)
        }
    }

    private fun openAppIntent(): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        return PendingIntent.getActivity(
            context,
            REQUEST_OPEN,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /// The Pause action for one specific download. Addressed exactly as
    /// Cancel is, and for the same reason.
    private fun pauseIntent(downloadId: String): PendingIntent {
        val intent = Intent(context, DownloadService::class.java).apply {
            action = DownloadService.ACTION_PAUSE
            putExtra(DownloadService.EXTRA_DOWNLOAD_ID, downloadId)
        }
        return PendingIntent.getService(
            context,
            DownloadNotificationIds.pauseRequestCode(downloadId),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /// The Continue action for one specific download.
    ///
    /// Resumes in the background, through the download service — it does not
    /// open Fetchy. The request it needs is kept natively for exactly this
    /// (see [ResumeRequestStore]), so Continue works with no Activity, no
    /// Flutter engine and no job store loaded, including after the process
    /// that paused the download has died. Tapping the notification's body is
    /// still what opens the app; this action never does.
    private fun resumeIntent(downloadId: String): PendingIntent {
        val intent = Intent(context, DownloadService::class.java).apply {
            action = DownloadService.ACTION_RESUME
            putExtra(DownloadService.EXTRA_DOWNLOAD_ID, downloadId)
        }
        return PendingIntent.getService(
            context,
            DownloadNotificationIds.resumeRequestCode(downloadId),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /// The Cancel action for one specific download.
    ///
    /// The id travels in the Intent *and* in the PendingIntent's request code
    /// — see [DownloadNotificationIds.cancelRequestCode] for why the request
    /// code alone is what keeps two downloads' buttons apart.
    private fun cancelIntent(downloadId: String): PendingIntent {
        val intent = Intent(context, DownloadService::class.java).apply {
            action = DownloadService.ACTION_CANCEL
            putExtra(DownloadService.EXTRA_DOWNLOAD_ID, downloadId)
        }
        return PendingIntent.getService(
            context,
            DownloadNotificationIds.cancelRequestCode(downloadId),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    enum class TerminalState { COMPLETED, FAILED, CANCELED }

    companion object {
        private const val TAG = "FetchyDownloadNotif"

        const val CHANNEL_PROGRESS = "fetchy.downloads.progress"
        const val CHANNEL_RESULT = "fetchy.downloads.result"

        /// Ties every Fetchy download notification into one Android group.
        const val GROUP_KEY = "com.example.fetchy.downloads"

        /// The group summary, and the foreground service's own notification.
        const val NOTIFICATION_SUMMARY = DownloadNotificationIds.SUMMARY

        /// The throwaway notification a service that is only starting in order
        /// to stop again holds. Its own id, and outside the group, so removing
        /// it on the way out cannot touch the summary or any download.
        const val NOTIFICATION_CLEANUP = 4202

        /// Fetchy's notification identity for every state.
        ///
        /// An alias (res/values/notification_icons.xml) for the hook-mark
        /// silhouette: an alpha-only mask at exactly 24dp per density, which
        /// is what a notification small icon must be.
        val SMALL_ICON = R.drawable.ic_stat_fetchy

        /// Marks a notification as a paused download. Read back from the
        /// posted set, so it must stay stable across versions.
        const val EXTRA_PAUSED = "com.example.fetchy.download.PAUSED"

        /// This download's description, carried on its own notification so a
        /// later state can keep it without the job being in memory. Read back
        /// from the posted set, so these must stay stable across versions.
        const val EXTRA_JOB_TITLE = "com.example.fetchy.download.TITLE"
        const val EXTRA_JOB_PERCENT = "com.example.fetchy.download.PERCENT"
        const val EXTRA_JOB_DETAIL = "com.example.fetchy.download.DETAIL"
        const val EXTRA_JOB_TRANSFERRED = "com.example.fetchy.download.TRANSFERRED"

        /// Platform glyphs for the actions.
        ///
        /// Android 12 and later draws standard notification actions as text
        /// chips and does not show these at all; earlier versions, and Wear,
        /// do. They are set because they are correct where they are used and
        /// cost nothing where they are not — the labels carry the meaning
        /// either way. The framework's own glyphs rather than Fetchy's mark:
        /// these are functional controls, not branding.
        private const val ICON_PAUSE = android.R.drawable.ic_media_pause
        private const val ICON_CONTINUE = android.R.drawable.ic_media_play
        private const val ICON_CANCEL = android.R.drawable.ic_menu_close_clear_cancel
        private const val ICON_OPEN = android.R.drawable.ic_menu_view

        private const val REQUEST_OPEN = 4210

        /// Asks the app to continue one download. Handled by MainActivity,
        /// which hands it to the existing resume path.
        const val ACTION_RESUME_DOWNLOAD = "com.example.fetchy.download.RESUME"
        const val EXTRA_DOWNLOAD_ID = "downloadId"

        // Mirrors EngineChannelHandler's error codes — the same strings the
        // Dart side already maps.
        private const val ERROR_STORAGE_PUBLISH_FAILED = "storage_publish_failed"
        private const val ERROR_NETWORK = "network"
        private const val ERROR_BOT_PROTECTION = "bot_protection"
    }
}

/// What the group summary needs to render, derived from the registry rather
/// than computed here.
data class DownloadSummary(
    val activeCount: Int,
    /// Downloads stopped by the user and waiting to be continued. Counted so
    /// the summary can stay truthful while it outlives the service for them.
    val pausedCount: Int = 0,
    val primaryId: String?,
    val primaryTitle: String?,
    val percent: Int?,
    val detail: String?,
)

/// One live download, as its own notification shows it.
data class DownloadProgress(
    val id: String,
    val title: String?,
    val percent: Int?,
    /// The running line: "498 MB / 972 MB  •  5.1 MB/s".
    val detail: String?,
    /// Just the bytes: "498 MB / 972 MB".
    val transferred: String? = null,
    /// The total size alone: "972 MB". What a finished download shows.
    val size: String? = null,
    /// "5.1 MB/s", while one is being reported.
    val speed: String? = null,
    /// Seconds left, as the engine estimates it.
    val etaSeconds: Long? = null,
    /// The download is done and its audio is being converted (MP3).
    val converting: Boolean = false,
    /// How far the conversion has got, when that is known.
    val conversionPercent: Int? = null,
)
