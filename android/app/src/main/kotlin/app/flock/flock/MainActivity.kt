package app.flock.flock

import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

/** The screen. It borrows the app-wide engine and leaves it running when it closes. */
class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine = FlockEngine.get(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false
}
