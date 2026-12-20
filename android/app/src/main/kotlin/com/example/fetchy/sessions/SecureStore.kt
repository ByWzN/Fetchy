// android/app/src/main/kotlin/com/example/fetchy/sessions/SecureStore.kt
package com.example.fetchy.sessions

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import android.webkit.CookieManager
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.security.KeyStore
import java.util.Collections

/// The encrypted session store could not be opened right now, and nothing
/// about the failure says its contents are gone for good. Callers treat the
/// session as absent for this attempt; nothing is deleted.
class SessionStoreUnavailableException(cause: Throwable) :
    Exception("Saved sign-ins can't be read right now.", cause)

/// Whether a failure to open an encrypted store means its data can never be
/// read again, or only that it cannot be read at this moment.
///
/// The distinction is the whole safety of recovery: data is reset only when
/// the failure is one a retry cannot fix — the keyset can no longer be
/// decrypted with the key on this device (a restore onto a new device, a key
/// the system invalidated), or the stored keyset is malformed. A Keystore that
/// is momentarily unavailable, a full disk or an interrupted write are
/// treated as transient: a valid session must never be erased because of
/// one.
///
/// Matched by class name through the whole cause chain, so it recognises
/// Tink's shaded protobuf exception and Android-only Keystore exceptions
/// without depending on either.
internal object StoreFailureClassifier {

    enum class Kind { UNRECOVERABLE, TRANSIENT }

    /// The ciphertext or keyset cannot be decrypted with the key available.
    private val DEFINITIVE = setOf(
        "AEADBadTagException",
        "BadPaddingException",
        "KeyPermanentlyInvalidatedException",
        "UnrecoverableKeyException",
        "InvalidProtocolBufferException",
    )

    /// The key itself is gone or unusable, not merely the data.
    private val KEY_GONE = setOf(
        "KeyPermanentlyInvalidatedException",
        "UnrecoverableKeyException",
    )

    fun classify(failure: Throwable): Kind =
        if (chain(failure).any { it.javaClass.simpleName in DEFINITIVE }) Kind.UNRECOVERABLE
        else Kind.TRANSIENT

    fun keyIsGone(failure: Throwable): Boolean =
        chain(failure).any { it.javaClass.simpleName in KEY_GONE }

    private fun chain(failure: Throwable): Sequence<Throwable> =
        generateSequence(failure) { it.cause?.takeIf { cause -> cause !== it } }.take(16)
}

/// Opens an encrypted store, recovering only from what can never recover by
/// itself.
///
/// The steps escalate and stop at the first that works:
/// 1. open as is;
/// 2. on an unrecoverable failure, discard this store's data — it can never
///    be decrypted again anyway — and open fresh;
/// 3. if that still fails because the *key* is gone, discard the key as well
///    and open fresh once more.
/// A transient failure at any point returns [Result.Unavailable] and touches
/// nothing.
///
/// Generic and free of Android types, so every branch is testable.
internal class SecureStoreOpener<T : Any>(
    private val create: () -> T,
    private val discardData: () -> Unit,
    private val discardKey: () -> Unit,
) {

    sealed class Result<T> {
        /// [reset] is true when stored data had to be discarded to open it.
        class Ready<T>(val store: T, val reset: Boolean) : Result<T>()
        class Unavailable<T>(val cause: Throwable) : Result<T>()
    }

    fun open(): Result<T> {
        val first = attempt() ?: return Result.Ready(lastStore!!, reset = false)
        if (StoreFailureClassifier.classify(first) != StoreFailureClassifier.Kind.UNRECOVERABLE) {
            return Result.Unavailable(first)
        }

        discardData()
        val second = attempt() ?: return Result.Ready(lastStore!!, reset = true)
        if (StoreFailureClassifier.classify(second) == StoreFailureClassifier.Kind.UNRECOVERABLE &&
            StoreFailureClassifier.keyIsGone(second)
        ) {
            discardKey()
            val third = attempt() ?: return Result.Ready(lastStore!!, reset = true)
            return Result.Unavailable(third)
        }
        return Result.Unavailable(second)
    }

    private var lastStore: T? = null

    /// Null on success (the store is in [lastStore]), the failure otherwise.
    private fun attempt(): Throwable? = try {
        lastStore = create()
        null
    } catch (failure: Throwable) {
        failure
    }
}

/// One encrypted preferences file, opened once per process.
///
/// Process-wide per file, so the recovery above can only ever run once at a
/// time for a store, however many objects ask for it — the engine, the
/// session channel and the sign-in screen each hold their own store object.
/// A successful open is kept; an unavailable one is retried on the next ask,
/// because a transient failure is expected to clear.
internal class SecureStoreHandle private constructor(
    private val appContext: Context,
    private val fileName: String,
) {

    @Volatile
    private var opened: SharedPreferences? = null

    /// The store, or [SessionStoreUnavailableException] when it can't be read.
    fun prefs(): SharedPreferences {
        opened?.let { return it }
        synchronized(this) {
            opened?.let { return it }

            val outcome = SecureStoreOpener(
                create = ::createEncrypted,
                discardData = { appContext.deleteSharedPreferences(fileName) },
                discardKey = ::deleteMasterKey,
            ).open()

            return when (outcome) {
                is SecureStoreOpener.Result.Ready -> {
                    if (outcome.reset) {
                        // Nothing secret is logged: only which store, and that
                        // its data was unreadable on this device.
                        Log.w(TAG, "$fileName could not be decrypted on this device and was reset")
                        SessionStoreHealth.markReset(appContext, fileName)
                    }
                    SessionStoreHealth.markReadable(fileName)
                    opened = outcome.store
                    outcome.store
                }
                is SecureStoreOpener.Result.Unavailable -> {
                    Log.w(TAG, "$fileName is unavailable for now: ${outcome.cause.javaClass.simpleName}")
                    SessionStoreHealth.markUnavailable(fileName)
                    throw SessionStoreUnavailableException(outcome.cause)
                }
            }
        }
    }

    private fun createEncrypted(): SharedPreferences {
        val masterKey = MasterKey.Builder(appContext)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()

        return EncryptedSharedPreferences.create(
            appContext,
            fileName,
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
    }

    /// Only reached when the key itself is gone or permanently invalidated,
    /// in which case nothing it protected — in either store — can be read
    /// again. The other store then resets its own unreadable data on its next
    /// open, through the same path.
    private fun deleteMasterKey() {
        try {
            KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                .deleteEntry(MasterKey.DEFAULT_MASTER_KEY_ALIAS)
        } catch (failure: Throwable) {
            Log.w(TAG, "could not delete the unusable session key: ${failure.javaClass.simpleName}")
        }
    }

    companion object {
        private const val TAG = "FetchySecureStore"
        private val handles = mutableMapOf<String, SecureStoreHandle>()

        fun forFile(context: Context, fileName: String): SecureStoreHandle =
            synchronized(handles) {
                handles.getOrPut(fileName) { SecureStoreHandle(context.applicationContext, fileName) }
            }
    }
}

/// What the user should be told about saved sign-ins as a whole.
///
/// [RESET]: data that could not be decrypted on this device was cleared —
/// typically after moving to a new phone — and the accounts need connecting
/// again. Remembered across restarts until the next successful sign-in or
/// import, because the user may not open Connected Accounts straight away.
///
/// [UNAVAILABLE]: the store could not be read just now; nothing was deleted,
/// and public downloads carry on without a session.
internal object SessionStoreHealth {

    enum class State(val wire: String) { OK("ok"), RESET("reset"), UNAVAILABLE("unavailable") }

    /// Plain preferences: only flags, nothing secret. Excluded from backup, as
    /// they describe this device's stores and nothing else.
    const val PREFS = "fetchy_session_store_health"

    private const val KEY_WEBVIEW_CLEAR_PENDING = "webview_clear_pending"

    private val unavailable: MutableSet<String> = Collections.synchronizedSet(mutableSetOf())

    fun markUnavailable(fileName: String) {
        unavailable.add(fileName)
    }

    fun markReadable(fileName: String) {
        unavailable.remove(fileName)
    }

    fun markReset(context: Context, fileName: String) {
        prefs(context).edit().putBoolean(resetKey(fileName), true).apply()
    }

    /// Called after a successful import into [fileName]: the user has
    /// reconnected, so the reset notice has done its job.
    fun clearReset(context: Context, fileName: String) {
        prefs(context).edit().remove(resetKey(fileName)).apply()
    }

    fun current(context: Context, fileNames: Collection<String>): State = decide(
        anyUnavailable = fileNames.any { it in unavailable },
        anyReset = fileNames.any { prefs(context).getBoolean(resetKey(it), false) },
    )

    /// Unavailable outranks reset: if a store cannot be read at all, saying
    /// "reconnect" would be advice that cannot work yet.
    fun decide(anyUnavailable: Boolean, anyReset: Boolean): State = when {
        anyUnavailable -> State.UNAVAILABLE
        anyReset -> State.RESET
        else -> State.OK
    }

    fun isWebViewClearPending(context: Context): Boolean =
        prefs(context).getBoolean(KEY_WEBVIEW_CLEAR_PENDING, false)

    fun setWebViewClearPending(context: Context, pending: Boolean) {
        prefs(context).edit().putBoolean(KEY_WEBVIEW_CLEAR_PENDING, pending).apply()
    }

    private fun resetKey(fileName: String) = "$fileName.reset"

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
}

/// Saving a captured sign-in, and only then letting go of the WebView's copy.
internal object SessionCapture {

    /// Runs [persist]; calls [clear] only when it reported the session saved.
    ///
    /// The order is the point. The WebView's cookies are the only other copy
    /// of a sign-in the user just completed, so they are cleared only once the
    /// encrypted store is known to hold it — a failed or partial save leaves
    /// them in place, and the capture simply tries again. A [persist] that
    /// throws propagates, and nothing is cleared.
    fun persistThenClear(persist: () -> Boolean, clear: () -> Unit): Boolean {
        val saved = persist()
        if (saved) clear()
        return saved
    }
}

/// The sign-in WebView's own cookie jar.
///
/// Fetchy uses a WebView for one thing: signing in to capture a session into
/// the encrypted store. Whatever it leaves behind is a second, unencrypted,
/// unfiltered copy of that sign-in — so it is cleared once the capture is
/// saved, and again on Disconnect.
internal object WebViewSessionCookies {

    private const val TAG = "FetchyWebViewCookies"

    /// Clears every WebView cookie and flushes the removal to disk.
    ///
    /// Must be called on a thread with a Looper (the main thread): the removal
    /// completes asynchronously and reports back there. Its callback only says
    /// whether anything was removed, so the one failure that can be detected
    /// is the call itself failing — the WebView provider missing or broken.
    /// That is recorded, and the clear is retried the next time sessions are
    /// opened, rather than being reported as done.
    fun clear(context: Context) {
        try {
            val manager = CookieManager.getInstance()
            manager.removeAllCookies { manager.flush() }
            SessionStoreHealth.setWebViewClearPending(context, false)
        } catch (failure: Throwable) {
            Log.w(TAG, "could not clear the sign-in WebView's cookies; will retry: " +
                failure.javaClass.simpleName)
            SessionStoreHealth.setWebViewClearPending(context, true)
        }
    }
}
