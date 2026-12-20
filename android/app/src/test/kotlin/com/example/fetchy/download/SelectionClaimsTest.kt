package com.example.fetchy.download

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// The four invariants the claim has to hold at once: no duplicate start, an
/// abandoned claim recovers, a valid owner keeps it, and a live owner is never
/// stolen.
class SelectionClaimsTest {

    private val key = "abcd1234abcd1234"
    private val t0 = 1_760_000_000_000L
    private val afterGrace = t0 + SelectionClaims.PENDING_GRACE_MS + 1

    @After
    fun tearDown() = SelectionClaims.clearForTesting()

    @Test
    fun `a free selection is granted`() {
        assertTrue(SelectionClaims.claim(key, "a", t0).granted)
    }

    @Test
    fun `a second caller is refused while the first claim is fresh`() {
        SelectionClaims.claim(key, "a", t0)

        // The window in which two simultaneous starters are kept apart: the
        // first has not persisted anything yet, and is still honoured.
        assertEquals("a", SelectionClaims.claim(key, "b", t0 + 10).owner)
    }

    @Test
    fun `an abandoned claim becomes startable again`() {
        // Granted, then the isolate dies before registering anything.
        SelectionClaims.claim(key, "a", t0)
        assertFalse(SelectionClaims.isConfirmed("a"))

        val outcome = SelectionClaims.claim(key, "b", afterGrace)
        assertTrue(
            "a claim that never persisted must not block the selection forever",
            outcome.granted,
        )
        assertEquals(
            "the grant must say what it displaced, so the caller can verify it",
            "a",
            outcome.displaced,
        )
    }

    @Test
    fun `a confirmed claim is never taken over, however long it is held`() {
        SelectionClaims.claim(key, "a", t0)
        SelectionClaims.confirm("a")

        assertEquals("a", SelectionClaims.claim(key, "b", afterGrace).owner)
        assertEquals(
            "a",
            SelectionClaims.claim(key, "b", afterGrace + 30L * 24 * 60 * 60 * 1000).owner,
        )
    }

    @Test
    fun `the owner re-claiming keeps its confirmation and its grace`() {
        SelectionClaims.claim(key, "a", t0)
        SelectionClaims.confirm("a")

        // Asking again — a retry, a second tap — must not downgrade it.
        assertTrue(SelectionClaims.claim(key, "a", afterGrace).granted)
        assertTrue(SelectionClaims.isConfirmed("a"))
        assertEquals("a", SelectionClaims.claim(key, "b", afterGrace).owner)
    }

    @Test
    fun `a pending claim cannot extend its own grace by re-asking`() {
        SelectionClaims.claim(key, "a", t0)
        // The same caller asking repeatedly without ever persisting.
        SelectionClaims.claim(key, "a", t0 + 5_000)
        SelectionClaims.claim(key, "a", t0 + 10_000)

        assertTrue(
            "re-asking must not keep an abandoned claim alive",
            SelectionClaims.claim(key, "b", afterGrace).granted,
        )
    }

    @Test
    fun `taking over an abandoned claim hands it to exactly one caller`() {
        SelectionClaims.claim(key, "a", t0)

        // Two callers arrive after the grace. One takes it; the other is
        // refused, so the handoff cannot itself produce a duplicate.
        assertTrue(SelectionClaims.claim(key, "b", afterGrace).granted)
        assertEquals("b", SelectionClaims.claim(key, "c", afterGrace).owner)
    }

    @Test
    fun `releasing frees the selection immediately`() {
        SelectionClaims.claim(key, "a", t0)
        SelectionClaims.confirm("a")
        SelectionClaims.release("a")

        assertTrue(SelectionClaims.claim(key, "b", t0 + 1).granted)
    }

    @Test
    fun `confirm and release are harmless for an id that holds nothing`() {
        SelectionClaims.confirm("nobody")
        SelectionClaims.release("nobody")
        assertTrue(SelectionClaims.claim(key, "a", t0).granted)
    }

    @Test
    fun `different selections are independent`() {
        SelectionClaims.claim("one", "a", t0)
        SelectionClaims.confirm("a")

        assertTrue(SelectionClaims.claim("two", "b", t0).granted)
    }

    @Test
    fun `the map stays bounded`() {
        for (i in 0 until SelectionClaims.MAX_CLAIMS * 2) {
            SelectionClaims.claim("key-$i", "job-$i", t0 + i)
        }
        // The oldest were evicted, so the newest is still the owner of its own
        // selection and the map cannot grow without limit.
        val last = SelectionClaims.MAX_CLAIMS * 2 - 1
        assertEquals(
            "job-$last",
            SelectionClaims.claim("key-$last", "other", t0 + last).owner,
        )
    }

    /// The hole this closes: the job was persisted, so the selection is
    /// genuinely owned, but the claim stayed provisional — confirmation never
    /// arrived. The grant that displaces it reports what it displaced, and the
    /// caller, which can see the record, hands the claim straight back.
    @Test
    fun `a displaced owner can take its claim back outright`() {
        SelectionClaims.claim(key, "a", t0)

        val takeover = SelectionClaims.claim(key, "b", afterGrace)
        assertTrue(takeover.granted)
        assertEquals("a", takeover.displaced)

        // The caller checked the record, found a's job alive, and restores it
        // — over a claim b was granted a moment ago, which a plain request
        // would have been refused by.
        assertTrue(SelectionClaims.claim(key, "a", afterGrace, confirmed = true).granted)
        assertTrue(SelectionClaims.isConfirmed("a"))
        assertEquals("a", SelectionClaims.claim(key, "b", afterGrace).owner)
    }

    @Test
    fun `a restored claim cannot lapse a second time`() {
        SelectionClaims.claim(key, "a", t0)
        SelectionClaims.claim(key, "b", afterGrace)
        SelectionClaims.claim(key, "a", afterGrace, confirmed = true)

        // Arbitrarily later: it is no longer provisional, so no clock reaches it.
        assertEquals(
            "a",
            SelectionClaims.claim(key, "c", afterGrace + 365L * 24 * 60 * 60 * 1000).owner,
        )
    }

    @Test
    fun `a clean grant displaces nothing`() {
        val outcome = SelectionClaims.claim(key, "a", t0)
        assertTrue(outcome.granted)
        assertNull("nothing was taken over", outcome.displaced)
    }

    /// Saved with a download's request, so a background Continue after a
    /// restart re-establishes this same claim instead of making another.
    @Test
    fun `the key a download claimed can be looked up by its id`() {
        SelectionClaims.claim(key, "a", t0)
        assertEquals(key, SelectionClaims.keyOf("a"))
        assertNull(SelectionClaims.keyOf("nobody"))

        SelectionClaims.release("a")
        assertNull(SelectionClaims.keyOf("a"))
    }
}
