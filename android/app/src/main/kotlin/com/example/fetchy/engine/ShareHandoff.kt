// android/app/src/main/kotlin/com/example/fetchy/engine/ShareHandoff.kt
package com.example.fetchy.engine

/// Hands the last shared link's extraction from the share panel to the main
/// app, so opening Fetchy right after a share shows the same result instead of
/// a blank Home.
///
/// The share panel and the main app run separate Flutter engines, so they
/// share no Dart state; what they do share is this process and its one
/// extraction engine. The share's extraction is remembered here, and Home:
///
///  * asks once, when it comes to the foreground, whether there is a link to
///    show ([take]), and if so runs its ordinary Fetch for it;
///  * that Fetch is then answered from the share's own extraction
///    ([reusableFor]): attached to it while it is still running, or given its
///    result once finished. No second yt-dlp process.
///
/// Memory only, and only one link: process death, a newer share, a download
/// started from it, or [TTL_MS] passing all end it, and Home then simply
/// opens as it always did. The payload never leaves native memory except
/// through the same channel result every Fetch already uses.
///
/// Free of Android on purpose; callers pass a monotonic clock reading.
class ShareHandoff(private val ttlMs: Long = TTL_MS) {

    private class Entry(
        val url: String,
        val key: String,
        val pending: ExtractionRequests.Pending,
        val recordedAtMs: Long,
    ) {
        /// Whether Home has already been told about this link.
        var taken = false

        /// The quality the user picked in the share panel, as Dart's
        /// PreviewChoice.toMap; null until they change it.
        var choice: Map<String, Any?>? = null
    }

    private var entry: Entry? = null

    /// The share panel has started (or joined) the extraction of [url]: the
    /// prefetch when the share arrives ([newShare]), and every extraction the
    /// panel asks for after it (a retry, a newer link). Replaces any earlier
    /// one: only the latest is handed over.
    ///
    /// The panel joining an extraction already recorded changes nothing, so a
    /// link Home has taken is not offered twice and the quality picked for it
    /// is kept. A new share always starts over, even of the same link a moment
    /// later, when it is answered by that same cached extraction.
    @Synchronized
    fun record(
        url: String,
        key: String,
        pending: ExtractionRequests.Pending,
        nowMs: Long,
        newShare: Boolean = false,
    ) {
        if (!newShare && entry?.pending === pending) return
        entry = Entry(url, key, pending, nowMs)
    }

    /// The share panel's quality pick for the extraction [extractionToken]
    /// names. Ignored unless that is the extraction being handed over, so a
    /// late report from an older preview cannot attach to a newer share.
    @Synchronized
    fun setChoice(extractionToken: String, choice: Map<String, Any?>) {
        val current = entry ?: return
        if (current.pending.payload?.get(EXTRACTION_TOKEN) != extractionToken) return
        current.choice = choice
    }

    /// The link Home should show, once, with the quality picked for it in the
    /// panel: `{url, choice}`, choice absent when the defaults were kept. Null
    /// when there is none, when Home was already told, or when the share's
    /// extraction can no longer be used (failed, cancelled, or too old).
    @Synchronized
    fun take(nowMs: Long): Map<String, Any?>? {
        val current = entry ?: return null
        if (!isUsable(current, nowMs)) {
            entry = null
            return null
        }
        if (current.taken) return null
        current.taken = true
        return buildMap {
            put("url", current.url)
            current.choice?.let { put("choice", it) }
        }
    }

    /// The share's extraction, if [key] is its link and it is still usable.
    /// Lets the Fetch that follows [take] attach to that work instead of
    /// starting another yt-dlp process.
    @Synchronized
    fun reusableFor(key: String, nowMs: Long): ExtractionRequests.Pending? {
        val current = entry ?: return null
        if (current.key != key) return null
        if (!isUsable(current, nowMs)) {
            entry = null
            return null
        }
        return current.pending
    }

    /// A download has started: the media it is for is no longer something to
    /// preview again. Matched by the extraction token the preview carried, or
    /// failing that by link, since a download's URL can differ from the one
    /// shared (yt-dlp's webpage_url).
    @Synchronized
    fun downloadStarted(key: String?, extractionToken: String?) {
        val current = entry ?: return
        val sameLink = key != null && key == current.key
        val sameExtraction = extractionToken != null &&
            current.pending.payload?.get(EXTRACTION_TOKEN) == extractionToken
        if (sameLink || sameExtraction) entry = null
    }

    private fun isUsable(current: Entry, nowMs: Long): Boolean {
        val pending = current.pending
        if (pending.cancelled) return false
        if (nowMs - current.recordedAtMs > ttlMs) return false
        // Still running: usable, the caller attaches to it.
        if (!pending.isComplete) return true
        return pending.isSuccess
    }

    companion object {
        /// Long enough to cover sharing, then opening Fetchy a little later;
        /// short enough that the formats it lists have not gone stale (signed
        /// media URLs last hours, and the download reuse checks them anyway).
        const val TTL_MS = 15 * 60 * 1000L

        private const val EXTRACTION_TOKEN = "extractionToken"
    }
}
