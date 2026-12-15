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
    class Attempt(val owner: String, val network: Long, val primary: AndroidRecoveryRoute,
                  val routes: List<AndroidRecoveryRoute>, val access: AndroidRecoveryAccess?) {
        var refreshed: List<AndroidRecoveryRoute>? = null
    }

    private var access: AndroidRecoveryAccess? = null
    private var nextFetch = 0L

    private var template: AndroidRecoveryRoute? = null
    private var routes = emptyList<AndroidRecoveryRoute>()
    private var attempt: Attempt? = null
    private var installedAt = 0L
    private var startedAt = 0L
    private var retryDelay = 0L

    @Synchronized fun clear() {
        template = null
        routes = emptyList()
        access = null
        nextFetch = 0L
        attempt = null
        retryDelay = 0L
    }

    @Synchronized fun install(primary: AndroidRecoveryRoute, others: List<AndroidRecoveryRoute>) {
        clear()
        installedAt = now()
        startedAt = elapsed()
        val profile = primary.profile
        if (!profile.canResumeService(profile.configDigest) || !valid(primary.untilMillis)) return
        routes = (listOf(primary) + others).filter {
            it.profile.routeMode == profile.routeMode &&
                it.profile.displayRouteMode == profile.displayRouteMode &&
                it.profile.canResumeService(it.profile.configDigest) && valid(it.untilMillis)
        }.distinctBy { it.profile.configDigest }
    }

    private fun valid(until: Long): Boolean {
        val wall = now()
        // Clock rollback cannot extend access beyond the original grant.
        return wall >= installedAt && wall < until && elapsed() - startedAt < until - installedAt
    }

    @Synchronized fun attach(owner: String, grant: AndroidRecoveryAccess): Boolean {
        if (routes.firstOrNull()?.profile?.configDigest != owner || !valid(grant.until)) return false
        access = grant
        return true
    }

    private fun available(owner: String, network: Long, includeOwner: Boolean): Attempt? {
        if (attempt != null) return null
        val primary = routes.firstOrNull { it.profile.configDigest == owner }
            ?: template?.takeIf { it.profile.configDigest == owner } ?: return null
        val cached = routes.filter {
            (includeOwner || it !== primary) && (primary === template || valid(primary.untilMillis)) && valid(it.untilMillis)
        }
        val grant = access?.takeIf { valid(it.until) }
        if (cached.isEmpty() && grant == null) return null
        return Attempt(owner, network, primary, cached, grant)
    }

    @Synchronized fun canRestart(owner: String) = available(owner, 0, includeOwner = true) != null

    // If Core failed to reload there is no active egress monitor left.
    @Synchronized fun nextRetry(owner: String, includeOwner: Boolean = false): Long? {
        val next = available(owner, 0, includeOwner) ?: return null
        retryDelay = (retryDelay * 2).coerceIn(5_000L, 60_000L)
        return if (next.routes.isEmpty()) maxOf(retryDelay, nextFetch - elapsed()) else retryDelay
    }

    @Synchronized fun resetRetry() { retryDelay = 0L }

    @Synchronized fun begin(owner: String, network: Long, includeOwner: Boolean = false): Attempt? =
        available(owner, network, includeOwner)?.also { attempt = it }

    @Synchronized fun current(check: Attempt, owner: String?, network: Long?): Boolean =
        check === attempt && owner == check.owner && network == check.network

    @Synchronized fun mayFetch(check: Attempt): Boolean = check === attempt &&
        check.access != null && check.access === access && valid(check.access.until) && elapsed() >= nextFetch

    @Synchronized fun refreshed(check: Attempt, result: AndroidRecoveryAccess.Result): List<AndroidRecoveryRoute> {
        if (!mayFetch(check)) return emptyList()
        val wait = (result as? AndroidRecoveryAccess.Result.Wait)?.seconds ?: 5L
        nextFetch = elapsed() + wait * 1000
        if (result !is AndroidRecoveryAccess.Result.Fresh) return emptyList()
        val fresh = result.routes.filter { valid(it.untilMillis) }
        if (fresh.isEmpty()) return emptyList()
        check.refreshed = fresh
        // Keep the failed owner as a template, never as an unconfirmed reserve.
        template = check.primary
        routes = fresh
        return fresh
    }

    @Synchronized fun owns(check: Attempt, route: AndroidRecoveryRoute, owner: String?,
                           network: Long?): Boolean =
        current(check, owner, network) && route in (check.refreshed ?: check.routes) &&
            valid(route.untilMillis) && (check.primary === template || valid(check.primary.untilMillis))

    @Synchronized fun finish(check: Attempt) {
        if (check === attempt) attempt = null
    }
}
