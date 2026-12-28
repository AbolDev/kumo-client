package app.kumo.vpn

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager.NameNotFoundException
import android.content.pm.ServiceInfo
import android.net.NetworkCapabilities
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.Process
import android.system.OsConstants
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.nekohasekai.libbox.CommandClient
import io.nekohasekai.libbox.CommandClientHandler
import io.nekohasekai.libbox.CommandClientOptions
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.ConnectionEvents
import io.nekohasekai.libbox.ConnectionOwner
import io.nekohasekai.libbox.InterfaceUpdateListener
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.LocalDNSTransport
import io.nekohasekai.libbox.LogIterator
import io.nekohasekai.libbox.NetworkInterfaceIterator
import io.nekohasekai.libbox.Notification
import io.nekohasekai.libbox.OutboundGroupIterator
import io.nekohasekai.libbox.OverrideOptions
import io.nekohasekai.libbox.PlatformInterface
import io.nekohasekai.libbox.RoutePrefix
import io.nekohasekai.libbox.StatusMessage
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.SystemProxyStatus
import io.nekohasekai.libbox.TunOptions
import io.nekohasekai.libbox.WIFIState
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.Socket
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.InterfaceAddress
import java.net.NetworkInterface
import java.security.KeyStore
import java.util.Locale
import io.nekohasekai.libbox.NetworkInterface as LibboxNetworkInterface

/**
 * VpnService hosting the sing-box core (libbox). The platform glue follows the official
 * SagerNet/sing-box-for-android app (GPL-3.0), reduced to what a plain connect/disconnect needs.
 */
class BoxVpnService : VpnService(), PlatformInterface, CommandServerHandler {
    companion object {
        /** The core could not use the IPv6 address of the tunnel (the phone has no IPv6 for it). */
        fun isTunIpv6Failure(message: String?): Boolean =
            message != null && message.contains("starting tun stack") && message.contains("listen tcp6") &&
                message.contains("cannot assign requested address")

        /** The configuration with the IPv6 addresses and routes of the tunnel taken out. */
        fun withoutTunIpv6(content: String): String = try {
            val root = JSONObject(content)
            val inbounds = root.optJSONArray("inbounds")
            for (i in 0 until (inbounds?.length() ?: 0)) {
                val inbound = inbounds!!.getJSONObject(i)
                if (inbound.optString("type") != "tun") continue
                for (key in listOf("address", "route_address", "route_exclude_address")) {
                    val list = inbound.optJSONArray(key) ?: continue
                    val kept = org.json.JSONArray()
                    for (j in 0 until list.length()) if (!list.optString(j).contains(':')) kept.put(list.get(j))
                    inbound.put(key, kept)
                }
            }
            root.toString()
        } catch (_: Exception) {
            content
        }

        const val ACTION_STOP = "app.kumo.vpn.STOP"
        const val ACTION_RESTART = "app.kumo.vpn.RESTART"
        const val ACTION_CONNECT = "app.kumo.vpn.CONNECT"
        const val ACTION_PROXY = "app.kumo.vpn.PROXY"
        const val ACTION_STOP_PROXY = "app.kumo.vpn.STOP_PROXY"
        const val EXTRA_STANDBY_PATH = "standby_path"
        const val EXTRA_STANDBY_XRAY_PATH = "standby_xray_path"
        const val EXTRA_STANDBY_XRAY_PORT = "standby_xray_port"
        const val EXTRA_PROXY_PORT = "proxy_port"
        const val EXTRA_CONFIG_PATH = "config_path"
        const val EXTRA_SERVER_NAMES = "server_names"
        const val EXTRA_XRAY_CONFIG_PATH = "xray_config_path"
        const val EXTRA_XRAY_PORT = "xray_port"
        const val EXTRA_LEAD_CONFIG_PATHS = "lead_config_paths"
        const val EXTRA_LEAD_PORTS = "lead_ports"
        const val EXTRA_SHOW_SPEED = "show_speed"
        const val EXTRA_SHOW_VOLUME = "show_volume"
        const val EXTRA_SHOW_NAME = "show_name"
        const val EXTRA_KILL_SWITCH = "kill_switch"
        private const val TAG = "BoxVpnService"
        private const val CHANNEL_ID = "vpn"
        private const val NOTIFICATION_ID = 1

        // Tags used by the generated sing-box config (see singbox_config.dart):
        // a single server is "proxy", otherwise "proxy" is a urltest group over "server-<i>".
        private const val GROUP_TAG = "proxy"
        private const val SERVER_TAG_PREFIX = "server-"

        // Starting, stopping and restarting never overlap, not even between an old service
        // instance that is still shutting down and the new one that replaces it.
        private val lifecycle = Mutex()

        // The core of a connection the user ended may still be closing in the background (its own
        // close has no time limit): the next core waits for it a while before it starts.
        @Volatile private var closing: CompletableDeferred<Unit>? = null

        // The limits of the connection that runs, set by the app (see setLimits): a time to disconnect at
        // (epoch ms, 0 = none) and the data left for today (bytes; only when limitCapOn). They live here so
        // that they hold while the app's screen is closed and its own timers are gone.
        @Volatile private var limitStopAt = 0L
        @Volatile private var limitCapOn = false
        @Volatile private var limitCapLeft = 0L
        // The totals the data left is counted from: -1 until the next sample of the core sets them.
        @Volatile private var limitLastTotal = -1L

        /** The app moved the connection that runs to the server [name]: the notification and the usage go by it. */
        fun serverSwitched(name: String) {
            val service = live ?: return
            service.serverNames = listOf(name)
            service.currentName = name
            VpnBridge.serverName = name
            service.refreshNotification()
        }

        /** Sets (or, with stopAt 0 and capLeft < 0, clears) the sleep timer and the daily data cap. */
        fun setLimits(stopAt: Long, capLeft: Long) {
            limitStopAt = stopAt
            limitCapOn = capLeft >= 0
            limitCapLeft = if (capLeft >= 0) capLeft else 0L
            limitLastTotal = -1L
        }

        /** Called with the totals of the connection that runs (this service's, or OpenVPN's): why it has to end now ("timer" or
         *  "cap"), or null. Said once: the stop that follows takes a moment, and samples keep coming until then. */
        fun limitReached(total: Long): String? {
            val stopAt = limitStopAt
            var reason: String? = null
            if (stopAt > 0 && System.currentTimeMillis() >= stopAt) {
                reason = "timer"
            } else if (limitCapOn) {
                val last = limitLastTotal
                limitLastTotal = total
                if (last >= 0) {
                    // A total that went down means the core was started again: what it counts is new.
                    limitCapLeft -= if (total >= last) total - last else total
                    if (limitCapLeft <= 0) reason = "cap"
                }
            }
            if (reason != null) {
                limitStopAt = 0L
                limitCapOn = false
            }
            return reason
        }

        // How long a disconnect waits for the core to close before it is shown as done.
        private const val QUICK_CLOSE_MS = 1_500L
        private const val CLOSING_WAIT_MS = 1_000L

        // The instance that owns the process-wide VPN state.
        @Volatile private var live: BoxVpnService? = null
    }

    // An exception nobody catches inside a coroutine would take the whole app down.
    private val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.IO +
            CoroutineExceptionHandler { _, e -> Log.e(TAG, "background task failed", e) },
    )
    private var commandServer: CommandServer? = null
    @Volatile private var commandClient: CommandClient? = null
    private var tunFd: ParcelFileDescriptor? = null
    private var configPath: String? = null

    // XHTTP servers run in a separate Xray process that sing-box reaches over local SOCKS.
    private var xrayConfigPath: String? = null
    private var xrayPort = 0
    @Volatile private var xrayProcess: java.lang.Process? = null
    /** OpenVPN, when the helper is the tunnel of OpenVPN (see OvpnHelper). */
    @Volatile private var ovpnHelper: OvpnHelper? = null
    /** The other helpers, nearer you in a chain than the first, nearest first (see ChainPlan.leads): configurations, ports, programs. */
    private var leadConfigPaths: List<String> = emptyList()
    private var leadPorts = IntArray(0)
    @Volatile private var leadProcesses: Array<java.lang.Process?> = emptyArray()
    @Volatile private var leadOvpnHelpers: Array<OvpnHelper?> = emptyArray()
    @Volatile private var xrayStopping = false

    // What the notification shows.
    private var serverNames: List<String> = emptyList()
    @Volatile private var currentName: String? = null
    @Volatile private var speedText: String? = null
    @Volatile private var showSpeed = true
    @Volatile private var showVolume = false
    @Volatile private var showName = true

    // Kill switch: after an unexpected stop this empty VPN swallows all traffic.
    private var killSwitch = false

    /** True once this connection was up; cleared when the user ends it. The kill switch only guards a connection that was up. */
    @Volatile
    private var everStarted = false
    private var blockFd: ParcelFileDescriptor? = null

    // Why the next stop happens, when it was not the user's own doing.
    @Volatile private var stopReason: String? = null

    // Keep-the-proxy mode: after the tunnel stops (or on request) only the local proxy runs, from a
    // configuration without a tunnel. The paths are given with the connection or with the request.
    private var standbyPath: String? = null
    private var standbyXrayPath: String? = null
    private var standbyXrayPort = 0
    private var proxyPort = 0
    @Volatile private var proxyMode = false

    /** The id of the newest start request this instance was given (0: none yet). */
    @Volatile private var lastStartId = 0

    override fun onCreate() {
        super.onCreate()
        live = this
    }

    override fun onStartCommand(startIntent: Intent?, flags: Int, startId: Int): Int {
        // The newest request this instance has been given: the service is stopped only when no newer one has come (see
        // stopForegroundAndSelf), or a Connect that arrives while a disconnect finishes would find the service gone
        // and Android would end the app ("did not then call Service.startForeground()").
        lastStartId = startId
        when (startIntent?.action) {
            ACTION_STOP -> {
                stopVpn()
                return START_NOT_STICKY
            }
            ACTION_RESTART -> {
                restartVpn()
                return START_NOT_STICKY
            }
            ACTION_STOP_PROXY -> {
                stopProxy()
                return START_NOT_STICKY
            }
            ACTION_PROXY -> {
                startProxyRequest(startIntent)
                return START_NOT_STICKY
            }
        }
        // The Connect button of the "not connected" notification repeats the last connection, and so
        // does the system when it starts the service itself: "Always-on VPN" (after the phone starts
        // and whenever the connection is lost) and its "Block connections without VPN" setting.
        // And so does the system when it starts the service again after it ended the process of the app (low memory, the battery
        // manager of the maker): a start with no intent at all, asked for by START_STICKY below; only when the connection was up and
        // nobody ended it (see [resumeAfterKill]).
        val resume = startIntent == null && resumeAfterKill()
        val intent = if (resume || startIntent?.action == ACTION_CONNECT || startIntent?.action == VpnService.SERVICE_INTERFACE) {
            showForegroundSafely()
            VpnControl.lastStartIntent(this) ?: run {
                if (proxyMode) {
                    // Nothing to repeat from here: the proxy that is kept running goes on (ending the service would leave its core
                    // running with nobody to stop it).
                    runCatching { showProxyForeground() }
                    return START_NOT_STICKY
                }
                stopForegroundAndSelf()
                IdleNotification.show(this)
                return START_NOT_STICKY
            }
        } else {
            startIntent
        }
        val path = intent?.getStringExtra(EXTRA_CONFIG_PATH)
        // Every startForegroundService() must be answered by startForeground(), even when the
        // request is ignored or carries nothing to start (no configuration path), or Android kills the app
        // for it ("did not then call Service.startForeground()").
        showForegroundSafely()
        if (path == null || VpnBridge.status == VpnBridge.STARTING || VpnBridge.status == VpnBridge.STARTED ||
            VpnBridge.status == VpnBridge.STOPPING
        ) {
            if (VpnBridge.status == VpnBridge.STOPPED || VpnBridge.status == VpnBridge.ERROR) {
                stopForegroundAndSelf()
                IdleNotification.show(this)
            }
            return START_NOT_STICKY
        }
        configPath = path
        xrayConfigPath = intent.getStringExtra(EXTRA_XRAY_CONFIG_PATH)
        xrayPort = intent.getIntExtra(EXTRA_XRAY_PORT, 0)
        leadConfigPaths = intent.getStringArrayListExtra(EXTRA_LEAD_CONFIG_PATHS).orEmpty()
        leadPorts = intent.getIntArrayExtra(EXTRA_LEAD_PORTS) ?: IntArray(0)
        if (leadPorts.size != leadConfigPaths.size) leadConfigPaths = emptyList()
        leadProcesses = arrayOfNulls(leadConfigPaths.size)
        leadOvpnHelpers = arrayOfNulls(leadConfigPaths.size)
        showSpeed = intent.getBooleanExtra(EXTRA_SHOW_SPEED, true)
        showVolume = intent.getBooleanExtra(EXTRA_SHOW_VOLUME, false)
        showName = intent.getBooleanExtra(EXTRA_SHOW_NAME, true)
        killSwitch = intent.getBooleanExtra(EXTRA_KILL_SWITCH, false)
        readStandby(intent)
        serverNames = intent?.getStringArrayListExtra(EXTRA_SERVER_NAMES) ?: emptyList()
        currentName = if (serverNames.size == 1) serverNames[0] else null
        speedText = null
        VpnBridge.engine = "singbox"
        VpnBridge.update(VpnBridge.STARTING)
        showForegroundSafely()
        scope.launch {
            lifecycle.withLock {
                // Ended while it waited for its turn: the proxy that the stop brought back stays.
                if (VpnBridge.status != VpnBridge.STARTING) return@withLock
                // The proxy that was kept running holds the same port: it gives way to the tunnel.
                if (proxyMode) {
                    shutDown()
                    proxyMode = false
                    VpnBridge.setStandby(false)
                }
                startVpn(path)
            }
        }
        // Sticky: if the system ends the process while the connection is up, it starts the service again (with no intent), and the
        // connection is brought back (see [resumeAfterKill]). A stop clears the mark, so a stopped service is not started again.
        return START_STICKY
    }

    /**
     * Whether a start with no intent is the system bringing back a connection that it ended with the process: the mark that the
     * connection was up is still there (every stop, the user's or an error's, clears it), and it was not done more than 3 times in
     * 10 minutes (a connection that dies at once, again and again, is not for the phone to keep trying).
     */
    private fun resumeAfterKill(): Boolean {
        val p = getSharedPreferences("resume", MODE_PRIVATE)
        if (!p.getBoolean("up", false)) return false
        val now = System.currentTimeMillis()
        val tries = (p.getString("tries", "") ?: "").split(',').mapNotNull { it.toLongOrNull() }.filter { now - it < 10 * 60_000L }
        if (tries.size >= 3) {
            p.edit().putBoolean("up", false).apply()
            VpnBridge.addCoreLog(2, "The system ended Kumo's process again and again: the connection is not brought back.")
            return false
        }
        p.edit().putString("tries", (tries + now).joinToString(",")).apply()
        VpnBridge.addCoreLog(3, "The system ended Kumo's process while the connection was up: it is brought back.")
        return true
    }

    /** The mark that the connection is up and is to be brought back if the system ends the process (see [resumeAfterKill]). */
    private fun markUp(up: Boolean) {
        getSharedPreferences("resume", MODE_PRIVATE).edit().putBoolean("up", up).apply()
    }

    private fun readStandby(intent: Intent) {
        standbyPath = intent.getStringExtra(EXTRA_STANDBY_PATH)
        standbyXrayPath = intent.getStringExtra(EXTRA_STANDBY_XRAY_PATH)
        standbyXrayPort = intent.getIntExtra(EXTRA_STANDBY_XRAY_PORT, 0)
        proxyPort = intent.getIntExtra(EXTRA_PROXY_PORT, 0)
    }

    /** The app asks for the proxy alone (nothing is connected). */
    private fun startProxyRequest(intent: Intent) {
        readStandby(intent)
        val idle = VpnBridge.status == VpnBridge.STOPPED || VpnBridge.status == VpnBridge.ERROR
        // Every startForegroundService() must be answered by startForeground().
        runCatching { if (idle) showProxyForeground() else showForeground() }.onFailure {
            Log.e(TAG, "startForeground failed", it)
            bareForeground()
        }
        if (!idle || standbyPath == null) {
            if (idle) stopForegroundAndSelf()
            return
        }
        scope.launch {
            lifecycle.withLock {
                if (proxyMode) {
                    shutDown()
                    proxyMode = false
                    VpnBridge.setStandby(false)
                }
                startProxy()
            }
        }
    }

    /** Runs with [lifecycle] held. Starts the core with the configuration that has no tunnel. */
    private suspend fun startProxy() {
        val path = standbyPath ?: return
        if (VpnBridge.status != VpnBridge.STOPPED && VpnBridge.status != VpnBridge.ERROR) return
        awaitClosing()
        VpnBridge.closeGate()
        try {
            App.ensureLibbox()
            val content = RuleSetGuard.withoutMissing(File(path).readText())
            require(content.isNotBlank()) { "empty configuration" }
            standbyXrayPath?.let {
                xrayPort = standbyXrayPort
                startXray(it)
            }
            DefaultNetworkMonitor.start()
            val server = CommandServer(this, this)
            server.start()
            commandServer = server
            startCore(server, content)
            proxyMode = true
            VpnBridge.setStandby(true)
            // The speed and the totals of the proxy that is kept up go to the app too (shown on its home screen).
            startStatsClient()
        } catch (e: Throwable) {
            Log.e(TAG, "proxy start failed", e)
            teardown()
            proxyMode = false
            VpnBridge.setStandby(false)
            stopForegroundAndSelf()
            IdleNotification.show(this)
        } finally {
            VpnBridge.openGate()
        }
    }

    private fun stopProxy() {
        if (!proxyMode) {
            if (VpnBridge.status == VpnBridge.STOPPED || VpnBridge.status == VpnBridge.ERROR) {
                stopForegroundAndSelf()
            }
            return
        }
        scope.launch {
            lifecycle.withLock {
                if (!proxyMode) return@withLock
                shutDown()
                proxyMode = false
                VpnBridge.setStandby(false)
            }
            // Only when no tunnel was started in the meantime.
            if (!proxyMode && (VpnBridge.status == VpnBridge.STOPPED || VpnBridge.status == VpnBridge.ERROR)) {
                stopForegroundAndSelf()
                IdleNotification.show(this@BoxVpnService)
            }
        }
    }

    private fun proxyNotification(): android.app.Notification {
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, KumoActivity::class.java).setFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
            PendingIntent.FLAG_IMMUTABLE,
        )
        fun action(requestCode: Int, name: String) = PendingIntent.getService(
            this, requestCode,
            Intent(this, BoxVpnService::class.java).setAction(name),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Kumo")
            .setContentText(getString(R.string.notif_proxy, if (proxyPort > 0) proxyPort else 2080))
            .setSmallIcon(R.drawable.ic_notification)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(open)
            .addAction(0, getString(R.string.notif_connect), action(3, ACTION_CONNECT))
            .addAction(0, getString(R.string.notif_stop_proxy), action(4, ACTION_STOP_PROXY))
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun showProxyForeground() {
        IdleNotification.cancel(this)
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, getString(R.string.notif_channel), NotificationManager.IMPORTANCE_LOW),
            )
        }
        enterForeground(
            proxyNotification(),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE, ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED,
        )
    }

    /**
     * Puts the service in the foreground with [notification]. On Android 14 and later the type matters and a phone may refuse
     * one of those the service declares (a SecurityException): the next is tried, and last the call with no type (the ones of
     * the manifest). Only when all of them fail does it throw, so a refusal of one type never leaves a service that was
     * started with startForegroundService() unanswered.
     */
    private fun enterForeground(notification: android.app.Notification, vararg types: Int) {
        var failure: Throwable? = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            for (type in types) {
                try {
                    startForeground(NOTIFICATION_ID, notification, type)
                    return
                } catch (e: Throwable) {
                    Log.w(TAG, "startForeground with type $type was refused", e)
                    failure = e
                }
            }
        }
        try {
            startForeground(NOTIFICATION_ID, notification)
        } catch (e: Throwable) {
            throw failure ?: e
        }
    }

    /** [showForeground] for a place that must not throw: a refusal is logged (the next start request answers again). */
    private fun showForegroundSafely() {
        runCatching { showForeground() }.onFailure {
            Log.e(TAG, "startForeground failed", it)
            bareForeground()
        }
    }

    /**
     * The last answer to a startForegroundService(): when the full notification could not be built or shown (a resource, a
     * PendingIntent, the channel, a refused type), a bare one with nothing but the icon and the name is tried, so that the
     * request is answered whatever went wrong before ("did not then call Service.startForeground()" ends the whole app).
     */
    private fun bareForeground() {
        runCatching {
            val nm = getSystemService(NotificationManager::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                runCatching {
                    nm.createNotificationChannel(
                        NotificationChannel(CHANNEL_ID, "Kumo", NotificationManager.IMPORTANCE_LOW),
                    )
                }
            }
            val bare = NotificationCompat.Builder(this, CHANNEL_ID)
                .setContentTitle("Kumo")
                .setSmallIcon(R.drawable.ic_notification)
                .setOngoing(true)
                .build()
            enterForeground(
                bare,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE, ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED,
            )
        }.onFailure { Log.e(TAG, "the bare startForeground failed too", it) }
    }

    // ---- notification ----------------------------------------------------------

    private fun buildNotification(): android.app.Notification {
        val connecting = VpnBridge.status != VpnBridge.STARTED
        val title = if (showName) (currentName ?: getString(R.string.notif_auto)) else "Kumo"
        val text = if (connecting) getString(R.string.notif_connecting) else speedText ?: ""

        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, KumoActivity::class.java).setFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
            PendingIntent.FLAG_IMMUTABLE,
        )
        fun action(requestCode: Int, name: String) = PendingIntent.getService(
            this, requestCode,
            Intent(this, BoxVpnService::class.java).setAction(name),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_notification)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setContentIntent(open)
            .addAction(0, getString(R.string.notif_disconnect), action(1, ACTION_STOP))
            .addAction(0, getString(R.string.notif_restart), action(2, ACTION_RESTART))
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    private fun showForeground() {
        IdleNotification.cancel(this)
        val nm = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, getString(R.string.notif_channel), NotificationManager.IMPORTANCE_LOW),
            )
        }
        enterForeground(
            buildNotification(),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
        )
    }

    private fun refreshNotification() {
        // A late stats callback must not bring the notification back after the VPN was stopped.
        if (VpnBridge.status != VpnBridge.STARTED && VpnBridge.status != VpnBridge.STARTING) return
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, buildNotification())
    }

    private fun formatSpeed(bytesPerSecond: Long): String = when {
        bytesPerSecond >= 1L shl 20 -> String.format(Locale.US, "%.1f MB/s", bytesPerSecond / 1048576.0)
        bytesPerSecond >= 1L shl 10 -> String.format(Locale.US, "%d KB/s", bytesPerSecond / 1024)
        else -> String.format(Locale.US, "%d B/s", bytesPerSecond)
    }

    private fun formatSize(bytes: Long): String = when {
        bytes >= 1L shl 30 -> String.format(Locale.US, "%.2f GB", bytes / 1073741824.0)
        bytes >= 1L shl 20 -> String.format(Locale.US, "%.1f MB", bytes / 1048576.0)
        bytes >= 1L shl 10 -> String.format(Locale.US, "%d KB", bytes / 1024)
        else -> String.format(Locale.US, "%d B", bytes)
    }

    /** Maps a sing-box outbound tag back to the name of the server it was built from. */
    private fun nameForTag(tag: String): String? = when {
        tag == GROUP_TAG -> serverNames.firstOrNull()
        tag.startsWith(SERVER_TAG_PREFIX) -> tag.removePrefix(SERVER_TAG_PREFIX).toIntOrNull()?.let { serverNames.getOrNull(it) }
        else -> null
    }

    /** Live speed and the server picked by the automatic group, read from the core's command server. */
    private inner class StatsHandler : CommandClientHandler {
        override fun connected() {}

        override fun disconnected(message: String?) {}

        override fun setDefaultLogLevel(level: Int) {}

        override fun clearLogs() {}

        // What the core says while the connection runs is kept for the log of the app (it takes it from the bridge).
        override fun writeLogs(messageList: LogIterator?) {
            val list = messageList ?: return
            runCatching {
                while (list.hasNext()) {
                    val entry = list.next() ?: continue
                    VpnBridge.addCoreLog(entry.level, entry.message ?: "")
                }
            }
        }

        override fun writeStatus(message: StatusMessage) {
            if (!message.trafficAvailable) return
            VpnBridge.serverName = currentName ?: getString(R.string.notif_auto)
            VpnBridge.traffic(
                message.uplink, message.downlink, message.uplinkTotal, message.downlinkTotal,
                // the same name the app files its statistics under: the server the automatic group
                // is using now, else the only server, else "Automatic"
                currentName ?: (if (serverNames.size == 1) serverNames[0] else "Automatic"),
            )
            // The proxy that is kept up with no tunnel: the app shows its numbers, but the limits (of a
            // connection) and the notification of a connection are not for it.
            if (proxyMode) return
            checkLimits(message.uplinkTotal + message.downlinkTotal)
            if (!showSpeed && !showVolume) return
            val parts = ArrayList<String>()
            if (showSpeed) parts.add("↓ ${formatSpeed(message.downlink)}   ↑ ${formatSpeed(message.uplink)}")
            if (showVolume) parts.add("Σ ↓ ${formatSize(message.downlinkTotal)}   ↑ ${formatSize(message.uplinkTotal)}")
            val text = parts.joinToString("  ·  ")
            // With the screen off nobody reads the notification: redrawing it every second only
            // wakes the phone's UI process, which adds up to heat and battery use.
            val screenOn = getSystemService(PowerManager::class.java).isInteractive
            if (text == speedText || !screenOn) return
            speedText = text
            refreshNotification()
        }

        override fun writeGroups(message: OutboundGroupIterator?) {
            if (message == null) return
            while (message.hasNext()) {
                val group = message.next()
                if (group.tag == GROUP_TAG && group.type == "urltest") {
                    val name = nameForTag(group.selected)
                    if (name != null && name != currentName) {
                        currentName = name
                        refreshNotification()
                    }
                }
            }
        }

        override fun initializeClashMode(modeList: StringIterator, currentMode: String) {}

        override fun updateClashMode(newMode: String) {}

        override fun writeConnectionEvents(events: ConnectionEvents?) {}
    }

    /** Called with the totals of the core every second: ends the connection when the sleep timer is out or the
     *  data of today is used up. The app is told why ("timer" or "cap") through the stop reason. */
    private fun checkLimits(total: Long) {
        val reason = limitReached(total) ?: return
        Log.i(TAG, "a limit is reached: $reason")
        stopReason = reason
        stopVpn()
    }

    @Synchronized
    private fun startStatsClient() {
        if (commandClient != null) return
        val options = CommandClientOptions()
        options.addCommand(Libbox.CommandStatus)
        options.addCommand(Libbox.CommandGroup)
        options.addCommand(Libbox.CommandLog)
        options.statusInterval = 1_000_000_000L // 1 second, in nanoseconds
        val client = CommandClient(StatsHandler(), options)
        try {
            client.connect()
            commandClient = client
        } catch (e: Exception) {
            // The notification still works, it just won't show live speed.
            Log.w(TAG, "stats client failed", e)
        }
    }

    @Synchronized
    private fun stopStatsClient() {
        runCatching { commandClient?.disconnect() }
        commandClient = null
    }

    // ---- lifecycle -----------------------------------------------------------------

    /** Runs with [lifecycle] held. A stop that arrived while this was queued wins. */
    private suspend fun startVpn(path: String) {
        if (VpnBridge.status != VpnBridge.STARTING) return
        awaitClosing()
        if (VpnBridge.status != VpnBridge.STARTING) return
        VpnBridge.closeGate()
        try {
            App.ensureLibbox()
            val content = RuleSetGuard.withoutMissing(File(path).readText())
            require(content.isNotBlank()) { "empty configuration" }
            // The other helpers first, nearest you first: each may be told to go through the one before (over the core, which starts
            // last).
            leadConfigPaths.forEachIndexed { i, path -> xrayStopping = false; startXrayOnce(path, lead = i) }
            xrayConfigPath?.let { startXray(it) }
            // A stop that came while Xray was starting: the core is not started at all (its teardown follows).
            if (VpnBridge.status != VpnBridge.STARTING) return
            DefaultNetworkMonitor.start()
            val server = CommandServer(this, this)
            server.start()
            commandServer = server
            startCore(server, content)
            if (VpnBridge.status != VpnBridge.STARTING) return // stopped meanwhile: its teardown follows
            VpnBridge.update(VpnBridge.STARTED)
            everStarted = true
            markUp(true)
            refreshNotification()
            startStatsClient()
        } catch (e: Throwable) {
            Log.e(TAG, "start failed", e)
            markUp(false)
            teardown()
            // A connection that was up and could not be brought back (a reconnect that failed) must not
            // leave the traffic going out in the open: with the kill switch on, the block stays.
            val blocked = killSwitch && everStarted && !proxyMode && engageBlock()
            VpnBridge.update(
                VpnBridge.ERROR,
                (e.message ?: e.toString()) + if (blocked) ": internet blocked (kill switch)" else "",
            )
            if (!blocked) {
                stopForegroundAndSelf()
                IdleNotification.show(this)
            }
        } finally {
            VpnBridge.openGate()
        }
    }

    /** Runs with [lifecycle] held. [quick]: the user ends the connection, so nothing that can be
     *  left to finish in the background is waited for (see [teardown]). */
    private suspend fun shutDown(quick: Boolean = false) {
        // The limits belong to the connection that ends: a later one (the tile, the boot) starts with none
        // until the app sets them.
        setLimits(0L, -1L)
        VpnBridge.closeGate(if (quick) 0 else 3_000)
        try {
            teardown(quick)
        } finally {
            VpnBridge.openGate()
        }
    }

    /** Runs with [lifecycle] held, before a core starts: the core of the last connection must be gone. */
    private suspend fun awaitClosing() {
        val c = closing ?: return
        // Only a moment: the user must not wait for a core that closes slowly (open connections, lookups).
        // The next core can listen on the proxy ports while that one still holds them (the configuration
        // has "reuse_addr"), and a port that is taken all the same is tried again in [startCore].
        val done = withTimeoutOrNull(CLOSING_WAIT_MS) { c.await() }
        if (done == null) Log.w(TAG, "the last core is still closing: the next one starts beside it")
        else if (closing === c) closing = null
    }

    /** Starts the core. When a port is still held by the core of the last connection, which is closing in
     *  the background, that one is waited for and the start is tried once more. */
    private suspend fun startCore(server: CommandServer, content: String) {
        try {
            server.startOrReloadService(content, OverrideOptions())
        } catch (e: Throwable) {
            // The phone gave the tunnel no IPv6 address ("listen tcp6 [fdfe:..]:0: cannot assign requested
            // address"): the same configuration without the IPv6 address of the tunnel.
            if (isTunIpv6Failure(e.message)) {
                Log.w(TAG, "the tunnel has no IPv6: starting without it", e)
                server.startOrReloadService(withoutTunIpv6(content), OverrideOptions())
                return
            }
            val c = closing
            if (c == null || e.message?.contains("address already in use") != true) throw e
            Log.w(TAG, "a port is still held by the last core: waiting for it", e)
            withTimeoutOrNull(12_000) { c.await() }
            if (closing === c) closing = null
            server.startOrReloadService(content, OverrideOptions())
        }
    }

    /** Process.isAlive() exists from Android 8 (API 26); before it, a finished process is the one that gives an exit value. */
    private fun isAlive(p: java.lang.Process): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) p.isAlive else try { p.exitValue(); false } catch (_: IllegalThreadStateException) { true }

    private fun stopVpn() {
        markUp(false) // ended on purpose (or by the system's revoke, or a limit): not to be brought back
        // (Only the proxy runs. While a connection is being made over it, it is that connection that is ended.)
        if (proxyMode && VpnBridge.status != VpnBridge.STARTING && VpnBridge.status != VpnBridge.STOPPING) {
            stopProxy()
            return
        }
        if (VpnBridge.status == VpnBridge.STOPPED || VpnBridge.status == VpnBridge.STOPPING) {
            if (VpnBridge.status == VpnBridge.STOPPED) {
                stopForegroundAndSelf()
                // Said again: the app may be showing "Disconnecting" for a connection that never got here.
                VpnBridge.update(VpnBridge.STOPPED, VpnBridge.lastError)
            }
            return
        }
        everStarted = false // the user (or the app) ended it: nothing to guard
        VpnBridge.update(VpnBridge.STOPPING)
        scope.launch {
            lifecycle.withLock {
                shutDown(quick = true)
                if (proxyMode) {
                    proxyMode = false
                    VpnBridge.setStandby(false)
                }
            }
            // With the proxy kept running the service stays: only the tunnel ends.
            if (standbyPath != null) {
                runCatching { showProxyForeground() }
                VpnBridge.update(VpnBridge.STOPPED, stopReason)
                stopReason = null
                lifecycle.withLock { startProxy() }
                return@launch
            }
            // The service is released first: a new connection requested the moment the status
            // turns "stopped" must find a service that is already going away, not this one.
            stopForegroundAndSelf()
            // "revoked" tells the app that another VPN app or the system ended the connection.
            VpnBridge.update(VpnBridge.STOPPED, stopReason)
            stopReason = null
            IdleNotification.show(this@BoxVpnService)
        }
    }

    /** Reconnects with the same configuration (the automatic group picks a server again). */
    private fun restartVpn() {
        val path = configPath ?: return
        if (VpnBridge.status != VpnBridge.STARTED) return
        VpnBridge.update(VpnBridge.STARTING)
        speedText = null
        if (serverNames.size != 1) currentName = null
        refreshNotification()
        scope.launch {
            lifecycle.withLock {
                shutDown()
                startVpn(path)
            }
        }
    }

    // ---- Xray (XHTTP) -------------------------------------------------------------

    /**
     * Starts the Xray executable (shipped as libxray.so so Android extracts it into the native
     * library directory) with a local SOCKS inbound. While it runs this app is kept out of the
     * VPN (see openTun), so Xray reaches the server directly and does not loop into the tunnel.
     */
    private fun startXray(configFile: String) {
        try {
            startXrayOnce(configFile)
        } catch (e: IllegalStateException) {
            // The Xray of the last connection may still be letting go of the port: once more, a moment later.
            if (e.message?.contains("address already in use") != true) throw e
            Log.w(TAG, "the Xray port is still held: trying once more", e)
            // (Only this helper: a second one, already up, stays.)
            xrayStopping = true
            ovpnHelper?.let { runCatching { it.stop() } }
            ovpnHelper = null
            xrayProcess?.destroy()
            xrayProcess = null
            Thread.sleep(1500)
            startXrayOnce(configFile)
        }
    }

    /** [lead]: which of the other helpers this is (see leadConfigPaths); -1 for the first one. */
    private fun startXrayOnce(configFile: String, lead: Int = -1) {
        val config = JSONObject(File(configFile).readText())
        // The configuration of kumo-dns (a DNS tunnel, or SSH over a transport of its own) has a tunnel and a SOCKS5 port, and
        // no outbounds: its program is carried the way Xray's is, and it reads the addresses it is given itself.
        val dnsTunnel = config.has("mode") && config.has("listen")
        val exe = File(applicationInfo.nativeLibraryDir, if (dnsTunnel) "libkumodns.so" else "libxray.so")
        require(exe.exists()) { (if (dnsTunnel) "kumo-dns" else "xray") + " binary is missing" }
        if (!dnsTunnel) {
            // (A WireGuard server crashed Xray on a phone with a 32-bit processor until the Xray of the app was
            // built with tools/xray_patch/capget.patch: the check for a kernel TUN wrote past its buffer.)
            resolveXrayConfig(config)
        }
        // OpenVPN as a helper (mode "openvpn"): kumo-dns makes the SOCKS5 port of its tunnel, and OpenVPN is started beside it
        // (see OvpnHelper). The part of the configuration that is OpenVPN's is taken out before it is written back.
        val ovpn = if (config.optString("mode") == "openvpn") OvpnHelper.prepare(this, config, if (lead >= 0) "lead$lead" else "helper") else null
        File(configFile).writeText(config.toString())

        xrayStopping = false
        startHelperProcess(exe, configFile, lead)
        if (ovpn != null) {
            val dns = if (lead >= 0) leadProcesses[lead] else xrayProcess
            val helper = OvpnHelper(this, ovpn.configPath, ovpn.tunSocket, ovpn.user, ovpn.password, ovpn.keyPassword, ovpn.tag) { reason ->
                // OpenVPN ended on its own: its port leads nowhere now, so the helper is ended too, which ends the connection
                // the way a helper that stops does.
                Log.e(TAG, reason)
                VpnBridge.addCoreLog(2, reason)
                if ((xrayProcess === dns || leadProcesses.any { it === dns }) && !xrayStopping) runCatching { dns?.destroy() }
            }
            if (lead >= 0) leadOvpnHelpers[lead] = helper else ovpnHelper = helper
            // Through servers before it: the core that reaches them starts after this, so OpenVPN is not waited for (it tries
            // again until the core's port answers).
            helper.start(wait = !ovpn.throughCore)
        }
    }

    /** Go's resolver cannot read Android's DNS settings, so the server name of an Xray configuration is resolved here. */
    private fun resolveXrayConfig(config: JSONObject) {
        val outbounds = config.getJSONArray("outbounds")
        // One server: a name that is not found ends the start, with a message that says so. In a chain (the servers of it are
        // outbounds after the first) the name is left as it is: the server before it may look it up.
        fun resolve(host: String): String =
            if (outbounds.length() == 1) InetAddress.getByName(host).hostAddress ?: host
            else runCatching { InetAddress.getByName(host).hostAddress }.getOrNull() ?: host
        for (n in 0 until outbounds.length()) {
            val settings = outbounds.getJSONObject(n).optJSONObject("settings") ?: continue
            if (settings.has("address") && settings.has("port")) {
                settings.put("address", resolve(settings.getString("address")))
            }
            // WireGuard: the peers hold "host:port"
            val peers = settings.optJSONArray("peers")
            for (i in 0 until (peers?.length() ?: 0)) {
                val peer = peers!!.getJSONObject(i)
                val endpoint = peer.optString("endpoint")
                val colon = endpoint.lastIndexOf(':')
                if (colon > 0 && !endpoint.startsWith("[")) {
                    val address = resolve(endpoint.substring(0, colon))
                    peer.put("endpoint", (if (address.contains(':')) "[$address]" else address) + endpoint.substring(colon))
                }
            }
        }
        // A loopback relay (plain VLESS) carries the real server address on its inbound.
        val inbounds = config.optJSONArray("inbounds")
        for (i in 0 until (inbounds?.length() ?: 0)) {
            val inbound = inbounds!!.getJSONObject(i)
            if (inbound.optString("protocol") == "dokodemo-door") {
                val s = inbound.getJSONObject("settings")
                s.put("address", InetAddress.getByName(s.getString("address")).hostAddress)
            }
        }
    }

    /** Runs the program of a helper ([exe]: Xray or kumo-dns) with [configFile] and watches it. */
    private fun startHelperProcess(exe: File, configFile: String, lead: Int = -1) {
        val process = ProcessBuilder(exe.path, "run", "-c", configFile)
            .directory(filesDir)
            .redirectErrorStream(true)
            .start()
        val leads = leadProcesses
        if (lead >= 0) leads[lead] = process else xrayProcess = process
        val port = if (lead >= 0) leadPorts[lead] else xrayPort
        fun current() = if (lead >= 0) leads.getOrNull(lead) else xrayProcess
        val output = StringBuffer()
        Thread {
            // Destroying the process closes this stream; that must not crash the app.
            try {
                process.inputStream.bufferedReader().forEachLine {
                    Log.d("xray", it)
                    if (output.length < 2000) output.append(it).append('\n')
                    // What Xray says goes to the log of the app too (Settings > Logs, subject "core"): when the
                    // tunnel of a WARP or noise server stalls, its own words are the only thing that tells why.
                    // Xray writes "2026/11/17 09:03:31.123456 [Warning] text": the time is the log's own.
                    val level = when {
                        it.contains("[Error]") -> 2
                        it.contains("[Warning]") -> 3
                        it.contains("[Debug]") -> 5
                        else -> 4
                    }
                    VpnBridge.addCoreLog(level, "xray: " + it.replace(Regex("^\\d{4}/\\d{2}/\\d{2} \\d{2}:\\d{2}:\\d{2}(\\.\\d+)? "), ""))
                }
            } catch (_: Exception) {
            }
        }.start()
        Thread {
            try {
                process.waitFor()
            } catch (_: InterruptedException) {
                return@Thread
            }
            if (!xrayStopping && current() === process) {
                Log.e(TAG, "xray exited unexpectedly")
                scope.launch {
                    lifecycle.withLock {
                        // Only if this process is still the one in use (not replaced or stopped).
                        if (current() !== process || xrayStopping) return@withLock
                        markUp(false)
                        shutDown()
                        if (proxyMode) {
                            proxyMode = false
                            VpnBridge.setStandby(false)
                            stopForegroundAndSelf()
                            IdleNotification.show(this@BoxVpnService)
                            return@withLock
                        }
                        if (killSwitch && engageBlock()) {
                            // Stay up so the block holds until the user acts.
                            VpnBridge.update(VpnBridge.ERROR, "xray stopped unexpectedly: internet blocked (kill switch)")
                        } else {
                            VpnBridge.update(VpnBridge.ERROR, "xray stopped unexpectedly")
                            stopForegroundAndSelf()
                            IdleNotification.show(this@BoxVpnService)
                        }
                    }
                }
            }
        }.start()

        // Wait until the SOCKS port accepts connections.
        val deadline = System.currentTimeMillis() + 8000
        while (System.currentTimeMillis() < deadline) {
            if (!isAlive(process)) {
                // (A program that wrote nothing is told by its exit code.)
                val said = output.toString().trim().ifEmpty { "it stopped at once with no output (exit code ${process.exitValue()})" }
                throw IllegalStateException("xray failed to start: $said")
            }
            try {
                Socket().use { it.connect(InetSocketAddress("127.0.0.1", port), 200) }
                return
            } catch (_: IOException) {
                Thread.sleep(100)
            }
        }
        throw IllegalStateException("xray did not start listening")
    }

    private fun stopXray() {
        xrayStopping = true
        ovpnHelper?.let { runCatching { it.stop() } }
        ovpnHelper = null
        xrayProcess?.destroy()
        xrayProcess = null
        leadOvpnHelpers.forEach { h -> h?.let { runCatching { it.stop() } } }
        leadOvpnHelpers.fill(null)
        leadProcesses.forEach { it?.destroy() }
        leadProcesses.fill(null)
    }

    /** Routes everything into a VPN that goes nowhere. */
    private fun engageBlock(): Boolean = try {
        blockFd = Builder().setSession("Kumo (blocked)")
            .addAddress("10.255.255.1", 32)
            .addRoute("0.0.0.0", 0)
            .addRoute("::", 0)
            .establish()
        blockFd != null
    } catch (e: Exception) {
        Log.w(TAG, "kill switch failed", e)
        false
    }

    /** [quick]: the core's close is waited for only [QUICK_CLOSE_MS]; the rest of it finishes on its own
     *  thread, and the next core waits for that ([awaitClosing]). */
    private suspend fun teardown(quick: Boolean = false) {
        runCatching { blockFd?.close() }
        blockFd = null
        stopStatsClient()
        // Xray is the core's upstream: stopping it first makes the core's open connections fail at
        // once instead of waiting for them to end, which is what closing the service waits for.
        runCatching { stopXray() }
        val server = commandServer
        commandServer = null
        if (server != null) {
            // The core closes the tunnel early in its close; what comes after (open connections, lookups,
            // the outbounds) has no time limit and can hold it for many seconds.
            val done = CompletableDeferred<Unit>()
            closing = done
            Thread({
                runCatching { server.closeService() }
                runCatching { server.close() }
                done.complete(Unit)
            }, "core-close").start()
            if (quick) withTimeoutOrNull(QUICK_CLOSE_MS) { done.await() } else done.await()
        }
        // libbox runs the tunnel on its own copy of the descriptor (a dup), so ours can always go.
        runCatching { tunFd?.close() }
        tunFd = null
        runCatching { DefaultNetworkMonitor.stop() }
    }

    private fun stopForegroundAndSelf() {
        // Only when no newer request is waiting: a request that came in the meantime (the tile, the widget, the
        // Connect button of the notification) is given to onStartCommand, which answers it with startForeground().
        // Stopping the service under it is what makes Android say the request was never answered.
        val id = lastStartId
        val newerWaiting = id > 0 && !stopSelfResult(id)
        if (newerWaiting) {
            Log.i(TAG, "a newer start request is waiting: the service stays for it")
            return
        }
        // (The foreground state is let go of only now: it must not be removed from a service that stays.)
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        if (id <= 0) stopSelf()
    }

    override fun onRevoke() {
        stopReason = "revoked"
        stopVpn()
    }

    override fun onDestroy() {
        // A newer instance may already own the state; only the current one reports it.
        if (live === this) {
            live = null
            VpnBridge.setStandby(false)
            if (VpnBridge.status == VpnBridge.STARTED) VpnBridge.update(VpnBridge.STOPPED)
        }
        super.onDestroy()
    }

    // ---- CommandServerHandler -------------------------------------------------

    override fun serviceStop() {
        runCatching { commandServer?.closeService() }
        runCatching { tunFd?.close() }
        tunFd = null
        // The core stopped by itself while the connection was up (not a stop or a reconnect, which
        // have another state): with the kill switch on, the traffic must not go out in the open, and without it
        // the screen must not go on saying "connected".
        if (!proxyMode && VpnBridge.status == VpnBridge.STARTED) {
            scope.launch {
                lifecycle.withLock {
                    if (VpnBridge.status != VpnBridge.STARTED) return@withLock
                    markUp(false)
                    shutDown()
                    if (killSwitch && engageBlock()) {
                        // Stay up so the block holds until the user acts.
                        VpnBridge.update(VpnBridge.ERROR, "sing-box stopped unexpectedly: internet blocked (kill switch)")
                    } else {
                        VpnBridge.update(VpnBridge.ERROR, "sing-box stopped unexpectedly")
                        stopForegroundAndSelf()
                        IdleNotification.show(this@BoxVpnService)
                    }
                }
            }
        }
    }

    override fun serviceReload() {
        // In proxy-only mode the configuration without a tunnel is the one that runs.
        val path = (if (proxyMode) standbyPath else configPath) ?: return
        commandServer?.startOrReloadService(RuleSetGuard.withoutMissing(File(path).readText()), OverrideOptions())
    }

    override fun getSystemProxyStatus(): SystemProxyStatus = SystemProxyStatus()

    override fun setSystemProxyEnabled(isEnabled: Boolean) {
        serviceReload()
    }

    override fun writeDebugMessage(message: String?) {
        Log.d("sing-box", message ?: "")
    }

    // ---- PlatformInterface ----------------------------------------------------

    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun autoDetectInterfaceControl(fd: Int) {
        protect(fd)
    }

    override fun openTun(options: TunOptions): Int {
        if (prepare(this) != null) error("android: missing vpn permission")

        val builder = Builder().setSession("sing-box").setMtu(options.mtu)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false)

        val inet4 = options.inet4Address
        while (inet4.hasNext()) inet4.next().let { builder.addAddress(it.address(), it.prefix()) }
        val inet6 = options.inet6Address
        while (inet6.hasNext()) inet6.next().let { builder.addAddress(it.address(), it.prefix()) }

        var hasInclude = false
        if (options.autoRoute) {
            builder.addDnsServer(options.dnsServerAddress.value)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val r4 = options.inet4RouteAddress
                if (r4.hasNext()) {
                    while (r4.hasNext()) builder.addRoute(r4.next().toIpPrefix())
                } else if (options.inet4Address.hasNext()) {
                    builder.addRoute("0.0.0.0", 0)
                }
                val r6 = options.inet6RouteAddress
                if (r6.hasNext()) {
                    while (r6.hasNext()) builder.addRoute(r6.next().toIpPrefix())
                } else if (options.inet6Address.hasNext()) {
                    builder.addRoute("::", 0)
                }
                val x4 = options.inet4RouteExcludeAddress
                while (x4.hasNext()) builder.excludeRoute(x4.next().toIpPrefix())
                val x6 = options.inet6RouteExcludeAddress
                while (x6.hasNext()) builder.excludeRoute(x6.next().toIpPrefix())
            } else {
                val r4 = options.inet4RouteRange
                while (r4.hasNext()) r4.next().let { builder.addRoute(it.address(), it.prefix()) }
                val r6 = options.inet6RouteRange
                while (r6.hasNext()) r6.next().let { builder.addRoute(it.address(), it.prefix()) }
            }

            val include = options.includePackage
            while (include.hasNext()) {
                try {
                    hasInclude = true
                    builder.addAllowedApplication(include.next())
                } catch (_: NameNotFoundException) {
                }
            }
            val exclude = options.excludePackage
            while (exclude.hasNext()) {
                try {
                    builder.addDisallowedApplication(exclude.next())
                } catch (_: NameNotFoundException) {
                }
            }
            // Xray runs inside this app: keep its own traffic out of the tunnel.
            // (An allow-list already keeps this app out, and the two kinds cannot be mixed.)
            if ((xrayProcess != null || leadProcesses.any { it != null }) && !hasInclude) builder.addDisallowedApplication(packageName)
        }

        if (options.isHTTPProxyEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setHttpProxy(
                ProxyInfo.buildDirectProxy(
                    options.httpProxyServer,
                    options.httpProxyServerPort,
                    options.httpProxyBypassDomain.toList(),
                ),
            )
        }

        val pfd = builder.establish() ?: error("android: the application is not prepared or is revoked")
        tunFd = pfd
        return pfd.fd
    }

    override fun useProcFS(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int,
    ): ConnectionOwner {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) error("android: connection owner needs Android 10+")
        val uid = App.connectivity.getConnectionOwnerUid(
            ipProtocol,
            InetSocketAddress(sourceAddress, sourcePort),
            InetSocketAddress(destinationAddress, destinationPort),
        )
        if (uid == Process.INVALID_UID) error("android: connection owner not found")
        val packages = App.packageMgr.getPackagesForUid(uid)
        return ConnectionOwner().also {
            it.userId = uid
            it.userName = packages?.firstOrNull() ?: ""
            it.setAndroidPackageNames(StringArray((packages?.toList() ?: emptyList()).iterator()))
        }
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        DefaultNetworkMonitor.setListener(listener)
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        DefaultNetworkMonitor.setListener(null)
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        val networks = App.connectivity.allNetworks
        val javaInterfaces = NetworkInterface.getNetworkInterfaces().toList()
        val result = mutableListOf<LibboxNetworkInterface>()
        for (network in networks) {
            val link = App.connectivity.getLinkProperties(network) ?: continue
            val caps = App.connectivity.getNetworkCapabilities(network) ?: continue
            val javaIf = javaInterfaces.find { it.name == link.interfaceName } ?: continue
            val box = LibboxNetworkInterface()
            box.name = link.interfaceName
            box.dnsServer = StringArray(link.dnsServers.mapNotNull { it.hostAddress }.iterator())
            box.type = when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> Libbox.InterfaceTypeWIFI
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> Libbox.InterfaceTypeCellular
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> Libbox.InterfaceTypeEthernet
                else -> Libbox.InterfaceTypeOther
            }
            box.index = javaIf.index
            runCatching { box.mtu = javaIf.mtu }
            box.addresses = StringArray(javaIf.interfaceAddresses.map { it.toPrefix() }.iterator())
            var flags = 0
            if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                flags = OsConstants.IFF_UP or OsConstants.IFF_RUNNING
            }
            if (javaIf.isLoopback) flags = flags or OsConstants.IFF_LOOPBACK
            if (javaIf.isPointToPoint) flags = flags or OsConstants.IFF_POINTOPOINT
            if (javaIf.supportsMulticast()) flags = flags or OsConstants.IFF_MULTICAST
            box.flags = flags
            box.metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            result.add(box)
        }
        return InterfaceArray(result.iterator())
    }

    override fun underNetworkExtension(): Boolean = false

    override fun includeAllNetworks(): Boolean = false

    override fun clearDNSCache() {}

    // The name of the Wi-Fi network, for the rule "stay off on these networks". Android only gives
    // it out with the location permission (and the location switch on).
    @Suppress("DEPRECATION")
    override fun readWIFIState(): WIFIState? {
        return try {
            val info = applicationContext.getSystemService(android.net.wifi.WifiManager::class.java)
                ?.connectionInfo ?: return null
            val ssid = info.ssid?.trim('"') ?: return null
            if (ssid.isEmpty() || ssid == "<unknown ssid>") null else WIFIState(ssid, info.bssid ?: "")
        } catch (_: Exception) {
            null
        }
    }

    override fun localDNSTransport(): LocalDNSTransport = LocalResolver

    @OptIn(kotlin.io.encoding.ExperimentalEncodingApi::class)
    override fun systemCertificates(): StringIterator {
        val certs = mutableListOf<String>()
        val keyStore = KeyStore.getInstance("AndroidCAStore")
        keyStore.load(null, null)
        val aliases = keyStore.aliases()
        while (aliases.hasMoreElements()) {
            // an alias can hold a key and no certificate
            val cert = keyStore.getCertificate(aliases.nextElement()) ?: continue
            certs.add(
                "-----BEGIN CERTIFICATE-----\n" +
                    kotlin.io.encoding.Base64.encode(cert.encoded) +
                    "\n-----END CERTIFICATE-----",
            )
        }
        return StringArray(certs.iterator())
    }

    override fun sendNotification(notification: Notification) {}

    // ---- helpers ----------------------------------------------------------------

    private class InterfaceArray(private val it: Iterator<LibboxNetworkInterface>) : NetworkInterfaceIterator {
        override fun hasNext(): Boolean = it.hasNext()
        override fun next(): LibboxNetworkInterface = it.next()
    }

    class StringArray(private val it: Iterator<String>) : StringIterator {
        override fun len(): Int = 0 // not used by the core
        override fun hasNext(): Boolean = it.hasNext()
        override fun next(): String = it.next()
    }

    private fun StringIterator.toList(): List<String> = buildList {
        while (hasNext()) add(next())
    }

    private fun RoutePrefix.toIpPrefix() = android.net.IpPrefix(InetAddress.getByName(address()), prefix())

    private fun InterfaceAddress.toPrefix(): String = if (address is Inet6Address) {
        "${Inet6Address.getByAddress(address.address).hostAddress}/$networkPrefixLength"
    } else {
        "${address.hostAddress}/$networkPrefixLength"
    }
}
