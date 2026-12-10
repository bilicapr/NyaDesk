package com.nyadesk.android.net

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Monitors Android default network transitions (Wi-Fi <-> 5G/LTE, VPN changes,
 * IP address changes) via [ConnectivityManager.NetworkCallback] and invokes
 * [onNetworkChanged] (debounced) so the embedded Go engine invalidates STUN
 * caches and reconnects signaling immediately.
 */
class AndroidNetworkMonitor(
    context: Context,
    private val onNetworkChanged: () -> Unit,
    private val debounceMs: Long = 300L,
) {
    private val appContext = context.applicationContext
    private val registered = AtomicBoolean(false)
    private val handler = Handler(Looper.getMainLooper())

    @Volatile
    private var lastNetworkId: String? = null

    @Volatile
    private var lastAddressesSignature: String? = null

    private var hasObservedInitialNetwork = false

    private val notifyRunnable = Runnable {
        if (registered.get()) {
            onNetworkChanged()
        }
    }

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            val id = network.toString()
            val prev = lastNetworkId
            lastNetworkId = id
            if (!hasObservedInitialNetwork) {
                hasObservedInitialNetwork = true
                return
            }
            if (prev != id) {
                scheduleNotify()
            }
        }

        override fun onLost(network: Network) {
            if (lastNetworkId == network.toString()) {
                lastNetworkId = null
                lastAddressesSignature = null
            }
            if (hasObservedInitialNetwork) {
                scheduleNotify()
            }
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            val sig = linkProperties.linkAddresses
                .mapNotNull { it.address?.hostAddress }
                .sorted()
                .joinToString(",")
            val prev = lastAddressesSignature
            lastAddressesSignature = sig
            if (!hasObservedInitialNetwork) {
                hasObservedInitialNetwork = true
                lastNetworkId = network.toString()
                return
            }
            if (prev != null && prev != sig) {
                scheduleNotify()
            }
        }
    }

    fun start() {
        if (!registered.compareAndSet(false, true)) return
        hasObservedInitialNetwork = false
        lastNetworkId = null
        lastAddressesSignature = null
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        if (cm == null) {
            registered.set(false)
            return
        }
        runCatching {
            cm.registerDefaultNetworkCallback(callback)
        }.onFailure { err ->
            registered.set(false)
            Log.w(TAG, "Failed to register network callback: ${err.message}")
        }
    }

    fun stop() {
        if (!registered.compareAndSet(true, false)) return
        handler.removeCallbacks(notifyRunnable)
        val cm = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        runCatching {
            cm.unregisterNetworkCallback(callback)
        }.onFailure { err ->
            Log.w(TAG, "Failed to unregister network callback: ${err.message}")
        }
    }

    private fun scheduleNotify() {
        handler.removeCallbacks(notifyRunnable)
        handler.postDelayed(notifyRunnable, debounceMs)
    }

    companion object {
        private const val TAG = "AndroidNetworkMonitor"
    }
}
