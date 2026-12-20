package com.example.fetchy

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/// The MP3 choice, from the channel argument to the yt-dlp options.
class DownloadOptionsConversionTest {

    private fun options(convert: Map<String, Any?>?, extra: Map<String, Any?> = emptyMap()) =
        DownloadOptions.fromArgument(
            mapOf("audio" to (extra + if (convert == null) emptyMap() else mapOf("convert" to convert)))
        )

    @Test
    fun `MP3 becomes yt-dlp's own extract-audio step`() {
        val parsed = options(mapOf("format" to "mp3", "bitrateKbps" to 192))
        assertEquals("mp3", parsed.audioConvertFormat)
        assertEquals(192, parsed.audioConvertBitrateKbps)
        assertEquals(
            listOf("-x" to null, "--audio-format" to "mp3", "--audio-quality" to "192K"),
            parsed.conversionArguments()
        )
    }

    @Test
    fun `no conversion adds nothing`() {
        assertTrue(DownloadOptions.NONE.conversionArguments().isEmpty())
        assertTrue(options(null, mapOf("title" to "Song")).conversionArguments().isEmpty())
    }

    @Test
    fun `a format the bundled FFmpeg is not known to make is ignored`() {
        val parsed = options(mapOf("format" to "wma", "bitrateKbps" to 192))
        assertNull(parsed.audioConvertFormat)
        assertNull(parsed.audioConvertBitrateKbps)
        assertTrue(parsed.conversionArguments().isEmpty())
    }

    @Test
    fun `an out-of-range bitrate falls back to yt-dlp's default`() {
        val parsed = options(mapOf("format" to "MP3", "bitrateKbps" to 5000))
        assertEquals("mp3", parsed.audioConvertFormat)
        assertNull(parsed.audioConvertBitrateKbps)
        assertEquals(listOf("-x" to null, "--audio-format" to "mp3"), parsed.conversionArguments())
    }

    @Test
    fun `tags set by the user survive alongside the conversion`() {
        val parsed = options(mapOf("format" to "mp3"), mapOf("title" to "Song", "artist" to "Artist"))
        assertEquals("Song", parsed.audioTitle)
        assertEquals("Artist", parsed.audioArtist)
        assertEquals("mp3", parsed.audioConvertFormat)
    }

    /// The published file is the converted one, not the stream it came from.
    @Test
    fun `the converted file is read from yt-dlp's ExtractAudio line`() {
        val line = "[ExtractAudio] Destination: /data/downloads/dl_1/A song.mp3"
        assertEquals(
            "/data/downloads/dl_1/A song.mp3",
            DownloadOptions.EXTRACT_AUDIO_DESTINATION_REGEX.find(line)?.groupValues?.get(1)?.trim()
        )
        assertNull(
            DownloadOptions.EXTRACT_AUDIO_DESTINATION_REGEX.find(
                "[download] Destination: /data/downloads/dl_1/A song.webm"
            )
        )
    }

    /// The container the app showed for a merged video.
    @Test
    fun `a merge's container is read, and only a known one`() {
        fun merge(format: Any?) = DownloadOptions.fromArgument(
            mapOf("video" to mapOf("mergeFormat" to format))
        ).mergeOutputFormat

        assertEquals("mp4", merge("mp4"))
        assertEquals("webm", merge("WEBM"))
        assertEquals("mkv", merge("mkv"))
        assertNull(merge("avi"))
        assertNull(merge(null))
        assertNull(DownloadOptions.NONE.mergeOutputFormat)
    }
}
