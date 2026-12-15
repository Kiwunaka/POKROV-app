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
