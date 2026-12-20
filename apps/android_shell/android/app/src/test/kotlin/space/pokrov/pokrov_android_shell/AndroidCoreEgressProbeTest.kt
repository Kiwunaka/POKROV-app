package space.pokrov.pokrov_android_shell

import org.junit.Assert.assertFalse
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import space.pokrov.core.libbox.RuntimeProbeCancellation

class AndroidCoreEgressProbeTest {
    class ReachableCore(var reachable: Boolean = true) {
        var lastTag: String? = null
        fun probeSelectedOutbound(tag: String): Boolean {
            lastTag = tag
            return reachable
        }
    }

    @Test
    fun healthyConnectionRechecksActualCoreAndRetainsTunOnBlackhole() {
        val core = ReachableCore()
        val target = AndroidCoreEgressProbeTarget("proxy", AndroidCoreEgressProbeTargetKind.GROUP)
        var now = 0L
        val started = mutableListOf<Pair<Long, Boolean>>()
        val published = mutableListOf<Pair<AndroidCoreEgressProbeResult, Boolean>>()
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true }, canRepeat = { true },
            clockMillis = { now },
            scheduleCheck = { delay, _ -> assertEquals(5_000L, delay) },
            startProbe = { token, periodic -> started.add(token to periodic) },
            publish = { result, retainTun -> published.add(result to retainTun) },
        )
        monitor.start()
        monitor.start()
        assertEquals("An unfinished probe cannot overlap", 1, started.size)
        monitor.complete(started.single().first, AndroidCoreEgressProbe.resultFromCore(core, target))
        monitor.onTraffic(0, 0)
        now = 59_000L
        monitor.onTraffic(1, 1)
        assertEquals("Traffic before one minute must not trigger a probe", 1, started.size)
        now = 60_000L
        monitor.onTraffic(2, 2)

        core.reachable = false
        assertEquals(2, started.size)
        assertTrue(started.last().second)
        monitor.complete(started.last().first, AndroidCoreEgressProbe.resultFromCore(core, target))
        assertEquals(listOf(AndroidCoreEgressProbeResult.HEALTHY to false,
            AndroidCoreEgressProbeResult.FAILED to true), published)
        now = 64_000L
        monitor.onTraffic(3, 3)
        assertEquals(2, started.size)
        now = 65_000L
        monitor.onTraffic(4, 4)
        assertEquals("A failed active check can retry when traffic continues", 3, started.size)
    }

    class BoundedCore(private val expectedTag: String = "proxy") {
        var calls = 0
        var timeout = false
        var simulatedLatencyMs = 0
        var lastTimeoutMs = 0
        fun probeRuntimeEgress(tag: String, timeoutMs: Int, cancellation: RuntimeProbeCancellation): Boolean {
            assertEquals(expectedTag, tag)
            calls++
            lastTimeoutMs = timeoutMs
            if (timeout || simulatedLatencyMs > timeoutMs) throw Exception("context deadline exceeded")
            if (cancellation.isCancelled()) throw Exception("context canceled")
            return true
        }
    }

    @Test
    fun periodicGroupAndEndpointUseBoundedCoreWithoutStartupFallback() {
        val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
        val cancellation = object : RuntimeProbeCancellation {
            override fun isCancelled(): Boolean = cancelled.get()
        }
        for (kind in AndroidCoreEgressProbeTargetKind.values()) {
            val core = BoundedCore()
            val target = AndroidCoreEgressProbeTarget("proxy", kind, captureSafeFailureCategory = true)
            assertEquals(AndroidCoreEgressProbeResult.HEALTHY,
                AndroidCoreEgressProbe.probe(target, core, cancellation))
            assertEquals(3_000, core.lastTimeoutMs)
            cancelled.set(true)
            assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE,
                AndroidCoreEgressProbe.probe(target, core, cancellation))
            cancelled.set(false)
            core.timeout = true
            assertEquals(AndroidCoreEgressProbeResult.TIMED_OUT,
                AndroidCoreEgressProbe.probe(target, core, cancellation))
            assertEquals(3, core.calls)
        }
        assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE,
            AndroidCoreEgressProbe.probe(
                AndroidCoreEgressProbeTarget("proxy", AndroidCoreEgressProbeTargetKind.GROUP),
                ReachableCore(), cancellation))
        assertEquals("core_egress_timeout", AndroidCoreEgressProbeResult.TIMED_OUT.failureKind(periodic = true))
        assertEquals("core_egress_probe_unavailable", AndroidCoreEgressProbeResult.TIMED_OUT.failureKind())
    }

    @Test
    fun dnsCarrierGetsOneLongStartupProbeAndKeepsItsPeriodicBudget() {
        val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
        val cancellation = object : RuntimeProbeCancellation {
            override fun isCancelled(): Boolean = cancelled.get()
        }
        val core = BoundedCore("root").apply { simulatedLatencyMs = 4_000 }
        val defaultTarget = AndroidCoreEgressProbeTarget("root", AndroidCoreEgressProbeTargetKind.GROUP)
        assertEquals(55_000L, defaultTarget.startupWatchdogMillis)
        assertTrue(AndroidCoreEgressRetryPolicy.shouldRetry(defaultTarget, AndroidCoreEgressProbeResult.UNAVAILABLE, 1))
        assertEquals(AndroidCoreEgressProbeResult.TIMED_OUT, AndroidCoreEgressProbe.probe(defaultTarget, core, cancellation))
        assertEquals(3_000, core.lastTimeoutMs)

        val members = mapOf("root" to listOf("proxy"))
        for (carrier in listOf("dnstt", "slipstream")) {
            val types = mapOf("root" to "selector", "proxy" to "vless", "dns-tunnel" to carrier)
            val detours = mapOf("proxy" to "dns-tunnel")
            assertEquals(carrier, AndroidCoreEgressProbe.vlessCarrierType("root", types, detours, members))
            val graph = types.values + listOf("direct", "block", "dns")
            assertTrue(AndroidCoreEgressProbe.isDnsUplinkGraph(graph, 0))
            assertFalse(AndroidCoreEgressProbe.isDnsUplinkGraph(graph + "pokrov-smart-access", 0))
            assertFalse(AndroidCoreEgressProbe.isDnsUplinkGraph(graph, 1))
            val target = defaultTarget.copy(usesDnsCarrier = true)
            assertEquals(65_000L, target.startupWatchdogMillis)
            assertFalse(AndroidCoreEgressRetryPolicy.shouldRetry(target, AndroidCoreEgressProbeResult.UNAVAILABLE, 1))
            assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.probe(target, core, cancellation))
            assertEquals(15_000, core.lastTimeoutMs)
            core.timeout = true
            assertEquals(AndroidCoreEgressProbeResult.TIMED_OUT, AndroidCoreEgressProbe.probe(target, core, cancellation))
            core.timeout = false
            cancelled.set(true)
            assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE, AndroidCoreEgressProbe.probe(target, core, cancellation))
            cancelled.set(false)
            assertNull(AndroidCoreEgressProbe.vlessCarrierType("root", types, emptyMap(), members))
            assertNull(AndroidCoreEgressProbe.vlessCarrierType("root", types, detours,
                mapOf("root" to listOf("proxy", "other"))))
        }
    }

    @Test
    fun establishedGroupConfirmsASlowProbeBeforePublishingTimeout() {
        val core = BoundedCore().apply { simulatedLatencyMs = 6_200 }
        val target = AndroidCoreEgressProbeTarget("proxy", AndroidCoreEgressProbeTargetKind.GROUP)
        val cancellation = object : RuntimeProbeCancellation {
            override fun isCancelled(): Boolean = false
        }
        var now = 0L
        var token = 0L
        val results = mutableListOf<AndroidCoreEgressProbeResult>()
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true },
            canRepeat = { true },
            confirmPeriodicTimeout = true,
            clockMillis = { now },
            scheduleCheck = { delay, _ -> assertEquals(5_000L, delay) },
            startProbe = { id, _ -> token = id },
            publish = { result, _ -> results += result },
        )
        fun finishPeriodicProbe() {
            val current = token
            val budget = if (monitor.isConfirmingTimeout(current)) {
                AndroidCoreEgressProbe.PERIODIC_CONFIRMATION_TIMEOUT_MILLIS
            } else target.periodicTimeoutMillis
            monitor.complete(current, AndroidCoreEgressProbe.probe(target, core, cancellation, budget))
        }

        monitor.start()
        monitor.complete(token, AndroidCoreEgressProbeResult.HEALTHY)
        now = 5_000L
        monitor.onSuspectedFailure()
        finishPeriodicProbe()
        assertEquals(listOf(AndroidCoreEgressProbeResult.HEALTHY), results)
        assertTrue(monitor.isConfirmingTimeout(token))
        finishPeriodicProbe()
        assertEquals(listOf(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbeResult.HEALTHY), results)

        core.simulatedLatencyMs = 8_000
        now = 20_000L
        monitor.onSuspectedFailure()
        finishPeriodicProbe()
        finishPeriodicProbe()
        assertEquals(AndroidCoreEgressProbeResult.TIMED_OUT, results.last())
        assertEquals(4, core.calls)
    }

    @Test
    fun slowTcpCarriersAllowObservedLatencyAtStartupAndDuringPeriodicChecks() {
        for (carrier in listOf("vk", "psiphon")) {
            val types = mapOf("root" to "selector", "proxy" to "vless", "carrier" to carrier)
            assertEquals(carrier, AndroidCoreEgressProbe.vlessCarrierType("root", types,
                mapOf("proxy" to "carrier"), mapOf("root" to listOf("proxy"))))
            val target = AndroidCoreEgressProbeTarget("root", AndroidCoreEgressProbeTargetKind.GROUP,
                usesVkCarrier = carrier == "vk", usesPsiphonCarrier = carrier == "psiphon")
            assertEquals(65_000L, target.startupWatchdogMillis)
            assertFalse(target.bindsDnsUplink)
            assertFalse(AndroidCoreEgressRetryPolicy.shouldRetry(target, AndroidCoreEgressProbeResult.UNAVAILABLE, 1))
            val startupCore = ReachableCore()
            assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.probe(target, startupCore))
            assertEquals("root", startupCore.lastTag)
            val core = BoundedCore("root").apply { simulatedLatencyMs = 12_000 }
            val cancellation = object : RuntimeProbeCancellation {
                override fun isCancelled(): Boolean = false
            }
            assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.probe(target, core, cancellation))
            assertEquals(15_000, core.lastTimeoutMs)
        }
    }

    @Test
    fun cancelledOrReplacedMonitorCannotPublishOrScheduleLateCoreResult() {
        var current = true
        var now = 0L
        var token = 0L
        var probes = 0
        var publications = 0
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { current }, canRepeat = { true },
            clockMillis = { now },
            scheduleCheck = { _, _ -> error("Unexpected recheck") },
            startProbe = { id, _ -> token = id; probes++ },
            publish = { _, _ -> publications++ },
        )
        monitor.start()
        monitor.complete(token, AndroidCoreEgressProbeResult.HEALTHY)
        monitor.onTraffic(0, 0)
        now = 60_000L
        monitor.onTraffic(1, 0)
        assertEquals(2, probes)
        current = false // A new profile owns the generation before old Core returns.
        monitor.complete(token, AndroidCoreEgressProbeResult.FAILED)
        assertEquals(1, publications)
        monitor.cancel()
        current = true
        now = 120_000L
        monitor.onTraffic(2, 0)
        monitor.complete(token, AndroidCoreEgressProbeResult.HEALTHY)
        assertEquals(2, probes)
        assertEquals(1, publications)
    }

    @Test
    fun failedProbeRetriesWithoutTrafficAndWaitsForPhysicalNetwork() {
        var now = 0L
        var network: Long? = 1L
        val started = mutableListOf<Long>()
        val timers = mutableListOf<Pair<Long, () -> Unit>>()
        val published = mutableListOf<AndroidCoreEgressProbeResult>()
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true }, canRepeat = { true }, clockMillis = { now },
            networkGeneration = { network },
            scheduleCheck = { delay, check -> timers.add(now + delay to check) },
            startProbe = { token, _ -> started += token },
            publish = { result, _ -> published += result },
        )
        monitor.start()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        now = 5_000L
        monitor.onSuspectedFailure()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.CONNECT_FAILED)
        assertEquals(10_000L, timers.single().first)
        now = 10_000L
        timers.removeAt(0).second()
        assertEquals(3, started.size)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.DNS_FAILED)
        assertEquals(20_000L, timers.single().first)
        network = null
        now = 20_000L
        timers.removeAt(0).second()
        assertEquals(3, started.size)
        assertTrue(timers.isEmpty())
        network = 2L
        monitor.onNetworkChanged()
        val stale = started.last()
        assertEquals(4, started.size)
        network = 3L
        monitor.onNetworkChanged()
        assertTrue(monitor.cancelProbeIo(stale))
        assertTrue(monitor.owns(stale))
        assertEquals(4, started.size)
        monitor.complete(stale, AndroidCoreEgressProbeResult.HEALTHY)
        assertEquals(AndroidCoreEgressProbeResult.DNS_FAILED, published.last())
        assertEquals(5, started.size)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.CONNECT_FAILED)
        assertEquals(25_000L, timers.single().first)
        monitor.cancel()
        now = 25_000L
        timers.removeAt(0).second()
        assertEquals(5, started.size)
    }

    @Test
    fun manualRetrySupersedesBackoffButCannotRaceAProbeOrReviveAStoppedTunnel() {
        val started = mutableListOf<Long>()
        val timers = mutableListOf<() -> Unit>()
        var network: Long? = 1L
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true }, canRepeat = { true }, clockMillis = { 0L },
            networkGeneration = { network },
            scheduleCheck = { _, check -> timers += check },
            startProbe = { token, _ -> started += token },
            publish = { _, _ -> },
        )
        monitor.start()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.CONNECT_FAILED)
        monitor.retryNow()
        monitor.retryNow()
        assertEquals(2, started.size)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        timers.single()()
        monitor.retryNow()
        assertEquals(2, started.size)
        network = 2L
        monitor.onNetworkChanged()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.DNS_FAILED)
        network = null
        monitor.retryNow()
        assertEquals(3, started.size)
        monitor.cancel()
        network = 3L
        monitor.retryNow()
        assertEquals(3, started.size)
    }

    @Test
    fun unansweredUploadSchedulesProofOnFirstSampleAndDuringDirectDownloads() {
        var now = 0L
        val started = mutableListOf<Long>()
        val scheduled = mutableListOf<Pair<Long, () -> Unit>>()
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true }, canRepeat = { true }, clockMillis = { now },
            scheduleCheck = { delay, check -> scheduled.add(now + delay to check) },
            startProbe = { token, _ -> started += token }, publish = { _, _ -> },
        )
        monitor.start()
        monitor.complete(started.single(), AndroidCoreEgressProbeResult.HEALTHY)
        now = 1_000L
        monitor.onTraffic(128, 0)
        assertEquals(5_000L, scheduled.single().first)
        now = 5_000L
        scheduled.removeAt(0).second()
        assertEquals(2, started.size)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        fun sample(up: Long, down: Long) = AndroidTunnelTrafficSnapshot(
            state = AndroidTunnelTrafficSampleState.AVAILABLE, uplinkTotalBytes = up, downlinkTotalBytes = down)
        now = 6_000L
        monitor.onTraffic(256, 4096, sample(128, 512))
        monitor.onTraffic(256, 6144, sample(128, 512))
        assertTrue(scheduled.isEmpty())
        now = 7_000L
        monitor.onTraffic(384, 8192, sample(256, 512))
        assertEquals("Direct replies must not hide a stalled tunnel", 10_000L, scheduled.single().first)
        now = 10_000L
        scheduled.removeAt(0).second()
        assertEquals(3, started.size)
        monitor.cancel()
    }

    @Test
    fun networkSuspicionSchedulesOneRecheckEvenWhenTrafficStops() {
        var now = 0L
        val started = mutableListOf<Long>()
        val published = mutableListOf<AndroidCoreEgressProbeResult>()
        val scheduled = mutableListOf<Pair<Long, () -> Unit>>()
        val monitor = AndroidCoreEgressMonitor(
            isCurrent = { true }, canRepeat = { true }, clockMillis = { now },
            scheduleCheck = { delay, check -> scheduled.add(now + delay to check) },
            startProbe = { token, _ -> started += token }, publish = { result, _ -> published += result },
        )
        monitor.start()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        monitor.onTraffic(0, 0)
        now = 4_000L
        monitor.onTraffic(1, 0)
        monitor.onSuspectedFailure()
        assertEquals(1, started.size)
        assertEquals(5_000L, scheduled.single().first)
        now = 5_000L
        scheduled.removeAt(0).second()
        assertEquals(2, started.size)
        now = 6_000L
        monitor.onSuspectedFailure()
        assertTrue(scheduled.isEmpty())
        assertEquals(2, started.size)
        // An isolated AAAA failure requests this recheck; it is not a failed IPv4 probe.
        assertEquals(listOf(AndroidCoreEgressProbeResult.HEALTHY), published)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        assertEquals(listOf(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbeResult.HEALTHY), published)
        assertEquals(10_000L, scheduled.single().first)
        now = 10_000L
        scheduled.removeAt(0).second()
        assertEquals("A suspicion during an older probe must survive its completion", 3, started.size)
        now = 11_000L
        monitor.onSuspectedFailure()
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        monitor.cancel()
        now = 15_000L
        scheduled.removeAt(0).second()
        assertEquals(3, started.size)
        monitor.complete(started.last(), AndroidCoreEgressProbeResult.HEALTHY)
        now = 15_000L
        monitor.onTraffic(4, 0)
        assertEquals("The follow-up consumes suspicion and restores the healthy interval", 3, started.size)
        monitor.cancel()
    }

    class CallBoundCore {
        val startedA = java.util.concurrent.CountDownLatch(1)
        val startedB = java.util.concurrent.CountDownLatch(1)
        val releaseA = java.util.concurrent.CountDownLatch(1)
        val releaseB = java.util.concurrent.CountDownLatch(1)

        fun probeSelectedOutbound(tag: String): Boolean = probeEndpoint(tag)

        fun probeEndpoint(tag: String): Boolean {
            if (tag == "target-a") {
                startedA.countDown()
                check(releaseA.await(3, java.util.concurrent.TimeUnit.SECONDS))
                return true
            }
            startedB.countDown()
            check(releaseB.await(3, java.util.concurrent.TimeUnit.SECONDS))
            return false
        }
    }

    @Test
    fun delayedSuccessCannotConfirmReplacementProbe() {
        for (kind in AndroidCoreEgressProbeTargetKind.values()) {
            val core = CallBoundCore()
            val results = java.util.concurrent.ConcurrentHashMap<String, AndroidCoreEgressProbeResult>()
            val a = Thread { results["a"] = AndroidCoreEgressProbe.resultFromCore(core, AndroidCoreEgressProbeTarget("target-a", kind)) }
            val b = Thread { results["b"] = AndroidCoreEgressProbe.resultFromCore(core, AndroidCoreEgressProbeTarget("target-b", kind)) }
            try {
                a.start()
                assertTrue(core.startedA.await(1, java.util.concurrent.TimeUnit.SECONDS))
                b.start()
                assertTrue(core.startedB.await(1, java.util.concurrent.TimeUnit.SECONDS))
                core.releaseA.countDown()
                a.join(1000)
                assertEquals(AndroidCoreEgressProbeResult.HEALTHY, results["a"])
                assertNull("Late A success must not settle B", results["b"])
                core.releaseB.countDown()
                b.join(1000)
                assertEquals(AndroidCoreEgressProbeResult.FAILED, results["b"])
            } finally {
                core.releaseA.countDown()
                core.releaseB.countDown()
                a.join(1000)
                b.join(1000)
            }
            }
    }

    @Test
    fun endpointFailureGetsBoundedRetriesWhileGroupFailureRemainsTerminal() {
        val endpoint = AndroidCoreEgressProbeTarget(
            tag = "pokrov-warp",
            kind = AndroidCoreEgressProbeTargetKind.ENDPOINT,
        )
        val group = AndroidCoreEgressProbeTarget(
            tag = "proxy",
            kind = AndroidCoreEgressProbeTargetKind.GROUP,
        )

        assertTrue(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                endpoint,
                AndroidCoreEgressProbeResult.FAILED,
                completedAttempts = 1,
            ),
        )
        assertFalse(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                group,
                AndroidCoreEgressProbeResult.FAILED,
                completedAttempts = 1,
            ),
        )
        assertTrue(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                group,
                AndroidCoreEgressProbeResult.UNAVAILABLE,
                completedAttempts = 1,
            ),
        )
        assertFalse(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                endpoint,
                AndroidCoreEgressProbeResult.TIMED_OUT,
                completedAttempts = 1,
            ),
        )
        assertTrue(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                endpoint,
                AndroidCoreEgressProbeResult.FAILED,
                completedAttempts = 2,
            ),
        )
        assertFalse(
            AndroidCoreEgressRetryPolicy.shouldRetry(
                endpoint,
                AndroidCoreEgressProbeResult.FAILED,
                completedAttempts = 3,
            ),
        )
    }

    @Test
    fun rejectsUnsafeOrUnboundedTags() {
        assertTrue(AndroidCoreEgressProbe.isSafeTag("auto-selector"))
        assertFalse(AndroidCoreEgressProbe.isSafeTag(""))
        assertFalse(AndroidCoreEgressProbe.isSafeTag("x".repeat(129)))
        assertFalse(AndroidCoreEgressProbe.isSafeTag("bad\u0000tag"))
    }

    @Test
    fun smartAccessControlUsesCommonMaterializedDnsBootstrap() {
        val first = "0".repeat(32)
        val second = "1".repeat(32)
        val resolver = "pokrov-catalog-user-dns-direct"
        val outbounds = listOf(mapOf("type" to "direct", "tag" to "direct"),
            mapOf("type" to "pokrov-smart-access", "lease_id" to first),
            mapOf("type" to "pokrov-smart-access", "lease_id" to second))
        val servers = listOf(mapOf("tag" to resolver, "type" to "https"),
            mapOf("tag" to "pokrov-smart-access-dns-$first", "domain_resolver" to mapOf("server" to resolver, "strategy" to "ipv4_only")),
            mapOf("tag" to "pokrov-smart-access-dns-$second", "domain_resolver" to resolver))
        assertEquals(resolver, AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds, servers, "dns-direct"))
        assertNull(AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds, servers.dropLast(1), "dns-direct"))
        assertNull(AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds,
            servers.dropLast(1) + (servers.last() + ("domain_resolver" to "dns-remote")), "dns-direct"))
        assertNull(AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds,
            servers.map { if (it["tag"] == resolver) it + ("detour" to "vpn") else it }, "dns-direct"))
        assertNull(AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds,
            servers.map { if ((it["tag"] as String).startsWith("pokrov-smart-access-dns-"))
                it + ("domain_resolver" to "pokrov-smart-access-dns-$first") else it }, "dns-direct"))
        assertEquals("dns-direct", AndroidCoreEgressProbe.resolveSmartAccessControlResolver(outbounds.take(1), servers, "dns-direct"))
    }

    @Test
    fun directFinalRequiresBoundSmartServiceForProbe() {
        assertNull(AndroidCoreEgressProbe.finalGroupTag("{\"route\":{}}"))
        assertNull(AndroidCoreEgressProbe.finalGroupTag("{}"))
        val lease = "0".repeat(32)
        val tag = "pokrov-smart-access-$lease"
        val dnsTag = "pokrov-smart-access-dns-$lease"
        val window = mapOf("issued_at" to "2026-10-05T10:00:00Z",
            "expires_at" to "2026-10-05T11:00:00Z", "service_id" to "owned-service",
            "lease_id" to lease, "lease_group" to listOf(lease))
        val outbounds = listOf(
            mapOf("type" to "direct", "tag" to "direct"),
            mapOf("type" to "pokrov-smart-access", "tag" to tag, "lease_id" to lease,
                "domains" to listOf(mapOf("name" to "service.example", "match" to "exact")),
                "relay_addresses" to listOf("203.0.113.1")),
        )
        val routeRule = mapOf("domain" to listOf("service.example"), "network" to "tcp",
            "port" to listOf(443), "ip_version" to 4, "action" to "route",
            "outbound" to tag, "pokrov_catalog_window" to window)
        val dnsRule = mapOf("domain" to listOf("service.example"), "query_type" to listOf("A", "AAAA", "HTTPS", "SVCB"),
            "action" to "route", "server" to dnsTag, "disable_cache" to true,
            "rewrite_ttl" to 0, "pokrov_catalog_window" to window)
        // This is the typed HTTPS shape passed to Core after normalization.
        val dnsServers = listOf(mapOf("tag" to dnsTag, "type" to "https", "server" to "resolver.example"))
        val target = AndroidCoreEgressProbe.resolveSmartAccessTarget(
            "direct", outbounds, listOf(routeRule), listOf(dnsRule), dnsServers)
        assertEquals(AndroidCoreEgressProbeTarget(tag, AndroidCoreEgressProbeTargetKind.SMART_ACCESS), target)
        assertEquals(target, AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, listOf(routeRule),
            listOf(dnsRule + ("strategy" to "ipv4_only")), dnsServers))
        assertNull("An incompatible DNS family must not acquire IPv4 SmartAccess authority",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, listOf(routeRule),
                listOf(dnsRule + ("strategy" to "ipv6_only")), dnsServers))
        assertNull("Unsupported DNS types must not acquire SmartAccess authority",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, listOf(routeRule),
                listOf(dnsRule + ("query_type" to listOf("A", "AAAA", "HTTPS", "SVCB", "TXT"))), dnsServers))
        val core = ReachableCore()
        assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.resultFromCore(core, target!!))
        assertEquals("Probe the bound service, never Direct", tag, core.lastTag)
        val vpnProbeRule = mapOf("domain" to listOf("api.pokrov.space"), "network" to "tcp",
            "port" to listOf(443), "action" to "route", "outbound" to "vpn")
        val vpnDnsRule = mapOf("domain" to listOf("api.pokrov.space"), "action" to "route",
            "server" to "dns-vpn", "disable_cache" to true, "rewrite_ttl" to 0)
        val mixedDns = dnsServers + mapOf("tag" to "dns-vpn", "detour" to "vpn")
        assertEquals("vpn", AndroidCoreEgressProbe.resolveProtectedTarget("direct",
            listOf(routeRule, vpnProbeRule), listOf(dnsRule, vpnDnsRule), mixedDns))
        // Current Selective QA output pins both bootstrap and control origins,
        // alongside the leased service, before asking Core to prove VPN egress.
        val apiDomains = listOf("api.pokrov.space", "app.pokrov.space")
        val pairedRoute = vpnProbeRule + ("domain" to apiDomains)
        val pairedDns = vpnDnsRule + ("domain" to apiDomains.reversed())
        fun protectedProbe(route: Map<String, Any?> = pairedRoute,
            dns: Map<String, Any?> = pairedDns,
            servers: List<Map<String, Any?>> = mixedDns,
        ) = AndroidCoreEgressProbe.resolveProtectedTarget("direct",
            listOf(routeRule, route), listOf(dnsRule, dns), servers)
        val pairedTarget = protectedProbe()
        assertEquals("The producer's exact API pair must reach the protected VPN probe", "vpn", pairedTarget)
        assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.resultFromCore(core,
            AndroidCoreEgressProbe.resolveFinalTarget(pairedTarget!!, mapOf("vpn" to "selector"), emptyMap())!!))
        assertEquals("vpn", core.lastTag)
        val qaOutbounds = outbounds + mapOf("type" to "selector", "tag" to "vpn")
        val qaTarget = AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", qaOutbounds,
            listOf(routeRule, pairedRoute), listOf(dnsRule, pairedDns), mixedDns, firstProviderQa = true)
        assertEquals(target, qaTarget)
        assertNull("An ordinary start still proves VPN before any QA service",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", qaOutbounds,
                listOf(routeRule, pairedRoute), listOf(dnsRule, pairedDns), mixedDns))
        assertNull("QA must not choose one of several anchors",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", qaOutbounds +
                (outbounds.last() + ("tag" to "extra-anchor")),
                listOf(routeRule, pairedRoute), listOf(dnsRule, pairedDns), mixedDns, firstProviderQa = true))
        var currentOwner = true
        var pending: (() -> Unit)? = null
        var dispatches = 0
        val qaProbe = AndroidFirstProviderQaProbe()
        fun dispatch(task: () -> Unit): Boolean { pending = task; dispatches++; return true }
        assertFalse(qaProbe.dispatch("owner-a", false, qaTarget, core,
            { currentOwner }, ::dispatch))
        assertNull(pending)
        assertTrue(qaProbe.dispatch("owner-a", true, qaTarget, core,
            { currentOwner }, ::dispatch))
        assertTrue(qaProbe.dispatch("owner-a", true, qaTarget, core, { currentOwner }, ::dispatch))
        assertEquals("A control refresh must not rerun the same QA attempt", 1, dispatches)
        assertEquals("Configure must queue the service proof, not block its serial owner", "vpn", core.lastTag)
        currentOwner = false // Stop invalidates this session before its queued work runs.
        qaProbe.clear()
        pending!!.invoke()
        assertEquals("A cancelled owner cannot start service proof", "vpn", core.lastTag)
        currentOwner = true
        assertTrue(qaProbe.dispatch("owner-a", true, qaTarget, core,
            { currentOwner }, ::dispatch))
        assertEquals("Stop cleanup must release the old dispatch marker", 2, dispatches)
        pending!!.invoke()
        assertEquals("The configured current owner proves only its QA service", tag, core.lastTag)
        assertNull("Route and DNS must cover the same owned origins", protectedProbe(dns = vpnDnsRule))
        assertNull("An extra domain must not acquire owned VPN authority",
            protectedProbe(route = pairedRoute + ("domain" to (apiDomains + "foreign.example"))))
        assertNull("Duplicate names are not the producer's exact pair",
            protectedProbe(dns = pairedDns + ("domain" to (apiDomains + "api.pokrov.space"))))
        assertNull("A suffix cannot stand in for the exact owned boundary",
            protectedProbe(route = (pairedRoute - "domain") + ("domain_suffix" to apiDomains)))
        assertNull("Direct DNS does not prove the protected VPN boundary",
            protectedProbe(servers = dnsServers + mapOf("tag" to "dns-vpn", "detour" to "direct")))
        assertNull("Existing owned VPN proof must keep precedence over Smart anchors",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds + mapOf("type" to "selector", "tag" to "vpn"),
                listOf(routeRule, vpnProbeRule), listOf(dnsRule, vpnDnsRule), mixedDns))
        assertEquals(AndroidCoreEgressProbeTarget("vpn", AndroidCoreEgressProbeTargetKind.GROUP),
            AndroidCoreEgressProbe.resolveFinalTarget("vpn", mapOf("vpn" to "selector"), emptyMap()))
        assertNull("A partial owned VPN boundary must not silently become Smart proof",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds,
                listOf(routeRule, vpnProbeRule - "port"), listOf(dnsRule), dnsServers))
        assertNull("An unused anchor cannot prove the selected service",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, emptyList(), listOf(dnsRule), dnsServers))
        assertNull("Plain Direct internet is not SmartAccess proof",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds.take(1), listOf(routeRule), listOf(dnsRule), dnsServers))
        assertNull("Another DNS group must not authorize this route",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, listOf(routeRule),
                listOf(dnsRule + ("pokrov_catalog_window" to (window + ("service_id" to "other-service")))), dnsServers))
        assertNull("An indirect resolver is not the compiled Direct DoH lane",
            AndroidCoreEgressProbe.resolveSmartAccessTarget("direct", outbounds, listOf(routeRule), listOf(dnsRule),
                listOf(dnsServers.single() + ("detour" to "vpn"))))
        assertEquals(AndroidCoreEgressProbeResult.DNS_FAILED,
            AndroidCoreEgressProbe.resultFromCore(FailedResponseCore("URL probe DNS resolution failed"), target))
        assertEquals("core_egress_dns_failed", AndroidCoreEgressProbeResult.DNS_FAILED.failureKind())
        assertEquals("dns_failed" to "exception",
            AndroidCoreEgressProbe.safeFailureDiagnostic(Exception("URL probe DNS resolution failed")))
    }

    @Test
    fun resolvesSelectableFinalAsGroupProbeTarget() {
        assertEquals(
            AndroidCoreEgressProbeTarget(
                tag = "select",
                kind = AndroidCoreEgressProbeTargetKind.GROUP,
            ),
            AndroidCoreEgressProbe.resolveFinalTarget(
                finalTag = "select",
                outboundTypes = mapOf("select" to "selector"),
                endpointTypes = emptyMap(),
            ),
        )
        val hy2 = AndroidCoreEgressProbe.resolveFinalTarget(
            finalTag = "pokrov-hy2-lab",
            outboundTypes = mapOf("pokrov-hy2-lab" to "hysteria2"),
            endpointTypes = emptyMap(),
        )
        assertEquals(AndroidCoreEgressProbeTarget("pokrov-hy2-lab", AndroidCoreEgressProbeTargetKind.GROUP), hy2)
        val core = ReachableCore()
        assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.resultFromCore(core, hy2!!))
        assertEquals("The exact HY2 leaf must use probeSelectedOutbound", "pokrov-hy2-lab", core.lastTag)
        val rtc = AndroidCoreEgressProbe.resolveFinalTarget(
            "pokrov-mtslink", mapOf("pokrov-mtslink" to "vless"), emptyMap(), pairedRoom = true,
        )
        assertEquals(AndroidCoreEgressProbeResult.HEALTHY, AndroidCoreEgressProbe.resultFromCore(core, rtc!!))
        assertEquals("pokrov-mtslink", core.lastTag)
        for (type in listOf("direct", "block", "dns", "vless")) {
            assertNull(AndroidCoreEgressProbe.resolveFinalTarget("unprotected", mapOf("unprotected" to type), emptyMap()))
        }
    }

    @Test
    fun resolvesWarpFinalAsEndpointProbeTarget() {
        assertEquals(
            AndroidCoreEgressProbeTarget(
                tag = "pokrov-warp",
                kind = AndroidCoreEgressProbeTargetKind.ENDPOINT,
            ),
            AndroidCoreEgressProbe.resolveFinalTarget(
                finalTag = "pokrov-warp",
                outboundTypes = mapOf("direct" to "direct"),
                endpointTypes = mapOf("pokrov-warp" to "warp"),
            ),
        )
        assertNull(
            AndroidCoreEgressProbe.resolveFinalTarget(
                finalTag = "mesh",
                outboundTypes = emptyMap(),
                endpointTypes = mapOf("mesh" to "tailscale"),
            ),
        )
    }

    @Test
    fun resolvesAwgFinalAsEndpointProbeTarget() {
        assertEquals(
            AndroidCoreEgressProbeTarget(
                tag = "pokrov-awg31",
                kind = AndroidCoreEgressProbeTargetKind.ENDPOINT,
                keepRuntimeOnFailure = true,
                captureSafeFailureCategory = true,
            ),
            AndroidCoreEgressProbe.resolveFinalTarget(
                finalTag = "pokrov-awg31",
                outboundTypes = mapOf("direct" to "direct"),
                endpointTypes = mapOf("pokrov-awg31" to "awg"),
            ),
        )
    }

    @Test
    fun acceptsOnlySelectableGroupTypes() {
        assertTrue(AndroidCoreEgressProbe.isSelectableGroupType("selector"))
        assertTrue(AndroidCoreEgressProbe.isSelectableGroupType(" URLTEST "))
        assertFalse(AndroidCoreEgressProbe.isSelectableGroupType("vless"))
        assertTrue(AndroidCoreEgressProbe.isProbeableEndpointType(" WARP "))
        assertTrue(AndroidCoreEgressProbe.isProbeableEndpointType(" AWG "))
        assertFalse(AndroidCoreEgressProbe.isProbeableEndpointType("wireguard"))
    }

    class BrokenCore {
        fun probeEndpoint(@Suppress("UNUSED_PARAMETER") tag: String): Boolean = error("synthetic private failure")
    }

    class FailedResponseCore(private val message: String) {
        fun probeEndpoint(@Suppress("UNUSED_PARAMETER") tag: String): Boolean =
            throw Exception(message)

        fun probeSelectedOutbound(tag: String): Boolean = probeEndpoint(tag)
    }

    @Test
    fun completedFailedProbeIsNotAnUnavailableApi() {
        val cases = mapOf(
            "URL probe connection failed" to AndroidCoreEgressProbeResult.CONNECT_FAILED,
            "URL probe TLS negotiation failed" to AndroidCoreEgressProbeResult.TLS_FAILED,
            "URL probe response failed" to AndroidCoreEgressProbeResult.FAILED,
            "URL probe failed" to AndroidCoreEgressProbeResult.FAILED,
            "URL probe connection failed: private detail" to AndroidCoreEgressProbeResult.UNAVAILABLE,
        )
        for (kind in AndroidCoreEgressProbeTargetKind.values()) {
            for ((message, expected) in cases) {
                assertEquals(expected, AndroidCoreEgressProbe.resultFromCore(
                    FailedResponseCore(message), AndroidCoreEgressProbeTarget("target", kind),
                ))
            }
        }
    }

    @Test
    fun expiredSmartAccessLeaseHasSeparateCompletedOutcome() {
        val core = FailedResponseCore("Smart Access lease expired")
        for (kind in AndroidCoreEgressProbeTargetKind.values()) {
            assertEquals(if (kind == AndroidCoreEgressProbeTargetKind.SMART_ACCESS)
                AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED else AndroidCoreEgressProbeResult.UNAVAILABLE,
                AndroidCoreEgressProbe.resultFromCore(core, AndroidCoreEgressProbeTarget("target", kind)))
        }
        val result = AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED
        assertTrue(result.isCompletedFailure)
        assertEquals("core_smart_access_lease_expired", result.failureKind(periodic = true))
        assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE,
            AndroidCoreEgressProbe.resultFromCore(FailedResponseCore("Smart Access lease expired: private detail"),
                AndroidCoreEgressProbeTarget("target", AndroidCoreEgressProbeTargetKind.SMART_ACCESS)))
    }

    @Test
    fun unavailableProbeDiagnosticsKeepClosedCauseWithoutPrivateErrorText() {
        val target = AndroidCoreEgressProbeTarget("private-target", AndroidCoreEgressProbeTargetKind.GROUP)
        val expected = mapOf(
            "context deadline exceeded" to "deadline",
            "selected route probe unavailable" to "runtime_unavailable",
            "selected route probe target unavailable" to "target_unavailable",
            "context deadline exceeded: private endpoint and credentials" to "other",
        )
        for ((message, code) in expected) {
            val diagnostics = mutableListOf<Pair<String, String>>()
            assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE,
                AndroidCoreEgressProbe.resultFromCore(FailedResponseCore(message), target,
                    onFailure = { cause, type -> diagnostics.add(cause to type) }))
            assertEquals(listOf(code to "exception"), diagnostics)
            assertFalse(diagnostics.toString().contains("private"))
            val diagnostic = AndroidCoreEgressProbeDiagnostic(diagnostics.single().first,
                diagnostics.single().second, 15_000L, 1)
            val record = AndroidOperationalRecord("2026-10-26T04:56:49.000Z", 1,
                AndroidOperationalEvent.CORE_EGRESS_PROBE, AndroidOperationalOutcome.FAILED, generation = 1,
                coreProbe = diagnostic).toJsonLine()
            assertTrue(record.contains("\"elapsed_ms\":15000") && record.contains("\"attempt\":1"))
            assertFalse(record.contains("private"))
            assertTrue(record.contains("\"code\":\"$code\""))
            if (code == "deadline") assertTrue("A deadline does not establish TLS failure",
                record.contains("\"stage\":\"unknown\""))
        }
        val diagnostics = mutableListOf<Pair<String, String>>()
        AndroidCoreEgressProbe.resultFromCore(Any(), target,
            onFailure = { cause, type -> diagnostics.add(cause to type) })
        assertEquals(listOf("reflection_unavailable" to "no_such_method"), diagnostics)
        assertEquals("other" to "other", AndroidCoreEgressProbe.safeFailureDiagnostic(
            object : RuntimeException("private endpoint and credentials") {}))
    }

    @Test
    fun selectionReceiptFindsCachedNestedOverrideWithoutExposingTags() {
        val defaults = mapOf("root-private" to "nested-private", "nested-private" to "new-private")
        val selected = mapOf("root-private" to "nested-private", "nested-private" to "old-private")
        assertEquals(false to "vless", AndroidCoreEgressProbe.selectionDiagnostic(
            "root-private", defaults, selected, mapOf("old-private" to "vless")))
        assertEquals(true to "unknown", AndroidCoreEgressProbe.selectionDiagnostic(
            "root-private", defaults, defaults, mapOf("new-private" to "private-protocol")))
        assertEquals(null to "unknown", AndroidCoreEgressProbe.selectionDiagnostic(
            "root-private", defaults, mapOf("root-private" to "nested-private"),
            mapOf("nested-private" to "selector")))
        assertNull(AndroidCoreEgressProbe.selectionDiagnostic("root-private", defaults,
            mapOf("root-private" to "root-private"), emptyMap()))
    }

    @Test
    fun protocolReceiptUsesOnlyEndpointOrSingleChildSelectorChain() {
        for (protocol in listOf("awg", "warp")) {
            assertEquals(protocol, AndroidCoreEgressProbe.unambiguousProtocol(
                "endpoint-private", emptyMap(), mapOf("endpoint-private" to protocol), emptyMap()))
        }
        val members = mapOf("root" to listOf("nested"), "nested" to listOf("leaf-private"))
        for (protocol in listOf("vless", "hysteria2")) {
            val types = mapOf("root" to "selector", "nested" to "selector", "leaf-private" to protocol)
            assertEquals(protocol, AndroidCoreEgressProbe.unambiguousProtocol("root", types, emptyMap(), members))
            assertEquals("unknown", AndroidCoreEgressProbe.unambiguousProtocol("root", types, emptyMap(),
                members + ("nested" to listOf("leaf-private", "other-private"))))
            assertEquals("unknown", AndroidCoreEgressProbe.unambiguousProtocol("root",
                types + ("nested" to "urltest"), emptyMap(), members))
        }
    }

    @Test
    fun observedStagesKeepFailureRetriesAndGenerationFences() {
        for ((result, code) in mapOf(
            AndroidCoreEgressProbeResult.CONNECT_FAILED to "core_egress_connect_failed",
            AndroidCoreEgressProbeResult.TLS_FAILED to "core_egress_tls_failed",
        )) {
            assertEquals(code, result.failureKind())
            val endpoint = AndroidCoreEgressProbeTarget("target", AndroidCoreEgressProbeTargetKind.ENDPOINT)
            val group = AndroidCoreEgressProbeTarget("target", AndroidCoreEgressProbeTargetKind.GROUP)
            assertTrue(AndroidCoreEgressRetryPolicy.shouldRetry(endpoint, result, 2))
            assertFalse(AndroidCoreEgressRetryPolicy.shouldRetry(endpoint, result, 3))
            assertFalse(AndroidCoreEgressRetryPolicy.shouldRetry(group, result, 1))
            assertTrue(AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(result, 7, 7, true))
            assertFalse(AndroidCoreEgressFailClosedPolicy.shouldStopRuntime(result, 7, 8, true))
        }
    }

    @Test
    fun missingOrFailingPerCallApiCannotProveHealth() {
        for (kind in AndroidCoreEgressProbeTargetKind.values()) {
            for (core in listOf(null, Any(), BrokenCore())) {
                assertEquals(AndroidCoreEgressProbeResult.UNAVAILABLE,
                    AndroidCoreEgressProbe.resultFromCore(core, AndroidCoreEgressProbeTarget("target", kind)))
            }
        }
    }

    @Test
    fun resolvesNonSelectableUrltestFinalToItsSelectedLeaf() {
        val sample = AndroidCoreEgressProbeSample(time = 123L, delay = 84)
        val selection = AndroidCoreEgressProbe.resolveSelectedOutbound(
            groups = mapOf(
                "auto" to AndroidCoreEgressProbeGroupSnapshot(
                    selected = "node-1",
                    items = mapOf("node-1" to sample, "node-2" to null),
                ),
            ),
            rootGroupTag = "auto",
        )

        assertEquals(
            AndroidCoreEgressProbeSelection(
                groupTag = "auto",
                outboundTag = "node-1",
                sample = sample,
            ),
            selection,
        )
    }

    @Test
    fun resolvesNestedSelectorToTheUrltestThatOwnsSelectedLeaf() {
        val sample = AndroidCoreEgressProbeSample(time = 456L, delay = 95)
        val selection = AndroidCoreEgressProbe.resolveSelectedOutbound(
            groups = mapOf(
                "select" to AndroidCoreEgressProbeGroupSnapshot(
                    selected = "auto",
                    items = mapOf("auto" to null, "node-1" to sample),
                ),
                "auto" to AndroidCoreEgressProbeGroupSnapshot(
                    selected = "node-1",
                    items = mapOf("node-1" to sample),
                ),
            ),
            rootGroupTag = "select",
        )

        assertEquals(
            AndroidCoreEgressProbeSelection(
                groupTag = "auto",
                outboundTag = "node-1",
                sample = sample,
            ),
            selection,
        )
    }

    @Test
    fun rejectsCyclicGroupSelection() {
        assertNull(
            AndroidCoreEgressProbe.resolveSelectedOutbound(
                groups = mapOf(
                    "select" to AndroidCoreEgressProbeGroupSnapshot(
                        selected = "auto",
                        items = mapOf("auto" to null),
                    ),
                    "auto" to AndroidCoreEgressProbeGroupSnapshot(
                        selected = "select",
                        items = mapOf("select" to null),
                    ),
                ),
                rootGroupTag = "select",
            ),
        )
    }
}
