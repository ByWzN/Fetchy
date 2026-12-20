package com.example.fetchy.download

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// Guards the three properties the notification ids have to have: the same
/// download always addresses the same notification, different downloads do
/// not collide, and the foreground service's own notification can never be
/// overwritten by a job.
class DownloadNotificationIdTest {

    /// Real ids as Fetchy mints them: `dl_<microsecondsSinceEpoch>`.
    private fun sampleIds(count: Int): List<String> {
        val base = 1_759_000_000_000_000L
        return (0 until count).map { "dl_${base + it * 1_237L}" }
    }

    @Test
    fun `the same download id always derives the same notification id`() {
        for (id in sampleIds(50)) {
            assertEquals(
                "deriving twice must agree",
                DownloadNotificationIds.forDownload(id),
                DownloadNotificationIds.forDownload(id),
            )
        }
    }

    /// The property that makes cancelling a notification left behind by a dead
    /// process possible at all: the value is a function of the string, so a
    /// later process reaches the same id without having stored anything.
    @Test
    fun `the derivation is a pure function of the string`() {
        // Written out independently of the implementation — FNV-1a, 32-bit,
        // then folded into the job range. If the implementation ever stops
        // matching this, ids posted by an older build become unreachable.
        fun expected(value: String): Int {
            var hash = 0x811C9DC5.toInt()
            for (byte in value.toByteArray(Charsets.UTF_8)) {
                hash = hash xor (byte.toInt() and 0xFF)
                hash *= 0x01000193
            }
            return 0x00010000 + ((hash and 0x7FFFFFFF) % 0x7FFF0000)
        }

        for (id in sampleIds(20) + listOf("dl_1", "job", "a b c", "دل_1")) {
            assertEquals(id, expected(id), DownloadNotificationIds.forDownload(id))
        }
    }

    @Test
    fun `different download ids derive distinct notification ids`() {
        val ids = sampleIds(5_000)
        val derived = ids.map { DownloadNotificationIds.forDownload(it) }

        assertEquals(
            "5000 consecutive real ids must not collide",
            derived.size,
            derived.toSet().size,
        )
    }

    /// The old derivation masked to `and 0xFFFF`. Stated as a test because the
    /// whole point of the change is the size of the space being drawn from.
    @Test
    fun `ids are spread over far more than sixteen bits`() {
        val span = sampleIds(2_000)
            .map { DownloadNotificationIds.forDownload(it) }
        assertTrue(
            "ids must not be confined to a 16-bit window",
            span.max() - span.min() > 0xFFFF,
        )
    }

    @Test
    fun `the summary id can never be derived`() {
        for (id in sampleIds(20_000) + listOf("", "dl_", "4201", "job")) {
            assertNotEquals(
                "a job must never take the summary's notification id",
                DownloadNotificationIds.SUMMARY,
                DownloadNotificationIds.forDownload(id),
            )
        }
    }

    /// Structural, not statistical: the range itself excludes the summary, so
    /// no sample of ids can ever reach it.
    @Test
    fun `every derived id sits above the summary id`() {
        for (id in sampleIds(1_000) + listOf("", "x")) {
            val derived = DownloadNotificationIds.forDownload(id)
            assertTrue("$id derived $derived, which is not positive", derived > 0)
            assertTrue(
                "$id derived $derived, inside the reserved low range",
                derived > DownloadNotificationIds.SUMMARY,
            )
        }
    }

    /// Two downloads' Cancel buttons are kept apart by the request code alone,
    /// so it has to be as distinct as the notification id.
    @Test
    fun `cancel request codes are distinct per download and stable`() {
        val ids = sampleIds(2_000)
        val codes = ids.map { DownloadNotificationIds.cancelRequestCode(it) }

        assertEquals("cancel request codes must not collide", codes.size, codes.toSet().size)
        for (id in ids.take(20)) {
            assertEquals(
                DownloadNotificationIds.cancelRequestCode(id),
                DownloadNotificationIds.cancelRequestCode(id),
            )
        }
    }

    /// Pause and Cancel are both *service* PendingIntents for the same
    /// download, so they are one PendingIntent unless their request codes
    /// differ — and `FLAG_UPDATE_CURRENT` would then leave both buttons doing
    /// whatever the second one registered. This is the test that a Pause
    /// button cannot silently become a Cancel button.
    @Test
    fun `pause and cancel never share a request code`() {
        for (id in sampleIds(5_000)) {
            assertNotEquals(
                "pause and cancel must be distinct PendingIntents for $id",
                DownloadNotificationIds.cancelRequestCode(id),
                DownloadNotificationIds.pauseRequestCode(id),
            )
        }
    }

    @Test
    fun `pause request codes are distinct per download and stable`() {
        val ids = sampleIds(2_000)
        val codes = ids.map { DownloadNotificationIds.pauseRequestCode(it) }

        assertEquals("pause request codes must not collide", codes.size, codes.toSet().size)
        for (id in ids.take(20)) {
            assertEquals(
                DownloadNotificationIds.pauseRequestCode(id),
                DownloadNotificationIds.pauseRequestCode(id),
            )
        }
    }

    /// The pause code is the notification id plus a large offset, which is
    /// exactly where an Int would have wrapped negative and landed below the
    /// job range — in the summary's reserved territory.
    @Test
    fun `pause request codes stay inside the job range`() {
        for (id in sampleIds(20_000) + listOf("", "x", "dl_1")) {
            val code = DownloadNotificationIds.pauseRequestCode(id)
            assertTrue("$id gave $code, which is not positive", code > 0)
            assertNotEquals(DownloadNotificationIds.SUMMARY, code)
            assertTrue(
                "$id gave $code, below the job range",
                code >= 0x00010000,
            )
        }
    }

    /// Continue resumes in the background now, so it is a *service* intent
    /// beside Pause and Cancel. Three service intents for one download need
    /// three request codes, or Android treats them as one PendingIntent and
    /// every button ends up doing whatever registered last.
    @Test
    fun `continue, pause and cancel never share a request code`() {
        for (id in sampleIds(5_000)) {
            val cancel = DownloadNotificationIds.cancelRequestCode(id)
            val pause = DownloadNotificationIds.pauseRequestCode(id)
            val resume = DownloadNotificationIds.resumeRequestCode(id)
            assertNotEquals("continue vs cancel for $id", cancel, resume)
            assertNotEquals("continue vs pause for $id", pause, resume)
        }
    }

    @Test
    fun `continue request codes are distinct per download, stable and in range`() {
        val codes = sampleIds(2_000).map { DownloadNotificationIds.resumeRequestCode(it) }
        assertEquals("continue codes must not collide", codes.size, codes.toSet().size)

        for (id in sampleIds(20_000) + listOf("", "x")) {
            val code = DownloadNotificationIds.resumeRequestCode(id)
            assertEquals(code, DownloadNotificationIds.resumeRequestCode(id))
            assertTrue("$id gave $code, below the job range", code >= 0x00010000)
            assertNotEquals(DownloadNotificationIds.SUMMARY, code)
        }
    }
}
