package space.pokrov.pokrov_android_shell

/**
 * Decides whether a selected-outbound probe still owns the active TUN.
 *
 * The probe runs off the runtime executor, so it must not tear down a newer
 * connection after the service has started another generation or stopped.
 */
internal object AndroidCoreEgressFailClosedPolicy {
    // Only the explicit local opt-out is allowed to release a failed TUN.
    fun killSwitchEnabled(config: org.json.JSONObject): Boolean =
        config.optJSONObject("_meta")?.opt("kill_switch") != false

    fun retainOrdinaryTunnel(killSwitch: Boolean, lockdown: Boolean, probe: AndroidCoreEgressProbeResult) =
        killSwitch || lockdown || probe == AndroidCoreEgressProbeResult.UNAVAILABLE


    fun shouldStopRuntime(
        probeResult: AndroidCoreEgressProbeResult,
        probeGeneration: Long,
        activeGeneration: Long,
        hasActiveTun: Boolean,
    ): Boolean =
        probeResult != AndroidCoreEgressProbeResult.HEALTHY &&
            probeGeneration == activeGeneration &&
            hasActiveTun
}
