package space.pokrov.pokrov_android_shell

import android.annotation.TargetApi
import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import space.pokrov.core.libbox.InterfaceUpdateListener
import java.net.NetworkInterface
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

internal enum class DefaultNetworkRefreshAction {
    RESOLVE_INTERFACE,
    REPUBLISH_CAPABILITIES,
    NONE,
}

internal fun resolveDefaultNetworkRefreshAction(
    networkChanged: Boolean,
    capabilitiesChanged: Boolean,
    interfaceReady: Boolean,
    resolutionPending: Boolean,
): DefaultNetworkRefreshAction = when {
    networkChanged -> DefaultNetworkRefreshAction.RESOLVE_INTERFACE
    !interfaceReady && !resolutionPending -> DefaultNetworkRefreshAction.RESOLVE_INTERFACE
    capabilitiesChanged && interfaceReady -> DefaultNetworkRefreshAction.REPUBLISH_CAPABILITIES
    else -> DefaultNetworkRefreshAction.NONE
}

internal fun shouldReloadRuntimeForInterfaceChange(
    previousInterfaceName: String?,
    nextInterfaceName: String?,
    dnsReady: Boolean,
): Boolean =
    dnsReady &&
        previousInterfaceName != null &&
        nextInterfaceName != null &&
        previousInterfaceName != nextInterfaceName

internal fun shouldResetCoreNetworkForLinkChange(
    previousInterfaceName: String?,
    nextInterfaceName: String?,
    dnsReady: Boolean,
): Boolean =
    dnsReady &&
        previousInterfaceName != null &&
        nextInterfaceName != null &&
        previousInterfaceName == nextInterfaceName

internal object AndroidDefaultNetworkMonitor {
    private val request = NetworkRequest.Builder().apply {
        addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
        if (Build.VERSION.SDK_INT == Build.VERSION_CODES.M) {
            removeCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            removeCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)
        }
    }.build()

    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var listener: InterfaceUpdateListener? = null
    @Volatile
    private var resetRuntimeNetwork: (() -> Unit)? = null
    @Volatile
    private var resetCoreNetwork: (() -> Unit)? = null
    @Volatile
    private var currentNetwork: Network? = null
    private var appContext: Context? = null
    private var registered = false
    private val networkLock = Object()
    private var currentNetworkGeneration = 0L
    private var currentNetworkLinkProperties: LinkProperties? = null
    private var interfaceResolutionExecutor: ExecutorService? = null
    private var interfaceListenerExecutor: ExecutorService? = null
    private var currentNetworkIsExpensive: Boolean? = null
    private var currentNetworkIsConstrained: Boolean? = null
    private var resolvedInterfaceName: String? = null
    private var resolvedInterfaceIndex: Int? = null
    private var interfaceResolutionGeneration: Long? = null
    private var lastPublishedInterfaceName: String? = null
    private var initialPublicationGeneration: Long? = null
    private var contextInvalidated: (() -> Unit)? = null

    fun onContextInvalidated(action: () -> Unit): AutoCloseable {
        synchronized(networkLock) { contextInvalidated = action }
        return AutoCloseable { synchronized(networkLock) {
            if (contextInvalidated === action) contextInvalidated = null
        } }
    }

    private fun notifyContextInvalidated() {
        AndroidRuntimeState.invalidateUplinkProof()
        synchronized(networkLock) { contextInvalidated }?.invoke()
    }

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            AndroidOperationalJournal.recordRateLimited(
                AndroidOperationalEvent.NETWORK_CALLBACK,
                AndroidOperationalOutcome.AVAILABLE,
            )
            updateCurrentNetwork(network)
        }

        override fun onCapabilitiesChanged(
            network: Network,
            networkCapabilities: NetworkCapabilities,
        ) {
            AndroidOperationalJournal.recordRateLimited(
                AndroidOperationalEvent.NETWORK_CALLBACK,
                AndroidOperationalOutcome.CAPABILITIES_CHANGED,
            )
            updateCurrentNetwork(network, networkCapabilities)
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            // A DNS/address/route change on the same Network invalidates a
            // bound proof just as switching to a different uplink does.
            if (currentNetwork == network) updateCurrentNetwork(network, linkProperties = linkProperties)
        }

        override fun onLost(network: Network) {
            val missingGeneration = clearCurrentNetworkIfMatches(network)
            if (missingGeneration != null) {
                notifyContextInvalidated()
                AndroidOperationalJournal.recordRateLimited(
                    AndroidOperationalEvent.NETWORK_CALLBACK,
                    AndroidOperationalOutcome.LOST,
                )
                scheduleMissingNetworkSettlement(missingGeneration)
                signalNetworkUpdate()
            }
        }
    }

    fun ensureStarted(context: Context) {
        val applicationContext = context.applicationContext
        val connectivityManager = connectivity(applicationContext)
        if (!registered || appContext !== applicationContext) {
            unregister()
            register(connectivityManager)
            appContext = applicationContext
            registered = true
        }
        if (currentNetwork == null) {
            activeNetwork()?.let(::updateCurrentNetwork)
        }
    }

    fun contextGeneration(): Long? = synchronized(networkLock) {
        if (currentNetwork == null) null else currentNetworkGeneration
    }

    // This monitor accepts only a non-VPN uplink; capture handle and generation together.
    fun localDpiNetwork(): Pair<Long, Long>? = synchronized(networkLock) {
        currentNetwork?.let { it.networkHandle to currentNetworkGeneration }
    }

    fun currentUplink(): Network? = currentNetwork

    fun matchesTransportContext(network: Network, links: LinkProperties): Boolean = synchronized(networkLock) {
        currentNetwork == network && currentNetworkLinkProperties == links
    }

    fun start(
        context: Context,
        listener: InterfaceUpdateListener,
        resetRuntimeNetwork: () -> Unit,
        resetCoreNetwork: () -> Unit,
        ownsInitialPublication: (() -> Boolean)? = null,
    ) {
        val initial = ownsInitialPublication?.let { ownsPublication ->
            check(ownsPublication()) { "android: initial interface owner changed" }
            ensureStarted(context)
            val snapshot = requireInitialInterface(ownsPublication)
            // Core registers its reset callback as soon as this method returns.
            AndroidPlatformRuntimeBridge.publishInitialNetworkInterface(
                requestGeneration = snapshot.generation,
                currentGeneration = { if (ownsPublication()) contextGeneration() else null },
                updateInterface = {
                    listener.updateDefaultInterface(
                        snapshot.name, snapshot.index, snapshot.expensive, snapshot.constrained,
                    )
                },
            )
            snapshot
        }
        val capabilitiesChanged = synchronized(networkLock) {
            check(initial == null || initial.generation == currentNetworkGeneration) {
                "android: initial physical interface changed"
            }
            this.listener = listener
            this.resetRuntimeNetwork = resetRuntimeNetwork
            this.resetCoreNetwork = resetCoreNetwork
            initialPublicationGeneration = initial?.generation
            initial != null && (initial.expensive != (currentNetworkIsExpensive ?: false) ||
                initial.constrained != (currentNetworkIsConstrained ?: false))
        }
        if (initial != null) {
            if (capabilitiesChanged) {
                publishInterfaceState(initial.name, initial.index, dnsReady = true, expectedGeneration = initial.generation)
            }
            return
        }
        ensureStarted(context)
        val network = currentNetwork ?: activeNetwork()
        if (network != null) {
            val cachedInterface = synchronized(networkLock) {
                if (currentNetwork == network && resolvedInterfaceName != null && resolvedInterfaceIndex != null) {
                    Triple(resolvedInterfaceName, resolvedInterfaceIndex, currentNetworkGeneration)
                } else {
                    null
                }
            }
            if (cachedInterface != null) {
                publishInterfaceState(
                    interfaceName = cachedInterface.first,
                    interfaceIndex = cachedInterface.second,
                    dnsReady = true,
                    expectedGeneration = cachedInterface.third,
                )
            } else {
                updateCurrentNetwork(network)
            }
        } else {
            publishInterfaceState(
                interfaceName = null,
                interfaceIndex = null,
                dnsReady = false,
            )
        }
    }

    private fun requireInitialInterface(ownsPublication: () -> Boolean): InitialInterfaceSnapshot =
        AndroidPlatformRuntimeBridge.awaitValue(
            currentValue = {
                check(ownsPublication()) { "android: initial interface owner changed" }
                synchronized(networkLock) {
                    val name = resolvedInterfaceName
                    val index = resolvedInterfaceIndex
                    if (currentNetwork == null || name == null || index == null) null else {
                        InitialInterfaceSnapshot(
                            currentNetworkGeneration, name, index,
                            currentNetworkIsExpensive ?: false, currentNetworkIsConstrained ?: false,
                        )
                    }
                }
            },
            refreshValue = { null },
            waitForSignal = { waitForNetworkUpdate(it, requireInterface = true) },
        ) ?: error("android: initial physical interface unavailable")

    fun stop(listener: InterfaceUpdateListener?) {
        val hasListener = synchronized(networkLock) {
            if (listener == null || this.listener === listener) {
                this.listener = null
                resetRuntimeNetwork = null
                resetCoreNetwork = null
                initialPublicationGeneration = null
            }
            this.listener != null
        }
        if (!hasListener) {
            unregister()
            appContext = null
            registered = false
            synchronized(networkLock) {
                lastPublishedInterfaceName = null
            }
        }
    }

    private fun connectivity(context: Context): ConnectivityManager {
        return context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    }

    private fun activeNetwork(): Network? {
        val context = appContext ?: return null
        val connectivityManager = connectivity(context)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return null
        }
        val network = connectivityManager.activeNetwork ?: return null
        val capabilities = connectivityManager.getNetworkCapabilities(network)
        return if (isUsableNetwork(capabilities)) {
            network
        } else {
            null
        }
    }

    fun require(): Network {
        currentNetwork?.let { return it }
        val network = AndroidPlatformRuntimeBridge.awaitValue(
            currentValue = { currentNetwork },
            refreshValue = {
                activeNetwork()?.also { resolved ->
                    if (currentNetwork != resolved) {
                        updateCurrentNetwork(resolved)
                    }
                } ?: currentNetwork
            },
            waitForSignal = { waitForNetworkUpdate(it) },
        )
        if (network != null) {
            return network
        }
        publishInterfaceState(
            interfaceName = null,
            interfaceIndex = null,
            dnsReady = false,
        )
        AndroidRuntimeState.markDegraded(
            failureKind = "default_network_unavailable",
            message = "Android подключил POKROV, но обычная сеть устройства еще не готова для DNS.",
        )
        throw IllegalStateException("Android default network is unavailable for DNS resolution.")
    }

    private fun notifyCurrentInterface(network: Network, generation: Long) {
        val context = appContext ?: return
        val connectivityManager = connectivity(context)
        val interfaceName = connectivityManager.getLinkProperties(network)?.interfaceName
        if (interfaceName.isNullOrBlank()) {
            publishInterfaceStateIfCurrent(
                network = network,
                generation = generation,
                interfaceName = null,
                interfaceIndex = null,
                dnsReady = false,
            )
            return
        }
        synchronized(networkLock) {
            if (currentNetwork == network && currentNetworkGeneration == generation) {
                interfaceResolutionGeneration = generation
            }
        }
        markInterfaceResolvingIfCurrent(
            network = network,
            generation = generation,
            interfaceName = interfaceName,
        )
        submitInterfaceResolution {
            resolveAndPublishInterface(network, generation, interfaceName)
        }
    }

    private fun updateCurrentNetwork(
        network: Network,
        capabilities: NetworkCapabilities? = null,
        linkProperties: LinkProperties? = null,
    ) {
        val context = appContext ?: return
        val connectivityManager = connectivity(context)
        val resolvedCapabilities = capabilities ?: connectivityManager.getNetworkCapabilities(network)
        val resolvedLinks = linkProperties ?: connectivityManager.getLinkProperties(network)
        if (!isUsableNetwork(resolvedCapabilities)) {
            val missingGeneration = clearCurrentNetworkIfMatches(network)
            if (missingGeneration != null) {
                notifyContextInvalidated()
                scheduleMissingNetworkSettlement(missingGeneration)
                signalNetworkUpdate()
            }
            return
        }
        val isExpensive =
            resolvedCapabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) == false
        val isConstrained =
            resolvedCapabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_CONGESTED) == false
        val update = synchronized(networkLock) {
            // A queued link update cannot switch back to an uplink that lost
            // ownership while ConnectivityManager properties were being read.
            if (linkProperties != null && currentNetwork != network) return
            val networkChanged = currentNetwork != network || currentNetworkLinkProperties != resolvedLinks
            val capabilitiesChanged =
                currentNetworkIsExpensive != isExpensive ||
                    currentNetworkIsConstrained != isConstrained
            if (networkChanged) {
                currentNetwork = network
                currentNetworkGeneration += 1
                currentNetworkLinkProperties = resolvedLinks
                resolvedInterfaceName = null
                resolvedInterfaceIndex = null
                interfaceResolutionGeneration = null
            }
            currentNetworkIsExpensive = isExpensive
            currentNetworkIsConstrained = isConstrained
            DefaultNetworkUpdate(
                generation = currentNetworkGeneration,
                networkChanged = networkChanged,
                capabilitiesChanged = capabilitiesChanged,
                interfaceName = resolvedInterfaceName,
                interfaceIndex = resolvedInterfaceIndex,
                resolutionPending = interfaceResolutionGeneration == currentNetworkGeneration,
            )
        }
        if (update.networkChanged) {
            notifyContextInvalidated()
            AndroidConnectRequestOwner.cancelIfNetworkChanged()
        }
        when (
            resolveDefaultNetworkRefreshAction(
                networkChanged = update.networkChanged,
                capabilitiesChanged = update.capabilitiesChanged,
                interfaceReady = update.interfaceName != null && update.interfaceIndex != null,
                resolutionPending = update.resolutionPending,
            )
        ) {
            DefaultNetworkRefreshAction.RESOLVE_INTERFACE ->
                notifyCurrentInterface(network, update.generation)
            DefaultNetworkRefreshAction.REPUBLISH_CAPABILITIES -> publishInterfaceState(
                interfaceName = update.interfaceName,
                interfaceIndex = update.interfaceIndex,
                dnsReady = true,
                expectedGeneration = update.generation,
            )
            DefaultNetworkRefreshAction.NONE -> Unit
        }
        signalNetworkUpdate()
    }

    private fun isUsableNetwork(capabilities: NetworkCapabilities?): Boolean {
        return capabilities != null &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
    }

    private fun register(connectivityManager: ConnectivityManager) {
        when (Build.VERSION.SDK_INT) {
            in 31..Int.MAX_VALUE -> registerBestMatching(connectivityManager)
            in 28 until 31 -> registerRequested(connectivityManager)
            in 26 until 28 -> connectivityManager.registerDefaultNetworkCallback(
                callback,
                mainHandler,
            )
            in 24 until 26 -> connectivityManager.registerDefaultNetworkCallback(
                callback,
            )
            else -> connectivityManager.requestNetwork(request, callback)
        }
    }

    @TargetApi(31)
    private fun registerBestMatching(connectivityManager: ConnectivityManager) {
        connectivityManager.registerBestMatchingNetworkCallback(
            request,
            callback,
            mainHandler,
        )
    }

    @TargetApi(28)
    private fun registerRequested(connectivityManager: ConnectivityManager) {
        connectivityManager.requestNetwork(
            request,
            callback,
            mainHandler,
        )
    }

    private fun unregister() {
        appContext?.let { context ->
            runCatching {
                connectivity(context).unregisterNetworkCallback(callback)
            }
        }
        invalidateCurrentNetwork()
        publishInterfaceState(
            interfaceName = null,
            interfaceIndex = null,
            dnsReady = false,
        )
        shutdownNetworkExecutors()
        signalNetworkUpdate()
    }

    private fun clearCurrentNetworkIfMatches(network: Network): Long? = synchronized(networkLock) {
        if (currentNetwork != network) {
            null
        } else {
            currentNetwork = null
            ++currentNetworkGeneration
            currentNetworkLinkProperties = null
            currentNetworkIsExpensive = null
            currentNetworkIsConstrained = null
            resolvedInterfaceName = null
            resolvedInterfaceIndex = null
            interfaceResolutionGeneration = null
            currentNetworkGeneration
        }
    }

    private fun scheduleMissingNetworkSettlement(generation: Long) {
        mainHandler.postDelayed(
            {
                val shouldPublish = synchronized(networkLock) {
                    AndroidPlatformRuntimeBridge.shouldPublishMissingNetwork(
                        requestGeneration = generation,
                        activeGeneration = currentNetworkGeneration,
                        hasCurrentNetwork = currentNetwork != null,
                    )
                }
                if (!shouldPublish) {
                    return@postDelayed
                }
                publishInterfaceState(
                    interfaceName = null,
                    interfaceIndex = null,
                    dnsReady = false,
                    expectedGeneration = generation,
                )
                AndroidRuntimeState.markDegraded(
                    failureKind = "default_network_unavailable",
                    message = "Android tun is established, but the default uplink is unavailable for DNS resolution.",
                )
                signalNetworkUpdate()
            },
            AndroidPlatformRuntimeBridge.DEFAULT_NETWORK_WAIT_TIMEOUT_MILLIS,
        )
    }

    private fun invalidateCurrentNetwork() {
        synchronized(networkLock) {
            currentNetwork = null
            ++currentNetworkGeneration
            currentNetworkLinkProperties = null
            currentNetworkIsExpensive = null
            currentNetworkIsConstrained = null
            resolvedInterfaceName = null
            resolvedInterfaceIndex = null
            interfaceResolutionGeneration = null
        }
        notifyContextInvalidated()
    }

    private fun publishInterfaceStateIfCurrent(
        network: Network,
        generation: Long,
        interfaceName: String?,
        interfaceIndex: Int?,
        dnsReady: Boolean,
    ) = publishInterfaceState(
        interfaceName,
        interfaceIndex,
        dnsReady,
        expectedGeneration = generation,
        resolutionNetwork = network,
    )

    private fun markInterfaceResolvingIfCurrent(
        network: Network,
        generation: Long,
        interfaceName: String,
    ) {
        val isCurrent = synchronized(networkLock) {
            currentNetwork == network && currentNetworkGeneration == generation
        }
        if (isCurrent) {
            AndroidRuntimeState.updateDefaultNetwork(
                interfaceName = interfaceName,
                interfaceIndex = null,
                dnsReady = false,
            )
        }
    }

    private fun resolveAndPublishInterface(
        network: Network,
        generation: Long,
        interfaceName: String,
    ) {
        val interfaceIndex = AndroidPlatformRuntimeBridge.resolveInterfaceIndex(interfaceName) {
            NetworkInterface.getByName(it)?.index
        }
        if (interfaceIndex == null) {
            synchronized(networkLock) {
                if (currentNetwork == network && currentNetworkGeneration == generation) {
                    interfaceResolutionGeneration = null
                }
            }
            publishInterfaceStateIfCurrent(
                network = network,
                generation = generation,
                interfaceName = interfaceName,
                interfaceIndex = null,
                dnsReady = false,
            )
            return
        }
        publishInterfaceStateIfCurrent(
            network = network,
            generation = generation,
            interfaceName = interfaceName,
            interfaceIndex = interfaceIndex,
            dnsReady = true,
        )
    }

    private fun submitInterfaceResolution(task: () -> Unit) {
        val executor = synchronized(networkLock) {
            interfaceResolutionExecutor ?: Executors.newSingleThreadExecutor().also {
                interfaceResolutionExecutor = it
            }
        }
        runCatching { executor.execute(task) }
    }

    private fun submitInterfaceListenerUpdate(task: () -> Unit) {
        val executor = synchronized(networkLock) {
            interfaceListenerExecutor ?: Executors.newSingleThreadExecutor().also {
                interfaceListenerExecutor = it
            }
        }
        runCatching { executor.execute(task) }
    }

    private fun shutdownNetworkExecutors() {
        val executors = synchronized(networkLock) {
            listOfNotNull(interfaceResolutionExecutor, interfaceListenerExecutor).also {
                interfaceResolutionExecutor = null
                interfaceListenerExecutor = null
            }
        }
        executors.forEach { it.shutdownNow() }
    }

    private fun publishInterfaceState(
        interfaceName: String?,
        interfaceIndex: Int?,
        dnsReady: Boolean,
        expectedGeneration: Long? = null,
        resolutionNetwork: Network? = null,
    ) {
        val targetListener: InterfaceUpdateListener?
        val targetRuntimeReset: (() -> Unit)?
        val targetCoreReset: (() -> Unit)?
        val isExpensive: Boolean
        val isConstrained: Boolean
        val shouldResetRuntimeNetwork: Boolean
        val shouldResetCoreNetwork: Boolean
        val publicationGeneration: Long
        synchronized(networkLock) {
            if (expectedGeneration != null && expectedGeneration != currentNetworkGeneration) return
            publicationGeneration = currentNetworkGeneration
            if (resolutionNetwork != null) {
                if (!AndroidPlatformRuntimeBridge.canPublishNetworkResolution(
                        requestGeneration = checkNotNull(expectedGeneration),
                        activeGeneration = publicationGeneration,
                        isCurrentNetwork = currentNetwork == resolutionNetwork,
                        initialPublicationGeneration = initialPublicationGeneration,
                    )) return
                if (dnsReady && interfaceName != null && interfaceIndex != null) {
                    resolvedInterfaceName = interfaceName
                    resolvedInterfaceIndex = interfaceIndex
                    interfaceResolutionGeneration = null
                    networkLock.notifyAll()
                }
            }
            targetListener = listener
            targetRuntimeReset = resetRuntimeNetwork
            targetCoreReset = resetCoreNetwork
            isExpensive = currentNetworkIsExpensive ?: false
            isConstrained = currentNetworkIsConstrained ?: false
            shouldResetRuntimeNetwork = resolutionNetwork != null &&
                shouldReloadRuntimeForInterfaceChange(
                    previousInterfaceName = lastPublishedInterfaceName,
                    nextInterfaceName = interfaceName,
                    dnsReady = dnsReady,
                )
            shouldResetCoreNetwork = resolutionNetwork != null &&
                shouldResetCoreNetworkForLinkChange(
                    previousInterfaceName = lastPublishedInterfaceName,
                    nextInterfaceName = interfaceName,
                    dnsReady = dnsReady,
                )
            if (dnsReady && interfaceName != null) {
                lastPublishedInterfaceName = interfaceName
            }
        }
        AndroidRuntimeState.updateDefaultNetwork(
            interfaceName = interfaceName,
            interfaceIndex = interfaceIndex,
            dnsReady = dnsReady,
        )
        if (targetListener != null) {
            submitInterfaceListenerUpdate {
                if (listener === targetListener) {
                    runCatching {
                        AndroidPlatformRuntimeBridge.deliverNetworkUpdate(
                            requestGeneration = publicationGeneration,
                            currentGeneration = { synchronized(networkLock) { currentNetworkGeneration } },
                            updateInterface = {
                                targetListener.updateDefaultInterface(
                                    interfaceName.orEmpty(),
                                    interfaceIndex ?: -1,
                                    isExpensive,
                                    isConstrained,
                                )
                            },
                            resetNetwork = {
                                if (shouldResetRuntimeNetwork && resetRuntimeNetwork === targetRuntimeReset) {
                                    targetRuntimeReset?.invoke()
                                } else if (shouldResetCoreNetwork && resetCoreNetwork === targetCoreReset) {
                                    targetCoreReset?.invoke()
                                }
                            },
                        )
                    }
                }
            }
        }
    }

    private fun waitForNetworkUpdate(waitMillis: Long, requireInterface: Boolean = false) {
        synchronized(networkLock) {
            if (currentNetwork == null || (requireInterface && resolvedInterfaceIndex == null)) {
                runCatching {
                    networkLock.wait(waitMillis)
                }.onFailure { error ->
                    if (error is InterruptedException) {
                        Thread.currentThread().interrupt()
                    }
                }
            }
        }
    }

    private fun signalNetworkUpdate() {
        synchronized(networkLock) {
            networkLock.notifyAll()
        }
        // Never enter the request/service owner while holding networkLock.
        AndroidConnectRequestOwner.cancelIfNetworkChanged()
    }

    private data class InitialInterfaceSnapshot(
        val generation: Long,
        val name: String,
        val index: Int,
        val expensive: Boolean,
        val constrained: Boolean,
    )

    private data class DefaultNetworkUpdate(
        val generation: Long,
        val networkChanged: Boolean,
        val capabilitiesChanged: Boolean,
        val interfaceName: String?,
        val interfaceIndex: Int?,
        val resolutionPending: Boolean,
    )

}
