package com.example.fetchy.engine

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

/// The last share's extraction, handed to Home once and reused by its Fetch.
class ShareHandoffTest {

    private val url = "https://www.youtube.com/watch?v=abc"
    private val key = ShareUrl.keyFor(url)
    private val minute = 60_000L

    private fun startedPending(requests: ExtractionRequests = ExtractionRequests()) =
        (requests.claim(key, prefetch = true, nowMs = 1L) as ExtractionRequests.Claim.Start).pending to requests

    @Test
    fun `the link is handed over once`() {
        val (pending, _) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L)

        assertEquals(url, handoff.take(nowMs = 2L)?.get("url"))
        assertNull(handoff.take(nowMs = 3L))
    }

    @Test
    fun `a running extraction is reused, and still after it is taken`() {
        val (pending, _) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L)
        handoff.take(nowMs = 2L)

        assertSame(pending, handoff.reusableFor(key, nowMs = 3L))
        assertNull(handoff.reusableFor("other", nowMs = 3L))
    }

    @Test
    fun `a successful result is reused until it is too old`() {
        val (pending, requests) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L)
        requests.complete(pending, mapOf("title" to "t"), null, null, nowMs = 2L)

        assertSame(pending, handoff.reusableFor(key, nowMs = 10 * minute))
        assertNull(handoff.reusableFor(key, nowMs = 16 * minute))
        assertNull(handoff.take(nowMs = 16 * minute))
    }

    @Test
    fun `a failed or cancelled extraction is not handed over`() {
        val (failed, requests) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, failed, nowMs = 1L)
        requests.complete(failed, null, "network", "offline", nowMs = 2L)
        assertNull(handoff.take(nowMs = 3L))
        assertNull(handoff.reusableFor(key, nowMs = 3L))

        val (cancelled, requests2) = startedPending()
        handoff.record(url, key, cancelled, nowMs = 4L)
        requests2.cancel(key)
        assertNull(handoff.take(nowMs = 5L))
    }

    @Test
    fun `starting a download of it ends the handoff, by link or by token`() {
        val (pending, requests) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L)
        requests.complete(pending, mapOf("extractionToken" to "tok"), null, null, nowMs = 2L)

        handoff.downloadStarted(key = "https://elsewhere", extractionToken = "other")
        assertSame(pending, handoff.reusableFor(key, nowMs = 3L))

        handoff.downloadStarted(key = "https://elsewhere", extractionToken = "tok")
        assertNull(handoff.take(nowMs = 4L))

        handoff.record(url, key, pending, nowMs = 5L)
        handoff.downloadStarted(key = key, extractionToken = null)
        assertNull(handoff.reusableFor(key, nowMs = 6L))
    }

    @Test
    fun `a newer share replaces the older one`() {
        val (first, _) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, first, nowMs = 1L)
        val otherUrl = "https://www.youtube.com/watch?v=xyz"
        val otherKey = ShareUrl.keyFor(otherUrl)
        val second = (ExtractionRequests().claim(otherKey, prefetch = true, nowMs = 2L)
            as ExtractionRequests.Claim.Start).pending
        handoff.record(otherUrl, otherKey, second, nowMs = 2L)

        assertEquals(otherUrl, handoff.take(nowMs = 3L)?.get("url"))
        assertNull(handoff.reusableFor(key, nowMs = 3L))
    }

    @Test
    fun `the panel joining its own prefetch does not offer the link again`() {
        val (pending, _) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L)
        assertEquals(url, handoff.take(nowMs = 2L)?.get("url"))

        handoff.record(url, key, pending, nowMs = 3L)
        assertNull(handoff.take(nowMs = 4L))
        assertSame(pending, handoff.reusableFor(key, nowMs = 4L))
    }

    @Test
    fun `a retry from the panel after a failed share is handed over`() {
        val requests = ExtractionRequests()
        val (failed, _) = startedPending(requests)
        val handoff = ShareHandoff()
        handoff.record(url, key, failed, nowMs = 1L)
        requests.complete(failed, null, "network", "offline", nowMs = 2L)

        // The panel's Retry: an ordinary, not prefetched, extraction.
        val retry = (requests.claim(key, prefetch = false, nowMs = 3L)
            as ExtractionRequests.Claim.Start).pending
        handoff.record(url, key, retry, nowMs = 3L)
        requests.complete(retry, mapOf("title" to "t"), null, null, nowMs = 4L)

        assertEquals(url, handoff.take(nowMs = 5L)?.get("url"))
        // Kept here even though the request registry drops Dart-started results.
        assertSame(retry, handoff.reusableFor(key, nowMs = 6L))
    }

    @Test
    fun `the quality picked in the panel comes with the link`() {
        val (pending, requests) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L, newShare = true)
        requests.complete(pending, mapOf("extractionToken" to "tok"), null, null, nowMs = 2L)

        val choice = mapOf<String, Any?>("audioOnly" to false, "height" to 1080)
        handoff.setChoice("older-token", mapOf("audioOnly" to true))
        handoff.setChoice("tok", choice)

        assertEquals(mapOf("url" to url, "choice" to choice), handoff.take(nowMs = 3L))
    }

    @Test
    fun `sharing the same link again starts over`() {
        val (pending, requests) = startedPending()
        val handoff = ShareHandoff()
        handoff.record(url, key, pending, nowMs = 1L, newShare = true)
        requests.complete(pending, mapOf("extractionToken" to "tok"), null, null, nowMs = 2L)
        handoff.setChoice("tok", mapOf("audioOnly" to true))
        handoff.take(nowMs = 3L)

        // The same cached extraction answers the new share.
        handoff.record(url, key, pending, nowMs = 4L, newShare = true)
        assertEquals(mapOf("url" to url), handoff.take(nowMs = 5L))
    }

    @Test
    fun `a choice off the channel keeps only its own fields`() {
        assertNull(ShareChoice.from(null))
        assertNull(ShareChoice.from(mapOf("audioOnly" to true)))
        assertNull(ShareChoice.from(mapOf("extractionToken" to "t")))

        val (token, choice) = ShareChoice.from(
            mapOf(
                "extractionToken" to "t",
                "audioOnly" to false,
                "height" to 1080L,
                "audioLabel" to "M4A",
                "cookies" to "secret",
            ),
        )!!
        assertEquals("t", token)
        assertEquals(
            mapOf("audioOnly" to false, "extractionToken" to "t", "height" to 1080, "audioLabel" to "M4A"),
            choice,
        )
    }
}
