package dev.amirzr.singbox.service

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.IpPrefix
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.PowerManager
import android.util.Log
import androidx.core.app.ServiceCompat
import dev.amirzr.singbox.SingboxConstants
import dev.amirzr.singbox.engine.SingboxEngine
import dev.amirzr.singbox.engine.SingboxManager
import dev.amirzr.singbox.network.DefaultNetworkMonitor
import dev.amirzr.singbox.platform.BoxPlatformInterface
import io.nekohasekai.libbox.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.InetAddress

class SingboxVPNService : VpnService(), BoxPlatformInterface {

    companion object {
        private const val TAG = "SingboxVPNService"

        /** If libbox does not let go of the core within this window, the
         *  `:vpn` process is terminated — the TUN is already closed by then. */
        private const val CORE_STOP_GRACE_MS = 4_000L

        @Volatile
        var instance: SingboxVPNService? = null
            private set
    }

    override val boxContext: Context get() = applicationContext
    override val boxConnectivityManager: ConnectivityManager by lazy {
        getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
    }

    private val manager by lazy { SingboxManager.getInstance(this) }
    private val stopScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var helper: BoxService? = null
    private var tunFd: android.os.ParcelFileDescriptor? = null
    private var networkMonitor: DefaultNetworkMonitor? = null

    @Volatile private var stopping = false

    // Keep the CPU awake while the tunnel is up. libbox itself does not take a
    // wake lock, so on TV boxes that go to sleep the Go runtime is frozen and
    // the outbound connection dies — the exact "does not stay in background"
    // symptom on low-end devices.
    private var wakeLock: PowerManager.WakeLock? = null

    private var serviceConfig: SessionOptions = SessionOptions(config = "")

    override fun onCreate() {
        super.onCreate()
        SingboxEngine.ensureInitialized(applicationContext)
        instance = this
        ServiceNotificationHelper.createChannel(this, SessionOptions(config = "").notification)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Explicit stop command from the UI process / notification. The UI
        // cannot call stopGracefully() on this instance because it lives in
        // another process, so it asks through the intent.
        if (intent?.action == SingboxConstants.ACTION_STOP_SERVICE) {
            Log.i(TAG, "Stop command received")
            ServiceConfigStore.clear(applicationContext)
            shutdown()
            return START_NOT_STICKY
        }

        if (prepare(this) != null) {
            Log.w(TAG, "VPN permission not granted")
            manager.notifyAlert("VPN permission required")
            ServiceConfigStore.clear(applicationContext)
            stopSelf()
            return START_NOT_STICKY
        }

        // START_STICKY redelivery / a repeated start intent must not create a
        // second BoxService and network monitor: the previous ones would be
        // dropped without being stopped, leaking their scopes and callbacks.
        if (helper != null) {
            Log.i(TAG, "onStartCommand ignored: service already running")
            return START_STICKY
        }

        val intentJson = intent?.getStringExtra(SessionOptions.EXTRA_KEY)
        val restored = intentJson.isNullOrBlank()
        // A restored start is only legal while the session is still wanted.
        // An explicit "Стоп" writes wanted=0; a late sticky redelivery must
        // not resurrect the tunnel.
        if (restored && !ServiceConfigStore.isWanted(applicationContext)) {
            Log.w(TAG, "Session no longer wanted — skipping restore")
            stopSelf()
            return START_NOT_STICKY
        }
        val configJson = if (restored) ServiceConfigStore.load(applicationContext) else intentJson
        if (configJson.isNullOrBlank()) {
            Log.w(TAG, "No service config available for start")
            stopSelf()
            return START_NOT_STICKY
        }
        if (!restored) {
            ServiceConfigStore.save(applicationContext, configJson)
        }

        serviceConfig = parseConfigJson(configJson)
        if (serviceConfig.config.isBlank()) {
            Log.w(TAG, "Restored service config is invalid")
            ServiceConfigStore.clear(applicationContext)
            stopSelf()
            return START_NOT_STICKY
        }

        // Must happen on every start, restored ones included: a killed process
        // loses the in-memory settings that connect() had applied.
        SingboxEngine.applySessionMemory(serviceConfig)

        val notif = ServiceNotificationHelper.buildNotification(
            this, serviceConfig.notification, serviceConfig.notification.title
        )
        startForeground(SingboxConstants.NOTIFICATION_ID, notif)
        acquireWakeLock()
        ServiceConfigStore.saveState(
            applicationContext,
            SingboxConstants.MODE_VPN,
            SingboxConstants.SERVICE_STATE_STARTING,
        )
        manager.notifyServiceState(SingboxConstants.STATE_STARTING)

        val monitor = DefaultNetworkMonitor(applicationContext)
        networkMonitor = monitor
        monitor.startMonitoring()

        val boxService = BoxService(this, this, manager, serviceConfig, systemProxyAvailableInMode = true)
        helper = boxService
        boxService.start()

        return START_STICKY
    }

    override fun onRevoke() {
        Log.i(TAG, "VPN revoked by system")
        ServiceConfigStore.clear(applicationContext)
        stopGracefully()
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "viva:vpn_tunnel")
            .also {
                it.setReferenceCounted(false)
                it.acquire()
            }
    }

    private fun releaseWakeLock() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
    }

    /** Closes the TUN device — this is what actually detaches the VPN
     *  interface from the system, independent of the Go core. */
    private fun closeTun() {
        runCatching { tunFd?.close() }
        tunFd = null
    }

    /**
     * Tears the tunnel down so it can never be left alive:
     *  1. the TUN fd is closed synchronously (the VPN indicator disappears
     *     and traffic stops being routed through us immediately);
     *  2. the Go core is stopped off the main thread, with a hard watchdog
     *     that terminates the `:vpn` process if libbox wedges.
     *
     * Safe to call from the main thread (onStartCommand / onDestroy) and
     * idempotent.
     */
    fun shutdown() {
        synchronized(this) {
            if (stopping) return
            stopping = true
        }

        Log.i(TAG, "Shutting down VPN service")
        releaseWakeLock()
        // Detach the interface FIRST, before anything that could block: once
        // the TUN fd is closed the VPN indicator is gone and traffic no longer
        // goes through us, even if the core shutdown below wedges.
        closeTun()
        // Only now is the tunnel really down.
        ServiceConfigStore.saveState(
            applicationContext,
            SingboxConstants.MODE_VPN,
            SingboxConstants.SERVICE_STATE_STOPPED,
        )
        runCatching {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        }
        runCatching { manager.notifyServiceState(SingboxConstants.STATE_STOPPED) }

        stopScope.launch {
            val watchdog = launch {
                delay(CORE_STOP_GRACE_MS)
                Log.w(TAG, "Core shutdown wedged — terminating :vpn process")
                android.os.Process.killProcess(android.os.Process.myPid())
            }
            runCatching { networkMonitor?.stopMonitoring() }
            networkMonitor = null
            runCatching { helper?.stop() }
            helper = null
            watchdog.cancel()
            withContext(Dispatchers.Main) { runCatching { stopSelf() } }
        }
    }

    fun stopGracefully() = shutdown()

    override fun onDestroy() {
        // Covers the plain stopService() path from the system / UI process:
        // the TUN must not outlive the service.
        shutdown()
        instance = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?) = super.onBind(intent)

    // ── PlatformInterface ─────────────────────────────────────────────────────

    override fun autoDetectInterfaceControl(fd: Int) { protect(fd) }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        networkMonitor?.setListener(listener)
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        networkMonitor?.clearListener()
    }

    override fun openTun(options: TunOptions): Int {
        if (prepare(this) != null) {
            Log.w(TAG, "openTun: VPN permission not granted")
            manager.notifyAlert("VPN permission required")
            return -1
        }

        val builder = Builder()
            .setSession("sing-box")
            .setMtu(options.mtu)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false)
        if (serviceConfig.killSwitch && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) builder.setBlocking(true)
        if (serviceConfig.allowBypass && !serviceConfig.killSwitch) builder.allowBypass()

        val inet4 = options.inet4Address
        while (inet4.hasNext()) { val a = inet4.next(); runCatching { builder.addAddress(a.address(), a.prefix()) } }
        val inet6 = options.inet6Address
        while (inet6.hasNext()) { val a = inet6.next(); runCatching { builder.addAddress(a.address(), a.prefix()) } }

        if (options.autoRoute) {
            builder.addDnsServer(options.dnsServerAddress.value)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val r4 = options.inet4RouteAddress
                if (r4.hasNext()) { while (r4.hasNext()) { val a = r4.next(); runCatching { builder.addRoute(a.address(), a.prefix()) } } }
                else if (options.inet4Address.hasNext()) builder.addRoute("0.0.0.0", 0)

                val r6 = options.inet6RouteAddress
                if (r6.hasNext()) { while (r6.hasNext()) { val a = r6.next(); runCatching { builder.addRoute(a.address(), a.prefix()) } } }
                else if (options.inet6Address.hasNext()) builder.addRoute("::", 0)

                val ex4 = options.inet4RouteExcludeAddress
                while (ex4.hasNext()) { val a = ex4.next(); runCatching { builder.excludeRoute(IpPrefix(InetAddress.getByName(a.address()), a.prefix())) } }
                val ex6 = options.inet6RouteExcludeAddress
                while (ex6.hasNext()) { val a = ex6.next(); runCatching { builder.excludeRoute(IpPrefix(InetAddress.getByName(a.address()), a.prefix())) } }
            } else {
                val r4 = options.inet4RouteRange
                while (r4.hasNext()) { val a = r4.next(); runCatching { builder.addRoute(a.address(), a.prefix()) } }
                val r6 = options.inet6RouteRange
                while (r6.hasNext()) { val a = r6.next(); runCatching { builder.addRoute(a.address(), a.prefix()) } }
            }

            val incPkg = options.includePackage
            while (incPkg.hasNext()) { runCatching { builder.addAllowedApplication(incPkg.next()) } }
            val excPkg = options.excludePackage
            while (excPkg.hasNext()) { runCatching { builder.addDisallowedApplication(excPkg.next()) } }
        }

        if (options.isHTTPProxyEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            if (serviceConfig.systemProxyEnabled) {
                val bypass = mutableListOf<String>()
                val domains = options.httpProxyBypassDomain
                while (domains.hasNext()) bypass.add(domains.next())
                builder.setHttpProxy(ProxyInfo.buildDirectProxy(options.httpProxyServer, options.httpProxyServerPort, bypass))
            }
        }

        val pfd = builder.establish() ?: run { Log.e(TAG, "establish() returned null"); return -1 }
        // If shutdown won the race, do not keep a fresh TUN alive.
        if (stopping) {
            runCatching { pfd.close() }
            return -1
        }
        tunFd = pfd
        return pfd.fd
    }

    override fun sendNotification(notification: Notification) {
        Log.d(TAG, "core notification: ${notification.title} — ${notification.body}")
    }

    private fun parseConfigJson(json: String): SessionOptions {
        return try {
            SessionOptions.fromMap(SessionOptions.jsonObjectToMap(JSONObject(json)))
        } catch (e: Exception) {
            Log.e(TAG, "Failed to parse SessionOptions", e)
            SessionOptions(config = "")
        }
    }
}
