// android/app/src/main/kotlin/com/example/fetchy/engine/ExtractionPrefetch.kt
package com.example.fetchy.engine

import android.net.Uri

/// Picking a shared URL out of arbitrary text, and the key two requests for the
/// same link must agree on.
///
/// Deliberately mirrors `lib/features/share/incoming_url.dart`, which stays the
/// source of truth for what Fetchy will act on: same pattern, same trailing
/// punctuation rules, same "absolute http(s) with a dotted host" test. Native
/// needs its own copy only because the share prefetch starts before any Dart
/// code is running.
///
/// The two sides do not have to agree *character for character* — [keyFor]
/// absorbs the only difference that can realistically arise (trailing
/// punctuation, letter case in scheme/host), so a prefetch and the Flutter
/// request that follows it always land on one key.
object ShareUrl {

    private val PATTERN = Regex("""https?://[^\s<>"'`]+""", RegexOption.IGNORE_CASE)

    /// A ceiling on what is worth parsing at all, as in incoming_url.dart.
    private const val MAX_LENGTH = 2048

    /// Characters that routinely trail a URL in a sentence without belonging
    /// to it: "watch this https://x.com/a." or "(https://x.com/a)".
    private const val TRAILING_NOISE = ".,;:!?\"’”>]}"

    /// The first usable http(s) URL in [text], or null when there is none.
    /// "First" is deliberate: several links are one link plus noise.
    fun firstIn(text: String?): String? {
        val source = text?.trim().orEmpty()
        if (source.isEmpty()) return null

        for (match in PATTERN.findAll(source)) {
            val candidate = trimTrailing(match.value)
            if (isWebUrl(candidate)) return candidate
        }
        return null
    }

    /// Whether this is an absolute web URL worth handing to the extractor.
    /// Says nothing about whether the site is supported — only the extractor
    /// answers that.
    fun isWebUrl(candidate: String?): Boolean {
        val value = candidate?.trim().orEmpty()
        if (value.isEmpty() || value.length > MAX_LENGTH) return false

        val uri = try {
            Uri.parse(value)
        } catch (throwable: Throwable) {
            return false
        }

        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return false

        // A dotted host is what separates a real target from "http://localhost".
        val host = uri.host.orEmpty()
        return host.isNotEmpty() && host.contains('.') &&
            !host.startsWith('.') && !host.endsWith('.')
    }

    /// The identity two extraction requests must share to be recognised as the
    /// same work. Scheme and host are lower-cased, trailing sentence
    /// punctuation is dropped, and the fragment is ignored (it never changes
    /// what the extractor fetches). Path and query are preserved untouched,
    /// because they routinely select *which* media is meant.
    fun keyFor(url: String): String {
        val trimmed = trimTrailing(url.trim())
        val uri = try {
            Uri.parse(trimmed)
        } catch (throwable: Throwable) {
            null
        }

        val scheme = uri?.scheme?.lowercase()
        val host = uri?.host?.lowercase()
        if (scheme == null || host.isNullOrEmpty()) return trimmed.lowercase()

        val path = uri.encodedPath.orEmpty()
        val query = uri.encodedQuery?.let { "?$it" }.orEmpty()
        return "$scheme://$host$path$query"
    }

    /// Mirrors `IncomingUrl._trim`: a closing bracket is kept when something
    /// inside the URL opened it.
    private fun trimTrailing(raw: String): String {
        var value = raw
        while (value.isNotEmpty()) {
            val last = value.last()
            if (last == ')' && isBalanced(value, '(', ')')) break
            if (last == ']' && isBalanced(value, '[', ']')) break
            if (!TRAILING_NOISE.contains(last) && last != ')' && last != ']') break
            value = value.dropLast(1)
        }
        return value
    }

    private fun isBalanced(value: String, open: Char, close: Char): Boolean {
        var depth = 0
        for (character in value) {
            if (character == open) depth++
            if (character == close) depth--
        }
        return depth == 0
    }
}

/// One extraction per link, however many places ask for it.
///
/// A share now starts extracting the moment the Intent arrives, while the
/// Flutter engine is still starting. Moments later that engine asks for the
/// same URL through the ordinary `extractMedia` channel call. Without a shared
/// record of in-flight work, those would be two yt-dlp processes for one link.
///
/// So every extraction — prefetched or asked for by Dart — is claimed under a
/// normalised key first:
///
///  * **in flight** for that key: the caller attaches and is handed the same
///    result when it lands,
///  * **already finished** by a prefetch, recently: the caller gets that result
///    immediately, which is the whole point of prefetching,
///  * **nothing**: the caller starts the work and becomes the one everybody
///    else attaches to.
///
/// Two deliberate asymmetries:
///
///  * A *failure* is never kept. The entry is dropped the moment it fails, so
///    the next explicit Fetch retries through the normal path instead of
///    inheriting a dead result.
///  * A *successful, Dart-initiated* extraction is also dropped once delivered.
///    Only prefetched results are held for the short window below, so Home's
///    behaviour — every Fetch runs a real extraction — is exactly as before.
///    The one exception is the link just shared, which Home picks up when
///    the app is opened after the share; see [ShareHandoff].
///
/// Free of Android and of the extraction implementation on purpose: it decides
/// who runs what, nothing else. Callers pass a monotonic clock reading.
class ExtractionRequests(private val resultTtlMs: Long = DEFAULT_RESULT_TTL_MS) {

    class Pending internal constructor(
        val key: String,
        /// Whether this work was started ahead of being asked for.
        val prefetched: Boolean,
    ) {
        var payload: Map<String, Any?>? = null
            private set
        var errorCode: String? = null
            private set
        var errorMessage: String? = null
            private set
        var completedAtMs: Long = 0L
            private set

        internal val waiters = mutableListOf<(Pending) -> Unit>()

        /// Set when the user cancels. Checked by whoever runs the work before
        /// it starts yt-dlp and after it returns.
        @Volatile
        var cancelled: Boolean = false
            internal set

        /// The yt-dlp process this work is running, so a cancel can stop it.
        /// Written before [cancelled] is read, and read after it is written,
        /// so between the two sides one always sees the other.
        @Volatile
        var processId: String? = null

        val isComplete: Boolean get() = completedAtMs != 0L
        val isSuccess: Boolean get() = payload != null

        internal fun finish(
            payload: Map<String, Any?>?,
            errorCode: String?,
            errorMessage: String?,
            nowMs: Long,
        ) {
            this.payload = payload
            this.errorCode = errorCode
            this.errorMessage = errorMessage
            // Never zero, or the entry would read as still running.
            this.completedAtMs = if (nowMs == 0L) 1L else nowMs
        }
    }

    sealed class Claim {
        /// This caller owns the work and must run it.
        class Start(val pending: Pending) : Claim()

        /// Someone else already is, or just did.
        class Reuse(val pending: Pending) : Claim()
    }

    private val entries = LinkedHashMap<String, Pending>()

    @Synchronized
    fun claim(key: String, prefetch: Boolean, nowMs: Long): Claim {
        prune(nowMs)

        val existing = entries[key]
        if (existing != null && isReusable(existing, nowMs)) return Claim.Reuse(existing)

        val pending = Pending(key, prefetch)
        entries[key] = pending
        return Claim.Start(pending)
    }

    /// Calls [onReady] with [pending] once it has a result — immediately when it
    /// already does. Registering and the completion check happen under one lock
    /// so a result landing right now cannot slip between them.
    fun await(pending: Pending, onReady: (Pending) -> Unit) {
        val ready = synchronized(this) {
            if (pending.isComplete) {
                true
            } else {
                pending.waiters += onReady
                false
            }
        }
        if (ready) onReady(pending)
    }

    /// Publishes the outcome to everyone waiting. Called by whoever ran the
    /// work, exactly once.
    fun complete(
        pending: Pending,
        payload: Map<String, Any?>?,
        errorCode: String?,
        errorMessage: String?,
        nowMs: Long,
    ) {
        val waiters = synchronized(this) {
            // Exactly once: a cancel answers the waiters immediately, and the
            // work it stopped then finishes into an already-settled request.
            if (pending.isComplete) return
            pending.finish(payload, errorCode, errorMessage, nowMs)

            // A failure is never inherited by a later attempt, and a result
            // nobody prefetched is not kept either.
            if (!pending.isSuccess || !pending.prefetched) {
                if (entries[pending.key] === pending) entries.remove(pending.key)
            }

            val snapshot = pending.waiters.toList()
            pending.waiters.clear()
            snapshot
        }

        // Outside the lock: a waiter may do real work.
        waiters.forEach { it(pending) }
    }

    /// Cancels the work running for [key], if any, and returns it so the
    /// caller can stop its process and answer its waiters. It is forgotten at
    /// once, so the next Fetch of the same link starts afresh instead of
    /// joining the cancelled one.
    @Synchronized
    fun cancel(key: String): Pending? {
        val pending = entries[key]?.takeIf { !it.isComplete } ?: return null
        pending.cancelled = true
        entries.remove(key)
        return pending
    }

    @Synchronized
    fun forget(key: String) {
        entries.remove(key)
    }

    private fun isReusable(pending: Pending, nowMs: Long): Boolean {
        if (!pending.isComplete) return true
        if (!pending.isSuccess || !pending.prefetched) return false
        return nowMs - pending.completedAtMs <= resultTtlMs
    }

    private fun prune(nowMs: Long) {
        entries.entries.removeAll { (_, pending) ->
            pending.isComplete && !isReusable(pending, nowMs)
        }
        while (entries.size > MAX_ENTRIES) {
            val oldest = entries.keys.firstOrNull() ?: break
            val pending = entries[oldest]
            // Never drop work someone is still waiting on.
            if (pending != null && !pending.isComplete) break
            entries.remove(oldest)
        }
    }

    companion object {
        /// How long a prefetched result stays usable. Long enough to cover the
        /// Flutter engine starting up and a quick re-share of the same link,
        /// short enough that a preview never shows stale formats.
        const val DEFAULT_RESULT_TTL_MS = 2 * 60 * 1000L

        private const val MAX_ENTRIES = 8
    }
}
