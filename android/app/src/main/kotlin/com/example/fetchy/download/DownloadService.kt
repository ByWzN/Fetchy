// android/app/src/main/kotlin/com/example/fetchy/download/DownloadService.kt
package com.example.fetchy.download

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.Process
import android.util.Log

/// Keeps Fetchy's process alive and foreground-priority while a download is
/// running, so leaving the app — or closing the compact share panel that
/// started it — does not put the download at the mercy of the OS.
///
/// It deliberately runs *no* download logic. The work stays on
/// [com.example.fetchy.EngineChannelHandler]'s executor, which is
/// process-scoped (see [DownloadRegistry]); this service exists purely to tell
/// Android "the user asked for this, please don't kill it".
///
/// Type is `dataSync`, which is what Android documents for a user-initiated
/// transfer of this shape. `shortService` is wrong — it is capped at a few
/// minutes and a large video download routinely exceeds that. WorkManager was
/// not chosen either: it is designed for deferrable work, whereas this is
/// immediate, user-visible, and already has its own executor and progress
/// stream.
///
/// Started via startForegroundService and promoted immediately in
/// onStartCommand, which is required within a few seconds or Android raises
/// ForegroundServiceDidNotStartInTimeException.
class DownloadService : Service() {

    private var notifier: DownloadNotifier? = null

    /// Whether this service has handed its notification over instead of
    /// taking it down. Set by [ACTION_STAND_DOWN], read by [onDestroy] so the
    /// stop does not undo the handover.
    private var summaryDetached = false

    /// The notification this instance is holding as its foreground one, if it
    /// ever entered the foreground. Decides what [onDestroy] may do with it:
    /// the cleanup notification is taken down, the summary is only ever
    /// handed over. See NotificationLifecycle.onDestroy.
    private var foregroundId: Int? = null

    override fun onCreate() {
        super.onCreate()
        notifier = DownloadNotifier(applicationContext)

        // A notification action can start this service in a process where no
        // Activity and no Flutter engine ever ran — Fetchy closed, the user
        // tapping Cancel or Continue in the shade. The engine used to be
        // created only by those, so in that process Cancel found nothing to
        // cancel with and Continue had nothing to start with. It is
        // process-scoped and idempotent, so asking for it here is safe
        // whether or not anything else already has.
        DownloadRegistry.engine(applicationContext)

        Log.i(TAG, "created pid=${Process.myPid()}")
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STAND_DOWN -> {
                // Leave the foreground, and leave the notification. The
                // registry has already rewritten it to say what is actually
                // true — that downloads are paused, not running — and the
                // paused children need it to stay as their group's anchor.
                //
                // DETACH, not REMOVE: the notification is handed over rather
                // than taken down, so nothing in the group is orphaned and
                // nothing has to be re-posted.
                Log.i(TAG, "standing down, leaving the summary posted")
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        stopForeground(STOP_FOREGROUND_DETACH)
                    } else {
                        @Suppress("DEPRECATION")
                        stopForeground(false)
                    }
                    summaryDetached = true
                } catch (throwable: Throwable) {
                    Log.w(TAG, "Could not detach the summary", throwable)
                }
                isForeground = false
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_PAUSE -> {
                // Pause only ever concerns a download that is running, so
                // unlike Cancel there is no stale-notification branch: the
                // registry clears the notification of an id it does not know.
                if (DownloadRegistry.hasLiveJobs()) {
                    // This may be a cold start of the service from the
                    // notification action, and Android wants a foreground
                    // notification within seconds of that.
                    promote()
                    DownloadRegistry.pause(intent.getStringExtra(EXTRA_DOWNLOAD_ID))
                    // The registry stops this service once the last job
                    // leaves the live set — which a pause does.
                } else {
                    // Nothing running to pause. The registry knows the
                    // difference between an id that is already paused — its
                    // notification is the right one, and is left alone — and
                    // one from a job that no longer exists.
                    //
                    // No foreground here: a notification action starts this
                    // service with startService, which carries no deadline to
                    // enter it, and entering it only to leave again is what
                    // used to put a stray "Finishing up…" on screen.
                    Log.i(TAG, "pause with nothing running")
                    DownloadRegistry.pause(intent.getStringExtra(EXTRA_DOWNLOAD_ID))
                    stopSelf()
                }
                return START_NOT_STICKY
            }

            ACTION_RESUME -> {
                // Continue, tapped on a paused or interrupted download's
                // notification. Resumed right here, in the background — no
                // Activity is opened and nothing waits for Flutter.
                val resumed = DownloadRegistry.resumeInBackground(
                    intent.getStringExtra(EXTRA_DOWNLOAD_ID)
                )
                if (resumed) {
                    // A download is running again, so this is a foreground
                    // service again. Allowed from here: the user acting on a
                    // notification is one of the cases in which Android lets
                    // a foreground service start from the background.
                    promote()
                } else {
                    // Nothing started; the registry has already put the reason
                    // in that download's notification. Nothing to hold.
                    stopSelf()
                }
                return START_NOT_STICKY
            }

            ACTION_CANCEL -> {
                if (DownloadRegistry.hasLiveJobs()) {
                    // Promote first: this may be a cold start of the service
                    // from the notification action, and Android requires a
                    // foreground notification within seconds of that.
                    promote()
                    DownloadRegistry.cancel(intent.getStringExtra(EXTRA_DOWNLOAD_ID))
                    // The registry stops this service once the last job clears.
                } else {
                    // Cancel on a download that is not running — a paused
                    // one, usually, possibly in a process the app never ran
                    // in. The registry discards its partial and reports the
                    // cancellation, and that report is what turns the
                    // notification into "Download cancelled" in place.
                    //
                    // This branch used to sweep orphaned progress and enter
                    // the foreground on a cleanup notification before
                    // stopping. The sweep could take a just-cancelled
                    // notification with it, and the foreground entry was
                    // never required — a notification action starts this
                    // service with startService, which carries no foreground
                    // deadline. Both are gone; the service just stops.
                    Log.i(TAG, "cancel with nothing running")
                    DownloadRegistry.cancel(intent.getStringExtra(EXTRA_DOWNLOAD_ID))
                    stopSelf()
                }
                return START_NOT_STICKY
            }
        }

        promote()

        // The download may already have finished — a fast failure can emit
        // its terminal event between startForegroundService() and this call.
        // The registry deliberately does not stopService() a service that has
        // not reached the foreground yet (doing so is exactly what raises
        // "startForegroundService() did not then call startForeground()"), so
        // this is where that case ends: promoted, then immediately stopped.
        if (!DownloadRegistry.hasLiveJobs()) {
            Log.i(TAG, "started after the last job already finished; stopping")
            stopSelf()
        }

        // Not sticky: a process death mid-download cannot be resumed
        // automatically, so relaunching an empty service would only produce a
        // notification for work that is not happening.
        return START_NOT_STICKY
    }

    private fun promote() {
        // The group summary doubles as the service's own notification: Android
        // requires exactly one, and each download's progress lives on its own
        // notification inside the same group.
        val notification = (notifier ?: DownloadNotifier(applicationContext))
            .buildSummary(DownloadRegistry.summarize())

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                foregroundId = DownloadNotifier.NOTIFICATION_SUMMARY
                startForeground(
                    DownloadNotifier.NOTIFICATION_SUMMARY,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                foregroundId = DownloadNotifier.NOTIFICATION_SUMMARY
                startForeground(DownloadNotifier.NOTIFICATION_SUMMARY, notification)
            }
            isForeground = true
            Log.i(TAG, "in foreground pid=${Process.myPid()}")
        } catch (throwable: Throwable) {
            // Android 12+ can refuse a foreground start from the background.
            // The download continues on its own executor; it simply loses the
            // process-priority protection this service would have given it.
            Log.w(TAG, "Could not enter the foreground", throwable)
        }
    }

    /// Enters the foreground with a throwaway notification purely to honour
    /// the startForegroundService contract, immediately before stopping.
    private fun startCleanupForeground() {
        val notifier = this.notifier ?: DownloadNotifier(applicationContext)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                foregroundId = DownloadNotifier.NOTIFICATION_CLEANUP
                startForeground(
                    DownloadNotifier.NOTIFICATION_CLEANUP,
                    notifier.buildCleanup(),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                )
            } else {
                foregroundId = DownloadNotifier.NOTIFICATION_CLEANUP
                startForeground(DownloadNotifier.NOTIFICATION_CLEANUP, notifier.buildCleanup())
            }
            isForeground = true
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not enter the foreground to clean up", throwable)
            notifier.clearSummary()
        }
    }

    /// The user swiped Fetchy out of Recents.
    ///
    /// Deliberately does NOT stop: a download the user started is not
    /// cancelled by tidying away a window, and the manifest sets
    /// stopWithTask="false" so Android does not stop it either.
    ///
    /// Whether the work actually survives is then out of Fetchy's hands — an
    /// aggressive OEM may kill the process regardless, which is exactly why
    /// job state is persisted and reconciled on the next launch rather than
    /// assumed to have continued.
    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i(TAG, "task removed; foreground=$isForeground live=${DownloadRegistry.hasLiveJobs()}")
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        try {
            // Decided from what this instance knows it is holding, never from
            // the posted list: that list can lag a notification posted a
            // moment ago, and reading it here is how a just-posted "Download
            // cancelled" could be judged absent and lose its summary — and,
            // with it, itself.
            //
            // The summary is only ever *handed over* on the way out. Whether
            // it should go is the registry's decision, made through an explicit
            // clear that declines while any download notification needs it.
            // The cleanup notification, on its own id outside the group, is
            // the one thing this takes down.
            when (
                NotificationLifecycle.onDestroy(
                    summaryDetached = summaryDetached,
                    foregroundId = foregroundId,
                    summaryId = DownloadNotifier.NOTIFICATION_SUMMARY,
                    cleanupId = DownloadNotifier.NOTIFICATION_CLEANUP,
                )
            ) {
                NotificationLifecycle.OnDestroy.LEAVE_ALONE -> Unit
                NotificationLifecycle.OnDestroy.DETACH ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        stopForeground(STOP_FOREGROUND_DETACH)
                    } else {
                        @Suppress("DEPRECATION")
                        stopForeground(false)
                    }
                NotificationLifecycle.OnDestroy.REMOVE ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        stopForeground(STOP_FOREGROUND_REMOVE)
                    } else {
                        @Suppress("DEPRECATION")
                        stopForeground(true)
                    }
            }
        } catch (throwable: Throwable) {
            Log.w(TAG, "Could not leave the foreground cleanly", throwable)
        }
        isForeground = false

        // Nothing is re-asserted here. Removing the summary is removing *this
        // service's* notification; a paused download's notification is a
        // separate id that was updated in place and is left alone, so there is
        // no gap to paper over.
        notifier = null
        Log.i(TAG, "destroyed pid=${Process.myPid()}")
        super.onDestroy()
    }

    companion object {
        private const val TAG = "FetchyDownloadSvc"

        const val ACTION_START = "com.example.fetchy.download.START"
        const val ACTION_CANCEL = "com.example.fetchy.download.CANCEL"
        const val ACTION_PAUSE = "com.example.fetchy.download.PAUSE"

        /// Continue one paused or interrupted download in the background.
        const val ACTION_RESUME = "com.example.fetchy.download.RESUME"

        /// Leave the foreground but leave the notification posted. See the
        /// branch that handles it.
        const val ACTION_STAND_DOWN = "com.example.fetchy.download.STAND_DOWN"
        const val EXTRA_DOWNLOAD_ID = "downloadId"

        /// Whether the service has actually reached the foreground in this
        /// process. Read by the registry to decide whether stopping it is safe
        /// right now, and logged by the post-processing diagnostics as a
        /// direct answer to "was this download protected?".
        @Volatile
        var isForeground: Boolean = false
            private set
    }
}
