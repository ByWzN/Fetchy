package com.example.fetchy.download

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/// The text a download notification is made of, as separate parts.
///
/// What matters for the Cancelled state: the bytes reached can be shown on
/// their own, without a speed, and nothing is ever filled in when the engine
/// did not report it.
class ProgressTextTest {

    private val mib = 1024L * 1024L
    private val us = Locale.US

    @Test
    fun `the bytes reached, from the real percentage and total`() {
        assertEquals("18.0 MB / 100.0 MB", ProgressText.transferred(18.0, 100 * mib, us))
    }

    @Test
    fun `an unknown percentage or total produces no text, never a guess`() {
        assertNull(ProgressText.transferred(null, 100 * mib, us))
        assertNull(ProgressText.transferred(18.0, null, us))
        assertNull(ProgressText.transferred(-1.0, 100 * mib, us))
        assertNull(ProgressText.transferred(18.0, 0, us))
    }

    @Test
    fun `a percentage past the end is held at the total`() {
        assertEquals("100.0 MB / 100.0 MB", ProgressText.transferred(130.0, 100 * mib, us))
    }

    @Test
    fun `speed only when one was really reported`() {
        assertEquals("1.0 MB/s", ProgressText.speed(mib, us))
        assertNull(ProgressText.speed(null, us))
        assertNull(ProgressText.speed(0, us))
    }

    /// The Downloading notification's line, unchanged by splitting it up.
    @Test
    fun `the running line is exactly what it was`() {
        val transferred = ProgressText.transferred(18.0, 100 * mib, us)
        val speed = ProgressText.speed(mib, us)
        assertEquals("18.0 MB / 100.0 MB  •  1.0 MB/s", ProgressText.detail(transferred, speed))
    }

    @Test
    fun `the running line keeps whichever parts are known`() {
        assertEquals("18.0 MB / 100.0 MB", ProgressText.detail("18.0 MB / 100.0 MB", null))
        assertEquals("1.0 MB/s", ProgressText.detail(null, "1.0 MB/s"))
        assertNull(ProgressText.detail(null, null))
    }

    /// A cancelled download shows the bytes on their own. The parts exist
    /// separately precisely so that line can leave the speed out.
    @Test
    fun `the bytes part never carries the speed`() {
        val transferred = ProgressText.transferred(18.0, 100 * mib, us)!!
        assertEquals(false, transferred.contains("/s"))
    }

    @Test
    fun `sizes are written the way the notification always wrote them`() {
        assertEquals("0 B", ProgressText.bytes(0, us))
        assertEquals("512 B", ProgressText.bytes(512, us))
        assertEquals("1.5 KB", ProgressText.bytes(1536, us))
        assertEquals("282.9 MB", ProgressText.bytes((282.9 * mib).toLong(), us))
        assertEquals("2.0 GB", ProgressText.bytes(2 * 1024 * mib, us))
    }

    @Test
    fun `a finished download's size on its own`() {
        assertEquals("100.0 MB", ProgressText.size(100 * mib, us))
        assertNull(ProgressText.size(null, us))
        assertNull(ProgressText.size(0, us))
    }

    @Test
    fun `time left in the unit that reads best`() {
        assertEquals(ProgressText.EtaUnit.SECONDS to 45, ProgressText.eta(45))
        assertEquals(ProgressText.EtaUnit.MINUTES to 1, ProgressText.eta(60))
        // Rounded up: the last stretch is "1 min left", never "0 min left".
        assertEquals(ProgressText.EtaUnit.MINUTES to 2, ProgressText.eta(61))
        assertEquals(ProgressText.EtaUnit.MINUTES to 60, ProgressText.eta(3599))
        assertEquals(ProgressText.EtaUnit.HOURS to 1, ProgressText.eta(3600))
        assertEquals(ProgressText.EtaUnit.HOURS to 2, ProgressText.eta(5400))
    }

    @Test
    fun `no time left is shown unless the engine reported a sensible one`() {
        assertNull(ProgressText.eta(null))
        assertNull(ProgressText.eta(0))
        assertNull(ProgressText.eta(-5))
        assertNull(ProgressText.eta(7L * 24 * 3600))
    }
}
