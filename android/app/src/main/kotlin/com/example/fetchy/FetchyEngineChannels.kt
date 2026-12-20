// android/app/src/main/kotlin/com/example/fetchy/FetchyEngineChannels.kt
package com.example.fetchy

import android.app.Activity
import android.content.Context
import android.content.Intent
import com.example.fetchy.download.DownloadRegistry
import com.example.fetchy.sessions.SessionsChannelHandler
import com.example.fetchy.storage.StorageChannelHandler
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// The channels every Fetchy UI needs in order to fetch and download.
///
/// A Flutter MethodChannel is bound to one engine's binary messenger, so an
/// Activity that runs its own FlutterEngine gets none of another Activity's
/// handlers. `ShareActivity` does exactly that, and before this existed it
/// registered only its own share channel — which meant `app.fetchy/engine`
/// had no handler there, every `extractMedia` call threw
/// MissingPluginException, and *every* shared link failed with the generic
/// "Couldn't fetch this link" while the identical URL worked from Home.
///
/// It owns no logic of its own: the handlers are the same classes
/// MainActivity has always used, so both paths reach the identical extraction
/// and download pipeline.
///
/// NOTE: MainActivity still registers its own copy of these channels inline,
/// plus the ones only it needs (Quick Fetch, app update). Folding it
/// onto this class too would remove the last chance of the two drifting, but
/// it would also mean editing the launch path that currently works, so it is
/// deliberately left as a follow-up rather than bundled into this fix.
class FetchyEngineChannels(private val appContext: Context) {

    private var engineChannel: MethodChannel? = null
    private var engineHandler: EngineChannelHandler? = null

    private var fileActionChannel: MethodChannel? = null
    private var fileActionHandler: FileActionHandler? = null

    private var sessionsChannel: MethodChannel? = null
    private var sessionsHandler: SessionsChannelHandler? = null

    private var storageChannel: MethodChannel? = null
    private var storageHandler: StorageChannelHandler? = null

    private var artworkChannel: MethodChannel? = null
    private var artworkHandler: ArtworkChannelHandler? = null

    /// Wires every channel onto [flutterEngine] and binds the handlers that
    /// need an Activity to [activity].
    fun attach(flutterEngine: FlutterEngine, activity: Activity) {
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // --- The downloader contract: extraction, download, progress. ---
        // The engine is process-scoped, NOT per-Activity: a download must
        // outlive the window that started it. This Activity only attaches its
        // channel as an event sink and detaches again on teardown.
        val engine = DownloadRegistry.engine(appContext)
        engineHandler = engine

        val channel = MethodChannel(messenger, EngineChannelHandler.ENGINE_CHANNEL)
        // Only the share panel attaches through here, so its extractions are
        // the ones handed to the main app (EngineChannelHandler.onShareMethodCall).
        channel.setMethodCallHandler(engine::onShareMethodCall)
        DownloadRegistry.attach(channel)
        engineChannel = channel

        // --- Opening, sharing, and checking downloaded files. ---
        val fileActions = FileActionHandler(appContext)
        fileActions.activity = activity
        fileActionHandler = fileActions
        fileActionChannel = MethodChannel(messenger, FileActionHandler.CHANNEL).apply {
            setMethodCallHandler(fileActions)
        }

        // --- Connected Accounts/Sessions: needed so an auth-required
        // extraction can offer the same "Connect account" recovery. ---
        val sessions = SessionsChannelHandler(appContext)
        sessions.activity = activity
        sessionsHandler = sessions
        sessionsChannel = MethodChannel(messenger, SessionsChannelHandler.CHANNEL).apply {
            setMethodCallHandler(sessions)
        }

        // --- Download Location (SAF folder picking). ---
        val storage = StorageChannelHandler(appContext)
        storage.activity = activity
        storageHandler = storage
        storageChannel = MethodChannel(messenger, StorageChannelHandler.CHANNEL).apply {
            setMethodCallHandler(storage)
        }

        // --- Thumbnail/Artwork picking for the audio options. ---
        val artwork = ArtworkChannelHandler(appContext)
        artwork.activity = activity
        artworkHandler = artwork
        artworkChannel = MethodChannel(messenger, ArtworkChannelHandler.CHANNEL).apply {
            setMethodCallHandler(artwork)
        }
    }

    /// Re-binds the Activity after a resume, so a handler never holds a
    /// stale reference.
    fun onResume(activity: Activity) {
        fileActionHandler?.activity = activity
        sessionsHandler?.activity = activity
        storageHandler?.activity = activity
        artworkHandler?.activity = activity
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        sessionsHandler?.onActivityResult(requestCode, resultCode, data)
        storageHandler?.onActivityResult(requestCode, resultCode, data)
        artworkHandler?.onActivityResult(requestCode, resultCode, data)
    }

    /// Drops every handler and the Activity references they hold.
    fun dispose() {
        // Detach only. The engine keeps running — see DownloadRegistry.
        engineChannel?.let { DownloadRegistry.detach(it) }
        engineChannel?.setMethodCallHandler(null)
        engineChannel = null
        engineHandler = null

        fileActionChannel?.setMethodCallHandler(null)
        fileActionChannel = null
        fileActionHandler?.activity = null
        fileActionHandler = null

        sessionsChannel?.setMethodCallHandler(null)
        sessionsChannel = null
        sessionsHandler?.activity = null
        sessionsHandler = null

        storageChannel?.setMethodCallHandler(null)
        storageChannel = null
        storageHandler?.activity = null
        storageHandler = null

        artworkChannel?.setMethodCallHandler(null)
        artworkChannel = null
        artworkHandler?.activity = null
        artworkHandler = null
    }

    /// Clears only the Activity references, for onDestroy.
    fun detachActivity() {
        fileActionHandler?.activity = null
        sessionsHandler?.activity = null
        storageHandler?.activity = null
        artworkHandler?.activity = null
    }
}
