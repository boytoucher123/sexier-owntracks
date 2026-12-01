package app.flock.flock

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * The one Flutter engine the app runs on. It belongs to the process, not to
 * the screen, so location sharing and the server connection keep going after
 * the screen is closed or swiped away from recent apps. (With Flutter's
 * default, closing the screen destroys the engine and sharing stops.)
 */
object FlockEngine {
    private const val ID = "flock"

    fun get(context: Context): FlutterEngine {
        FlutterEngineCache.getInstance().get(ID)?.let { return it }
        val app = context.applicationContext
        val engine = FlutterEngine(app)
        registerConfigChannel(app, engine)
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ID, engine)
        return engine
    }

    /** Answers Dart's questions about this build and the phone. Uses the app
     *  context so it works even when no screen is open. */
    private fun registerConfigChannel(app: Context, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "flock/config")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasGoogleMapsKey" -> result.success(hasMapsKey(app))
                    "isIgnoringBatteryOptimizations" -> result.success(isUnrestricted(app))
                    "requestIgnoreBatteryOptimizations" -> {
                        requestUnrestricted(app)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun hasMapsKey(app: Context): Boolean = try {
        val info = app.packageManager.getApplicationInfo(app.packageName, PackageManager.GET_META_DATA)
        !info.metaData?.getString("com.google.android.geo.API_KEY").isNullOrBlank()
    } catch (e: Exception) {
        false
    }

    private fun isUnrestricted(app: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = app.getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(app.packageName)
    }

    /** Asks to be left out of battery optimisation so updates keep coming while the phone sleeps. */
    @SuppressLint("BatteryLife")
    private fun requestUnrestricted(app: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        try {
            app.startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                    .setData(Uri.parse("package:${app.packageName}"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        } catch (e: Exception) {
            try {
                app.startActivity(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            } catch (ignored: Exception) {
            }
        }
    }
}
