package com.example.fetchy.engine

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/// Cancelling a Fetch that is still getting the media info.
class ExtractionCancelTest {

    private val requests = ExtractionRequests()
    private val key = "https://www.youtube.com/watch?v=a"

    private fun start(): ExtractionRequests.Pending =
        (requests.claim(key, prefetch = false, nowMs = 1) as ExtractionRequests.Claim.Start).pending

    @Test
    fun `a running extraction is cancelled and handed back to be stopped`() {
        val pending = start()
        pending.processId = "extract_1"

        val cancelled = requests.cancel(key)

        assertSame(pending, cancelled)
        assertTrue(pending.cancelled)
        assertEquals("the process to stop is known", "extract_1", cancelled!!.processId)
    }

    @Test
    fun `fetching the same link again starts afresh instead of joining the cancelled one`() {
        val first = start()
        requests.cancel(key)

        val again = requests.claim(key, prefetch = false, nowMs = 2)

        assertTrue(again is ExtractionRequests.Claim.Start)
        assertNotSame(first, (again as ExtractionRequests.Claim.Start).pending)
        assertFalse(again.pending.cancelled)
    }

    @Test
    fun `everyone waiting is answered once, even when the stopped work finishes later`() {
        val pending = start()
        val answers = mutableListOf<String?>()
        requests.await(pending) { answers += it.errorCode }

        requests.cancel(key)
        requests.complete(pending, null, "extraction_canceled", "Cancelled.", nowMs = 3)
        // The stopped yt-dlp run then reports its own end.
        requests.complete(pending, mapOf("title" to "late"), null, null, nowMs = 4)

        assertEquals(listOf<String?>("extraction_canceled"), answers)
        assertNull("a late result never replaces the cancellation", pending.payload)
    }

    @Test
    fun `nothing to cancel once it has finished, or for another link`() {
        val pending = start()
        requests.complete(pending, null, "network", "offline", nowMs = 5)

        assertNull(requests.cancel(key))
        assertNull(requests.cancel("https://example.com/other"))
    }
}
