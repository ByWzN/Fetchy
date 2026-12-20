package com.example.fetchy

import com.example.fetchy.download.ResumeRequestStore
import com.example.fetchy.sessions.CustomCookieStore
import com.example.fetchy.sessions.PlatformSessionStore
import com.example.fetchy.sessions.SessionStoreHealth
import java.io.File
import java.nio.file.Path
import java.nio.file.Paths
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.w3c.dom.Element

/// The backup rules exclude exactly what must never be restored, in every
/// place Android reads them.
///
/// Android 11 and below read `fullBackupContent` for both cloud backup and
/// device transfer; Android 12 and above read `dataExtractionRules`, with
/// separate cloud-backup and device-transfer sections. Missing any one of the
/// three leaves a path through which session data could travel.
///
/// An exclude is a domain plus a path inside that domain's directory, so a
/// right file name under the wrong domain names a file that does not exist
/// and excludes nothing. Every rule is therefore checked by resolving it to
/// the location Android would match, on a model of the app's storage, and
/// comparing that with where the code actually puts each piece of data.
class BackupRulesTest {

    /// Gradle runs unit tests from the module directory.
    private val main = File("src/main")
    private val kotlin = File(main, "kotlin/com/example/fetchy")

    /// The app's storage as Android lays it out, and the directory each
    /// backup domain names (FullBackup's domain tokens).
    private object Device {
        val dataDir: Path = Paths.get("data", "data", "com.example.fetchy")
        val externalFilesDir: Path =
            Paths.get("storage", "emulated", "0", "Android", "data", "com.example.fetchy", "files")
        val filesDir: Path = dataDir.resolve("files")

        fun domainDir(domain: String): Path? = when (domain) {
            "root" -> dataDir
            "file" -> filesDir
            "database" -> dataDir.resolve("databases")
            "sharedpref" -> dataDir.resolve("shared_prefs")
            "external" -> externalFilesDir
            else -> null
        }

        /// Context.getSharedPreferences(name), and EncryptedSharedPreferences,
        /// which keeps its data and both keysets in that same file.
        fun sharedPrefs(name: String): Path = dataDir.resolve("shared_prefs").resolve("$name.xml")

        /// Context.getDir(name).
        fun appDir(name: String): Path = dataDir.resolve("app_$name")
    }

    /// Everything that must never be restored, located the way the code
    /// stores it, and named from the code that owns it so a rename cannot
    /// silently fall out of the rules.
    private val sensitive: Map<String, Path> = mapOf(
        "platform sessions" to Device.sharedPrefs(PlatformSessionStore.PREFS_FILE_NAME),
        "custom cookies" to Device.sharedPrefs(CustomCookieStore.PREFS_FILE_NAME),
        "session store health" to Device.sharedPrefs(SessionStoreHealth.PREFS),
        "sign-in WebView data" to Device.appDir("webview"),
        "engine version record" to Device.sharedPrefs(EngineChannelHandler.LIBRARY_PREFS),
        "resume requests" to Device.sharedPrefs(ResumeRequestStore.PREFS),
        "download staging" to Device.externalFilesDir.resolve("downloads"),
        "download staging without external storage" to Device.filesDir.resolve("downloads"),
    )

    /// Settings and history must keep being backed up.
    private val kept: Map<String, Path> = mapOf(
        "settings and history" to Device.sharedPrefs("FlutterSharedPreferences"),
        "Quick Fetch preferences" to Device.sharedPrefs("fetchy_quick_fetch"),
        "watched domains" to Device.sharedPrefs("fetchy_watched_domains"),
        "Flutter documents" to Device.appDir("flutter"),
        "app files" to Device.filesDir.resolve("anything"),
    )

    private data class Exclude(val domain: String, val path: String) {
        override fun toString() = "domain=\"$domain\" path=\"$path\""
    }

    /// What an exclude matches: its domain's directory plus its path, and
    /// everything beneath it when that is a directory. Null when Android
    /// would not accept it, which matches nothing.
    private fun Exclude.target(): Path? {
        if (path.isEmpty() || path.startsWith("/") || path.split('/').contains("..")) return null
        // As on Android, a sharedpref file may be named without its .xml.
        val named = if (domain == "sharedpref" && !path.endsWith("/") &&
            path.substringAfterLast('/') != "." && !path.endsWith(".xml")
        ) "$path.xml" else path
        return Device.domainDir(domain)?.resolve(named)?.normalize()
    }

    private fun covers(excludes: Collection<Exclude>, location: Path): Boolean =
        excludes.any { rule -> rule.target()?.let { location.startsWith(it) } == true }

    /// Every problem with a set of excludes; empty when it is right.
    private fun problems(excludes: Collection<Exclude>): List<String> {
        val found = mutableListOf<String>()
        for ((what, location) in sensitive) {
            if (!covers(excludes, location)) found += "$what ($location) is not excluded"
        }
        for ((what, location) in kept) {
            if (covers(excludes, location)) found += "$what ($location) must stay backed up"
        }
        for (rule in excludes) {
            val target = rule.target()
            if (target == null) {
                found += "$rule names no valid location"
            } else if (sensitive.values.none { it.startsWith(target) }) {
                found += "$rule matches no known sensitive data"
            }
        }
        return found
    }

    private fun parse(file: File) =
        DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
            .newDocumentBuilder().parse(file).documentElement

    private fun excludesIn(parent: Element): Set<Exclude> {
        val nodes = parent.getElementsByTagName("exclude")
        return (0 until nodes.length).map {
            val e = nodes.item(it) as Element
            Exclude(e.getAttribute("domain"), e.getAttribute("path"))
        }.toSet()
    }

    private fun legacy(): Set<Exclude> {
        val rules = parse(File(main, "res/xml/backup_rules.xml"))
        assertEquals("full-backup-content", rules.tagName)
        assertEquals("the legacy rules only exclude", 0, rules.getElementsByTagName("include").length)
        return excludesIn(rules)
    }

    private fun modern(section: String): Set<Exclude> {
        val rules = parse(File(main, "res/xml/data_extraction_rules.xml"))
        assertEquals("data-extraction-rules", rules.tagName)
        val nodes = rules.getElementsByTagName(section)
        assertEquals("$section must be present exactly once", 1, nodes.length)
        val element = nodes.item(0) as Element
        assertEquals("$section only excludes", 0, element.getElementsByTagName("include").length)
        return excludesIn(element)
    }

    private fun assertCorrect(where: String, excludes: Set<Exclude>) {
        val found = problems(excludes)
        assertTrue("$where:\n" + found.joinToString("\n"), found.isEmpty())
    }

    @Test
    fun `the manifest points at both rule files`() {
        val manifest = File(main, "AndroidManifest.xml").readText()
        assertTrue(
            "Android 11 and below need fullBackupContent",
            manifest.contains("""android:fullBackupContent="@xml/backup_rules""""),
        )
        assertTrue(
            "Android 12 and above need dataExtractionRules",
            manifest.contains("""android:dataExtractionRules="@xml/data_extraction_rules""""),
        )
        assertTrue(
            "backup itself stays on for everything else",
            !manifest.contains("""android:allowBackup="false""""),
        )
    }

    @Test
    fun `legacy rules exclude every sensitive location, and nothing else`() {
        assertCorrect("backup_rules.xml", legacy())
    }

    @Test
    fun `cloud backup excludes every sensitive location, and nothing else`() {
        assertCorrect("cloud-backup", modern("cloud-backup"))
    }

    @Test
    fun `device transfer excludes every sensitive location, and nothing else`() {
        assertCorrect("device-transfer", modern("device-transfer"))
    }

    @Test
    fun `the three lists are identical`() {
        val legacy = legacy()
        for (section in listOf("cloud-backup", "device-transfer")) {
            assertEquals("$section must match the legacy rules", legacy, modern(section))
        }
    }

    /// The exact pairs, spelled out, so a review of the rules can be checked
    /// against a list rather than a model.
    @Test
    fun `each exclusion is the expected domain and path`() {
        assertEquals(
            setOf(
                Exclude("sharedpref", "${PlatformSessionStore.PREFS_FILE_NAME}.xml"),
                Exclude("sharedpref", "${CustomCookieStore.PREFS_FILE_NAME}.xml"),
                Exclude("sharedpref", "${SessionStoreHealth.PREFS}.xml"),
                Exclude("root", "app_webview/"),
                Exclude("sharedpref", "${EngineChannelHandler.LIBRARY_PREFS}.xml"),
                Exclude("sharedpref", "${ResumeRequestStore.PREFS}.xml"),
                Exclude("external", "downloads/"),
                Exclude("file", "downloads/"),
            ),
            legacy(),
        )
    }

    /// The check itself: the right file name under the wrong domain must fail.
    @Test
    fun `a file name under the wrong domain is caught`() {
        val correct = legacy()
        val sessions = Exclude("sharedpref", "${PlatformSessionStore.PREFS_FILE_NAME}.xml")
        val webView = Exclude("root", "app_webview/")
        val staging = Exclude("external", "downloads/")
        val library = Exclude("sharedpref", "${EngineChannelHandler.LIBRARY_PREFS}.xml")

        for ((original, wrong) in listOf(
            sessions to sessions.copy(domain = "file"),
            sessions to sessions.copy(domain = "root"),
            sessions to sessions.copy(domain = "database"),
            webView to webView.copy(domain = "file"),
            webView to webView.copy(domain = "sharedpref"),
            staging to staging.copy(domain = "root"),
            library to library.copy(domain = "file"),
            sessions to sessions.copy(domain = "sharedprefs"),
        )) {
            assertTrue(original in correct)
            val mutated = correct - original + wrong
            assertFalse("$wrong must be rejected", problems(mutated).isEmpty())
        }
    }

    @Test
    fun `an exclusion broad enough to take settings or history is caught`() {
        val correct = legacy()
        for (broad in listOf(
            Exclude("sharedpref", "."),
            Exclude("root", "shared_prefs/"),
            Exclude("file", "."),
        )) {
            assertFalse("$broad must be rejected", problems(correct + broad).isEmpty())
        }
    }

    // ------------------------------------------- where the data really lives

    /// The model above is only as good as its claims about the code. Each of
    /// these is a storage choice that, if changed, moves the data out from
    /// under its rule.
    @Test
    fun `the stores use the storage the rules assume`() {
        fun source(path: String) = File(kotlin, path).readText().replace("\r\n", "\n")

        assertTrue(
            "resume requests are SharedPreferences, so the sharedpref domain",
            source("download/ResumeRequests.kt").contains(".getSharedPreferences(PREFS, "),
        )
        assertTrue(
            "store health is SharedPreferences",
            source("sessions/SecureStore.kt").contains(".getSharedPreferences(PREFS, "),
        )
        assertTrue(
            "both secure stores are EncryptedSharedPreferences under their own name",
            Regex("""EncryptedSharedPreferences\.create\(\s*appContext,\s*fileName,""")
                .containsMatchIn(source("sessions/SecureStore.kt")),
        )
        val engine = source("EngineChannelHandler.kt")
        assertTrue(
            "the engine record is read through SharedPreferences",
            engine.contains("getSharedPreferences(LIBRARY_PREFS, "),
        )
        assertTrue(
            "download staging is getExternalFilesDir(null), else filesDir",
            engine.contains("appContext.getExternalFilesDir(null) ?: appContext.filesDir"),
        )
        assertTrue(
            "the staging directory is named downloads",
            engine.contains("File(base, \"downloads\")"),
        )
    }

    /// The library writes its version record itself; Fetchy only names it.
    @Test
    fun `the engine record name is the one the library actually uses`() {
        val helper = Class.forName("com.yausername.youtubedl_common.SharedPrefsHelper")
        val name = helper.getDeclaredField("sharedPrefsName").apply { isAccessible = true }.get(null)
        assertEquals(EngineChannelHandler.LIBRARY_PREFS, name)
    }

    /// WebView keeps its data in app_webview unless a data-directory suffix
    /// is set, which Android requires when WebView runs in a second process.
    @Test
    fun `the sign-in WebView keeps its data in app_webview`() {
        val manifest = File(main, "AndroidManifest.xml").readText()
        assertFalse("no component runs in a separate process", manifest.contains("android:process"))
        val suffixed = kotlin.walkTopDown()
            .filter { it.isFile && it.extension == "kt" }
            .filter { it.readText().contains("setDataDirectorySuffix") }
            .map { it.name }
            .toList()
        assertEquals("nothing moves the WebView data directory", emptyList<String>(), suffixed)
    }
}
