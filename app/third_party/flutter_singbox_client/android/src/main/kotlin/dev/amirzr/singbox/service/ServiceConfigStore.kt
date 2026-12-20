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
    private const val STATE_FILE = "service_state"

    /**
     * Where the service really is, shared between processes.
     * [pid] is the process that wrote the record — used to detect a dead
     * `:vpn` process whose state file was left behind by a crash/kill.
     */
    data class PersistedState(val mode: String, val state: String, val pid: Int?)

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

    /**
     * Records where the service actually is ("pending", "starting", "started",
     * "stopped") together with the writing process id. The UI process reads
     * this instead of trusting its own in-memory copy or the command socket.
     */
    fun saveState(context: Context, mode: String, state: String) {
        writeAtomic(
            File(stateDir(context), STATE_FILE),
            "$mode|$state|${android.os.Process.myPid()}",
        )
    }

    fun readState(context: Context): PersistedState? {
        val file = File(stateDir(context), STATE_FILE)
        if (!file.exists()) return null
        return runCatching {
            val parts = file.readText(Charsets.UTF_8).trim().split('|')
            if (parts.size < 2 || parts[0].isEmpty() || parts[1].isEmpty()) return null
            PersistedState(parts[0], parts[1], parts.getOrNull(2)?.toIntOrNull())
        }.getOrNull()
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
