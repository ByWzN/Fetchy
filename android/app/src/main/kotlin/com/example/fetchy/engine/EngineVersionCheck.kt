// android/app/src/main/kotlin/com/example/fetchy/engine/EngineVersionCheck.kt
package com.example.fetchy.engine

import java.io.File
import java.util.zip.ZipInputStream

/// Whether "up to date" is actually true.
///
/// youtubedl-android decides it by comparing the upstream Stable tag with the
/// version it *recorded* after its last successful install — a preference,
/// not the binary. The two can disagree: the binary lives in a no-backup
/// directory while that preference is ordinary app data, so restoring a
/// backup brings the record back without the binary, the library re-copies
/// its old bundled yt-dlp, and the record still matches upstream. An update
/// that wrote an incomplete file can leave the same mismatch. In both cases
/// the library says ALREADY_UP_TO_DATE about a binary it is not running.
///
/// So the record is checked against what is really installed before an
/// update is asked for, and the result is judged by what really runs after.
internal object EngineVersionCheck {

    /// What a finished update attempt may honestly be called.
    enum class Verdict(val wire: String) {
        /// Upstream was checked, and the running engine is that version.
        UP_TO_DATE("up_to_date"),

        /// A newer engine was installed, and it is the one running.
        UPDATED("updated"),

        /// The running engine is not the version the library recorded —
        /// missing, fallen back to the bundled copy, or incomplete.
        INCONSISTENT("inconsistent"),

        /// The running version could not be established, or the library
        /// reported something this does not recognise.
        UNVERIFIED("unverified"),
    }

    /// [status] is the library's UpdateStatus name; [running] what
    /// `yt-dlp --version` printed for the engine actually in use; [recorded]
    /// the version the library has on record.
    ///
    /// Never [Verdict.UP_TO_DATE] or [Verdict.UPDATED] unless the running
    /// version is known and equal to the recorded one — the record alone is
    /// never taken as proof.
    fun decide(status: String?, running: String?, recorded: String?): Verdict {
        val actual = running?.trim()?.takeIf { it.isNotEmpty() } ?: return Verdict.UNVERIFIED
        val claimed = recorded?.trim()?.takeIf { it.isNotEmpty() }

        return when (status) {
            STATUS_UP_TO_DATE ->
                if (actual == claimed) Verdict.UP_TO_DATE else Verdict.INCONSISTENT
            STATUS_DONE ->
                if (actual == claimed) Verdict.UPDATED else Verdict.INCONSISTENT
            else -> Verdict.UNVERIFIED
        }
    }

    /// Whether the library's recorded version can be trusted as a statement
    /// about the binary on disk. When it cannot, the record is cleared before
    /// asking for an update, so the library downloads instead of declaring an
    /// engine it is not running current.
    ///
    /// A record with nothing to vouch for — the installed version unreadable,
    /// because the file is missing or is not a readable zipapp — is not
    /// trusted either. No record at all is already what forces a download.
    fun recordIsTrustworthy(recorded: String?, installed: String?): Boolean {
        val claimed = recorded?.trim()?.takeIf { it.isNotEmpty() } ?: return true
        val actual = installed?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        return claimed == actual
    }

    const val STATUS_UP_TO_DATE = "ALREADY_UP_TO_DATE"
    const val STATUS_DONE = "DONE"
}

/// Reads the version a yt-dlp zipapp carries, without running it.
///
/// Every release embeds `yt_dlp/version.py` with `__version__ = '…'`; reading
/// it from the archive costs milliseconds, where starting Python to ask costs
/// a second or more — which is why this can run at every engine warm-up.
internal object ZipappVersion {

    private val VERSION = Regex("""^__version__\s*=\s*['"]([^'"]+)['"]""", RegexOption.MULTILINE)
    private const val ENTRY = "yt_dlp/version.py"

    /// The embedded version, or null for a missing, unreadable, incomplete or
    /// non-yt-dlp file — never a guess.
    fun read(zipapp: File): String? = try {
        if (!zipapp.isFile) {
            null
        } else {
            val offset = YtDlpRuntime.zipDataOffset(zipapp)
            zipapp.inputStream().buffered().use { raw ->
                YtDlpRuntime.skipFully(raw, offset)
                ZipInputStream(raw).use { zip ->
                    generateSequence { zip.nextEntry }
                        .firstOrNull { it.name == ENTRY }
                        ?.let { VERSION.find(zip.readBytes().toString(Charsets.UTF_8))?.groupValues?.get(1) }
                }
            }
        }
    } catch (failure: Throwable) {
        null
    }
}
