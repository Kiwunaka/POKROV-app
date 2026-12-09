package space.pokrov.pokrov_android_shell

import android.content.Context
import android.net.DnsResolver
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.SystemClock
import org.json.JSONObject
import space.pokrov.core.libbox.CommandServer
import space.pokrov.core.libbox.Libbox
import java.net.InetAddress
import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

internal data class LocalDpiVpnOutbound(
    val tag: String,
    val type: String,
    val detour: String = "",
    val upstreamTag: String = "",
    val children: List<String> = emptyList(),
    val tlsSecure: Boolean = false,
    val defaultTag: String = "",
)

internal fun localDpiSecureTls(enabled: Any?, insecure: Any?): Boolean =
    enabled == true && (insecure == null || insecure == false)

/** Inspect the transport behind a lease, but keep the lease as the fallback. */
internal fun localDpiVpnFallback(
    outbounds: List<LocalDpiVpnOutbound>, tag: String, onFailure: (String) -> Unit = {},
): String? {
    fun rejected(reason: String): Boolean { onFailure(reason); return false }
    fun protected(candidate: String, visiting: Set<String>, missing: String): Boolean {
        if (candidate in visiting) return rejected("fallback=cycle")
        val outbound = outbounds.singleOrNull { it.tag == candidate }
            ?: return rejected(if (outbounds.any { it.tag == candidate }) "fallback=duplicate_target" else missing)
        val visited = visiting + candidate
        if (outbound.type == "vless" && !outbound.tlsSecure) return rejected("fallback=tls_unverified")
        if (outbound.detour.isNotEmpty()) {
            val targets = outbounds.filter { it.tag == outbound.detour }
            if (targets.isEmpty()) return rejected("fallback=detour_target_missing")
            if (targets.size != 1) return rejected("fallback=detour_target_duplicate")
            val target = targets.single()
            if (target.type == "direct") return rejected("fallback=detour_direct")
            if (outbound.type != "vless" || target.type != "vless") return rejected("fallback=detour_other")
            if (!protected(outbound.detour, visited, "fallback=detour_target_missing")) return false
        }
        return when (outbound.type) {
            "vless", "hysteria2", "wireguard", "awg" -> true
            "pokrov-ats-lease" -> protected(outbound.upstreamTag, visited, "fallback=lease_target_missing")
            "selector", "urltest", "pokrov-youtube" -> if (outbound.children.isEmpty()) rejected("fallback=empty_group") else
                outbound.children.all { protected(it, visited, "fallback=group_target_missing") }
            "direct" -> rejected("fallback=type_direct")
            "block" -> rejected("fallback=type_block")
            "dns" -> rejected("fallback=type_dns")
            "naive" -> rejected("fallback=type_naive")
            "pokrov-smart-access" -> rejected("fallback=type_smart_access")
            "" -> rejected("fallback=type_empty")
            else -> rejected("fallback=type_other")
        }
    }
    return tag.takeIf { protected(it, emptySet(), "fallback=root_target_missing") }
}

private val smartSafeLocalDpiServices = setOf("youtube", "discord", "instagram", "threads")

private fun localDpiPrimaryPath(outbounds: List<LocalDpiVpnOutbound>, finalTag: String): String? {
    var tag = finalTag
    repeat(outbounds.size) {
        val route = outbounds.singleOrNull { it.tag == tag } ?: return null
        if (route.type != "selector" && route.type != "urltest") return tag
        tag = route.defaultTag.ifEmpty { route.children.firstOrNull() ?: return null }
        if (tag !in route.children) return null
    }
    return null
}

internal fun localDpiModeAllows(mode: String, services: Set<String>, finalTag: String,
                                outbounds: List<LocalDpiVpnOutbound>, onFallbackRejected: (String) -> Unit = {}): Boolean = when (mode) {
    "selective" -> outbounds.singleOrNull { it.tag == finalTag }?.let {
        it.type == "direct" && it.detour.isEmpty()
    } == true
    "smart_safe" -> services.isNotEmpty() && smartSafeLocalDpiServices.containsAll(services) &&
        localDpiVpnFallback(outbounds, finalTag, onFallbackRejected) != null
    "full" -> services.isNotEmpty() && setOf("youtube", "discord").containsAll(services) &&
        localDpiVpnFallback(outbounds, finalTag, onFallbackRejected) != null
    else -> false
}

/** One global ByeDPI child, restricted to signed service routes of one profile. */
internal class AndroidLocalDpiAdmission private constructor(
    private val context: Context,
    private val child: AndroidLifecycleTaskScope,
    private val ownerCurrent: () -> Boolean,
    private val protect: (Int) -> Boolean,
    private val handler: Handler,
    private val metadata: JSONObject,
    private val services: Map<String, String>,
    private val tags: Map<String, String>,
    private val networkHandle: Long,
    private val networkGeneration: Long,
    private val issued: Instant,
    private val expires: Instant,
    private val ttlDeadline: Long,
    private val proofBudgetMillis: () -> Int,
) : AutoCloseable {
    private val strategyOwner = Any()
    private val strategyLock = Any()
    private var strategyFailed = false
    private val strategyOrder = AndroidByeDpiRuntime.strategyOrder(networkHandle)
    @Volatile private var runtime: AndroidByeDpiRuntime? = null
    @Volatile private var holders: AndroidLocalDpiHolders? = null
    @Volatile private var switchingStrategy = false
    private val expiry = Runnable { close() }

    private fun recordDiagnostic(code: String) = AndroidOperationalJournal.recordLocalDpi(child.generation, code)

    private fun current(): Boolean {
        val now = Instant.now()
        return child.isActive() && ownerCurrent() &&
            AndroidDefaultNetworkMonitor.contextGeneration() == networkGeneration &&
            !now.isBefore(issued) && now.isBefore(expires) && SystemClock.elapsedRealtime() < ttlDeadline
    }

    private fun start(strategy: AndroidByeDpiStrategy, port: Int = 0): AndroidByeDpiRuntime = try {
        AndroidByeDpiRuntime.startUnproven(context, child, ::current, protect, strategy, port) { failed ->
            if (!switchingStrategy) {
                if (failed) forgetStrategy()
                holders?.close()
            }
        }
    } catch (failure: Exception) {
        recordDiagnostic("native_start=failed")
        throw failure
    }

    private fun forgetStrategy() = synchronized(strategyLock) {
        strategyFailed = true
        AndroidByeDpiRuntime.forgetStrategy(networkHandle, strategyOwner)
    }

    fun publish(server: CommandServer, serverCurrent: () -> Boolean) {
        val captured = AndroidLocalDpiHolders(
            { current() && serverCurrent() },
            server::readLocalDpiAdmissionID, server::admitLocalDpiAdmission,
            { server.withdrawLocalDpiAdmission(it) },
            server::readLocalDpiObservation,
            ::forgetStrategy,
        )
        holders = captured
        child.onCancel(captured::close)
        if (!runCatching { captured.capture(tags) }.getOrDefault(false)) {
            recordDiagnostic("holder_capture=failed")
            close()
            return
        }
        recordDiagnostic("holder_capture=ok")
        if (!child.execute {
            val started = SystemClock.elapsedRealtime()
            val budget = proofBudgetMillis()
            fun remaining(): Int = minOf(proofBudgetMillis(),
                (budget - (SystemClock.elapsedRealtime() - started)).toInt())
            try {
                for ((index, strategy) in strategyOrder.withIndex()) {
                    if (!current() || !serverCurrent() || remaining() <= 0) break
                    if (index != 0) {
                        // All holders remain dormant; the second strategy keeps
                        // the already configured loopback port and identities.
                        check(!captured.hasAdmission())
                        val port = runtime!!.unprovenSocksPort
                        switchingStrategy = true
                        try { runtime!!.close(); runtime = start(strategy, port) }
                        finally { switchingStrategy = false }
                    }
                    val deadline = SystemClock.elapsedRealtime() + remaining() / (strategyOrder.size - index)
                    fun attemptRemaining() = minOf(remaining(), (deadline - SystemClock.elapsedRealtime()).toInt())
                    for ((serviceIndex, entry) in services.entries.withIndex()) {
                        val remainingForService = attemptRemaining() / (services.size - serviceIndex)
                        if (!current() || !serverCurrent() || remainingForService <= 0) break
                        val (service, host) = entry
                        val serviceDeadline = SystemClock.elapsedRealtime() + remainingForService
                        fun serviceRemaining() = minOf(attemptRemaining(),
                            (serviceDeadline - SystemClock.elapsedRealtime()).toInt())
                        val passed = captured.publish(service) {
                            // Repeat original signature/scope/TTL verification
                            // after Core start, immediately before any proof.
                            when {
                                !verifyAuthority(metadata, service, host) -> {
                                    recordDiagnostic("proof=authority_rejected")
                                    false
                                }
                                !current() || !serverCurrent() -> {
                                    recordDiagnostic("proof=scope_inactive")
                                    false
                                }
                                else -> {
                                    val address = resolve(host, ::serviceRemaining)
                                    if (address == null) {
                                        recordDiagnostic("proof=address_unavailable")
                                        false
                                    } else {
                                        runtime!!.proveService(host, address, ::serviceRemaining,
                                            service == "youtube" && host == "www.youtube.com")
                                    }
                                }
                            }
                        }
                        if (!passed) {
                            recordDiagnostic("proof=not_admitted")
                        } else if (!runtime!!.markAdmitted()) {
                            recordDiagnostic("proof=owner_changed")
                            captured.withdrawService(service)
                        } else {
                            recordDiagnostic("proof=admitted")
                        }
                    }
                    if (captured.hasAdmission()) {
                        synchronized(strategyLock) {
                            if (!strategyFailed) AndroidByeDpiRuntime.rememberStrategy(networkHandle, strategy, strategyOwner)
                        }
                        return@execute
                    }
                }
                recordDiagnostic("proof=exhausted")
                close()
            } catch (_: Exception) {
                recordDiagnostic("proof=exception")
                close()
            }
        }) {
            recordDiagnostic("proof=worker_unavailable")
            close()
        }
    }

    fun withdrawService(service: String) { holders?.withdrawService(service) }

    fun observationSummary(): String? = holders?.observationSummary()

    fun recordFinalObservation() {
        holders?.finalObservation()?.let {
            AndroidOperationalJournal.recordLocalDpi(child.generation, AndroidLocalDpiDiagnostic.sessionEnd(it))
        }
    }

    private fun resolve(host: String, remaining: () -> Int): InetAddress? {
        if (!current() || remaining() <= 0) return null
        val signal = CancellationSignal()
        val ready = CountDownLatch(1)
        val address = AtomicReference<InetAddress?>()
        child.onCancel { signal.cancel(); ready.countDown() }
        try {
            DnsResolver.getInstance().query(AndroidDefaultNetworkMonitor.require(), host,
                AndroidResolverPolicy.QUERY_FLAGS, Executor { it.run() }, signal,
                object : DnsResolver.Callback<Collection<InetAddress>> {
                    override fun onAnswer(answer: Collection<InetAddress>, rcode: Int) {
                        if (rcode == 0 && !signal.isCanceled) address.set(answer.firstOrNull(::publicAddress))
                        ready.countDown()
                    }
                    override fun onError(error: DnsResolver.DnsException) { ready.countDown() }
                })
            return if (ready.await(remaining().coerceAtLeast(0).toLong(), TimeUnit.MILLISECONDS) && current()) address.get() else null
        } finally { signal.cancel() }
    }

    override fun close() { child.close() }

    companion object {
        private val modeVerifier by lazy {
            try {
                Libbox::class.java.getMethod("verifyLocalDpiCatalogMode",
                    String::class.java, String::class.java, String::class.java, String::class.java,
                    java.lang.Long.TYPE, java.lang.Long.TYPE, String::class.java, String::class.java,
                    String::class.java, String::class.java)
            } catch (_: NoSuchMethodException) { null }
        }

        private fun verifyAuthority(metadata: JSONObject, service: String, host: String): Boolean {
            val envelope = metadata.getString("catalog_envelope")
            val keys = JSONObject().put(BuildConfig.POKROV_ROUTING_CATALOG_KEY_ID,
                BuildConfig.POKROV_ROUTING_CATALOG_PUBLIC_KEY_B64).toString()
            val audience = BuildConfig.POKROV_ROUTING_CATALOG_AUDIENCE
            val digest = metadata.getString("catalog_sha256")
            val revision = metadata.getLong("revision")
            val securityRevision = metadata.getLong("security_revision")
            val accessState = metadata.getString("access_state")
            val mode = metadata.getString("mode")
            val verifier = modeVerifier
            if (verifier == null) return mode == "selective" && Libbox.verifyLocalDpiCatalog(
                envelope, keys, audience, digest, revision, securityRevision, service, host, accessState)
            return verifier.invoke(null, envelope, keys, audience, digest, revision, securityRevision,
                service, host, accessState, mode) == true
        }

        private fun publicAddress(address: InetAddress): Boolean =
            !address.isAnyLocalAddress && !address.isLoopbackAddress && !address.isLinkLocalAddress &&
                !address.isSiteLocalAddress && !address.isMulticastAddress &&
                !(address.address.size == 16 && (address.address[0].toInt() and 0xfe) == 0xfc)

        fun prepare(context: Context, config: JSONObject, metadata: JSONObject?, parent: AndroidLifecycleTaskScope,
                    ownsProfile: () -> Boolean, protect: (Int) -> Boolean, handler: Handler,
                    proofBudgetMillis: () -> Int, onNaiveFallback: () -> Unit): AndroidLocalDpiAdmission? {
            fun unavailable(code: String): AndroidLocalDpiAdmission? {
                AndroidOperationalJournal.recordLocalDpi(parent.generation, code)
                return null
            }
            if (metadata == null) return null
            if (!BuildConfig.POKROV_ROUTING_CATALOG_ENABLED) return unavailable("prepare=build_disabled")
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return unavailable("prepare=android_unsupported")
            if (BuildConfig.POKROV_ROUTING_CATALOG_KEY_ID.isEmpty() ||
                BuildConfig.POKROV_ROUTING_CATALOG_PUBLIC_KEY_B64.isEmpty()) return unavailable("prepare=pin_missing")
            var result: AndroidLocalDpiAdmission? = null
            var failureCode = "prepare=core_exception"
            try {
                if (Libbox.localDpiAdmissionVersion() != 1) return unavailable("prepare=core_unsupported")
                val mode = metadata.getString("mode")
                if (mode !in setOf("selective", "smart_safe", "full") || metadata.getString("platform") != "android")
                    return unavailable("prepare=metadata_scope")
                if (!ownsProfile()) return unavailable("prepare=owner_changed")
                failureCode = "prepare=config_exception"
                val route = config.getJSONObject("route")
                val outbounds = config.getJSONArray("outbounds")
                val vpnOutbounds = (0 until outbounds.length()).mapNotNull(outbounds::optJSONObject).map { outbound ->
                    val children = outbound.optJSONArray("outbounds")
                    val tls = outbound.optJSONObject("tls")
                    val insecure = if (tls == null || tls.isNull("insecure")) null else tls.opt("insecure")
                    LocalDpiVpnOutbound(outbound.optString("tag"), outbound.optString("type"),
                        outbound.optString("detour"), outbound.optString("upstream_tag"),
                        if (children == null) emptyList() else (0 until children.length()).map(children::getString),
                        localDpiSecureTls(tls?.opt("enabled"), insecure), outbound.optString("default"))
                }
                val wanted = metadata.getJSONObject("services")
                val serviceIDs = wanted.keys().asSequence().toSet()
                val finalTag = route.optString("final")
                fun reportFallback(reason: String) {
                    AndroidOperationalJournal.recordLocalDpi(parent.generation, reason)
                    if (reason == "fallback=type_naive") onNaiveFallback()
                }
                if (!localDpiModeAllows(mode, serviceIDs, finalTag, vpnOutbounds, ::reportFallback))
                    return unavailable("prepare=mode_scope")
                if ((config.optJSONArray("endpoints")?.length() ?: 0) != 0) return unavailable("prepare=endpoints_present")
                failureCode = "prepare=envelope_exception"
                val source = JSONObject(metadata.getString("catalog_envelope")).getJSONObject("payload")
                val sourceServices = source.getJSONArray("services")
                // A host used by two signed services keeps its ordinary VPN rule,
                // even when just one of them is selected for local DPI.
                val domainOwners = mutableMapOf<Pair<String, String>, MutableSet<String>>()
                for (index in 0 until sourceServices.length()) {
                    val service = sourceServices.getJSONObject(index)
                    val domains = service.getJSONArray("domains")
                    for (domainIndex in 0 until domains.length()) {
                        val domain = domains.getJSONObject(domainIndex)
                        val key = domain.getString("match") to domain.getString("name")
                        domainOwners.getOrPut(key) { mutableSetOf() }.add(service.getString("service_id"))
                    }
                }
                val controls = linkedMapOf<String, String>()
                val tags = linkedMapOf<String, String>()
                val replacements = mutableListOf<Pair<JSONObject, String>>()
                val fallbacks = linkedMapOf<String, String>()
                val rules = route.getJSONArray("rules")
                for (service in wanted.keys().asSequence().toList().sorted()) {
                    failureCode = "prepare=authority_exception"
                    val host = wanted.getString(service)
                    if (!verifyAuthority(metadata, service, host)) {
                        AndroidOperationalJournal.recordLocalDpi(parent.generation, "prepare=authority_rejected")
                        continue
                    }
                    if (domainOwners["exact" to host]?.singleOrNull() != service) continue
                    failureCode = "prepare=rules_exception"
                    val original = (0 until sourceServices.length()).map(sourceServices::getJSONObject)
                        .single { it.getString("service_id") == service }
                    val domains = original.getJSONArray("domains")
                    val tag = "pokrov-local-dpi-$service"
                    if ((0 until outbounds.length()).any { outbounds.optJSONObject(it)?.optString("tag") == tag })
                        return unavailable("prepare=outbound_collision")
                    var controlInScope = false
                    for (index in 0 until rules.length()) {
                        val rule = rules.optJSONObject(index) ?: continue
                        val window = rule.optJSONObject("pokrov_catalog_window") ?: continue
                        if (window.optString("service_id") != service || rule.optString("action") != "route" ||
                            window.optString("issued_at") != source.getString("issued_at") ||
                            window.optString("expires_at") != source.getString("expires_at") || window.has("lease_id")) continue
                        val suffix = rule.has("domain_suffix")
                        if (mode == "smart_safe" && (window.has("lease_group") ||
                            rule.has("invert") && rule.opt("invert") != false ||
                            rule.has(if (suffix) "domain" else "domain_suffix") ||
                            rule.has("domain_regex") || rule.has("domain_keyword") || rule.has("ip_cidr") ||
                            rule.has("ip_is_private") || rule.has("rule_set"))) continue
                        val names = rule.optJSONArray(if (suffix) "domain_suffix" else "domain") ?: continue
                        if (names.length() != 1) continue
                        val name = names.getString(0)
                        val match = if (suffix) "suffix" else "exact"
                        if (domainOwners[match to name]?.singleOrNull() != service || !(0 until domains.length()).any {
                            val domain = domains.getJSONObject(it)
                            domain.getString("name") == name && !domain.getBoolean("shared") &&
                                domain.getString("match") == match
                        }) continue
                        val vpn = localDpiVpnFallback(vpnOutbounds, rule.optString("outbound"), ::reportFallback)
                            ?: return unavailable("prepare=fallback_unprotected")
                        if (fallbacks[service] != null && fallbacks[service] != vpn)
                            return unavailable("prepare=fallback_conflict")
                        val group = vpnOutbounds.singleOrNull { it.tag == vpn && it.type == "pokrov-youtube" }
                        if (group != null && (service != "youtube" || group.children.size < 2))
                            return unavailable("prepare=fallback_mismatch")
                        val matchesFinal = if (group == null) vpn == finalTag
                            else group.children.first() == localDpiPrimaryPath(vpnOutbounds, finalTag)
                        if (mode != "selective" && !matchesFinal)
                            return unavailable("prepare=fallback_mismatch")
                        fallbacks[service] = vpn
                        controlInScope = controlInScope || !suffix && name == host
                        replacements.add(rule to tag)
                    }
                    if (mode != "selective" && !controlInScope) return unavailable("prepare=control_scope")
                    if (fallbacks.containsKey(service)) { controls[service] = host; tags[service] = tag }
                }
                if (controls.isEmpty()) return unavailable("prepare=no_matching_rules")
                failureCode = "prepare=network_exception"
                val network = AndroidDefaultNetworkMonitor.localDpiNetwork()
                    ?: return unavailable("prepare=network_unavailable")
                val issued = Instant.parse(source.getString("issued_at"))
                val expires = Instant.parse(source.getString("expires_at"))
                val ttl = expires.toEpochMilli() - System.currentTimeMillis()
                if (ttl <= 0) return unavailable("prepare=catalog_expired")
                val child = AndroidLifecycleTaskScope(parent.generation, "pokrov-dpi", 1)
                parent.onCancel(child::close)
                val admission = AndroidLocalDpiAdmission(context, child, ownsProfile, protect, handler,
                    metadata, controls, tags, network.first, network.second, issued, expires,
                    SystemClock.elapsedRealtime() + ttl, proofBudgetMillis)
                result = admission
                child.onCancel { admission.holders?.close() }
                val networkObservation = AndroidDefaultNetworkMonitor.onContextInvalidated(admission::close)
                child.onCancel(networkObservation::close)
                failureCode = "prepare=native_start_exception"
                admission.runtime = admission.start(admission.strategyOrder.first())
                child.onCancel { admission.runtime?.close() }
                child.onCancel { handler.removeCallbacks(admission.expiry) }
                handler.postDelayed(admission.expiry, ttl)
                val port = admission.runtime!!.unprovenSocksPort
                if (!admission.current()) { admission.close(); return unavailable("prepare=scope_inactive") }
                failureCode = "prepare=outbound_exception"
                for ((service, tag) in tags) outbounds.put(JSONObject().put("type", "pokrov-local-dpi")
                    .put("tag", tag).put("server", "127.0.0.1").put("server_port", port)
                    .put("vpn_outbound", fallbacks.getValue(service)).put("service_id", service)
                    .put("prefer_tcp", service == "youtube"))
                replacements.forEach { (rule, tag) -> rule.put("outbound", tag) }
                AndroidOperationalJournal.recordLocalDpi(parent.generation, "prepare=ok")
                return result
            } catch (_: Exception) {
                result?.close()
                return unavailable(failureCode)
            }
        }
    }
}
