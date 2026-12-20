// android/app/src/main/kotlin/com/example/fetchy/download/SelectionClaims.kt
package com.example.fetchy.download

/// Which download owns which selection, for the whole process.
///
/// The one authority for "is this exact media, at this exact quality and
/// format, already being downloaded?" — a question neither Flutter engine can
/// answer for itself, because each keeps its own job store in its own isolate
/// and both could look at their own memory, see nothing, and start the same
/// download under two different ids. Keyed by the *selection*, never by
/// download id, precisely because the racing callers invent different ids.
///
/// ## Two phases
///
/// A claim is **pending** when it is made and **confirmed** once the caller
/// has actually persisted the job that owns it. The distinction exists for one
/// failure: a claim granted to an isolate that then dies before registering
/// anything. There is no job record to find, so nothing would ever release it,
/// and that selection would be unstartable for the life of the process.
///
/// A pending claim is therefore honoured only for [PENDING_GRACE_MS] — long
/// enough to cover a register-and-persist, which is milliseconds, and short
/// enough that an abandoned one recovers while the user is still looking at
/// the screen. A *confirmed* claim never expires: it belongs to a job that is
/// on disk, and releasing it is the job's business, not a clock's.
///
/// Confirmation is not a message of its own. It happens when the download is
/// actually started, in the same channel call that starts it, so it cannot
/// fail on its own: if that call does not arrive, no download is running and
/// letting the claim expire is the right outcome rather than a hazard.
///
/// ## The grace is not trusted on its own
///
/// Expiry decides only that a claim *may* be taken over, never that doing so
/// is safe — this object cannot see the job records, so it cannot know whether
/// the previous claimant persisted something. So every grant that displaced a
/// claim says so, and the caller checks the shared record before acting on it.
/// A claim that expired while its job was alive and persisted therefore costs
/// one verification, not a duplicate download.
///
/// That is what keeps all four invariants at once: two legitimate starters can
/// never both be granted, since one of them is refused while the other's claim
/// is fresh; an abandoned claim becomes startable again; and a persisted
/// owner is never *effectively* stolen, because a displacing grant is verified
/// against the record that owner wrote.
///
/// No Android dependency and an injectable clock, so every one of those rules
/// is directly testable.
internal object SelectionClaims {

    /// How long a claim is honoured before its job has been persisted.
    ///
    /// Confirmation follows registration immediately, so in practice a claim
    /// is pending for a few milliseconds. This is the allowance for a slow
    /// first write, not an expected duration.
    const val PENDING_GRACE_MS = 30_000L

    /// Enough for every download a user can plausibly have in flight or
    /// paused at once, and bounded so a long session cannot grow it.
    const val MAX_CLAIMS = 64

    private class Claim(
        val downloadId: String,
        val claimedAtMs: Long,
        val confirmed: Boolean,
    )

    private val claims = linkedMapOf<String, Claim>()

    /// What came of asking for a claim.
    ///
    /// [owner] is set when the claim was refused, and names the download that
    /// holds the selection. [displaced] is set when the claim was *granted* by
    /// taking over an expired pending claim, and names the claimant that was
    /// displaced — the caller must check the shared record before relying on
    /// such a grant, because this object cannot tell whether that claimant
    /// persisted a job before it went quiet.
    class Outcome(val owner: String?, val displaced: String?) {
        val granted: Boolean get() = owner == null
    }

    /// Claims [selectionKey] for [downloadId], or reports who already has it.
    ///
    /// Granted when [Outcome.owner] is null — including when [downloadId]
    /// already held the claim, so asking twice is harmless and never
    /// downgrades a confirmed claim back to pending.
    ///
    /// [confirmed] claims outright, for a caller re-asserting the claim of a
    /// job it has just read from the shared record: that job exists, so its
    /// ownership is not provisional and no clock should be able to take it.
    fun claim(
        selectionKey: String,
        downloadId: String,
        nowMs: Long,
        confirmed: Boolean = false,
    ): Outcome =
        synchronized(claims) {
            val held = claims[selectionKey]
            var displaced: String? = null

            // A confirmed claim is an assertion, not a request: the caller has
            // read the shared record and knows this download owns the
            // selection. It therefore takes the claim outright — including
            // back off a claimant that has just been granted it by takeover,
            // which is exactly how a wrongly lapsed claim is restored. It can
            // only ever hand ownership to the id the record names, so it
            // cannot be used to steal one.
            if (confirmed && held != null && held.downloadId != downloadId) {
                displaced = held.downloadId
            } else if (held != null && held.downloadId != downloadId) {
                val abandoned = !held.confirmed &&
                    nowMs - held.claimedAtMs >= PENDING_GRACE_MS
                // A fresh pending claim is honoured: that is the window in
                // which two simultaneous starters are kept apart. Only one
                // that has had its chance is taken over — and even then the
                // caller is told, so it can check whether that claimant left a
                // job behind.
                if (!abandoned) return@synchronized Outcome(held.downloadId, null)
                displaced = held.downloadId
            }

            val keepsConfirmation = held != null &&
                held.downloadId == downloadId &&
                held.confirmed

            claims[selectionKey] = Claim(
                downloadId = downloadId,
                // A re-claim by the owner does not restart its grace; only a
                // genuinely new claim gets a fresh window.
                claimedAtMs = if (held?.downloadId == downloadId) {
                    held.claimedAtMs
                } else {
                    nowMs
                },
                confirmed = confirmed || keepsConfirmation,
            )

            while (claims.size > MAX_CLAIMS) {
                val oldest = claims.keys.firstOrNull() ?: break
                claims.remove(oldest)
            }

            Outcome(null, displaced)
        }

    /// Records that this download has actually started, so its claim is no
    /// longer provisional and no clock can take it away. Called from the
    /// channel call that starts the download, so there is no separate message
    /// that could fail by itself. Idempotent, and a no-op for an id that holds
    /// nothing.
    fun confirm(downloadId: String) {
        synchronized(claims) {
            for ((key, held) in claims.entries.map { it.key to it.value }) {
                if (held.downloadId != downloadId || held.confirmed) continue
                claims[key] = Claim(held.downloadId, held.claimedAtMs, confirmed = true)
            }
        }
    }

    /// Gives up whatever selection [downloadId] claimed. Idempotent.
    fun release(downloadId: String) {
        synchronized(claims) {
            val keys = claims.filterValues { it.downloadId == downloadId }.keys.toList()
            for (key in keys) claims.remove(key)
        }
    }

    /// The selection [downloadId] holds, if any.
    ///
    /// Recorded with a download's saved request, so a background Continue can
    /// re-establish *this* claim after a restart rather than make a second
    /// one.
    fun keyOf(downloadId: String): String? = synchronized(claims) {
        claims.entries.firstOrNull { it.value.downloadId == downloadId }?.key
    }

    /// Whether [downloadId]'s claim has been confirmed. Diagnostics and tests.
    fun isConfirmed(downloadId: String): Boolean = synchronized(claims) {
        claims.values.any { it.downloadId == downloadId && it.confirmed }
    }

    internal fun clearForTesting() {
        synchronized(claims) { claims.clear() }
    }
}
