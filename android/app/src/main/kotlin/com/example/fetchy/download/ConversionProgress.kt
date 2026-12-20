package com.example.fetchy.download

import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/// How far an audio conversion (MP3) has got.
///
/// yt-dlp runs FFmpeg for the conversion and reports nothing until it is
/// done. The converted file, though, grows steadily as FFmpeg writes it, at a
/// constant bitrate whose final size is known in advance — so its size on disk
/// is the progress. Never reports 100 itself: only the conversion finishing
/// does that.
internal object ConversionProgress {

    /// Percent done, 0–99, or null when the final size is not known.
    fun percentOf(writtenBytes: Long, expectedBytes: Long?): Int? {
        if (expectedBytes == null || expectedBytes <= 0) return null
        return (writtenBytes.coerceAtLeast(0) * 100 / expectedBytes).toInt().coerceIn(0, 99)
    }

    /// Watches [file] while FFmpeg writes it, calling [report] whenever the
    /// percentage changes — and once at the start, so the converting phase
    /// shows at once. [stop] ends it; it also ends on its own after a day.
    class Watch(
        private val file: File,
        private val expectedBytes: Long?,
        private val report: (Int?) -> Unit,
    ) {
        private val stopped = AtomicBoolean(false)

        fun start(): Watch {
            report(percentOf(0, expectedBytes))
            if (expectedBytes == null) return this
            Thread({
                var last = 0
                val giveUpAt = System.currentTimeMillis() + MAX_WATCH_MS
                while (!stopped.get() && System.currentTimeMillis() < giveUpAt) {
                    try {
                        Thread.sleep(INTERVAL_MS)
                    } catch (_: InterruptedException) {
                        return@Thread
                    }
                    if (stopped.get()) return@Thread
                    val percent = percentOf(file.length(), expectedBytes) ?: continue
                    if (percent != last) {
                        last = percent
                        report(percent)
                    }
                }
            }, "fetchy-conversion-progress").apply { isDaemon = true }.start()
            return this
        }

        fun stop() {
            stopped.set(true)
        }
    }

    private const val INTERVAL_MS = 500L
    private const val MAX_WATCH_MS = 24 * 60 * 60 * 1000L
}
