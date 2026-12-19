package dev.amirzr.singbox.service

import android.content.Context
import java.io.File

/**
 * Last desired VPN session, stored as plain files in the app's private dir.
 *
 * Deliberately NOT SharedPreferences: those are cached per process, and the
 * VPN runs in `:vpn` while disconnect happens from the UI process. A cached
 * prefs instance in `:vpn` would happily "restore" a session the user had
 * already stopped. Files are re-read on every access in every process, so an
 * explicit disconnect is visible immediately everywhere.
 *
 * Writes are atomic (temp + rename) and synchronous, so a low-memory kill
 * cannot lose a half-written state.
 */
object ServiceConfigStore {

    private const val DIR = "singbox_state"
    private const val CONFIG_FILE = "active_session.json"
    private const val PATHS_FILE = "engine_paths.txt"
    private const val WANTED_FILE = "wanted"

    private fun stateDir(context: Context): File =
        File(context.filesDir, DIR).apply { mkdirs() }

    private fun writeAtomic(file: File, content: String) {
        val tmp = File(file.parentFile, "${file.name}.tmp")
        try {
            tmp.writeText(content, Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(content, Charsets.UTF_8)
                tmp.delete()
            }
        } catch (e: Exception) {
            tmp.delete()
            throw e
        }
    }

    fun save(context: Context, configJson: String) {
        writeAtomic(File(stateDir(context), CONFIG_FILE), configJson)
        writeAtomic(File(stateDir(context), WANTED_FILE), "1")
    }

    fun load(context: Context): String? {
        val file = File(stateDir(context), CONFIG_FILE)
        return if (file.exists()) file.readText(Charsets.UTF_8).takeIf { it.isNotBlank() } else null
    }

    /** Removes the desired state. After this nothing may auto-restore. */
    fun clear(context: Context) {
        val dir = stateDir(context)
        File(dir, CONFIG_FILE).delete()
        File(dir, "$CONFIG_FILE.tmp").delete()
        writeAtomic(File(dir, WANTED_FILE), "0")
    }

    /** False after an explicit disconnect — even if a late service start tries to save. */
    fun isWanted(context: Context): Boolean {
        val file = File(stateDir(context), WANTED_FILE)
        return file.exists() && file.readText(Charsets.UTF_8).trim() == "1"
    }

    fun savePaths(context: Context, base: String, working: String, temp: String) {
        writeAtomic(
            File(stateDir(context), PATHS_FILE),
            listOf(base, working, temp).joinToString("\n"),
        )
    }

    fun loadPaths(context: Context): List<String>? {
        val file = File(stateDir(context), PATHS_FILE)
        if (!file.exists()) return null
        val lines = file.readText(Charsets.UTF_8).lineSequence().filter { it.isNotBlank() }.toList()
        return lines.takeIf { it.size == 3 }
    }
}
