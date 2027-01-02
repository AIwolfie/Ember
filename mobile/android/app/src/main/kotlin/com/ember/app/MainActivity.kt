package com.ember.app

import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import com.ryanheise.audioservice.AudioServicePlugin
import com.chaquo.python.Python
import com.chaquo.python.android.AndroidPlatform
import java.util.concurrent.Executors

private object PlaybackLockManager {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    @Synchronized
    fun setEnabled(context: Context, enabled: Boolean) {
        val appCtx = context.applicationContext
        if (enabled) {
            if (wakeLock == null) {
                val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Ember::PlaybackWakeLock")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (wakeLock?.isHeld == false) {
                wakeLock?.acquire()
            }

            if (wifiLock == null) {
                val wm = appCtx.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm?.createWifiLock(mode, "Ember::PlaybackWifiLock")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock?.isHeld == false) {
                wifiLock?.acquire()
            }
        } else {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
            if (wifiLock?.isHeld == true) {
                wifiLock?.release()
            }
        }
    }
}

class MainActivity: FlutterActivity() {
    private val CHANNEL = "com.example.ember/python"
    private val executor = Executors.newFixedThreadPool(6)
    private val searchExecutor = Executors.newFixedThreadPool(2)
    // Only accessed from worker threads. Importing Python can block a frame
    // even when a different thread is already loading this module.
    private val module by lazy {
        if (!Python.isStarted()) {
            Python.start(AndroidPlatform(applicationContext))
        }
        Python.getInstance().getModule("android_api")
    }
    // Reserve foreground capacity even when upcoming songs are being resolved or sockets stall.
    private val streamExecutor = Executors.newFixedThreadPool(4)
    private val preloadExecutor = Executors.newFixedThreadPool(2)

    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        return AudioServicePlugin.getFlutterEngine(context)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Python clients are thread-local. Warm workers in every pool so
        // the first tap or preload never pays cold-start module setup.
        repeat(4) {
            streamExecutor.execute {
                try {
                    module.callAttr("warmup", "stream")
                } catch (_: Exception) {}
            }
        }
        repeat(2) {
            preloadExecutor.execute {
                try {
                    module.callAttr("warmup", "stream")
                } catch (_: Exception) {}
            }
            searchExecutor.execute {
                try {
                    module.callAttr("warmup", "catalog")
                } catch (_: Exception) {}
            }
        }
    }

    override fun onDestroy() {
        if (isFinishing) {
            PlaybackLockManager.setEnabled(this, false)
            executor.shutdownNow()
            streamExecutor.shutdownNow()
            preloadExecutor.shutdownNow()
            searchExecutor.shutdownNow()
        }
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "set_playback_wakelock") {
                val enabled = call.argument<Boolean>("enabled") ?: false
                try {
                    PlaybackLockManager.setEnabled(this, enabled)
                    result.success(true)
                } catch (e: Exception) {
                    result.error("WAKELOCK_ERROR", e.message, null)
                }
                return@setMethodCallHandler
            }

            when (call.method) {
                "search" -> {
                    val query = call.argument<String>("query")
                    val filter = call.argument<String>("filter")
                    val worker = if (call.argument<Boolean>("interactive") == true) searchExecutor else executor
                    worker.execute {
                        try {
                            val res = module.callAttr("search_json", query, filter).toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "similar" -> {
                    val seedId = call.argument<String>("seedId")
                    executor.execute {
                        try {
                            val res = module.callAttr("similar_json", seedId).toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "top_artists" -> {
                    executor.execute {
                        try {
                            val res = module.callAttr("top_artists_json").toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "get_stream_url" -> {
                    val videoId = call.argument<String>("videoId")
                    val forceRefresh = call.argument<Boolean>("forceRefresh") ?: false
                    val worker = if (call.argument<Boolean>("preload") == true) preloadExecutor else streamExecutor
                    worker.execute {
                        try {
                            val res = module.callAttr("get_stream_url", videoId, forceRefresh).asMap()
                            val kotlinMap = res.mapKeys { it.key.toString() }.mapValues { it.value?.toString() }
                            runOnUiThread { result.success(kotlinMap) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "get_home" -> {
                    val recentIdsStr = call.argument<String>("recent_ids_str") ?: ""
                    executor.execute {
                        try {
                            val res = module.callAttr("get_home", recentIdsStr).toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "lyrics" -> {
                    val videoId = call.argument<String>("videoId") ?: ""
                    val title = call.argument<String>("title") ?: ""
                    val artist = call.argument<String>("artist") ?: ""
                    val duration = call.argument<String>("duration") ?: ""
                    executor.execute {
                        try {
                            val res = module.callAttr("lyrics", videoId, title, artist, duration)?.toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "get_artist_details" -> {
                    val browseId = call.argument<String>("browse_id")
                    executor.execute {
                        try {
                            val res = module.callAttr("get_artist_details", browseId)?.toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "import_playlist" -> {
                    val identifier = call.argument<String>("identifier")
                    executor.execute {
                        try {
                            val res = module.callAttr("import_playlist", identifier)?.toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "build_affinity_graph" -> {
                    val historyJson = call.argument<String>("history_json")
                    executor.execute {
                        try {
                            val res = module.callAttr("build_affinity_graph", historyJson)?.toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "analyze_taste_profile" -> {
                    val eventsJson = call.argument<String>("events_json") ?: "[]"
                    executor.execute {
                        try {
                            val res = module.callAttr("analyze_taste_profile", eventsJson)?.toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "related_tracks" -> {
                    val videoId = call.argument<String>("videoId") ?: ""
                    val limit = call.argument<Int>("limit") ?: 24
                    executor.execute {
                        try {
                            val res = module.callAttr("related_tracks_json", videoId, limit).toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                "mood_mix" -> {
                    val mood = call.argument<String>("mood") ?: ""
                    val limit = call.argument<Int>("limit") ?: 24
                    executor.execute {
                        try {
                            val res = module.callAttr("mood_mix_json", mood, limit).toString()
                            runOnUiThread { result.success(res) }
                        } catch (e: Exception) {
                            runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
