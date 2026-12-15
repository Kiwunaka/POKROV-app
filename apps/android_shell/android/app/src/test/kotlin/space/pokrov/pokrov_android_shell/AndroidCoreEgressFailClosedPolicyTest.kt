package space.pokrov.pokrov_android_shell

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidCoreEgressFailClosedPolicyTest {
    @Test
    fun onlyExplicitOptOutAllowsDirectTrafficAfterFailure() {
        val policy = AndroidCoreEgressFailClosedPolicy
        val config = org.json.JSONObject()
        assertTrue(policy.killSwitchEnabled(config))
        val meta = org.json.JSONObject().put("kill_switch", "false")
        config.put("_meta", meta)
        assertTrue(policy.killSwitchEnabled(config))
        meta.put("kill_switch", false)
        assertFalse(policy.killSwitchEnabled(config))
        val failed = AndroidCoreEgressProbeResult.CONNECT_FAILED
        assertTrue(policy.retainOrdinaryTunnel(true, false, failed))
        assertTrue(policy.retainOrdinaryTunnel(false, true, failed))
        assertFalse(policy.retainOrdinaryTunnel(false, false, failed))
        assertTrue(policy.retainOrdinaryTunnel(false, false, AndroidCoreEgressProbeResult.UNAVAILABLE))
    }

    @Test
    fun healthyProbe_keepsRuntimeRunning() {
        assertFalse(
            AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = AndroidCoreEgressProbeResult.HEALTHY,
                probeGeneration = 7L,
                activeGeneration = 7L,
                hasActiveTun = true,
            ),
        )
    }

    @Test
    fun confirmedFailedProbe_stopsActiveRuntime() {
        assertTrue(
            AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = AndroidCoreEgressProbeResult.FAILED,
                probeGeneration = 7L,
                activeGeneration = 7L,
                hasActiveTun = true,
            ),
        )
    }

    @Test
    fun unavailableChannel_stopsActiveRuntime() {
        assertTrue(
            AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = AndroidCoreEgressProbeResult.UNAVAILABLE,
                probeGeneration = 7L,
                activeGeneration = 7L,
                hasActiveTun = true,
            ),
        )
    }

    @Test
    fun staleFailedProbe_cannotStopNewRuntime() {
        assertFalse(
            AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = AndroidCoreEgressProbeResult.FAILED,
                probeGeneration = 7L,
                activeGeneration = 8L,
                hasActiveTun = true,
            ),
        )
    }

    @Test
    fun failedProbe_afterStopRace_cannotStopAgain() {
        assertFalse(
            AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(
                probeResult = AndroidCoreEgressProbeResult.TIMED_OUT,
                probeGeneration = 7L,
                activeGeneration = 7L,
                hasActiveTun = false,
            ),
        )
    }
}
