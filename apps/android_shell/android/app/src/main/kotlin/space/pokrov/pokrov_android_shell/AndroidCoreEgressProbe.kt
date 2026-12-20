package space.pokrov.pokrov_android_shell

import org.json.JSONObject
import org.json.JSONArray
import space.pokrov.core.libbox.CommandClientHandler
import space.pokrov.core.libbox.CommandClientOptions
import space.pokrov.core.libbox.ConnectionEvents
import space.pokrov.core.libbox.Libbox
import space.pokrov.core.libbox.LogIterator
import space.pokrov.core.libbox.OutboundGroupIterator
import space.pokrov.core.libbox.RuntimeProbeCancellation
import space.pokrov.core.libbox.StatusMessage
import space.pokrov.core.libbox.StringIterator
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.lang.reflect.InvocationTargetException
import java.net.URI

internal enum class AndroidCoreEgressProbeResult {
    HEALTHY,
    FAILED,
    DNS_FAILED,
    CONNECT_FAILED,
    TLS_FAILED,
    SMART_ACCESS_LEASE_EXPIRED,
    UNAVAILABLE,
    TIMED_OUT;

    val isCompletedFailure: Boolean
        get() = this == FAILED || this == DNS_FAILED || this == CONNECT_FAILED || this == TLS_FAILED ||
            this == SMART_ACCESS_LEASE_EXPIRED

    fun failureKind(periodic: Boolean = false): String = when (this) {
        FAILED -> "core_egress_probe_failed"
        DNS_FAILED -> "core_egress_dns_failed"
        CONNECT_FAILED -> "core_egress_connect_failed"
        TLS_FAILED -> "core_egress_tls_failed"
        SMART_ACCESS_LEASE_EXPIRED -> "core_smart_access_lease_expired"
        TIMED_OUT -> if (periodic) "core_egress_timeout" else "core_egress_probe_unavailable"
        else -> "core_egress_probe_unavailable"
    }
}

/** Serializes egress checks and coalesces repeated failure signals. */
internal class AndroidCoreEgressMonitor(
    private val isCurrent: () -> Boolean,
    private val canRepeat: () -> Boolean,
    private val networkGeneration: () -> Long? = { 0L },
    private val confirmPeriodicTimeout: Boolean = false,
    private val clockMillis: () -> Long = { System.nanoTime() / 1_000_000L },
    private val scheduleCheck: (Long, () -> Unit) -> Unit,
    private val startProbe: (Long, Boolean) -> Unit,
    private val publish: (AndroidCoreEgressProbeResult, Boolean) -> Unit,
) {
    private var cancelled = false
    private var sequence = 0L
    private var inFlight: Long? = null
    private var periodic = false
    private var lastProbeAt = Long.MIN_VALUE
    private var lastResult = AndroidCoreEgressProbeResult.HEALTHY
    private var lastTrafficTotal: Long? = null
    private var lastDownlinkTotal: Long? = null
    private var lastTunnel = AndroidTunnelTrafficSnapshot.unavailable
    private var suspectedFailure = false
    private var checkScheduled = false
    private var confirmingTimeout = false
    private var probeNetwork: Long? = null
    private var retryDelay = 0L

    @Synchronized fun onNetworkChanged() {
        if (cancelled || !isCurrent() || !canRepeat() || networkGeneration() == probeNetwork) return
        retryDelay = 0L
        confirmingTimeout = false
        // An old probe must finish before the new network can use the same Core.
        if (inFlight == null) start()
    }

    @Synchronized fun start() {
        if (cancelled || inFlight != null || !isCurrent() || (periodic && !canRepeat())) return
        probeNetwork = networkGeneration()
        if (probeNetwork == null && canRepeat()) return
        checkScheduled = false
        val token = ++sequence
        inFlight = token
        lastProbeAt = clockMillis()
        suspectedFailure = false
        startProbe(token, periodic)
    }

    @Synchronized fun onTraffic(
        uplinkTotal: Long?, downlinkTotal: Long?,
        tunnel: AndroidTunnelTrafficSnapshot = AndroidTunnelTrafficSnapshot.unavailable,
    ) {
        if (networkGeneration() != probeNetwork) {
            onNetworkChanged()
            return
        }
        if (uplinkTotal == null || downlinkTotal == null) return
        val total = uplinkTotal + downlinkTotal
        val previous = lastTrafficTotal
        val previousDownlink = lastDownlinkTotal
        val previousTunnel = lastTunnel
        lastTunnel = tunnel
        lastTrafficTotal = total
        lastDownlinkTotal = downlinkTotal
        if (!periodic) return
        // Direct downloads can mask a stalled VPN. A first upload with zero
        // replies also needs a proof, even if no second packet ever arrives.
        val tunnelStalled = (tunnel.uplinkTotalBytes ?: 0L) > (previousTunnel.uplinkTotalBytes ?: 0L) &&
            tunnel.downlinkTotalBytes == (previousTunnel.downlinkTotalBytes ?: 0L)
        val trafficChanged = total > (previous ?: 0L)
        if (tunnelStalled || (trafficChanged && downlinkTotal == (previousDownlink ?: 0L))) {
            onSuspectedFailure()
        } else if (!trafficChanged) {
            return
        } else if (suspectedFailure) {
            checkSuspectedFailure()
        } else if (clockMillis() - lastProbeAt >= INTERVAL_MILLIS) start()
    }

    @Synchronized fun retryNow() {
        if (cancelled || !periodic || !canRepeat() || !isCurrent() || inFlight != null ||
            lastResult == AndroidCoreEgressProbeResult.HEALTHY ||
            lastResult == AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED) return
        retryDelay = 0L
        start()
    }

    @Synchronized fun onSuspectedFailure() {
        if (cancelled || !periodic || !isCurrent()) return
        suspectedFailure = true
        checkSuspectedFailure()
    }

    private fun checkSuspectedFailure() {
        if (!suspectedFailure || inFlight != null || !canRepeat()) return
        if (networkGeneration() == null) return
        val delay = maxOf(SUSPECT_INTERVAL_MILLIS, retryDelay) - (clockMillis() - lastProbeAt)
        if (delay <= 0) {
            start()
        } else if (!checkScheduled) {
            checkScheduled = true
            val scheduledFor = sequence
            scheduleCheck(delay) { onCheckDue(scheduledFor) }
        }
    }

    @Synchronized private fun onCheckDue(scheduledFor: Long) {
        if (sequence != scheduledFor) return
        checkScheduled = false
        if (!cancelled && isCurrent()) checkSuspectedFailure()
    }

    @Synchronized fun owns(token: Long): Boolean =
        !cancelled && inFlight == token && isCurrent()

    // A changed uplink cancels the I/O, but the callback must still join
    // this token before complete() can start its replacement.
    @Synchronized fun cancelProbeIo(token: Long): Boolean =
        !owns(token) || (canRepeat() && networkGeneration() != probeNetwork)

    @Synchronized fun isConfirmingTimeout(token: Long): Boolean =
        confirmingTimeout && owns(token)

    @Synchronized fun complete(token: Long, result: AndroidCoreEgressProbeResult) {
        if (!owns(token)) return
        inFlight = null
        if (canRepeat() && networkGeneration() != probeNetwork) {
            onNetworkChanged()
            return
        }
        if (periodic && confirmPeriodicTimeout && !confirmingTimeout && canRepeat() &&
            lastResult == AndroidCoreEgressProbeResult.HEALTHY &&
            result == AndroidCoreEgressProbeResult.TIMED_OUT
        ) {
            // Confirm a transient timeout on the existing tunnel before publishing a failure.
            confirmingTimeout = true
            start()
            return
        }
        confirmingTimeout = false
        lastResult = result
        publish(result, periodic)
        periodic = true
        if (cancelled || !isCurrent() || !canRepeat()) return
        if (result == AndroidCoreEgressProbeResult.HEALTHY) {
            retryDelay = 0L
        } else if (result != AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED) {
            // A stalled tunnel may receive no more traffic samples. Retry from
            // completion so a slow timeout cannot start a tight retry loop.
            lastProbeAt = clockMillis()
            retryDelay = (retryDelay * 2).coerceIn(SUSPECT_INTERVAL_MILLIS, INTERVAL_MILLIS)
            suspectedFailure = true
        }
        checkSuspectedFailure()
    }

    @Synchronized fun cancel() {
        cancelled = true
        inFlight = null
    }

    companion object {
        const val INTERVAL_MILLIS = 60_000L
        const val SUSPECT_INTERVAL_MILLIS = 5_000L
    }
}

internal object AndroidCoreEgressRetryPolicy {
    fun shouldRetry(
        target: AndroidCoreEgressProbeTarget,
        result: AndroidCoreEgressProbeResult,
        completedAttempts: Int,
    ): Boolean =
        !target.needsExtendedProbe && completedAttempts < maxAttempts(target) &&
            (
                result == AndroidCoreEgressProbeResult.UNAVAILABLE ||
                    (
                        target.kind == AndroidCoreEgressProbeTargetKind.ENDPOINT &&
                            result.isCompletedFailure
                        )
                )

    private fun maxAttempts(target: AndroidCoreEgressProbeTarget): Int =
        if (target.kind == AndroidCoreEgressProbeTargetKind.ENDPOINT) 3 else 2
}

internal enum class AndroidCoreEgressProbeTargetKind {
    GROUP,
    ENDPOINT,
    SMART_ACCESS,
}

internal data class AndroidCoreEgressProbeTarget(
    val tag: String,
    val kind: AndroidCoreEgressProbeTargetKind,
    val keepRuntimeOnFailure: Boolean = false,
    val captureSafeFailureCategory: Boolean = false,
    val protocol: String = "unknown",
    val usesDnsCarrier: Boolean = false,
    val bindsDnsUplink: Boolean = false,
    val usesVkCarrier: Boolean = false,
    val usesPsiphonCarrier: Boolean = false,
    val usesRoomCarrier: Boolean = false,
) {
    val needsExtendedProbe: Boolean
        get() = usesDnsCarrier || usesVkCarrier || usesPsiphonCarrier || usesRoomCarrier

    // Allow the single 60-second Core call to finish and publish its result.
    val startupWatchdogMillis: Long
        get() = if (needsExtendedProbe) 65_000L else 55_000L

    val periodicTimeoutMillis: Int
        get() = if (needsExtendedProbe) AndroidCoreEgressProbe.DNS_PERIODIC_TIMEOUT_MILLIS
            else AndroidCoreEgressProbe.PERIODIC_TIMEOUT_MILLIS
}

/** A nonrenewable QA Connect owner dispatches service proof only once. */
internal class AndroidFirstProviderQaProbe {
    private var dispatchedRequest: String? = null

    @Synchronized
    fun clear() { dispatchedRequest = null }

    @Synchronized
    fun dispatch(request: String, configured: Boolean, target: AndroidCoreEgressProbeTarget?,
        server: Any?, current: () -> Boolean, execute: (() -> Unit) -> Boolean,
    ): Boolean {
        if (!configured || target?.kind != AndroidCoreEgressProbeTargetKind.SMART_ACCESS || server == null || !current()) return false
        if (dispatchedRequest == request) return true
        val queued = execute { if (current()) AndroidCoreEgressProbe.probe(target, server) }
        if (!queued || !current()) return false
        dispatchedRequest = request
        return true
    }
}

/** One completed native call; a deadline alone does not identify an IO stage. */
internal data class AndroidCoreEgressProbeDiagnostic(
    val code: String,
    val errorType: String,
    val elapsedMs: Long,
    val attempt: Int,
) {
    init {
        require(code in setOf("deadline", "cancelled", "runtime_unavailable", "target_unavailable",
            "connect_failed", "dns_failed", "tls_failed", "response_failed", "reflection_unavailable", "other"))
        require(errorType in setOf("none", "no_such_method", "illegal_access", "security", "linkage",
            "illegal_state", "interrupted", "exception", "other"))
        require(elapsedMs >= 0L && attempt in 1..3)
    }

    val stage: String get() = when (code) {
        "dns_failed" -> "dns"
        "connect_failed" -> "connect"
        "tls_failed" -> "tls"
        "response_failed" -> "response"
        "target_unavailable" -> "select"
        "runtime_unavailable", "reflection_unavailable" -> "runtime"
        else -> "unknown"
    }
}

internal data class AndroidCoreEgressProbeSample(
    val time: Long,
    val delay: Int,
)

internal data class AndroidCoreEgressProbeGroupSnapshot(
    val selected: String,
    val items: Map<String, AndroidCoreEgressProbeSample?>,
)

internal data class AndroidCoreEgressProbeSelection(
    val groupTag: String,
    val outboundTag: String,
    val sample: AndroidCoreEgressProbeSample?,
)

/** Runs the core's own URL test for the profile's protected outbound. */
internal object AndroidCoreEgressProbe {
    fun finalTarget(configContent: String): AndroidCoreEgressProbeTarget? {
        return runCatching {
            val config = JSONObject(configContent)
            smartAccessTarget(config)?.let { return@runCatching it }
            val tag = protectedTargetTag(config) ?: return@runCatching null
            val outbounds = config.optJSONArray("outbounds") ?: return@runCatching null
            var pairedRoom = false
            val outboundTypes = mutableMapOf<String, String>()
            val outboundDetours = mutableMapOf<String, String>()
            val selectorMembers = mutableMapOf<String, List<String>>()
            for (index in 0 until outbounds.length()) {
                val outbound = outbounds.optJSONObject(index) ?: continue
                val outboundTag = outbound.optString("tag").trim()
                if (outboundTag == tag && outbound.optString("type") in setOf("hysteria2", "vless")) {
                    pairedRoom = outbound.optJSONObject("pokrov_room") != null
                }
                if (outboundTag.isNotEmpty()) {
                    outboundTypes[outboundTag] = outbound.optString("type")
                    outboundDetours[outboundTag] = outbound.optString("detour")
                    if (isSelectableGroupType(outbound.optString("type"))) {
                        val members = outbound.optJSONArray("outbounds")
                        selectorMembers[outboundTag] = List(members?.length() ?: 0) {
                            members!!.optString(it)
                        }
                    }
                }
            }
            val endpointTypes = mutableMapOf<String, String>()
            val endpoints = config.optJSONArray("endpoints")
            for (index in 0 until (endpoints?.length() ?: 0)) {
                val endpoint = endpoints?.optJSONObject(index) ?: continue
                val endpointTag = endpoint.optString("tag").trim()
                if (endpointTag.isNotEmpty()) {
                    endpointTypes[endpointTag] = endpoint.optString("type")
                }
            }
            val carrier = vlessCarrierType(tag, outboundTypes, outboundDetours, selectorMembers)
            val dnsCarrier = carrier == "dnstt" || carrier == "slipstream"
            resolveFinalTarget(
                finalTag = tag,
                outboundTypes = outboundTypes,
                endpointTypes = endpointTypes,
                pairedRoom = pairedRoom,
            )?.copy(
                protocol = unambiguousProtocol(tag, outboundTypes, endpointTypes, selectorMembers),
                usesDnsCarrier = dnsCarrier,
                usesVkCarrier = carrier == "vk",
                usesPsiphonCarrier = carrier == "psiphon",
                usesRoomCarrier = pairedRoom,
                bindsDnsUplink = dnsCarrier && outboundTypes.size == outbounds.length() &&
                    isDnsUplinkGraph(outboundTypes.values, endpoints?.length() ?: 0),
            )
        }.getOrNull()
    }

    internal fun protectedTargetTag(config: JSONObject): String? {
        val route = config.optJSONObject("route") ?: return null
        val finalTag = route.optString("final").trim()
        if (!isSafeTag(finalTag)) return null
        val outbounds = config.optJSONArray("outbounds") ?: return null
        val finalIsDirect = (0 until outbounds.length()).any { index ->
            val outbound = outbounds.optJSONObject(index) ?: return@any false
            outbound.optString("tag") == finalTag && outbound.optString("type") == "direct"
        }
        if (!finalIsDirect) return finalTag

        smartAccessTarget(config)?.let { return it.tag }

        // Selective has a Direct default. Bind both startup and Core proof to
        // the exact owned HTTPS rule emitted by the catalog assembler, never
        // to an arbitrary unused VPN group. This survives _meta stripping.
        val dns = config.optJSONObject("dns") ?: return null
        return resolveProtectedTarget(finalTag, smartAccessRows(route.optJSONArray("rules")),
            smartAccessRows(dns.optJSONArray("rules")), smartAccessRows(dns.optJSONArray("servers")))
    }

    internal fun resolveProtectedTarget(finalTag: String, routeRules: List<Map<String, Any?>>,
        dnsRules: List<Map<String, Any?>>, dnsServers: List<Map<String, Any?>>,
    ): String? {
        val ownedDomains = setOf("api.pokrov.space", "app.pokrov.space")
        fun ownsBoundary(rule: Map<String, Any?>): Boolean = listOf("domain", "domain_suffix").any { key ->
            (rule[key] as? List<*>)?.any { it is String && it in ownedDomains } == true
        }
        fun exactDomains(rule: Map<String, Any?>): Set<*>? {
            val names = rule["domain"] as? List<*> ?: return null
            val unique = names.toSet()
            return unique.takeIf { names.size == unique.size &&
                (unique == setOf("api.pokrov.space") || unique == ownedDomains) }
        }
        val probeRule = routeRules.filter(::ownsBoundary).singleOrNull() ?: return null
        val routeDomains = exactDomains(probeRule) ?: return null
        if (probeRule.keys != setOf("domain", "network", "port", "action", "outbound") ||
            probeRule["network"] != "tcp" || probeRule["port"] != listOf(443) || probeRule["action"] != "route") return null
        val target = probeRule["outbound"] as? String ?: return null
        if (!isSafeTag(target) || target == finalTag) return null
        val probeDns = dnsRules.filter(::ownsBoundary).singleOrNull() ?: return null
        if (probeDns.keys != setOf("domain", "action", "server", "disable_cache", "rewrite_ttl") ||
            exactDomains(probeDns) != routeDomains || probeDns["action"] != "route" ||
            probeDns["disable_cache"] != true || probeDns["rewrite_ttl"] != 0) return null
        val dnsTag = probeDns["server"] as? String ?: return null
        if (!isSafeTag(dnsTag)) return null
        val resolver = dnsServers.singleOrNull { it["tag"] == dnsTag } ?: return null
        return target.takeIf { resolver["detour"] == target }
    }

    fun firstProviderQaTarget(configContent: String): AndroidCoreEgressProbeTarget? =
        runCatching { smartAccessTarget(JSONObject(configContent), firstProviderQa = true) }.getOrNull()

    fun smartAccessControlResolver(configContent: String, configuredResolver: String): String? =
        runCatching {
            val config = JSONObject(configContent)
            resolveSmartAccessControlResolver(smartAccessRows(config.optJSONArray("outbounds")),
                smartAccessRows(config.optJSONObject("dns")?.optJSONArray("servers")), configuredResolver)
        }.getOrNull()

    // A leased profile already chose the direct bootstrap DNS for every
    // SmartAccess resolver. The control worker must use that same DNS lane.
    internal fun resolveSmartAccessControlResolver(outbounds: List<Map<String, Any?>>,
        servers: List<Map<String, Any?>>, configuredResolver: String): String? {
        val leases = outbounds.filter { it["type"] == "pokrov-smart-access" }
        if (leases.isEmpty()) return configuredResolver
        val ids = leases.map { it["lease_id"] as? String ?: return null }
        if (ids.toSet().size != ids.size || ids.any { !it.matches(Regex("[a-f0-9]{32}")) }) return null
        val leaseDnsTags = ids.map { "pokrov-smart-access-dns-$it" }.toSet()
        val resolvers = leaseDnsTags.map { tag ->
            val server = servers.singleOrNull { it["tag"] == tag } ?: return null
            when (val resolver = server["domain_resolver"]) {
                is String -> resolver
                is Map<*, *> -> resolver["server"] as? String ?: return null
                else -> return null
            }
        }.toSet()
        val resolver = resolvers.singleOrNull() ?: return null
        val bootstrap = servers.singleOrNull { it["tag"] == resolver } ?: return null
        val detour = (bootstrap["detour"] as? String).orEmpty()
        if (!resolver.matches(Regex("[a-z0-9][a-z0-9._-]{0,63}")) ||
            resolver.startsWith("pokrov-smart-access-dns-") ||
            (detour.isNotEmpty() && outbounds.none { it["type"] == "direct" && it["tag"] == detour })) return null
        return resolver
    }

    private fun smartAccessTarget(config: JSONObject, firstProviderQa: Boolean = false): AndroidCoreEgressProbeTarget? {
        val route = config.optJSONObject("route") ?: return null
        val dns = config.optJSONObject("dns") ?: return null
        return resolveSmartAccessTarget(route.optString("final"),
            smartAccessRows(config.optJSONArray("outbounds")), smartAccessRows(route.optJSONArray("rules")),
            smartAccessRows(dns.optJSONArray("rules")), smartAccessRows(dns.optJSONArray("servers")), firstProviderQa)
    }

    private fun smartAccessRows(array: JSONArray?): List<Map<String, Any?>> =
        (0 until (array?.length() ?: 0)).mapNotNull { array?.optJSONObject(it) }.map(::smartAccessFields)

    // Project only the existing native rule/lease shapes. Matching stays pure
    // so the same graph binding is exercised without Android's JSON stubs.
    private fun smartAccessFields(row: JSONObject): Map<String, Any?> =
        row.keys().asSequence().associateWith { key ->
            when (val value = row.opt(key)) {
                is JSONArray -> (0 until value.length()).map { index ->
                    val item = value.opt(index)
                    if (key == "domains" && item is JSONObject) smartAccessFields(item) else item
                }
                is JSONObject -> if (key == "pokrov_catalog_window" || key == "tls" || key == "domain_resolver") smartAccessFields(value) else value
                else -> value
            }
        }

    internal fun resolveSmartAccessTarget(
        finalTag: String, outbounds: List<Map<String, Any?>>, routeRules: List<Map<String, Any?>>,
        dnsRules: List<Map<String, Any?>>, dnsServers: List<Map<String, Any?>>,
        firstProviderQa: Boolean = false,
    ): AndroidCoreEgressProbeTarget? {
        // The established owned VPN proof keeps precedence, including a
        // malformed partial boundary: it must not become a Smart proof.
        if (firstProviderQa) {
            if (outbounds.count { it["type"] == "pokrov-smart-access" } != 1 ||
                resolveProtectedTarget(finalTag, routeRules, dnsRules, dnsServers) == null) return null
        } else if ((routeRules + dnsRules).any { rule ->
                listOf("domain", "domain_suffix").any { key ->
                    (rule[key] as? List<*>)?.contains("api.pokrov.space") == true
                }
            }) return null
        val direct = outbounds.singleOrNull { it["tag"] == finalTag } ?: return null
        if (!isSafeTag(finalTag) || direct["type"] != "direct" ||
            (direct["detour"] as? String).orEmpty().isNotEmpty()) return null
        for (rule in routeRules) {
            val domainKey = if (rule.containsKey("domain")) "domain" else "domain_suffix"
            if (rule.keys != setOf(domainKey, "network", "port", "ip_version", "pokrov_catalog_window", "action", "outbound") ||
                rule["network"] != "tcp" || rule["port"] != listOf(443) || rule["ip_version"] != 4 ||
                rule["action"] != "route") continue
            val names = rule[domainKey] as? List<*> ?: continue
            val domain = names.singleOrNull() as? String ?: continue
            val window = rule["pokrov_catalog_window"] as? Map<*, *> ?: continue
            if (window.keys != setOf("issued_at", "expires_at", "lease_id", "lease_group", "service_id")) continue
            val lease = window["lease_id"] as? String ?: continue
            val group = window["lease_group"] as? List<*> ?: continue
            if (!lease.matches(Regex("[a-f0-9]{32}")) || group.firstOrNull() != lease ||
                group.size !in 1..16 || group.toSet().size != group.size ||
                group.any { it !is String || !it.matches(Regex("[a-f0-9]{32}")) } ||
                (window["service_id"] as? String).isNullOrBlank() ||
                (window["issued_at"] as? String).isNullOrBlank() ||
                (window["expires_at"] as? String).isNullOrBlank()) continue
            val tag = "pokrov-smart-access-$lease"
            if (rule["outbound"] != tag) continue
            val outbound = outbounds.singleOrNull { it["tag"] == tag } ?: continue
            val domains = outbound["domains"] as? List<*> ?: continue
            if (outbound["type"] != "pokrov-smart-access" || outbound["lease_id"] != lease ||
                (outbound["relay_addresses"] as? List<*>).isNullOrEmpty() ||
                !domains.contains(mapOf("name" to domain,
                    "match" to if (domainKey == "domain") "exact" else "suffix"))) continue
            val dnsTag = "pokrov-smart-access-dns-$lease"
            val matchingDns = dnsRules.any { dnsRule ->
                val dnsKeys = setOf(domainKey, "query_type", "pokrov_catalog_window", "action", "server", "disable_cache", "rewrite_ttl")
                (dnsRule.keys == dnsKeys ||
                    (dnsRule.keys == dnsKeys + "strategy" && dnsRule["strategy"] == "ipv4_only")) &&
                    dnsRule[domainKey] == names && dnsRule["query_type"] == listOf("A", "AAAA", "HTTPS", "SVCB") &&
                    dnsRule["pokrov_catalog_window"] == window && dnsRule["action"] == "route" &&
                    dnsRule["server"] == dnsTag && dnsRule["disable_cache"] == true && dnsRule["rewrite_ttl"] == 0
            }
            val resolver = dnsServers.singleOrNull { it["tag"] == dnsTag } ?: continue
            if (!matchingDns || !isDirectSmartAccessDoh(resolver, finalTag)) continue
            return AndroidCoreEgressProbeTarget(tag, AndroidCoreEgressProbeTargetKind.SMART_ACCESS)
        }
        return null
    }

    private fun isDirectSmartAccessDoh(server: Map<String, Any?>, directTag: String): Boolean {
        val detour = (server["detour"] as? String).orEmpty()
        if (detour.isNotEmpty() && detour != directTag) return false
        if ((server["tls"] as? Map<*, *>)?.get("insecure") == true) return false
        if (server["type"] == "https") {
            return !(server["server"] as? String).isNullOrBlank() &&
                (server["server_port"] == null || server["server_port"] == 443) &&
                (server["path"] == null || server["path"] == "" || server["path"] == "/dns-query")
        }
        if (server["type"] != null && server["type"] != "legacy") return false
        val uri = try { URI(server["address"] as? String ?: return false) } catch (_: Exception) { return false }
        return detour == directTag && uri.scheme == "https" && !uri.host.isNullOrBlank() &&
            uri.port in listOf(-1, 443) && uri.path == "/dns-query" &&
            uri.rawUserInfo == null && uri.rawQuery == null && uri.rawFragment == null
    }

    internal fun resolveFinalTarget(
        finalTag: String,
        outboundTypes: Map<String, String>,
        endpointTypes: Map<String, String>,
        pairedRoom: Boolean = false,
    ): AndroidCoreEgressProbeTarget? {
        if (!isSafeTag(finalTag)) {
            return null
        }
        val outboundType = outboundTypes[finalTag]
        if (outboundType != null) {
            // The paired VLESS path and HY2 both terminate at a protected leaf.
            return if (isSelectableGroupType(outboundType) || outboundType == "hysteria2" ||
                (pairedRoom && outboundType == "vless")) {
                AndroidCoreEgressProbeTarget(
                    tag = finalTag,
                    kind = AndroidCoreEgressProbeTargetKind.GROUP,
                )
            } else {
                null
            }
        }
        val endpointType = endpointTypes[finalTag] ?: return null
        return if (isProbeableEndpointType(endpointType)) {
            AndroidCoreEgressProbeTarget(
                tag = finalTag,
                kind = AndroidCoreEgressProbeTargetKind.ENDPOINT,
                // Closed owner labs retain the Android TUN long enough to
                // expose packet evidence. The TUN remains the fail-closed
                // boundary while the UI reports degraded egress.
                keepRuntimeOnFailure = endpointType.trim().equals("awg", ignoreCase = true),
                captureSafeFailureCategory = endpointType.trim().equals(
                    "awg",
                    ignoreCase = true,
                ),
            )
        } else {
            null
        }
    }

    fun finalGroupTag(configContent: String): String? =
        finalTarget(configContent)
            ?.takeIf { it.kind == AndroidCoreEgressProbeTargetKind.GROUP }
            ?.tag

    fun probe(
        target: AndroidCoreEgressProbeTarget,
        server: Any? = null,
        periodicCancellation: RuntimeProbeCancellation? = null,
        periodicTimeoutMillis: Int = target.periodicTimeoutMillis,
        onFailure: ((String, String) -> Unit)? = null,
    ): AndroidCoreEgressProbeResult {
        if (!isSafeTag(target.tag)) {
            onFailure?.invoke("target_unavailable", "none")
            return AndroidCoreEgressProbeResult.UNAVAILABLE
        }
        // Periodic checks use one Core deadline, without startup readiness,
        // retry or diagnostic-log waits.
        if (periodicCancellation != null) {
            return resultFromCore(server, target, periodicCancellation, onFailure, periodicTimeoutMillis)
        }
        if (!target.captureSafeFailureCategory) return resultFromCore(server, target, onFailure = onFailure)

        // The command stream is diagnostic only. It cannot settle health.
        val handler = ProbeHandler()
        val options = CommandClientOptions().apply { addCommand(Libbox.CommandLog) }
        val client = Libbox.newCommandClient(handler, options)
        val captureReady = runCatching {
            client.connect()
            handler.awaitInitialLogBatch()
        }.getOrDefault(false)
        return try {
            handler.arm()
            val result = resultFromCore(server, target, onFailure = onFailure)
            if (captureReady && result.isCompletedFailure) {
                handler.awaitSafeFailureCategory()
            }
            result
        } finally {
            runCatching { client.disconnect() }
        }
    }

    internal fun resultFromCore(
        server: Any?,
        target: AndroidCoreEgressProbeTarget,
        periodicCancellation: RuntimeProbeCancellation? = null,
        onFailure: ((String, String) -> Unit)? = null,
        periodicTimeoutMillis: Int = target.periodicTimeoutMillis,
    ): AndroidCoreEgressProbeResult {
        if (server == null || !isSafeTag(target.tag)) {
            onFailure?.invoke(if (server == null) "runtime_unavailable" else "target_unavailable", "none")
            return AndroidCoreEgressProbeResult.UNAVAILABLE
        }
        return try {
            val result = if (periodicCancellation != null) {
                server.javaClass.getMethod("probeRuntimeEgress", String::class.java,
                    Int::class.javaPrimitiveType, RuntimeProbeCancellation::class.java)
                    .invoke(server, target.tag, periodicTimeoutMillis, periodicCancellation)
            } else {
                val methodName = if (target.kind == AndroidCoreEgressProbeTargetKind.ENDPOINT) {
                    "probeEndpoint"
                } else {
                    "probeSelectedOutbound"
                }
                server.javaClass.getMethod(methodName, String::class.java).invoke(server, target.tag)
            }
            // Each synchronous result belongs to this captured server and call.
            // Old artifacts cannot prove health through an unrelated cache/event.
            when (result) {
                true -> AndroidCoreEgressProbeResult.HEALTHY
                false -> AndroidCoreEgressProbeResult.FAILED
                else -> {
                    onFailure?.invoke("other", "none")
                    AndroidCoreEgressProbeResult.UNAVAILABLE
                }
            }
        } catch (error: InvocationTargetException) {
            safeFailureDiagnostic(error).let { onFailure?.invoke(it.first, it.second) }
            // Core ProbeError.Error() exposes only these closed stage strings.
            // Never publish or infer a cause from arbitrary exception text.
            when (error.targetException?.message) {
                "context deadline exceeded" -> if (periodicCancellation != null) {
                    AndroidCoreEgressProbeResult.TIMED_OUT
                } else {
                    AndroidCoreEgressProbeResult.UNAVAILABLE
                }
                "URL probe connection failed" -> AndroidCoreEgressProbeResult.CONNECT_FAILED
                "URL probe DNS resolution failed" -> AndroidCoreEgressProbeResult.DNS_FAILED
                "URL probe TLS negotiation failed" -> AndroidCoreEgressProbeResult.TLS_FAILED
                "Smart Access lease expired" -> if (target.kind == AndroidCoreEgressProbeTargetKind.SMART_ACCESS) {
                    AndroidCoreEgressProbeResult.SMART_ACCESS_LEASE_EXPIRED
                } else {
                    AndroidCoreEgressProbeResult.UNAVAILABLE
                }
                "URL probe response failed", "URL probe failed" -> AndroidCoreEgressProbeResult.FAILED
                else -> AndroidCoreEgressProbeResult.UNAVAILABLE
            }
        } catch (error: Throwable) {
            safeFailureDiagnostic(error).let { onFailure?.invoke(it.first, it.second) }
            AndroidCoreEgressProbeResult.UNAVAILABLE
        }
    }

    /** A single-child selector cannot restore a different cached member. */
    internal fun unambiguousProtocol(targetTag: String, outboundTypes: Map<String, String>,
        endpointTypes: Map<String, String>, selectorMembers: Map<String, List<String>>,
    ): String {
        var tag = targetTag
        val visited = mutableSetOf<String>()
        while (visited.add(tag)) {
            when (val type = outboundTypes[tag] ?: endpointTypes[tag]) {
                "vless", "hysteria2", "awg", "warp" -> return type
                "selector" -> tag = selectorMembers[tag]?.singleOrNull() ?: return "unknown"
                else -> return "unknown"
            }
        }
        return "unknown"
    }

    internal fun vlessCarrierType(targetTag: String, outboundTypes: Map<String, String>,
        outboundDetours: Map<String, String>, selectorMembers: Map<String, List<String>>,
    ): String? {
        var tag = targetTag
        val visited = mutableSetOf<String>()
        while (visited.add(tag)) {
            when (outboundTypes[tag]) {
                "selector", "urltest" -> tag = selectorMembers[tag]?.singleOrNull() ?: return null
                "vless" -> return outboundDetours[tag]?.let { outboundTypes[it] }
                else -> return null
            }
        }
        return null
    }

    // The shared platform callback has no outbound identity. Allow binding only
    // when the graph has one VLESS DNS carrier and no other protected handler.
    internal fun isDnsUplinkGraph(outboundTypes: Collection<String>, endpointCount: Int): Boolean {
        val allowed = setOf("selector", "vless", "dnstt", "slipstream", "direct", "block", "dns")
        return endpointCount == 0 && outboundTypes.count { it == "selector" } == 1 &&
            outboundTypes.count { it == "vless" } == 1 &&
            outboundTypes.count { it == "dnstt" || it == "slipstream" } == 1 &&
            outboundTypes.all { it in allowed }
    }

    /** Exact Core strings and standard class categories only; never raw error text. */
    internal fun safeFailureDiagnostic(error: Throwable): Pair<String, String> {
        val cause = if (error is InvocationTargetException) error.targetException ?: error else error
        val code = when (cause.message) {
            "context deadline exceeded" -> "deadline"
            "context canceled" -> "cancelled"
            "selected route probe unavailable", "runtime egress probe unavailable",
            "endpoint probe unavailable" -> "runtime_unavailable"
            "selected route probe target unavailable", "endpoint probe target unavailable",
            "endpoint probe target unsupported" -> "target_unavailable"
            "URL probe connection failed" -> "connect_failed"
            "URL probe DNS resolution failed" -> "dns_failed"
            "URL probe TLS negotiation failed" -> "tls_failed"
            "URL probe response failed", "URL probe failed" -> "response_failed"
            else -> if (cause is ReflectiveOperationException || cause is LinkageError ||
                cause is SecurityException) "reflection_unavailable" else "other"
        }
        val errorType = when (cause) {
            is NoSuchMethodException -> "no_such_method"
            is IllegalAccessException -> "illegal_access"
            is SecurityException -> "security"
            is LinkageError -> "linkage"
            is IllegalStateException -> "illegal_state"
            is InterruptedException -> "interrupted"
            else -> if (cause.javaClass == Exception::class.java) "exception" else "other"
        }
        return code to errorType
    }

    /** Observe the existing group stream in parallel; health never waits for it. */
    fun observeSelection(scope: AndroidLifecycleTaskScope, configContent: String,
        target: AndroidCoreEgressProbeTarget, isCurrent: () -> Boolean,
        publish: (Boolean?, String) -> Unit,
    ): () -> Unit {
        val defaults = mutableMapOf<String, String>()
        val outbounds = JSONObject(configContent).optJSONArray("outbounds")
        for (index in 0 until (outbounds?.length() ?: 0)) {
            val outbound = outbounds?.optJSONObject(index) ?: continue
            if (outbound.optString("type") == "selector") {
                defaults[outbound.optString("tag")] = outbound.optString("default")
                    .ifBlank { outbound.optJSONArray("outbounds")?.optString(0).orEmpty() }
            }
        }
        if (target.tag !in defaults) return {}
        val stopped = AtomicBoolean(false)
        val connected = AtomicBoolean(false)
        var close: () -> Unit = {}
        val handler = ProbeHandler { iterator ->
            if (!stopped.get() && isCurrent()) {
                val selected = mutableMapOf<String, String>()
                val types = mutableMapOf<String, String>()
                while (iterator.hasNext()) {
                    val group = iterator.next()
                    selected[group.tag] = group.selected
                    val items = group.items
                    while (items.hasNext()) {
                        val item = items.next()
                        types[item.tag] = item.type
                    }
                }
                val receipt = selectionDiagnostic(target.tag, defaults, selected, types)
                if (receipt != null && stopped.compareAndSet(false, true)) {
                    try { if (isCurrent()) publish(receipt.first, receipt.second) } finally { close() }
                }
            }
        }
        val client = Libbox.newCommandClient(handler,
            CommandClientOptions().apply { addCommand(Libbox.CommandGroup) })
        close = { stopped.set(true); if (connected.get()) runCatching { client.disconnect() }; Unit }
        scope.onCancel(close)
        if (!scope.execute {
            try {
                if (!stopped.get() && isCurrent()) { client.connect(); connected.set(true) }
            }
            catch (_: Throwable) { close() }
            finally { if (stopped.get() || !isCurrent()) close() }
        }) close()
        return close
    }

    internal fun selectionDiagnostic(root: String, defaults: Map<String, String>,
        selected: Map<String, String>, types: Map<String, String>,
    ): Pair<Boolean?, String>? {
        if (root !in selected || root !in defaults) return null
        var tag = root
        var matches = true
        val visited = mutableSetOf<String>()
        while (tag in selected) {
            if (!visited.add(tag)) return null
            val next = selected.getValue(tag)
            defaults[tag]?.let { matches = matches && it == next }
            tag = next
        }
        if (types[tag] in setOf("selector", "urltest")) return null to "unknown"
        val protocol = types[tag]?.takeIf { it in setOf("vless", "hysteria2", "awg", "warp", "direct", "block", "dns") }
            ?: "unknown"
        return matches to protocol
    }

    internal fun isSafeTag(value: String): Boolean =
        value.isNotBlank() &&
            value.length <= MAX_TAG_LENGTH &&
            value.none { it.isISOControl() }

    internal fun isSelectableGroupType(value: String): Boolean =
        value.trim().lowercase() in SELECTABLE_TYPES

    internal fun isProbeableEndpointType(value: String): Boolean =
        value.trim().lowercase() in PROBEABLE_ENDPOINT_TYPES

    internal fun resolveSelectedOutbound(
        groups: Map<String, AndroidCoreEgressProbeGroupSnapshot>,
        rootGroupTag: String,
    ): AndroidCoreEgressProbeSelection? {
        var currentGroupTag = rootGroupTag
        val visited = mutableSetOf<String>()
        while (visited.add(currentGroupTag)) {
            val group = groups[currentGroupTag] ?: return null
            val selected = group.selected
            if (selected.isBlank() || !group.items.containsKey(selected)) {
                return null
            }
            if (groups.containsKey(selected)) {
                currentGroupTag = selected
                continue
            }
            return AndroidCoreEgressProbeSelection(
                groupTag = currentGroupTag,
                outboundTag = selected,
                sample = group.items[selected],
            )
        }
        return null
    }

    private class ProbeHandler(private val onGroups: ((OutboundGroupIterator) -> Unit)? = null) : CommandClientHandler {
        private val initialLogBatchLatch = CountDownLatch(1)
        private val safeFailureCategoryLatch = CountDownLatch(1)
        @Volatile private var armed = false

        fun awaitInitialLogBatch(): Boolean =
            initialLogBatchLatch.await(INITIAL_LOG_BATCH_TIMEOUT_MILLIS, TimeUnit.MILLISECONDS)

        fun arm() { armed = true }

        fun awaitSafeFailureCategory() {
            safeFailureCategoryLatch.await(SAFE_FAILURE_CATEGORY_TIMEOUT_MILLIS, TimeUnit.MILLISECONDS)
        }

        override fun writeGroups(groups: OutboundGroupIterator) { onGroups?.invoke(groups) }
        override fun clearLogs() = Unit
        override fun connected() = Unit
        override fun disconnected(message: String) = Unit
        override fun initializeClashMode(modes: StringIterator, currentMode: String) = Unit
        override fun setDefaultLogLevel(level: Int) = Unit
        override fun updateClashMode(newMode: String) = Unit
        override fun writeConnectionEvents(events: ConnectionEvents) = Unit
        override fun writeStatus(status: StatusMessage) = Unit
        override fun writeLogs(logs: LogIterator) {
            val armedForCurrentProbe = armed
            while (logs.hasNext()) {
                val message = logs.next().message
                if (!armedForCurrentProbe) continue
                val diagnostic = AndroidRuntimeLogClassifier.parseAwgEgressProbeDiagnostic(message) ?: continue
                AndroidRuntimeState.recordAwgSafeDiagnostic(diagnostic)
                safeFailureCategoryLatch.countDown()
            }
            initialLogBatchLatch.countDown()
        }
    }

    internal fun isHealthySample(time: Long, delay: Int): Boolean =
        time > 0L && delay in 1 until URL_TEST_TIMEOUT_DELAY

    internal fun urlTestTimeMillis(unixSeconds: Long): Long =
        if (unixSeconds in 1..Long.MAX_VALUE / 1_000L) unixSeconds * 1_000L else 0L

    internal const val PERIODIC_TIMEOUT_MILLIS = 3_000
    internal const val PERIODIC_CONFIRMATION_TIMEOUT_MILLIS = 7_000
    internal const val DNS_PERIODIC_TIMEOUT_MILLIS = 15_000
    private const val MAX_TAG_LENGTH = 128
    private const val URL_TEST_TIMEOUT_DELAY = 65_535
    private const val INITIAL_LOG_BATCH_TIMEOUT_MILLIS = 2_500L
    private const val SAFE_FAILURE_CATEGORY_TIMEOUT_MILLIS = 750L
    private val SELECTABLE_TYPES = setOf("selector", "urltest")
    private val PROBEABLE_ENDPOINT_TYPES = setOf("warp", "awg")
}
