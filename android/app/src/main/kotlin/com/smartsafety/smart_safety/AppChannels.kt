package com.smartsafety.smart_safety

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * App-level method channels shared by the UI engine (MainActivity) and the headless engine that
 * runs safety deadlines while the app is closed, so the Dart SOS pipeline behaves the same in both.
 */
object AppChannels {
    private const val TAG = "WG/AppChannels"

    const val DEVICE = "com.smartsafety.smart_safety/device"
    const val SMS = "com.smartsafety.smart_safety/sms"
    const val DEADLINE = "com.smartsafety.smart_safety/deadline"
    const val FOLLOW_UP = "com.smartsafety.smart_safety/follow_up"

    private val mainHandler = Handler(Looper.getMainLooper())

    /** Device, SMS and SOS follow-up channels (identical handlers in every engine). */
    fun registerShared(messenger: BinaryMessenger, context: Context) {
        val app = context.applicationContext
        MethodChannel(messenger, DEVICE).setMethodCallHandler { call, result ->
            when (call.method) {
                "getSdkInt" -> result.success(Build.VERSION.SDK_INT)
                "getManufacturer" -> result.success(Build.MANUFACTURER ?: "")
                "lastGpsFix" -> result.success(lastGpsFix(app))
                "openAutoStartSettings" -> result.success(openAutoStartSettings(app))
                "raiseSirenVolume" -> result.success(SirenVolume.raise(app))
                "restoreSirenVolume" -> {
                    SirenVolume.restore(app)
                    result.success(null)
                }
                "silencePhone" -> result.success(PhoneSilencer.silence(app))
                "restorePhoneSound" -> {
                    PhoneSilencer.restore(app)
                    result.success(null)
                }
                "hasDndAccess" -> result.success(PhoneSilencer.hasAccess(app))
                "openDndAccessSettings" -> result.success(PhoneSilencer.openAccessSettings(app))
                else -> result.notImplemented()
            }
        }
        MethodChannel(messenger, SMS).setMethodCallHandler { call, result -> onSmsCall(app, call, result) }
        MethodChannel(messenger, FOLLOW_UP).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> result.success(SosFollowUpService.start(app))
                "stop" -> {
                    SosFollowUpService.stop(app)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    /** Deadline channel for Dart -> native calls in the UI engine. */
    fun registerDeadline(messenger: BinaryMessenger, context: Context) {
        val app = context.applicationContext
        MethodChannel(messenger, DEADLINE).setMethodCallHandler { call, result -> handleDeadlineCall(app, call, result) }
    }

    private fun onSmsCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "sendSms" -> {
                val recipients = call.argument<List<String>>("recipients") ?: emptyList()
                val message = call.argument<String>("message") ?: ""
                val timeoutMs = (call.argument<Number>("timeoutMs") ?: 20000).toLong()
                SmsSender.sendAsync(context, recipients, message, timeoutMs, call.argument<String>("tag")) { results ->
                    mainHandler.post { result.success(results) }
                }
            }
            "openComposer" -> {
                val recipients = call.argument<List<String>>("recipients") ?: emptyList()
                val message = call.argument<String>("message") ?: ""
                result.success(SmsSender.openComposer(context, recipients, message))
            }
            else -> result.notImplemented()
        }
    }

    fun handleDeadlineCall(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id") ?: ""
        when (call.method) {
            "arm" -> {
                val args = call.arguments as? Map<*, *> ?: return result.success(false)
                result.success(SafetyDeadlines.arm(context, SafetyDeadlines.Deadline.fromArgs(args), args["replace"] == true))
            }
            "prompt" -> {
                val escalateAt = call.argument<Number>("escalateAt")?.toLong() ?: return result.success(false)
                result.success(SafetyDeadlines.prompt(context, id, escalateAt, byApp = true))
            }
            "clear" -> {
                SafetyDeadlines.clear(context, id)
                result.success(null)
            }
            "claim" -> result.success(SafetyDeadlines.claim(context, id))
            "get" -> result.success(SafetyDeadlines.get(context, id)?.toArgs())
            "canScheduleExactAlarms" -> result.success(SafetyDeadlines.canScheduleExactAlarms(context))
            "openExactAlarmSettings" -> result.success(openExactAlarmSettings(context))
            else -> result.notImplemented()
        }
    }

    /**
     * The phone's last fix from the real GPS chip (not Wi-Fi / cell), or null. Indoors the live
     * fix is often a 50-150 m Wi-Fi estimate while this one, taken minutes earlier under open
     * sky, is accurate to a few metres.
     */
    private fun lastGpsFix(context: Context): Map<String, Any?>? {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) return null
        return try {
            val manager = context.getSystemService(LocationManager::class.java) ?: return null
            val fix = manager.getLastKnownLocation(LocationManager.GPS_PROVIDER) ?: return null
            if (!fix.hasAccuracy()) return null
            mapOf(
                "latitude" to fix.latitude,
                "longitude" to fix.longitude,
                "accuracy" to fix.accuracy.toDouble(),
                "speed" to if (fix.hasSpeed()) fix.speed.toDouble() else null,
                "bearing" to if (fix.hasBearing()) fix.bearing.toDouble() else null,
                // Real time of the fix, from elapsed-realtime so a wrong wall clock cannot skew it.
                "ageMs" to (SystemClock.elapsedRealtimeNanos() - fix.elapsedRealtimeNanos) / 1_000_000,
            )
        } catch (e: Exception) {
            Log.w(TAG, "Cannot read last GPS fix", e)
            null
        }
    }

    private fun openExactAlarmSettings(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        return tryStart(
            context,
            Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, Uri.parse("package:${context.packageName}")),
        )
    }

    /** Opens the manufacturer's auto-start / background-launch screen, or the app's details page. */
    private fun openAutoStartSettings(context: Context): Boolean {
        val candidates = listOf(
            // Xiaomi / Redmi / POCO (MIUI, HyperOS)
            ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
            // Oppo / Realme / OnePlus (ColorOS)
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
            ComponentName("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"),
            ComponentName("com.oneplus.security", "com.oneplus.security.chainlaunch.view.ChainLaunchAppListActivity"),
            // Vivo / iQOO
            ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
            ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
            // Samsung (Device care > Battery)
            ComponentName("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"),
            // Huawei / Honor
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
        )
        for (component in candidates) {
            if (tryStart(context, Intent().setComponent(component))) return true
        }
        return tryStart(
            context,
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")),
        )
    }

    private fun tryStart(context: Context, intent: Intent): Boolean = try {
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (e: ActivityNotFoundException) {
        false
    } catch (e: SecurityException) {
        Log.w(TAG, "Not allowed to open ${intent.component ?: intent.action}", e)
        false
    }
}
