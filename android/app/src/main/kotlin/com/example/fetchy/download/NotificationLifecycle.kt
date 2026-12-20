// android/app/src/main/kotlin/com/example/fetchy/download/NotificationLifecycle.kt
package com.example.fetchy.download

/// Every rule that decides whether a download notification may be taken away.
///
/// Gathered in one place because the bugs here were never in any single call:
/// they were in the *order* between a notification being posted and something
/// else removing it — the group summary going with the service, a sweep that
/// matched more than it meant to, a decision read back from a system list
/// that had not caught up yet. Each rule below decides from facts the app
/// itself holds, never from `getActiveNotifications()` at the moment of a
/// post, and each is testable without a device.
///
/// The one platform behaviour all of it is built around, proven on a real
/// device: removing a group's summary takes the group's children with it. So
/// the summary is never removed while a child the user should still see is on
/// screen.
internal object NotificationLifecycle {

    /// What the service and its summary do once the set of running downloads
    /// has changed.
    enum class Release {
        /// Something is still downloading.
        KEEP_RUNNING,

        /// Nothing is running, but a download notification is still on screen
        /// — paused, or one that just reached a terminal state such as
        /// Cancelled. The service stops; its summary is detached and kept,
        /// because removing it would take that notification with it.
        STAND_DOWN_KEEP_SUMMARY,

        /// Nothing running and nothing on screen: the summary can go.
        STOP_AND_REMOVE_SUMMARY,
    }

    /// [childRemains] is true when the caller has just posted, or is leaving,
    /// a per-download notification the user should still see. It is the
    /// caller's knowledge, not a read of the posted set: a notification posted
    /// a moment ago may not appear in that list yet, and deciding from it is
    /// exactly how a fresh "Download cancelled" could vanish with its summary.
    fun release(activeCount: Int, pausedCount: Int, childRemains: Boolean): Release = when {
        activeCount > 0 -> Release.KEEP_RUNNING
        pausedCount > 0 || childRemains -> Release.STAND_DOWN_KEEP_SUMMARY
        else -> Release.STOP_AND_REMOVE_SUMMARY
    }

    /// What the service does with its own foreground notification as it is
    /// destroyed.
    enum class OnDestroy {
        /// Nothing to do: it never held one, or has already handed it over.
        LEAVE_ALONE,

        /// Hand it over and leave it posted. Used for the summary, whose
        /// removal is decided by the registry through an explicit, guarded
        /// clear — never as a side effect of the service going away.
        DETACH,

        /// Take it down. Only for the cleanup notification, which is on its own
        /// id outside the group and anchors nothing.
        REMOVE,
    }

    fun onDestroy(
        summaryDetached: Boolean,
        foregroundId: Int?,
        summaryId: Int,
        cleanupId: Int,
    ): OnDestroy = when {
        summaryDetached -> OnDestroy.LEAVE_ALONE
        foregroundId == null -> OnDestroy.LEAVE_ALONE
        foregroundId == cleanupId -> OnDestroy.REMOVE
        foregroundId == summaryId -> OnDestroy.DETACH
        else -> OnDestroy.LEAVE_ALONE
    }

    /// Whether a posted notification is a progress bar stranded by a process
    /// that died — the only thing the launch-time sweep exists to remove.
    ///
    /// Stranded progress is *ongoing*: that is what made it un-dismissable and
    /// worth clearing. A terminal notification is not ongoing, so a Cancelled
    /// one — which now shares the progress channel so that cancelling can
    /// update it in place — is never mistaken for one. A paused download is
    /// ongoing but carries its own marker, and the summary is never swept.
    fun isStrandedProgress(
        id: Int,
        summaryId: Int,
        inGroup: Boolean,
        onProgressChannel: Boolean,
        ongoing: Boolean,
        paused: Boolean,
    ): Boolean = id != summaryId && inGroup && onProgressChannel && ongoing && !paused
}
