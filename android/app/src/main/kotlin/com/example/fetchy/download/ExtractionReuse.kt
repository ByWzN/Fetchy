// android/app/src/main/kotlin/com/example/fetchy/download/ExtractionReuse.kt
package com.example.fetchy.download

import org.json.JSONObject
import java.util.UUID

/// Lets a download reuse the extraction that produced the preview, instead of
/// running the whole extraction again.
///
/// ## Why downloads used to re-extract
///
/// Fetch runs `yt-dlp --dump-json <url>`, keeps the printed info dict just
/// long enough to build the preview payload, and throws it away. Download
/// then ran `yt-dlp -f <format> … <url>` — given only the URL, yt-dlp has no
/// choice but to fetch the page, run the extractor and rediscover every
/// format before it can apply `-f`. Measured on device: ~4.7–5.2 s before the
/// first byte, on every download, repeating work finished seconds earlier.
///
/// ## What is reused
///
/// yt-dlp's own `--load-info-json`. The line `--dump-json` printed *is* an
/// info dict in the exact schema `--load-info-json` reads, so the download
/// keeps using yt-dlp for everything it did before — the same `-f` format
/// selection, merge, subtitle retrieval and embedding, fixups, output
/// template — and skips only extraction. Nothing about which formats are
/// chosen or how options are applied is reimplemented here.
///
/// It is also exactly the entry the user previewed: for a multi-entry URL
/// Fetch already keeps only that entry's line, so a reused download cannot
/// pick up the rest of a playlist.
///
/// ## What is never done with it
///
/// The info dict is held in memory only, in this process, and is never sent
/// to Dart (Dart receives an opaque token). It can contain per-format request
/// cookies set during extraction; it is written to app-private storage only
/// for the lifetime of the one yt-dlp run that reads it, exactly as the
/// existing session cookie file is, and deleted straight after. It is never
/// logged.
///
/// ## When it is not reused
///
/// See [ReuseDecision.Miss]: no token, a different process (the cache does not
/// outlive it), a URL that does not match, or media URLs that are too old or
/// signed to expire soon. In every such case the download simply takes the
/// original extract-from-URL path, unchanged.
object ExtractionCache {

    /// Entries held at once. A YouTube info dict can approach a megabyte, so
    /// this is deliberately small — it only needs to cover "fetched, now
    /// downloading", not browsing history.
    const val MAX_ENTRIES = 4

    /// A reused info dict older than this is not trusted even when no signed
    /// expiry was found in it: some CDNs expire links without saying so.
    const val MAX_AGE_MS = 60L * 60 * 1000

    /// Reuse is refused this long before the earliest signed media URL
    /// expires, so a download of any realistic length does not outlive its
    /// own links.
    const val EXPIRY_MARGIN_MS = 10L * 60 * 1000

    class Entry internal constructor(
        val token: String,
        /// The info dict as yt-dlp will read it. See [prepareForReuse].
        val infoJson: String,
        val sourceUrl: String,
        val webpageUrl: String?,
        val createdAtMs: Long,
        /// Earliest expiry found in any signed media URL, epoch ms.
        val earliestExpiryMs: Long?,
    )

    private val entries = object : LinkedHashMap<String, Entry>(MAX_ENTRIES, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Entry>?): Boolean =
            size > MAX_ENTRIES
    }

    fun newToken(): String = UUID.randomUUID().toString()

    /// Stores the previewed entry's info dict under [token]. Returns false when
    /// the dict is not safely reusable; the token then simply misses and the
    /// download re-extracts.
    fun put(
        token: String,
        rawInfoJsonLine: String,
        sourceUrl: String,
        nowMs: Long = System.currentTimeMillis(),
    ): Boolean {
        val prepared = prepareForReuse(rawInfoJsonLine) ?: return false
        synchronized(entries) {
            entries[token] = Entry(
                token = token,
                infoJson = prepared.infoJson,
                sourceUrl = sourceUrl,
                webpageUrl = prepared.webpageUrl,
                createdAtMs = nowMs,
                earliestExpiryMs = earliestSignedExpiryMs(rawInfoJsonLine),
            )
        }
        return true
    }

    fun lookup(
        token: String?,
        requestUrl: String,
        nowMs: Long = System.currentTimeMillis(),
    ): ReuseDecision {
        if (token.isNullOrBlank()) return ReuseDecision.Miss("no-token")

        val entry = synchronized(entries) { entries[token] }
            ?: return ReuseDecision.Miss("not-cached")

        // The token must describe this very download, not merely some earlier
        // one: the engine is given the webpage URL when extraction reported
        // one, otherwise the source URL.
        if (requestUrl != entry.sourceUrl && requestUrl != entry.webpageUrl) {
            return ReuseDecision.Miss("url-mismatch")
        }

        return when (val staleness = stalenessReason(entry, nowMs)) {
            null -> ReuseDecision.Hit(entry)
            else -> {
                evict(token)
                ReuseDecision.Miss(staleness)
            }
        }
    }

    fun evict(token: String?) {
        if (token == null) return
        synchronized(entries) { entries.remove(token) }
    }

    internal fun clearForTesting() {
        synchronized(entries) { entries.clear() }
    }

    internal fun sizeForTesting(): Int = synchronized(entries) { entries.size }

    internal fun stalenessReason(entry: Entry, nowMs: Long): String? {
        if (nowMs - entry.createdAtMs > MAX_AGE_MS) return "too-old"
        val expiry = entry.earliestExpiryMs
        if (expiry != null && expiry - EXPIRY_MARGIN_MS <= nowMs) return "signed-urls-expiring"
        return null
    }
}

sealed class ReuseDecision {
    class Hit(val entry: ExtractionCache.Entry) : ReuseDecision()
    class Miss(val reason: String) : ReuseDecision()
}

class PreparedInfo internal constructor(val infoJson: String, val webpageUrl: String?)

/// Validates an info dict and adapts it for `--load-info-json`.
///
/// One adaptation only: `webpage_url` is removed from the copy yt-dlp reads.
/// When a download from a loaded info dict fails, yt-dlp's
/// `download_with_info_file` silently starts again *from that URL* — and it
/// does so for any DownloadError, including a genuine post-processing failure
/// after the whole file was already fetched. That would be an unannounced
/// second full download with no limit Fetchy could see. Without the field
/// yt-dlp raises instead, and [shouldFallBackToReExtraction] decides, once,
/// whether a retry from the URL makes sense. Output naming uses `title`,
/// never `webpage_url`, so nothing visible changes.
///
/// Returns null for anything that is not a single, downloadable entry.
fun prepareForReuse(rawInfoJsonLine: String): PreparedInfo? = try {
    val json = JSONObject(rawInfoJsonLine.trim())
    val type = json.optString("_type", "video")
    val formats = json.optJSONArray("formats")

    if (type != "video" || formats == null || formats.length() == 0) {
        null
    } else {
        val webpageUrl = if (json.isNull("webpage_url")) null else json.optString("webpage_url")
        json.remove("webpage_url")
        PreparedInfo(json.toString(), webpageUrl?.takeIf { it.isNotEmpty() })
    }
} catch (throwable: Throwable) {
    // Unparseable, or a value org.json cannot re-serialize (NaN): not reusable.
    null
}

private val EPOCH_EXPIRY = Regex("""(?:[?&]|\\u0026)(?:expire|x-expires|Expires)=(\d{9,11})(?!\d)""")
private val HEX_EXPIRY = Regex("""(?:[?&]|\\u0026)oe=([0-9A-Fa-f]{8})(?![0-9A-Fa-f])""")

/// Earliest expiry advertised by any signed URL in the info dict, in epoch ms,
/// or null when none advertises one.
///
/// Covers the forms the supported platforms actually use: `expire=` (YouTube),
/// `x-expires=` (TikTok), `Expires=` (CloudFront-style signing) and Meta's
/// hexadecimal `oe=` (Instagram). Deliberately the minimum over every URL,
/// not only the chosen format's: conservative, and it keeps this independent
/// of format selection, which stays yt-dlp's job.
fun earliestSignedExpiryMs(infoJson: String): Long? {
    val decimal = EPOCH_EXPIRY.findAll(infoJson).mapNotNull { it.groupValues[1].toLongOrNull() }
    val hex = HEX_EXPIRY.findAll(infoJson).mapNotNull { it.groupValues[1].toLongOrNull(16) }
    return (decimal + hex).minOrNull()?.let { it * 1000 }
}

/// Whether a download that failed while using a reused info dict should be
/// retried once from the URL.
///
/// Retried by default, because the reused data is the one thing that differs
/// from the original path and a fresh extraction is exactly what the original
/// path would have done. Not retried when the failure clearly has nothing to
/// do with the reused data — a fresh extraction would fail the same way,
/// after repeating the entire download:
///  - post-processing (FFmpeg) failures: the media was already fetched,
///  - no space left / permission denied: local storage, not the source.
///
/// Cancellation never reaches this: it is a different exception type.
fun shouldFallBackToReExtraction(failureMessage: String?): Boolean {
    val text = failureMessage?.lowercase() ?: return true
    return !(
        text.contains("postprocessing") ||
            text.contains("conversion failed") ||
            text.contains("no space left") ||
            text.contains("permission denied")
        )
}
