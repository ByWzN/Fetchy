// android/app/src/main/kotlin/com/example/fetchy/engine/AutoUpdateSchedule.kt
package com.example.fetchy.engine

/// When the automatic yt-dlp update check at engine warm-up is worth running.
///
/// The check is a network round trip to GitHub, and every extraction waits for
/// warm-up to finish, so running it on every process start put that round trip
/// in front of the first Fetch of every cold launch, including every share
/// from another app. yt-dlp ships a Stable release every few weeks at most;
/// asking once a day loses nothing.
///
/// The interval is not the only rule. With no recorded engine version, the
/// library is running its bundled copy (a first install, a restored backup, or
/// a record warm-up just cleared as untrustworthy), and that copy can be
/// months old, so the check always runs then.
internal object AutoUpdateSchedule {

    const val INTERVAL_MS: Long = 24L * 60 * 60 * 1000

    /// [lastCheckMs] is the wall-clock time of the last check that reached
    /// upstream, or null if there has never been one; [nowMs] is the current
    /// wall-clock time.
    fun isDue(
        lastCheckMs: Long?,
        nowMs: Long,
        hasRecordedVersion: Boolean,
        intervalMs: Long = INTERVAL_MS,
    ): Boolean {
        if (!hasRecordedVersion) return true
        if (lastCheckMs == null) return true
        // A clock set backwards would otherwise postpone the check until it
        // caught up again, possibly for a long time.
        if (lastCheckMs > nowMs) return true
        return nowMs - lastCheckMs >= intervalMs
    }
}
