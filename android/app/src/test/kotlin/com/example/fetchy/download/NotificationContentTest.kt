package com.example.fetchy.download

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// What each download notification says.
class NotificationContentTest {

    private val labels = object : NotificationContent.Labels {
        override val downloading = "Downloading"
        override val starting = "Starting…"
        override val finishing = "Finishing up…"
        override val converting = "Converting audio…"
        override val paused = "Paused"
        override fun pausedAt(percent: Int) = "Paused at $percent%"
        override val pausedHint = "Tap Continue to pick up where you left off."
        override val complete = "Download complete"
        override val failed = "Download failed"
        override val cancelled = "Download cancelled"
        override val interrupted = "Download interrupted"
        override val interruptedResumable = "Tap Continue to pick up where it stopped."
        override val interruptedRestart = "Open Fetchy to start it again."
        override val resumeUnavailable = "Can't continue from here"
        override val resumeUnavailableHint = "Open Fetchy to start this download again."
        override fun percent(percent: Int) = "$percent%"
        override fun eta(seconds: Long): String? =
            ProgressText.eta(seconds)?.let { (unit, n) -> "$n ${unit.name.lowercase()} left" }
    }

    private val running = DownloadProgress(
        id = "dl_1",
        title = "A clip",
        percent = 45,
        detail = "45.0 MB / 100.0 MB  •  5.0 MB/s",
        transferred = "45.0 MB / 100.0 MB",
        size = "100.0 MB",
        speed = "5.0 MB/s",
        etaSeconds = 110,
    )

    private fun NotificationContent.Lines.everything() =
        listOfNotNull(title, text, expanded, subText)

    @Test
    fun `downloading - the media is the title, with bytes and time left`() {
        val lines = NotificationContent.downloading(running, labels)

        assertEquals("A clip", lines.title)
        assertEquals("45.0 MB / 100.0 MB · 2 minutes left", lines.text)
        assertEquals("45%", lines.subText)
        assertEquals("45.0 MB / 100.0 MB · 5.0 MB/s · 2 minutes left", lines.expanded)
        assertFalse(lines.indeterminate)
    }

    @Test
    fun `downloading - the speed stands in when no time left is known`() {
        val lines = NotificationContent.downloading(running.copy(etaSeconds = null), labels)
        assertEquals("45.0 MB / 100.0 MB · 5.0 MB/s", lines.text)
    }

    @Test
    fun `downloading - before the first byte it says it is starting`() {
        val lines = NotificationContent.downloading(
            DownloadProgress("dl_1", "A clip", percent = null, detail = null),
            labels,
        )
        assertEquals("Starting…", lines.text)
        assertNull(lines.subText)
        assertTrue(lines.indeterminate)
    }

    /// The bar used to sit at 100% while the file was merged, reading as stuck.
    @Test
    fun `downloading - at 100 percent it is finishing up, not frozen`() {
        val lines = NotificationContent.downloading(running.copy(percent = 100), labels)
        assertEquals("Finishing up…", lines.text)
        assertTrue(lines.indeterminate)
        assertFalse(lines.everything().any { it.contains("MB") })
    }

    /// After the download, an MP3 conversion: its own progress, not a bar
    /// frozen at 100%.
    @Test
    fun `converting - says so, with the conversion's own percentage`() {
        val lines = NotificationContent.downloading(
            running.copy(percent = 100, converting = true, conversionPercent = 40),
            labels,
        )
        assertEquals("A clip", lines.title)
        assertEquals("Converting audio…", lines.text)
        assertEquals("40%", lines.subText)
        assertFalse(lines.indeterminate)
        assertFalse(lines.everything().any { it.contains("MB") })
    }

    @Test
    fun `converting - without a known length it is indeterminate`() {
        val lines = NotificationContent.downloading(running.copy(converting = true), labels)
        assertEquals("Converting audio…", lines.text)
        assertNull(lines.subText)
        assertTrue(lines.indeterminate)
    }

    @Test
    fun `paused - where it stopped, and how to carry on`() {
        val lines = NotificationContent.paused(running, labels)

        assertEquals("A clip", lines.title)
        assertEquals("Paused at 45% · 45.0 MB / 100.0 MB", lines.text)
        assertEquals("Paused", lines.subText)
        assertTrue(lines.expanded!!.endsWith(labels.pausedHint))
        assertFalse("no speed while paused", lines.everything().any { it.contains("/s") })
    }

    /// The reported bug: a finished download kept its live line,
    /// "1.9 MB / 1.9 MB • 6.8 MB/s", and "100%" in the header.
    @Test
    fun `complete - the size alone, no progress or speed`() {
        val lines = NotificationContent.complete(running.copy(percent = 100), labels)

        assertEquals("A clip", lines.title)
        assertEquals("Download complete · 100.0 MB", lines.text)
        assertNull(lines.subText)
        for (shown in lines.everything()) {
            assertFalse("no percentage in '$shown'", shown.contains("%"))
            assertFalse("no speed in '$shown'", shown.contains("/s"))
            assertFalse("no transferred line in '$shown'", shown.contains(" / "))
        }
    }

    @Test
    fun `failed - the state and a short reason`() {
        val lines = NotificationContent.failed(running, "Connection problem", labels)
        assertEquals("A clip", lines.title)
        assertEquals("Download failed · Connection problem", lines.text)
        assertFalse(lines.everything().any { it.contains("MB") || it.contains("%") })
    }

    @Test
    fun `cancelled - the state and which download, nothing about progress`() {
        val lines = NotificationContent.cancelled(running, labels)
        assertEquals("A clip", lines.title)
        assertEquals("Download cancelled", lines.text)
        for (shown in lines.everything()) {
            assertFalse("no progress in '$shown'", shown.contains("%") || shown.contains("MB"))
        }
    }

    @Test
    fun `an unknown media title gives the state the title, without repeating it`() {
        val unknown = running.copy(title = null)

        val complete = NotificationContent.complete(unknown, labels)
        assertEquals("Download complete", complete.title)
        assertEquals("100.0 MB", complete.text)

        val cancelled = NotificationContent.cancelled(unknown, labels)
        assertEquals("Download cancelled", cancelled.title)
        assertNull(cancelled.text)

        val failed = NotificationContent.failed(unknown, "Connection problem", labels)
        assertEquals("Download failed", failed.title)
        assertEquals("Connection problem", failed.text)

        val downloading = NotificationContent.downloading(unknown, labels)
        assertEquals("Downloading", downloading.title)
    }

    @Test
    fun `interrupted - what happened and what to do`() {
        val resumable = NotificationContent.interrupted("A clip", resumable = true, labels)
        assertEquals("A clip", resumable.title)
        assertEquals("Download interrupted", resumable.text)
        assertTrue(resumable.expanded!!.endsWith(labels.interruptedResumable))

        val restart = NotificationContent.interrupted(null, resumable = false, labels)
        assertEquals("Download interrupted", restart.title)
        assertEquals(labels.interruptedRestart, restart.text)
    }

    @Test
    fun `resume unavailable - says so and points to the app`() {
        val lines = NotificationContent.resumeUnavailable(running, labels)
        assertEquals("A clip", lines.title)
        assertEquals("Can't continue from here", lines.text)
        assertTrue(lines.expanded!!.endsWith(labels.resumeUnavailableHint))
    }
}
