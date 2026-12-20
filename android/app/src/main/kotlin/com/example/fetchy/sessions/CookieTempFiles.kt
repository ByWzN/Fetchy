// android/app/src/main/kotlin/com/example/fetchy/sessions/CookieTempFiles.kt
package com.example.fetchy.sessions

import android.content.Context
import java.io.File
import java.util.Collections

/// The plaintext cookie files yt-dlp reads with `--cookies`, one per run.
///
/// yt-dlp needs the session as a file, so for the length of one extraction or
/// download the encrypted session exists decrypted on disk. These rules keep
/// that window as small as it can be:
///
/// * **One file per run.** Each run gets its own uniquely named file. They
///   used to share a fixed path per platform, so one run finishing deleted the
///   file another was about to read — which then ran signed out — and yt-dlp
///   writing its jar back on exit overwrote the other's. A run's own refreshed
///   cookies stay in its own file for the rest of that run, as before.
/// * **Deleted in `finally`**, by whichever run created it — success, failure
///   or cancellation alike.
/// * **Swept at engine start** for files a dead process left behind. Never a
///   file a live run owns: every file is registered from creation until its
///   run releases it, and the sweep skips anything registered.
///
/// Files live in the app's private cache: not readable by other apps, and
/// never included in a backup.
internal class CookieTempFiles(private val dir: File) {

    private val live: MutableSet<String> = Collections.synchronizedSet(mutableSetOf())

    /// Writes [serialized] (a Netscape cookie file) to a new file of its own,
    /// registered as live until [release].
    fun create(serialized: String): File {
        dir.mkdirs()
        val file = File.createTempFile(PREFIX, SUFFIX, dir)
        live.add(file.name)
        try {
            // Owner-only, explicitly; the private cache already is, but this
            // does not depend on it.
            file.setReadable(false, false)
            file.setReadable(true, true)
            file.setWritable(false, false)
            file.setWritable(true, true)
            file.writeText(serialized)
        } catch (failure: Throwable) {
            release(file)
            throw failure
        }
        return file
    }

    /// Deletes a run's file and forgets it. Safe with null, and safe to call
    /// twice.
    fun release(file: File?) {
        if (file == null) return
        try {
            file.delete()
        } finally {
            live.remove(file.name)
        }
    }

    fun isLive(file: File): Boolean = live.contains(file.name)

    /// Removes cookie files no live run owns: leftovers from a process that
    /// died mid-run, and the fixed-path files earlier builds wrote under
    /// [legacyDirs]. Returns how many were removed.
    ///
    /// Conservative by construction: it only ever looks at this class's own
    /// naming inside its own directory, and at the exact `_cookies.txt` names
    /// the earlier builds used, and it skips every file a live run has
    /// registered.
    fun sweep(legacyDirs: List<File> = emptyList()): Int {
        var removed = 0
        dir.listFiles()?.forEach { file ->
            if (file.isFile && isOwnFile(file.name) && !live.contains(file.name) && file.delete()) {
                removed++
            }
        }
        for (legacy in legacyDirs) {
            legacy.listFiles()?.forEach { file ->
                if (file.isFile && file.name.endsWith(LEGACY_SUFFIX) && file.delete()) removed++
            }
        }
        return removed
    }

    private fun isOwnFile(name: String): Boolean =
        name.startsWith(PREFIX) && name.endsWith(SUFFIX)

    companion object {
        const val DIR = "ytdlp_cookies"
        const val PREFIX = "ytdlp-cookies-"
        const val SUFFIX = ".txt"

        /// What earlier builds called their fixed per-platform/per-domain file.
        private const val LEGACY_SUFFIX = "_cookies.txt"

        /// The directories earlier builds wrote those files to.
        val LEGACY_DIRS = listOf("sessions", "custom_cookies")

        @Volatile
        private var shared: CookieTempFiles? = null

        /// The one instance for this process, so every store and every run
        /// shares one live set — which is what lets the sweep know what not to
        /// touch.
        fun of(context: Context): CookieTempFiles =
            shared ?: synchronized(this) {
                shared ?: CookieTempFiles(File(context.applicationContext.cacheDir, DIR))
                    .also { shared = it }
            }

        fun legacyDirs(context: Context): List<File> =
            LEGACY_DIRS.map { File(context.applicationContext.cacheDir, it) }
    }
}
