package com.example.fetchy.download

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/// The orphan decision, stated as the cases that must and must not delete.
///
/// Every test here is about *not* deleting something, except the one case the
/// sweep exists for.
class WorkspaceJanitorTest {

    private val now = 1_759_600_000_000L
    private val old = now - WorkspaceJanitor.FRESHNESS_GRACE_MS - 1_000L

    private fun isOrphan(
        name: String,
        known: Set<String> = emptySet(),
        active: Set<String> = emptySet(),
        modified: Long = old,
    ): Boolean = WorkspaceJanitor.isOrphan(
        directoryName = name,
        knownJobIds = known,
        activeJobIds = active,
        lastModifiedAtMs = modified,
        nowMs = now,
    )

    @Test
    fun `a workspace no job claims is reclaimed`() {
        assertTrue(isOrphan("dl_1759000000000000"))
    }

    @Test
    fun `a workspace whose job still exists is kept`() {
        // The state of that job is deliberately not part of the decision:
        // active, failed, interrupted or finished, the record is enough.
        assertTrue(
            "a persisted job must always keep its partial",
            !isOrphan("dl_1759000000000000", known = setOf("dl_1759000000000000")),
        )
    }

    @Test
    fun `a running download is kept even with no record in hand`() {
        assertFalse(
            isOrphan("dl_1759000000000000", active = setOf("dl_1759000000000000")),
        )
    }

    @Test
    fun `a recently touched workspace is kept`() {
        // The fallback for a state that cannot be established: a job being
        // written by the other Flutter engine right now.
        assertFalse(isOrphan("dl_1759000000000000", modified = now - 1_000L))
        assertFalse(
            isOrphan(
                "dl_1759000000000000",
                modified = now - WorkspaceJanitor.FRESHNESS_GRACE_MS + 1L,
            ),
        )
    }

    @Test
    fun `an unreadable timestamp is kept`() {
        assertFalse(isOrphan("dl_1759000000000000", modified = 0L))
        assertFalse(isOrphan("dl_1759000000000000", modified = -1L))
    }

    @Test
    fun `a clock that moved backwards does not make a workspace deletable`() {
        assertFalse(isOrphan("dl_1759000000000000", modified = now + 60_000L))
    }

    @Test
    fun `nothing outside Fetchy's own id shape is ever touched`() {
        for (name in listOf(
            "",
            "job",
            "downloads",
            "dl_",
            "dl_abc",
            "dl_17590000000_00000",
            "DL_1759000000000000",
            "dl_1759000000000000.part",
            "..",
            ".",
            "dl_1759000000000000 ",
            " dl_1759000000000000",
            "video.mp4",
            "reused_info",
            "dl_17590000000000000000000000000000",
        )) {
            assertFalse("must not touch '$name'", isOrphan(name))
        }
    }

    @Test
    fun `the id shape accepts the ids Fetchy actually mints`() {
        // dl_<microsecondsSinceEpoch>, which is what newDownloadId produces.
        assertTrue(isOrphan("dl_1"))
        assertTrue(isOrphan("dl_1759600000000000"))
    }
}
