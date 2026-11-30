package com.smartsafety.smart_safety

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.telephony.PhoneStateListener
import android.telephony.ServiceState
import android.telephony.SubscriptionManager
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat

/**
 * Watches the mobile voice/SMS network of every SIM (not internet data) and calls [onReturned] on
 * the main thread when service comes back after being lost.
 *
 * Service state needs no permission of its own. READ_PHONE_STATE, which the app already has for
 * SMS, is only used to list the SIMs; without it the default SIM is watched.
 */
class CellularServiceMonitor(private val context: Context, private val onReturned: () -> Unit) {
    companion object {
        private const val TAG = "WG/CellService"
    }

    private val handler = Handler(Looper.getMainLooper())
    private val states = HashMap<Int, Boolean>()
    private val cleanups = mutableListOf<() -> Unit>()

    /** Whether any SIM has service; null until the first report. */
    var inService: Boolean? = null
        private set

    fun start() {
        val base = context.getSystemService(TelephonyManager::class.java) ?: return
        val subscriptions = activeSubscriptions()
        if (subscriptions.isEmpty()) {
            watch(base, SubscriptionManager.INVALID_SUBSCRIPTION_ID)
        } else {
            subscriptions.forEach { watch(base.createForSubscriptionId(it), it) }
        }
    }

    fun stop() {
        cleanups.forEach { runCatching(it) }
        cleanups.clear()
        handler.removeCallbacksAndMessages(null)
    }

    private fun activeSubscriptions(): List<Int> {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.READ_PHONE_STATE) !=
            PackageManager.PERMISSION_GRANTED
        ) return emptyList()
        return try {
            context.getSystemService(SubscriptionManager::class.java)
                ?.activeSubscriptionInfoList?.map { it.subscriptionId } ?: emptyList()
        } catch (e: Exception) {
            Log.w(TAG, "Cannot list SIM cards", e)
            emptyList()
        }
    }

    private fun watch(telephony: TelephonyManager, subscriptionId: Int) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val callback = StateCallback { onState(subscriptionId, it) }
                telephony.registerTelephonyCallback(ContextCompat.getMainExecutor(context), callback)
                cleanups += { telephony.unregisterTelephonyCallback(callback) }
            } else {
                watchLegacy(telephony, subscriptionId)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Cannot watch service state of SIM $subscriptionId", e)
        }
    }

    @Suppress("DEPRECATION")
    private fun watchLegacy(telephony: TelephonyManager, subscriptionId: Int) {
        val listener = object : PhoneStateListener() {
            @Deprecated("Deprecated in Java")
            override fun onServiceStateChanged(state: ServiceState?) {
                if (state != null) onState(subscriptionId, state)
            }
        }
        telephony.listen(listener, PhoneStateListener.LISTEN_SERVICE_STATE)
        cleanups += { telephony.listen(listener, PhoneStateListener.LISTEN_NONE) }
    }

    private fun onState(subscriptionId: Int, state: ServiceState) {
        states[subscriptionId] = state.state == ServiceState.STATE_IN_SERVICE
        val now = states.values.any { it }
        val before = inService
        inService = now
        if (before == now) return
        Log.i(TAG, "Mobile network in service: $now")
        if (before == false && now) onReturned()
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private class StateCallback(private val onState: (ServiceState) -> Unit) :
        TelephonyCallback(), TelephonyCallback.ServiceStateListener {
        override fun onServiceStateChanged(serviceState: ServiceState) = onState(serviceState)
    }
}
