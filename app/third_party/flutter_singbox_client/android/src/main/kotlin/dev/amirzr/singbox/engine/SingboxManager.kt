package dev.amirzr.singbox.engine

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.SystemClock
import android.util.Log
import dev.amirzr.singbox.SingboxConstants
import dev.amirzr.singbox.command.SingboxCommandClient
import dev.amirzr.singbox.service.ServiceConfigStore
import dev.amirzr.singbox.service.SessionOptions
import dev.amirzr.singbox.service.SingboxProxyService
import dev.amirzr.singbox.service.SingboxVPNService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import java.io.File

/**
 * Stateless SDK orchestrator.
 *
 * Manages the service lifecycle and event dispatch only.
 * No profiles, settings, logs, or connections are stored here.
 * All configuration is passed at [connect] call time.
 *
 * The VPN service runs in the `:vpn` process, so this class exists in two
 * independent copies (UI process and `:vpn`). Nothing can be shared through
 * fields or SharedPreferences:
 *
 *  - the service persists its real state to [ServiceConfigStore] (files);
 *  - the UI process runs [startUiSync], which derives the service state from
 *    that file + the liveness of the `:vpn` process, and drives
 *    [serviceState] from it. The command socket is only used for telemetry
 *    (traffic, logs, connections) and never decides "started"/"stopped";
 *  - [disconnect] reaches the service through an explicit stop command
 *    intent (plus `stopService` as a fallback).
 */
class SingboxManager(private val context: Context) {

    companion object {
        private const val TAG = "SingboxManager"

        /** Right after connect() the `:vpn` process may not exist yet. */
        private const val CONNECT_GRACE_MS = 30_000L
        private const val STATE_SYNC_INTERVAL_MS = 300L
        private const val COMMAND_RECONNECT_INTERVAL_MS = 3_000L

        @Volatile
        private var _instance: SingboxManager? = null

        fun getInstance(context: Context): SingboxManager {
            return _instance ?: synchronized(this) {
                _instance ?: SingboxManager(context.applicationContext).also { _instance = it }
            }
        }

        internal fun resetForTest() {
            synchronized(this) { _instance = null }
        }
    }

    // ── Public streams ────────────────────────────────────────────────────────

    private val _serviceState = MutableStateFlow(SingboxConstants.STATE_STOPPED)
    val serviceState: StateFlow<Int> = _serviceState

    private val _trafficStats = MutableSharedFlow<Map<String, Any>>(replay = 1)
    val trafficStats: SharedFlow<Map<String, Any>> = _trafficStats

    private val _logs = MutableSharedFlow<List<Map<String, Any>>>(extraBufferCapacity = 128)
    val logs: SharedFlow<List<Map<String, Any>>> = _logs

    private val _connections = MutableSharedFlow<List<Map<String, Any>>>(replay = 1)
    val connections: SharedFlow<List<Map<String, Any>>> = _connections

    private val _groups = MutableSharedFlow<List<Map<String, Any>>>(replay = 1)
    val groups: SharedFlow<List<Map<String, Any>>> = _groups

    private val _clashMode = MutableSharedFlow<String>(replay = 1)
    val clashMode: SharedFlow<String> = _clashMode

    private val _clashModes = MutableSharedFlow<List<String>>(replay = 1)
    val clashModes: SharedFlow<List<String>> = _clashModes

    private val _alerts = MutableSharedFlow<String>(extraBufferCapacity = 32)
    val alerts: SharedFlow<String> = _alerts

    // ── Internals ─────────────────────────────────────────────────────────────

    private var commandClient: SingboxCommandClient? = null

    /** UI-process only: periodic reconciliation of [serviceState] with disk. */
    private val uiScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var uiSyncJob: Job? = null

    @Volatile private var uiSyncActive = false
    @Volatile private var connectRequestedAt = 0L
    private var lastCommandConnectAt = 0L

    // ── Service lifecycle ─────────────────────────────────────────────────────

    fun connect(options: SessionOptions) {
        if (uiSyncActive) refreshServiceState()
        if (_serviceState.value != SingboxConstants.STATE_STOPPED) return

        connectRequestedAt = SystemClock.elapsedRealtime()
        if (uiSyncActive) {
            // Marks "a start was requested" so the UI keeps showing STARTING
            // until the service reports something real (started/stopped).
            ServiceConfigStore.saveState(
                context,
                options.networkMode,
                SingboxConstants.SERVICE_STATE_PENDING,
            )
        }

        val intent = buildServiceIntent(options.networkMode).apply {
            putExtra(SessionOptions.EXTRA_KEY, JSONObject(options.toMap()).toString())
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        } catch (e: Exception) {
            // Nothing was started — do not leave a "pending" marker that would
            // keep the UI in STARTING.
            if (uiSyncActive) {
                ServiceConfigStore.saveState(
                    context,
                    options.networkMode,
                    SingboxConstants.SERVICE_STATE_STOPPED,
                )
            }
            throw e
        }
        _serviceState.value = SingboxConstants.STATE_STARTING
    }

    // Slow eMMC on TV boxes can take well over 15s for the first core start.
    suspend fun connectAwait(options: SessionOptions, timeoutMs: Long = 30_000L): Result<Unit> {
        connect(options)
        return try {
            withTimeout(timeoutMs) {
                serviceState
                    .filter { it == SingboxConstants.STATE_STARTED || it == SingboxConstants.STATE_STOPPED }
                    .first()
                    .let { state ->
                        if (state == SingboxConstants.STATE_STARTED) Result.success(Unit)
                        else Result.failure(RuntimeException("Service failed to start"))
                    }
            }
        } catch (e: TimeoutCancellationException) {
            if (uiSyncActive) refreshServiceState()
            Result.failure(RuntimeException("Service start timed out after ${timeoutMs}ms"))
        }
    }

    fun disconnect() {
        Log.i(TAG, "disconnect requested")
        disconnectCommandClient()
        ServiceConfigStore.clear(context)

        val vpn = SingboxVPNService.instance
        val proxy = SingboxProxyService.instance
        when {
            vpn != null -> vpn.stopGracefully()
            proxy != null -> proxy.stopGracefully()
            else -> {
                // The service runs in another process, so its singleton is not
                // reachable from here. Send an explicit stop command (runs the
                // graceful shutdown inside that process) and also ask the
                // system to stop the service as a fallback. Both paths end in
                // shutdown(), which closes the TUN first.
                val state = ServiceConfigStore.readState(context)
                if (state?.mode == SingboxConstants.MODE_VPN && isVpnProcessAlive(state.pid)) {
                    sendStopCommand(SingboxVPNService::class.java)
                }
                runCatching { context.stopService(Intent(context, SingboxVPNService::class.java)) }
                runCatching { context.stopService(Intent(context, SingboxProxyService::class.java)) }
            }
        }

        if (uiSyncActive) refreshServiceState()
    }

    private fun sendStopCommand(serviceClass: Class<*>) {
        runCatching {
            context.startService(
                Intent(context, serviceClass).setAction(SingboxConstants.ACTION_STOP_SERVICE)
            )
        }.onFailure { Log.w(TAG, "Cannot send stop command to ${serviceClass.simpleName}", it) }
    }

    fun reloadConfig() {
        commandClient?.serviceReload()
    }

    fun dispose() {
        stopUiSync()
        disconnectCommandClient()
        synchronized(Companion) { _instance = null }
    }

    private fun buildServiceIntent(networkMode: String): Intent = when (networkMode) {
        SingboxConstants.MODE_PROXY -> Intent(context, SingboxProxyService::class.java)
        else -> Intent(context, SingboxVPNService::class.java)
    }

    // ── Cross-process state (UI process) ──────────────────────────────────────

    /**
     * Starts reconciling [serviceState] with the persisted service state and
     * the `:vpn` process liveness. Called by the Flutter plugin, which only
     * runs in the UI process.
     */
    fun startUiSync() {
        uiSyncActive = true
        if (uiSyncJob?.isActive == true) return
        uiSyncJob = uiScope.launch {
            while (isActive) {
                runCatching { syncFromService() }
                    .onFailure { Log.w(TAG, "State sync failed", it) }
                delay(STATE_SYNC_INTERVAL_MS)
            }
        }
    }

    fun stopUiSync() {
        uiSyncActive = false
        uiSyncJob?.cancel()
        uiSyncJob = null
    }

    /**
     * Recomputes the state from disk and process liveness, updates
     * [serviceState] and returns the current value. Outside the UI process it
     * simply returns the in-process state.
     */
    fun refreshServiceState(): Int {
        if (!uiSyncActive) return _serviceState.value
        val next = computeUiState()
        if (_serviceState.value != next) {
            Log.i(TAG, "Service state: ${_serviceState.value} -> $next")
            _serviceState.value = next
        }
        return next
    }

    private fun syncFromService() {
        val next = computeUiState()
        if (_serviceState.value != next) {
            Log.i(TAG, "Service state (sync): ${_serviceState.value} -> $next")
            _serviceState.value = next
        }

        if (next == SingboxConstants.STATE_STARTED) {
            // Telemetry socket is independent from the tunnel state: reconnect
            // it whenever the service is confirmed up.
            if (commandClient == null &&
                SystemClock.elapsedRealtime() - lastCommandConnectAt > COMMAND_RECONNECT_INTERVAL_MS
            ) {
                lastCommandConnectAt = SystemClock.elapsedRealtime()
                connectCommandClient()
            }
        } else if (commandClient != null) {
            disconnectCommandClient()
        }
    }

    private fun computeUiState(): Int {
        val persisted = ServiceConfigStore.readState(context)
        val now = SystemClock.elapsedRealtime()

        // connect() writes "pending" and starts the service asynchronously.
        // Until the service reports anything real, keep showing STARTING.
        if (persisted?.state == SingboxConstants.SERVICE_STATE_PENDING &&
            connectRequestedAt > 0 &&
            now - connectRequestedAt in 0 until CONNECT_GRACE_MS
        ) {
            return SingboxConstants.STATE_STARTING
        }

        return deriveState(persisted)
    }

    private fun deriveState(persisted: ServiceConfigStore.PersistedState?): Int {
        if (persisted == null) return SingboxConstants.STATE_STOPPED
        val alive = when (persisted.mode) {
            // The proxy service lives in the UI process itself.
            SingboxConstants.MODE_PROXY -> true
            else -> isVpnProcessAlive(persisted.pid)
        }
        if (!alive) return SingboxConstants.STATE_STOPPED
        return when (persisted.state) {
            SingboxConstants.SERVICE_STATE_STARTED -> SingboxConstants.STATE_STARTED
            SingboxConstants.SERVICE_STATE_STARTING,
            SingboxConstants.SERVICE_STATE_PENDING -> SingboxConstants.STATE_STARTING
            else -> SingboxConstants.STATE_STOPPED
        }
    }

    /**
     * Whether the `:vpn` process is still alive. A dead process cannot keep a
     * TUN interface open, so its persisted state must be ignored.
     */
    @Suppress("DEPRECATION")
    private fun isVpnProcessAlive(pid: Int?): Boolean {
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val target = "${context.packageName}:vpn"
        val listed = runCatching {
            am?.runningAppProcesses?.any { it.processName == target } ?: false
        }.getOrDefault(false)
        if (listed) return true

        // Fallback for devices where the process list is restricted: the pid
        // recorded by the state writer must exist and must not be this process.
        if (pid != null && pid > 0 && pid != android.os.Process.myPid()) {
            return runCatching { File("/proc/$pid").exists() }.getOrDefault(false)
        }
        return false
    }

    // ── VPN permission ────────────────────────────────────────────────────────

    fun needsVPNPermission(): Intent? = VpnService.prepare(context)

    // ── CommandClient ─────────────────────────────────────────────────────────

    /** Attempt to connect to a service that may already be running (e.g. after a cold start). */
    fun tryConnectToRunningService() = connectCommandClient()

    private fun connectCommandClient() {
        disconnectCommandClient()
        commandClient = SingboxCommandClient(handler = clientHandler)
        commandClient?.connect()
    }

    private fun disconnectCommandClient() {
        commandClient?.disconnect()
        commandClient = null
    }

    private val clientHandler = object : SingboxCommandClient.Handler {

        override fun onConnected() {
            // A live command socket proves the core is up. Losing it (see
            // onDisconnected) proves nothing — the tunnel may keep running.
            _serviceState.value = SingboxConstants.STATE_STARTED
            Log.i(TAG, "CommandClient connected")
        }

        override fun onDisconnected(message: String) {
            // Do NOT set the service state here. The socket is telemetry only;
            // the state comes from disk + process liveness (see syncFromService).
            commandClient = null
            Log.i(TAG, "CommandClient disconnected: $message")
        }

        override fun onStatus(stats: Map<String, Any>) {
            _trafficStats.tryEmit(stats)
        }

        override fun onLogs(entries: List<Map<String, Any>>) {
            _logs.tryEmit(entries)
        }

        override fun onGroups(groups: List<Map<String, Any>>) {
            _groups.tryEmit(groups)
        }

        override fun onConnections(conns: List<Map<String, Any>>) {
            _connections.tryEmit(conns)
        }

        override fun onClashModes(modes: List<String>, current: String) {
            _clashModes.tryEmit(modes)
            _clashMode.tryEmit(current)
        }

        override fun onClashModeChanged(mode: String) {
            _clashMode.tryEmit(mode)
        }

        override fun onAlert(message: String) {
            _alerts.tryEmit(message)
        }
    }

    // ── Outbound / Clash / Connection actions ─────────────────────────────────

    fun selectOutbound(groupTag: String, outboundTag: String) {
        commandClient?.selectOutbound(groupTag, outboundTag)
    }

    fun urlTest(groupTag: String) {
        commandClient?.urlTest(groupTag)
    }

    fun setClashMode(mode: String) {
        commandClient?.setClashMode(mode)
    }

    fun closeConnection(id: String) {
        commandClient?.closeConnection(id)
    }

    fun closeAllConnections() {
        commandClient?.closeAllConnections()
    }

    // ── Point-in-time queries (delegate to CommandClient) ─────────────────────

    fun getTrafficSnapshot(): Map<String, Any> {
        return commandClient?.getLastStats() ?: mapOf(
            "uplinkBps" to 0, "downlinkBps" to 0,
            "uplinkTotalBytes" to 0, "downlinkTotalBytes" to 0,
            "memoryBytes" to 0, "goroutines" to 0,
            "connectionsIn" to 0, "connectionsOut" to 0,
        )
    }

    fun getSystemProxyStatus(): Map<String, Any> {
        return commandClient?.getSystemProxyStatus()
            ?: mapOf("available" to false, "enabled" to false)
    }

    fun setSystemProxyEnabled(enabled: Boolean) {
        commandClient?.setSystemProxyEnabled(enabled)
    }

    // ── Service state notifications (called by services in `:vpn`) ────────────

    fun notifyServiceStarted() {
        _serviceState.value = SingboxConstants.STATE_STARTED
        connectCommandClient()
    }

    fun notifyServiceState(state: Int) {
        _serviceState.value = state
        if (state == SingboxConstants.STATE_STOPPED) {
            disconnectCommandClient()
        }
    }

    fun notifyAlert(message: String) {
        _alerts.tryEmit(message)
    }
}
