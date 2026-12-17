package dev.amirzr.singbox.service

import android.content.Context

/**
 * Persistent "last desired session" state.
 *
 * Lives in the app's private SharedPreferences so it survives both a service
 * restart and a process kill. Every write uses [commit] (not `apply`): the
 * low-memory killer can stop the process before an async disk flush finishes,
 * and losing the session means a sticky-service restart has nothing to
 * restore from.
 */
object ServiceConfigStore {

    private const val PREFS_NAME = "singbox_service_state"
    private const val KEY_ACTIVE_CONFIG = "active_session_options_json"
    private const val KEY_BASE_PATH = "engine_base_path"
    private const val KEY_WORKING_PATH = "engine_working_path"
    private const val KEY_TEMP_PATH = "engine_temp_path"

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun save(context: Context, configJson: String) {
        prefs(context).edit().putString(KEY_ACTIVE_CONFIG, configJson).commit()
    }

    fun load(context: Context): String? = prefs(context).getString(KEY_ACTIVE_CONFIG, null)

    fun clear(context: Context) {
        prefs(context).edit().remove(KEY_ACTIVE_CONFIG).commit()
    }

    /**
     * Engine paths are chosen by Flutter (path_provider). A service restarted
     * by Android has no Flutter engine, so it must reuse exactly the same
     * paths — otherwise its working directory diverges from the one the
     * config refers to.
     */
    fun savePaths(context: Context, base: String, working: String, temp: String) {
        prefs(context).edit()
            .putString(KEY_BASE_PATH, base)
            .putString(KEY_WORKING_PATH, working)
            .putString(KEY_TEMP_PATH, temp)
            .commit()
    }

    fun loadPaths(context: Context): List<String>? {
        val p = prefs(context)
        val base = p.getString(KEY_BASE_PATH, null) ?: return null
        val working = p.getString(KEY_WORKING_PATH, null) ?: return null
        val temp = p.getString(KEY_TEMP_PATH, null) ?: return null
        return listOf(base, working, temp)
    }
}
