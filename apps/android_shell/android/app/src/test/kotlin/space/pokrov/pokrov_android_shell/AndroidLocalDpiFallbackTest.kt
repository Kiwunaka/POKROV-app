package space.pokrov.pokrov_android_shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidLocalDpiFallbackTest {
    @Test fun finalObservationReadsOnlyCapturedHoldersAfterWithdrawal() {
        val events = mutableListOf<String>()
        var currentId = "first-holder"
        val holders = AndroidLocalDpiHolders(
            current = { true }, read = { currentId }, admit = { true },
            withdraw = { events.add("withdraw:$it") },
            readObservation = {
                events.add("observe:$it")
                throw IllegalStateException("synthetic unavailable observation")
            },
            onFailure = {},
        )
        assertTrue(holders.capture(mapOf("youtube" to "local-dpi")))
        currentId = "replacement-holder"

        assertEquals("Локальный DPI: наблюдение недоступно", holders.finalObservation()?.summary())
        assertEquals(listOf("withdraw:first-holder", "observe:first-holder"), events)
    }

    @Test fun journalKeepsLocalDpiTotalsAndOnlyKnownReasons() {
        val observation = AndroidLocalDpiObservation(
            AndroidLocalDpiObservationStats(0, 0, 1, 1, 3, 5, 2),
            failureReasons = listOf("early_read", "private endpoint"),
            earlyReadCauses = listOf("remote_closed", "private peer data"),
        )
        val diagnostic = AndroidLocalDpiDiagnostic.sessionEnd(observation)
        val record = AndroidOperationalRecord("2026-10-26T04:56:49.000Z", 1,
            AndroidOperationalEvent.LOCAL_DPI, diagnostic.outcome, generation = 1, localDpi = diagnostic).toJsonLine()
        assertTrue(record.contains("\"local_handoffs\":3,\"vpn_handoffs\":5,\"quic_rejected\":2"))
        assertTrue(record.contains("\"failure_reasons\":[\"early_read\"],\"early_read_causes\":[\"remote_closed\"]"))
        assertFalse(record.contains("private"))
        assertEquals(AndroidFirstProviderQaFailure.SMART_ACCESS_RUNTIME_CONTROL_EXPIRED,
            AndroidFirstProviderQaFailure.fromCoreMessage("smart_access_runtime_control_expired"))
        assertEquals(AndroidFirstProviderQaFailure.CORE_EXCEPTION,
            AndroidFirstProviderQaFailure.fromCoreMessage("smart_access_runtime_control_expired: private peer data"))
    }

    @Test fun smartSafeRequiresSupportedServicesAndProtectedFinal() {
        val direct = LocalDpiVpnOutbound("direct", "direct")
        val vpn = LocalDpiVpnOutbound("vpn", "vless", tlsSecure = true)
        val outbounds = listOf(direct, vpn)
        assertTrue(localDpiModeAllows("smart_safe", setOf("youtube"), "vpn", outbounds))
        assertTrue(localDpiModeAllows("smart_safe", setOf("discord", "instagram", "threads"), "vpn", outbounds))
        assertFalse(localDpiModeAllows("smart_safe", emptySet(), "vpn", outbounds))
        assertFalse(localDpiModeAllows("smart_safe", setOf("youtube", "other"), "vpn", outbounds))
        assertFalse(localDpiModeAllows("smart_safe", setOf("youtube"), "direct", outbounds))
        assertFalse(localDpiModeAllows("smart_safe", setOf("youtube"), "vpn", listOf(vpn.copy(tlsSecure = false))))
        val reasons = mutableListOf<String>()
        assertFalse(localDpiModeAllows("smart_safe", setOf("youtube"), "vpn",
            listOf(vpn.copy(type = "naive"))) { reasons.add(it) })
        assertEquals(listOf("fallback=type_naive"), reasons)
        assertTrue(localDpiModeAllows("selective", setOf("other"), "direct", outbounds))
        assertFalse(localDpiModeAllows("selective", setOf("other"), "vpn", outbounds))
        assertTrue(localDpiModeAllows("full", setOf("youtube", "discord"), "vpn", outbounds))
        assertFalse(localDpiModeAllows("full", setOf("youtube", "instagram"), "vpn", outbounds))
        assertFalse(localDpiModeAllows("full", setOf("youtube"), "direct", outbounds))
    }

    @Test fun atsFallbackKeepsLeaseAndRequiresDirectUpstream() {
        val lease = LocalDpiVpnOutbound("pokrov-ats", "pokrov-ats-lease",
            upstreamTag = "pokrov-ats-upstream")
        val upstream = LocalDpiVpnOutbound("pokrov-ats-upstream", "vless", tlsSecure = true)
        assertEquals("pokrov-ats", localDpiVpnFallback(listOf(lease, upstream), "pokrov-ats"))
        assertNull(localDpiVpnFallback(listOf(lease, upstream.copy(detour = "bridge")), "pokrov-ats"))
    }

    @Test fun fallbackFailureReportsOnlyClosedReason() {
        val lease = LocalDpiVpnOutbound("lease", "pokrov-ats-lease", upstreamTag = "upstream")
        val upstream = LocalDpiVpnOutbound("upstream", "vless", detour = "direct", tlsSecure = true)
        val direct = LocalDpiVpnOutbound("direct", "direct")
        fun check(outbounds: List<LocalDpiVpnOutbound>, expected: String) {
            val reasons = mutableListOf<String>()
            assertNull(localDpiVpnFallback(outbounds, "lease") { reasons.add(it) })
            assertEquals(listOf(expected), reasons)
        }
        check(listOf(lease, upstream, direct), "fallback=detour_direct")
        check(listOf(lease), "fallback=lease_target_missing")
        check(listOf(lease, upstream.copy(type = "direct", detour = "")), "fallback=type_direct")
        check(listOf(lease, upstream.copy(type = "selector", detour = "", children = listOf("lease"))),
            "fallback=cycle")
    }

    @Test fun verifiedBridgeRetainsSelectorAndLeaseFallback() {
        val secureTls = localDpiSecureTls(true, false)
        val direct = LocalDpiVpnOutbound("vpn", "vless", tlsSecure = secureTls)
        val bridged = LocalDpiVpnOutbound("vpn-bridge", "vless", detour = "bridge", tlsSecure = secureTls)
        val bridge = LocalDpiVpnOutbound("bridge", "vless", tlsSecure = localDpiSecureTls(true, null))
        val selector = LocalDpiVpnOutbound("selector", "selector", children = listOf("vpn", "vpn-bridge"))
        val lease = LocalDpiVpnOutbound("lease", "pokrov-ats-lease", upstreamTag = "vpn-bridge")
        fun graph(leaf: LocalDpiVpnOutbound = bridged, carrier: LocalDpiVpnOutbound = bridge) =
            listOf(selector, direct, leaf, carrier, lease)

        assertEquals("selector", localDpiVpnFallback(graph(), "selector"))
        assertEquals("lease", localDpiVpnFallback(graph(), "lease"))
        assertNull(localDpiVpnFallback(graph(leaf = bridged.copy(tlsSecure = localDpiSecureTls(null, null))), "selector"))
        assertNull(localDpiVpnFallback(graph(carrier = bridge.copy(tlsSecure = localDpiSecureTls(true, true))), "lease"))
        assertNull(localDpiVpnFallback(graph(carrier = bridge.copy(type = "direct")), "selector"))
        assertNull(localDpiVpnFallback(graph(carrier = bridge.copy(detour = "vpn-bridge")), "lease"))
    }
}
