package space.pokrov.pokrov_android_shell

/** In-memory material for one proven service session. Never print the configuration. */
internal class AndroidRecoveryRoute(
    val profile: PersistedRuntimeProfile,
    val config: String,
    val untilMillis: Long,
    val rebootTarget: String = "",
)

internal class AndroidServiceRecovery(
    private val now: () -> Long = System::currentTimeMillis,
    private val elapsed: () -> Long = { android.os.SystemClock.elapsedRealtime() },
) {
    class Attempt(val owner: String, val network: Long, val primary: AndroidRecoveryRoute,
                  val routes: List<AndroidRecoveryRoute>, val access: AndroidRecoveryAccess?) {
        var refreshed: List<AndroidRecoveryRoute>? = null
        var confirmedSwitch: AndroidRecoveryRoute? = null
    }

    private var access: AndroidRecoveryAccess? = null
    private var nextFetch = 0L
    private var nextReview = 0L
    private var prepared: AndroidRecoveryRoute? = null

    @Synchronized fun temporaryCountry(owner: String?): String? =
        access?.temporaryCountry?.takeIf { routes.any { row -> row.profile.configDigest == owner } }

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
        nextReview = 0L
        prepared = null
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
        val primary = routes.firstOrNull { it.profile.configDigest == owner }
            ?: template?.takeIf { it.profile.configDigest == owner } ?: return null
        // A route may pass its isolated probe but fail to start Core. On a
        // retained-tunnel retry, try the next route before retrying that owner.
        val failed = if (includeOwner) routes.indexOf(primary) else -1
        val ordered = if (failed in 0 until routes.lastIndex)
            routes.drop(failed + 1) + routes.take(failed + 1) else routes
        val cached = ordered.filter {
            (includeOwner || it !== primary) && (primary === template || valid(primary.untilMillis)) && valid(it.untilMillis)
        }
        val grant = access?.takeIf { valid(it.until) }
        val standby = prepared?.takeIf { it.profile.configDigest != owner && valid(it.untilMillis) }
        val choices = if (standby == null) cached else (listOf(standby) + cached).distinctBy { it.profile.configDigest }
        if (choices.isEmpty() && grant == null) return null
        return Attempt(owner, network, primary, choices, grant)
    }

    // A review may still own the probe slot when egress fails. Its completion
    // hands off to recovery, so keep the service alive if a route is available.
    @Synchronized fun canRestart(owner: String) = available(owner, 0, includeOwner = true) != null

    // If Core failed to reload there is no active egress monitor left.
    @Synchronized fun nextRetry(owner: String, includeOwner: Boolean = false): Long? {
        if (attempt != null) return null
        val next = available(owner, 0, includeOwner) ?: return null
        retryDelay = (retryDelay * 2).coerceIn(5_000L, 60_000L)
        return if (next.routes.isEmpty()) maxOf(retryDelay, nextFetch - elapsed()) else retryDelay
    }

    @Synchronized fun resetRetry() { retryDelay = 0L }

    @Synchronized fun begin(owner: String, network: Long, includeOwner: Boolean = false): Attempt? {
        if (attempt != null) return null
        return available(owner, network, includeOwner)?.also { attempt = it }
    }

    @Synchronized fun beginReview(owner: String, network: Long): Attempt? {
        if (attempt != null || elapsed() < nextReview || elapsed() < nextFetch) return null
        val check = available(owner, network, includeOwner = false) ?: return null
        if (check.access == null || check.primary.profile.displayNodeCode.isBlank()) return null
        nextReview = elapsed() + 60_000L
        attempt = check
        return check
    }

    @Synchronized fun review(check: Attempt, result: AndroidRecoveryAccess.Result): List<AndroidRecoveryRoute> {
        if (!mayFetch(check)) return emptyList()
        check.confirmedSwitch = null
        check.refreshed = null
        val fresh = result as? AndroidRecoveryAccess.Result.Fresh
        if (result === AndroidRecoveryAccess.Result.Stable || fresh?.routes?.any { it.rebootTarget.isNotEmpty() } == true)
            prepared = null
        val wait = when (result) {
            AndroidRecoveryAccess.Result.Stable -> 300L
            is AndroidRecoveryAccess.Result.Wait -> result.seconds.coerceAtLeast(30L)
            else -> fresh?.switchAfter?.coerceIn(30L, 300L) ?: 60L
        }
        val now = elapsed()
        nextReview = now + wait * 1000
        // Continuity and recovery share the device's profile-read limit.
        if (result is AndroidRecoveryAccess.Result.Wait && result.rateLimited)
            nextFetch = now + result.seconds * 1000
        if (fresh?.switchAfter == null) return emptyList()
        return fresh.routes.filter { valid(it.untilMillis) &&
            it.profile.displayNodeCode != check.primary.profile.displayNodeCode }.also { check.refreshed = it }
    }

    @Synchronized fun rememberProbe(check: Attempt, winner: AndroidRecoveryRoute) {
        if (winner.rebootTarget.isEmpty() && attempt === check &&
            check.refreshed?.contains(winner) == true && valid(winner.untilMillis)) prepared = winner
    }

    @Synchronized fun confirmReview(check: Attempt, probed: AndroidRecoveryRoute,
                                    result: AndroidRecoveryAccess.Result): AndroidRecoveryRoute? {
        if (check.refreshed?.contains(probed) != true || !valid(probed.untilMillis)) return null
        val current = review(check, result)
        if ((result as? AndroidRecoveryAccess.Result.Fresh)?.switchAfter != 0L) return null
        val winner = current.firstOrNull { it.profile.configDigest == probed.profile.configDigest &&
            it.rebootTarget == probed.rebootTarget && it.profile.displayNodeCode == probed.profile.displayNodeCode } ?: return null
        check.confirmedSwitch = winner
        return winner
    }

    @Synchronized fun canActivate(check: Attempt, winner: AndroidRecoveryRoute): Boolean =
        mayFetch(check) && check.confirmedSwitch === winner && valid(winner.untilMillis)

    @Synchronized fun activate(check: Attempt, winner: AndroidRecoveryRoute): Boolean {
        if (!canActivate(check, winner)) return false
        template = check.primary
        routes = check.refreshed.orEmpty().filter { it.rebootTarget == winner.rebootTarget }
        if (winner.rebootTarget.isNotEmpty()) {
            access = check.access!!.forTemporaryCountry(winner.rebootTarget)
        }
        prepared = null
        return true
    }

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
        prepared = null
        routes = fresh
        return fresh
    }

    @Synchronized fun owns(check: Attempt, route: AndroidRecoveryRoute, owner: String?,
                           network: Long?): Boolean =
        current(check, owner, network) && route in (check.refreshed ?: check.routes) &&
            valid(route.untilMillis) && (check.refreshed != null || route === prepared || check.primary === template || valid(check.primary.untilMillis))

    @Synchronized fun finish(check: Attempt, activeDigest: String? = null) {
        if (check !== attempt) return
        val standby = prepared
        // A failure can promote a preflighted exit before its scheduled move.
        // Keep the new owner for later reviews and retries, even if Core failed to reload.
        if (standby != null && standby in check.routes && activeDigest == standby.profile.configDigest) {
            val reserves = routes.filter { it.profile.configDigest != activeDigest && valid(it.untilMillis) }
                .sortedBy { it === check.primary }
            routes = listOf(standby) + reserves.take(4)
            prepared = null
        }
        attempt = null
    }
}
