package ru.server905911.viva

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import dev.amirzr.singbox.receivers.BootReceiver
import dev.amirzr.singbox.receivers.VpnAutoStart

/**
 * The SDK's BootReceiver only re-broadcasts DEVICE_BOOTED. The host app has to
 * decide whether to reconnect — this is that decision point.
 */
class BootRestartReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != BootReceiver.ACTION_DEVICE_BOOTED) return
        VpnAutoStart.restoreIfNeeded(context)
    }
}
