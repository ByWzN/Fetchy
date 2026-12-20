// android/app/src/main/kotlin/com/example/fetchy/download/DownloadOutcomeStore.kt
package com.example.fetchy.download

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import org.json.JSONObject

/// How each download actually ended, kept until the Dart job store collects
/// it.
///
/// Needed because the terminal event is delivered to whatever Flutter engine
/// is attached *at that moment*, and on the share path that can be none: the
/// user shares a link, taps Download, closes the panel (destroying that
/// engine), and the download finishes minutes later with Fetchy not open. The
/// notification correctly said "Download complete" or "Download failed", but
/// no Dart store heard it — so the next launch found a job still marked
/// running, saw the engine was no longer running it, and reported it as
/// *interrupted*. History was never written for a download that had in fact
/// completed.
///
/// With this, reconciliation asks for the real outcome first and only falls
/// back to "interrupted" when there genuinely is none, i.e. the process died.
///
/// Contains only what the terminal event already carried: status, the
/// published display path/content URI, the error code and a length-capped
/// error message. No cookies, headers, or session data ever reach an event.
class DownloadOutcomeStore(context: Context) {

    private val prefs: SharedPreferences =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun record(payload: Map<String, Any?>) {
        val id = payload["downloadId"] as? String ?: return
        try {
            val json = JSONObject().apply {
                put("downloadId", id)
                put("status", payload["status"] as? String)
                putOpt("outputPath", payload["outputPath"])
                putOpt("outputUri", payload["outputUri"])
                putOpt("errorCode", payload["errorCode"])
                putOpt(
                    "errorMessage",
                    (payload["errorMessage"] as? String)?.takeLast(MAX_MESSAGE_CHARS),
                )
                put(KEY_RECORDED_AT, System.currentTimeMillis())
            }

            val editor = prefs.edit().putString(id, json.toString())
            evictOldest(editor)
            editor.apply()
        } catch (throwable: Throwable) {
            // Losing this only costs the reconciliation nicety; the download
            // itself and its notification are unaffected.
            Log.w(TAG, "Could not record a download outcome", throwable)
        }
    }

    /// Returns, and forgets, the outcomes for exactly these ids.
    ///
    /// Take-once so an outcome is applied a single time. Only the ids asked
    /// about are touched, so one Flutter engine collecting its jobs cannot
    /// consume outcomes for jobs only the other engine knows.
    fun take(ids: Collection<String>): List<Map<String, Any?>> {
        if (ids.isEmpty()) return emptyList()

        val taken = mutableListOf<Map<String, Any?>>()
        val editor = prefs.edit()

        for (id in ids) {
            val raw = prefs.getString(id, null) ?: continue
            editor.remove(id)
            try {
                val json = JSONObject(raw)
                taken += mapOf(
                    "downloadId" to json.optString("downloadId", id),
                    "status" to json.optString("status"),
                    "outputPath" to json.optStringOrNull("outputPath"),
                    "outputUri" to json.optStringOrNull("outputUri"),
                    "errorCode" to json.optStringOrNull("errorCode"),
                    "errorMessage" to json.optStringOrNull("errorMessage"),
                )
            } catch (throwable: Throwable) {
                Log.w(TAG, "Dropping an unreadable download outcome", throwable)
            }
        }

        editor.apply()
        return taken
    }

    /// Bounded: an outcome nobody ever asks for (a job dismissed in the app,
    /// or delivered live and never reconciled) must not accumulate forever.
    private fun evictOldest(editor: SharedPreferences.Editor) {
        val all = prefs.all
        if (all.size < MAX_RETAINED) return

        all.entries
            .mapNotNull { (key, value) ->
                val at = try {
                    JSONObject(value as String).optLong(KEY_RECORDED_AT, 0L)
                } catch (throwable: Throwable) {
                    0L
                }
                key to at
            }
            .sortedBy { it.second }
            .take(all.size - MAX_RETAINED + 1)
            .forEach { (key, _) -> editor.remove(key) }
    }

    private fun JSONObject.optStringOrNull(name: String): String? =
        if (isNull(name)) null else optString(name).takeIf { it.isNotEmpty() }

    companion object {
        private const val TAG = "FetchyOutcomes"
        private const val PREFS_NAME = "fetchy_download_outcomes"
        private const val KEY_RECORDED_AT = "recordedAt"
        private const val MAX_RETAINED = 30
        private const val MAX_MESSAGE_CHARS = 500
    }
}
