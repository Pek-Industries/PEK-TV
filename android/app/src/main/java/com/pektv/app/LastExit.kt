package com.pektv.app

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Why did PEK TV close last time? Android 11+ keeps the reason for each ended process (crash, native crash, "not responding",
 * killed for memory, the person closed it ...). At start-up the most recent ones are written to files/last_exit.txt, so a
 * tester whose app "just closes" (issue #13) can type `lastexit` in the developer console and send what it says. Only this
 * app's own records are read, and nothing leaves the device.
 */
object LastExit {
    private const val FILE = "last_exit.txt"
    private const val MAX_TRACE = 48 * 1024

    fun record(ctx: Context) {
        if (Build.VERSION.SDK_INT < 30) return
        try {
            val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            val list = am.getHistoricalProcessExitReasons(ctx.packageName, 0, 3)
            if (list.isEmpty()) return
            val fmt = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US)
            val out = StringBuilder()
            for ((i, e) in list.withIndex()) {
                out.append(if (i == 0) "Last exit\n" else "\nBefore that\n")
                out.append("  when        ").append(fmt.format(Date(e.timestamp))).append('\n')
                out.append("  reason      ").append(reasonName(e.reason)).append('\n')
                if (!e.description.isNullOrBlank()) out.append("  detail      ").append(e.description).append('\n')
                out.append("  process     ").append(e.processName).append(" (status ").append(e.status).append(")\n")
                out.append("  memory      ").append(e.pss / 1024).append(" MB in use\n")
                // A native crash or "not responding" carries the stack the system saved: the part that says where it happened.
                if (i == 0 && (e.reason == ApplicationExitInfo.REASON_CRASH_NATIVE || e.reason == ApplicationExitInfo.REASON_ANR)) {
                    try {
                        e.traceInputStream?.use { s ->
                            out.append("  trace\n").append(readableTrace(s.readBytes())).append('\n')
                        }
                    } catch (t: Throwable) { /* no trace kept */ }
                }
            }
            File(ctx.filesDir, FILE).writeText(out.toString())
            Log.i("PEK", "last exit: " + reasonName(list[0].reason) + " " + (list[0].description ?: ""))
        } catch (t: Throwable) {
            Log.w("PEK", "could not read the last exit reason", t)
        }
    }

    /**
     * An ANR trace is text. A native crash's is a tombstone, which Android 12+ stores as protobuf: then only its readable
     * pieces are kept (library paths, function names, the signal), like the `strings` tool, which is what tells where it crashed.
     */
    private fun readableTrace(bytes: ByteArray): String {
        val n = minOf(bytes.size, 512 * 1024)
        var printable = 0
        for (i in 0 until n) {
            val b = bytes[i].toInt() and 0xff
            if (b == 9 || b == 10 || b == 13 || b in 32..126) printable++
        }
        if (n == 0) return ""
        if (printable >= n * 0.9) return String(bytes, 0, minOf(n, MAX_TRACE), Charsets.UTF_8)
        val out = StringBuilder()
        val run = StringBuilder()
        var last = ""
        fun flush() {
            if (run.length >= 6) {
                val piece = run.toString()
                if (piece != last) { out.append("    ").append(piece).append('\n'); last = piece }
            }
            run.setLength(0)
        }
        for (i in 0 until n) {
            val b = bytes[i].toInt() and 0xff
            if (b in 32..126) run.append(b.toChar()) else flush()
            if (out.length > MAX_TRACE) break
        }
        flush()
        return out.toString()
    }

    // Only called after the SDK_INT >= 30 check in record().
    private fun reasonName(r: Int): String = when (r) {
        ApplicationExitInfo.REASON_EXIT_SELF -> "closed itself (Exit, or a normal end)"
        ApplicationExitInfo.REASON_SIGNALED -> "stopped by a signal"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "killed by the system: low memory"
        ApplicationExitInfo.REASON_CRASH -> "CRASH (Java / Kotlin)"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH (native code: player, server or a library)"
        ApplicationExitInfo.REASON_ANR -> "NOT RESPONDING (the system closed it)"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "failed to start"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "a permission was changed"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "killed by the system: too much CPU / battery"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "closed by the person (force stop, recent apps)"
        ApplicationExitInfo.REASON_USER_STOPPED -> "the user profile was stopped"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "a process it depends on died"
        ApplicationExitInfo.REASON_OTHER -> "killed by the system (other)"
        else -> "unknown ($r)"
    }
}
