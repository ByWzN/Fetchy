package com.example.fetchy.download

import com.example.fetchy.DownloadOptions
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// The MP3 conversion's progress, read from the file FFmpeg is writing.
class ConversionProgressTest {

    @Test
    fun `the converted file's size against its expected size is the progress`() {
        assertEquals(0, ConversionProgress.percentOf(0, 1000))
        assertEquals(40, ConversionProgress.percentOf(400, 1000))
    }

    /// Only the conversion finishing reports 100: a file a little larger than
    /// estimated must not look done while FFmpeg is still writing it.
    @Test
    fun `never reports done by itself`() {
        assertEquals(99, ConversionProgress.percentOf(1000, 1000))
        assertEquals(99, ConversionProgress.percentOf(5000, 1000))
    }

    @Test
    fun `an unknown final size gives no percentage`() {
        assertNull(ConversionProgress.percentOf(400, null))
        assertNull(ConversionProgress.percentOf(400, 0))
    }

    @Test
    fun `the expected size is the bitrate over the duration`() {
        val options = DownloadOptions.fromArgument(
            mapOf(
                "audio" to mapOf(
                    "convert" to mapOf("format" to "mp3", "bitrateKbps" to 192, "durationSeconds" to 240)
                )
            )
        )
        assertEquals(240L, options.audioConvertDurationSeconds)
        assertEquals(192L * 125 * 240, options.expectedConvertedBytes)

        val noDuration = DownloadOptions.fromArgument(
            mapOf("audio" to mapOf("convert" to mapOf("format" to "mp3", "bitrateKbps" to 192)))
        )
        assertNull(noDuration.expectedConvertedBytes)
    }

    @Test
    fun `the watch reports at once, then as the file grows, and stops when told`() {
        val dir = Files.createTempDirectory("conv").toFile()
        val file = File(dir, "a.mp3")
        val reports = CopyOnWriteArrayList<Int?>()
        val watch = ConversionProgress.Watch(file, 1000) { reports += it }.start()
        try {
            assertEquals(listOf<Int?>(0), reports.toList())
            file.writeBytes(ByteArray(500))
            val deadline = System.currentTimeMillis() + 5000
            while (50 !in reports && System.currentTimeMillis() < deadline) Thread.sleep(50)
            assertTrue("saw $reports", 50 in reports)
        } finally {
            watch.stop()
            dir.deleteRecursively()
        }
    }

    @Test
    fun `without an expected size it says converting once and watches nothing`() {
        val reports = CopyOnWriteArrayList<Int?>()
        ConversionProgress.Watch(File("missing.mp3"), null) { reports += it }.start().stop()
        assertEquals(listOf<Int?>(null), reports.toList())
    }
}
