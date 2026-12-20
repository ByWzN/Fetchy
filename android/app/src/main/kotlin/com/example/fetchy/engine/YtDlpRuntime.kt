// android/app/src/main/kotlin/com/example/fetchy/engine/YtDlpRuntime.kt
package com.example.fetchy.engine

import android.content.Context
import android.util.Log
import com.yausername.youtubedl_android.YoutubeDL
import java.io.File
import java.io.InputStream
import java.util.zip.ZipInputStream

/// Runs the bundled yt-dlp from an unpacked directory instead of its zipapp.
///
/// ## Why
///
/// youtubedl-android executes `libpython.so <zipapp>` for every extraction and
/// every download. Python cannot cache bytecode inside a zip, so each launch
/// re-reads and re-compiles yt-dlp's modules out of the archive. Measured on
/// device with this project's own engine:
///
///   startup alone (`--version`, no network): zipapp ~1.6-1.9 s, unpacked ~0.42 s
///   real YouTube extraction:                 zipapp 6345 ms, unpacked 4429 ms
///
/// Same yt-dlp, same arguments, same 53 formats — about 1.9 s saved on every
/// invocation, extraction and download alike. Python runs a directory
/// containing `__main__.py` exactly as it runs a zipapp, so nothing about how
/// yt-dlp is invoked changes.
///
/// ## What this deliberately does not touch
///
/// The wrapper's own artifact at `youtubedl-android/yt-dlp/yt-dlp` is left
/// exactly as the library and its updater manage it. The updater wipes that
/// whole directory and writes a fresh zipapp file into it
/// (`deleteDirectory` -> `mkdirs` -> `copyFile`, confirmed in 0.18.1's
/// bytecode), so it must keep finding a regular file there. The unpacked copy
/// lives in a *sibling* directory the updater never looks at, and the
/// installed version stays the library's to decide.
///
/// ## Staleness and atomicity
///
/// The unpacked directory is named after a stamp of the installed version plus
/// the zipapp's size and timestamp. A yt-dlp update therefore produces a new
/// directory rather than mutating the one in use — a download already running
/// keeps executing the directory it started with. Unpacking happens into a
/// `.building` directory that is renamed into place only when complete, so a
/// half-unpacked runtime can never be executed.
///
/// Every failure path falls back to the zipapp: slower, but exactly today's
/// behaviour.
object YtDlpRuntime {

    private const val TAG = "FetchyYtDlpRuntime"

    private const val BASE_DIR = "youtubedl-android"
    private const val UNPACKED_DIR = "yt-dlp-unpacked"
    private const val ZIPAPP_DIR = "yt-dlp"
    private const val ZIPAPP_NAME = "yt-dlp"
    private const val BUILDING_SUFFIX = ".building"

    /// The directory currently being executed, or null while the zipapp is in
    /// use. Diagnostics only.
    @Volatile
    private var active: File? = null

    /// The yt-dlp zipapp the library installed and runs (or unpacks from).
    fun installedZipapp(context: Context): File =
        File(File(File(context.noBackupFilesDir, BASE_DIR), ZIPAPP_DIR), ZIPAPP_NAME)

    fun activeRuntime(): File? = active

    /// Prepares the unpacked runtime and points the library at it.
    ///
    /// Safe to call repeatedly: it rebuilds only when the installed yt-dlp
    /// changed. Must be called *after* `YoutubeDL.init` (which assigns the
    /// path this overrides) and after any update, since an update replaces the
    /// zipapp the unpacked copy was derived from.
    @Synchronized
    fun install(context: Context) {
        try {
            val base = File(context.noBackupFilesDir, BASE_DIR)
            val zipapp = File(File(base, ZIPAPP_DIR), ZIPAPP_NAME)
            if (!zipapp.isFile) {
                Log.w(
                    TAG,
                    "falling back to the zipapp: nothing to unpack at " +
                        "${zipapp.absolutePath} (exists=${zipapp.exists()})",
                )
                return
            }

            val version = try {
                YoutubeDL.getInstance().version(context)
            } catch (throwable: Throwable) {
                null
            }

            val root = File(base, UNPACKED_DIR)
            // ensureUnpacked logs its own reason on every failure path.
            val runtime = ensureUnpacked(zipapp, root, stampFor(version, zipapp)) ?: return

            if (redirectLibraryTo(runtime)) {
                active = runtime
                Log.i(TAG, "running yt-dlp unpacked: ${runtime.name}")
            } else {
                active = null
                Log.w(
                    TAG,
                    "falling back to the zipapp: could not redirect the engine " +
                        "(field '$FIELD_YTDLP_PATH' not settable in this build)",
                )
            }
        } catch (throwable: Throwable) {
            active = null
            Log.w(TAG, "falling back to the zipapp: unexpected failure", throwable)
        }
    }

    /// Identifies one installed yt-dlp. Size and timestamp are included so an
    /// update is noticed even if the library's stored version string is
    /// missing or unchanged.
    internal fun stampFor(version: String?, zipapp: File): String {
        val raw = "${version ?: "unknown"}|${zipapp.length()}|${zipapp.lastModified()}"
        return "v${raw.hashCode().toUInt().toString(16)}"
    }

    /// The directory for [stamp], unpacking it first if it is not already
    /// there. Returns null when unpacking failed, in which case the caller
    /// keeps using the zipapp.
    internal fun ensureUnpacked(zipapp: File, root: File, stamp: String): File? {
        val target = File(root, stamp)
        if (isUsable(target)) {
            pruneOthers(root, keep = stamp)
            return target
        }

        root.mkdirs()
        val building = File(root, stamp + BUILDING_SUFFIX)
        building.deleteRecursively()

        val extracted = try {
            unzip(zipapp, building)
            true
        } catch (throwable: Throwable) {
            Log.w(TAG, "falling back to the zipapp: extraction failed", throwable)
            false
        }

        if (!extracted) {
            building.deleteRecursively()
            return null
        }

        // Extraction reported success but produced something Python could not
        // run. Logged explicitly: this is the branch that once failed silently.
        if (!isUsable(building)) {
            Log.w(
                TAG,
                "falling back to the zipapp: unpacked runtime is invalid " +
                    "(__main__.py=${File(building, "__main__.py").isFile} " +
                    "yt_dlp/=${File(building, "yt_dlp").isDirectory} " +
                    "entries=${building.list()?.size ?: 0})",
            )
            building.deleteRecursively()
            return null
        }

        // Only a complete runtime is ever visible under its final name.
        if (!building.renameTo(target)) {
            building.deleteRecursively()
            Log.w(TAG, "falling back to the zipapp: could not publish the unpacked runtime")
            return null
        }

        pruneOthers(root, keep = stamp)
        return target
    }

    /// A runtime is usable only with the entry point Python needs and yt-dlp's
    /// own package beside it.
    private fun isUsable(dir: File): Boolean =
        File(dir, "__main__.py").isFile && File(dir, "yt_dlp").isDirectory

    /// Old runtimes are removed only once a new one is in place, and never the
    /// one in use.
    private fun pruneOthers(root: File, keep: String) {
        val current = active
        root.listFiles()?.forEach { entry ->
            if (entry.name == keep) return@forEach
            if (current != null && entry.absolutePath == current.absolutePath) return@forEach
            if (!entry.deleteRecursively()) {
                Log.d(TAG, "could not remove an old runtime: ${entry.name}")
            }
        }
    }

    /// Extracts the archive, starting wherever the zip data actually begins.
    ///
    /// A zipapp is a zip with an interpreter line in front of it
    /// (`#!/usr/bin/env python3` plus a newline, so the ZIP data starts 23
    /// bytes in), and neither standard reader copes with that on Android:
    ///
    ///  * `ZipInputStream` over the whole file scans from offset 0, finds the
    ///    shebang instead of a local file header, and reports an empty
    ///    archive - which produced a runtime with no files at all.
    ///  * `ZipFile` reads the central directory and so tolerates a prefix on
    ///    the desktop JVM, but Android's libcore additionally *validates* that
    ///    offset zero holds a local header and throws "Entry at offset zero
    ///    has invalid LFH signature". Measured on device, not assumed.
    ///
    /// So the prefix is measured and skipped, and entries are read
    /// sequentially from the first real local header. Python's own `zipfile`
    /// sidesteps all of this by only ever reading the central directory.
    private fun unzip(zipapp: File, destination: File) {
        destination.mkdirs()
        val root = destination.canonicalPath
        var written = 0

        zipapp.inputStream().use { raw ->
            skipFully(raw, zipDataOffset(zipapp))

            ZipInputStream(raw.buffered()).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    val out = File(destination, entry.name)

                    // Nothing may escape the destination, whatever the archive
                    // says.
                    if (!out.canonicalPath.startsWith(root + File.separator) &&
                        out.canonicalPath != root
                    ) {
                        throw IllegalStateException("zip entry outside the runtime directory")
                    }

                    if (entry.isDirectory) {
                        out.mkdirs()
                    } else {
                        out.parentFile?.mkdirs()
                        out.outputStream().buffered().use { sink -> zip.copyTo(sink) }
                        written += 1
                    }
                    zip.closeEntry()
                }
            }
        }

        // An archive the reader accepted but took nothing from is not a
        // runtime; say so rather than leaving an empty directory behind.
        if (written == 0) throw IllegalStateException("archive contained no files")
    }

    /// Byte offset of the first local file header, i.e. the length of any
    /// interpreter prefix. Zero for a plain zip.
    internal fun zipDataOffset(zipapp: File): Long {
        val head = ByteArray(PREFIX_SCAN_BYTES)
        val read = zipapp.inputStream().use { it.read(head) }
        if (read < 4) throw IllegalStateException("artifact is too small to be an archive")

        for (i in 0..read - 4) {
            if (head[i] == 0x50.toByte() && head[i + 1] == 0x4B.toByte() &&
                head[i + 2] == 0x03.toByte() && head[i + 3] == 0x04.toByte()
            ) {
                return i.toLong()
            }
        }
        throw IllegalStateException("no zip header in the first $PREFIX_SCAN_BYTES bytes")
    }

    /// `skip` may move less than asked; the archive would then be read from the
    /// wrong place.
    internal fun skipFully(stream: InputStream, count: Long) {
        var remaining = count
        while (remaining > 0) {
            val skipped = stream.skip(remaining)
            if (skipped > 0) {
                remaining -= skipped
            } else {
                if (stream.read() < 0) throw IllegalStateException("archive ended inside its prefix")
                remaining -= 1
            }
        }
    }

    /// Points the library's executable path at [runtime].
    ///
    /// The path is a private static field assigned in `YoutubeDL.init`, with no
    /// public setter — `init_ytdlp(Context, File)` only copies the zipapp and
    /// does not change what is executed. Setting it is therefore the smallest
    /// change that avoids forking the library or re-implementing its process
    /// handling (progress parsing, cancel-by-id, environment). The value is
    /// read back to confirm, and any failure leaves the library untouched, so
    /// the worst case is the current speed.
    private fun redirectLibraryTo(runtime: File): Boolean = try {
        val field = YoutubeDL::class.java.getDeclaredField(FIELD_YTDLP_PATH)
        field.isAccessible = true
        field.set(null, runtime)
        (field.get(null) as? File)?.absolutePath == runtime.absolutePath
    } catch (throwable: Throwable) {
        Log.w(TAG, "engine path is not redirectable in this build", throwable)
        false
    }

    /// Kept in one place: a proguard rule preserves this exact name in release
    /// builds (see proguard-rules.pro), and the unit tests assert the library
    /// still declares it.
    internal const val FIELD_YTDLP_PATH = "ytdlpPath"

    /// How far into the artifact to look for the zip header. A zipapp prefix is
    /// a single interpreter line; this is far more than enough, and bounds the
    /// scan so a non-archive cannot be read end to end.
    private const val PREFIX_SCAN_BYTES = 8192
}
