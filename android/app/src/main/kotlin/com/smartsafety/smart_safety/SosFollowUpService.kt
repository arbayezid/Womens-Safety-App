package com.smartsafety.smart_safety

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Runs the follow-up location SMS engine while an SOS is active, also when the app is closed.
 *
 * Every [TICK_MS] it calls the Dart engine (`followUpTick`) through [DeadlineDartRunner]: in the
 * open app if there is one, otherwise in the headless engine, which it keeps alive meanwhile. All
 * decisions and state are in Dart; this service only provides the clock, the GPS fixes, the mobile
 * network state and a process that Android does not kill.
 */
class SosFollowUpService : Service() {
    companion object {
        private const val TAG = "WG/SosFollowUp"
        private const val PREFS = "sos_follow_up"
        private const val KEY_ACTIVE = "active"

        /**
         * Same notification as the app's live tracking service (BackgroundServiceManager), so an
         * active SOS shows one notification and the Silent Panic disguise covers both services.
         */
        private const val NOTIFICATION_ID = 888

        private const val TICK_MS = 30_000L
        private const val FIRST_TICK_MS = 5_000L
        /** Longest a tick can take: a GPS wait, a tracking write and SMS confirmations on two SIMs. */
        private const val TICK_TIMEOUT_MS = 120_000L
        private const val WAKE_LOCK_MS = 10 * 60_000L
        private const val GPS_INTERVAL_MS = 5_000L
        private const val NETWORK_INTERVAL_MS = 15_000L
        private const val MAX_FIXES = 20

        @Volatile
        var isRunning = false
            private set

        @Volatile
        private var isForeground = false

        /** Running, but Android refused its own foreground status: another service must stay up. */
        val needsHost: Boolean get() = isRunning && !isForeground

        /** Counts starts: a tick's "stop" must not end a follow-up that was started meanwhile. */
        private var startCount = 0

        private val hostListeners = LinkedHashSet<(Boolean) -> Unit>()

        /** [listener] is told (main thread) whenever [needsHost] may have changed. */
        fun addHostListener(listener: (Boolean) -> Unit) {
            hostListeners += listener
        }

        fun removeHostListener(listener: (Boolean) -> Unit) {
            hostListeners -= listener
        }

        private fun notifyHosts() = hostListeners.toList().forEach { it(needsHost) }

        private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        fun start(context: Context): Boolean {
            startCount++
            prefs(context).edit().putBoolean(KEY_ACTIVE, true).apply()
            // With the app on screen, start again: it may be allowed the location type only now.
            if (isRunning && isForeground && MainActivity.foregroundActivity() == null) return true
            val intent = Intent(context, SosFollowUpService::class.java)
            try {
                ContextCompat.startForegroundService(context, intent)
                return true
            } catch (e: Exception) {
                // Android 12+ refuses some starts from the background. The pendant link, guardian
                // listener or safety-check service keeps the process up, so a plain start works.
                Log.w(TAG, "Foreground start refused; starting as a plain service", e)
            }
            return try {
                context.startService(intent) != null
            } catch (e: Exception) {
                Log.e(TAG, "Could not start", e)
                prefs(context).edit().putBoolean(KEY_ACTIVE, false).apply()
                false
            }
        }

        fun stop(context: Context) {
            prefs(context).edit().putBoolean(KEY_ACTIVE, false).apply()
            isForeground = false // a start right after this must start the service again
            context.stopService(Intent(context, SosFollowUpService::class.java))
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val fixes = ArrayDeque<Location>()
    private val lateFailures = mutableListOf<Map<String, Any?>>()
    private var cellMonitor: CellularServiceMonitor? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var begun = false
    private var destroyed = false
    private var locationOn = false
    private var tickInFlight = false
    private var serviceReturned = false
    private val tickRunnable = Runnable { tick() }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        isForeground = enterForeground(withLocation = true)
        // A sticky restart after Android killed the process (null intent) only continues a
        // follow-up that was still running.
        if (!prefs(this).getBoolean(KEY_ACTIVE, false)) {
            stopSelf()
            return START_NOT_STICKY
        }
        begin()
        notifyHosts()
        return START_STICKY
    }

    override fun onDestroy() {
        destroyed = true
        isRunning = false
        isForeground = false
        handler.removeCallbacksAndMessages(null)
        SmsSender.lateFailureListener = null
        cellMonitor?.stop()
        cellMonitor = null
        runCatching { getSystemService(LocationManager::class.java)?.removeUpdates(locationListener) }
        wakeLock?.let { if (it.isHeld) runCatching { it.release() } }
        wakeLock = null
        DeadlineDartRunner.destroyHeadless() // frees the headless engine once nothing else uses it
        notifyHosts()
        Log.i(TAG, "Follow-up stopped")
        super.onDestroy()
    }

    private fun begin() {
        startLocation()
        if (begun) return
        begun = true
        Log.i(TAG, "Follow-up started (foreground: $isForeground)")
        SmsSender.lateFailureListener = { recipient, tag ->
            handler.post { lateFailures += mapOf("recipient" to recipient, "tag" to tag) }
        }
        cellMonitor = CellularServiceMonitor(this) {
            Log.i(TAG, "Mobile network is back")
            serviceReturned = true
            tick()
        }.also { it.start() }
        acquireWakeLock()
        handler.postDelayed(tickRunnable, FIRST_TICK_MS)
    }

    // ── Tick ─────────────────────────────────────────────────────────────────

    private fun tick() {
        handler.removeCallbacks(tickRunnable)
        if (tickInFlight) return // a pending serviceReturned runs right after this tick
        tickInFlight = true
        acquireWakeLock()
        startLocation() // permission or a provider may have become available meanwhile

        val returned = serviceReturned
        serviceReturned = false
        val reported = lateFailures.toList()
        val startsBefore = startCount
        val args = mapOf(
            "serviceReturned" to returned,
            "inService" to cellMonitor?.inService,
            "fixes" to fixes.map(::fixMap),
            "lateFailures" to reported,
        )
        DeadlineDartRunner.run(this, "followUpTick", args, TICK_TIMEOUT_MS) { result ->
            tickInFlight = false
            if (!destroyed) {
                if (result != null) {
                    lateFailures.removeAll(reported.toSet())
                } else if (returned) {
                    serviceReturned = true
                }
                when {
                    result == "stop" && startsBefore == startCount -> stop(this)
                    serviceReturned && result != null -> tick()
                    else -> handler.postDelayed(tickRunnable, TICK_MS)
                }
            }
            // The app is open again: it runs the ticks itself.
            if (DeadlineDartRunner.mainMessenger != null) DeadlineDartRunner.destroyHeadless()
        }
    }

    private fun acquireWakeLock() {
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "WomanGuard:SosFollowUp")
            ?.apply { setReferenceCounted(false) }
            ?.also { wakeLock = it }
        lock?.acquire(WAKE_LOCK_MS)
    }

    // ── Location ─────────────────────────────────────────────────────────────

    private fun hasLocationPermission() = listOf(
        Manifest.permission.ACCESS_FINE_LOCATION,
        Manifest.permission.ACCESS_COARSE_LOCATION,
    ).any { ContextCompat.checkSelfPermission(this, it) == PackageManager.PERMISSION_GRANTED }

    /** Reads the GPS chip directly, which works without internet. */
    @SuppressLint("MissingPermission")
    private fun startLocation() {
        if (locationOn || !hasLocationPermission()) return
        val manager = getSystemService(LocationManager::class.java) ?: return
        for ((provider, interval) in listOf(
            LocationManager.GPS_PROVIDER to GPS_INTERVAL_MS,
            LocationManager.NETWORK_PROVIDER to NETWORK_INTERVAL_MS,
        )) {
            try {
                manager.requestLocationUpdates(provider, interval, 0f, locationListener, Looper.getMainLooper())
                locationOn = true
            } catch (e: Exception) {
                Log.w(TAG, "No updates from $provider", e)
            }
        }
    }

    private val locationListener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            fixes.addLast(location)
            while (fixes.size > MAX_FIXES) fixes.removeFirst()
        }

        // Abstract before Android 11.
        @Deprecated("Deprecated in Java")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit
        override fun onProviderEnabled(provider: String) = Unit
        override fun onProviderDisabled(provider: String) = Unit
    }

    private fun fixMap(l: Location): Map<String, Any?> {
        // Elapsed-realtime age, so a wrong wall clock cannot make a fix look old or new.
        val elapsed = (SystemClock.elapsedRealtimeNanos() - l.elapsedRealtimeNanos) / 1_000_000
        val ageMs = if (l.elapsedRealtimeNanos > 0 && elapsed >= 0) elapsed else System.currentTimeMillis() - l.time
        return mapOf(
            "latitude" to l.latitude,
            "longitude" to l.longitude,
            "accuracy" to if (l.hasAccuracy()) l.accuracy.toDouble() else 0.0,
            "ageMs" to ageMs.coerceAtLeast(0),
            "speed" to if (l.hasSpeed()) l.speed.toDouble() else null,
            "bearing" to if (l.hasBearing()) l.bearing.toDouble() else null,
        )
    }

    // ── Notification ─────────────────────────────────────────────────────────

    private fun buildNotification(): Notification {
        NotificationChannels.ensureCreated(this)
        // Silent Panic: the Dart side sets this flag before the SOS is sent.
        val disguised = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            .getBoolean("flutter.sec_duress_active", false)
        @SuppressLint("DiscouragedApi") // the icon belongs to the flutter_background_service plugin
        val icon = resources.getIdentifier("ic_bg_service_small", "drawable", packageName)
        val builder = NotificationCompat.Builder(this, NotificationChannels.SOS_STATUS)
            .setSmallIcon(if (icon != 0) icon else R.mipmap.ic_launcher)
            .setContentTitle(if (disguised) "Calculator" else "SOS active · sharing your location")
            .setContentText(
                if (disguised) "Running background mathematical process"
                else "Broadcasting live coordinates to your guardians"
            )
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
        packageManager.getLaunchIntentForPackage(packageName)?.let {
            builder.setContentIntent(
                PendingIntent.getActivity(
                    this, NOTIFICATION_ID, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                )
            )
        }
        return builder.build()
    }

    /**
     * Android 14+ allows the location type only with the app on screen or with "Allow all the time"
     * location access; otherwise specialUse keeps the engine running.
     */
    private fun locationType(): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0
        val onScreen = MainActivity.foregroundActivity() != null && hasLocationPermission()
        return if (onScreen) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else LocationFgs.typeIfAllowed(this)
    }

    private fun enterForeground(withLocation: Boolean): Boolean = try {
        var type = if (withLocation) locationType() else 0
        if (type == 0 && Build.VERSION.SDK_INT >= 34) type = ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
        ServiceCompat.startForeground(this, NOTIFICATION_ID, buildNotification(), type)
        true
    } catch (e: Exception) {
        Log.w(TAG, "startForeground failed (location: $withLocation)", e)
        if (withLocation) enterForeground(withLocation = false) else false
    }
}
