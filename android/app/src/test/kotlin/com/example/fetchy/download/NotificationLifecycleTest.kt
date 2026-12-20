package com.example.fetchy.download

import com.example.fetchy.download.NotificationLifecycle.OnDestroy
import com.example.fetchy.download.NotificationLifecycle.Release
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// Every rule that decides whether a download notification may be taken away,
/// against the cancel scenarios that used to lose it.
///
/// The platform fact these are built on, proven on a device: removing the
/// group summary takes the group's children with it. So the question in every
/// case is whether anything can remove the summary — or the child — after a
/// "Download cancelled" has been posted.
class NotificationLifecycleTest {

    private val summary = 4201
    private val cleanup = 4202
    private val child = DownloadNotificationIds.forDownload("dl_1")

    // ------------------------------------------------------------- release

    @Test
    fun `a running download keeps the service`() {
        assertEquals(Release.KEEP_RUNNING, NotificationLifecycle.release(1, 0, false))
        assertEquals(Release.KEEP_RUNNING, NotificationLifecycle.release(1, 2, true))
    }

    @Test
    fun `active download cancelled — the cancelled notification keeps its summary`() {
        // The last running download was cancelled and its notification now
        // reads "Download cancelled". Nothing is running or paused, but that
        // notification is on screen: the summary must stay, or it goes too.
        assertEquals(
            Release.STAND_DOWN_KEEP_SUMMARY,
            NotificationLifecycle.release(activeCount = 0, pausedCount = 0, childRemains = true),
        )
    }

    @Test
    fun `paused download cancelled — the cancelled notification keeps its summary`() {
        // The paused record is consumed by the cancellation, so nothing is
        // paused any more either. The cancelled child is still the reason.
        assertEquals(
            Release.STAND_DOWN_KEEP_SUMMARY,
            NotificationLifecycle.release(activeCount = 0, pausedCount = 0, childRemains = true),
        )
    }

    @Test
    fun `paused downloads keep the summary even with no new child`() {
        assertEquals(Release.STAND_DOWN_KEEP_SUMMARY, NotificationLifecycle.release(0, 1, false))
    }

    @Test
    fun `the summary is removed only when nothing at all is on screen`() {
        assertEquals(Release.STOP_AND_REMOVE_SUMMARY, NotificationLifecycle.release(0, 0, false))
    }

    @Test
    fun `no combination with a child on screen removes the summary`() {
        for (active in 0..2) for (paused in 0..2) {
            assertNotEquals(
                "active=$active paused=$paused: a posted child must keep its summary",
                Release.STOP_AND_REMOVE_SUMMARY,
                NotificationLifecycle.release(active, paused, childRemains = true),
            )
        }
    }

    // ----------------------------------------------------------- onDestroy

    @Test
    fun `cancelled while the service is stopping — the summary is handed over, not removed`() {
        // The service held the summary as its foreground notification and is
        // now being stopped as part of the cancellation. Removing it here is
        // the side effect that took the cancelled child with it.
        assertEquals(
            OnDestroy.DETACH,
            NotificationLifecycle.onDestroy(false, summary, summary, cleanup),
        )
    }

    @Test
    fun `the service never removes the summary on its way out`() {
        for (detached in listOf(true, false)) {
            assertNotEquals(
                OnDestroy.REMOVE,
                NotificationLifecycle.onDestroy(detached, summary, summary, cleanup),
            )
        }
    }

    @Test
    fun `cancelled with the app not running — the action never takes a notification`() {
        // A Cancel, Pause or Continue tapped in the shade starts the service
        // with startService. That instance never enters the foreground, so on
        // its way out it touches nothing — not the summary, not the cancelled
        // download.
        assertEquals(
            OnDestroy.LEAVE_ALONE,
            NotificationLifecycle.onDestroy(false, null, summary, cleanup),
        )
    }

    @Test
    fun `an already detached summary is left posted`() {
        assertEquals(
            OnDestroy.LEAVE_ALONE,
            NotificationLifecycle.onDestroy(true, summary, summary, cleanup),
        )
    }

    @Test
    fun `the cleanup notification is the only one the service removes`() {
        assertEquals(
            OnDestroy.REMOVE,
            NotificationLifecycle.onDestroy(false, cleanup, summary, cleanup),
        )
        assertNotEquals("cleanup must stay apart from the summary", summary, cleanup)
        assertNotEquals("and from every download", child, cleanup)
    }

    // --------------------------------------------------------- orphan sweep

    @Test
    fun `a cancelled notification is never swept as stranded progress`() {
        // On the progress channel so cancelling can update it in place, and in
        // the group — but not ongoing. That is what the sweep used to miss.
        assertFalse(
            NotificationLifecycle.isStrandedProgress(
                id = child,
                summaryId = summary,
                inGroup = true,
                onProgressChannel = true,
                ongoing = false,
                paused = false,
            )
        )
    }

    @Test
    fun `a paused notification is never swept`() {
        assertFalse(
            NotificationLifecycle.isStrandedProgress(child, summary, true, true, ongoing = true, paused = true)
        )
    }

    @Test
    fun `the summary is never swept`() {
        assertFalse(
            NotificationLifecycle.isStrandedProgress(summary, summary, true, true, ongoing = true, paused = false)
        )
    }

    @Test
    fun `a progress bar left by a dead process is swept`() {
        assertTrue(
            NotificationLifecycle.isStrandedProgress(child, summary, true, true, ongoing = true, paused = false)
        )
    }

    @Test
    fun `results and other apps' notifications are never swept`() {
        assertFalse(
            NotificationLifecycle.isStrandedProgress(child, summary, true, onProgressChannel = false, ongoing = true, paused = false)
        )
        assertFalse(
            NotificationLifecycle.isStrandedProgress(child, summary, inGroup = false, onProgressChannel = true, ongoing = true, paused = false)
        )
    }
}
