package com.example.fetchy.engine

import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class EngineUpdateGateTest {

    @Test
    fun `an update runs when nothing is downloading`() {
        val gate = EngineUpdateGate()
        val outcome = gate.tryUpdate(downloadsPending = { false }) { "updated" }

        assertTrue(outcome is EngineUpdateGate.Outcome.Ran)
        assertEquals("updated", (outcome as EngineUpdateGate.Outcome.Ran).value)
    }

    @Test
    fun `an update is refused while the registry reports downloads`() {
        val gate = EngineUpdateGate()
        var ran = false
        val outcome = gate.tryUpdate(downloadsPending = { true }) { ran = true }

        assertTrue(outcome is EngineUpdateGate.Outcome.DeferredForDownloads)
        assertFalse("nothing may be touched", ran)
    }

    /// The race a plain check cannot close: a download already running holds
    /// the gate, whatever the registry says at that instant.
    @Test
    fun `an update is refused while a download is running`() {
        val gate = EngineUpdateGate()
        val downloading = CountDownLatch(1)
        val finish = CountDownLatch(1)

        val download = Thread {
            gate.whileDownloading {
                downloading.countDown()
                finish.await(5, TimeUnit.SECONDS)
            }
        }.apply { start() }
        assertTrue(downloading.await(5, TimeUnit.SECONDS))

        var ran = false
        val outcome = gate.tryUpdate(downloadsPending = { false }) { ran = true }

        assertTrue(outcome is EngineUpdateGate.Outcome.DeferredForDownloads)
        assertFalse(ran)

        finish.countDown()
        download.join(5_000)
    }

    @Test
    fun `a download starting during an update waits for it, then runs`() {
        val gate = EngineUpdateGate()
        val updating = CountDownLatch(1)
        val releaseUpdate = CountDownLatch(1)
        val downloadRan = AtomicBoolean(false)
        val updateFinishedFirst = AtomicBoolean(false)

        val update = Thread {
            gate.tryUpdate(downloadsPending = { false }) {
                updating.countDown()
                releaseUpdate.await(5, TimeUnit.SECONDS)
                updateFinishedFirst.set(true)
            }
        }.apply { start() }
        assertTrue(updating.await(5, TimeUnit.SECONDS))

        val download = Thread {
            gate.whileDownloading {
                // Deferred, not refused: it runs, but only after the update.
                assertTrue("a download must never overlap an update", updateFinishedFirst.get())
                downloadRan.set(true)
            }
        }.apply { start() }

        Thread.sleep(100)
        assertFalse("the download must still be waiting", downloadRan.get())

        releaseUpdate.countDown()
        update.join(5_000)
        download.join(5_000)
        assertTrue(downloadRan.get())
    }

    @Test
    fun `downloads run alongside each other`() {
        val gate = EngineUpdateGate()
        val both = CountDownLatch(2)
        val threads = (1..2).map {
            Thread {
                gate.whileDownloading {
                    both.countDown()
                    both.await(5, TimeUnit.SECONDS)
                }
            }.apply { start() }
        }
        assertTrue("two downloads must hold the gate at once", both.await(5, TimeUnit.SECONDS))
        threads.forEach { it.join(5_000) }
    }

    @Test
    fun `pending downloads are checked again once the gate is held`() {
        val gate = EngineUpdateGate()
        var checks = 0
        // Free at the first check, a download accepted by the second.
        val outcome = gate.tryUpdate(downloadsPending = { ++checks >= 2 }) { "updated" }

        assertTrue(outcome is EngineUpdateGate.Outcome.DeferredForDownloads)
        assertEquals(2, checks)
    }
}

class EngineVersionCheckTest {

    private val check = EngineVersionCheck
    private val upToDate = EngineVersionCheck.STATUS_UP_TO_DATE
    private val done = EngineVersionCheck.STATUS_DONE

    @Test
    fun `up to date only when the running engine is the recorded one`() {
        assertEquals(
            EngineVersionCheck.Verdict.UP_TO_DATE,
            check.decide(upToDate, running = "2026.08.19", recorded = "2026.08.19"),
        )
    }

    /// The false positive this exists for: the record matches upstream, but
    /// the engine running is the old bundled one.
    @Test
    fun `a record that matches upstream is not enough`() {
        assertEquals(
            EngineVersionCheck.Verdict.INCONSISTENT,
            check.decide(upToDate, running = "2025.11.12", recorded = "2026.08.19"),
        )
    }

    @Test
    fun `an update counts only when the new engine is the one running`() {
        assertEquals(
            EngineVersionCheck.Verdict.UPDATED,
            check.decide(done, running = "2026.08.19", recorded = "2026.08.19"),
        )
        assertEquals(
            "an update that did not take effect is not an update",
            EngineVersionCheck.Verdict.INCONSISTENT,
            check.decide(done, running = "2025.11.12", recorded = "2026.08.19"),
        )
    }

    @Test
    fun `an unknown running version is never up to date`() {
        for (running in listOf(null, "", "   ")) {
            assertEquals(
                EngineVersionCheck.Verdict.UNVERIFIED,
                check.decide(upToDate, running = running, recorded = "2026.08.19"),
            )
        }
    }

    @Test
    fun `an unknown status is never up to date`() {
        for (status in listOf(null, "", "FAILED", "SOMETHING_NEW")) {
            assertEquals(
                EngineVersionCheck.Verdict.UNVERIFIED,
                check.decide(status, running = "2026.08.19", recorded = "2026.08.19"),
            )
        }
    }

    @Test
    fun `no record at all is never mistaken for a match`() {
        assertEquals(
            EngineVersionCheck.Verdict.INCONSISTENT,
            check.decide(upToDate, running = "2026.08.19", recorded = null),
        )
    }

    @Test
    fun `a record is trusted only when it describes the installed binary`() {
        assertTrue(check.recordIsTrustworthy("2026.08.19", installed = "2026.08.19"))
        assertFalse(
            "restored record, bundled binary",
            check.recordIsTrustworthy("2026.08.19", installed = "2025.11.12"),
        )
        assertFalse(
            "a record with nothing readable to vouch for",
            check.recordIsTrustworthy("2026.08.19", installed = null),
        )
        assertTrue(
            "no record already forces a download, so there is nothing to clear",
            check.recordIsTrustworthy(null, installed = "2025.11.12"),
        )
    }
}

class ZipappVersionTest {

    @get:Rule
    val temp = TemporaryFolder()

    private fun zip(vararg entries: Pair<String, String>): ByteArray {
        val bytes = ByteArrayOutputStream()
        ZipOutputStream(bytes).use { zip ->
            for ((name, text) in entries) {
                zip.putNextEntry(ZipEntry(name))
                zip.write(text.toByteArray())
                zip.closeEntry()
            }
        }
        return bytes.toByteArray()
    }

    private fun file(bytes: ByteArray): File =
        temp.newFile().apply { writeBytes(bytes) }

    private val versionPy = "# Autogenerated by devscripts/update-version.py\n\n" +
        "__version__ = '2026.08.19'\n\nRELEASE_GIT_HEAD = 'abc'\n"

    @Test
    fun `the version is read from inside the zipapp`() {
        val app = file(
            "#!/usr/bin/env python3\n".toByteArray() +
                zip("__main__.py" to "", "yt_dlp/version.py" to versionPy)
        )
        assertEquals("2026.08.19", ZipappVersion.read(app))
    }

    @Test
    fun `a plain zip without an interpreter line is read too`() {
        assertEquals("2026.08.19", ZipappVersion.read(file(zip("yt_dlp/version.py" to versionPy))))
    }

    @Test
    fun `anything that is not a readable yt-dlp gives no version, never a guess`() {
        assertNull("missing", ZipappVersion.read(File(temp.root, "absent")))
        assertNull("not an archive", ZipappVersion.read(file("not a zip".toByteArray())))
        assertNull("no version file", ZipappVersion.read(file(zip("__main__.py" to ""))))
        assertNull(
            "no version line",
            ZipappVersion.read(file(zip("yt_dlp/version.py" to "RELEASE_GIT_HEAD = 'x'\n"))),
        )
        val whole = zip("yt_dlp/version.py" to versionPy)
        assertNull("truncated", ZipappVersion.read(file(whole.copyOf(whole.size / 2))))
    }
}
