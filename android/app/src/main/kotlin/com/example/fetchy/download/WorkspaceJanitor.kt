// android/app/src/main/kotlin/com/example/fetchy/download/WorkspaceJanitor.kt
package com.example.fetchy.download

/// Decides whether one directory under Fetchy's download staging area belongs
/// to a job that no longer exists.
///
/// Separated from the filesystem on purpose: the only hard part is the
/// *decision*, and it is worth being able to state the rule in one place and
/// test it exhaustively. The caller does the listing and the deleting.
///
/// ## The rule
///
/// A directory is orphaned only when **every** one of these holds:
///
/// 1. its name is one Fetchy itself would have produced for a download id;
/// 2. no persisted job has that id — and the caller has actually loaded the
///    job records, so "no job" means no job rather than "not known yet";
/// 3. no download with that id is running right now, in this process;
/// 4. its last-modified time is readable and is not recent.
///
/// Anything else is left alone. The bias is entirely one way: failing to
/// reclaim a few megabytes is invisible, while deleting a partial someone is
/// still using destroys work the user was waiting on. Nothing here deletes a
/// directory for being old — age is only ever used to *protect* a fresh one.
internal object WorkspaceJanitor {

    /// Fetchy's own download ids, and nothing else.
    ///
    /// Ids are minted as `dl_<microsecondsSinceEpoch>`
    /// (`DownloaderService.newDownloadId`), and the workspace directory is
    /// that id passed through `sanitizeJobDirectoryName`, which leaves
    /// `[A-Za-z0-9_-]` untouched — so for a real job the directory name *is*
    /// the download id, which is what makes comparing it against persisted
    /// ids valid. A directory that does not match this shape was not created
    /// by this mechanism and is never touched, whatever it contains.
    private val JOB_DIRECTORY = Regex("^dl_\\d{1,24}$")

    /// How recently a directory must have changed to be protected regardless
    /// of what the records say.
    ///
    /// This is the "cannot be determined safely" fallback. A job is persisted
    /// before the engine is ever called, and a running download is visible in
    /// [DownloadRegistry], so a live job is already protected twice over; this
    /// covers the remaining theoretical window where two Flutter engines in
    /// one process interleave a write with a read.
    const val FRESHNESS_GRACE_MS = 10 * 60 * 1000L

    /// [knownJobIds] must be the ids of *all* persisted jobs in every state —
    /// active, failed, interrupted, finished-but-not-dismissed — read after
    /// the store has loaded. [activeJobIds] is the live set from the registry.
    fun isOrphan(
        directoryName: String,
        knownJobIds: Set<String>,
        activeJobIds: Set<String>,
        lastModifiedAtMs: Long,
        nowMs: Long,
    ): Boolean {
        if (!JOB_DIRECTORY.matches(directoryName)) return false

        // A job record of any state keeps its workspace. This is what leaves
        // the retention policy for failed and interrupted jobs exactly as it
        // was: those jobs still exist, so this never considers them.
        if (knownJobIds.contains(directoryName)) return false

        if (activeJobIds.contains(directoryName)) return false

        // An unreadable timestamp is an unknown state, so the directory stays.
        if (lastModifiedAtMs <= 0L) return false

        // Also catches a clock that has moved backwards, where the age would
        // otherwise come out negative and look ancient.
        val age = nowMs - lastModifiedAtMs
        if (age < FRESHNESS_GRACE_MS) return false

        return true
    }
}
