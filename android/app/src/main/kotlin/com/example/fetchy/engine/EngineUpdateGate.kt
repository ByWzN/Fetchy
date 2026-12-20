// android/app/src/main/kotlin/com/example/fetchy/engine/EngineUpdateGate.kt
package com.example.fetchy.engine

import java.util.concurrent.locks.ReentrantReadWriteLock

/// Keeps an engine update and a running download from overlapping.
///
/// An update replaces the yt-dlp file and rebuilds the unpacked runtime, and
/// the rebuild deletes the previous runtime directory — the one a running
/// download's Python is executing from, and may still load modules out of
/// mid-run. So the two must never overlap.
///
/// A read-write lock rather than a check: downloads hold the shared side for
/// the length of a run, so any number run together; an update needs the
/// exclusive side, which it can only get while no run holds the shared one.
/// A check alone ("are any downloads active?") could pass and then be
/// overtaken by a download starting a moment later; the lock cannot.
///
/// This tracks no downloads of its own: the decision whether downloads are
/// pending is still DownloadRegistry's, passed in as [downloadsPending]. The
/// lock only makes that decision stick for the length of the update.
internal class EngineUpdateGate {

    private val lock = ReentrantReadWriteLock()

    /// Runs one download's work under the shared side of the lock. Waits if an
    /// update is in progress — the download is deferred until it is done,
    /// never refused, and never runs against a half-replaced engine.
    fun <T> whileDownloading(work: () -> T): T {
        lock.readLock().lock()
        try {
            return work()
        } finally {
            lock.readLock().unlock()
        }
    }

    sealed class Outcome<T> {
        class Ran<T>(val value: T) : Outcome<T>()

        /// Downloads were active or about to start. Nothing was touched.
        class DeferredForDownloads<T> : Outcome<T>()
    }

    /// Runs [update] only if no download is running or pending, holding the
    /// exclusive side so none can start until it is done. Never waits: a
    /// manual update is refused while downloads are active, rather than
    /// leaving the user watching a spinner that depends on a download
    /// finishing.
    fun <T> tryUpdate(downloadsPending: () -> Boolean, update: () -> T): Outcome<T> {
        if (downloadsPending()) return Outcome.DeferredForDownloads()
        if (!lock.writeLock().tryLock()) return Outcome.DeferredForDownloads()
        try {
            // Checked again under the lock: a download may have been accepted
            // between the first check and taking it.
            if (downloadsPending()) return Outcome.DeferredForDownloads()
            return Outcome.Ran(update())
        } finally {
            lock.writeLock().unlock()
        }
    }
}
