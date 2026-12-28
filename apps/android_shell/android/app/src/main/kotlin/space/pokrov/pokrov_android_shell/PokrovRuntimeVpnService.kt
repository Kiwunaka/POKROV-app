package space.pokrov.pokrov_android_shell

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.BroadcastReceiver
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.graphics.Color
import android.os.Handler
import android.os.Build
import android.os.IBinder
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.OsConstants
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import space.pokrov.core.libbox.CommandServer
import space.pokrov.core.libbox.StatusMessage
import space.pokrov.core.libbox.CommandServerHandler
import space.pokrov.core.libbox.ConnectionOwner
import space.pokrov.core.libbox.InterfaceUpdateListener
import space.pokrov.core.libbox.Libbox
import space.pokrov.core.libbox.LocalDNSTransport
import space.pokrov.core.libbox.NetworkInterfaceIterator
import space.pokrov.core.libbox.Notification as LibboxNotification
import space.pokrov.core.libbox.OverrideOptions
import space.pokrov.core.libbox.PlatformInterface
import space.pokrov.core.libbox.RoutePrefix
import space.pokrov.core.libbox.RoutePrefixIterator
import space.pokrov.core.libbox.RuntimeProbeCancellation
import space.pokrov.core.libbox.StringIterator
import space.pokrov.core.libbox.SystemProxyStatus
import space.pokrov.core.libbox.TunOptions
import space.pokrov.core.libbox.WIFIState
import space.pokrov.core.mobile.Mobile
import space.pokrov.core.mobile.CandidateProbeCancellation
import java.lang.reflect.InvocationTargetException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface as JavaNetworkInterface
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.io.File
import java.time.Duration
import java.time.Instant
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class PokrovRuntimeVpnService : VpnService(), PlatformInterface, CommandServerHandler {
    private var commandServer: CommandServer? = null
    @Volatile private var activeLocalDpi: AndroidLocalDpiAdmission? = null
    private val firstProviderQaProbe = AndroidFirstProviderQaProbe()
    private var activeConfigContent: String? = null
    private var activeVariantConfigContent: String? = null
    @Volatile private var activeCatalogAppBinding: AndroidCatalogAppBinding? = null
    @Volatile private var activeCatalogAppRequired = false
    private var activeTun: ParcelFileDescriptor? = null
    private val protectedHandoff = AndroidProtectedHandoff()
    private var killSwitch = true
    @Volatile private var releasedForRecovery = false

    private fun systemLockdown() = android.os.Build.VERSION.SDK_INT >= 29 &&
        runCatching { isLockdownEnabled }.getOrDefault(true)

    private fun ordinaryTunnel() = activeConnectDeadline == null && activePromotedUntilElapsed == null &&
        !activeCatalogAppRequired

    private fun recoveryPending(digest: String) = if (releasedForRecovery)
        AndroidRuntimeState.isStagedProfileCurrent(digest) else AndroidRuntimeState.failedEgressFor(digest)
    private val recovery = AndroidServiceRecovery()
    private val dnsFailureTokenGate = AndroidDnsFailureTokenGate()
    private val runtimeExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val healthGeneration = AtomicLong(0L)
    @Volatile private var pendingCoreEgressProbeGeneration: Long? = null
    @Volatile private var coreEgressMonitor: AndroidCoreEgressMonitor? = null
    @Volatile private var activeSelectedPackages: Set<String> = emptySet()
    @Volatile private var selectedPackageRemoved = false
    private val runtimeSessionGeneration = AtomicLong(0L)
    private val serviceCommandGeneration = AtomicLong(0L)
    private val notificationInstance = java.util.UUID.randomUUID().toString()

    // A system-delayed action must never act on a later service process or
    // connect command. No profile identity is carried in the pending intent.
    private fun notificationOwner() =
        android.net.Uri.parse("pokrov-action://$notificationInstance/${serviceCommandGeneration.get()}")

    private val serviceCommandLock = Any()
    @Volatile private var activeServiceCommandGeneration = 0L
    @Volatile private var activeStartupProfileDigest: String? = null
    @Volatile private var activeUplinkProfile: AndroidRuntimeUplinkProfile? = null
    @Volatile private var activeStartupCommitted = false
    @Volatile private var activeCoreStartCompleted = false
    @Volatile private var activeConnectRequestId: String? = null
    @Volatile private var activeConnectDeadline: AndroidConnectDeadline? = null
    @Volatile private var activePromotedUntilElapsed: Long? = null
    @Volatile private var activePromotedLeaseRef: String? = null
    private var acceptedConnectRequestId: String? = null
    private val endingBoundSessions = mutableSetOf<AndroidLifecycleTaskScope>()
    private var boundCoreServiceClosed = false
    private var boundCleanupConfirmed = false
    private val lifecycleActive = AtomicBoolean(true)
    @Volatile
    private var activeRuntimeSession: AndroidLifecycleTaskScope? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var activeCoreEgressProbeRequired: Boolean = true
    private var activeCoreRunId: String? = null
    private var catalogAppExpiry: Runnable? = null
    private val catalogPackageReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val name = intent?.data?.schemeSpecificPart ?: return
            activeCatalogAppBinding?.takeIf { it.affectsPackage(name) }?.let {
                invalidateCatalogAppBinding(it, "catalog_app_identity_changed")
            }
            if (intent.action == Intent.ACTION_PACKAGE_REMOVED &&
                !intent.getBooleanExtra(Intent.EXTRA_REPLACING, false) &&
                activeTun != null && name in activeSelectedPackages) {
                selectedPackageRemoved = true
                updateRuntimeNotification()
            }
        }
    }
    private val catalogTimeReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != Intent.ACTION_TIME_CHANGED) return
            activeCatalogAppBinding?.takeIf { !it.isValid() }?.let {
                invalidateCatalogAppBinding(it, "catalog_app_scope_expired")
            }
        }
    }

    private fun armCatalogAppExpiry(binding: AndroidCatalogAppBinding?) {
        synchronized(serviceCommandLock) {
            catalogAppExpiry?.let { mainHandler.removeCallbacks(it) }
            catalogAppExpiry = null
            if (binding == null || !lifecycleActive.get()) return
            val expiry = Runnable { invalidateCatalogAppBinding(binding, "catalog_app_scope_expired") }
            catalogAppExpiry = expiry
            mainHandler.postDelayed(expiry, binding.remainingMillis())
        }
    }

    private fun invalidateCatalogAppBinding(binding: AndroidCatalogAppBinding, stopReason: String) {
        val (commandGeneration, scope) = synchronized(serviceCommandLock) {
            if (!activeCatalogAppRequired || activeCatalogAppBinding !== binding ||
                !binding.invalidate()) return
            healthGeneration.incrementAndGet()
            val tun = activeTun
            if (tun != null) runCatching { tun.close() }.onSuccess {
                if (activeTun === tun) activeTun = null
            }
            AndroidRuntimeState.markFailure("profile_identity_mismatch",
                AndroidRuntimeSafety.publicFailureMessage("profile_identity_mismatch"))
            serviceCommandGeneration.get() to activeRuntimeSession
        }
        runCatching { scope?.close() }
        runCatching { updateRuntimeNotification(AndroidRuntimeNotificationState.FAILED) }
        runCatching {
            runtimeExecutor.execute {
                if (ownsServiceCommand(commandGeneration) && activeCatalogAppBinding === binding) {
                    stopRuntime(
                        message = AndroidRuntimeSafety.publicFailureMessage("profile_identity_mismatch"),
                        stopReason = stopReason,
                        failureKind = "profile_identity_mismatch",
                        commandGeneration = commandGeneration,
                    )
                    mainHandler.post {
                        if (ownsServiceCommand(commandGeneration)) stopSelf()
                    }
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        val packageFilter = IntentFilter().apply {
            addAction(Intent.ACTION_PACKAGE_ADDED)
            addAction(Intent.ACTION_PACKAGE_REMOVED)
            addAction(Intent.ACTION_PACKAGE_REPLACED)
            addAction(Intent.ACTION_PACKAGE_CHANGED)
            addDataScheme("package")
        }
        ContextCompat.registerReceiver(this, catalogPackageReceiver, packageFilter,
            ContextCompat.RECEIVER_NOT_EXPORTED)
        ContextCompat.registerReceiver(this, catalogTimeReceiver,
            IntentFilter(Intent.ACTION_TIME_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
        runtimeOwner = this
        AndroidOperationalRuntime.start(this)
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.VPN_SERVICE,
            AndroidOperationalOutcome.CREATED,
        )
    }

    override fun onBind(intent: Intent): IBinder? {
        return super.onBind(intent)
    }

    private var restartMode = START_NOT_STICKY
    private val renewRecoveryAlarm = object : Runnable {
        override fun run() {
            val digest = activeStartupProfileDigest ?: return
            if (lifecycleActive.get() && isTunEstablished() &&
                AndroidRuntimeProfileStore.renewServiceRecoveryAlarm(this@PokrovRuntimeVpnService, digest)) {
                mainHandler.postDelayed(this, AndroidVpnRecoveryAlarm.REFRESH_AFTER_MS)
            }
        }
    }

    private fun refreshRecoveryAlarm() {
        mainHandler.removeCallbacks(renewRecoveryAlarm)
        renewRecoveryAlarm.run()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_RETRY || (intent?.action == ACTION_STOP && intent.data != null)) {
            if (intent.data != notificationOwner()) {
                if (serviceCommandGeneration.get() == 0L) stopSelfResult(startId)
                return restartMode
            }
            if (intent.action == ACTION_RETRY) {
                val session = activeRuntimeSession ?: return restartMode
                val health = intent.getLongExtra(EXTRA_RETRY_GENERATION, -1L)
                AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                    val digest = activeStartupProfileDigest ?: return@dispatch
                    if (healthGeneration.get() != health || !recoveryPending(digest)) return@dispatch
                    if (activeCoreStartCompleted) {
                        coreEgressMonitor?.retryNow()
                    } else if (uiOwners.get() == 0L) {
                        mainHandler.removeCallbacksAndMessages(recovery)
                        recovery.resetRetry()
                        runCatching { AndroidDefaultNetworkMonitor.ensureStarted(this) }
                        recoverWithoutUi()
                    }
                }
                return restartMode
            }
        }
        // A sticky restart reuses only the last proven profile. System always-on
        // uses its existing Quick Settings eligibility and checks the file too.
        val recoveryAlarm = intent?.action == AndroidVpnRecoveryAlarm.ACTION_RECOVER
        val resume = recoveryAlarm || intent?.action == null || intent.action == SERVICE_INTERFACE
        val restoredProfile = if (resume) {
            if (isTunEstablished() || AndroidRuntimeState.isConnectionPending() ||
                recoveryAlarm && serviceCommandGeneration.get() != 0L) {
                if (recoveryAlarm) refreshRecoveryAlarm()
                return restartMode
            }
            val systemAlwaysOn = !recoveryAlarm && (intent?.action == SERVICE_INTERFACE ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && isAlwaysOn))
            if (prepare(this) == null) {
                AndroidRuntimeProfileStore.restoreForServiceStart(this, systemAlwaysOn)
            } else null
        } else null
        if (recoveryAlarm && restoredProfile == null) {
            runCatching { beginForegroundRuntime() }
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        val commandIntent = if (resume) {
            Intent(this, PokrovRuntimeVpnService::class.java).apply {
                action = ACTION_START
                restoredProfile?.let {
                    putExtra(EXTRA_CONFIG_PATH, it.configPath)
                    putExtra(EXTRA_ROUTE_MODE, it.routeMode)
                    putExtra(EXTRA_PROFILE_DIGEST, it.configDigest)
                }
            }
        } else {
            checkNotNull(intent)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
            android.content.pm.PackageManager.PERMISSION_GRANTED &&
            AndroidNotificationPermissionStore.wasAsked(this)
        ) {
            AndroidRuntimeState.markSystemNotificationWarning()
        }
        when (commandIntent.action) {
            ACTION_STOP -> {
                val cancelledRequest = commandIntent.getStringExtra(EXTRA_CANCEL_CONNECT_REQUEST)
                if (cancelledRequest != null && (cancelledRequest != acceptedConnectRequestId ||
                    !AndroidConnectRequestOwner.ownsCancellation(cancelledRequest))) {
                    // Cancellation may arrive before its START intent, or after
                    // a replacement. The process owner rejects the former when
                    // START arrives; neither case may stop a different attempt.
                    if (serviceCommandGeneration.get() == 0L) stopSelfResult(startId)
                    return restartMode
                }
                restartMode = START_NOT_STICKY
                AndroidRuntimeProfileStore.cancelServiceRestart(this)
                if (cancelledRequest == null) AndroidConnectRequestOwner.invalidate()
                AndroidOperationalJournal.record(
                    AndroidOperationalEvent.VPN_SERVICE,
                    AndroidOperationalOutcome.STOP_REQUESTED,
                    activeRuntimeSession?.generation,
                )
                val commandGeneration = advanceServiceCommand()
                val tileGeneration = commandIntent.getLongExtra(
                    PokrovQuickSettingsTileService.EXTRA_TILE_TRANSITION_GENERATION,
                    NO_TILE_TRANSITION_GENERATION,
                ).takeIf { it != NO_TILE_TRANSITION_GENERATION }
                runtimeExecutor.execute {
                    stopRuntime(
                        message = "POKROV выключен на этом устройстве.",
                        stopReason = "user_requested",
                        tileGeneration = tileGeneration,
                        commandGeneration = commandGeneration,
                    )
                    mainHandler.post {
                        if (serviceCommandGeneration.get() == commandGeneration) {
                            stopSelf()
                        }
                    }
                }
            }
            ACTION_START -> {
                if (protectedHandoff.retainsTun && activeTun != null) {
                    AndroidRuntimeState.markDegraded("protected_handoff_required",
                        "Для смены подключения нужна защищенная передача профиля.")
                    return restartMode
                }
                val connectRequestId = commandIntent.getStringExtra(EXTRA_CONNECT_REQUEST)
                val expectedCoreModuleSha256 = commandIntent.getStringExtra(EXTRA_CORE_MODULE_SHA256)
                val expectedDigest = commandIntent.getStringExtra(EXTRA_PROFILE_DIGEST).orEmpty()
                // A bound attempt cannot replace another service command or
                // lend its cleanup authority to an ordinary/Quick Settings start.
                if (AndroidConnectRequestOwner.blocksStart(connectRequestId) ||
                    (expectedCoreModuleSha256 != null && serviceCommandGeneration.get() != 0L)) {
                    runCatching { beginForegroundRuntime() }
                    if (serviceCommandGeneration.get() == 0L) stopSelfResult(startId)
                    return restartMode
                }
                val deadline = if (expectedCoreModuleSha256 == null) null else AndroidConnectDeadline(
                    commandIntent.getStringExtra(EXTRA_CONNECT_BOOT_REF).orEmpty(),
                    commandIntent.getLongExtra(EXTRA_CONNECT_STARTED_MS, -1L),
                    commandIntent.getLongExtra(EXTRA_CONNECT_DEADLINE_MS, -1L))
                if ((expectedCoreModuleSha256 != null && connectRequestId == null) ||
                    (connectRequestId != null && !AndroidConnectRequestOwner.ownsStart(
                        connectRequestId, expectedCoreModuleSha256, expectedDigest, deadline))) {
                    // Satisfy the foreground-service start contract even when
                    // an already-cancelled request was delivered late.
                    runCatching { beginForegroundRuntime() }
                    if (connectRequestId != null && AndroidConnectRequestOwner.expire(connectRequestId)) {
                        AndroidRuntimeState.markFailure("connect_deadline",
                            AndroidRuntimeSafety.publicFailureMessage("connect_deadline"))
                    }
                    if (serviceCommandGeneration.get() == 0L) stopSelfResult(startId)
                    return restartMode
                }
                if (connectRequestId != null && !AndroidConnectRequestOwner.admitService(connectRequestId, this)) {
                    runCatching { beginForegroundRuntime() }
                    if (serviceCommandGeneration.get() == 0L) stopSelfResult(startId)
                    return restartMode
                }
                restartMode = START_NOT_STICKY
                acceptedConnectRequestId = connectRequestId
                AndroidOperationalJournal.record(
                    AndroidOperationalEvent.VPN_SERVICE,
                    AndroidOperationalOutcome.START_REQUESTED,
                )
                val commandGeneration = advanceServiceCommand()
                try {
                    // Context.startForegroundService() requires every start path,
                    // including a fail-closed stale-profile path, to promote the
                    // service before it may stop itself.
                    beginForegroundRuntime()
                } catch (_: Throwable) {
                    AndroidOperationalJournal.record(
                        AndroidOperationalEvent.VPN_SERVICE,
                        AndroidOperationalOutcome.FAILED,
                    )
                    AndroidRuntimeState.markFailure(
                        kind = "foreground_start_failed",
                        message = AndroidRuntimeSafety.publicFailureMessage(
                            "foreground_start_failed",
                        ),
                    )
                    stopSelf()
                    return START_NOT_STICKY
                }
                val configPath = commandIntent.getStringExtra(EXTRA_CONFIG_PATH)
                val routeMode = commandIntent.getStringExtra(EXTRA_ROUTE_MODE).orEmpty()
                val tileGeneration = commandIntent.getLongExtra(
                    PokrovQuickSettingsTileService.EXTRA_TILE_TRANSITION_GENERATION,
                    NO_TILE_TRANSITION_GENERATION,
                ).takeIf { it != NO_TILE_TRANSITION_GENERATION }
                if (configPath.isNullOrBlank()) {
                    AndroidOperationalJournal.record(
                        AndroidOperationalEvent.VPN_SERVICE,
                        AndroidOperationalOutcome.FAILED,
                    )
                    AndroidRuntimeState.markFailure(
                        kind = "missing_staged_config",
                        message = "На этом устройстве не хватает настроек подключения POKROV.",
                    )
                    PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
                    stopSelf()
                } else if (configPath != AndroidRuntimeState.stagedConfigPath()) {
                    AndroidOperationalJournal.record(
                        AndroidOperationalEvent.VPN_SERVICE,
                        AndroidOperationalOutcome.FAILED,
                    )
                    AndroidRuntimeState.markFailure(
                        kind = "stale_staged_config",
                        message = AndroidRuntimeSafety.publicFailureMessage("stale_staged_config"),
                    )
                    PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
                    stopSelf()
                } else {
                    try {
                        AndroidRuntimeState.markConnectionPending()
                        runtimeExecutor.execute {
                            if (!PokrovMtsBridgeService.stopBridge()) {
                                AndroidRuntimeState.markFailure(
                                    "mts_bridge_stop_failed",
                                    "Не удалось остановить подключение для других приложений.",
                                )
                                PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
                                mainHandler.post {
                                    if (ownsServiceCommand(commandGeneration)) stopSelf()
                                }
                                return@execute
                            }
                            startRuntime(configPath, tileGeneration, routeMode, expectedDigest,
                                commandGeneration, connectRequestId, expectedCoreModuleSha256, deadline,
                                allowRestartOnly = restoredProfile?.restartOnly == true)
                        }
                        if (expectedCoreModuleSha256 == null) restartMode = START_STICKY
                    } catch (_: Throwable) {
                        AndroidOperationalJournal.record(
                            AndroidOperationalEvent.VPN_SERVICE,
                            AndroidOperationalOutcome.FAILED,
                        )
                        AndroidRuntimeState.markFailure(
                            kind = "foreground_start_failed",
                            message = AndroidRuntimeSafety.publicFailureMessage(
                                "foreground_start_failed",
                            ),
                        )
                        PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
                        stopSelf()
                    }
                }
            }
            ACTION_REFRESH_NOTIFICATION -> {
                if (isTunEstablished()) {
                    updateRuntimeNotification()
                } else {
                    stopSelf()
                }
            }
            else -> Unit
        }
        return restartMode
    }

    override fun onDestroy() {
        synchronized(serviceCommandLock) { lifecycleActive.set(false) }
        mainHandler.removeCallbacks(renewRecoveryAlarm)
        armCatalogAppExpiry(null)
        unregisterReceiver(catalogPackageReceiver)
        unregisterReceiver(catalogTimeReceiver)
        if (runtimeOwner === this) runtimeOwner = null
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.VPN_SERVICE,
            AndroidOperationalOutcome.DESTROYED,
            activeRuntimeSession?.generation,
        )
        healthGeneration.incrementAndGet()
        cancelRuntimeSession()
        releaseDnsFailureToken()
        val boundRequest = acceptedConnectRequestId?.takeIf { AndroidConnectRequestOwner.serviceFor(it) === this }
        if (commandServer != null || activeTun != null || boundRequest != null) {
            runtimeExecutor.execute {
                stopRuntime(
                    message = "POKROV выключен на этом устройстве.",
                    stopReason = "service_destroyed",
                )
                if (boundRequest != null && boundCleanupConfirmed && boundResourcesClosed()) {
                    AndroidConnectRequestOwner.serviceStopped(boundRequest, this)
                    runtimeExecutor.shutdown()
                }
            }
        }
        // Failed bound cleanup retains the serial executor and exact service
        // reference for an explicit retry, even after Android destroys the service.
        if (boundRequest == null) runtimeExecutor.shutdown()
        super.onDestroy()
    }

    override fun onRevoke() {
        AndroidRuntimeProfileStore.cancelServiceRestart(this)
        AndroidConnectRequestOwner.invalidate()
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.VPN_SERVICE,
            AndroidOperationalOutcome.REVOKED,
            activeRuntimeSession?.generation,
        )
        val commandGeneration = advanceServiceCommand()
        runtimeExecutor.execute {
            stopRuntime(
                message = "Разрешение Android было отозвано, поэтому POKROV выключен на этом устройстве.",
                stopReason = "vpn_permission_revoked",
                commandGeneration = commandGeneration,
            )
            mainHandler.post {
                if (ownsServiceCommand(commandGeneration)) stopSelf()
            }
        }
        super.onRevoke()
    }

    private fun advanceServiceCommand(): Long {
        val (generation, previous) = synchronized(serviceCommandLock) {
            serviceCommandGeneration.incrementAndGet() to activeRuntimeSession
        }
        // Fence publication before interrupting child work. Do not hold the
        // publication lock while invoking native/network cancellation hooks.
        previous?.close()
        return generation
    }

    private fun ownsServiceCommand(generation: Long): Boolean =
        lifecycleActive.get() && serviceCommandGeneration.get() == generation

    private fun replaceRuntimeSession(commandGeneration: Long, profileDigest: String,
        connectRequestId: String?, deadline: AndroidConnectDeadline?): AndroidLifecycleTaskScope {
        cancelRuntimeSession()
        healthGeneration.incrementAndGet()
        val scope = AndroidLifecycleTaskScope(
            generation = runtimeSessionGeneration.incrementAndGet(),
            threadNamePrefix = "pokrov-vpn-session",
            parallelism = 2,
        )
        activeServiceCommandGeneration = commandGeneration
        activeStartupProfileDigest = profileDigest
        activeStartupCommitted = false
        activeCoreStartCompleted = false
        activeConnectRequestId = connectRequestId
        activeConnectDeadline = deadline
        activePromotedUntilElapsed = null
        activePromotedLeaseRef = null
        activeRuntimeSession = scope
        AndroidRuntimeState.beginTunnelTrafficSession(scope.generation)
        if (deadline != null) watchConnectDeadline(scope, commandGeneration, deadline)
        return scope
    }

    private fun cancelRuntimeSession() {
        releasedForRecovery = false
        mainHandler.removeCallbacksAndMessages(recovery)
        mainHandler.removeCallbacks(reviewExit)
        recovery.clear()
        val (scope, localDpi) = synchronized(serviceCommandLock) {
            val localDpi = activeLocalDpi.also { activeLocalDpi = null }
            activeRuntimeSession.also {
                if (it != null && AndroidConnectRequestOwner.ownsService(this)) endingBoundSessions.add(it)
                activeRuntimeSession = null
                activeUplinkProfile = null
                activeCoreStartCompleted = false
                activeConnectDeadline = null
                activePromotedUntilElapsed = null
                activePromotedLeaseRef = null
            } to localDpi
        }
        scope?.close()
        localDpi?.recordFinalObservation()
        firstProviderQaProbe.clear()
        if (scope != null) {
            AndroidRuntimeState.endTunnelTrafficSession(scope.generation)
        }
    }

    internal fun hasCompletedBoundStart(request: String, profile: String): Boolean {
        val session = activeRuntimeSession ?: return false
        return runtimeOwner === this && activeConnectRequestId == request &&
            activeStartupProfileDigest == profile && activeStartupCommitted && activeCoreStartCompleted &&
            ownsRuntimeSession(session)
    }

    private fun ownsRuntimeSession(scope: AndroidLifecycleTaskScope): Boolean =
        ownsServiceCommand(activeServiceCommandGeneration) &&
            activeConnectDeadline?.isCurrent() != false &&
            (activePromotedUntilElapsed == null ||
                android.os.SystemClock.elapsedRealtime() < activePromotedUntilElapsed!!) &&
            (activeConnectDeadline == null || activeConnectRequestId?.let(AndroidConnectRequestOwner::owns) == true) &&
            activeRuntimeSession === scope && scope.isActive() &&
            (activeStartupCommitted || (AndroidRuntimeState.isStagedProfileCurrent(activeStartupProfileDigest) &&
                activeConnectRequestId.let { it == null || AndroidConnectRequestOwner.owns(it) }))

    private fun startTunnelTrafficMonitor(scope: AndroidLifecycleTaskScope, localDpiFallbackSummary: String?) {
        if (localDpiFallbackSummary != null) {
            AndroidRuntimeState.updateLocalDpiObservation(scope.generation, localDpiFallbackSummary)
        }
        // Keep aggregate status for the connectivity monitor. The graph must
        // never include direct routes, even on a Core without tunnel counters.
        val server = commandServer
        val readTunnel = runCatching { CommandServer::class.java.getMethod("tunnelTraffic") }.getOrNull()
        val tracker = AndroidTunnelTrafficTracker()
        val monitor = AndroidTunnelTrafficClient(
            scope = scope,
            onSnapshot = { snapshot ->
                if (ownsRuntimeSession(scope)) {
                    val localDpiSummary = activeLocalDpi?.observationSummary() ?: localDpiFallbackSummary
                    AndroidRuntimeState.updateLocalDpiObservation(scope.generation, localDpiSummary)
                    val health = coreEgressMonitor
                    val counters = if (snapshot.available && server != null && commandServer === server) {
                        runCatching { readTunnel?.invoke(server) as? StatusMessage }.getOrNull()
                    } else null
                    val filtered = if (counters == null) tracker.unavailable() else tracker.update(
                        counters.getTrafficAvailable(), counters.getUplinkTotal(), counters.getDownlinkTotal())
                    health?.onTraffic(snapshot.uplinkTotalBytes, snapshot.downlinkTotalBytes, filtered)
                    AndroidRuntimeState.updateTunnelTraffic(scope.generation, filtered)
                }
            },
        )
        if (!monitor.start()) {
            AndroidRuntimeState.updateTunnelTraffic(
                scope.generation,
                AndroidTunnelTrafficSnapshot.unavailable,
            )
        }
    }

    private fun startRuntime(
        configPath: String, tileGeneration: Long?, routeMode: String, expectedDigest: String,
        commandGeneration: Long,
        connectRequestId: String?,
        expectedCoreModuleSha256: String?,
        deadline: AndroidConnectDeadline?,
        allowRestartOnly: Boolean,
    ) {
        fun ownsRequest(): Boolean = ownsServiceCommand(commandGeneration) &&
            (connectRequestId == null || AndroidConnectRequestOwner.ownsStart(
                connectRequestId, expectedCoreModuleSha256, expectedDigest, deadline))
        fun stopExpiredRequest() {
            if (!ownsServiceCommand(commandGeneration) || connectRequestId == null ||
                !AndroidConnectRequestOwner.expire(connectRequestId)) return
            stopRuntime(message = AndroidRuntimeSafety.publicFailureMessage("connect_deadline"),
                stopReason = "connect_deadline", failureKind = "connect_deadline",
                tileGeneration = tileGeneration, commandGeneration = commandGeneration)
            mainHandler.post { if (ownsServiceCommand(commandGeneration)) stopSelf() }
        }
        if (!ownsRequest()) { stopExpiredRequest(); return }
        val coreMatches = expectedCoreModuleSha256 == null ||
            AndroidRuntimeState.matchesCoreModuleSha256(expectedCoreModuleSha256)
        if (!ownsRequest()) { stopExpiredRequest(); return }
        if (!coreMatches) {
            AndroidRuntimeState.markFailure("core_identity_mismatch",
                AndroidRuntimeSafety.publicFailureMessage("core_identity_mismatch"))
            PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
            if (activeTun == null) stopSelf()
            return
        }
        val persistedProfile = AndroidRuntimeProfileStore.load(this, allowRestartOnly = allowRestartOnly)
        val stagedContent = runCatching { File(configPath).readText() }.getOrNull()
        if (!ownsRequest()) { stopExpiredRequest(); return }
        val missingBoundOwner = persistedProfile?.requiresBoundConnect == true &&
            (connectRequestId == null || expectedCoreModuleSha256 == null || deadline == null)
        val catalogAppBinding = if (persistedProfile?.catalogAppIdentityRequired == true)
            AndroidCatalogAppBinding.forProfile(expectedDigest) else null
        if (missingBoundOwner || stagedContent == null || !runtimeProfileMatchesIntent(
                persistedProfile, expectedDigest, configPath, routeMode, stagedContent,
            ) || (persistedProfile?.catalogAppIdentityRequired == true && catalogAppBinding == null)) {
            AndroidRuntimeState.markFailure(
                kind = "profile_identity_mismatch",
                message = AndroidRuntimeSafety.publicFailureMessage("profile_identity_mismatch"),
            )
            PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
            if (activeTun == null) stopSelf()
            return
        }
        // Pin the verified immutable bytes before replacing any live session.
        val stagedJson = stagedContent.removePrefix("\uFEFF")
        val restartWithoutCatalog = persistedProfile?.restartOnly == true
        markServiceStarting()
        val session = replaceRuntimeSession(commandGeneration, expectedDigest, connectRequestId, deadline)
        if (!ownsRuntimeSession(session)) {
            cleanupSupersededStartup(commandGeneration, tileGeneration)
            return
        }
        AndroidRuntimeState.bindActiveProfile(expectedDigest)
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.VPN_SERVICE,
            AndroidOperationalOutcome.SESSION_STARTED,
            session.generation,
        )
        // A new runtime owns a new TUN/probe lifecycle before it asks Core to
        // establish one, so an older probe can no longer fail-close it.
        healthGeneration.incrementAndGet()
        releaseDnsFailureToken()
        runCatching { activeTun?.close() }
        activeTun = null
        activeCoreEgressProbeRequired = coreEgressProbeRequiredForRuntime(
            persistedProfile,
            configPath,
        )
        AndroidRuntimeState.updateCoreEgressRequirement(activeCoreEgressProbeRequired)
        activeSelectedAppsMode = routeMode == ROUTE_MODE_SELECTED_APPS
        activeCatalogAppRequired = persistedProfile?.catalogAppIdentityRequired == true
        activeCatalogAppBinding = catalogAppBinding
        armCatalogAppExpiry(catalogAppBinding)
        AndroidSystemCertificates.prepare(applicationContext)
        val initialized = AndroidRuntimeState.initialize(this)
        if (!ownsRuntimeSession(session)) {
            cleanupSupersededStartup(commandGeneration, tileGeneration)
            return
        }
        if (!initialized) {
            AndroidOperationalJournal.record(
                AndroidOperationalEvent.VPN_SERVICE,
                AndroidOperationalOutcome.FAILED,
                session.generation,
            )
            AndroidRuntimeState.markFailure(
                kind = "runtime_initialization_failed",
                message = AndroidRuntimeSafety.publicFailureMessage("runtime_initialization_failed"),
            )
            PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
            stopSelf()
            return
        }

        var startupPhase = AndroidRuntimeStartupPhase.CONFIG
        try {
            if (expectedCoreModuleSha256 != null &&
                !AndroidRuntimeState.matchesCoreModuleSha256(expectedCoreModuleSha256)) {
                throw CoreIdentityMismatch()
            }
            if (stagedJson.isBlank()) {
                throw IllegalStateException("Staged runtime config is missing or empty.")
            }
            val rawContent = if (restartWithoutCatalog) restrictCatalogOnServiceRestart(stagedJson) else stagedJson
            val runtimeConfig = prepareRuntimeConfig(rawContent, routeMode)
            val endpoints = runtimeConfig.optJSONArray("endpoints")
            val outbounds = runtimeConfig.optJSONArray("outbounds")
            fun outboundByTag(tag: String): JSONObject? {
                if (tag.isBlank() || outbounds == null) {
                    return null
                }
                for (index in 0 until outbounds.length()) {
                    val outbound = outbounds.optJSONObject(index) ?: continue
                    if (outbound.optString("tag") == tag) {
                        return outbound
                    }
                }
                return null
            }
            fun endpointByTag(tag: String): JSONObject? {
                if (tag.isBlank() || endpoints == null) {
                    return null
                }
                for (index in 0 until endpoints.length()) {
                    val endpoint = endpoints.optJSONObject(index) ?: continue
                    if (endpoint.optString("tag") == tag) {
                        return endpoint
                    }
                }
                return null
            }
            fun selectedConcreteOutbound(initialTag: String): JSONObject? {
                var tag = initialTag
                repeat(6) {
                    val outbound = outboundByTag(tag) ?: return null
                    val type = outbound.optString("type")
                    if (type != "selector" && type != "urltest") {
                        return outbound
                    }
                    tag = outbound.optString("default").ifBlank {
                        outbound.optJSONArray("outbounds")?.optString(0).orEmpty()
                    }
                    if (tag.isBlank()) {
                        return null
                    }
                }
                return null
            }
            val protectedTag = AndroidCoreEgressProbe.protectedTargetTag(runtimeConfig).orEmpty()
            val selectedOutbound = selectedConcreteOutbound(protectedTag)
            val endpointHops = mutableListOf<Pair<String, JSONObject>>()
            selectedOutbound?.let { endpointHops += "selected" to it }
            var detourTag = selectedOutbound?.optString("detour").orEmpty()
            repeat(4) { index ->
                if (detourTag.isBlank()) {
                    return@repeat
                }
                val detourOutbound = outboundByTag(detourTag) ?: return@repeat
                endpointHops += "detour${index + 1}" to detourOutbound
                detourTag = detourOutbound.optString("detour")
            }
            // ATS owns a separate bounded proof ladder. The legacy direct
            // endpoint preflight has no diagnostic-byte reservation and the
            // selected outbound is a lease gate, not a raw server endpoint.
            if (persistedProfile?.requiresBoundConnect != true) endpointHops.forEach { (_, endpoint) ->
                if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
                val endpointServer = endpoint.optString("server").trim()
                val endpointPort = endpoint.optInt("server_port")
                if (endpointServer.isBlank() || endpointPort !in 1..65535) {
                    return@forEach
                }
                AndroidStartupEndpointProbe.run(
                    context = this, scope = session, ownsSession = { ownsRuntimeSession(session) },
                    server = endpointServer, port = endpointPort,
                    timeoutMillis = ENDPOINT_PREFLIGHT_TIMEOUT_MILLIS,
                )
                if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            }
            runCatching { commandServer?.closeService() }
            runCatching { commandServer?.close() }
            commandServer = null
            activeConfigContent = null
            activeVariantConfigContent = null
            if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            // Closing the previous Core can unregister its monitor. Capture
            // this attempt's uplink only after that old lifecycle has ended.
            startupPhase = AndroidRuntimeStartupPhase.UPLINK
            AndroidDefaultNetworkMonitor.ensureStarted(this)
            if (expectedCoreModuleSha256 != null) {
                val networkGeneration = AndroidDefaultNetworkMonitor.contextGeneration()
                if (connectRequestId == null || networkGeneration == null ||
                    !AndroidConnectRequestOwner.bindNetwork(connectRequestId, this, networkGeneration)) {
                    connectRequestId?.let(AndroidConnectRequestOwner::cancel)
                    throw SupersededRuntimeStart()
                }
            }
            startupPhase = AndroidRuntimeStartupPhase.LOCAL_DPI
            var localDpiFallbackSummary: String? = null
            val dpi = AndroidLocalDpiAdmission.prepare(this, runtimeConfig,
                JSONObject(rawContent).optJSONObject("_meta")?.optJSONObject("local_dpi"), session,
                ownsProfile = { ownsRuntimeSession(session) && activeStartupProfileDigest == expectedDigest &&
                    serviceCommandGeneration.get() == commandGeneration },
                protect = ::protect, handler = mainHandler,
                proofBudgetMillis = { minOf(ENDPOINT_PREFLIGHT_TIMEOUT_MILLIS,
                    activeConnectDeadline?.let { (it.expiresElapsedMs - android.os.SystemClock.elapsedRealtime()).toInt() }
                        ?: ENDPOINT_PREFLIGHT_TIMEOUT_MILLIS) },
                onNaiveFallback = { localDpiFallbackSummary = "Локальный DPI: naive_fallback_vpn" })
            activeLocalDpi = dpi
            val dpiContent = runtimeConfig.toString()
            val uplinkProfile = runtimeUplinkProfile(persistedProfile, expectedDigest, dpiContent)
            if (uplinkProfile.bindDnsCarrier) AndroidDefaultNetworkMonitor.require()
            if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            activeUplinkProfile = uplinkProfile
            val handler = object : CommandServerHandler by this@PokrovRuntimeVpnService {
                override fun serviceReload() = reloadRuntime(session)
                override fun serviceStop() = stopRuntimeFromCore(session)
                override fun writeDebugMessage(message: String) {
                    if (ownsRuntimeSession(session)) this@PokrovRuntimeVpnService.writeDebugMessage(message)
                }
            }
            val platform = object : PlatformInterface by this@PokrovRuntimeVpnService {
                override fun autoDetectInterfaceControl(fd: Int) = protectSocketForSession(fd, session)
                override fun openTun(options: TunOptions): Int = openTunForSession(options, session)
                override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
                    val profile = activeUplinkProfile
                    if (ownsRuntimeSession(session)) {
                        val ownsInitialPublication: (() -> Boolean)? = if (profile?.bindDnsCarrier == true) {
                            { ownsRuntimeSession(session) && activeUplinkProfile === profile }
                        } else {
                            null
                        }
                        AndroidDefaultNetworkMonitor.start(
                            this@PokrovRuntimeVpnService,
                            listener,
                            resetRuntimeNetwork = {
                                if (ownsRuntimeSession(session)) reloadActiveRuntimeAfterDefaultNetworkChange(session)
                            },
                            resetCoreNetwork = {
                                if (ownsRuntimeSession(session)) resetActiveCoreNetworkAfterLinkChange(session)
                            },
                            ownsInitialPublication = ownsInitialPublication,
                        )
                    }
                }
            }
            startupPhase = AndroidRuntimeStartupPhase.COMMAND_SERVER
            val nextServer = Libbox.newCommandServer(handler, platform)
            nextServer.setVkCaptchaHandler(PokrovVkCaptchaHost.handler { id, token ->
                nextServer.submitVkCaptchaResult(id, token)
            })
            commandServer = nextServer
            boundCoreServiceClosed = false
            activeCoreRunId = AndroidCoreOperationalEvents.beginRun(
                nextServer,
                session.generation,
            )
            startupPhase = AndroidRuntimeStartupPhase.COMMAND_SERVER_START
            nextServer.start()
            if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            activeConfigContent = dpiContent
            activeVariantConfigContent = rawContent
            killSwitch = AndroidCoreEgressFailClosedPolicy.killSwitchEnabled(JSONObject(rawContent))
            activeTileStartGeneration = tileGeneration
            if (expectedCoreModuleSha256 != null &&
                !AndroidRuntimeState.matchesCoreModuleSha256(expectedCoreModuleSha256)) {
                throw CoreIdentityMismatch()
            }
            if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            startupPhase = AndroidRuntimeStartupPhase.CORE_START
            nextServer.startOrReloadService(dpiContent, OverrideOptions())
            if (outbounds != null && (0 until outbounds.length()).any {
                    outbounds.optJSONObject(it)?.optString("type") == "vk"
                }) {
                nextServer.prepareVkBridge()
            }
            if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
            activeCoreStartCompleted = true
            startupPhase = AndroidRuntimeStartupPhase.LOCAL_DPI_PUBLISH
            dpi?.publish(nextServer) { commandServer === nextServer && ownsRuntimeSession(session) &&
                activeStartupProfileDigest == expectedDigest && serviceCommandGeneration.get() == commandGeneration }
            startupPhase = AndroidRuntimeStartupPhase.EGRESS_PROBE
            schedulePendingCoreEgressProbe(session)
            startTunnelTrafficMonitor(session, localDpiFallbackSummary)
            // Staging belongs to the bridge/store. A delayed Core start must
            // not overwrite a newer staged identity with its older profile.
        } catch (error: Throwable) {
            pendingCoreEgressProbeGeneration = null
            if (error is SupersededRuntimeStart || !ownsRuntimeSession(session)) {
                // The serial owner still owns only this attempt's resources;
                // the queued replacement/stop owns user-visible completion.
                cleanupSupersededStartup(commandGeneration, tileGeneration)
                return
            }
            AndroidOperationalJournal.record(
                AndroidOperationalEvent.VPN_SERVICE,
                AndroidOperationalOutcome.FAILED,
                session.generation,
            )
            val failureKind = if (error is CoreIdentityMismatch) "core_identity_mismatch" else "runtime_service_start_failed"
            AndroidRuntimeState.markFailure(
                kind = failureKind,
                error = error,
                startupPhase = startupPhase,
                message = AndroidRuntimeSafety.publicFailureMessage(
                    failureKind,
                ),
            )
            if (activeTun != null && activeStartupCommitted && ordinaryTunnel() && (killSwitch || systemLockdown())) {
                protectedHandoff.retainAfterFailure()
                retainProtectedFailure("protected_handoff_failed")
                retryRetainedTunnel()
                return
            }
            cleanupFailedStartup()
            activeTileStartGeneration = null
            PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
            stopSelf()
        }
    }

    private fun retryRetainedTunnel() {
        val session = activeRuntimeSession ?: return
        val digest = activeStartupProfileDigest ?: return
        if (!ownsRuntimeSession(session) || uiOwners.get() != 0L || activeCoreStartCompleted ||
            (!protectedHandoff.retainsTun && !releasedForRecovery) || !recoveryPending(digest)) return
        val delay = recovery.nextRetry(digest, includeOwner = true) ?: return
        mainHandler.removeCallbacksAndMessages(recovery)
        mainHandler.postAtTime({
            AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                if (activeCoreStartCompleted) return@dispatch
                runCatching { AndroidDefaultNetworkMonitor.ensureStarted(this) }
                recoverWithoutUi()
            }
        }, recovery, android.os.SystemClock.uptimeMillis() + delay)
    }

    // The UI performs foreground selection. Once its engine detaches, the
    // service can recover without a second owner or an account session.
    private val reviewExit = object : Runnable {
        override fun run() {
            if (runtimeOwner !== this@PokrovRuntimeVpnService || uiOwners.get() != 0L) return
            val session = activeRuntimeSession ?: return
            if (!ownsRuntimeSession(session)) return
            AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                recoverWithoutUi(review = true)
            }
            mainHandler.postDelayed(this, 30_000L)
        }
    }

    private fun scheduleExitReview() {
        mainHandler.removeCallbacks(reviewExit)
        if (uiOwners.get() == 0L) mainHandler.post(reviewExit)
    }

    private fun recoverWithoutUi(review: Boolean = false) {
        val session = activeRuntimeSession ?: return
        val digest = activeStartupProfileDigest ?: return
        fun eligibleOwner() = if (review) activeCoreStartCompleted && ordinaryTunnel() &&
            AndroidRuntimeState.hasProvenActiveProfile(digest) && AndroidRuntimeState.isStagedProfileCurrent(digest)
            else recoveryPending(digest)
        if (uiOwners.get() != 0L || !ownsRuntimeSession(session) ||
            (!activeCoreStartCompleted && !protectedHandoff.retainsTun && !releasedForRecovery) ||
            !eligibleOwner()) return
        val network = AndroidDefaultNetworkMonitor.contextGeneration() ?: return retryRetainedTunnel()
        val uplink = AndroidDefaultNetworkMonitor.currentUplink() ?: return retryRetainedTunnel()
        val window = uiGeneration.get()
        val attempt = (if (review) recovery.beginReview(digest, network)
            else recovery.begin(digest, network, includeOwner = !activeCoreStartCompleted)) ?: return
        fun current(): Boolean = uiOwners.get() == 0L && uiGeneration.get() == window &&
            ownsRuntimeSession(session) && eligibleOwner() &&
            recovery.current(attempt, activeStartupProfileDigest, AndroidDefaultNetworkMonitor.contextGeneration())
        fun eligible(route: AndroidRecoveryRoute): Boolean =
            current() && recovery.owns(attempt, route, digest, network)
        fun finish() {
            recovery.finish(attempt, activeStartupProfileDigest)
            if (review && recoveryPending(digest)) {
                AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                    recoverWithoutUi()
                }
            } else retryRetainedTunnel()
        }
        fun denyReuse() {
            // Invalidate reuse, preserving the existing TUN and its leak protection.
            val accepted = AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                if (current()) {
                    recovery.clear()
                    AndroidRuntimeProfileStore.invalidateMatchingProfile(this, digest)
                }
                finish()
            }
            if (!accepted) finish()
        }
        if (!session.execute {
            val winner = runCatching {
                val manager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                val links = manager.getLinkProperties(uplink) ?: return@runCatching null
                fun probe(route: AndroidRecoveryRoute): Boolean {
                    if (!eligible(route)) return false
                    val cancel = object : CandidateProbeCancellation {
                        override fun isCancelled() = !eligible(route)
                    }
                    return runCatching {
                        val result = Mobile.probeCandidate(route.config, "reserve_" + java.util.UUID.randomUUID(),
                            8000, AndroidCandidateProbePlatform(uplink, links, cancel::isCancelled), cancel)
                        JSONObject(result).opt("success") == true && eligible(route)
                    }.getOrDefault(false)
                }
                if (!review) attempt.routes.firstOrNull(::probe)?.let { return@runCatching it }
                val access = attempt.access ?: return@runCatching null
                if (!current() || !recovery.mayFetch(attempt)) return@runCatching null
                val result = access.fetch(uplink, attempt.primary, review) { current() && recovery.mayFetch(attempt) }
                if (!current()) return@runCatching null
                if (result === AndroidRecoveryAccess.Result.Denied) {
                    denyReuse()
                    return@execute
                }
                if (!review) return@runCatching recovery.refreshed(attempt, result).firstOrNull(::probe)
                val route = recovery.review(attempt, result).firstOrNull(::probe) ?: return@runCatching null
                if ((result as? AndroidRecoveryAccess.Result.Fresh)?.switchAfter != 0L) {
                    if (eligible(route)) recovery.rememberProbe(attempt, route)
                    return@runCatching null
                }
                // During the live probe the original node may have rejoined or the device may have been revoked.
                val verified = access.fetch(uplink, attempt.primary, true) { current() && recovery.mayFetch(attempt) }
                if (!current()) return@runCatching null
                if (verified === AndroidRecoveryAccess.Result.Denied) {
                    denyReuse()
                    return@execute
                }
                recovery.confirmReview(attempt, route, verified)
            }.getOrNull()
            if (winner == null || !eligible(winner)) {
                finish()
                return@execute
            }
            val request = java.util.UUID.randomUUID().toString().replace("-", "")
            val accepted = AndroidRuntimeDispatchPolicy.dispatch(runtimeExecutor, { ownsRuntimeSession(session) }) {
                if (!eligible(winner) || !replaceProtectedProfile(request,
                        prepare = {
                            AndroidRuntimeProfileStore.stageRecovery(this, digest, winner) {
                                eligible(winner) && (!review || recovery.canActivate(attempt, winner))
                            }?.takeIf { !review || recovery.activate(attempt, winner) }
                        },
                        completion = ::finish,
                        recoveryAllowed = { eligible(winner) })) finish()
            }
            if (!accepted) finish()
        }) finish()
    }

    private fun replaceProtectedProfile(request: String, prepare: () -> PersistedRuntimeProfile?,
        completion: () -> Unit, recoveryAllowed: (() -> Boolean)? = null): Boolean {
        val session = activeRuntimeSession ?: return false
        val generation = activeServiceCommandGeneration
        synchronized(serviceCommandLock) {
            if (recoveryAllowed?.invoke() == false ||
                !ownsRuntimeSession(session) || (activeTun == null && !(releasedForRecovery && recoveryAllowed != null)) ||
                commandServer == null || activeConnectDeadline != null || activePromotedUntilElapsed != null ||
                activeCatalogAppRequired || (!activeCoreStartCompleted && !protectedHandoff.retainsTun && !releasedForRecovery) ||
                AndroidConnectRequestOwner.blocksStart(request)) return false
        }
        if (!protectedHandoff.begin(request)) return false
        if (!AndroidConnectRequestOwner.begin(request)) {
            protectedHandoff.settle(request)
            return false
        }
        runtimeExecutor.execute {
            try {
                if (!ownsServiceCommand(generation) || !protectedHandoff.owns(request)) return@execute
                if (recoveryAllowed?.invoke() == false) return@execute
                if (recoveryAllowed == null) recovery.clear()
                val profile = prepare() ?: if (recoveryAllowed != null) return@execute
                    else error("protected profile staging failed")
                check(!profile.requiresBoundConnect && !profile.catalogAppIdentityRequired)
                val raw = File(profile.configPath).readText().removePrefix("\uFEFF")
                check(runtimeProfileMatchesIntent(profile, profile.configDigest, profile.configPath, profile.routeMode, raw))
                val content = prepareRuntimeConfig(raw, profile.routeMode).toString()
                check(protectedHandoff.owns(request) && ownsServiceCommand(generation))
                val server = checkNotNull(commandServer)
                val uplinkProfile = runtimeUplinkProfile(profile, profile.configDigest, content)
                healthGeneration.incrementAndGet()
                pendingCoreEgressProbeGeneration = null
                releaseDnsFailureToken()
                if (activeCoreStartCompleted && activeUplinkProfile?.requiresCoreCloseBefore(uplinkProfile) == true) {
                    // The shared platform callback cannot identify the old Core.
                    // Keep the host TUN while retiring that Core before changing its socket policy.
                    activeUplinkProfile = null
                    server.closeService()
                    check(ownsRuntimeSession(session) && protectedHandoff.owns(request))
                    AndroidDefaultNetworkMonitor.ensureStarted(this)
                    if (uplinkProfile.bindDnsCarrier) AndroidDefaultNetworkMonitor.require()
                    check(ownsRuntimeSession(session) && protectedHandoff.owns(request))
                }
                activeConnectRequestId = request
                acceptedConnectRequestId = request
                activeStartupProfileDigest = profile.configDigest
                activeUplinkProfile = uplinkProfile
                activeCoreStartCompleted = false
                activeSelectedAppsMode = profile.routeMode == ROUTE_MODE_SELECTED_APPS
                activeCoreEgressProbeRequired = profile.coreEgressProbeRequired
                AndroidRuntimeState.updateCoreEgressRequirement(activeCoreEgressProbeRequired)
                AndroidRuntimeState.bindActiveProfile(profile.configDigest)
                activeConfigContent = content
                activeVariantConfigContent = raw
                killSwitch = AndroidCoreEgressFailClosedPolicy.killSwitchEnabled(JSONObject(raw))
                val oldTun = activeTun
                server.startOrReloadService(content, OverrideOptions())
                check(protectedHandoff.owns(request) && ownsServiceCommand(generation))
                check(activeTun != null && activeTun !== oldTun)
                activeCoreStartCompleted = true
                schedulePendingCoreEgressProbe(session)
            } catch (_: Throwable) {
                if (ownsServiceCommand(generation)) retainProtectedFailure(
                    if (protectedHandoff.owns(request)) "protected_handoff_failed" else "connect_cancelled")
            } finally {
                protectedHandoff.settle(request)
                mainHandler.post(completion)
            }
        }
        return true
    }

    private fun retainProtectedFailure(kind: String) {
        healthGeneration.incrementAndGet()
        pendingCoreEgressProbeGeneration = null
        releaseDnsFailureToken()
        activeUplinkProfile = null
        runCatching { commandServer?.closeService() }
        activeCoreStartCompleted = false
        activeConfigContent = null
        activeVariantConfigContent = null
        if (releasedForRecovery && activeTun == null) {
            protectedHandoff.release()
            AndroidRuntimeState.markFailure(kind, "Восстанавливаем VPN. Интернет может работать напрямую.")
            updateRuntimeNotification(AndroidRuntimeNotificationState.RECONNECTING)
            return
        }
        val message = "Интернет через VPN не подтверждён. Подключись снова или отключи POKROV."
        AndroidRuntimeState.markProtectedFailure(kind, message)
        updateRuntimeNotification()
    }

    private fun prepareRuntimeConfig(rawContent: String, routeMode: String): JSONObject {
        val normalizer = try {
            Mobile::class.java.getMethod("normalizeRuntimeConfig", String::class.java)
        } catch (_: NoSuchMethodException) { null }
        val runtimeContent = if (normalizer == null) rawContent else try {
            normalizer.invoke(null, rawContent) as String
        } catch (error: InvocationTargetException) { throw error.targetException }
        val runtimeConfig = JSONObject(runtimeContent).apply { remove("_meta") }
        // This app package is excluded from its own VpnService TUN below.
        // Keep Core interface auto-detection off: AWG requests platform
        // socket protection directly, while ordinary transports must not
        // select the VPN interface and loop back into the TUN.
        val route = runtimeConfig.optJSONObject("route") ?: JSONObject().also {
            runtimeConfig.put("route", it)
        }
        route.put("auto_detect_interface", false)
        val inbounds = runtimeConfig.optJSONArray("inbounds") ?: JSONArray().also {
            runtimeConfig.put("inbounds", it)
        }
        val platformMtuCeiling = activePlatformInterfaceMtu()
        val tunInboundIndexes = (0 until inbounds.length()).filter { index ->
            inbounds.optJSONObject(index)?.optString("type") == "tun"
        }
        tunInboundIndexes.forEach { index ->
            val tunInbound = inbounds.getJSONObject(index)
            tunInbound.put(
                "mtu",
                AndroidTunMtuPolicy.select(
                    requested = tunInbound.opt("mtu"),
                    platformInterfaceMtu = platformMtuCeiling,
                ),
            )
        }
        val hasTunInbound = tunInboundIndexes.isNotEmpty()
        if (!hasTunInbound) {
            if (routeMode != ROUTE_MODE_DEVICE) {
                throw IllegalStateException(
                    "A scoped app route requires a freshly materialized TUN profile.",
                )
            }
            inbounds.put(
                JSONObject()
                    .put("type", "tun")
                    .put("tag", "tun-in")
                    .put(
                        "mtu",
                        AndroidTunMtuPolicy.select(
                            requested = null,
                            platformInterfaceMtu = platformMtuCeiling,
                        ),
                    )
                    .put("auto_route", true)
                    .put("strict_route", true)
                    .put("stack", "gvisor")
                    .put("address", JSONArray()
                        .put("172.19.0.1/28")
                        .put("fdfe:dcba:9876::1/126"))
                    .put("exclude_package", JSONArray().put(packageName)),
            )
            val rules = route.optJSONArray("rules") ?: JSONArray()
            if ((0 until rules.length()).none { rules.optJSONObject(it)?.optString("action") == "sniff" }) {
                val sniffIndex = (0 until rules.length()).firstOrNull {
                    rules.optJSONObject(it)?.optString("action") != "hijack-dns"
                } ?: rules.length()
                val runtimeRules = JSONArray()
                for (index in 0..rules.length()) {
                    if (index == sniffIndex) runtimeRules.put(JSONObject().put("action", "sniff"))
                    if (index < rules.length()) runtimeRules.put(rules.get(index))
                }
                route.put("rules", runtimeRules)
            }
        }
        val endpoints = runtimeConfig.optJSONArray("endpoints")
        val hasWarpEndpoint = endpoints != null && (0 until endpoints.length()).any { index ->
            endpoints.optJSONObject(index)?.optString("type") == "warp"
        }
        runtimeConfig.optJSONObject("experimental")
            ?.optJSONObject("cache_file")
            ?.let { cacheFile ->
                if (hasWarpEndpoint) {
                    cacheFile.put("path", "pokrov-cache.db")
                } else {
                    runtimeConfig.optJSONObject("experimental")?.remove("cache_file")
                }
            }
        return runtimeConfig
    }

    private class CoreIdentityMismatch : IllegalStateException()

    private fun watchConnectDeadline(session: AndroidLifecycleTaskScope, commandGeneration: Long,
        deadline: AndroidConnectDeadline) {
        val watchdog = object : Runnable {
            override fun run() {
                if (activeRuntimeSession !== session || activeConnectDeadline !== deadline ||
                    !ownsServiceCommand(commandGeneration) || !session.isActive()) return
                if (deadline.isCurrent()) {
                    mainHandler.postDelayed(this, 100L)
                    return
                }
                // Fence callbacks and cancel owned children before queuing native
                // teardown. Deadline expiry is never a healthy-flow promotion.
                val stopGeneration = advanceServiceCommand()
                runtimeExecutor.execute {
                    if (!ownsServiceCommand(stopGeneration)) return@execute
                    stopRuntime(message = AndroidRuntimeSafety.publicFailureMessage("connect_deadline"),
                        stopReason = "connect_deadline", failureKind = "connect_deadline",
                        commandGeneration = stopGeneration)
                    mainHandler.post {
                        if (ownsServiceCommand(stopGeneration)) stopSelf()
                    }
                }
            }
        }
        session.onCancel { mainHandler.removeCallbacks(watchdog) }
        mainHandler.post(watchdog)
    }

    internal fun promoteBoundTransportLease(request: String, profile: String, lease: String,
        issuedAt: String, newFlowsUntil: String, activeFlowsUntil: String,
        completion: (Boolean) -> Unit) {
        try {
            runtimeExecutor.execute {
                val session = activeRuntimeSession
                val generation = activeServiceCommandGeneration
                val content = activeConfigContent
                val valid = session != null && hasCompletedBoundStart(request, profile) &&
                    activeConnectDeadline != null && content != null &&
                    matchesBoundTransportLease(content, lease, issuedAt, newFlowsUntil, activeFlowsUntil)
                val coreConfirmed = valid && runCatching {
                    val server = commandServer ?: return@runCatching false
                    CommandServer::class.java.getMethod("confirmATSLease", String::class.java,
                        String::class.java, String::class.java, String::class.java)
                        .invoke(server, lease, issuedAt, newFlowsUntil, activeFlowsUntil) as? Boolean == true
                }.getOrDefault(false)
                val activeUntil = runCatching { Instant.parse(activeFlowsUntil) }.getOrNull()
                val remaining = if (activeUntil == null) 0L else
                    Duration.between(Instant.now(), activeUntil).toMillis()
                val elapsed = android.os.SystemClock.elapsedRealtime()
                val promoted = coreConfirmed && remaining > 0L && remaining <= 3_600_000L &&
                    ownsServiceCommand(generation) &&
                    AndroidConnectRequestOwner.promote(request, this, profile, elapsed + remaining)
                if (promoted) {
                    activePromotedUntilElapsed = elapsed + remaining
                    activePromotedLeaseRef = lease
                    activeConnectDeadline = null
                    AndroidRuntimeState.updateCoreEgressValidation(true)
                    watchPromotedLeaseDeadline(session!!, generation, elapsed + remaining)
                } else if (coreConfirmed && ownsServiceCommand(generation)) {
                    stopRuntime(message = AndroidRuntimeSafety.publicFailureMessage("connect_deadline"),
                        stopReason = "transport_lease_handoff_unconfirmed",
                        failureKind = "connect_deadline", commandGeneration = generation)
                    mainHandler.post { if (ownsServiceCommand(generation)) stopSelf() }
                }
                mainHandler.post { completion(promoted) }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) { completion(false) }
    }

    internal fun revokeBoundTransportLease(request: String, profile: String, lease: String,
        terminateActive: Boolean, completion: (Boolean) -> Unit) {
        try {
            runtimeExecutor.execute {
                val generation = activeServiceCommandGeneration
                val current = activePromotedLeaseRef == lease && activePromotedUntilElapsed != null &&
                    hasCompletedBoundStart(request, profile) &&
                    AndroidConnectRequestOwner.owns(request) && ownsServiceCommand(generation)
                if (!current) { mainHandler.post { completion(false) }; return@execute }
                AndroidRuntimeState.updateCoreEgressValidation(false)
                val revoked = runCatching {
                    val server = commandServer ?: return@runCatching false
                    CommandServer::class.java.getMethod("revokeATSLease", String::class.java,
                        Boolean::class.javaPrimitiveType!!)
                        .invoke(server, lease, terminateActive) as? Boolean == true
                }.getOrDefault(false)
                val terminalOwnerSettled = !terminateActive ||
                    (revoked && ownsServiceCommand(generation) &&
                        AndroidConnectRequestOwner.markTransportLeaseTerminated(request, this, profile))
                if (!revoked || !ownsServiceCommand(generation) || !terminalOwnerSettled) {
                    // A lost Core receipt can hide an accepted revocation.
                    if (ownsServiceCommand(generation)) {
                        stopRuntime(message = AndroidRuntimeSafety.publicFailureMessage("connect_deadline"),
                            stopReason = "transport_lease_revocation_unconfirmed",
                            failureKind = "connect_deadline", commandGeneration = generation)
                        mainHandler.post { if (ownsServiceCommand(generation)) stopSelf() }
                    }
                    mainHandler.post { completion(false) }
                    return@execute
                }
                mainHandler.post { completion(true) }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) { completion(false) }
    }

    private fun matchesBoundTransportLease(content: String, lease: String, issuedAt: String,
        newFlowsUntil: String, activeFlowsUntil: String): Boolean {
      return try {
        val issued = Instant.parse(issuedAt)
        val newUntil = Instant.parse(newFlowsUntil)
        val activeUntil = Instant.parse(activeFlowsUntil)
        val now = Instant.now()
        if (!Regex("lease_[a-f0-9]{32}").matches(lease) ||
            listOf(issuedAt, newFlowsUntil, activeFlowsUntil).any {
                !Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z").matches(it)
            } || now.isBefore(issued) || !now.isBefore(newUntil) ||
            !newUntil.isAfter(issued) || activeUntil.isBefore(newUntil) ||
            Duration.between(issued, newUntil) > Duration.ofMinutes(10) ||
            Duration.between(issued, activeUntil) > Duration.ofHours(1)) return false
        val outbounds = JSONObject(content).optJSONArray("outbounds") ?: return false
        var gateCount = 0
        var upstreamCount = 0
        for (index in 0 until outbounds.length()) {
            val outbound = outbounds.optJSONObject(index) ?: return false
            if (outbound.optString("tag") == "pokrov-ats") {
                if (outbound.optString("type") != "pokrov-ats-lease" ||
                    outbound.optString("upstream_tag") != "pokrov-ats-upstream" ||
                    outbound.optString("lease_id") != lease || outbound.optString("issued_at") != issuedAt ||
                    outbound.optString("new_flows_until") != newFlowsUntil ||
                    outbound.optString("active_flows_until") != activeFlowsUntil) return false
                gateCount++
            }
            if (outbound.optString("tag") == "pokrov-ats-upstream") {
                if (outbound.optString("type") != "vless") return false
                upstreamCount++
            }
        }
        gateCount == 1 && upstreamCount == 1
      } catch (_: Exception) { false }
    }

    private fun watchPromotedLeaseDeadline(session: AndroidLifecycleTaskScope, generation: Long,
        expiresElapsed: Long) {
        val watchdog = object : Runnable {
            override fun run() {
                if (activeRuntimeSession !== session || activePromotedUntilElapsed != expiresElapsed ||
                    !ownsServiceCommand(generation) || !session.isActive()) return
                val remaining = expiresElapsed - android.os.SystemClock.elapsedRealtime()
                if (remaining > 0L) { mainHandler.postDelayed(this, remaining); return }
                val stopGeneration = advanceServiceCommand()
                runtimeExecutor.execute {
                    if (!ownsServiceCommand(stopGeneration)) return@execute
                    stopRuntime(message = AndroidRuntimeSafety.publicFailureMessage("connect_deadline"),
                        stopReason = "transport_lease_expired", failureKind = "connect_deadline",
                        commandGeneration = stopGeneration)
                    mainHandler.post { if (ownsServiceCommand(stopGeneration)) stopSelf() }
                }
            }
        }
        session.onCancel { mainHandler.removeCallbacks(watchdog) }
        mainHandler.post(watchdog)
    }

    private fun stopRuntime(
        message: String,
        stopReason: String,
        tileGeneration: Long? = null,
        failureKind: String? = null,
        commandGeneration: Long? = null,
    ) {
        protectedHandoff.release()
        val stoppedGeneration = activeRuntimeSession?.generation
        if (AndroidConnectRequestOwner.ownsService(this) && !closeBoundResources()) {
            reportBoundCleanupFailure()
            return
        }
        healthGeneration.incrementAndGet()
        cancelRuntimeSession()
        releaseDnsFailureToken()
        AndroidRuntimeState.updateCoreEgressValidation(null)
        try {
            commandServer?.closeService()
        } catch (_: Throwable) {
        }
        runCatching { commandServer?.close() }
        commandServer = null
        activeCoreRunId = null
        activeConfigContent = null
        activeVariantConfigContent = null
        activeCatalogAppBinding = null
        activeCatalogAppRequired = false
        armCatalogAppExpiry(null)
        AndroidDefaultNetworkMonitor.stop(null)
        try {
            activeTun?.close()
        } catch (_: Throwable) {
        }
        activeTun = null
        if (failureKind == null) {
            AndroidRuntimeState.markStopped(message = message, stopReason = stopReason)
        } else if (failureKind == "connect_deadline") {
            // Exhausted attempt time is not a dataplane-failure revocation and
            // must not clear a concurrently staged profile from durable storage.
            AndroidRuntimeState.markStopped(message = message, stopReason = stopReason)
            AndroidRuntimeState.markFailure(kind = failureKind, message = message)
        } else {
            AndroidRuntimeProfileStore.failClosedAfterCoreEgressFailure(
                context = applicationContext,
                failureKind = failureKind,
                message = message,
                stopReason = stopReason,
            )
        }
        AndroidRuntimeProfileStore.cancelServiceRestart(this)
        // Publish the stopped service only after cleanup and the terminal
        // state, so host polling cannot recover from an interim disconnect.
        markServiceStopped()
        activeTileStartGeneration = null
        PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
        if (ownsLatestRuntimeServiceCommand(commandGeneration, serviceCommandGeneration.get())) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } else {
                @Suppress("DEPRECATION")
                stopForeground(true)
            }
        }
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.VPN_SERVICE,
            AndroidOperationalOutcome.STOPPED,
            stoppedGeneration,
        )
    }

    private fun buildNotification(content: AndroidRuntimeNotificationContent, retry: Boolean = false,
                                  temporaryCountry: String? = null): Notification {
        val notificationManager =
            getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "Подключение POKROV",
                NotificationManager.IMPORTANCE_LOW,
            )
            channel.lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            notificationManager.createNotificationChannel(channel)
        }

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val pendingIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                0,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, PokrovRuntimeVpnService::class.java).apply {
                action = ACTION_STOP
                data = notificationOwner()
            },
            PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val publicVersion = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setContentTitle(content.title)
            .setContentText(content.text)
            .setSmallIcon(R.drawable.ic_pokrov_system)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .build()

        val privateText = temporaryCountry?.let {
            val name = java.util.Locale("", it).getDisplayCountry(java.util.Locale("ru"))
            "Сервер перезагружается. До отключения VPN страна подключения — $name."
        } ?: content.text
        return NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setContentTitle(content.title)
            .setContentText(privateText)
            .setSmallIcon(R.drawable.ic_pokrov_system)
            .setColor(Color.rgb(28, 145, 94))
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setPublicVersion(publicVersion)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .apply {
                setStyle(NotificationCompat.BigTextStyle().bigText(privateText))
                if (retry) {
                    val retryIntent = PendingIntent.getService(
                        this@PokrovRuntimeVpnService, 2,
                        Intent(this@PokrovRuntimeVpnService, PokrovRuntimeVpnService::class.java).apply {
                            action = ACTION_RETRY
                            data = notificationOwner()
                            putExtra(EXTRA_RETRY_GENERATION, healthGeneration.get())
                        },
                        PendingIntent.FLAG_CANCEL_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                    addAction(NotificationCompat.Action.Builder(
                        android.R.drawable.ic_popup_sync, "Повторить сейчас", retryIntent,
                    ).build())
                }
                if (pendingIntent != null) {
                    setContentIntent(pendingIntent)
                    addAction(
                        NotificationCompat.Action.Builder(
                            android.R.drawable.ic_menu_view,
                            "Открыть",
                            pendingIntent,
                        ).build(),
                    )
                }
            }
            .addAction(
                NotificationCompat.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "Отключить VPN",
                    stopIntent,
                ).build(),
            )
            .build()
    }

    private fun updateRuntimeNotification(overrideState: AndroidRuntimeNotificationState? = null) {
        val runtimeSnapshot = AndroidRuntimeState.snapshot()
        val content = androidRuntimeNotificationContent(
            overrideState ?: androidRuntimeNotificationStateForEgress(
                validationRequired = activeCoreEgressProbeRequired,
                validated = runtimeSnapshot["core_egress_validated"] as? Boolean,
            ),
        )
        val visibleContent = if (releasedForRecovery) content.copy(
            text = "Восстанавливаем VPN. Интернет может работать напрямую.",
        ) else if (activeTun != null && killSwitch && runtimeSnapshot["core_egress_validated"] == false)
            content.copy(text = when {
                activeCoreStartCompleted -> "Восстанавливаем VPN. Защита пока не подтверждена."
                activeSelectedAppsMode -> "Восстанавливаем VPN. Интернет для выбранных приложений приостановлен."
                else -> "Восстанавливаем VPN. Защищённый трафик приостановлен."
            })
        else if (selectedPackageRemoved) content.copy(
            text = "Приложение удалено. Проверь список в разделе «Маршрут и приложения».",
        ) else content
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(
            NOTIFICATION_ID,
            buildNotification(
                visibleContent,
                temporaryCountry = if (visibleContent === content && overrideState == null &&
                    runtimeSnapshot["core_egress_validated"] == true && activeCoreStartCompleted)
                    recovery.temporaryCountry(activeStartupProfileDigest) else null,
                retry = activeStartupProfileDigest?.let { digest ->
                    ordinaryTunnel() && recoveryPending(digest) &&
                        (if (activeCoreStartCompleted) coreEgressMonitor != null
                         else uiOwners.get() == 0L && recovery.canRestart(digest))
                } == true,
            ),
        )
        PokrovQuickSettingsTileService.requestRefresh(this)
    }

    private fun beginForegroundRuntime() {
        val notification = buildNotification(
            androidRuntimeNotificationContent(
                AndroidRuntimeNotificationState.CONNECTING,
            ),
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
            return
        }

        startForeground(NOTIFICATION_ID, notification)
    }

    private fun runtimeUplinkProfile(profile: PersistedRuntimeProfile?, digest: String, content: String) =
        AndroidRuntimeUplinkProfile(digest, profile?.lanScopeVersion == 1 && !profile.requiresBoundConnect &&
            !profile.catalogAppIdentityRequired && activeLocalDpi == null &&
            AndroidCoreEgressProbe.finalTarget(content)?.bindsDnsUplink == true)

    private fun protectSocketForSession(fd: Int, session: AndroidLifecycleTaskScope) {
        val profile = activeUplinkProfile ?: error("android: uplink profile unavailable")
        if (!profile.bindDnsCarrier) {
            check(ownsRuntimeSession(session) && activeUplinkProfile?.bindDnsCarrier == false) {
                "android: uplink profile changed"
            }
            autoDetectInterfaceControl(fd)
            return
        }
        AndroidPlatformRuntimeBridge.protectAndBindDnsUplink(
            ownsProfile = { ownsRuntimeSession(session) && activeUplinkProfile === profile &&
                activeStartupProfileDigest == profile.digest },
            currentNetwork = AndroidDefaultNetworkMonitor::localDpiNetwork,
            protectSocket = { protectRuntimeUplinkSocket(fd, session.generation) },
            bindSocket = { handle ->
                AndroidPlatformRuntimeBridge.bindUplinkSocket(Network.fromNetworkHandle(handle), fd)
            },
        )
        AndroidOperationalJournal.recordRateLimited(
            AndroidOperationalEvent.UPLINK_SOCKET, AndroidOperationalOutcome.BOUND, session.generation,
        )
    }

    override fun autoDetectInterfaceControl(fd: Int) = protectRuntimeUplinkSocket(fd, activeRuntimeSession?.generation)

    private fun protectRuntimeUplinkSocket(fd: Int, generation: Long?) {
        val protected = protect(fd)
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.UPLINK_SOCKET,
            if (protected) {
                AndroidOperationalOutcome.GRANTED
            } else {
                AndroidOperationalOutcome.DENIED
            },
            generation,
        )
        if (!protected) {
            error("android: failed to protect uplink socket")
        }
    }

    override fun clearDNSCache() {
        // No host-side DNS cache layer is owned by this seed.
    }

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        AndroidDefaultNetworkMonitor.stop(listener)
    }

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int,
    ): ConnectionOwner {
        val owner = ConnectionOwner()
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            owner.setUserId(-1)
            return owner
        }
        val connectivityManager =
            getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val uid = connectivityManager.getConnectionOwnerUid(
            ipProtocol,
            InetSocketAddress(sourceAddress, sourcePort),
            InetSocketAddress(destinationAddress, destinationPort),
        )
        owner.setUserId(if (uid == Process.INVALID_UID) -1 else uid)
        if (uid != Process.INVALID_UID) {
            // A shared UID cannot identify which package owns this connection.
            // Keep the UID for explicit UID rules, but never let an arbitrary
            // first package authorize a package-specific route or DNS rule.
            val packageName = packageManager.getPackagesForUid(uid)
                ?.distinct()?.singleOrNull().orEmpty()
            owner.setAndroidPackageName(packageName)
            owner.setUserName(packageName)
        }
        return owner
    }

    override fun getInterfaces(): NetworkInterfaceIterator {
        val connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val dnsByInterface = connectivityManager.allNetworks.mapNotNull { network ->
            val capabilities = connectivityManager.getNetworkCapabilities(network)
            if (capabilities == null || capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                return@mapNotNull null
            }
            val links = connectivityManager.getLinkProperties(network) ?: return@mapNotNull null
            links.interfaceName?.let { name ->
                name to links.dnsServers.mapNotNull { it.hostAddress }
            }
        }.toMap()
        val iterator = JavaNetworkInterface.getNetworkInterfaces()
        val interfaces = mutableListOf<space.pokrov.core.libbox.NetworkInterface>()
        while (iterator.hasMoreElements()) {
            val resolvedInterface = iterator.nextElement()
            runCatching {
                space.pokrov.core.libbox.NetworkInterface().apply {
                    setIndex(resolvedInterface.index)
                    setMTU(runCatching { resolvedInterface.mtu }.getOrDefault(0))
                    setName(resolvedInterface.name ?: "")
                    setFlags(if (resolvedInterface.isUp) OsConstants.IFF_UP else 0)
                    setDNSServer(LibboxStringIterator(dnsByInterface[resolvedInterface.name].orEmpty()))
                    setAddresses(
                        LibboxStringIterator(
                            resolvedInterface.interfaceAddresses
                                .mapNotNull interfaceAddressMap@{ interfaceAddress ->
                                    val address = interfaceAddress.address
                                        ?: return@interfaceAddressMap null
                                    AndroidPlatformRuntimeBridge.toLibboxPrefix(
                                        address,
                                        interfaceAddress.networkPrefixLength,
                                    )
                                },
                        ),
                    )
                }
            }.getOrNull()?.let(interfaces::add)
        }
        return LibboxNetworkInterfaceIterator(interfaces)
    }

    private fun activePlatformInterfaceMtu(): Int? = runCatching {
        val connectivityManager =
            getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val network = connectivityManager.activeNetwork ?: return@runCatching null
        val interfaceName = connectivityManager.getLinkProperties(network)
            ?.interfaceName
            ?.takeIf(String::isNotBlank)
            ?: return@runCatching null
        JavaNetworkInterface.getByName(interfaceName)?.mtu
    }.getOrNull()

    override fun includeAllNetworks(): Boolean = false

    override fun openTun(options: TunOptions): Int {
        val session = activeRuntimeSession ?: error("android: inactive runtime session")
        return openTunForSession(options, session)
    }

    private fun openTunForSession(options: TunOptions, session: AndroidLifecycleTaskScope): Int =
        protectedHandoff.publishTun { establishTunForSession(options, session) }

    private fun establishTunForSession(options: TunOptions, session: AndroidLifecycleTaskScope): Int {
        if (prepare(this) != null) {
            error("android: missing vpn permission")
        }
        if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()

        val builder = Builder()
            .setSession("sing-box")

        val mtu = AndroidTunMtuPolicy.select(
            requested = options.getMTU(),
            platformInterfaceMtu = activePlatformInterfaceMtu(),
        )
        builder.setMtu(mtu)

        var hasIpv4Address = false
        var hasIpv6Address = false
        var hasIpv4Route = false
        var hasIpv6Route = false
        var hasIpv4DefaultRoute = false
        var hasIpv6DefaultRoute = false
        var ipv4RouteCount = 0
        var ipv6RouteCount = 0
        var includePackageCount = 0
        var excludePackageCount = 0
        var requestedSelectedPackages: Set<String> = emptySet()
        var missingSelectedPackage = false

        consumePrefixes(options.getInet4Address()) { prefix ->
            builder.addAddress(prefix.address(), prefix.prefix())
            hasIpv4Address = true
        }
        consumePrefixes(options.getInet6Address()) { prefix ->
            builder.addAddress(prefix.address(), prefix.prefix())
            hasIpv6Address = true
        }
        if (options.getAutoRoute()) {
            val dnsServerAddress =
                runCatching { options.getDNSServerAddress().getValue() }.getOrNull()
            dnsServerAddress
                ?.takeIf { it.isNotBlank() }
                ?.let(builder::addDnsServer)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                consumePrefixes(options.getInet4RouteAddress()) { prefix ->
                    builder.addRoute(IpPrefixCompat(prefix))
                    hasIpv4Route = true
                    if (isDefaultIpv4Route(prefix)) {
                        hasIpv4DefaultRoute = true
                    }
                    ipv4RouteCount += 1
                }
                consumePrefixes(options.getInet6RouteAddress()) { prefix ->
                    builder.addRoute(IpPrefixCompat(prefix))
                    hasIpv6Route = true
                    if (isDefaultIpv6Route(prefix)) {
                        hasIpv6DefaultRoute = true
                    }
                    ipv6RouteCount += 1
                }
                consumePrefixes(options.getInet4RouteExcludeAddress()) { prefix ->
                    builder.excludeRoute(IpPrefixCompat(prefix))
                }
                consumePrefixes(options.getInet6RouteExcludeAddress()) { prefix ->
                    builder.excludeRoute(IpPrefixCompat(prefix))
                }
            } else {
                consumePrefixes(options.getInet4RouteRange()) { prefix ->
                    builder.addRoute(prefix.address(), prefix.prefix())
                    hasIpv4Route = true
                    if (isDefaultIpv4Route(prefix)) {
                        hasIpv4DefaultRoute = true
                    }
                    ipv4RouteCount += 1
                }
                consumePrefixes(options.getInet6RouteRange()) { prefix ->
                    builder.addRoute(prefix.address(), prefix.prefix())
                    hasIpv6Route = true
                    if (isDefaultIpv6Route(prefix)) {
                        hasIpv6DefaultRoute = true
                    }
                    ipv6RouteCount += 1
                }
            }

            val routePlan = AndroidTunRoutePlanner.plan(
                autoRoute = true,
                hasIpv4Address = hasIpv4Address,
                hasIpv6Address = hasIpv6Address,
                hasIpv4Route = hasIpv4Route,
                hasIpv6Route = hasIpv6Route,
                hasIpv4DefaultRoute = hasIpv4DefaultRoute,
                hasIpv6DefaultRoute = hasIpv6DefaultRoute,
            )
            if (routePlan.addDefaultIpv4Route) {
                builder.addRoute("0.0.0.0", 0)
                hasIpv4Route = true
                ipv4RouteCount += 1
            }
            if (routePlan.addDefaultIpv6Route) {
                builder.addRoute("::", 0)
                hasIpv6Route = true
                ipv6RouteCount += 1
            }

            val requestedIncludes = mutableListOf<String>()
            consumeStrings(options.getIncludePackage()) { requestedIncludes += it }
            val requestedExcludes = mutableListOf<String>()
            consumeStrings(options.getExcludePackage()) { requestedExcludes += it }
            val packagePlan = AndroidTunPackagePlanner.plan(
                appPackage = this@PokrovRuntimeVpnService.packageName,
                includedPackages = requestedIncludes,
                excludedPackages = requestedExcludes,
                selectedAppsMode = activeSelectedAppsMode,
            )
            if (!packagePlan.isValid) {
                throw IllegalStateException("Invalid or conflicting application routing scope.")
            }
            if (activeSelectedAppsMode) requestedSelectedPackages = packagePlan.allowedPackages.toSet()
            packagePlan.allowedPackages.forEach { allowedPackage ->
                try {
                    builder.addAllowedApplication(allowedPackage)
                    includePackageCount += 1
                } catch (_: PackageManager.NameNotFoundException) {
                    missingSelectedPackage = true
                }
            }
            AndroidTunPackagePlanner.fallbackForRemovedSelection(
                selectedAppsMode = activeSelectedAppsMode,
                requestedAllowedPackageCount = packagePlan.allowedPackages.size,
                appliedAllowedPackageCount = includePackageCount,
                appPackage = packageName,
            )?.let { fallback ->
                // Keep a non-empty allow-list without admitting other apps.
                builder.addAllowedApplication(fallback)
                includePackageCount = 1
            }
            if (!AndroidTunPackagePlanner.hasRequiredAppliedAllowList(
                    selectedAppsMode = activeSelectedAppsMode,
                    appliedAllowedPackageCount = includePackageCount,
                )
            ) {
                throw IllegalStateException(
                    "Selected-apps routing requires at least one available selected app.",
                )
            }
            packagePlan.disallowedPackages.forEach { disallowedPackage ->
                try {
                    builder.addDisallowedApplication(disallowedPackage)
                    excludePackageCount += 1
                } catch (_: PackageManager.NameNotFoundException) {
                    // A removed app no longer needs exclusion from this TUN.
                }
            }
            if (activeCatalogAppRequired) {
                val selected = if (activeSelectedAppsMode) packagePlan.allowedPackages.toSet()
                    else packagePlan.disallowedPackages.filter { it != packageName }.toSet()
                if (activeCatalogAppBinding?.verifies(this, selected) != true) {
                    throw IllegalStateException("Catalog application scope changed.")
                }
            }
        }
        if (!ownsRuntimeSession(session)) throw SupersededRuntimeStart()
        val tun = builder.establish()
            ?: throw IllegalStateException("VpnService.Builder.establish() returned null.")
        // A failed establish leaves the old TUN and its health callbacks intact.
        // Fence old callbacks before publishing the successful replacement.
        val tunGeneration = healthGeneration.incrementAndGet()
        releaseDnsFailureToken()
        var replacedTun: ParcelFileDescriptor? = null
        synchronized(serviceCommandLock) {
            // Staging/invalidation uses this same state monitor. The first
            // successful TUN publication must still belong to its staged digest.
            // Request cancellation shares the publication boundary as well;
            // its accepted reply cannot precede a stale initial commit.
            synchronized(AndroidConnectRequestOwner) {
                synchronized(AndroidRuntimeState) {
                    if (!ownsRuntimeSession(session) ||
                        (activeCatalogAppRequired && activeCatalogAppBinding?.isValid() != true)) {
                        if (protectedHandoff.retainsTun) {
                            // establish() already replaced the system VPN. Keep the new
                            // descriptor as a drop guard until the explicit stop settles.
                            val previous = activeTun
                            activeTun = tun
                            runCatching { previous?.close() }
                        } else runCatching { tun.close() }
                        throw SupersededRuntimeStart()
                    }
                    replacedTun = activeTun
                    activeTun = tun
                    releasedForRecovery = false
                    activeSelectedPackages = requestedSelectedPackages
                    selectedPackageRemoved = missingSelectedPackage
                    activeStartupCommitted = true
                    AndroidRuntimeState.recordTunConfiguration(
                        ipv4RouteCount = ipv4RouteCount,
                        ipv6RouteCount = ipv6RouteCount,
                        includePackageCount = includePackageCount,
                        excludePackageCount = excludePackageCount,
                    )
                    AndroidOperationalJournal.record(
                        AndroidOperationalEvent.VPN_SERVICE,
                        AndroidOperationalOutcome.TUN_ESTABLISHED,
                        session.generation,
                    )
                    val dnsFailureToken = dnsFailureTokenGate.activate()
                    AndroidLocalResolver.activateRuntime(dnsFailureToken)
                    registerDnsFailureTarget(this, dnsFailureToken)
                    val runtimeMessage = "POKROV подключен на этом устройстве."
                    markTunEstablished(runtimeMessage)
                    AndroidRuntimeState.markRunning(runtimeMessage)
                }
            }
        }
        runCatching { replacedTun?.close() }
        PokrovQuickSettingsTileService.completeRuntimeTransition(
            this,
            activeTileStartGeneration,
        )
        activeTileStartGeneration = null
        // Core opens the TUN before startOrReloadService marks it STARTED.
        // Probe only after that call returns, or Core reports unavailable.
        pendingCoreEgressProbeGeneration = tunGeneration
        return tun.fd
    }

    private fun schedulePendingCoreEgressProbe(session: AndroidLifecycleTaskScope) {
        val generation = pendingCoreEgressProbeGeneration ?: return
        pendingCoreEgressProbeGeneration = null
        if (ownsRuntimeSession(session) && healthGeneration.get() == generation && activeTun != null) {
            scheduleCoreEgressProbe(session, generation)
        }
    }

    private fun scheduleCoreEgressProbe(
        session: AndroidLifecycleTaskScope,
        generation: Long,
    ) {
        if (!ownsRuntimeSession(session)) return
        coreEgressMonitor?.let { previous ->
            previous.cancel()
            mainHandler.removeCallbacksAndMessages(previous)
        }
        val content = activeConfigContent ?: return
        val variantConfigContent = activeVariantConfigContent
        AndroidRuntimeState.updateCoreEgressValidation(null)
        updateRuntimeNotification()
        if (!activeCoreEgressProbeRequired) {
            return
        }
        val target = AndroidCoreEgressProbe.finalTarget(content)
        if (target == null) {
            handleCoreEgressProbeResult(
                probeResult = AndroidCoreEgressProbeResult.UNAVAILABLE,
                generation = generation,
            )
            return
        }
        val probeServer = commandServer
        lateinit var monitor: AndroidCoreEgressMonitor
        monitor = AndroidCoreEgressMonitor(
            isCurrent = { ownsRuntimeSession(session) && healthGeneration.get() == generation &&
                commandServer === probeServer && activeTun != null },
            canRepeat = { activeConnectDeadline == null && activePromotedUntilElapsed == null && !activeCatalogAppRequired },
            networkGeneration = AndroidDefaultNetworkMonitor::contextGeneration,
            scheduleCheck = { delay, check ->
                mainHandler.postAtTime({ check() }, monitor, android.os.SystemClock.uptimeMillis() + delay)
            },
            startProbe = { token, periodic ->
                runCoreEgressProbe(session, generation, target, probeServer, variantConfigContent, monitor, token, periodic)
            },
            confirmPeriodicTimeout = target.kind == AndroidCoreEgressProbeTargetKind.GROUP &&
                target.periodicTimeoutMillis == AndroidCoreEgressProbe.PERIODIC_TIMEOUT_MILLIS,
            publish = { result, periodic ->
                handleCoreEgressProbeResult(result, generation,
                    keepRuntimeOnFailure = periodic || target.keepRuntimeOnFailure,
                    periodic = periodic)
            },
        )
        coreEgressMonitor = monitor
        session.onCancel {
            monitor.cancel()
            mainHandler.removeCallbacksAndMessages(monitor)
        }
        monitor.start()
    }

    private fun runCoreEgressProbe(
        session: AndroidLifecycleTaskScope, generation: Long,
        target: AndroidCoreEgressProbeTarget, probeServer: CommandServer?,
        variantConfigContent: String?, monitor: AndroidCoreEgressMonitor,
        token: Long, periodic: Boolean,
    ) {
        val confirmingTimeout = monitor.isConfirmingTimeout(token)
        AndroidOperationalJournal.record(AndroidOperationalEvent.CORE_EGRESS_PROBE,
            if (confirmingTimeout) AndroidOperationalOutcome.CONFIRMING_TIMEOUT else AndroidOperationalOutcome.REQUIRED,
            generation)
        val periodicTimeoutMillis = if (confirmingTimeout) {
            AndroidCoreEgressProbe.PERIODIC_CONFIRMATION_TIMEOUT_MILLIS
        } else target.periodicTimeoutMillis
        val probeCancelled = AtomicBoolean(false)
        val periodicCancellation = if (periodic) object : RuntimeProbeCancellation {
            override fun isCancelled(): Boolean = probeCancelled.get() || monitor.cancelProbeIo(token)
        } else null
        val watchdog = Runnable {
            probeCancelled.set(true)
            AndroidRuntimeDispatchPolicy.dispatch(
                executor = runtimeExecutor,
                shouldRun = { monitor.owns(token) },
            ) {
                monitor.complete(token, AndroidCoreEgressProbeResult.TIMED_OUT)
            }
        }
        mainHandler.postAtTime(watchdog, monitor,
            android.os.SystemClock.uptimeMillis() + if (periodic) {
                periodicTimeoutMillis + 500L
            } else target.startupWatchdogMillis)
        if (!session.execute {
            try {
                var completedAttempts = 0
                fun probe(): AndroidCoreEgressProbeResult {
                    completedAttempts += 1
                    val started = android.os.SystemClock.elapsedRealtime()
                    return AndroidCoreEgressProbe.probe(target, probeServer, periodicCancellation,
                        periodicTimeoutMillis) { code, errorType ->
                        if (!periodic && monitor.owns(token)) {
                            val diagnostic = AndroidCoreEgressProbeDiagnostic(code, errorType,
                                android.os.SystemClock.elapsedRealtime() - started, completedAttempts)
                            AndroidOperationalJournal.record(AndroidOperationalEvent.CORE_EGRESS_PROBE,
                                AndroidOperationalOutcome.FAILED, generation, coreProbe = diagnostic)
                        }
                    }
                }
                var result = probe()
                while (
                    !periodic &&
                    AndroidCoreEgressRetryPolicy.shouldRetry(
                        target,
                        result,
                        completedAttempts,
                    ) &&
                    monitor.owns(token)
                ) {
                    Thread.sleep(
                        if (target.kind == AndroidCoreEgressProbeTargetKind.ENDPOINT) {
                            CORE_ENDPOINT_EGRESS_RETRY_DELAY_MILLIS
                        } else {
                            CORE_EGRESS_RETRY_DELAY_MILLIS
                        },
                    )
                    if (monitor.owns(token)) {
                        result = probe()
                    }
                }
                if (
                    !periodic && result.isCompletedFailure && monitor.owns(token)
                ) {
                    AndroidVariantAvailabilityProbe
                        .captureBeforeFailClosed(variantConfigContent.orEmpty())
                }
                mainHandler.removeCallbacks(watchdog)
                AndroidRuntimeDispatchPolicy.dispatch(
                    executor = runtimeExecutor,
                    shouldRun = { monitor.owns(token) },
                ) {
                    monitor.complete(token, result)
                }
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            } catch (_: Throwable) {
                AndroidRuntimeDispatchPolicy.dispatch(
                    executor = runtimeExecutor,
                    shouldRun = { monitor.owns(token) },
                ) {
                    monitor.complete(token, AndroidCoreEgressProbeResult.UNAVAILABLE)
                }
            } finally {
                mainHandler.removeCallbacks(watchdog)
            }
        }) {
            mainHandler.removeCallbacks(watchdog)
            AndroidRuntimeDispatchPolicy.dispatch(
                executor = runtimeExecutor,
                shouldRun = { monitor.owns(token) },
            ) {
                monitor.complete(token, AndroidCoreEgressProbeResult.UNAVAILABLE)
            }
        }
    }

    private fun cleanupSupersededStartup(commandGeneration: Long, tileGeneration: Long?) {
        cleanupFailedStartup()
        activeTileStartGeneration = null
        PokrovQuickSettingsTileService.completeRuntimeTransition(this, tileGeneration)
        mainHandler.post {
            // A staging invalidation can cancel a pending start without sending
            // STOP. Retire that foreground service, but never a newer command.
            if (ownsServiceCommand(commandGeneration)) {
                AndroidRuntimeState.cancelPendingConnection()
                stopSelf()
            }
        }
    }

    private fun cleanupFailedStartup() {
        if (AndroidConnectRequestOwner.ownsService(this)) {
            if (!closeBoundResources()) reportBoundCleanupFailure()
            return
        }
        healthGeneration.incrementAndGet()
        cancelRuntimeSession()
        releaseDnsFailureToken()
        runCatching { commandServer?.closeService() }
        runCatching { commandServer?.close() }
        commandServer = null
        activeCoreRunId = null
        activeConfigContent = null
        activeVariantConfigContent = null
        activeCatalogAppBinding = null
        activeCatalogAppRequired = false
        armCatalogAppExpiry(null)
        AndroidDefaultNetworkMonitor.stop(null)
        runCatching { activeTun?.close() }
        activeTun = null
        markServiceStopped()
    }

    private fun reportBoundCleanupFailure() {
        AndroidRuntimeState.markConnectionPending()
        AndroidRuntimeState.markDegraded("runtime_stop_failed",
            AndroidRuntimeSafety.publicFailureMessage("runtime_stop_failed"))
    }

    private fun boundResourcesClosed(): Boolean = commandServer == null && activeTun == null &&
        synchronized(serviceCommandLock) { endingBoundSessions.isEmpty() && activeRuntimeSession == null }

    // Only called by the serial runtime executor after any startup invocation.
    // Keep every failed resource handle for an exact retry instead of reporting stopped.
    private fun closeBoundResources(): Boolean {
        boundCleanupConfirmed = false
        healthGeneration.incrementAndGet()
        cancelRuntimeSession()
        var closed = true
        try { releaseDnsFailureToken() } catch (_: Throwable) { closed = false }
        val server = commandServer
        if (server != null) {
            try {
                if (!boundCoreServiceClosed) {
                    server.closeService()
                    boundCoreServiceClosed = true
                }
                server.close()
                commandServer = null
            } catch (_: Throwable) { closed = false }
        }
        try { AndroidDefaultNetworkMonitor.stop(null) } catch (_: Throwable) { closed = false }
        try { activeTun?.close(); activeTun = null } catch (_: Throwable) { closed = false }
        val scopes = synchronized(serviceCommandLock) { endingBoundSessions.toList() }
        for (scope in scopes) {
            if (scope.awaitClosed(30_000L)) synchronized(serviceCommandLock) { endingBoundSessions.remove(scope) }
            else closed = false
        }
        if (!closed || !boundResourcesClosed()) return false
        activeCoreRunId = null
        activeConfigContent = null
        activeVariantConfigContent = null
        activeCatalogAppBinding = null
        activeCatalogAppRequired = false
        armCatalogAppExpiry(null)
        markServiceStopped()
        boundCleanupConfirmed = true
        return true
    }

    internal fun cancelAndConfirmConnectStopped(request: String, stopReason: String = "user_requested",
        completion: (Boolean) -> Unit) {
        if (AndroidConnectRequestOwner.serviceFor(request) !== this ||
            !AndroidConnectRequestOwner.ownsCancellation(request)) { completion(false); return }
        // Fence native callbacks immediately; the cleanup itself remains serial.
        val commandGeneration = advanceServiceCommand()
        try {
            runtimeExecutor.execute {
                if (AndroidConnectRequestOwner.isStopped(request)) { completion(true); return@execute }
                if (AndroidConnectRequestOwner.serviceFor(request) !== this) { completion(false); return@execute }
                val completed = runCatching {
                    stopRuntime(message = "POKROV выключен на этом устройстве.", stopReason = stopReason,
                        commandGeneration = commandGeneration)
                }.isSuccess
                val settled = completed && boundCleanupConfirmed && boundResourcesClosed() &&
                    AndroidConnectRequestOwner.serviceStopped(request, this)
                if (settled) {
                    if (!lifecycleActive.get()) runtimeExecutor.shutdown()
                    else mainHandler.post { if (ownsServiceCommand(commandGeneration)) stopSelf() }
                }
                completion(settled)
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            completion(AndroidConnectRequestOwner.isStopped(request))
        }
    }

    private fun releaseDnsFailureToken() {
        val token = dnsFailureTokenGate.release() ?: return
        AndroidLocalResolver.deactivateRuntime(token)
        unregisterDnsFailureTarget(this, token)
    }

    private fun handleCoreEgressProbeResult(
        probeResult: AndroidCoreEgressProbeResult,
        generation: Long,
        keepRuntimeOnFailure: Boolean = false,
        periodic: Boolean = false,
    ) {
        if (!lifecycleActive.get()) {
            return
        }
        val activeGeneration = healthGeneration.get()
        if (generation != activeGeneration || activeTun == null) {
            return
        }
        AndroidOperationalJournal.record(
            AndroidOperationalEvent.CORE_EGRESS_PROBE,
            when (probeResult) {
                AndroidCoreEgressProbeResult.HEALTHY -> AndroidOperationalOutcome.VERIFIED
                AndroidCoreEgressProbeResult.FAILED,
                AndroidCoreEgressProbeResult.DNS_FAILED,
                AndroidCoreEgressProbeResult.CONNECT_FAILED,
                AndroidCoreEgressProbeResult.TLS_FAILED,
                AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED,
                -> AndroidOperationalOutcome.FAILED
                AndroidCoreEgressProbeResult.UNAVAILABLE,
                AndroidCoreEgressProbeResult.TIMED_OUT,
                -> AndroidOperationalOutcome.STALLED
            },
            generation,
        )
        val ordinary = ordinaryTunnel() && probeResult != AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED
        val retain = if (ordinary) AndroidCoreEgressFailClosedPolicy.retainOrdinaryTunnel(
            killSwitch, systemLockdown(), probeResult) else keepRuntimeOnFailure || protectedHandoff.retainsTun
        if (retain && probeResult != AndroidCoreEgressProbeResult.HEALTHY) {
            val failureKind = probeResult.failureKind(periodic)
            AndroidRuntimeState.updateCoreEgressValidation(false)
            AndroidRuntimeState.markDegraded(
                failureKind = failureKind,
                message = AndroidRuntimeSafety.publicFailureMessage(failureKind),
            )
            updateRuntimeNotification()
            recoverWithoutUi()
            return
        }
        if (!AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = probeResult,
                probeGeneration = generation,
                activeGeneration = activeGeneration,
                hasActiveTun = activeTun != null,
            )
        ) {
            if (generation == activeGeneration && activeTun != null) {
                AndroidRuntimeState.updateCoreEgressValidation(
                    probeResult == AndroidCoreEgressProbeResult.HEALTHY,
                )
                if (probeResult == AndroidCoreEgressProbeResult.HEALTHY) {
                    recovery.resetRetry()
                    activeStartupProfileDigest?.let { AndroidRuntimeProfileStore.confirmServiceRestart(this, it) }
                    if (AndroidVpnRecoveryAlarm.supported) mainHandler.post { refreshRecoveryAlarm() }
                }
                updateRuntimeNotification()
            }
            return
        }

        // Claim this generation before closing resources. A concurrent stop or
        // newer start invalidates the compare-and-set and leaves its runtime
        // untouched.
        if (!healthGeneration.compareAndSet(generation, generation + 1L) ||
            activeTun == null
        ) {
            return
        }

        val failureKind = probeResult.failureKind()
        val failureMessage = AndroidRuntimeSafety.publicFailureMessage(failureKind)
        if (ordinary && !retain && uiOwners.get() == 0L && releaseForRecovery(failureKind)) return
        AndroidRuntimeState.updateCoreEgressValidation(false)
        stopRuntime(
            message = failureMessage,
            stopReason = if (probeResult.isCompletedFailure) {
                "core_egress_probe_failed"
            } else {
                "core_egress_probe_unavailable"
            },
            failureKind = failureKind,
        )
        mainHandler.post { stopSelf() }
    }

    // Keep only the service's command owner and the in-memory authorized
    // alternatives. There is no live tunnel while the user permits direct access.
    private fun releaseForRecovery(kind: String): Boolean {
        val digest = activeStartupProfileDigest ?: return false
        if (activeLocalDpi != null || !recovery.canRestart(digest)) return false
        releaseDnsFailureToken()
        if (runCatching { commandServer?.closeService(); activeTun?.close() }.isFailure) return false
        activeTun = null
        activeCoreStartCompleted = false
        activeConfigContent = null
        activeVariantConfigContent = null
        activeUplinkProfile = null
        protectedHandoff.release()
        releasedForRecovery = true
        markServiceStopped()
        AndroidRuntimeState.markFailure(kind, "Восстанавливаем VPN. Интернет может работать напрямую.")
        updateRuntimeNotification(AndroidRuntimeNotificationState.RECONNECTING)
        runCatching { AndroidDefaultNetworkMonitor.ensureStarted(this) }
        recoverWithoutUi()
        return true
    }

    private fun scheduleDnsTransportFailure(token: Any, failureKind: String, isIpv6Query: Boolean) {
        runCatching {
            runtimeExecutor.execute {
                if (!lifecycleActive.get() || !dnsFailureTokenGate.owns(token) || activeTun == null) {
                    return@execute
                }
                if (isIpv6Query) {
                    coreEgressMonitor?.onSuspectedFailure()
                    return@execute
                }
                val failureMessage = AndroidRuntimeSafety.publicFailureMessage(failureKind)
                AndroidRuntimeState.markDnsTransportFailure(failureKind, failureMessage)
                // A Wi-Fi/cellular handover can invalidate one in-flight Android
                // resolver request before the replacement default network is
                // published. Keep the TUN up (which remains fail-closed), discard
                // stale Core transports, and let the next lookup use the new
                // uplink. Stopping VpnService here would expose all applications
                // to the ordinary network precisely during the handover.
                runCatching { commandServer?.resetNetwork() }
                coreEgressMonitor?.onSuspectedFailure()
            }
        }
    }

    private fun resetActiveCoreNetworkAfterLinkChange(session: AndroidLifecycleTaskScope) {
        runCatching {
            runtimeExecutor.execute {
                if (ownsRuntimeSession(session) && activeTun != null) {
                    runCatching { commandServer?.resetNetwork() }
                    coreEgressMonitor?.onNetworkChanged()
                }
            }
        }
    }

    private fun reloadActiveRuntimeAfterDefaultNetworkChange(session: AndroidLifecycleTaskScope) {
        runCatching {
            runtimeExecutor.execute {
                if (!ownsRuntimeSession(session) || activeTun == null) {
                    return@execute
                }
                if (cancelBoundRuntimeForReload(session)) return@execute
                val server = commandServer ?: return@execute
                val content = activeConfigContent ?: return@execute
                val runId = activeCoreRunId ?: return@execute
                val previousTun = activeTun
                val generation = healthGeneration.incrementAndGet()
                if (ordinaryTunnel()) {
                    AndroidRuntimeState.invalidateUplinkProof()
                    runCatching { updateRuntimeNotification(AndroidRuntimeNotificationState.RECONNECTING) }
                }
                runCatching {
                    AndroidCoreOperationalEvents.beginAttempt(
                        server,
                        runId,
                        session.generation,
                    )
                    server.startOrReloadService(content, OverrideOptions())
                    if (activeTun === previousTun && ordinaryTunnel() && healthGeneration.get() == generation) {
                        scheduleCoreEgressProbe(session, generation)
                    } else schedulePendingCoreEgressProbe(session)
                }.onSuccess {
                    if (activeTun !== previousTun) {
                        runCatching { previousTun?.close() }
                    }
                }.onFailure {
                    pendingCoreEgressProbeGeneration = null
                    // The previous monitor was fenced before the reload. Without
                    // a replacement probe, a degraded flag alone can never retry.
                    if (!ownsRuntimeSession(session)) return@onFailure
                    if (ordinaryTunnel()) return@onFailure handleCoreLoss(session)
                    AndroidRuntimeState.markDegraded(
                        failureKind = "default_network_unavailable",
                        message = AndroidRuntimeSafety.publicFailureMessage(
                            "default_network_unavailable",
                        ),
                    )
                }
            }
        }
    }

    override fun readWIFIState(): WIFIState? = null

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        val session = activeRuntimeSession ?: return
        AndroidDefaultNetworkMonitor.start(
            this,
            listener,
            resetRuntimeNetwork = { reloadActiveRuntimeAfterDefaultNetworkChange(session) },
            resetCoreNetwork = { resetActiveCoreNetworkAfterLinkChange(session) },
        )
    }

    override fun underNetworkExtension(): Boolean = false

    override fun usePlatformAutoDetectInterfaceControl(): Boolean {
        val enabled = AndroidPlatformRuntimeBridge.supportFlags(Build.VERSION.SDK_INT)
            .usePlatformAutoDetectInterfaceControl
        return enabled
    }

    override fun useProcFS(): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.Q

    override fun localDNSTransport(): LocalDNSTransport = AndroidLocalResolver

    override fun systemCertificates(): StringIterator = LibboxStringIterator(AndroidSystemCertificates.read())

    override fun sendNotification(notification: LibboxNotification) {
        mainHandler.post {
            if (isTunEstablished()) {
                updateRuntimeNotification()
            }
        }
    }

    override fun getSystemProxyStatus(): SystemProxyStatus =
        SystemProxyStatus().apply {
            setAvailable(false)
            setEnabled(false)
        }

    override fun setSystemProxyEnabled(enabled: Boolean) = Unit

    override fun serviceReload() {
        val session = activeRuntimeSession ?: return
        reloadRuntime(session)
    }

    private fun reloadRuntime(session: AndroidLifecycleTaskScope) {
        runtimeExecutor.execute {
            if (!ownsRuntimeSession(session)) {
                return@execute
            }
            if (cancelBoundRuntimeForReload(session)) return@execute
            val content = activeConfigContent ?: return@execute
            val server = commandServer ?: return@execute
            try {
                server.startOrReloadService(content, OverrideOptions())
                schedulePendingCoreEgressProbe(session)
            } catch (error: Throwable) {
                pendingCoreEgressProbeGeneration = null
                throw error
            }
        }
    }

    private fun cancelBoundRuntimeForReload(session: AndroidLifecycleTaskScope): Boolean {
        if (activeRuntimeSession !== session || activeConnectDeadline == null) return false
        val request = activeConnectRequestId ?: return true
        if (AndroidConnectRequestOwner.cancel(request)) {
            cancelAndConfirmConnectStopped(request, stopReason = "bound_runtime_reload") {}
        }
        return true // a new Core instance needs a new bound attempt and proof
    }

    override fun serviceStop() {
        val session = activeRuntimeSession ?: return
        stopRuntimeFromCore(session)
    }

    private fun stopRuntimeFromCore(session: AndroidLifecycleTaskScope) {
        runtimeExecutor.execute { handleCoreLoss(session) }
    }

    // Called on the serial runtime executor for Core stop and failed network reload.
    private fun handleCoreLoss(session: AndroidLifecycleTaskScope) {
        if (!ownsRuntimeSession(session) || releasedForRecovery) return
        if (!killSwitch && !systemLockdown() && ordinaryTunnel() && uiOwners.get() == 0L &&
            releaseForRecovery("core_egress_probe_failed")) return
        if (protectedHandoff.retainsTun || (activeTun != null && ordinaryTunnel() && (killSwitch || systemLockdown()))) {
            if (!activeCoreStartCompleted) return
            protectedHandoff.retainAfterFailure()
            retainProtectedFailure("protected_handoff_failed")
            retryRetainedTunnel()
            return
        }
        val commandGeneration = activeServiceCommandGeneration
        stopRuntime(
            message = "POKROV выключен на этом устройстве.",
            stopReason = "command_server_requested",
            commandGeneration = commandGeneration,
        )
        mainHandler.post {
            if (ownsServiceCommand(commandGeneration)) stopSelf()
        }
    }

    override fun writeDebugMessage(message: String) {
        // Release operation discards arbitrary upstream lines. The sole
        // exception is Core's bounded, closed AWG diagnostic contract, which
        // is parsed again here before entering the safe runtime snapshot.
        val diagnostic = AndroidRuntimeLogClassifier.parseAwgSafeDiagnostic(message) ?: return
        AndroidRuntimeState.recordAwgSafeDiagnostic(diagnostic)
    }

    private fun consumeStrings(iterator: StringIterator?, block: (String) -> Unit) {
        if (iterator == null) {
            return
        }
        while (iterator.hasNext()) {
            val value = iterator.next()
            if (value.isNotBlank()) {
                block(value)
            }
        }
    }

    private fun consumePrefixes(iterator: RoutePrefixIterator?, block: (RoutePrefix) -> Unit) {
        if (iterator == null) {
            return
        }
        while (iterator.hasNext()) {
            block(iterator.next())
        }
    }

    private fun isDefaultIpv4Route(prefix: RoutePrefix): Boolean {
        return prefix.prefix() == 0 && prefix.address() == "0.0.0.0"
    }

    private fun isDefaultIpv6Route(prefix: RoutePrefix): Boolean {
        return prefix.prefix() == 0 && prefix.address() == "::"
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun IpPrefixCompat(prefix: RoutePrefix): android.net.IpPrefix {
        return android.net.IpPrefix(
            InetAddress.getByName(prefix.address()),
            prefix.prefix(),
        )
    }

    private class LibboxStringIterator(
        private val values: List<String>,
    ) : StringIterator {
        private var index = 0

        override fun hasNext(): Boolean = index < values.size

        override fun len(): Int = values.size

        override fun next(): String = values[index++]
    }

    private class LibboxNetworkInterfaceIterator(
        private val values: List<space.pokrov.core.libbox.NetworkInterface>,
    ) : NetworkInterfaceIterator {
        private var index = 0

        override fun hasNext(): Boolean = index < values.size

        override fun next(): space.pokrov.core.libbox.NetworkInterface = values[index++]
    }

    companion object {
        @Volatile private var runtimeOwner: PokrovRuntimeVpnService? = null
        private val speedTestRunning = AtomicBoolean(false)
        private val uiOwners = AtomicLong()
        private val uiGeneration = AtomicLong()

        internal fun attachUi() {
            uiOwners.incrementAndGet()
            uiGeneration.incrementAndGet()
        }

        internal fun detachUi() {
            if (uiOwners.decrementAndGet() != 0L) return
            val owner = runtimeOwner ?: return
            AndroidRuntimeDispatchPolicy.dispatch(owner.runtimeExecutor,
                { runtimeOwner === owner && owner.lifecycleActive.get() }) {
                owner.recoverWithoutUi()
                owner.scheduleExitReview()
            }
        }

        internal fun clearRecoveryProfiles() { runtimeOwner?.recovery?.clear() }

        internal fun configureRecoveryAccess(fields: Map<*, *>): Boolean {
            val owner = runtimeOwner ?: return false
            val session = owner.activeRuntimeSession ?: return false
            val digest = fields["digest"] as? String ?: return false
            val access = AndroidRecoveryAccess.parse(fields) ?: return false
            return owner.ownsRuntimeSession(session) && owner.activeStartupProfileDigest == digest &&
                AndroidRuntimeState.isStagedProfileCurrent(digest) && AndroidRuntimeState.hasProvenActiveProfile(digest) &&
                owner.recovery.attach(digest, access).also { if (it) owner.scheduleExitReview() }
        }

        internal fun configureRecoveryProfiles(digest: String, until: Long?, rows: List<*>): Boolean {
            val owner = runtimeOwner ?: return false
            val session = owner.activeRuntimeSession ?: return false
            if (!owner.ownsRuntimeSession(session) || owner.activeStartupProfileDigest != digest ||
                !AndroidRuntimeState.isStagedProfileCurrent(digest)) return false
            owner.recovery.clear()
            if (rows.isEmpty() && until == null) return true
            if (until == null || rows.size > 4 || owner.activeLocalDpi != null ||
                owner.activeCatalogAppRequired || owner.activeConnectDeadline != null ||
                owner.activePromotedUntilElapsed != null || !AndroidRuntimeState.hasProvenActiveProfile(digest)) return false
            val profile = AndroidRuntimeProfileStore.load(owner) ?: return false
            val raw = owner.activeVariantConfigContent ?: return false
            if (!profile.canResumeService(digest) ||
                !runtimeProfileMatchesIntent(profile, digest, profile.configPath, profile.routeMode, raw)) return false
            val alternatives = rows.mapNotNull { item ->
                val row = item as? Map<*, *> ?: return@mapNotNull null
                val config = row["config"] as? String ?: return@mapNotNull null
                val node = row["node"] as? String ?: return@mapNotNull null
                val end = row["until"] as? Long ?: return@mapNotNull null
                if (!node.matches(Regex("[a-z0-9][a-z0-9_-]{0,63}")) || config.isBlank()) return@mapNotNull null
                val next = profile.copy(configDigest = runtimeProfileDigest(config, profile.routeMode, true),
                    displayNodeCode = node, displayCountry = "", recoveryUntil = end, accessExpiresAt = end)
                AndroidRecoveryRoute(next, config, end)
            }
            if (!owner.ownsRuntimeSession(session) || owner.activeStartupProfileDigest != digest) return false
            owner.recovery.install(AndroidRecoveryRoute(profile.copy(recoveryUntil = until), raw, until), alternatives)
            return true
        }

        internal fun checkRoute(profile: String, services: Boolean, hostActive: () -> Boolean): String? {
            val owner = runtimeOwner ?: return null
            val server = owner.commandServer ?: return null
            val session = owner.activeRuntimeSession ?: return null
            val generation = owner.activeServiceCommandGeneration
            val network = AndroidDefaultNetworkMonitor.contextGeneration()
            val cancelled = object : RuntimeProbeCancellation {
                override fun isCancelled(): Boolean = !hostActive() || runtimeOwner !== owner ||
                    owner.activeRuntimeSession !== session || !owner.ownsServiceCommand(generation) ||
                    AndroidDefaultNetworkMonitor.contextGeneration() != network ||
                    owner.activeStartupProfileDigest != profile || !owner.activeStartupCommitted ||
                    owner.commandServer !== server || owner.activeTun == null
            }
            if (cancelled.isCancelled() || !speedTestRunning.compareAndSet(false, true)) return null
            return try {
                val measured = CommandServer::class.java
                    .getMethod(if (services) "checkServices" else "connectionSpeedTest", RuntimeProbeCancellation::class.java)
                    .invoke(server, cancelled) as? String
                measured?.takeUnless { cancelled.isCancelled() }
            } catch (_: ReflectiveOperationException) {
                null
            } finally {
                speedTestRunning.set(false)
            }
        }

        internal fun protectCandidateSocket(fd: Int) {
            val owner = runtimeOwner ?: return
            check(owner.protect(fd)) { "candidate socket protection refused" }
        }

        internal fun replaceManagedProfile(request: String, prepare: () -> PersistedRuntimeProfile?,
            completion: () -> Unit): Boolean =
            runtimeOwner?.replaceProtectedProfile(request, prepare, completion) ?: false

        internal fun cancelProtectedReplacement(request: String, completion: () -> Unit): Boolean {
            val owner = runtimeOwner ?: return false
            if (!owner.protectedHandoff.cancel(request)) return false
            AndroidConnectRequestOwner.cancel(request)
            val generation = owner.activeServiceCommandGeneration
            owner.runtimeExecutor.execute {
                if (runtimeOwner === owner && owner.ownsServiceCommand(generation) &&
                    owner.protectedHandoff.isCancelled(request)) owner.retainProtectedFailure("connect_cancelled")
                owner.mainHandler.post(completion)
            }
            return true
        }

        fun promoteBoundTransportLease(request: String, profile: String, lease: String,
            issuedAt: String, newFlowsUntil: String, activeFlowsUntil: String,
            completion: (Boolean) -> Unit) {
            val owner = AndroidConnectRequestOwner.serviceFor(request)
            if (owner == null || runtimeOwner !== owner) { completion(false); return }
            owner.promoteBoundTransportLease(request, profile, lease, issuedAt,
                newFlowsUntil, activeFlowsUntil, completion)
        }

        fun revokeBoundTransportLease(request: String, profile: String, lease: String,
            terminateActive: Boolean, completion: (Boolean) -> Unit) {
            val owner = AndroidConnectRequestOwner.serviceFor(request)
            if (owner == null || runtimeOwner !== owner) { completion(false); return }
            owner.revokeBoundTransportLease(request, profile, lease, terminateActive, completion)
        }

        fun readSmartAccessLeases(profileDigest: String, reply: (String?) -> Unit) {
            if (!Regex("^[a-f0-9]{64}$").matches(profileDigest)) { reply(null); return }
            val owner = runtimeOwner ?: run { reply(null); return }
            val session = owner.activeRuntimeSession ?: run { reply(null); return }
            val generation = owner.serviceCommandGeneration.get()
            fun current() = runtimeOwner === owner && owner.ownsRuntimeSession(session) &&
                owner.serviceCommandGeneration.get() == generation &&
                owner.activeStartupProfileDigest == profileDigest && owner.activeStartupCommitted
            try {
                owner.runtimeExecutor.execute {
                    val server = owner.commandServer
                    val encoded = if (!current() || server == null) null else try {
                        CommandServer::class.java.getMethod("readSmartAccessLeases").invoke(server) as? String
                    } catch (_: ReflectiveOperationException) { null }
                      catch (_: LinkageError) { null }
                    val bounded = encoded?.takeIf { it.toByteArray(Charsets.UTF_8).size <= 65536 }
                    owner.mainHandler.post { reply(if (current()) bounded else null) }
                }
            } catch (_: java.util.concurrent.RejectedExecutionException) { reply(null) }
        }

        fun configureSmartAccessRuntimeControl(profileDigest: String, configJson: String, renewal: Boolean = false,
            connectRequestId: String? = null, reply: (Boolean?) -> Unit) {
            // This sensitive command never enters the saved profile or logs.
            val boundControl = !renewal && connectRequestId != null
            var firstProviderQa = false
            val bound = try {
                if (configJson.toByteArray(Charsets.UTF_8).size > 16384) false else {
                    val config = JSONObject(configJson)
                    firstProviderQa = !renewal && connectRequestId != null && config.optString("capability").startsWith("saqa1.")
                    val platform = if (renewal) config.optJSONObject("lease")?.optString("platform") else config.optString("platform")
                    config.optString("profile_digest") == profileDigest && platform == "android"
                }
            } catch (_: org.json.JSONException) { false }
            if (!bound) {
                if (boundControl) recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.CONFIG_INVALID)
                reply(null)
                return
            }
            var configuredServer: CommandServer? = null
            val configuredReply: (Boolean?) -> Unit = { configured ->
                if (configured == true && firstProviderQa) {
                    val queued = queueFirstProviderQaProbe(profileDigest, connectRequestId!!, configuredServer, configJson)
                    reply(if (queued) true else null)
                } else reply(configured)
            }
            restrictRuntimeProfile(profileDigest, configuredReply, invalidateBefore = true, connectRequestId = connectRequestId,
                onUnconfirmed = if (firstProviderQa) ::recordFirstProviderQaFailure else null) { server ->
                val method = if (renewal) "configureSmartAccessRenewal" else "configureSmartAccessRuntimeControl"
                val effectiveConfig = if (renewal) configJson else {
                    val owner = runtimeOwner
                    val content = owner?.takeIf { it.commandServer === server && it.activeStartupProfileDigest == profileDigest }
                        ?.activeConfigContent
                    val config = JSONObject(configJson)
                    val resolver = content?.let { AndroidCoreEgressProbe.smartAccessControlResolver(it, config.optString("dns_resolver")) }
                    if (resolver == null) {
                        if (firstProviderQa) recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.CONTROL_RESOLVER_UNAVAILABLE)
                        return@restrictRuntimeProfile null
                    }
                    config.put("dns_resolver", resolver).toString()
                }
                val configured = CommandServer::class.java.getMethod(method, String::class.java, String::class.java)
                    .invoke(server, profileDigest, effectiveConfig) as? Boolean
                if (configured == true) configuredServer = server
                configured
            }
        }

        private fun recordFirstProviderQaFailure(reason: AndroidFirstProviderQaFailure) {
            AndroidOperationalJournal.record(
                AndroidOperationalEvent.FIRST_PROVIDER_QA, AndroidOperationalOutcome.FAILED, firstProviderQa = reason,
            )
        }

        private fun queueFirstProviderQaProbe(profileDigest: String, request: String, server: CommandServer?,
            configJson: String): Boolean {
            val owner = runtimeOwner ?: run {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_OWNER_MISSING)
                return false
            }
            val session = owner.activeRuntimeSession ?: run {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_SESSION_MISSING)
                return false
            }
            val content = owner.activeConfigContent ?: run {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_PROFILE_MISSING)
                return false
            }
            fun current(): Boolean = runtimeOwner === owner && owner.activeRuntimeSession === session &&
                owner.commandServer === server && owner.activeTun != null &&
                owner.hasCompletedBoundStart(request, profileDigest) &&
                AndroidConnectRequestOwner.serviceFor(request) === owner && AndroidConnectRequestOwner.owns(request) &&
                AndroidRuntimeState.snapshot()["core_egress_validated"] == true
            if (!current()) {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_OWNER_CHANGED)
                return false
            }
            val target = AndroidCoreEgressProbe.firstProviderQaTarget(content)
                ?: run {
                    recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_TARGET_MISSING)
                    return false
                }
            // Configure ACK confirms installation and dispatch, not service
            // readiness. Core publishes its captured lease receipt separately.
            val queued = owner.firstProviderQaProbe.dispatch(request, true, target, server, ::current, session::execute)
            if (!queued) {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_DISPATCH_FAILED)
                return false
            }
            if (!current()) {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.PROBE_OWNER_CHANGED)
                return false
            }
            val start = owner.activeConnectDeadline
                ?: run {
                    recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.QA_DEADLINE_MISSING)
                    return false
                }
            val proposed = runCatching {
                val config = JSONObject(configJson)
                val outbounds = JSONObject(content).getJSONArray("outbounds")
                val lease = (0 until outbounds.length()).map { outbounds.getJSONObject(it) }
                    .single { it.optString("type") == "pokrov-smart-access" }
                // Sample elapsed first so the monotonic deadline cannot exceed
                // the signed wall-clock expiry by time spent converting it.
                val elapsed = android.os.SystemClock.elapsedRealtime()
                AndroidConnectDeadline.firstProviderQa(start, elapsed, Instant.now(),
                    config.getString("issued_at"), config.getString("expires_at"),
                    lease.getString("issued_at"), lease.getString("new_flows_until"),
                    lease.getString("active_flows_until"))
            }.getOrNull() ?: run {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.QA_DEADLINE_INVALID)
                return false
            }
            val generation = owner.activeServiceCommandGeneration
            val retained = synchronized(owner.serviceCommandLock) {
                if (!current() || owner.activeConnectDeadline !== start) null else {
                    AndroidConnectRequestOwner.retainFirstProviderQa(request, owner, profileDigest, start, proposed)
                        ?.also { owner.activeConnectDeadline = it }
                }
            } ?: run {
                recordFirstProviderQaFailure(AndroidFirstProviderQaFailure.QA_DEADLINE_OWNER_CHANGED)
                return false
            }
            owner.watchConnectDeadline(session, generation, retained)
            return current()
        }

        fun renewSmartAccessLease(profileDigest: String, expectedLeaseId: String, nextLeaseId: String,
                                  issuedAt: String, newFlowsUntil: String, activeFlowsUntil: String,
                                  reply: (Boolean?) -> Unit) {
            val id = Regex("^[a-f0-9]{32}$")
            val utc = Regex("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
            if (!id.matches(expectedLeaseId) || !id.matches(nextLeaseId) ||
                !utc.matches(issuedAt) || !utc.matches(newFlowsUntil) || !utc.matches(activeFlowsUntil)) {
                reply(null)
                return
            }
            restrictRuntimeProfile(profileDigest, reply, invalidateBefore = true) { server ->
                CommandServer::class.java.getMethod("renewSmartAccessLease",
                    String::class.java, String::class.java, String::class.java, String::class.java, String::class.java)
                    .invoke(server, expectedLeaseId, nextLeaseId, issuedAt, newFlowsUntil, activeFlowsUntil) as? Boolean
            }
        }

        fun revokeSmartAccessLease(profileDigest: String, leaseId: String,
                                   terminateActive: Boolean, reply: (Boolean?) -> Unit) {
            if (!Regex("^[a-f0-9]{32}$").matches(leaseId)) { reply(null); return }
            restrictRuntimeProfile(profileDigest, reply) { server ->
                CommandServer::class.java.getMethod("revokeSmartAccessLease",
                    String::class.java, java.lang.Boolean.TYPE).invoke(server, leaseId, terminateActive) as? Boolean
            }
        }

        fun revokeRoutingCatalog(profileDigest: String, reply: (Boolean?) -> Unit) {
            restrictRuntimeProfile(profileDigest, reply) { server ->
                runtimeOwner?.activeLocalDpi?.close()
                CommandServer::class.java.getMethod("revokeRoutingCatalog").invoke(server) as? Boolean
            }
        }

        fun revokeRoutingCatalogService(profileDigest: String, serviceId: String, reply: (Boolean?) -> Unit) {
            if (!Regex("^[a-z0-9][a-z0-9._-]{0,63}$").matches(serviceId)) {
                reply(null)
                return
            }
            restrictRuntimeProfile(profileDigest, reply) { server ->
                runtimeOwner?.activeLocalDpi?.withdrawService(serviceId)
                CommandServer::class.java.getMethod("revokeRoutingCatalogService", String::class.java)
                    .invoke(server, serviceId) as? Boolean
            }
        }

        fun revokeSmartAccessPolicy(profileDigest: String, terminateActive: Boolean, reply: (Boolean?) -> Unit) {
            restrictRuntimeProfile(profileDigest, reply) { server ->
                CommandServer::class.java.getMethod("revokeSmartAccessPolicy", java.lang.Boolean.TYPE)
                    .invoke(server, terminateActive) as? Boolean
            }
        }

        private fun restrictRuntimeProfile(profileDigest: String, reply: (Boolean?) -> Unit,
                                           invalidateBefore: Boolean = false,
                                           connectRequestId: String? = null,
                                           onUnconfirmed: ((AndroidFirstProviderQaFailure) -> Unit)? = null,
                                           revoke: (CommandServer) -> Boolean?) {
            if (!Regex("^[a-f0-9]{64}$").matches(profileDigest)) {
                onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.PROFILE_INVALID)
                reply(null)
                return
            }
            val owner = runtimeOwner ?: run {
                onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.OWNER_MISSING)
                reply(null)
                return
            }
            val session = owner.activeRuntimeSession ?: run {
                onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.SESSION_MISSING)
                reply(null)
                return
            }
            val generation = owner.serviceCommandGeneration.get()
            fun ownsConnect(): Boolean = connectRequestId == null ||
                (owner.activeConnectRequestId == connectRequestId &&
                    AndroidConnectRequestOwner.serviceFor(connectRequestId) === owner &&
                    AndroidConnectRequestOwner.owns(connectRequestId))
            try {
                owner.runtimeExecutor.execute {
                    val server = owner.commandServer
                    val current = runtimeOwner === owner && owner.ownsRuntimeSession(session) &&
                        owner.serviceCommandGeneration.get() == generation &&
                        owner.activeStartupProfileDigest == profileDigest && owner.activeStartupCommitted && ownsConnect()
                    // Renewal or background restrictions can make the saved
                    // bytes obsolete without a later UI callback. Persist reuse
                    // invalidation before enabling either native operation.
                    val reuseInvalidated = current && server != null && (!invalidateBefore ||
                        AndroidRuntimeProfileStore.invalidateMatchingProfile(owner, profileDigest,
                            retainFullTunnelRestart = true))
                    val revoked = if (!reuseInvalidated || server == null || !ownsConnect()) {
                        onUnconfirmed?.invoke(when {
                            !current -> AndroidFirstProviderQaFailure.OWNER_CHANGED_BEFORE_CONTROL
                            server == null -> AndroidFirstProviderQaFailure.CORE_MISSING
                            !reuseInvalidated -> AndroidFirstProviderQaFailure.REUSE_INVALIDATION_FAILED
                            else -> AndroidFirstProviderQaFailure.OWNER_CHANGED_BEFORE_CORE
                        })
                        null
                    } else try {
                        revoke(server).also {
                            if (it == null) onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.CORE_REPLY_MISSING)
                            else if (!it) onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.CORE_DECLINED)
                        }
                    } catch (error: InvocationTargetException) {
                        onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.fromCoreMessage(error.targetException?.message))
                        null
                    } catch (_: ReflectiveOperationException) {
                        onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.CORE_REFLECTION_UNAVAILABLE)
                        null
                    } catch (_: LinkageError) {
                        onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.CORE_LINKAGE_UNAVAILABLE)
                        null
                    }
                    val result = if (revoked == true && !invalidateBefore) {
                        // The live Core already tightened admission. Prevent a
                        // later tile/service restart from recreating withdrawn rules
                        // from the same staged bytes after the UI disappears.
                        if (AndroidRuntimeProfileStore.invalidateMatchingProfile(owner, profileDigest)) true else null
                    } else revoked
                    owner.mainHandler.post {
                        val currentReply = runtimeOwner === owner && owner.ownsRuntimeSession(session) &&
                            owner.serviceCommandGeneration.get() == generation &&
                            owner.activeStartupProfileDigest == profileDigest && owner.activeStartupCommitted && ownsConnect()
                        if (!currentReply) onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.OWNER_CHANGED_AFTER_CONTROL)
                        reply(if (currentReply) result else null)
                    }
                }
            } catch (_: java.util.concurrent.RejectedExecutionException) {
                onUnconfirmed?.invoke(AndroidFirstProviderQaFailure.EXECUTOR_UNAVAILABLE)
                reply(null)
            }
        }

        private const val NOTIFICATION_CHANNEL_ID = "pokrov-runtime-private-v2"
        private const val NOTIFICATION_ID = 1407
        private const val CORE_EGRESS_RETRY_DELAY_MILLIS = 250L
        private const val CORE_ENDPOINT_EGRESS_RETRY_DELAY_MILLIS = 750L
        private const val ENDPOINT_PREFLIGHT_TIMEOUT_MILLIS = 5_000
        private const val ROUTE_MODE_DEVICE = "device"
        private const val ROUTE_MODE_SELECTED_APPS = "selected_apps"
        private const val ROUTE_MODE_EXCLUDED_APPS = "excluded_apps"
        const val ACTION_START = "space.pokrov.runtime.START"
        const val ACTION_STOP = "space.pokrov.runtime.STOP"
        private const val ACTION_RETRY = "space.pokrov.runtime.RETRY"
        private const val EXTRA_RETRY_GENERATION = "extra_retry_generation"
        const val ACTION_REFRESH_NOTIFICATION = "space.pokrov.runtime.REFRESH_NOTIFICATION"
        const val EXTRA_CONFIG_PATH = "extra_config_path"
        const val EXTRA_ROUTE_MODE = "extra_route_mode"
        const val EXTRA_PROFILE_DIGEST = "extra_profile_digest"
        private const val EXTRA_CORE_MODULE_SHA256 = "extra_core_module_sha256"
        private const val EXTRA_CONNECT_BOOT_REF = "extra_connect_boot_ref"
        private const val EXTRA_CONNECT_STARTED_MS = "extra_connect_started_ms"
        private const val EXTRA_CONNECT_DEADLINE_MS = "extra_connect_deadline_ms"
        private const val EXTRA_CONNECT_REQUEST = "extra_connect_request"
        private const val EXTRA_CANCEL_CONNECT_REQUEST = "extra_cancel_connect_request"
        private const val NO_TILE_TRANSITION_GENERATION = Long.MIN_VALUE
        @Volatile
        private var tunEstablished: Boolean = false
        @Volatile
        private var currentRuntimeMessage: String? = null
        @Volatile
        private var activeTileStartGeneration: Long? = null
        @Volatile
        private var activeSelectedAppsMode: Boolean = false
        @Volatile
        private var activeDnsFailureTarget: DnsFailureTarget? = null

        private data class DnsFailureTarget(
            val service: PokrovRuntimeVpnService,
            val token: Any,
        )

        fun isTunEstablished(): Boolean = tunEstablished

        fun latestRuntimeMessage(): String? = currentRuntimeMessage

        internal fun reportDnsTransportFailure(token: Any, failureKind: String, isIpv6Query: Boolean = false) {
            val target = activeDnsFailureTarget
            if (target?.token === token) {
                target.service.scheduleDnsTransportFailure(token, failureKind, isIpv6Query)
            }
        }

        private fun registerDnsFailureTarget(
            service: PokrovRuntimeVpnService,
            token: Any,
        ) {
            activeDnsFailureTarget = DnsFailureTarget(service, token)
        }

        private fun unregisterDnsFailureTarget(
            service: PokrovRuntimeVpnService,
            token: Any,
        ) {
            if (activeDnsFailureTarget?.let { it.service === service && it.token === token } == true) {
                activeDnsFailureTarget = null
            }
        }

        private fun markServiceStarting() {
            tunEstablished = false
            currentRuntimeMessage = "POKROV готовит подключение на этом устройстве."
        }

        private fun markTunEstablished(message: String) {
            tunEstablished = true
            currentRuntimeMessage = message
        }

        private fun markServiceStopped() {
            tunEstablished = false
            currentRuntimeMessage = null
        }

        internal fun start(
            context: Context,
            configPath: String,
            routeMode: String,
            profileDigest: String,
            tileGeneration: Long? = null,
            connectRequestId: String? = null,
            expectedCoreModuleSha256: String? = null,
            deadline: AndroidConnectDeadline? = null,
        ) {
            val intent = Intent(context, PokrovRuntimeVpnService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_CONFIG_PATH, configPath)
                putExtra(EXTRA_ROUTE_MODE, routeMode)
                putExtra(EXTRA_PROFILE_DIGEST, profileDigest)
                connectRequestId?.let { putExtra(EXTRA_CONNECT_REQUEST, it) }
                expectedCoreModuleSha256?.let { putExtra(EXTRA_CORE_MODULE_SHA256, it) }
                deadline?.let {
                    putExtra(EXTRA_CONNECT_BOOT_REF, it.bootRef)
                    putExtra(EXTRA_CONNECT_STARTED_MS, it.startedElapsedMs)
                    putExtra(EXTRA_CONNECT_DEADLINE_MS, it.expiresElapsedMs)
                }
                tileGeneration?.let {
                    putExtra(PokrovQuickSettingsTileService.EXTRA_TILE_TRANSITION_GENERATION, it)
                }
            }
            ContextCompat.startForegroundService(context, intent)
        }

        fun cancelConnectRequest(context: Context, requestId: String) {
            context.startService(Intent(context, PokrovRuntimeVpnService::class.java).apply {
                action = ACTION_STOP
                putExtra(EXTRA_CANCEL_CONNECT_REQUEST, requestId)
            })
        }

        fun stop(context: Context, tileGeneration: Long? = null) {
            AndroidRuntimeProfileStore.cancelServiceRestart(context)
            val intent = Intent(context, PokrovRuntimeVpnService::class.java).apply {
                action = ACTION_STOP
                tileGeneration?.let {
                    putExtra(PokrovQuickSettingsTileService.EXTRA_TILE_TRANSITION_GENERATION, it)
                }
            }
            context.startService(intent)
        }

        fun refreshNotification(context: Context) {
            if (!isTunEstablished()) {
                return
            }
            context.startService(
                Intent(context, PokrovRuntimeVpnService::class.java).apply {
                    action = ACTION_REFRESH_NOTIFICATION
                },
            )
        }
    }

    private class SupersededRuntimeStart : IllegalStateException("Runtime start superseded.")

}
