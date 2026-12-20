// android/app/src/main/kotlin/com/example/fetchy/sessions/SessionStoreExecutor.kt
package com.example.fetchy.sessions

import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/// The one thread every session-store operation runs on, for the whole
/// process.
///
/// Process-scoped rather than owned by a [SessionsChannelHandler]: a handler
/// is built for every Flutter engine, and the share panel builds a new one
/// each time it opens, so a per-handler executor left one idle thread behind
/// per share. Shared, it also keeps every store operation in order across
/// the main app and the share panel alike — reads, imports and removals from
/// either never interleave.
///
/// A daemon thread, so it never keeps the process alive; it is never shut
/// down, like the engine's own executors.
internal object SessionStoreExecutor {

    const val THREAD_NAME = "fetchy-session-store"

    val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, THREAD_NAME).apply { isDaemon = true }
    }
}
