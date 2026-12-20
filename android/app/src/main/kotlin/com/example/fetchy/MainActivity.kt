package com.example.fetchy

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Resources
import android.os.Build
import android.os.Bundle
import android.view.animation.AccelerateInterpolator
import android.view.animation.DecelerateInterpolator
import com.example.fetchy.download.DownloadNotifier
import com.example.fetchy.download.DownloadRegistry
import com.example.fetchy.quickfetch.QuickFetchChannelHandler
import com.example.fetchy.quickfetch.QuickFetchContract
import com.example.fetchy.sessions.SessionsChannelHandler
import com.example.fetchy.storage.StorageChannelHandler
import com.example.fetchy.update.AppUpdateChannelHandler
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private var engineChannel: MethodChannel? = null
    private var engineHandler: EngineChannelHandler? = null

    private var quickFetchChannel: MethodChannel? = null
    private var quickFetchHandler: QuickFetchChannelHandler? = null

    private var fileActionChannel: MethodChannel? = null
    private var fileActionHandler: FileActionHandler? = null

    private var sessionsChannel: MethodChannel? = null
    private var sessionsHandler: SessionsChannelHandler? = null

    private var storageChannel: MethodChannel? = null
    private var storageHandler: StorageChannelHandler? = null

    private var artworkChannel: MethodChannel? = null
    private var artworkHandler: ArtworkChannelHandler? = null

    private var appUpdateChannel: MethodChannel? = null
    private var appUpdateHandler: AppUpdateChannelHandler? = null

    /// Set when a quick action launched or resumed this Activity, cleared once
    /// the tap has been delivered to Dart.
    private var quickFetchTapPending = false

    /// A download the user asked to continue from its notification, waiting to
    /// be handed to Dart.
    ///
    /// Held rather than acted on immediately for the same reason the Quick
    /// Fetch tap above is: on a cold start this Activity is configured before
    /// Dart has installed its handler, so an invoke sent now would vanish. It
    /// is delivered once the window has focus, by which point the app is up
    /// and the job store has loaded.
    private var pendingResumeDownloadId: String? = null

    private var launchChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        // Android 12+ removes its splash the instant the first Flutter frame
        // is drawn, which reads as a cut. Instead the lockup eases up a touch
        // while the splash fades, revealing Home already in place underneath.
        // Short on purpose: Home is ready, so this only shapes the handover
        // and never holds the app back.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            splashScreen.setOnExitAnimationListener { splash ->
                splash.iconView?.animate()
                    ?.scaleX(SPLASH_EXIT_SCALE)
                    ?.scaleY(SPLASH_EXIT_SCALE)
                    ?.setDuration(SPLASH_EXIT_MS)
                    ?.setInterpolator(DecelerateInterpolator())
                    ?.start()
                splash.animate()
                    .alpha(0f)
                    .setDuration(SPLASH_EXIT_MS)
                    .setInterpolator(AccelerateInterpolator())
                    .withEndAction { splash.remove() }
                    .start()
            }
        }
    }

    /// Makes the next launch's splash match the theme picked in Fetchy.
    ///
    /// The system splash follows the phone's dark-mode setting, which is not
    /// necessarily Fetchy's: a dark Fetchy on a light phone opened on a light
    /// splash and then flashed dark. Android 13 lets an app choose the splash
    /// theme for its next launches; before that there is no such control.
    private fun setLaunchTheme(dark: Boolean?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        splashScreen.setSplashScreenTheme(
            when (dark) {
                true -> R.style.LaunchTheme_SplashDark
                false -> R.style.LaunchTheme_SplashLight
                null -> Resources.ID_NULL
            }
        )
    }

    /// Asks, in one system dialog sequence, for the runtime permissions Fetchy
    /// needs and does not have yet, so the user only has to tap Allow:
    ///
    ///  * notifications (Android 13+): download progress and completion;
    ///  * storage (Android 9 and older only): saving a finished download to
    ///    shared storage. From Android 10 Fetchy saves through MediaStore,
    ///    which needs no permission at all, so there is nothing to ask there.
    ///
    /// [alreadyAsked] are the permissions this install has asked for before;
    /// they are never asked again. Returns the permissions a dialog was shown
    /// for, so the caller can remember them. The outcome is not awaited: every
    /// path already copes with a refusal (a denied notification is a silent
    /// no-op, a denied save fails with a clear message).
    private fun requestStartupPermissions(alreadyAsked: Set<String>): List<String> {
        val wanted = buildList {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                add(Manifest.permission.POST_NOTIFICATIONS)
            }
            if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P) {
                add(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
        }.filter {
            it !in alreadyAsked && checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }

        if (wanted.isEmpty()) return emptyList()
        return try {
            requestPermissions(wanted.toTypedArray(), REQUEST_STARTUP_PERMISSIONS)
            wanted
        } catch (throwable: Throwable) {
            emptyList()
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        launchChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            LAUNCH_CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    METHOD_SET_LAUNCH_THEME -> {
                        setLaunchTheme(
                            when (call.argument<String>("theme")) {
                                "dark" -> true
                                "light" -> false
                                else -> null
                            }
                        )
                        result.success(null)
                    }
                    METHOD_REQUEST_STARTUP_PERMISSIONS -> {
                        val alreadyAsked = call.argument<List<String>>("alreadyAsked").orEmpty()
                        result.success(requestStartupPermissions(alreadyAsked.toSet()))
                    }
                    else -> result.notImplemented()
                }
            }
        }


        // The one process-scoped engine, shared with ShareActivity, so a
        // download started in either surface is visible to both and survives
        // whichever window goes away first.
        val handler = DownloadRegistry.engine(applicationContext)
        engineHandler = handler

        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            EngineChannelHandler.ENGINE_CHANNEL
        )
        channel.setMethodCallHandler(handler)
        DownloadRegistry.attach(channel)
        engineChannel = channel

        // --- Quick Fetch: an independent channel; the downloader contract
        // above is untouched. ---
        val quickFetch = QuickFetchChannelHandler(applicationContext)
        quickFetch.activity = this
        quickFetchHandler = quickFetch

        // A cold start from a quick action: remember the tap and deliver it
        // once the window is genuinely focused (see onWindowFocusChanged).
        if (isQuickFetchTap(intent)) quickFetchTapPending = true
        readResumeRequest(intent)

        quickFetchChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            QuickFetchChannelHandler.CHANNEL
        ).apply {
            setMethodCallHandler(quickFetch)
        }
        // --- File Actions: Opening, sharing, and checking downloaded files ---
        val fileActions = FileActionHandler(applicationContext)
        fileActions.activity = this
        fileActionHandler = fileActions

        fileActionChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            FileActionHandler.CHANNEL
        ).apply {
            setMethodCallHandler(fileActions)
        }

        // --- Connected Accounts/Sessions: local, encrypted, optional ---
        val sessions = SessionsChannelHandler(applicationContext)
        sessions.activity = this
        sessionsHandler = sessions

        sessionsChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SessionsChannelHandler.CHANNEL
        ).apply {
            setMethodCallHandler(sessions)
        }

        // --- Download Location: Storage Access Framework folder picking
        // only. MediaStore/SAF publishing itself lives in
        // MediaStorePublisher, invoked from EngineChannelHandler. ---
        val storage = StorageChannelHandler(applicationContext)
        storage.activity = this
        storageHandler = storage

        storageChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            StorageChannelHandler.CHANNEL
        ).apply {
            setMethodCallHandler(storage)
        }

        // --- Thumbnail/Artwork: SAF custom image picking + source
        // thumbnail download only. Embedding itself happens natively as
        // part of the download pipeline — see DownloadPostProcessor. ---
        val artwork = ArtworkChannelHandler(applicationContext)
        artwork.activity = this
        artworkHandler = artwork

        artworkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            ArtworkChannelHandler.CHANNEL
        ).apply {
            setMethodCallHandler(artwork)
        }

        // --- In-app update (GitHub Releases): the app's own version, the
        // release APK download into app-private cache, and the handover to
        // Android's package installer. Entirely separate from the yt-dlp
        // engine update on the engine channel above. ---
        val appUpdate = AppUpdateChannelHandler(applicationContext)
        appUpdate.activity = this
        appUpdateHandler = appUpdate

        val appUpdateMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AppUpdateChannelHandler.CHANNEL
        )
        appUpdateMethodChannel.setMethodCallHandler(appUpdate)
        // Required so the handler can push download progress back to Dart.
        appUpdate.channel = appUpdateMethodChannel
        appUpdateChannel = appUpdateMethodChannel
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        sessionsHandler?.onActivityResult(requestCode, resultCode, data)
        storageHandler?.onActivityResult(requestCode, resultCode, data)
        artworkHandler?.onActivityResult(requestCode, resultCode, data)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)

        // Continue, tapped on a paused or interrupted download's
        // notification, while Fetchy was already running.
        if (readResumeRequest(intent)) {
            if (hasWindowFocus()) deliverResumeRequest()
            return
        }

        // Quick Fetch taps arrive here because MainActivity is singleTask.
        if (isQuickFetchTap(intent)) {
            quickFetchTapPending = true
            // If the window already has focus (app was merely backgrounded),
            // there will be no focus callback, so deliver immediately.
            if (hasWindowFocus()) deliverQuickFetchTap()
            return
        }

    }

    override fun onResume() {
        super.onResume()
        quickFetchHandler?.activity = this
        fileActionHandler?.activity = this
        sessionsHandler?.activity = this
        storageHandler?.activity = this
        artworkHandler?.activity = this
        appUpdateHandler?.activity = this
    }

    /// The clipboard is only readable while this window holds input focus
    /// (Android 10+ enforces exactly that), so the quick-action tap is not
    /// handed to Dart until focus is confirmed here.
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            deliverQuickFetchTap()
            deliverResumeRequest()
        }
    }

    /// Picks a Continue request out of an Intent. True when there was one.
    private fun readResumeRequest(intent: Intent?): Boolean {
        if (intent?.action != DownloadNotifier.ACTION_RESUME_DOWNLOAD) return false
        val id = intent.getStringExtra(DownloadNotifier.EXTRA_DOWNLOAD_ID)?.trim()
        if (id.isNullOrEmpty()) return false
        pendingResumeDownloadId = id
        return true
    }

    /// Hands the request to Dart, which continues the download through the
    /// existing resume path — same job id, same workspace, saved request.
    ///
    /// Nothing is resumed natively: the request that makes a resume possible
    /// is the app's own record, so this only ever asks. If Dart is not
    /// listening yet the id stays pending and the next focus change delivers
    /// it; if the job cannot be resumed, Dart says so in the UI exactly as it
    /// does for the button on the card.
    private fun deliverResumeRequest() {
        val id = pendingResumeDownloadId ?: return
        val channel = engineChannel ?: return
        pendingResumeDownloadId = null
        channel.invokeMethod(EngineChannelHandler.METHOD_ON_RESUME_REQUEST, id)
    }

    private fun deliverQuickFetchTap() {
        if (!quickFetchTapPending) return
        val channel = quickFetchChannel ?: return
        quickFetchTapPending = false
        channel.invokeMethod(QuickFetchChannelHandler.METHOD_ON_QUICK_FETCH_TAP, null)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        launchChannel?.setMethodCallHandler(null)
        launchChannel = null

        // Detach only — never stop a running download because a window died.
        engineChannel?.let { DownloadRegistry.detach(it) }
        engineChannel?.setMethodCallHandler(null)
        engineChannel = null
        engineHandler = null

        quickFetchChannel?.setMethodCallHandler(null)
        quickFetchChannel = null
        // Drop the Activity reference so the handler cannot leak it.
        quickFetchHandler?.activity = null
        quickFetchHandler = null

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

        appUpdateChannel?.setMethodCallHandler(null)
        appUpdateChannel = null
        appUpdateHandler?.dispose()
        appUpdateHandler = null

        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        quickFetchHandler?.activity = null
        fileActionHandler?.activity = null
        sessionsHandler?.activity = null
        storageHandler?.activity = null
        artworkHandler?.activity = null
        appUpdateHandler?.activity = null
        super.onDestroy()
    }




    /// A quick-action tap carries no URL by design — only the fact that the
    /// user asked Fetchy to look at the clipboard.
    private fun isQuickFetchTap(intent: Intent?): Boolean =
        intent != null && intent.action == QuickFetchContract.ACTION_OPEN

    companion object {
        private const val LAUNCH_CHANNEL = "app.fetchy/launch"
        private const val METHOD_SET_LAUNCH_THEME = "setLaunchTheme"
        private const val METHOD_REQUEST_STARTUP_PERMISSIONS = "requestStartupPermissions"

        /// Distinct from every other request code in the app (Quick Fetch
        /// uses 4301), so no handler mistakes this result for its own.
        private const val REQUEST_STARTUP_PERMISSIONS = 4310

        private const val SPLASH_EXIT_MS = 220L
        private const val SPLASH_EXIT_SCALE = 1.06f
    }
}
