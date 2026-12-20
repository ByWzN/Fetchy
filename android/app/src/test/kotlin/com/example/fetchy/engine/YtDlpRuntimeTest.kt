package com.example.fetchy.engine

import com.yausername.youtubedl_android.YoutubeDL
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/// The unpacked yt-dlp runtime: identity, atomic publication, pruning, and the
/// one library detail the redirect depends on.
class YtDlpRuntimeTest {

    @get:Rule
    val temp = TemporaryFolder()

    private fun zipapp(vararg entries: String): File {
        val file = temp.newFile("yt-dlp-${entries.hashCode()}")
        ZipOutputStream(file.outputStream()).use { zip ->
            for (name in entries) {
                zip.putNextEntry(ZipEntry(name))
                if (!name.endsWith("/")) zip.write("# yt-dlp\n".toByteArray())
                zip.closeEntry()
            }
        }
        return file
    }

    /// What a real yt-dlp zipapp looks like, as far as this cares: a zip with
    /// an interpreter line in front of it.
    private fun realisticZipapp() = withShebang(
        zipapp("__main__.py", "yt_dlp/", "yt_dlp/__init__.py", "yt_dlp/extractor/youtube.py")
    )

    /// Prepends `#!/usr/bin/env python3` exactly as Python's zipapp module
    /// does, which is how the artifact on the device is actually shaped.
    private fun withShebang(archive: File): File {
        val prefixed = temp.newFile("shebang-" + archive.name)
        prefixed.outputStream().use { out ->
            out.write("#!/usr/bin/env python3\n".toByteArray())
            out.write(archive.readBytes())
        }
        return prefixed
    }

    // ---------------------------------------------------------------- stamp

    @Test
    fun `the stamp identifies one installed yt-dlp`() {
        val app = realisticZipapp()
        val stamp = YtDlpRuntime.stampFor("2026.08.19", app)

        assertEquals("stable for the same artifact", stamp, YtDlpRuntime.stampFor("2026.08.19", app))
        assertNotEquals("a new version rebuilds", stamp, YtDlpRuntime.stampFor("2026.09.01", app))

        // An update that changes the file is noticed even if the stored
        // version string does not change.
        app.writeBytes(app.readBytes() + "extra".toByteArray())
        app.setLastModified(app.lastModified() + 60_000)
        assertNotEquals("a replaced zipapp rebuilds", stamp, YtDlpRuntime.stampFor("2026.08.19", app))

        // Never a path-hostile name.
        assertTrue(stamp.matches(Regex("v[0-9a-f]+")))
    }

    @Test
    fun `a missing version string still produces a usable stamp`() {
        val app = realisticZipapp()
        assertTrue(YtDlpRuntime.stampFor(null, app).startsWith("v"))
    }

    // ------------------------------------------------------------- unpacking

    @Test
    fun `unpacking produces a runtime Python can execute`() {
        val root = temp.newFolder("unpacked")
        val runtime = YtDlpRuntime.ensureUnpacked(realisticZipapp(), root, "v1")

        assertTrue(runtime != null)
        // Python runs a directory through its __main__.py, with yt-dlp's own
        // package beside it.
        assertTrue(File(runtime!!, "__main__.py").isFile)
        assertTrue(File(runtime, "yt_dlp/__init__.py").isFile)
        assertTrue(File(runtime, "yt_dlp/extractor/youtube.py").isFile)
        assertEquals("v1", runtime.name)
    }

    @Test
    fun `a zipapp with an interpreter line in front of the zip still extracts`() {
        // The real artifact starts with "#!/usr/bin/env python3". Read as a
        // stream from offset 0 this looks like an empty archive, which once
        // produced an empty runtime and a silent fallback to the zipapp.
        val root = temp.newFolder("unpacked")
        val app = realisticZipapp()

        assertTrue("the fixture must carry the prefix",
            app.readBytes().take(2).map { it.toInt().toChar() } == listOf('#', '!'))

        val runtime = YtDlpRuntime.ensureUnpacked(app, root, "v1")

        assertTrue("a prefixed zipapp must still unpack", runtime != null)
        assertTrue(File(runtime!!, "__main__.py").isFile)
        assertTrue(File(runtime, "yt_dlp/extractor/youtube.py").isFile)
    }

    @Test
    fun `a plain zip with no interpreter line also extracts`() {
        val root = temp.newFolder("unpacked")
        val plain = zipapp("__main__.py", "yt_dlp/", "yt_dlp/__init__.py")

        val runtime = YtDlpRuntime.ensureUnpacked(plain, root, "v1")

        assertTrue(runtime != null)
        assertTrue(File(runtime!!, "yt_dlp/__init__.py").isFile)
    }

    @Test
    fun `an artifact that is not an archive at all is refused`() {
        val root = temp.newFolder("unpacked")
        val notAZip = temp.newFile("garbage").apply { writeText("#!/usr/bin/env python3\nnope") }

        assertNull(YtDlpRuntime.ensureUnpacked(notAZip, root, "v1"))
        assertFalse(File(root, "v1").exists())
    }

    @Test
    fun `an already-unpacked runtime is reused, not rebuilt`() {
        val root = temp.newFolder("unpacked")
        val app = realisticZipapp()

        val first = YtDlpRuntime.ensureUnpacked(app, root, "v1")!!
        val sentinel = File(first, "sentinel").apply { writeText("kept") }

        val second = YtDlpRuntime.ensureUnpacked(app, root, "v1")!!

        assertEquals(first.absolutePath, second.absolutePath)
        assertTrue("reuse must not re-extract", sentinel.isFile)
    }

    @Test
    fun `an incomplete archive is never published`() {
        val root = temp.newFolder("unpacked")
        // No yt_dlp package: not a runnable runtime.
        val runtime = YtDlpRuntime.ensureUnpacked(withShebang(zipapp("__main__.py")), root, "v1")

        assertNull(runtime)
        assertFalse("no half-unpacked directory may be left behind",
            File(root, "v1").exists())
        assertTrue("and no build scratch either",
            root.listFiles().orEmpty().none { it.name.endsWith(".building") })
    }

    @Test
    fun `an archive that tries to escape the runtime directory is refused`() {
        val root = temp.newFolder("unpacked")
        val escaping = withShebang(
            zipapp("__main__.py", "yt_dlp/", "yt_dlp/__init__.py", "../escaped.py")
        )

        assertNull(YtDlpRuntime.ensureUnpacked(escaping, root, "v1"))
        assertFalse(File(root.parentFile, "escaped.py").exists())
        assertFalse(File(root, "v1").exists())
    }

    @Test
    fun `a new version lands beside the old one, then the old one is pruned`() {
        val root = temp.newFolder("unpacked")
        val app = realisticZipapp()

        val old = YtDlpRuntime.ensureUnpacked(app, root, "v1")!!
        assertTrue(old.isDirectory)

        val new = YtDlpRuntime.ensureUnpacked(app, root, "v2")!!

        assertEquals("v2", new.name)
        assertTrue(new.isDirectory)
        assertFalse("the superseded runtime is cleaned up", old.exists())
        assertEquals(listOf("v2"), root.listFiles().orEmpty().map { it.name }.sorted())
    }

    @Test
    fun `a leftover build directory from an interrupted attempt is discarded`() {
        val root = temp.newFolder("unpacked")
        File(root, "v1.building").apply { mkdirs(); File(this, "junk").writeText("x") }

        val runtime = YtDlpRuntime.ensureUnpacked(realisticZipapp(), root, "v1")!!

        assertEquals("v1", runtime.name)
        assertTrue(File(runtime, "yt_dlp/__init__.py").isFile)
        assertFalse(File(runtime, "junk").exists())
    }

    // ------------------------------------------------------- library contract

    @Test
    fun `the library still declares the executable path this redirect sets`() {
        // If a youtubedl-android upgrade renames or retypes this, the redirect
        // stops working and Fetchy silently keeps using the slower zipapp.
        // This test is the early warning.
        val field = YoutubeDL::class.java.getDeclaredField(YtDlpRuntime.FIELD_YTDLP_PATH)
        assertEquals(File::class.java, field.type)

        field.isAccessible = true
        val original = field.get(null)
        try {
            val probe = temp.newFolder("probe")
            field.set(null, probe)
            assertEquals(probe.absolutePath, (field.get(null) as File).absolutePath)
        } finally {
            field.set(null, original)
        }
    }
}
