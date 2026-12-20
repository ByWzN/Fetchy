package com.example.fetchy.download

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/// Rules deciding whether a download may start from the preview's extraction
/// instead of extracting again, and what happens when it cannot.
class ExtractionReuseTest {

    private val now = 1_800_000_000_000L // epoch ms

    private fun info(
        webpageUrl: String? = "https://www.youtube.com/watch?v=abc",
        type: String? = null,
        formats: String = """[{"format_id":"137","url":"https://r1.googlevideo.com/videoplayback?expire=${(now / 1000) + 21_600}&id=1"},""" +
            """{"format_id":"140","url":"https://r1.googlevideo.com/videoplayback?expire=${(now / 1000) + 21_600}&id=2","http_headers":{"User-Agent":"x"}}]""",
    ): String {
        val fields = mutableListOf(
            """"id":"abc"""",
            """"title":"Clip"""",
            """"formats":$formats""",
            """"subtitles":{"en":[{"ext":"vtt","url":"https://www.youtube.com/api/timedtext?lang=en"}]}""",
            """"playlist_index":3""",
        )
        webpageUrl?.let { fields += """"webpage_url":"$it"""" }
        type?.let { fields += """"_type":"$it"""" }
        return "{" + fields.joinToString(",") + "}"
    }

    @Before
    fun setUp() = ExtractionCache.clearForTesting()

    @After
    fun tearDown() = ExtractionCache.clearForTesting()

    // ------------------------------------------------------------ preparation

    @Test
    fun `prepared info keeps everything yt-dlp needs to select and download`() {
        val prepared = prepareForReuse(info())
        assertNotNull(prepared)

        val json = JSONObject(prepared!!.infoJson)
        // Formats (with their own request headers) drive -f selection…
        assertEquals(2, json.getJSONArray("formats").length())
        assertEquals("x", json.getJSONArray("formats").getJSONObject(1)
            .getJSONObject("http_headers").getString("User-Agent"))
        // …subtitles drive --write-subs/--embed-subs, and the entry identity
        // is the previewed one.
        assertTrue(json.getJSONObject("subtitles").has("en"))
        assertEquals("Clip", json.getString("title"))
        assertEquals(3, json.getInt("playlist_index"))
    }

    @Test
    fun `webpage_url is removed so yt-dlp cannot silently re-download on failure`() {
        val prepared = prepareForReuse(info())!!
        assertFalse(JSONObject(prepared.infoJson).has("webpage_url"))
        // Still remembered for matching the download request.
        assertEquals("https://www.youtube.com/watch?v=abc", prepared.webpageUrl)
    }

    @Test
    fun `only a single downloadable entry is reusable`() {
        assertNull(prepareForReuse(info(type = "playlist")))
        assertNull(prepareForReuse(info(formats = "[]")))
        assertNull(prepareForReuse("not json"))
        assertNull(prepareForReuse(""))
        assertNotNull(prepareForReuse(info(type = "video")))
    }

    // ---------------------------------------------------------- signed expiry

    @Test
    fun `earliest signed expiry is read from every supported form`() {
        assertEquals(1_700_000_000_000L, earliestSignedExpiryMs("""{"u":"https://a/x?expire=1700000000&b=1"}"""))
        assertEquals(1_700_000_000_000L, earliestSignedExpiryMs("""{"u":"https://a/x?b=1&x-expires=1700000000"}"""))
        assertEquals(1_700_000_000_000L, earliestSignedExpiryMs("""{"u":"https://a/x?Expires=1700000000"}"""))
        // Meta CDN: hexadecimal epoch seconds.
        assertEquals(0x65A1B2C3L * 1000, earliestSignedExpiryMs("""{"u":"https://a/x?_nc=1&oe=65A1B2C3"}"""))
        // JSON-escaped ampersand.
        assertEquals(1_700_000_000_000L, earliestSignedExpiryMs("""{"u":"https://a/x?a=1&expire=1700000000"}"""))
    }

    @Test
    fun `the earliest of several expiries wins, and none means unknown`() {
        assertEquals(
            1_600_000_000_000L,
            earliestSignedExpiryMs("""["https://a?expire=1700000000","https://b?expire=1600000000"]"""),
        )
        assertNull(earliestSignedExpiryMs("""{"u":"https://video.twimg.com/a.mp4"}"""))
    }

    // ----------------------------------------------------------------- lookup

    @Test
    fun `a fresh entry for the same download is reused`() {
        val token = ExtractionCache.newToken()
        assertTrue(ExtractionCache.put(token, info(), "https://youtu.be/abc", now))

        // The engine is handed the webpage URL when extraction reported one…
        assertTrue(ExtractionCache.lookup(token, "https://www.youtube.com/watch?v=abc", now) is ReuseDecision.Hit)
        // …and the source URL otherwise.
        assertTrue(ExtractionCache.lookup(token, "https://youtu.be/abc", now) is ReuseDecision.Hit)
    }

    @Test
    fun `no token, an unknown token, or another URL falls back to extraction`() {
        val token = ExtractionCache.newToken()
        ExtractionCache.put(token, info(), "https://youtu.be/abc", now)

        assertMiss("no-token", ExtractionCache.lookup(null, "https://youtu.be/abc", now))
        assertMiss("not-cached", ExtractionCache.lookup("other", "https://youtu.be/abc", now))
        assertMiss("url-mismatch", ExtractionCache.lookup(token, "https://youtu.be/zzz", now))
    }

    @Test
    fun `old entries are not trusted even without a signed expiry`() {
        val token = ExtractionCache.newToken()
        ExtractionCache.put(token, info(formats = """[{"format_id":"1","url":"https://video.twimg.com/a.mp4"}]"""), "https://x.com/a", now)

        val later = now + ExtractionCache.MAX_AGE_MS + 1
        assertMiss("too-old", ExtractionCache.lookup(token, "https://www.youtube.com/watch?v=abc", later))
        // Evicted, so it cannot be reused afterwards either.
        assertMiss("not-cached", ExtractionCache.lookup(token, "https://www.youtube.com/watch?v=abc", now))
    }

    @Test
    fun `links about to expire are not reused`() {
        val soon = (now / 1000) + 5 * 60 // inside the safety margin
        val token = ExtractionCache.newToken()
        ExtractionCache.put(
            token,
            info(formats = """[{"format_id":"137","url":"https://r1.googlevideo.com/videoplayback?expire=$soon"}]"""),
            "https://youtu.be/abc",
            now,
        )
        assertMiss("signed-urls-expiring", ExtractionCache.lookup(token, "https://youtu.be/abc", now))
    }

    @Test
    fun `an unreusable extraction is simply not cached`() {
        val token = ExtractionCache.newToken()
        assertFalse(ExtractionCache.put(token, info(type = "playlist"), "https://youtu.be/abc", now))
        assertMiss("not-cached", ExtractionCache.lookup(token, "https://youtu.be/abc", now))
    }

    @Test
    fun `the cache stays bounded`() {
        repeat(ExtractionCache.MAX_ENTRIES + 3) {
            ExtractionCache.put(ExtractionCache.newToken(), info(), "https://youtu.be/abc", now)
        }
        assertEquals(ExtractionCache.MAX_ENTRIES, ExtractionCache.sizeForTesting())
    }

    // --------------------------------------------------------------- fallback

    @Test
    fun `stale-looking or unknown failures are retried from the URL`() {
        assertTrue(shouldFallBackToReExtraction("ERROR: unable to download video data: HTTP Error 403: Forbidden"))
        assertTrue(shouldFallBackToReExtraction("ERROR: Requested format is not available"))
        assertTrue(shouldFallBackToReExtraction("ERROR: fragment 12 not found, unable to continue"))
        assertTrue(shouldFallBackToReExtraction(null))
    }

    @Test
    fun `failures a fresh extraction cannot fix are not retried`() {
        assertFalse(shouldFallBackToReExtraction("WARNING: x\nERROR: Postprocessing: Conversion failed!"))
        assertFalse(shouldFallBackToReExtraction("OSError: [Errno 28] No space left on device"))
        assertFalse(shouldFallBackToReExtraction("PermissionError: [Errno 13] Permission denied"))
    }

    @Test
    fun `after a fallback the entry is gone, so a retry can never reuse it again`() {
        val token = ExtractionCache.newToken()
        ExtractionCache.put(token, info(), "https://youtu.be/abc", now)
        assertTrue(ExtractionCache.lookup(token, "https://youtu.be/abc", now) is ReuseDecision.Hit)

        // What runWithExtractionReuse does before its single retry.
        ExtractionCache.evict(token)

        assertMiss("not-cached", ExtractionCache.lookup(token, "https://youtu.be/abc", now))
    }

    private fun assertMiss(reason: String, decision: ReuseDecision) {
        assertTrue("expected a miss, got a hit", decision is ReuseDecision.Miss)
        assertEquals(reason, (decision as ReuseDecision.Miss).reason)
    }
}
