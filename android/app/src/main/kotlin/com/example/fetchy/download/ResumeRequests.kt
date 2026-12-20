// android/app/src/main/kotlin/com/example/fetchy/download/ResumeRequests.kt
package com.example.fetchy.download

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/// What it takes to start one download again without the app.
///
/// Continue on a notification used to open Fetchy, because the only copy of a
/// download's request lived in the Dart job store. This keeps a native copy —
/// the exact arguments the engine already accepted for that download — so a
/// background Continue can hand them straight back to the same start path,
/// with nothing reconstructed and no second downloader written in Kotlin.
///
/// ## What is kept, and what never is
///
/// The arguments are stored as the engine received them: URL, resolved format
/// expression, storage choice, download options, playlist entry and title.
/// None of that is a credential — cookies are read from the session store when
/// a download starts, exactly as before, and are never part of a request.
///
/// The extraction token is deliberately **not** stored. It indexes an
/// in-memory cache that dies with the process, so persisting it would only
/// save a value that can never be valid again; it is kept in memory alongside
/// that cache instead (see EngineChannelHandler), which is what lets a
/// Continue within the same process skip a second extraction while a Continue
/// after a restart falls back to the ordinary one.
///
/// ## Lifetime
///
/// A record lives exactly as long as the download is continuable: written when
/// the engine accepts a start, removed on completion, cancellation, dismissal
/// and orphan cleanup, and kept through pause, interruption and failure — the
/// same states whose partial data is kept.
internal object ResumeRequestCodec {

    /// The process-wide selection key the download was claimed under, stored
    /// beside the arguments so a background Continue can re-establish that
    /// same claim after a restart instead of making a second one.
    const val KEY_SELECTION = "_selectionKey"

    /// Never written as arguments. The token is process-scoped; `resume` is
    /// decided by whoever replays the request, not by the request; and the
    /// selection key is kept once, under [KEY_SELECTION], not twice.
    private val NEVER_PERSISTED = setOf("extractionToken", "resume", "selectionKey")

    private val REQUIRED = listOf("downloadId", "url", "formatId")

    /// The stored form of [arguments]. [selectionKey] is kept when known.
    fun encode(arguments: Map<*, *>, selectionKey: String?): String {
        val json = JSONObject()
        for ((key, value) in arguments) {
            val name = key as? String ?: continue
            if (name in NEVER_PERSISTED) continue
            json.put(name, toJson(value))
        }
        if (!selectionKey.isNullOrEmpty()) json.put(KEY_SELECTION, selectionKey)
        return json.toString()
    }

    /// A decoded request, or null when it is missing, unreadable, or lacks
    /// anything the engine needs to start — never a partial guess.
    fun decode(raw: String?): Decoded? {
        if (raw.isNullOrBlank()) return null
        val json = try {
            JSONObject(raw)
        } catch (error: Exception) {
            return null
        }

        val map = fromJson(json) as? Map<*, *> ?: return null
        val arguments = LinkedHashMap<String, Any?>()
        var selectionKey: String? = null

        for ((key, value) in map) {
            val name = key as? String ?: continue
            if (name == KEY_SELECTION) {
                selectionKey = value as? String
            } else if (name !in NEVER_PERSISTED) {
                arguments[name] = value
            }
        }

        for (field in REQUIRED) {
            val value = arguments[field] as? String
            if (value.isNullOrBlank()) return null
        }
        return Decoded(arguments, selectionKey)
    }

    class Decoded(
        /// The engine's start arguments, exactly as originally accepted.
        val arguments: Map<String, Any?>,
        val selectionKey: String?,
    )

    private fun toJson(value: Any?): Any = when (value) {
        null -> JSONObject.NULL
        is Map<*, *> -> JSONObject().apply {
            for ((k, v) in value) {
                val name = k as? String ?: continue
                put(name, toJson(v))
            }
        }
        is Iterable<*> -> JSONArray().apply { value.forEach { put(toJson(it)) } }
        is Array<*> -> JSONArray().apply { value.forEach { put(toJson(it)) } }
        is Boolean, is Number, is String -> value
        else -> value.toString()
    }

    private fun fromJson(value: Any?): Any? = when (value) {
        null, JSONObject.NULL -> null
        is JSONObject -> LinkedHashMap<String, Any?>().apply {
            for (key in value.keys()) put(key, fromJson(value.opt(key)))
        }
        is JSONArray -> (0 until value.length()).map { fromJson(value.opt(it)) }
        else -> value
    }
}

/// The records themselves, in app-private storage. Survives process death and
/// reboot, which is what a paused download's notification also survives.
internal class ResumeRequestStore(context: Context) {

    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /// Records [arguments] for [downloadId]. A selection key already on record
    /// is kept when this call does not know one — a resume started by Dart
    /// after a restart does not re-claim, and must not erase the key the
    /// original start recorded.
    fun save(downloadId: String, arguments: Map<*, *>, selectionKey: String?) {
        val key = selectionKey ?: load(downloadId)?.selectionKey
        prefs.edit()
            .putString(downloadId, ResumeRequestCodec.encode(arguments, key))
            .apply()
    }

    fun load(downloadId: String): ResumeRequestCodec.Decoded? =
        ResumeRequestCodec.decode(prefs.getString(downloadId, null))

    fun has(downloadId: String): Boolean = prefs.contains(downloadId)

    fun remove(downloadId: String) {
        prefs.edit().remove(downloadId).apply()
    }

    internal companion object {
        /// Also named in the backup rules, which exclude it.
        const val PREFS = "fetchy_resume_requests"
    }
}
