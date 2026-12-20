// android/app/src/main/kotlin/com/example/fetchy/engine/ShareChoice.kt
package com.example.fetchy.engine

/// Reads the share panel's quality pick (Dart's PreviewChoice.toMap) off the
/// channel, keeping only the fields it is made of and only of their types.
/// Whatever else arrives is dropped, so nothing but this small value is ever
/// held for Home or handed back to it.
internal object ShareChoice {

    /// The extraction token the choice belongs to, and the choice itself;
    /// null when the argument is not a well-formed choice.
    fun from(raw: Any?): Pair<String, Map<String, Any?>>? {
        if (raw !is Map<*, *>) return null
        val token = (raw["extractionToken"] as? String)?.takeIf { it.isNotEmpty() } ?: return null
        val audioOnly = raw["audioOnly"] as? Boolean ?: return null

        val choice = buildMap<String, Any?> {
            put("audioOnly", audioOnly)
            put("extractionToken", token)
            when (val height = raw["height"]) {
                is Int -> if (height > 0) put("height", height)
                is Long -> if (height in 1..Int.MAX_VALUE) put("height", height.toInt())
            }
            (raw["audioLabel"] as? String)
                ?.takeIf { it.isNotEmpty() && it.length <= MAX_LABEL_LENGTH }
                ?.let { put("audioLabel", it) }
        }
        return token to choice
    }

    private const val MAX_LABEL_LENGTH = 32
}
