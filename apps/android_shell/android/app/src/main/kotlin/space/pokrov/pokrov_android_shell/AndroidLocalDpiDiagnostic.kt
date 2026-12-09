package space.pokrov.pokrov_android_shell

internal class AndroidLocalDpiDiagnostic private constructor(
    val code: String,
    val outcome: AndroidOperationalOutcome,
    val detail: MatchResult? = null,
    val counters: Map<String, Long> = emptyMap(),
    val failureReasons: List<String> = emptyList(),
    val earlyReadCauses: List<String> = emptyList(),
) {
    companion object {
        private val failureCodes = setOf(
            "native_start=failed", "holder_capture=failed",
            "proof=authority_rejected", "proof=scope_inactive", "proof=address_unavailable",
            "proof=not_admitted", "proof=owner_changed", "proof=exhausted", "proof=exception",
            "proof=worker_unavailable", "proof_client=fd_unavailable", "proof_client=not_in_process",
            "proof_uplink=invalid_request", "proof_uplink=refused", "proof_uplink=exception",
            "prepare=build_disabled", "prepare=android_unsupported", "prepare=pin_missing",
            "prepare=core_exception", "prepare=core_unsupported", "prepare=metadata_scope",
            "prepare=owner_changed", "prepare=config_exception", "prepare=mode_scope",
            "prepare=endpoints_present", "prepare=envelope_exception", "prepare=authority_exception",
            "prepare=authority_rejected", "prepare=outbound_collision", "prepare=fallback_unprotected",
            "prepare=fallback_conflict", "prepare=fallback_mismatch", "prepare=control_scope",
            "prepare=no_matching_rules", "prepare=network_exception", "prepare=network_unavailable",
            "prepare=catalog_expired", "prepare=native_start_exception", "prepare=scope_inactive",
            "prepare=outbound_exception", "fallback=cycle", "fallback=duplicate_target",
            "fallback=tls_unverified", "fallback=detour_target_missing", "fallback=detour_target_duplicate",
            "fallback=detour_direct", "fallback=detour_other", "fallback=lease_target_missing",
            "fallback=empty_group", "fallback=group_target_missing", "fallback=type_direct",
            "fallback=type_block", "fallback=type_dns", "fallback=type_naive",
            "fallback=type_smart_access", "fallback=type_empty", "fallback=type_other",
            "fallback=root_target_missing",
        )
        private val successCodes = setOf("prepare=ok", "holder_capture=ok", "proof=admitted", "proof_uplink=ok")
        private val strategyCodes = setOf("strategy=oob_tls_record", "strategy=disorder")
        private val proofDetail = Regex(
            "proof_detail stage=(start|socket_bind|protect|loopback_connect|socks_auth_write|" +
                "socks_auth_reply|socks_connect_write|socks_connect_reply|tls_setup|tls_handshake|" +
                "http_write|http_status|http_headers) family=(unknown|ipv4|ipv6) " +
                "error=(inactive_or_deadline|inactive|deadline|interrupted|refused|invalid_reply|" +
                "rejected|invalid_address_type|invalid_status|ssl_handshake|ssl_peer_unverified|" +
                "ssl_protocol|ssl|socket_timeout|connect|no_route|socket|eof|io|security|illegal_argument|other)" +
                "(?: socks_reply=([1-8])| http_status=([1-5][0-9]{2}))?",
        )
        private val proofCounterNames = listOf(
            "tunnel_seen", "client_rx", "upstream_tx", "remote_rx", "hello_sni_first_chunk",
            "tlsrec_applied", "tcp_state", "tcp_unacked", "tcp_total_retrans", "tcp_bytes_acked",
            "tcp_bytes_received",
        )

        fun fromCode(code: String): AndroidLocalDpiDiagnostic? = when (code) {
            in failureCodes -> AndroidLocalDpiDiagnostic(code, AndroidOperationalOutcome.FAILED)
            in successCodes -> AndroidLocalDpiDiagnostic(code, AndroidOperationalOutcome.VERIFIED)
            in strategyCodes -> AndroidLocalDpiDiagnostic(code, AndroidOperationalOutcome.ACTIVE)
            else -> proofDetail.matchEntire(code)?.let {
                AndroidLocalDpiDiagnostic("proof_detail", AndroidOperationalOutcome.FAILED, detail = it)
            }
        }

        fun proofCounters(stats: LongArray?, passed: Boolean): AndroidLocalDpiDiagnostic {
            val tunnelSeen = stats?.firstOrNull() == 1L
            val counters = buildMap {
                proofCounterNames.forEachIndexed { index, name ->
                    val value = stats?.getOrNull(index) ?: return@forEachIndexed
                    if (value >= 0L && when (index) {
                            0, 4, 5 -> value <= 1L
                            1, 2, 3 -> tunnelSeen
                            else -> true
                        }) put(name, value)
                }
            }
            val outcome = if (passed) AndroidOperationalOutcome.VERIFIED else AndroidOperationalOutcome.FAILED
            return AndroidLocalDpiDiagnostic("proof_counters", outcome, counters = counters)
        }

        fun sessionEnd(observation: AndroidLocalDpiObservation): AndroidLocalDpiDiagnostic {
            val stats = observation.stats
                ?: return AndroidLocalDpiDiagnostic("session_end", AndroidOperationalOutcome.UNKNOWN)
            return AndroidLocalDpiDiagnostic(
                "session_end", AndroidOperationalOutcome.STOPPED,
                counters = mapOf(
                    "ready" to stats.ready.toLong(), "pending" to stats.pending.toLong(),
                    "failed" to stats.failed.toLong(), "withdrawn" to stats.withdrawn.toLong(),
                    "local_handoffs" to stats.localHandoffs, "vpn_handoffs" to stats.vpnHandoffs,
                    "quic_rejected" to stats.quicRejected,
                ).filterValues { it >= 0L },
                failureReasons = observation.failureReasons.filter(LOCAL_DPI_OBSERVATION_FAILURE_REASONS::contains),
                earlyReadCauses = observation.earlyReadCauses.filter(LOCAL_DPI_OBSERVATION_READ_CAUSES::contains),
            )
        }
    }
}
