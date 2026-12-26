package app.skibo.messenger

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity

/**
 * The screen. It shows the engine that [SkiboApplication] keeps running and
 * hands Dart what it was opened for: a link, a chat, or a call.
 */
class MainActivity : FlutterActivity() {
    private val platform get() = SkiboApplication.of(this).platform

    override fun getCachedEngineId(): String = SkiboApplication.ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        platform.attach(this)
        // A recreated activity, or one reopened from Recents, carries an
        // intent that was already handled.
        val fromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (savedInstanceState == null && !fromHistory) platform.fromIntent(this, intent)
    }

    override fun onStart() {
        super.onStart()
        platform.foreground(this)
        // On screen, Android lets Skibo start its service if an earlier start was refused.
        SkiboService.refresh(this)
        Background.check(this)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        platform.fromIntent(this, intent)
    }

    override fun onStop() {
        platform.background(this)
        super.onStop()
    }

    override fun onDestroy() {
        platform.detach(this)
        super.onDestroy()
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        @Suppress("DEPRECATION")
        super.onRequestPermissionsResult(code, permissions, results)
        platform.onPermissionResult(code, results)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(code, result, data)
        platform.onActivityResult(code, result == RESULT_OK, data)
    }
}
