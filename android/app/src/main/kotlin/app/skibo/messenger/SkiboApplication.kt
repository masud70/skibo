package app.skibo.messenger

import android.app.Application
import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * Skibo's Flutter engine lives here, not in the activity. Closing the screen
 * must not make the phone unreachable: the activity attaches to this engine
 * and leaves it running when it goes, and [SkiboService] keeps the process.
 */
class SkiboApplication : Application() {
    lateinit var engine: FlutterEngine
        private set
    lateinit var platform: Platform
        private set

    override fun onCreate() {
        super.onCreate()
        engine = FlutterEngine(this)
        platform = Platform(this, engine)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
        Background.watch(this)
    }

    companion object {
        const val ENGINE_ID = "skibo"
        fun of(context: Context) = context.applicationContext as SkiboApplication
    }
}
