// android/app/src/main/kotlin/com/example/fetchy/download/DownloadNotificationIds.kt
package com.example.fetchy.download

/// Notification ids for downloads, derived from the download id alone.
///
/// Deliberately has no Android dependency: deriving an id must be decidable
/// from a string and nothing else, because a *later process* has to be able to
/// address a notification posted by the one that died. That is also why there
/// is no random mapping and no persisted table — the derivation is the mapping.
///
/// ## Why this is stable across process restarts
///
/// FNV-1a over the id's UTF-8 bytes, written out in plain 32-bit integer
/// arithmetic. Every step is specified: the offset basis and prime are
/// constants, `Int` arithmetic wraps in a way the Kotlin/JVM spec fixes, and
/// UTF-8 encoding of a given string is fixed. Nothing here reads the heap,
/// the clock, a seed, or the process's identity, so the same download id
/// yields the same int in every process, on every device, in every build.
///
/// `String.hashCode` would also have been stable (its algorithm is specified,
/// unlike Dart's), but it was being masked down to `and 0xFFFF` — 16 bits,
/// about a 1-in-65 536 chance per pair of concurrently live downloads of two
/// of them sharing one notification. FNV-1a spread over the full positive
/// range removes that at no cost.
internal object DownloadNotificationIds {

    /// The group summary, and the notification the foreground service holds.
    const val SUMMARY = 4201

    /// Per-download ids occupy `[JOB_MIN, Int.MAX_VALUE]`.
    ///
    /// This is what keeps [SUMMARY] unreachable: it is a four-digit number far
    /// below the floor, so no derivation can land on it — the guarantee is
    /// structural rather than a special case that has to be remembered. Ids
    /// stay positive as well, which keeps them readable in logs and well away
    /// from any id a library might pick near zero.
    private const val JOB_MIN = 0x00010000

    /// `Int.MAX_VALUE - JOB_MIN + 1`: just under 2^31 distinct ids.
    private const val JOB_SPAN = 0x7FFF0000

    /// Arbitrary, large, and coprime with nothing in particular: it only has
    /// to move the pause code away from the cancel code.
    private const val PAUSE_OFFSET = 0x2A6D_1B9F

    /// Likewise for Continue: far from both the cancel code (offset zero) and
    /// the pause code.
    private const val RESUME_OFFSET = 0x5491_3C27

    private const val FNV_OFFSET_BASIS = 0x811C9DC5.toInt()
    private const val FNV_PRIME = 0x01000193

    /// This download's notification id. Same id in, same int out, always.
    fun forDownload(downloadId: String): Int {
        val hash = fnv1a(downloadId)

        // The sign bit is dropped rather than folded in: `abs` would be wrong
        // on Int.MIN_VALUE, and the remaining 31 bits are already far more
        // space than the handful of downloads that can be live at once.
        val positive = hash and 0x7FFFFFFF

        return JOB_MIN + (positive % JOB_SPAN)
    }

    /// The request code for one download's Cancel action.
    ///
    /// Two PendingIntents that differ only by extras are *equal* to Android,
    /// so without a distinct request code per download every Cancel button
    /// would end up carrying whichever id was registered first. Sharing the
    /// notification id is safe and deliberate: a cancel PendingIntent is a
    /// service intent, a different namespace from the activity intent that
    /// opens the app, and it has to survive process death just as the
    /// notification id does.
    fun cancelRequestCode(downloadId: String): Int = forDownload(downloadId)

    /// The request code for one download's Pause action.
    ///
    /// Offset from the cancel code because both are *service* PendingIntents
    /// for the same download: sharing a request code there would make Android
    /// treat them as one PendingIntent, and `FLAG_UPDATE_CURRENT` would leave
    /// both buttons doing whatever the second one registered. The offset keeps
    /// them inside the job range, so the summary id stays unreachable.
    /// Computed in `Long` deliberately: the offset pushes the value past
    /// `Int.MAX_VALUE`, and an `Int` here would wrap negative, give a negative
    /// remainder, and land the result below [JOB_MIN] — where [SUMMARY] is.
    fun pauseRequestCode(downloadId: String): Int {
        val shifted = forDownload(downloadId).toLong() - JOB_MIN + PAUSE_OFFSET
        return JOB_MIN + (shifted % JOB_SPAN).toInt()
    }

    /// The request code for one download's Continue action.
    ///
    /// Continue resumes in the background now, so it is a *service*
    /// PendingIntent like Pause and Cancel — and three service intents for one
    /// download must have three request codes, or Android treats them as one
    /// and `FLAG_UPDATE_CURRENT` leaves every button doing the same thing. Its
    /// own offset, in `Long` for the same reason as [pauseRequestCode].
    fun resumeRequestCode(downloadId: String): Int {
        val shifted = forDownload(downloadId).toLong() - JOB_MIN + RESUME_OFFSET
        return JOB_MIN + (shifted % JOB_SPAN).toInt()
    }

    private fun fnv1a(value: String): Int {
        var hash = FNV_OFFSET_BASIS
        for (byte in value.toByteArray(Charsets.UTF_8)) {
            hash = hash xor (byte.toInt() and 0xFF)
            hash *= FNV_PRIME
        }
        return hash
    }
}
