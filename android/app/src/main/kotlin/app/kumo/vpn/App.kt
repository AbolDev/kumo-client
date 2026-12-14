package app.kumo.vpn

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.os.Build
import androidx.core.content.getSystemService
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.SetupOptions
import java.io.File
import java.util.Locale

class App : Application() {
    override fun attachBaseContext(base: Context?) {
        super.attachBaseContext(base)
        instance = this
    }

    override fun onCreate() {
        super.onCreate()
        // Keeps the last crash in files/crash.log so it can be inspected without adb.
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            runCatching {
                File(filesDir, "crash.log").writeText(
                    "${java.util.Date()} ${thread.name}\n${android.util.Log.getStackTraceString(error)}",
                )
            }
            previous?.uncaughtException(thread, error)
        }
        // Why the system ended this app's process the last times (low memory, the battery manager, a crash of the core ...): the log
        // says it, so that a connection that went off by itself can be explained.
        runCatching { noteProcessExits() }
        // Exactly one launcher entry (the picked icon) must be enabled, or the app cannot be opened.
        AppIcons.ensure(this)
        // The list of widgets (Android 15+) shows the real widget; a failure only leaves the plain preview.
        runCatching { KumoWidget.publishPreviews(this) }
    }

    /** Puts into the log the ends of this app's process that the system recorded since the last time (Android 11 and later). */
    private fun noteProcessExits() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val am = getSystemService<ActivityManager>() ?: return
        val prefs = getSharedPreferences("exits", Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        // (Not older than three days: the first run of this version would otherwise tell what is long past.)
        val seen = maxOf(prefs.getLong("seen", 0L), now - 3 * 24 * 3600_000L)
        val fresh = am.getHistoricalProcessExitReasons(packageName, 0, 10).filter { it.timestamp > seen }.sortedBy { it.timestamp }
        val clock = java.text.SimpleDateFormat("MM-dd HH:mm:ss", Locale.US)
        for (e in fresh) {
            val why = when (e.reason) {
                1 -> "the app ended itself"
                2 -> "killed by a signal"
                3 -> "low memory"
                4 -> "crash (Java)"
                5 -> "crash (native: the core or a library)"
                6 -> "the app did not respond (ANR)"
                7 -> "failed to start"
                8 -> "a permission was changed"
                9 -> "too many resources used"
                10 -> "the user (recent apps, or the settings)"
                11 -> "the app was stopped by the user"
                12 -> "a service it depends on died"
                14 -> "frozen by the system (battery saving)"
                13 -> "other"
                else -> "unknown (${e.reason})"
            }
            val text = e.description?.takeIf { it.isNotBlank() }?.let { ": $it" }.orEmpty()
            VpnBridge.addCoreLog(
                if (e.reason == 10 || e.reason == 11 || e.reason == 1) 4 else 3,
                "The system recorded that Kumo's process (${e.processName}) ended at ${clock.format(java.util.Date(e.timestamp))}: $why, status ${e.status}$text",
            )
        }
        fresh.maxOfOrNull { it.timestamp }?.let { prefs.edit().putLong("seen", it).apply() }
    }

    /** The phone switched between light and dark: before Android 12 the widgets are painted again for it (later
     *  the launcher switches their colours itself). */
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (Build.VERSION.SDK_INT < 31) runCatching { KumoWidget.refreshAll(this) }
    }

    companion object {
        lateinit var instance: App
        val connectivity by lazy { instance.getSystemService<ConnectivityManager>()!! }
        val packageMgr by lazy { instance.packageManager }

        private var libboxReady = false

        /** libbox must be configured once per process before the first CommandServer. */
        @Synchronized
        fun ensureLibbox() {
            if (libboxReady) return
            val base = instance.filesDir.also { it.mkdirs() }
            // The core's log and cache hold the names of the sites visited: they stay in the app's own
            // private folder, not in the shared storage (older versions kept them there).
            val working = File(instance.filesDir, "core").also { it.mkdirs() }
            instance.getExternalFilesDir(null)?.let {
                runCatching {
                    File(it, "stderr.log").delete()
                    File(it, "cache.db").delete()
                }
            }
            val temp = instance.cacheDir.also { it.mkdirs() }
            Libbox.setLocale(Locale.getDefault().toLanguageTag().replace("-", "_"))
            Libbox.setup(
                SetupOptions().also {
                    it.basePath = base.path
                    it.workingPath = working.path
                    it.tempPath = temp.path
                    // golang/go#68760: needed on Android 9+ (and 7.x)
                    it.fixAndroidStack = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P ||
                        Build.VERSION.SDK_INT in Build.VERSION_CODES.N..Build.VERSION_CODES.N_MR1
                    it.logMaxLines = 100 // the core's log is not shown anywhere
                    it.debug = false
                },
            )
            Libbox.redirectStderr(File(working, "stderr.log").path)
            // On phones short of memory the core collects garbage much more often (more CPU,
            // far less RAM); elsewhere the default keeps the CPU and battery cost low.
            val am = instance.getSystemService<ActivityManager>()!!
            val mem = ActivityManager.MemoryInfo().also { am.getMemoryInfo(it) }
            Libbox.setMemoryLimit(am.isLowRamDevice || mem.totalMem < 3L * 1024 * 1024 * 1024)
            libboxReady = true
        }
    }
}
