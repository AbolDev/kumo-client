package app.kumo.vpn

import android.content.Context
import android.net.ConnectivityManager
import android.net.LocalSocket
import android.net.LocalSocketAddress
import android.net.Network
import android.net.VpnService
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileDescriptor
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * OpenVPN as a helper of the core (a hop of a chain on the phone, or a server with servers after it): the core keeps the phone's
 * tunnel, and OpenVPN's own "tunnel" is one end of a pair of sockets whose other end goes to kumo-dns (mode "openvpn"), which makes
 * a SOCKS5 port of it (see tools/dnstunnels/ovpnstack_android.go). The core dials the servers after OpenVPN over that port.
 *
 * OpenVPN reaches its server itself (this app is kept out of the phone's tunnel while a helper runs), or through the SOCKS5 port of
 * the core that leads to the servers before it.
 */
class OvpnHelper(
    private val service: VpnService,
    private val configPath: String,
    private val tunSocket: String,
    private val user: String?,
    private val password: String?,
    private val keyPassword: String?,
    /** Names its files (two OpenVPN can run, one for each helper of a chain). */
    private val tag: String,
    /** Called when the program ends on its own after it was connected. */
    private val onExit: (String) -> Unit,
) : OvpnManagement.Handler {
    private var process: java.lang.Process? = null
    private var management: OvpnManagement? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastNetwork: Network? = null
    private var tunFd: FileDescriptor? = null
    @Volatile private var stopping = false
    @Volatile private var failure: String? = null
    @Volatile private var connected = false
    private val up = CountDownLatch(1)
    private val tail = ArrayDeque<String>()

    // What OpenVPN said about its tunnel since the last one was opened.
    private val addresses = ArrayList<String>()
    private val dns = ArrayList<String>()
    private var mtu = 1500

    /**
     * Starts OpenVPN and waits until it is connected; throws with OpenVPN's own words when it does not connect. With [wait] false
     * it returns at once (OpenVPN goes through the servers before it, which the core, started after this, reaches) and a failure to
     * connect in time is told to [onExit].
     */
    fun start(wait: Boolean = true, timeoutMs: Long = 60_000) {
        val exe = File(service.applicationInfo.nativeLibraryDir, "libopenvpn.so")
        check(exe.exists()) { "OpenVPN is missing (libopenvpn.so)" }
        val socketPath = File(service.filesDir, "ovpn/$tag-mgmt.sock").path
        val mgmt = OvpnManagement(socketPath, this)
        mgmt.listen()
        management = mgmt
        Thread({ mgmt.run() }, "ovpn-helper-management").start()
        val p = ProcessBuilder(
            exe.path,
            "--config", configPath,
            "--management", socketPath, "unix",
            "--management-client",
            "--management-hold",
            "--management-query-passwords",
            "--verb", "3",
            "--tmp-dir", service.cacheDir.path,
        ).directory(service.filesDir).redirectErrorStream(true).start()
        process = p
        Thread({
            try {
                p.inputStream.bufferedReader().forEachLine { remember(it) }
            } catch (_: Exception) {
            }
        }, "ovpn-helper-output").start()
        Thread({
            try {
                p.waitFor()
            } catch (_: InterruptedException) {
                return@Thread
            }
            if (stopping || process !== p) return@Thread
            val lines = lastLines()
            val reason = failure ?: when {
                lines.contains("AUTH_FAILED") -> "OpenVPN: the user name or password was refused"
                lines.contains("TLS key negotiation failed") || lines.contains("TLS handshake failed") ->
                    "OpenVPN: the secure handshake with the server failed"
                else -> "OpenVPN stopped: $lines"
            }
            failure = reason
            val wasUp = connected
            up.countDown()
            // (Before it was up, the start, or the watch of a start that did not wait, tells it.)
            if (wasUp) onExit(reason)
        }, "ovpn-helper-wait").start()
        watchNetwork()
        if (!wait) {
            Thread({
                val inTime = runCatching { up.await(timeoutMs, TimeUnit.MILLISECONDS) }.getOrDefault(false)
                if (stopping || (inTime && connected)) return@Thread
                onExit(failure ?: "OpenVPN did not connect in time: ${lastLines()}")
            }, "ovpn-helper-watch").start()
            return
        }
        val inTime = up.await(timeoutMs, TimeUnit.MILLISECONDS)
        val f = failure
        if (!inTime || f != null || !connected) {
            stop()
            val lines = lastLines()
            throw IllegalStateException(f ?: if (lines.contains("TLS: Initial packet") && !lines.contains("Peer Connection Initiated")) {
                "OpenVPN: the secure handshake never ended (a network that cuts OpenVPN)"
            } else {
                "OpenVPN did not connect in time: $lines"
            })
        }
    }

    fun stop() {
        if (stopping) return
        stopping = true
        runCatching { unwatchNetwork() }
        val p = process
        process = null
        runCatching { management?.send("signal SIGTERM") }
        if (p != null) {
            val ended = runCatching { p.waitFor(1, TimeUnit.SECONDS) }.getOrDefault(false)
            if (!ended) runCatching { p.destroyForcibly() }.onFailure { runCatching { p.destroy() } }
        }
        runCatching { management?.close() }
        management = null
        tunFd?.let { runCatching { Os.close(it) } }
        tunFd = null
        // The configuration holds the certificates, and the logins: it is not kept.
        runCatching { File(configPath).delete() }
        runCatching { File(service.filesDir, "ovpn/$tag-socks.pw").delete() }
    }

    private fun remember(line: String) {
        Log.d("openvpn", line)
        VpnBridge.addCoreLog(4, "openvpn: $line")
        synchronized(tail) {
            tail.addLast(line)
            while (tail.size > 12) tail.removeFirst()
        }
    }

    private fun lastLines(): String = synchronized(tail) { tail.joinToString("\n") }

    private fun watchNetwork() {
        val cm = service.getSystemService(ConnectivityManager::class.java)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                val before = lastNetwork
                lastNetwork = network
                if (before != null && before != network) management?.send("network-change")
            }

            override fun onLost(network: Network) {
                if (lastNetwork == network) lastNetwork = null
            }
        }
        networkCallback = callback
        runCatching { cm.registerDefaultNetworkCallback(callback) }
    }

    private fun unwatchNetwork() {
        val callback = networkCallback ?: return
        networkCallback = null
        runCatching { service.getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(callback) }
    }

    // ---- what OpenVPN says -----------------------------------------------------------

    override fun state(name: String, detail: String) {
        when (name) {
            "CONNECTED" -> {
                connected = true
                up.countDown()
            }
            "AUTH_FAILED" -> failure = "OpenVPN: the user name or password was refused"
            "EXITING" -> if (detail.contains("auth-failure") || detail.contains("AUTH")) {
                failure = "OpenVPN: the user name or password was refused"
            }
        }
    }

    override fun bytes(received: Long, sent: Long) {}

    override fun log(text: String) = remember(text)

    override fun secret(what: String) {
        val m = management ?: return
        if (what == "Auth") {
            val u = user
            val p = password
            if (u == null || p == null) {
                failure = "OpenVPN: the server asks for a user name and password"
                m.sendSecret(what, "", "")
            } else {
                m.sendSecret(what, u, p)
            }
        } else {
            val k = keyPassword
            if (k == null) failure = "OpenVPN: the key asks for a passphrase"
            m.sendSecret(what, null, k ?: "")
        }
    }

    override fun authFailed() {
        failure = "OpenVPN: the user name or password was refused"
    }

    override fun fatal(message: String) = remember(message)

    override fun closed() {}

    override fun needOk(command: String, argument: String, received: List<FileDescriptor>): OvpnManagement.Answer {
        when (command) {
            "PROTECTFD" -> {
                // (This app is out of the phone's tunnel anyway while a helper runs: a socket that cannot be protected still goes out.)
                for (fd in received) {
                    runCatching {
                        val copy = ParcelFileDescriptor.dup(fd)
                        service.protect(copy.fd)
                        copy.close()
                    }
                }
            }
            "IFCONFIG" -> {
                // local remote-or-netmask mtu topology
                val p = argument.split(' ')
                if (p.isNotEmpty()) {
                    addresses.removeAll { !it.contains(':') }
                    addresses.add(p[0])
                }
                if (p.size >= 3) mtu = p[2].toIntOrNull() ?: mtu
            }
            "IFCONFIG6" -> {
                // addr/prefix mtu
                val a = argument.split(' ')[0]
                addresses.removeAll { it.contains(':') }
                if (a.isNotEmpty()) addresses.add(a)
            }
            "DNSSERVER", "DNS6SERVER" -> dns.add(argument.trim())
            // Every packet of the stack goes to OpenVPN: its routes are not needed.
            "ROUTE", "ROUTE6", "DNSDOMAIN", "HTTPPROXY" -> {}
            "PERSIST_TUN_ACTION" -> return OvpnManagement.Answer("OPEN_BEFORE_CLOSE")
            "OPENTUN" -> return openTun()
        }
        return OvpnManagement.Answer.OK
    }

    /** A pair of sockets in place of a tunnel: one end for OpenVPN, the other to kumo-dns with the addresses of the tunnel. */
    private fun openTun(): OvpnManagement.Answer {
        val mine = FileDescriptor()
        val theirs = FileDescriptor()
        return try {
            Os.socketpair(OsConstants.AF_UNIX, OsConstants.SOCK_SEQPACKET, 0, mine, theirs)
            for (fd in listOf(mine, theirs)) {
                runCatching { Os.setsockoptInt(fd, OsConstants.SOL_SOCKET, OsConstants.SO_SNDBUF, 1 shl 20) }
                runCatching { Os.setsockoptInt(fd, OsConstants.SOL_SOCKET, OsConstants.SO_RCVBUF, 1 shl 20) }
            }
            val info = JSONObject()
                .put("addresses", JSONArray(addresses))
                .put("dns", JSONArray(dns))
                .put("mtu", mtu)
            LocalSocket().use { s ->
                s.connect(LocalSocketAddress(tunSocket, LocalSocketAddress.Namespace.FILESYSTEM))
                s.setFileDescriptorsForSend(arrayOf(theirs))
                s.outputStream.write(info.toString().toByteArray())
                s.outputStream.flush()
                s.setFileDescriptorsForSend(null)
                runCatching { s.shutdownOutput() }
            }
            runCatching { Os.close(theirs) }
            // The tunnel before this one (a reconnection) is closed once OpenVPN has the new one.
            val old = tunFd
            tunFd = mine
            old?.let { runCatching { Os.close(it) } }
            dns.clear()
            OvpnManagement.Answer("ok", mine)
        } catch (e: Exception) {
            Log.w("OvpnHelper", "the tunnel could not be handed over", e)
            failure = "OpenVPN: the tunnel could not be handed over (${e.message})"
            runCatching { Os.close(mine) }
            runCatching { Os.close(theirs) }
            OvpnManagement.Answer.CANCEL
        }
    }

    companion object {
        /**
         * Reads the part of a helper configuration (mode "openvpn") that is for this app, not for kumo-dns: writes OpenVPN's
         * configuration (with the way through the servers before it) and returns what [OvpnHelper] needs; the part is taken out of
         * [config], and kumo-dns is told where the tunnel will come.
         */
        fun prepare(context: Context, config: JSONObject, tag: String = "helper"): Spec {
            val own = config.getJSONObject("kumo_ovpn")
            config.remove("kumo_ovpn")
            val dir = File(context.filesDir, "ovpn").apply { mkdirs() }
            val tunSocket = File(dir, "$tag-tun.sock").path
            config.put("openvpn", JSONObject().put("fd_socket", tunSocket))
            val text = StringBuilder(own.getString("config").trimEnd()).append('\n')
            val socks = own.optJSONObject("socks")
            if (socks != null) {
                val auth = File(dir, "$tag-socks.pw")
                auth.writeText("${socks.optString("user")}\n${socks.optString("pass")}\n")
                runCatching { Os.chmod(auth.path, 384) }
                // (Any proxy of the user's file gives way to this one: it is the way the chain asks for.)
                text.append("socks-proxy 127.0.0.1 ${socks.getInt("port")} \"${auth.path}\"\nsocks-proxy-retry\n")
            }
            val file = File(dir, "$tag.ovpn")
            file.writeText(text.toString())
            runCatching { Os.chmod(file.path, 384) }
            fun opt(key: String) = if (own.isNull(key)) null else own.optString(key)
            return Spec(file.path, tunSocket, opt("user"), opt("pass"), opt("key_pass"), socks != null, tag)
        }
    }

    /** [throughCore]: OpenVPN goes through servers before it, which the core reaches (so it is connected after the core starts). */
    class Spec(
        val configPath: String,
        val tunSocket: String,
        val user: String?,
        val password: String?,
        val keyPassword: String?,
        val throughCore: Boolean,
        val tag: String,
    )
}
