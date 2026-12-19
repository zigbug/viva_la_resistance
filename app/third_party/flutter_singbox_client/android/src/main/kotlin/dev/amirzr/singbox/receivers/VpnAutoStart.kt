package dev.amirzr.singbox.receivers

import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import dev.amirzr.singbox.SingboxConstants
import dev.amirzr.singbox.service.ServiceConfigStore
import dev.amirzr.singbox.service.SingboxProxyService
import dev.amirzr.singbox.service.SingboxVPNService
import org.json.JSONObject

/**
 * Restores the last VPN session from persisted state.
 *
 * Called by the host app after boot / app update. The service is started with
 * no extras on purpose: [SingboxVPNService] detects the missing config JSON
 * and reloads it from [ServiceConfigStore].
 */
object VpnAutoStart {

    private const val TAG = "VpnAutoStart"

    fun restoreIfNeeded(context: Context) {
        if (!ServiceConfigStore.isWanted(context)) {
            Log.i(TAG, "Session is not wanted — nothing to restore")
            return
        }
        val json = ServiceConfigStore.load(context)
        if (json.isNullOrBlank()) {
            Log.i(TAG, "No persisted session — nothing to restore")
            return
        }
        val mode = runCatching {
            JSONObject(json).optString("networkMode", SingboxConstants.MODE_VPN)
        }.getOrDefault(SingboxConstants.MODE_VPN)

        val serviceClass = if (mode == SingboxConstants.MODE_PROXY) {
            SingboxProxyService::class.java
        } else {
            SingboxVPNService::class.java
        }
        val intent = Intent(context, serviceClass)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            Log.i(TAG, "Restore requested for $mode")
        } catch (e: Exception) {
            // Android 12+ forbids starting a foreground service from a
            // BOOT_COMPLETED broadcast. System Always-On VPN is the fallback
            // on those devices.
            Log.w(TAG, "Cannot restore VPN service from boot", e)
        }
    }
}
