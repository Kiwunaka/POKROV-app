package space.pokrov.pokrov_android_shell

/** In-memory material for one proven service session. Never print the configuration. */
internal class AndroidRecoveryRoute(
    val profile: PersistedRuntimeProfile,
    val config: String,
    val untilMillis: Long,
)

internal class AndroidServiceRecovery(
    private val now: () -> Long = System::currentTimeMillis,
    private val elapsed: () -> Long = { android.os.SystemClock.elapsedRealtime() },
) {
    class Attempt(val owner: String, val network: Long, val routes: List<AndroidRecoveryRoute>)

    private var routes = emptyList<AndroidRecoveryRoute>()
    private var attempt: Attempt? = null
    private var installedAt = 0L
    private var startedAt = 0L
    private var retryDelay = 0L

    @Synchronized fun clear() {
        routes = emptyList()
        attempt = null
        retryDelay = 0L
    }

    @Synchronized fun install(primary: AndroidRecoveryRoute, others: List<AndroidRecoveryRoute>) {
        clear()
        installedAt = now()
        startedAt = elapsed()
        val profile = primary.profile
        if (!profile.canResumeService(profile.configDigest) || !valid(primary)) return
        routes = (listOf(primary) + others).filter {
            it.profile.routeMode == profile.routeMode &&
                it.profile.displayRouteMode == profile.displayRouteMode &&
                it.profile.canResumeService(it.profile.configDigest) && valid(it)
        }.distinctBy { it.profile.configDigest }
    }

    private fun valid(route: AndroidRecoveryRoute): Boolean {
        val wall = now()
        // Clock rollback cannot extend access beyond the original grant.
        return wall >= installedAt && wall < route.untilMillis &&
            elapsed() - startedAt < route.untilMillis - installedAt
    }

    // When Core failed to reload there is no active egress monitor left
    // to schedule the next attempt. The service still holds the original TUN.
    @Synchronized fun nextRetry(owner: String): Long? {
        if (attempt != null || routes.none { it.profile.configDigest == owner && valid(it) } ||
            routes.none { it.profile.configDigest != owner && valid(it) }) return null
        retryDelay = (retryDelay * 2).coerceIn(5_000L, 60_000L)
        return retryDelay
    }

    @Synchronized fun resetRetry() { retryDelay = 0L }

    @Synchronized fun begin(owner: String, network: Long): Attempt? {
        if (attempt != null || routes.none { it.profile.configDigest == owner && valid(it) }) return null
        val available = routes.filter { it.profile.configDigest != owner && valid(it) }
        if (available.isEmpty()) return null
        return Attempt(owner, network, available).also { attempt = it }
    }

    @Synchronized fun owns(check: Attempt, route: AndroidRecoveryRoute, owner: String?,
                           network: Long?): Boolean =
        check === attempt && owner == check.owner && network == check.network &&
            route in check.routes && valid(route) &&
            routes.any { it.profile.configDigest == owner && valid(it) }

    @Synchronized fun finish(check: Attempt) {
        if (check === attempt) attempt = null
    }
}
