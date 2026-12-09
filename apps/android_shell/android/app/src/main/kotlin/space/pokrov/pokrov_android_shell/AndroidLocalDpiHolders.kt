package space.pokrov.pokrov_android_shell

import org.json.JSONObject

internal val LOCAL_DPI_OBSERVATION_FAILURE_REASONS = setOf(
    "connect_timeout_ipv4", "connect_timeout_ipv6", "connect_error_ipv4", "connect_error_ipv6",
    "early_read", "early_write",
)
internal val LOCAL_DPI_OBSERVATION_READ_CAUSES = setOf("timeout", "remote_closed", "reset", "other")

internal data class AndroidLocalDpiObservationStats(
    val ready: Int,
    val pending: Int,
    val failed: Int,
    val withdrawn: Int,
    val localHandoffs: Long,
    val vpnHandoffs: Long,
    val quicRejected: Long,
)

internal data class AndroidLocalDpiObservation(
    val stats: AndroidLocalDpiObservationStats? = null,
    val failureReasons: List<String> = emptyList(),
    val earlyReadCauses: List<String> = emptyList(),
) {
    fun summary(): String {
        val counts = stats ?: return "Локальный DPI: наблюдение недоступно"
        return "Локальный DPI: готово ${counts.ready}, ожидание ${counts.pending}, сбой ${counts.failed}, отключено ${counts.withdrawn}; " +
            "TCP напрямую ${counts.localHandoffs}, через VPN ${counts.vpnHandoffs}; отклонено соединений QUIC ${counts.quicRejected}" +
            (if (failureReasons.isEmpty()) "" else "; причина ${failureReasons.joinToString()}") +
            (if (earlyReadCauses.isEmpty()) "" else " · early_read_cause=${earlyReadCauses.joinToString()}")
    }
}

/** Captured Core identities are never reread during withdrawal or publication. */
internal class AndroidLocalDpiHolders(
    private val current: () -> Boolean,
    private val read: (String) -> String,
    private val admit: (String) -> Boolean,
    private val withdraw: (String) -> Unit,
    private val readObservation: (String) -> String,
    private val onFailure: () -> Unit,
) {
    private val lock = Any()
    private val holders = linkedMapOf<String, String>()
    private val withdrawnServices = mutableSetOf<String>()
    private var closed = false
    private var anyAdmitted = false

    fun capture(tags: Map<String, String>): Boolean = synchronized(lock) {
        if (closed || !current()) return false
        for ((service, tag) in tags) {
            val id = read(tag)
            if (id.isEmpty()) return false
            holders[service] = id
        }
        current()
    }

    fun publish(service: String, proof: () -> Boolean): Boolean {
        val id = synchronized(lock) {
            if (closed || !current() || service in withdrawnServices) return false
            holders[service] ?: return false
        }
        if (!proof()) return false
        return synchronized(lock) {
            if (closed || !current() || service in withdrawnServices) return false
            val accepted = admit(id)
            if (!current()) { withdraw(id); return false }
            if (accepted) anyAdmitted = true
            accepted
        }
    }

    fun hasAdmission(): Boolean = synchronized(lock) { anyAdmitted }

    fun observationSummary(): String? = observation()?.summary()

    private fun observation(): AndroidLocalDpiObservation? {
        // Read Core outside our lock. The captured IDs stay private and cannot
        // resolve a successor's counters after a same-profile reload.
        val ids = synchronized(lock) { holders.values.toList() }
        if (ids.isEmpty()) return null
        val observations = ids.mapNotNull { id ->
            runCatching { JSONObject(readObservation(id)) }.getOrNull()?.takeIf {
                it.optString("state") in setOf("unpublished", "ready", "failed", "withdrawn")
            }
        }
        if (observations.any { it.optString("state") == "failed" }) onFailure()
        if (observations.size != ids.size) return AndroidLocalDpiObservation()
        val stats = AndroidLocalDpiObservationStats(
            ready = observations.count { it.optString("state") == "ready" },
            pending = observations.count { it.optString("state") == "unpublished" },
            failed = observations.count { it.optString("state") == "failed" },
            withdrawn = observations.count { it.optString("state") == "withdrawn" },
            localHandoffs = observations.sumOf { it.optLong("local_handoffs") },
            vpnHandoffs = observations.sumOf { it.optLong("vpn_handoffs") },
            quicRejected = observations.sumOf { it.optLong("quic_rejected") },
        )
        val reasons = observations.map { it.optString("failure_reason") }
            .filter(LOCAL_DPI_OBSERVATION_FAILURE_REASONS::contains).distinct()
        val earlyReadCauses = observations.filter { it.optString("failure_reason") == "early_read" }
            .map { it.optString("early_read_cause") }
            .filter(LOCAL_DPI_OBSERVATION_READ_CAUSES::contains).distinct()
        return AndroidLocalDpiObservation(stats, reasons, earlyReadCauses)
    }

    fun withdrawService(service: String) = synchronized(lock) {
        withdrawnServices.add(service)
        // A native error must not prevent the owner's catalog revoke.
        holders[service]?.let { runCatching { withdraw(it) } }
        Unit
    }

    fun close() = synchronized(lock) {
        if (closed) return
        closed = true
        // The CommandServer API can throw; still withdraw every captured ID.
        holders.values.forEach { runCatching { withdraw(it) } }
    }

    fun finalObservation(): AndroidLocalDpiObservation? {
        // Joining the same lock also waits for a concurrent withdrawal. Core
        // still owns these captured holders until the service closes it.
        close()
        return observation()
    }
}

