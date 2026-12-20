package com.example.fetchy.download

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// Guards where `--concurrent-fragments` is applied.
///
/// The yt-dlp arguments are built inline against a YoutubeDLRequest that needs
/// an Android Context, so they cannot be constructed in a JVM test. What
/// matters here is placement, and that is decidable from the source: the option
/// belongs to the *download* invocation only. On the extraction invocation it
/// would be meaningless (extraction downloads no fragments).
class DownloadArgumentsTest {

    /// Gradle runs unit tests with the module directory as the working
    /// directory.
    private val source = File("src/main/kotlin/com/example/fetchy/EngineChannelHandler.kt")

    private val option = """addOption("--concurrent-fragments", "4")"""

    private fun spanOf(text: String, header: String): String {
        val start = text.indexOf(header)
        assertTrue("$header not found", start >= 0)
        val next = text.indexOf("\n    private fun ", start + header.length)
        return text.substring(start, if (next > 0) next else text.length)
    }

    @Test
    fun `the download invocation requests four concurrent fragments`() {
        val text = source.readText()
        val download = spanOf(text, "private fun runYtDlpDownload(")

        assertTrue(
            "the download invocation must pass --concurrent-fragments 4",
            download.contains(option),
        )
        // Exactly once, and nowhere else in the file.
        assertEquals(1, Regex(Regex.escape(option)).findAll(text).count())
    }

    @Test
    fun `extraction is left alone`() {
        val text = source.readText()

        // The extraction body lives in runExtraction: extractAsync became the
        // entry point that claims a shared request when the share prefetch
        // started letting two callers wait on one extraction. Both halves of
        // that path are checked, so the option cannot reappear in either.
        val entry = spanOf(text, "private fun extractAsync(")
        val extraction = spanOf(text, "private fun runExtraction(")

        assertTrue(
            "extraction must not request concurrent fragments",
            !entry.contains("--concurrent-fragments") &&
                !extraction.contains("--concurrent-fragments"),
        )
        // Extraction still does what it always did: dump the info JSON.
        assertTrue(extraction.contains("""addOption("--dump-json")"""))
    }

    @Test
    fun `the download invocation still carries every option it had before`() {
        val download = spanOf(source.readText(), "private fun runYtDlpDownload(")

        // Format selection, output template, the previewed playlist entry,
        // subtitles, resume, the per-job workspace and the reused extraction
        // must all survive alongside the new option.
        listOf(
            """addOption("-f", formatId)""",
            """addOption("-o", outputTemplate)""",
            """addOption("--windows-filenames")""",
            """addOption("--trim-filenames""",
            """addOption("--no-playlist")""",
            """addOption("--playlist-items", playlistIndex.toString())""",
            """addOption("--no-mtime")""",
            """addOption("--paths", "temp:""",
            """addOption("--continue")""",
            """addOption("--write-auto-subs")""",
            """addOption("--write-subs")""",
            """addOption("--sub-langs", language)""",
            """addOption("--embed-subs")""",
            """addOption("--load-info-json", file.absolutePath)""",
            "attachSessionCookiesIfAny(this, url)",
        ).forEach { expected ->
            assertTrue("the download invocation lost: $expected", download.contains(expected))
        }
    }
}
