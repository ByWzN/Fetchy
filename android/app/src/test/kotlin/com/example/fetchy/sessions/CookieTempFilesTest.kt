package com.example.fetchy.sessions

import java.io.File
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/// The plaintext cookie file each yt-dlp run reads.
class CookieTempFilesTest {

    @get:Rule
    val temp = TemporaryFolder()

    private val cookies = "# Netscape HTTP Cookie File\n.example.com\tTRUE\t/\tTRUE\t0\tname\tvalue\n"

    private fun files() = CookieTempFiles(File(temp.root, CookieTempFiles.DIR))

    @Test
    fun `each run gets its own file, with exactly the cookies it was given`() {
        val store = files()
        val a = store.create(cookies)
        val b = store.create(cookies)

        assertFalse("two runs must never share a file", a == b)
        assertEquals(cookies, a.readText())
        assertEquals(cookies, b.readText())
    }

    /// The regression: runs for the same platform shared one path, so one
    /// finishing deleted the file another was about to read.
    @Test
    fun `concurrent runs cannot delete or overwrite each other's files`() {
        val store = files()
        val runs = 16
        val pool = Executors.newFixedThreadPool(runs)
        val ready = CountDownLatch(runs)
        val go = CountDownLatch(1)
        val created = Collections.synchronizedList(mutableListOf<File>())

        repeat(runs) { index ->
            pool.execute {
                ready.countDown()
                go.await()
                created += store.create("$cookies# run $index\n")
            }
        }
        ready.await()
        go.countDown()
        pool.shutdown()
        assertTrue(pool.awaitTermination(10, TimeUnit.SECONDS))

        assertEquals("every run has a distinct file", runs, created.map { it.name }.toSet().size)

        // One run finishing removes its own file and nothing else.
        val finished = created.first()
        store.release(finished)
        assertFalse(finished.exists())
        for (other in created.drop(1)) {
            assertTrue("${other.name} belongs to a run still going", other.exists())
            assertTrue(other.readText().startsWith(cookies))
        }
    }

    @Test
    fun `releasing deletes the file and is safe to repeat`() {
        val store = files()
        val file = store.create(cookies)

        store.release(file)
        store.release(file)
        store.release(null)

        assertFalse(file.exists())
        assertFalse(store.isLive(file))
    }

    @Test
    fun `the sweep removes a dead process's leftovers`() {
        val store = files()
        val dir = File(temp.root, CookieTempFiles.DIR).apply { mkdirs() }
        val leftover = File(dir, "${CookieTempFiles.PREFIX}12345${CookieTempFiles.SUFFIX}")
            .apply { writeText(cookies) }

        assertEquals(1, store.sweep())
        assertFalse(leftover.exists())
    }

    @Test
    fun `the sweep never deletes a file a live run owns`() {
        val store = files()
        val live = store.create(cookies)

        assertEquals(0, store.sweep())
        assertTrue(live.exists())
        assertEquals(cookies, live.readText())
    }

    @Test
    fun `the sweep touches nothing that is not one of its own files`() {
        val store = files()
        val dir = File(temp.root, CookieTempFiles.DIR).apply { mkdirs() }
        val unrelated = File(dir, "notes.txt").apply { writeText("keep me") }

        store.sweep()

        assertTrue(unrelated.exists())
    }

    @Test
    fun `the sweep removes the fixed-path files earlier builds left behind`() {
        val store = files()
        val legacy = File(temp.root, "sessions").apply { mkdirs() }
        val old = File(legacy, "youtube_cookies.txt").apply { writeText(cookies) }
        val other = File(legacy, "readme.txt").apply { writeText("keep") }

        assertEquals(1, store.sweep(listOf(legacy, File(temp.root, "custom_cookies"))))
        assertFalse(old.exists())
        assertTrue("only the exact legacy names are removed", other.exists())
    }
}
