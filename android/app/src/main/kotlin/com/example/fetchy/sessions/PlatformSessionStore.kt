// android/app/src/main/kotlin/com/example/fetchy/sessions/PlatformSessionStore.kt
package com.example.fetchy.sessions

import android.content.Context
import android.content.SharedPreferences
import java.io.File
import java.io.IOException

/// [SESSION_USABLE] means Test Connection actually extracted media using
/// this stored session — "Session works for this test," never "Session is
/// valid everywhere." A fresh import is [SESSION_IMPORTED] (stored, never
/// tested) until a real Test Connection attempt proves it one way or the
/// other: [SESSION_USABLE] on a genuine success, [SESSION_EXPIRED]/
/// [SESSION_INVALID] on a genuine auth-shaped failure, or [UNKNOWN] when
/// the attempt was inconclusive (network error, ambiguous response) rather
/// than a real signal either way.
enum class SessionStatus {
    NOT_CONNECTED,
    SESSION_IMPORTED,
    SESSION_USABLE,
    SESSION_EXPIRED,
    SESSION_INVALID,
    UNKNOWN,
}

/// What Dart is shown for one platform. [metadata] is a short, non-sensitive
/// summary (domain names and a cookie count) — the actual cookie values
/// never leave [PlatformSessionStore].
data class PlatformSessionRecord(
    val platform: SessionPlatform,
    val status: SessionStatus,
    val createdAtMillis: Long?,
    val lastValidatedAtMillis: Long?,
    val metadata: String?,
)

/// The local, encrypted, per-platform session store. Everything here stays
/// on-device: there is no Fetchy server to send any of this to.
///
/// Cookie payloads are stored inside [EncryptedSharedPreferences], which
/// encrypts both keys and values with AES256-GCM using a key that itself
/// never leaves the Android Keystore (via [MasterKey]) — the app process
/// never handles raw key material, only the Keystore-backed wrapper does.
/// This is deliberately the smallest dependency that provides genuine
/// Keystore-backed encryption at rest, rather than a bespoke crypto
/// implementation.
class PlatformSessionStore(private val appContext: Context) {

    /// Opened through [SecureStoreHandle], which recovers a store whose data
    /// can never be decrypted again (after a restore onto another device, or
    /// a key the system invalidated) and reports a merely temporary failure as
    /// [SessionStoreUnavailableException] without touching anything. Before,
    /// a store that failed to open threw out of every call — including the
    /// extraction of any YouTube, TikTok, X or Instagram link, signed in or
    /// not.
    private val prefs: SharedPreferences
        get() = SecureStoreHandle.forFile(appContext, PREFS_FILE_NAME).prefs()

    /// Parses, validates, and filters [rawCookieFileText] to only the
    /// cookies [platform] actually needs, then stores the result encrypted.
    /// Throws [InvalidCookieFileException] when the file doesn't parse, or
    /// when nothing relevant to [platform] survives filtering — an import
    /// is never accepted silently as a no-op session.
    fun importCookies(platform: SessionPlatform, rawCookieFileText: String): PlatformSessionRecord {
        val allRows = NetscapeCookieFile.parse(rawCookieFileText)
        val filtered = NetscapeCookieFile.filterFor(allRows, platform)

        if (filtered.isEmpty()) {
            throw InvalidCookieFileException(
                "No ${platform.displayName} cookies were found in this file.",
                InvalidCookieFileException.REASON_NO_MATCH,
            )
        }

        val serialized = NetscapeCookieFile.serialize(filtered)
        val summary = NetscapeCookieFile.summarize(filtered)
        val now = System.currentTimeMillis()

        // Written synchronously and read back: a captured sign-in clears the
        // WebView's own copy of the session once this returns (see
        // SessionLoginActivity), so "saved" has to mean saved, not queued.
        val committed = prefs.edit()
            .putString(cookiesKey(platform), serialized)
            .putString(statusKey(platform), SessionStatus.SESSION_IMPORTED.name)
            .putLong(createdAtKey(platform), now)
            .remove(lastValidatedAtKey(platform))
            .putString(metadataKey(platform), summary)
            .commit()
        if (!committed || prefs.getString(cookiesKey(platform), null) != serialized) {
            throw IOException("The session could not be saved.")
        }
        SessionStoreHealth.clearReset(appContext, PREFS_FILE_NAME)

        return PlatformSessionRecord(
            platform = platform,
            status = SessionStatus.SESSION_IMPORTED,
            createdAtMillis = now,
            lastValidatedAtMillis = null,
            metadata = summary,
        )
    }

    fun getSession(platform: SessionPlatform): PlatformSessionRecord {
        val statusName = prefs.getString(statusKey(platform), null)
        // runCatching guards against a status name stored by a previous
        // version of this enum (e.g. "CONNECTED"/"VALID") — treated as
        // NOT_CONNECTED rather than crashing, since a session record with
        // an unparseable status is not one Fetchy can trust anyway.
        val status = statusName
            ?.let { runCatching { SessionStatus.valueOf(it) }.getOrNull() }
            ?: SessionStatus.NOT_CONNECTED

        return PlatformSessionRecord(
            platform = platform,
            status = status,
            createdAtMillis = prefs.getLong(createdAtKey(platform), 0L).takeIf { it > 0 },
            lastValidatedAtMillis = prefs.getLong(lastValidatedAtKey(platform), 0L).takeIf { it > 0 },
            metadata = prefs.getString(metadataKey(platform), null),
        )
    }

    /// Every platform's record. While the store cannot be read each is shown
    /// as not connected — the reason is reported separately, through
    /// [SessionStoreHealth], rather than as a per-platform status.
    fun listSessions(): List<PlatformSessionRecord> = try {
        SessionPlatform.entries.map(::getSession)
    } catch (unavailable: SessionStoreUnavailableException) {
        SessionPlatform.entries.map { notConnected(it) }
    }

    private fun notConnected(platform: SessionPlatform) = PlatformSessionRecord(
        platform = platform,
        status = SessionStatus.NOT_CONNECTED,
        createdAtMillis = null,
        lastValidatedAtMillis = null,
        metadata = null,
    )

    /// Records the outcome of a Test Connection attempt. Only updates
    /// status and [lastValidatedAtMillis] — never touches the stored
    /// cookies, so a failed validation never destroys a session the user
    /// might reconnect or retry later without re-importing.
    fun recordValidation(platform: SessionPlatform, status: SessionStatus): PlatformSessionRecord {
        val now = System.currentTimeMillis()
        prefs.edit()
            .putString(statusKey(platform), status.name)
            .putLong(lastValidatedAtKey(platform), now)
            .apply()
        return getSession(platform)
    }

    /// Securely removes every stored value for [platform]. Because the
    /// backing store is [EncryptedSharedPreferences], the removed entries
    /// are gone from the underlying file, not merely unreferenced.
    fun removeSession(platform: SessionPlatform) {
        prefs.edit()
            .remove(cookiesKey(platform))
            .remove(statusKey(platform))
            .remove(createdAtKey(platform))
            .remove(lastValidatedAtKey(platform))
            .remove(metadataKey(platform))
            .apply()
    }

    /// Writes the stored cookies for [platform] to a file of this run's own
    /// for yt-dlp's `--cookies`, or returns null when no session is stored —
    /// or when the store cannot be read right now, in which case the run
    /// carries on without a session, exactly as a public download would.
    ///
    /// The caller owns the file and must hand it back through
    /// [CookieTempFiles.release] once yt-dlp has finished; see
    /// [CookieTempFiles] for why each run has its own.
    fun materializeCookiesFile(platform: SessionPlatform): File? {
        val serialized = try {
            prefs.getString(cookiesKey(platform), null)
        } catch (unavailable: SessionStoreUnavailableException) {
            null
        } ?: return null
        return CookieTempFiles.of(appContext).create(serialized)
    }

    /// Returns the raw stored Netscape cookie text for [platform], for
    /// explicit user-requested export only — never called from the
    /// extraction/download path (that uses [materializeCookiesFile]) and
    /// never logged by any caller.
    fun exportCookiesText(platform: SessionPlatform): String? =
        prefs.getString(cookiesKey(platform), null)

    private fun statusKey(platform: SessionPlatform) = "${platform.id}.status"
    private fun createdAtKey(platform: SessionPlatform) = "${platform.id}.createdAt"
    private fun lastValidatedAtKey(platform: SessionPlatform) = "${platform.id}.lastValidatedAt"
    private fun metadataKey(platform: SessionPlatform) = "${platform.id}.metadata"
    private fun cookiesKey(platform: SessionPlatform) = "${platform.id}.cookies"

    companion object {
        /// Also named in the backup rules, which must exclude it — see
        /// res/xml/backup_rules.xml and data_extraction_rules.xml.
        const val PREFS_FILE_NAME = "fetchy_sessions_secure"
    }
}
