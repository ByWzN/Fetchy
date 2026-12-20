// android/app/src/main/kotlin/com/example/fetchy/download/NotificationContent.kt
package com.example.fetchy.download

/// What each download notification says.
///
/// Every state follows one pattern. The **title** is the media itself — the
/// thing the user chose and will recognise — and the **text** is one short
/// line about where it stands, made only of what fits that state:
///
/// | State        | Header | Text                                       |
/// |--------------|--------|--------------------------------------------|
/// | Downloading  | 45%    | 45.2 MB / 120 MB · 2 min left              |
/// | Finishing up |        | Finishing up…                              |
/// | Converting   | 40%    | Converting audio…                          |
/// | Paused       | Paused | Paused at 45% · 45.2 MB / 120 MB           |
/// | Complete     |        | Download complete · 120 MB                 |
/// | Failed       |        | Download failed · No internet connection   |
/// | Cancelled    |        | Download cancelled                         |
///
/// A state never carries another state's details: a finished download shows
/// its size, not "120 MB / 120 MB" and the speed it had a moment before. When
/// the media title is unknown, the state takes the title instead.
///
/// Pure: the words come in through [Labels], so the same rules hold in every
/// language and can be tested without Android.
internal object NotificationContent {

    /// The localized words a notification is built from.
    interface Labels {
        val downloading: String
        val starting: String
        val finishing: String
        val converting: String
        val paused: String
        fun pausedAt(percent: Int): String
        val pausedHint: String
        val complete: String
        val failed: String
        val cancelled: String
        val interrupted: String
        val interruptedResumable: String
        val interruptedRestart: String
        val resumeUnavailable: String
        val resumeUnavailableHint: String
        fun percent(percent: Int): String
        fun eta(seconds: Long): String?
    }

    class Lines(
        val title: String,
        /// The collapsed line.
        val text: String?,
        /// The expanded body, when it says more than [text].
        val expanded: String? = null,
        /// The small header beside the app name.
        val subText: String? = null,
        /// Whether a running download's bar should be indeterminate.
        val indeterminate: Boolean = false,
    )

    private const val SEPARATOR = " · "

    private fun join(vararg parts: String?): String? =
        parts.filterNot { it.isNullOrBlank() }.joinToString(SEPARATOR).takeIf { it.isNotEmpty() }

    /// The media title as the notification title, or [state] when there is
    /// none — in which case [line] loses a leading copy of [state].
    private fun titled(progress: DownloadProgress, state: String, line: String?): Pair<String, String?> {
        val media = progress.title?.takeIf { it.isNotBlank() }
        return if (media != null) {
            media to line
        } else {
            state to line?.removePrefix(state)?.removePrefix(SEPARATOR)?.takeIf { it.isNotBlank() }
        }
    }

    fun downloading(progress: DownloadProgress, labels: Labels): Lines {
        // The bytes are all in; what is left is the conversion, with its own
        // percentage when it can be told.
        if (progress.converting) {
            val converted = progress.conversionPercent
            val (title, text) = titled(progress, labels.converting, labels.converting)
            return Lines(
                title = title,
                text = text ?: labels.converting,
                subText = converted?.let(labels::percent),
                indeterminate = converted == null,
            )
        }

        val percent = progress.percent
        // At 100% yt-dlp is merging or converting, which can take a while and
        // reports nothing; a bar frozen at 100% would read as stuck.
        if (percent != null && percent >= 100) {
            val (title, text) = titled(progress, labels.downloading, labels.finishing)
            return Lines(title, text, indeterminate = true)
        }

        val eta = progress.etaSeconds?.let(labels::eta)
        val line = join(progress.transferred, eta ?: progress.speed) ?: labels.starting
        val (title, text) = titled(progress, labels.downloading, line)
        val expanded = join(progress.transferred, progress.speed, eta)
        return Lines(
            title = title,
            text = text,
            expanded = expanded?.takeIf { it != text },
            subText = percent?.let(labels::percent),
            indeterminate = percent == null,
        )
    }

    fun paused(progress: DownloadProgress, labels: Labels): Lines {
        val state = progress.percent?.let(labels::pausedAt) ?: labels.paused
        val line = join(state, progress.transferred)
        val (title, text) = titled(progress, labels.paused, line)
        return Lines(
            title = title,
            text = text,
            expanded = listOfNotNull(text, labels.pausedHint).joinToString("\n"),
            subText = labels.paused,
        )
    }

    fun complete(progress: DownloadProgress, labels: Labels): Lines {
        val (title, text) = titled(progress, labels.complete, join(labels.complete, progress.size))
        return Lines(title, text)
    }

    /// [reason] is already short and localized.
    fun failed(progress: DownloadProgress, reason: String?, labels: Labels): Lines {
        val (title, text) = titled(progress, labels.failed, join(labels.failed, reason))
        return Lines(title, text)
    }

    /// The state, and which download it was. No percentage, bytes or speed:
    /// the partial is gone, so how far it had got is not something the user
    /// can act on.
    fun cancelled(progress: DownloadProgress, labels: Labels): Lines {
        val (title, text) = titled(progress, labels.cancelled, labels.cancelled)
        return Lines(title, text)
    }

    fun interrupted(title: String?, resumable: Boolean, labels: Labels): Lines {
        val hint = if (resumable) labels.interruptedResumable else labels.interruptedRestart
        val (heading, text) = titled(
            DownloadProgress("", title, null, null),
            labels.interrupted,
            labels.interrupted,
        )
        return Lines(heading, text ?: hint, expanded = listOfNotNull(text, hint).joinToString("\n"))
    }

    fun resumeUnavailable(progress: DownloadProgress, labels: Labels): Lines {
        val (title, text) = titled(progress, labels.resumeUnavailable, labels.resumeUnavailable)
        return Lines(
            title,
            text ?: labels.resumeUnavailableHint,
            expanded = listOfNotNull(text, labels.resumeUnavailableHint).joinToString("\n"),
        )
    }
}
