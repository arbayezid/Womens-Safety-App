package com.smartsafety.smart_safety

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.content.ContextCompat

/**
 * The `location` foreground-service type, for a service that runs the SOS pipeline while the app
 * is closed (pendant SOS, missed safety check, SOS follow-up SMS). With it GPS can stay on until it
 * locks, which offline (no assisted GPS) can take minutes.
 *
 * Granted only with "Allow all the time" location access: these services run in the background,
 * where Android 14+ refuses the location type with while-in-use access only (the same rule as
 * BackgroundServiceManager on the Dart side).
 */
object LocationFgs {
    /** [ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION] when allowed now, otherwise 0. */
    fun typeIfAllowed(context: Context): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0
        val granted = { permission: String ->
            ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
        }
        val foreground = granted(Manifest.permission.ACCESS_FINE_LOCATION) ||
            granted(Manifest.permission.ACCESS_COARSE_LOCATION)
        val background = granted(Manifest.permission.ACCESS_BACKGROUND_LOCATION)
        return if (foreground && background) ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION else 0
    }
}
