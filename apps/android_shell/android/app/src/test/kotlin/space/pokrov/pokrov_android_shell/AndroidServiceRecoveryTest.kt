package space.pokrov.pokrov_android_shell

import org.junit.Assert.*
import org.junit.Test

class AndroidServiceRecoveryTest {
    private var now = 100L
    private var elapsed = 0L
    private val pool = AndroidServiceRecovery({ now }, { elapsed })
    private fun route(id: Char, until: Long = 500, mode: String = "device", bound: Boolean = false) =
        AndroidRecoveryRoute(PersistedRuntimeProfile(configPath = "/test/runtime", configDigest = id.toString().repeat(64),
            routeMode = mode, displayRouteMode = "fullTunnel", lanScopeVersion = 1, requiresBoundConnect = bound,
            recoveryUntil = until), "test-$id", until)

    @Test
    fun onlyOneAttemptCanReplaceTheFailedOwnerAndStopWins() {
        val primary = route('a')
        val reserve = route('b')
        pool.install(primary, listOf(route('c', mode = "selected_apps"), route('d', bound = true),
            reserve, route('e', until = now), reserve))
        val current = primary.profile.configDigest
        val attempt = checkNotNull(pool.begin(current, 1))
        assertEquals(listOf(reserve), attempt.routes)
        assertNull(pool.begin(current, 1))
        assertNull(pool.nextRetry(current))
        assertFalse(pool.owns(attempt, reserve, current, 2))
        assertFalse(pool.owns(attempt, reserve, reserve.profile.configDigest, 1))
        assertTrue(pool.owns(attempt, reserve, current, 1))
        pool.finish(attempt)
        assertEquals(5_000L, pool.nextRetry(current))
        assertEquals(10_000L, pool.nextRetry(current))
        val next = checkNotNull(pool.begin(reserve.profile.configDigest, 2))
        assertEquals(listOf(primary), next.routes)
        pool.clear()
        assertNull(pool.nextRetry(current))
        assertFalse(pool.owns(next, primary, reserve.profile.configDigest, 2))
        assertNull(pool.begin(current, 1))
    }

    @Test
    fun failedCoreReloadAdvancesThroughRefreshedRoutesWhileApiIsUnavailable() {
        val owner = route('a').profile.configDigest
        val fresh = listOf(route('b'), route('c'), route('d'))
        pool.install(route('a'), emptyList())
        assertTrue(pool.attach(owner, recoveryGrant(90_000)))
        val first = checkNotNull(pool.begin(owner, 1))
        assertEquals(fresh, pool.refreshed(first, AndroidRecoveryAccess.Result.Fresh(fresh)))
        pool.finish(first, fresh.first().profile.configDigest)
        // A successful network probe can still be followed by a failed Core reload.
        for (index in fresh.indices) {
            val failed = fresh[index].profile.configDigest
            val retry = checkNotNull(pool.begin(failed, 1, includeOwner = true))
            val next = fresh[(index + 1) % fresh.size]
            assertFalse(pool.mayFetch(retry))
            assertSame(next, retry.routes.first())
            assertSame(fresh[index], retry.routes.last())
            assertTrue(pool.owns(retry, next, failed, 1))
            pool.finish(retry, next.profile.configDigest)
        }
    }

    @Test
    fun onlyFreshAuthorizationCanReplaceAnExpiredSingleRoute() {
        val primary = route('a', until = 110)
        val owner = primary.profile.configDigest
        pool.install(primary, emptyList())
        assertNull(pool.begin(owner, 1))
        val restart = checkNotNull(pool.begin(owner, 1, includeOwner = true))
        assertEquals(listOf(primary), restart.routes)
        pool.finish(restart)
        val access = recoveryGrant(90_000)
        assertFalse(pool.attach("other", access))
        assertTrue(pool.attach(owner, access))
        now = 111
        val first = checkNotNull(pool.begin(owner, 1))
        assertTrue(first.routes.isEmpty())
        assertTrue(pool.mayFetch(first))
        pool.refreshed(first, AndroidRecoveryAccess.Result.Wait(19))
        pool.finish(first)
        assertEquals(19_000L, pool.nextRetry(owner))
        val retry = checkNotNull(pool.begin(owner, 2))
        assertFalse(pool.mayFetch(retry))
        elapsed = 19_000
        val updated = route('b', until = 20_000)
        val fresh = AndroidRecoveryAccess.Result.Fresh(listOf(updated))
        assertTrue(pool.refreshed(first, fresh).isEmpty())
        assertEquals(listOf(updated), pool.refreshed(retry, fresh))
        assertTrue(pool.owns(retry, updated, owner, 2))
        assertFalse(pool.owns(retry, primary, owner, 2))
        pool.finish(retry)
        val next = checkNotNull(pool.begin(updated.profile.configDigest, 2))
        assertTrue(next.routes.isEmpty())
        pool.clear()
        assertNull(pool.begin(updated.profile.configDigest, 2))
    }

    private fun exit(id: Char): AndroidRecoveryRoute {
        val row = route(id, until = 1_000_000L)
        return AndroidRecoveryRoute(row.profile.copy(displayNodeCode = "de-$id"), row.config, row.untilMillis)
    }

    @Test
    fun outageDuringReviewKeepsServiceEligibleWithoutRacingItsProbe() {
        val primary = exit('a')
        val reserve = exit('b')
        val owner = primary.profile.configDigest
        pool.install(primary, listOf(reserve))
        assertTrue(pool.attach(owner, recoveryGrant(2_000_000L)))
        val review = checkNotNull(pool.beginReview(owner, 1))
        assertTrue(pool.canRestart(owner))
        assertFalse(pool.canRestart("other"))
        assertNull(pool.begin(owner, 2, includeOwner = true))
        assertNull(pool.nextRetry(owner, includeOwner = true))
        elapsed = 60_000
        assertNull(pool.beginReview(owner, 2))
        pool.finish(review)
        val retry = checkNotNull(pool.begin(owner, 2, includeOwner = true))
        assertSame(reserve, retry.routes.first())
        assertFalse(pool.current(review, owner, 1))
        pool.clear()
        assertFalse(pool.canRestart(owner))
    }

    @Test
    fun preparedExitCanRecoverAgainIfTheOwnerFailsBeforeTheScheduledMove() {
        val primary = exit('a')
        val standby = exit('b')
        val direct = exit('c')
        val owner = primary.profile.configDigest
        pool.install(primary, listOf(direct))
        assertTrue(pool.attach(owner, recoveryGrant(2_000_000L)))
        val review = checkNotNull(pool.beginReview(owner, 1))
        pool.review(review, AndroidRecoveryAccess.Result.Fresh(listOf(standby), 90L))
        pool.rememberProbe(review, standby)
        pool.finish(review)
        val fail = checkNotNull(pool.begin(owner, 1))
        assertSame(standby, fail.routes.first())
        assertTrue(pool.owns(fail, standby, owner, 1))
        val next = standby.profile.configDigest
        pool.finish(fail, next)
        assertTrue(pool.canRestart(next))
        val second = checkNotNull(pool.begin(next, 2))
        assertTrue(direct in second.routes)
        assertFalse(standby in second.routes)
        pool.finish(second)
        elapsed = 90_000
        assertSame(standby, pool.beginReview(next, 2)?.primary)
    }

    @Test
    fun reviewPreparesWithoutTakingOwnershipAndCanBeCancelled() {
        val original = exit('a')
        val next = exit('b')
        val owner = original.profile.configDigest
        pool.install(original, emptyList())
        assertNull(pool.beginReview(owner, 1))
        assertTrue(pool.attach(owner, recoveryGrant(2_000_000L)))
        val prepare = checkNotNull(pool.beginReview(owner, 1))
        val fresh = AndroidRecoveryAccess.Result.Fresh(listOf(original, next), 90L)
        assertEquals(listOf(next), pool.review(prepare, fresh))
        pool.rememberProbe(prepare, next)
        pool.finish(prepare)
        assertNull(pool.beginReview(owner, 1))
        val fail = checkNotNull(pool.begin(owner, 1))
        assertEquals(listOf(next), fail.routes)
        pool.finish(fail)
        elapsed = 90_000
        val recheck = checkNotNull(pool.beginReview(owner, 1))
        pool.review(recheck, AndroidRecoveryAccess.Result.Stable)
        pool.finish(recheck)
        val cleared = checkNotNull(pool.begin(owner, 1))
        assertTrue(cleared.routes.isEmpty())
        pool.finish(cleared)
        elapsed += 300_000
        val ready = checkNotNull(pool.beginReview(owner, 1))
        pool.review(ready, AndroidRecoveryAccess.Result.Fresh(listOf(next), 0L))
        assertFalse(pool.owns(ready, next, owner, 2))
        assertFalse(pool.activate(ready, next))
        assertNull(pool.confirmReview(ready, next, AndroidRecoveryAccess.Result.Stable))
        assertFalse(pool.activate(ready, next))
        val due = AndroidRecoveryAccess.Result.Fresh(listOf(next), 0L)
        pool.review(ready, due)
        assertSame(next, pool.confirmReview(ready, next, due))
        assertTrue(pool.activate(ready, next))
        pool.finish(ready)
        assertNotNull(pool.begin(next.profile.configDigest, 1))
        pool.clear()
        assertFalse(pool.activate(ready, next))
    }

    @Test
    fun staleProofCannotActivateAfterRefreshOrElapsedDeadline() {
        val original = route('a')
        val current = original.profile.configDigest
        val alternate = route('b', until = 200)
        pool.install(original, listOf(alternate))
        val stale = checkNotNull(pool.begin(current, 1))
        pool.install(original, listOf(alternate))
        val fresh = checkNotNull(pool.begin(current, 1))
        assertFalse(pool.owns(stale, alternate, current, 1))
        pool.finish(stale)
        assertTrue(pool.owns(fresh, alternate, current, 1))
        elapsed = 100L
        assertFalse(pool.owns(fresh, alternate, current, 1))
        pool.finish(fresh)
        assertNull(pool.begin(current, 1))
        pool.install(original, listOf(alternate))
        now = 99L
        assertNull(pool.begin(current, 1))
    }
}
