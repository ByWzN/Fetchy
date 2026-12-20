// android/app/src/main/kotlin/com/example/fetchy/download/PostprocessDiagnostics.kt
package com.example.fetchy.download

import android.app.ActivityManager
import android.app.usage.UsageStatsManager
import android.content.Context
import android.os.Build
import android.os.Process
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import com.example.fetchy.DownloadPostProcessor
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/// TEMPORARY diagnostics for "ERROR: Postprocessing: Conversion failed!".
///
/// Why this exists: that message is not the reason a download failed.
/// "Conversion failed!" is simply the *last line* FFmpeg prints whenever it
/// exits with an error after starting, and yt-dlp — outside --verbose —
/// reports only that last line and throws away every line above it, which is
/// where the actual reason ("Could not write header…", "Malformed AAC
/// bitstream…", "No space left on device", …) was. Nothing in the app can
/// currently tell a container/codec problem from an I/O problem from a
/// process-state problem.
///
/// So when a download fails in post-processing, this records — to logcat
/// only, tag [TAG] — exactly the evidence that distinguishes those:
///
///  - process state at the moment of failure: importance, whether the
///    download foreground service was really in the foreground, how many
///    Flutter engines were attached, standby bucket, process age;
///  - which yt-dlp post-processor was running (the last `[Merger]` /
///    `[Fixup…]` / `[EmbedSubtitle]` line it printed);
///  - free space and every file left in the job workspace, with sizes;
///  - what FFmpeg itself sees in each of those files (container, streams);
///  - for a merge, FFmpeg's *full* error, by re-running the same stream-copy
///    merge bounded to the first few seconds into a scratch file that is
///    deleted immediately afterwards.
///
/// It changes nothing about the download: it runs on its own thread after the
/// failure has already been decided, never alters the job's outcome, and
/// never touches the network. It logs file names (media titles, which the
/// existing yt-dlp logging already prints) and FFmpeg's stream descriptions —
/// never cookies, headers, tokens, or session data, none of which exist in
/// the workspace or in FFmpeg's output.
///
/// Remove once the manual runs have identified the cause. Flip [ENABLED] to
/// false to silence it entirely.
object PostprocessDiagnostics {

    const val ENABLED = true

    private const val TAG = "FetchyPostprocDiag"

    private const val MERGE_REPRO_SECONDS = "8"
    private const val FFMPEG_TIMEOUT_SECONDS = 45L
    private const val MAX_TAIL_LINES = 25

    private const val SCRATCH_PREFIX = "fetchy_diag_"

    /// yt-dlp's own post-processor prefixes, as printed on stdout just before
    /// each one runs.
    private val STAGE_REGEX = Regex(
        """^\[(Merger|Fixup\w*|EmbedSubtitle|ExtractAudio|VideoConvertor|VideoRemuxer|""" +
            """Metadata|EmbedThumbnail|ThumbnailsConvertor|ModifyChapters|SplitChapters|""" +
            """SponsorBlock|ConcatPlaylist|MoveFiles)\]"""
    )

    /// "Title.f137.mp4" — a single requested stream before merging.
    private val INTERMEDIATE_REGEX = Regex("""\.f([\w-]+)\.(\w+)$""")

    private val executor: ExecutorService by lazy {
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "fetchy-postproc-diag").apply { isDaemon = true }
        }
    }

    fun isStageLine(line: String): Boolean = STAGE_REGEX.containsMatchIn(line.trim())

    fun looksLikePostprocessingFailure(message: String?): Boolean {
        val text = message?.lowercase() ?: return false
        return text.contains("postprocessing") || text.contains("conversion failed")
    }

    /// One line of process state, for comparing a cold share-started download
    /// against a warm in-app one even when both succeed.
    fun logProcessState(context: Context, phase: String, downloadId: String) {
        if (!ENABLED) return
        Log.i(TAG, "[$downloadId] $phase | ${processState(context)}")
    }

    /// Queues a capture when [rawError] is a post-processing failure. Returns
    /// immediately; the caller goes on to report the failure as it always has.
    fun captureIfPostprocessing(
        context: Context,
        downloadId: String,
        workspace: File,
        formatId: String,
        lastStageLine: String?,
        mergedDestination: String?,
        rawError: String?,
    ) {
        if (!ENABLED || !looksLikePostprocessingFailure(rawError)) return

        // The bounded, file-redirected FFmpeg runs below need API 26. Below
        // that, nothing is captured rather than risking a crash in code whose
        // only job is to observe.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            Log.w(TAG, "[$downloadId] post-processing failure; diagnostics need API 26+")
            return
        }

        // Snapshotted now, on the failing thread: process state a moment
        // later on another thread is not the state the failure happened in.
        val stateAtFailure = processState(context)

        executor.execute {
            try {
                capture(
                    context,
                    downloadId,
                    workspace,
                    formatId,
                    lastStageLine,
                    mergedDestination,
                    rawError,
                    stateAtFailure,
                )
            } catch (throwable: Throwable) {
                Log.w(TAG, "[$downloadId] diagnostics themselves failed", throwable)
            }
        }
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun capture(
        context: Context,
        downloadId: String,
        workspace: File,
        formatId: String,
        lastStageLine: String?,
        mergedDestination: String?,
        rawError: String?,
        stateAtFailure: String,
    ) {
        val id = "[$downloadId]"
        Log.w(TAG, "$id ===== post-processing failure =====")
        Log.w(TAG, "$id process at failure | $stateAtFailure")
        Log.w(TAG, "$id failing stage | ${lastStageLine ?: "(no post-processor line seen)"}")
        Log.w(TAG, "$id format expression | $formatId")
        Log.w(TAG, "$id merge target | ${mergedDestination?.let { File(it).name } ?: "(none)"}")
        rawError?.lineSequence()?.filter { it.isNotBlank() }?.toList()?.takeLast(6)?.forEach {
            Log.w(TAG, "$id yt-dlp stderr | $it")
        }

        if (!workspace.isDirectory) {
            Log.w(TAG, "$id workspace missing: ${workspace.absolutePath}")
            return
        }

        Log.w(
            TAG,
            "$id workspace | ${workspace.absolutePath} | usable=${workspace.usableSpace / (1024 * 1024)}MB",
        )

        val files = workspace.listFiles()
            ?.filter { it.isFile && !it.name.startsWith(SCRATCH_PREFIX) }
            ?.sortedBy { it.name }
            .orEmpty()

        if (files.isEmpty()) Log.w(TAG, "$id workspace is empty")
        files.forEach { Log.w(TAG, "$id file | ${it.name} | ${it.length()} bytes") }

        val ffmpeg = DownloadPostProcessor.resolveFfmpegExecutable(context)
        if (ffmpeg == null) {
            Log.w(TAG, "$id ffmpeg executable NOT FOUND in nativeLibraryDir")
            return
        }

        // What FFmpeg sees in each file. `-i` alone exits non-zero by design
        // ("At least one output file must be specified"), so only the
        // descriptive lines are kept.
        files
            .filterNot { it.name.endsWith(".ytdl") || it.name.endsWith(".part") }
            .forEach { file ->
                val output = runFfmpeg(context, ffmpeg, workspace, listOf("-hide_banner", "-nostdin", "-i", "file:${file.absolutePath}"))
                output.lines
                    .filter { line ->
                        val t = line.trim()
                        t.startsWith("Input #") || t.startsWith("Duration:") ||
                            t.startsWith("Stream #") || t.contains("Invalid", ignoreCase = true) ||
                            t.contains("error", ignoreCase = true)
                    }
                    .take(12)
                    .forEach { Log.w(TAG, "$id probe ${file.name} | ${it.trim()}") }
            }

        if (lastStageLine?.trim()?.startsWith("[Merger]") == true) {
            reproduceMerge(context, ffmpeg, id, workspace, files, formatId, mergedDestination)
        } else {
            Log.w(TAG, "$id no merge reproduction: failing stage was not [Merger]")
        }

        Log.w(TAG, "$id ===== end of diagnostics =====")
    }

    /// Re-runs the stream-copy merge yt-dlp was performing, limited to the
    /// first few seconds, and logs FFmpeg's complete error output — the part
    /// yt-dlp discarded.
    @RequiresApi(Build.VERSION_CODES.O)
    private fun reproduceMerge(
        context: Context,
        ffmpeg: File,
        id: String,
        workspace: File,
        files: List<File>,
        formatId: String,
        mergedDestination: String?,
    ) {
        val intermediates = files.filter { INTERMEDIATE_REGEX.containsMatchIn(it.name) }
        if (intermediates.size < 2) {
            Log.w(TAG, "$id no merge reproduction: ${intermediates.size} intermediate stream file(s) present")
            return
        }

        // The video stream is the one whose format id leads the expression
        // ("137+bestaudio/best" -> 137); yt-dlp passes it as input #0.
        val videoId = formatId.substringBefore('+').substringBefore('/').trim()
        val video = intermediates.firstOrNull { INTERMEDIATE_REGEX.find(it.name)?.groupValues?.get(1) == videoId }
            ?: intermediates.first()
        val audio = intermediates.first { it != video }

        val extension = mergedDestination?.substringAfterLast('.', "")?.takeIf { it.isNotEmpty() } ?: "mkv"
        val scratch = File(workspace, "${SCRATCH_PREFIX}merge.$extension")

        val args = mutableListOf(
            "-y", "-hide_banner", "-nostdin",
            "-i", "file:${video.absolutePath}",
            "-i", "file:${audio.absolutePath}",
            "-c", "copy",
            "-map", "0:v:0",
            "-map", "1:a:0",
        )
        if (extension in setOf("mp4", "m4a", "mov")) {
            args += listOf("-movflags", "+faststart")
        }
        args += listOf("-t", MERGE_REPRO_SECONDS, "file:${scratch.absolutePath}")

        Log.w(TAG, "$id merge repro | video=${video.name} audio=${audio.name} -> .$extension (first ${MERGE_REPRO_SECONDS}s)")

        val output = runFfmpeg(context, ffmpeg, workspace, args)
        Log.w(TAG, "$id merge repro exit=${output.exitCode} timedOut=${output.timedOut}")
        output.lines.filter { it.isNotBlank() }.takeLast(MAX_TAIL_LINES).forEach {
            Log.w(TAG, "$id merge repro | $it")
        }

        scratch.delete()
    }

    private class FfmpegOutput(val exitCode: Int?, val timedOut: Boolean, val lines: List<String>)

    /// Output goes to a file rather than a pipe, so a chatty FFmpeg can never
    /// block on a full pipe buffer while this waits for it.
    @RequiresApi(Build.VERSION_CODES.O)
    private fun runFfmpeg(context: Context, ffmpeg: File, workspace: File, args: List<String>): FfmpegOutput {
        val log = File(workspace, "${SCRATCH_PREFIX}ffmpeg_${System.nanoTime()}.log")
        return try {
            val builder = ProcessBuilder(listOf(ffmpeg.absolutePath) + args)
                .redirectErrorStream(true)
                .redirectOutput(log)
            // Same library path and temp dir the existing post-processor, and
            // yt-dlp's own FFmpeg invocation, already run with.
            builder.environment()["LD_LIBRARY_PATH"] = DownloadPostProcessor.ffmpegLibraryPath(context)
            builder.environment()["TMPDIR"] = context.cacheDir.absolutePath

            val process = builder.start()
            val finished = process.waitFor(FFMPEG_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            if (!finished) process.destroyForcibly()

            FfmpegOutput(
                exitCode = if (finished) process.exitValue() else null,
                timedOut = !finished,
                lines = if (log.exists()) log.readLines() else emptyList(),
            )
        } catch (throwable: Throwable) {
            FfmpegOutput(null, false, listOf("could not run ffmpeg: ${throwable::class.simpleName}: ${throwable.message}"))
        } finally {
            log.delete()
        }
    }

    private fun processState(context: Context): String {
        val importance = try {
            ActivityManager.RunningAppProcessInfo()
                .also { ActivityManager.getMyMemoryState(it) }
                .importance
                .let(::importanceName)
        } catch (throwable: Throwable) {
            "unknown"
        }

        val bucket = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                (context.getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager)
                    ?.appStandbyBucket
                    ?.toString()
                    ?: "unknown"
            } catch (throwable: Throwable) {
                "unknown"
            }
        } else {
            "n/a"
        }

        val ageMs = SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()

        return "pid=${Process.myPid()} processAgeMs=$ageMs importance=$importance " +
            "serviceForeground=${DownloadService.isForeground} attachedEngines=${DownloadRegistry.sinkCount()} " +
            "liveJobs=${DownloadRegistry.activeCount()} standbyBucket=$bucket"
    }

    private fun importanceName(value: Int): String = when (value) {
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND -> "FOREGROUND($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE -> "FOREGROUND_SERVICE($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE -> "VISIBLE($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_PERCEPTIBLE -> "PERCEPTIBLE($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_SERVICE -> "SERVICE($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_CACHED -> "CACHED($value)"
        ActivityManager.RunningAppProcessInfo.IMPORTANCE_GONE -> "GONE($value)"
        else -> "OTHER($value)"
    }
}
