package com.example.fetchy.engine

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/// The automatic update check at warm-up: once a day, and always when the
/// library is running its bundled engine.
class AutoUpdateScheduleTest {

    private val now = 1_800_000_000_000L
    private val hour = 60L * 60 * 1000

    @Test
    fun `never checked is due`() {
        assertTrue(AutoUpdateSchedule.isDue(lastCheckMs = null, nowMs = now, hasRecordedVersion = true))
    }

    @Test
    fun `checked an hour ago is not due`() {
        assertFalse(AutoUpdateSchedule.isDue(lastCheckMs = now - hour, nowMs = now, hasRecordedVersion = true))
    }

    @Test
    fun `checked a day ago is due`() {
        assertTrue(AutoUpdateSchedule.isDue(lastCheckMs = now - 24 * hour, nowMs = now, hasRecordedVersion = true))
    }

    @Test
    fun `no recorded engine version is always due`() {
        // First install, restored backup or a record cleared as untrustworthy:
        // the bundled engine is running and may be months old.
        assertTrue(AutoUpdateSchedule.isDue(lastCheckMs = now - hour, nowMs = now, hasRecordedVersion = false))
    }

    @Test
    fun `a check recorded in the future is due`() {
        // The clock was set backwards; waiting for it to catch up could take
        // arbitrarily long.
        assertTrue(AutoUpdateSchedule.isDue(lastCheckMs = now + hour, nowMs = now, hasRecordedVersion = true))
    }
}
