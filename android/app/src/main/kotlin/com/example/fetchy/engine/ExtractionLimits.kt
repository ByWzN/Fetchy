package com.example.fetchy.engine

import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

/// What getting a link's media info is allowed to cost.
///
/// Without these, a link to a channel or a long playlist made yt-dlp fully
/// extract every video it listed — hundreds of page loads — and Fetch spun
/// for as long as that took. And because extraction runs on one thread, every
/// Fetch after it waited behind it.
object ExtractionLimits {

    /// The longest one preview extraction may run, retries included. Well
    /// past a slow network and a YouTube challenge on a slow phone, which is
    /// the slowest honest case.
    const val TIME_LIMIT_MS = 90_000L

    /// How many entries a multi-entry link is read up to. Far above any real
    /// post (an X post has up to 4 videos, an Instagram carousel up to 20),
    /// and what stops yt-dlp paging through a whole channel.
    const val MAX_LISTED_ENTRIES = 100

    /// Stable markers the app's error mapper recognises in these messages.
    const val COLLECTION_MARKER = "FETCHY_COLLECTION_LINK"
    const val TIMEOUT_MARKER = "FETCHY_EXTRACTION_TIMEOUT"

    const val COLLECTION_MESSAGE =
        "$COLLECTION_MARKER: this link opens a channel, profile or playlist, not a single post."

    val TIMEOUT_MESSAGE =
        "$TIMEOUT_MARKER: getting the media info took longer than " +
            "${TIME_LIMIT_MS / 1000} seconds, so it was stopped."

    /// Whether yt-dlp's `--dump-json --flat-playlist` output lists links to
    /// other pages rather than media.
    ///
    /// With `--flat-playlist`, a playlist's entries that would each need a
    /// page of their own are printed as bare references (`_type` "url" or
    /// "url_transparent") instead of being opened. That is exactly a channel,
    /// a profile or a playlist. A post that carries several media of its own
    /// (an X post, an Instagram carousel) prints fully resolved entries, so it
    /// is never mistaken for one.
    fun listsOtherPages(stdout: String): Boolean = stdout
        .lineSequence()
        .map { it.trim() }
        .filter { it.startsWith("{") }
        .any { line ->
            val type = try {
                JSONObject(line).optString("_type")
            } catch (_: Exception) {
                ""
            }
            type == "url" || type == "url_transparent"
        }
}

/// The link is a channel, profile or playlist — something Fetchy cannot
/// download as one item.
class CollectionLinkException : Exception(ExtractionLimits.COLLECTION_MESSAGE)

/// Extraction ran past [ExtractionLimits.TIME_LIMIT_MS] and was stopped.
class ExtractionTimedOutException : Exception(ExtractionLimits.TIMEOUT_MESSAGE)

/// Stops work that outlives its time.
class ExtractionDeadline(private val scheduler: ScheduledExecutorService) {

    /// Runs [work]. If it is still running after [timeoutMs], [stop] is
    /// called — which must make [work] return or throw — and the outcome is
    /// reported as [ExtractionTimedOutException], whatever [work] threw as it
    /// was stopped. No time left at all means nothing is started.
    fun <T> guard(timeoutMs: Long, stop: () -> Unit, work: () -> T): T {
        if (timeoutMs <= 0) throw ExtractionTimedOutException()
        val fired = AtomicBoolean(false)
        val timer = scheduler.schedule(
            {
                fired.set(true)
                stop()
            },
            timeoutMs,
            TimeUnit.MILLISECONDS,
        )
        try {
            return work()
        } catch (throwable: Throwable) {
            if (fired.get()) throw ExtractionTimedOutException()
            throw throwable
        } finally {
            timer.cancel(false)
        }
    }
}
