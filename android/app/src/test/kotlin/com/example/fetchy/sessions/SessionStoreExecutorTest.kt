package com.example.fetchy.sessions

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/// The session store's single, process-wide thread.
class SessionStoreExecutorTest {

    private fun storeThreads(): List<Thread> =
        Thread.getAllStackTraces().keys.filter { it.name == SessionStoreExecutor.THREAD_NAME }

    private fun drain() {
        val done = CountDownLatch(1)
        SessionStoreExecutor.executor.execute { done.countDown() }
        assertTrue(done.await(5, TimeUnit.SECONDS))
    }

    /// The regression: every share-panel open built a handler with its own
    /// executor, and each left a thread behind.
    @Test
    fun `any number of handlers share one thread`() {
        // As many "handlers" as a long session of shares would build, each
        // queuing work the way a handler's init does.
        repeat(50) { SessionStoreExecutor.executor.execute { } }
        drain()

        assertEquals(1, storeThreads().size)
    }

    @Test
    fun `operations run in the order they were asked for, whoever asked`() {
        val order = Collections.synchronizedList(mutableListOf<Int>())
        // Interleaved submissions, as from the main app and the share panel.
        for (i in 0 until 200) {
            SessionStoreExecutor.executor.execute { order += i }
        }
        drain()

        assertEquals((0 until 200).toList(), order)
    }

    @Test
    fun `the thread never keeps the process alive`() {
        drain()
        assertTrue(storeThreads().all { it.isDaemon })
    }
}
