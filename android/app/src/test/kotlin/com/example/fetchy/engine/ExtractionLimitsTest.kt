package com.example.fetchy.engine

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/// Channel and playlist links, and extractions that never end.
class ExtractionLimitsTest {

    private fun line(vararg fields: Pair<String, String>) =
        fields.joinToString(",", "{", "}") { (k, v) -> "\"$k\":\"$v\"" }

    @Test
    fun `a channel listing is a list of other pages`() {
        val channel = listOf(
            line("_type" to "url", "ie_key" to "Youtube", "id" to "a1", "url" to "https://www.youtube.com/watch?v=a1"),
            line("_type" to "url", "ie_key" to "Youtube", "id" to "a2", "url" to "https://www.youtube.com/watch?v=a2"),
        ).joinToString("\n")
        assertTrue(ExtractionLimits.listsOtherPages(channel))
        assertTrue(ExtractionLimits.listsOtherPages(line("_type" to "url_transparent", "url" to "x")))
    }

    @Test
    fun `a single video is media`() {
        assertFalse(ExtractionLimits.listsOtherPages(line("_type" to "video", "id" to "v", "title" to "A clip")))
        assertFalse(ExtractionLimits.listsOtherPages(line("id" to "v", "title" to "A clip")))
    }

    /// An X post or an Instagram carousel prints resolved entries, and must
    /// keep working.
    @Test
    fun `a post with several media of its own is not a list of pages`() {
        val carousel = (1..3).joinToString("\n") {
            line("id" to "p$it", "title" to "Post", "playlist_index" to "$it", "ext" to "mp4")
        }
        assertFalse(ExtractionLimits.listsOtherPages(carousel))
    }

    @Test
    fun `notices and junk on stdout are ignored`() {
        val out = "WARNING: something\n\n" + line("id" to "v", "title" to "A clip") + "\n{not json"
        assertFalse(ExtractionLimits.listsOtherPages(out))
        assertFalse(ExtractionLimits.listsOtherPages(""))
    }

    @Test
    fun `the messages carry the markers the app recognises`() {
        assertTrue(CollectionLinkException().message!!.startsWith(ExtractionLimits.COLLECTION_MARKER))
        assertTrue(ExtractionTimedOutException().message!!.startsWith(ExtractionLimits.TIMEOUT_MARKER))
    }

    // ------------------------------------------------------------ deadline

    private val scheduler = Executors.newSingleThreadScheduledExecutor()

    @After
    fun tearDown() {
        scheduler.shutdownNow()
    }

    @Test
    fun `work that finishes in time is untouched`() {
        var stopped = false
        val value = ExtractionDeadline(scheduler).guard(5_000, { stopped = true }) { "done" }
        assertEquals("done", value)
        Thread.sleep(50)
        assertFalse(stopped)
    }

    /// The reported bug: a channel link kept Fetch spinning forever.
    @Test
    fun `work still running at the deadline is stopped and reported as timed out`() {
        val stop = CountDownLatch(1)
        val thrown = runCatching {
            ExtractionDeadline(scheduler).guard(100, { stop.countDown() }) {
                // Stands in for yt-dlp: runs until it is killed, then fails
                // the way a killed process does.
                if (!stop.await(5, TimeUnit.SECONDS)) error("never stopped")
                throw IllegalStateException("process was destroyed")
            }
        }.exceptionOrNull()

        assertTrue(thrown is ExtractionTimedOutException)
    }

    @Test
    fun `a real failure in time is reported as itself`() {
        val thrown = runCatching {
            ExtractionDeadline(scheduler).guard(5_000, {}) { throw IllegalArgumentException("unsupported url") }
        }.exceptionOrNull()
        assertTrue(thrown is IllegalArgumentException)
    }

    @Test
    fun `no time left starts nothing`() {
        var ran = false
        val thrown = runCatching {
            ExtractionDeadline(scheduler).guard(0, {}) { ran = true }
        }.exceptionOrNull()
        assertTrue(thrown is ExtractionTimedOutException)
        assertFalse(ran)
    }
}
