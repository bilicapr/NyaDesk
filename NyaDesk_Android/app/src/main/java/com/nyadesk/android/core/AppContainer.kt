package com.nyadesk.android.core

import android.content.Context
import android.os.Build
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.io.File

/**
 * Application-scoped dependency container wiring [NetTransport], [ControllerSessionManager],
 * and [HostSessionManager].
 *
 * Uses explicit factory hooks or reflective class lookup for feature modules
 * (`net`, `controller`, `host`) with safe stub fallbacks so modules can develop,
 * test, and integrate cleanly without circular dependencies.
 */
class AppContainer(
    val appContext: Context,
    transportFactory: (Context) -> NetTransport = ::createDefaultNetTransport,
    controllerFactory: (Context, NetTransport, CoroutineScope) -> ControllerSessionManager = ::createDefaultControllerManager,
    hostFactory: (Context, NetTransport, CoroutineScope) -> HostSessionManager = ::createDefaultHostManager,
) {
    val appScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    val dataDir: File = File(appContext.filesDir, "nyadesk").apply { mkdirs() }

    val deviceName: String = buildString {
        val manufacturer = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        when {
            model.isBlank() -> append("Android Device")
            manufacturer.isNotBlank() && !model.startsWith(manufacturer, ignoreCase = true) -> {
                append(manufacturer.replaceFirstChar { it.uppercase() })
                append(' ')
                append(model)
            }
            else -> append(model)
        }
    }

    val netTransport: NetTransport = transportFactory(appContext)
    val controllerSessionManager: ControllerSessionManager =
        controllerFactory(appContext, netTransport, appScope)
    val hostSessionManager: HostSessionManager =
        hostFactory(appContext, netTransport, appScope)

    fun startAsync() {
        appScope.launch(Dispatchers.IO) {
            netTransport.start(dataDir.absolutePath, deviceName)
                .onFailure { err ->
                    Log.w(TAG, "Failed to start NetTransport: ${err.message}", err)
                }
        }
    }

    fun shutdown() {
        controllerSessionManager.close()
        hostSessionManager.close()
        appScope.cancel()
        CoroutineScope(SupervisorJob() + Dispatchers.IO).launch {
            runCatching { netTransport.stop() }
                .onFailure { err -> Log.w(TAG, "Error stopping NetTransport: ${err.message}", err) }
        }
    }

    companion object {
        private const val TAG = "NyaDeskAppContainer"

        private const val GO_TRANSPORT_CLASS = "com.nyadesk.android.net.GoNetTransport"
        private const val CONTROLLER_MANAGER_CLASS = "com.nyadesk.android.controller.DefaultControllerSessionManager"
        private const val HOST_MANAGER_CLASS = "com.nyadesk.android.host.DefaultHostSessionManager"

        private fun createDefaultNetTransport(context: Context): NetTransport {
            return runCatching {
                val clazz = Class.forName(GO_TRANSPORT_CLASS)
                val ctxCtor = clazz.constructors.firstOrNull { c ->
                    c.parameterTypes.size == 1 && Context::class.java.isAssignableFrom(c.parameterTypes[0])
                }
                val instance = if (ctxCtor != null) {
                    ctxCtor.newInstance(context)
                } else {
                    clazz.getDeclaredConstructor().newInstance()
                }
                instance as NetTransport
            }.getOrElse { err ->
                Log.w(TAG, "Falling back to StubNetTransport (${err.javaClass.simpleName}: ${err.message})")
                StubNetTransport()
            }
        }

        private fun createDefaultControllerManager(
            context: Context,
            transport: NetTransport,
            scope: CoroutineScope,
        ): ControllerSessionManager {
            return runCatching {
                val clazz = Class.forName(CONTROLLER_MANAGER_CLASS)
                val ctor3 = clazz.constructors.firstOrNull { c ->
                    c.parameterTypes.size == 3 &&
                        Context::class.java.isAssignableFrom(c.parameterTypes[0]) &&
                        NetTransport::class.java.isAssignableFrom(c.parameterTypes[1]) &&
                        CoroutineScope::class.java.isAssignableFrom(c.parameterTypes[2])
                }
                val ctor2 = clazz.constructors.firstOrNull { c ->
                    c.parameterTypes.size == 2 &&
                        NetTransport::class.java.isAssignableFrom(c.parameterTypes[0]) &&
                        CoroutineScope::class.java.isAssignableFrom(c.parameterTypes[1])
                }
                val instance = when {
                    ctor3 != null -> ctor3.newInstance(context, transport, scope)
                    ctor2 != null -> ctor2.newInstance(transport, scope)
                    else -> clazz.getDeclaredConstructor(NetTransport::class.java).newInstance(transport)
                }
                instance as ControllerSessionManager
            }.getOrElse { err ->
                Log.w(TAG, "Falling back to StubControllerSessionManager (${err.javaClass.simpleName}: ${err.message})")
                StubControllerSessionManager()
            }
        }

        private fun createDefaultHostManager(
            context: Context,
            transport: NetTransport,
            scope: CoroutineScope,
        ): HostSessionManager {
            return runCatching {
                val clazz = Class.forName(HOST_MANAGER_CLASS)
                val ctor3 = clazz.constructors.firstOrNull { c ->
                    c.parameterTypes.size == 3 &&
                        Context::class.java.isAssignableFrom(c.parameterTypes[0]) &&
                        NetTransport::class.java.isAssignableFrom(c.parameterTypes[1]) &&
                        CoroutineScope::class.java.isAssignableFrom(c.parameterTypes[2])
                }
                val instance = if (ctor3 != null) {
                    ctor3.newInstance(context, transport, scope)
                } else {
                    clazz.getDeclaredConstructor(Context::class.java, NetTransport::class.java)
                        .newInstance(context, transport)
                }
                instance as HostSessionManager
            }.getOrElse { err ->
                Log.w(TAG, "Falling back to StubHostSessionManager (${err.javaClass.simpleName}: ${err.message})")
                StubHostSessionManager()
            }
        }
    }
}
