// android/app/src/main/kotlin/com/example/fetchy/share/ShareActivity.kt
package com.example.fetchy.share

import android.content.Intent
import android.os.Bundle
import android.os.Process
import android.os.SystemClock
import android.util.Log
import com.example.fetchy.FetchyEngineChannels
import com.example.fetchy.download.DownloadRegistry
import com.example.fetchy.timing.FetchyTiming
import io.flutter.embedding.engine.renderer.FlutterUiDisplayListener
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// The Android Sharesheet target.
///
/// Deliberately a separate Activity from [com.example.fetchy.MainActivity]:
/// sharing a link should feel like a small Fetchy panel appearing over the app
/// the user was already in, not like Fetchy launching. Routing shares through
/// MainActivity would put them in Fetchy's normal shell — Home, the tab bar,
/// recent downloads — which is precisely the experience being replaced.
///
/// It renders with a transparent background ([BackgroundMode.transparent]) on
/// a translucent, non-fullscreen theme, so whatever is behind stays visible
/// and Flutter can draw its own compact panel and scrim. This is the
/// documented Flutter mechanism, not a window hack: no overlay permission, no
/// SYSTEM_ALERT_WINDOW, no hidden APIs.
///
/// It runs its own FlutterEngine and enters Dart at the `/share` route, so it
/// shares no navigation state with the main app — but the Dart it reaches
/// reuses the same media preview, extraction, and downloader as everything
/// else. Nothing about the download pipeline is duplicated here.
class ShareActivity : FlutterActivity() {

    private var channel: MethodChannel? = null

    /// The download stack. This Activity runs its own FlutterEngine, so it
    /// must register these itself — MainActivity's handlers belong to a
    /// different messenger and are unreachable from here. Without them
    /// `extractMedia` has no receiver and every share fails.
    // Lazy: applicationContext is not available while fields initialise.
    private val engineChannels by lazy { FetchyEngineChannels(applicationContext) }

    /// The text this Activity was launched with, read once by Dart. Held
    /// rather than re-read from the Intent so a configuration change or a
    /// second read cannot replay the same share.
    private var pendingSharedText: String? = null
    private var consumed = false

    /// TEMPORARY: marks the moment Flutter's first frame is actually on
    /// screen — the end of the "share tapped, nothing visible" gap.
    private val firstFrameListener = object : FlutterUiDisplayListener {
        override fun onFlutterUiDisplayed() {
            FetchyTiming.checkpoint(LAUNCH_RUN, "FIRST_FLUTTER_FRAME_DISPLAYED")
        }

        override fun onFlutterUiNoLongerDisplayed() = Unit
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // TEMPORARY launch timeline. processAgeMs separates a cold share (the
        // process was just forked for it: a few hundred ms) from a warm one
        // (Fetchy was already running: seconds or more), which is the single
        // biggest variable in how long the panel takes to appear.
        FetchyTiming.start(LAUNCH_RUN)
        FetchyTiming.checkpoint(
            LAUNCH_RUN,
            "ACTIVITY_CREATE_STARTED",
            "processAgeMs=${SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()}",
        )

        // FlutterActivity creates its FlutterEngine inside super.onCreate —
        // loading the Flutter runtime, starting the Dart VM/isolate and
        // calling configureFlutterEngine — so this checkpoint's delta is the
        // engine creation cost.
        super.onCreate(savedInstanceState)
        FetchyTiming.checkpoint(LAUNCH_RUN, "ACTIVITY_CREATED_ENGINE_READY")

        // Read the share and start extracting straight after the Activity is
        // created, before any further UI work. Extraction is the long pole
        // (several seconds), so it now runs while Flutter finishes starting and
        // lays out the panel; the panel's own Fetch then attaches to this work
        // instead of starting a second yt-dlp process.
        //
        // Safe to set the pending text here rather than before super: Dart only
        // runs from onStart onwards, so nothing can ask for the shared text
        // until after this method returns.
        pendingSharedText = extractSharedText(intent)
        startExtractionPrefetch(pendingSharedText)
    }

    override fun onResume() {
        super.onResume()
        engineChannels.onResume(this)
        // The window is added around here, which is when the window-level dim
        // first becomes visible.
        FetchyTiming.checkpoint(LAUNCH_RUN, "ACTIVITY_RESUMED")
    }

    /// Begins extracting the shared link immediately, in the process-scoped
    /// engine that will also serve the Flutter panel.
    ///
    /// Deliberately fire-and-forget and never fatal: a share that cannot be
    /// prefetched (no URL in the text, engine not available yet) simply takes
    /// the existing path, where Dart asks for the extraction itself.
    ///
    /// Nothing here is tied to this Activity's lifecycle. The work belongs to
    /// the process-scoped engine, so closing or recreating the panel never
    /// cancels an extraction that is about to be useful.
    private fun startExtractionPrefetch(text: String?) {
        if (text.isNullOrEmpty()) return
        try {
            // applicationContext is available once the base context is attached,
            // which happens before onCreate runs.
            DownloadRegistry.engine(applicationContext).prefetchSharedText(text)
            FetchyTiming.checkpoint(LAUNCH_RUN, "SHARE_PREFETCH_REQUESTED")
        } catch (throwable: Throwable) {
            Log.w(TAG, "could not start the extraction prefetch", throwable)
        }
    }

    /// Transparent so the Dart side can draw a panel over the source app.
    /// Requires the translucent theme this Activity is declared with — see
    /// AndroidManifest.xml.
    override fun getBackgroundMode(): BackgroundMode = BackgroundMode.transparent

    /// Enters Dart directly at the compact share UI; the normal app shell is
    /// never built in this engine.
    override fun getInitialRoute(): String = SHARE_ROUTE

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        FetchyTiming.checkpoint(LAUNCH_RUN, "CONFIGURE_ENGINE_STARTED")
        super.configureFlutterEngine(flutterEngine)
        flutterEngine.renderer.addIsDisplayingFlutterUiListener(firstFrameListener)

        // The same extraction/download channels the main app registers, so a
        // shared link reaches the identical pipeline.
        engineChannels.attach(flutterEngine, this)
        FetchyTiming.checkpoint(LAUNCH_RUN, "CHANNELS_ATTACHED")

        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    METHOD_GET_SHARED_TEXT -> {
                        // Once only: a repeat call returns null rather than
                        // re-delivering, so a rebuild cannot start a second
                        // extraction for the same share.
                        if (consumed) {
                            result.success(null)
                        } else {
                            consumed = true
                            result.success(pendingSharedText)
                        }
                    }

                    METHOD_CLOSE -> {
                        result.success(null)
                        finishPanel()
                    }

                    else -> result.notImplemented()
                }
            }
        }
    }

    /// A second share while this Activity is alive replaces the first rather
    /// than stacking another panel — the manifest keeps this single-instance,
    /// so the newest link is simply the one shown.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)

        val text = extractSharedText(intent) ?: return
        pendingSharedText = text
        consumed = false

        // A second share into the live panel gets the same head start. A repeat
        // of the same link claims nothing new — see ExtractionRequests.
        startExtractionPrefetch(text)

        channel?.invokeMethod(METHOD_ON_NEW_SHARE, text)
    }

    /// Closes the panel without leaving Fetchy on the back stack, so the user
    /// lands back in the app they shared from.
    private fun finishPanel() {
        finish()
        // No enter/exit animation: the panel is a transient surface, and a
        // full Activity transition would read as leaving one app for another.
        overridePendingTransition(0, 0)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        engineChannels.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        engineChannels.detachActivity()
        super.onDestroy()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        flutterEngine.renderer.removeIsDisplayingFlutterUiListener(firstFrameListener)
        channel?.setMethodCallHandler(null)
        channel = null
        engineChannels.dispose()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    /// Accepts only a text share. Anything else — a stray launch, an image,
    /// an empty extra — leaves this null and Dart shows the "no link" state
    /// rather than an empty panel.
    private fun extractSharedText(intent: Intent?): String? {
        if (intent == null) return null
        if (intent.action != Intent.ACTION_SEND) return null
        if (intent.type?.startsWith("text/") != true) return null

        return try {
            intent.getStringExtra(Intent.EXTRA_TEXT)?.trim()?.takeIf { it.isNotEmpty() }
        } catch (throwable: Throwable) {
            // A malformed extra from another app must never crash the target.
            Log.w(TAG, "Could not read the shared text", throwable)
            null
        }
    }

    companion object {
        private const val TAG = "FetchyShare"

        /// TEMPORARY: FetchyTiming run id for the share launch timeline.
        private const val LAUNCH_RUN = "SHARE_LAUNCH"

        const val CHANNEL = "app.fetchy/share_panel"
        const val SHARE_ROUTE = "/share"

        private const val METHOD_GET_SHARED_TEXT = "getSharedText"
        private const val METHOD_CLOSE = "close"

        /// Native -> Dart: a new share arrived while the panel was open.
        private const val METHOD_ON_NEW_SHARE = "onNewShare"
    }
}
