// android/app/src/main/kotlin/com/example/fetchy/download/ProgressText.kt
package com.example.fetchy.download

import java.util.Locale

/// The words and numbers a download notification shows, kept as separate
/// parts.
///
/// They used to be joined into one string — "52.6 MB / 282.9 MB  •  11.6 MB/s"
/// — before any notification saw them. That is the right line for a running
/// download, but a terminal one needs the parts apart: a cancelled download
/// has no speed worth stating, and its bytes belong on a line of their own
/// rather than buried after the title. Kept as parts, each state composes what
/// it needs from the same real values.
///
/// Every value comes from what the engine actually reported. Nothing here
/// estimates or fills in: an unknown total or an unknown percentage produces
/// no text at all, never a guessed one.
internal object ProgressText {

    /// "52.6 MB / 282.9 MB", or null unless both the percentage reached and
    /// the total are known.
    fun transferred(
        percent: Double?,
        totalBytes: Long?,
        locale: Locale = Locale.getDefault(),
    ): String? {
        if (percent == null || percent < 0 || totalBytes == null || totalBytes <= 0) return null
        val done = (totalBytes * (percent.coerceIn(0.0, 100.0) / 100.0)).toLong()
        return "${bytes(done, locale)} / ${bytes(totalBytes, locale)}"
    }

    /// "11.6 MB/s", or null when the engine has not reported a positive speed.
    fun speed(bytesPerSecond: Long?, locale: Locale = Locale.getDefault()): String? =
        bytesPerSecond?.takeIf { it > 0 }?.let { "${bytes(it, locale)}/s" }

    /// The running download's detail line: transferred and speed, whichever
    /// are known. Exactly the line the Downloading notification has always
    /// shown.
    fun detail(transferred: String?, speed: String?): String? =
        listOfNotNull(transferred, speed).joinToString("  •  ").takeIf { it.isNotEmpty() }

    /// The total size on its own — "282.9 MB" — for a finished download.
    fun size(totalBytes: Long?, locale: Locale = Locale.getDefault()): String? =
        totalBytes?.takeIf { it > 0 }?.let { bytes(it, locale) }

    enum class EtaUnit { SECONDS, MINUTES, HOURS }

    /// Time left as a unit and a count — 45 s, 3 min, 2 h — or null when the
    /// engine reported none or a figure too large to mean anything. Minutes
    /// round up, so the last minute reads "1 min left", never "0 min left".
    fun eta(seconds: Long?): Pair<EtaUnit, Int>? {
        if (seconds == null || seconds <= 0 || seconds > MAX_ETA_SECONDS) return null
        return when {
            seconds < 60 -> EtaUnit.SECONDS to seconds.toInt()
            seconds < 3600 -> EtaUnit.MINUTES to ((seconds + 59) / 60).toInt()
            else -> EtaUnit.HOURS to ((seconds + 1800) / 3600).toInt()
        }
    }

    private const val MAX_ETA_SECONDS = 48L * 3600L

    fun bytes(bytes: Long, locale: Locale = Locale.getDefault()): String {
        if (bytes <= 0) return "0 B"
        val units = arrayOf("B", "KB", "MB", "GB")
        var value = bytes.toDouble()
        var unit = 0
        while (value >= 1024 && unit < units.lastIndex) {
            value /= 1024
            unit++
        }
        return if (unit == 0) {
            "${value.toInt()} ${units[unit]}"
        } else {
            String.format(locale, "%.1f %s", value, units[unit])
        }
    }
}
