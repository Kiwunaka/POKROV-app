package space.pokrov.pokrov_android_shell

import android.net.Network
import org.json.JSONArray
import org.json.JSONObject
import java.net.Proxy
import java.net.URL
import java.net.URLEncoder
import java.time.Instant
import java.util.Timer
import java.util.TimerTask
import javax.net.ssl.HttpsURLConnection

/** Each credential remains in the current service session and can only read its own profile. */
internal class AndroidRecoveryAccess private constructor(
    private val capability: String,
    val until: Long,
    private val state: String,
    private val country: String,
    private val node: String,
    private val query: String,
    private val temporary: Boolean = false,
) {
    companion object {
        private val hosts = listOf("api.pokrov.space", "app.pokrov.space")
        private val token = Regex("pkr_vpn1\\.[a-f0-9-]{36}\\.[a-f0-9]{64}")
        private val code = Regex("[a-z0-9][a-z0-9_-]{0,63}")
        private const val maxBytes = 8 * 1024 * 1024

        fun parse(fields: Map<*, *>): AndroidRecoveryAccess? {
            val value = fields["capability"] as? String ?: return null
            val until = fields["until"] as? Long ?: return null
            val state = fields["accessState"] as? String ?: return null
            val country = fields["country"] as? String ?: return null
            val node = fields["node"] as? String ?: return null
            val features = fields["features"] as? String ?: return null
            val client = fields["clientRelease"] as? String ?: return null
            val core = fields["coreRelease"] as? String ?: return null
            if (!token.matches(value) || state.isBlank() || state == "expired_or_blocked" ||
                (country.isNotEmpty() && !Regex("[A-Z]{2}").matches(country)) ||
                (node.isNotEmpty() && !code.matches(node)) ||
                features.isBlank() || features.length > 1024 || client.length !in 1..64 || core.length > 64) return null
            val params = mapOf("client_release" to client, "core_release" to core,
                "selected_country_code" to country, "selected_node_code" to node, "runtime_features" to features)
            val query = params.filterValues { it.isNotEmpty() }.entries.joinToString("&") {
                it.key + "=" + URLEncoder.encode(it.value, "UTF-8")
            }
            return AndroidRecoveryAccess(value, until, state, country, node, query)
        }
    }

    sealed interface Result {
        class Fresh(val routes: List<AndroidRecoveryRoute>, val switchAfter: Long? = null) : Result
        object Stable : Result
        class Wait(val seconds: Long, val rateLimited: Boolean = false) : Result
        object Denied : Result
        object Unavailable : Result
    }

    fun fetch(network: Network, base: AndroidRecoveryRoute, review: Boolean = false, current: () -> Boolean): Result =
        fetch(base, current, review) { url -> network.openConnection(url, Proxy.NO_PROXY) as HttpsURLConnection }

    private fun countryForReview(): String {
        if (country.isNotEmpty()) return if (country == "XB") "DE" else country
        if (node.isEmpty()) return ""
        return nodeCountry(node)
    }

    private fun nodeCountry(code: String): String {
        val prefix = code.substringBefore('-').substringBefore('_')
        if (prefix == "brain") return "DE"
        if (!prefix.matches(Regex("[a-z]{2}[0-9]*"))) return ""
        return if (prefix.startsWith("xb")) "DE" else prefix.take(2).uppercase()
    }

    private fun countryQuery(target: String): String {
        val rest = query.split('&').filterNot {
            it.startsWith("selected_node_code=") || it.startsWith("selected_country_code=")
        }
        return (if (target.isEmpty()) rest else rest + "selected_country_code=$target").joinToString("&")
    }

    val temporaryCountry: String? get() = country.takeIf { temporary }

    fun forTemporaryCountry(target: String) =
        AndroidRecoveryAccess(capability, until, state, target, "", countryQuery(target), temporary = true)

    internal fun fetch(base: AndroidRecoveryRoute, current: () -> Boolean, review: Boolean = false,
                       open: (URL) -> HttpsURLConnection): Result {
        val source = base.profile.displayNodeCode
        if (review && (!code.matches(source) || node.isNotEmpty() && countryForReview().isEmpty())) return Result.Unavailable
        val params = if (review) countryQuery(countryForReview()) else query
        fun live() = current() && System.currentTimeMillis() < until
        for (host in hosts) {
            if (!live()) break
            val url = URL("https://$host/api/client/profile/managed?catalog_version=1&client_platform=android" +
                "&whitelist_profile=none&candidate_material_limit=6&$params")
            val result = runCatching {
                val connection = open(url)
                val timer = Timer("pokrov-profile-deadline", true)
                try {
                    connection.connectTimeout = 2500
                    connection.readTimeout = 3500
                    connection.useCaches = false
                    connection.instanceFollowRedirects = false
                    connection.setRequestProperty("Authorization", "Bearer $capability")
                    connection.setRequestProperty("X-POKROV-Access-Preparing", "1")
                    connection.setRequestProperty("Accept", "application/json")
                    if (review) connection.setRequestProperty("X-POKROV-Continuity-Exit", source)
                    timer.schedule(object : TimerTask() {
                        override fun run() = connection.disconnect()
                    }, 6500L)
                    when (val status = connection.responseCode) {
                        401, 403 -> when (connection.getHeaderField("X-POKROV-Error")) {
                            "runtime_profile_unavailable", "active_access_required", "device_revoked",
                            "device_credential_changed", "account_unavailable" -> Result.Denied
                            else -> Result.Wait(30)
                        }
                        204 -> if (review) Result.Stable else Result.Unavailable
                        202, 429 -> Result.Wait((connection.getHeaderField("Retry-After")?.toLongOrNull() ?: 5)
                            .coerceIn(1, 3600), rateLimited = status == 429)
                        200 -> connection.inputStream.use { input ->
                            val bytes = java.io.ByteArrayOutputStream()
                            val buffer = ByteArray(16384)
                            while (live()) {
                                val n = input.read(buffer)
                                if (n < 0) break
                                require(bytes.size() + n <= maxBytes)
                                bytes.write(buffer, 0, n)
                            }
                            if (!live()) Result.Unavailable
                            else decode(JSONObject(bytes.toString("UTF-8")), base, System.currentTimeMillis(), review)
                        }
                        else -> Result.Unavailable
                    }
                } finally {
                    timer.cancel()
                    connection.disconnect()
                }
            }.getOrDefault(Result.Unavailable)
            if (!live()) break
            if (result !== Result.Unavailable) return result
        }
        return Result.Unavailable
    }

    internal fun decode(reply: JSONObject, base: AndroidRecoveryRoute, now: Long, review: Boolean = false): Result {
        val access = reply.getJSONObject("access")
        val accessState = access.getString("access_state")
        if (accessState == "expired_or_blocked") return Result.Denied
        if (accessState != state || !access.has("expiry_at") || now >= until) return Result.Wait(30)
        val expiry = if (access.isNull("expiry_at")) until else {
            val timestamp = access.getString("expiry_at")
            Instant.parse(if (timestamp.endsWith("Z") || timestamp.contains('+')) timestamp else timestamp + "Z")
                .toEpochMilli()
        }
        if (expiry <= now) return Result.Denied
        val deadline = minOf(expiry, until, now + 86_400_000L)
        val pinned = if (review) countryForReview() else country
        var reboot = false
        val switchAfter = if (review) {
            val notice = reply.optJSONObject("exit_continuity") ?: return Result.Unavailable
            if (notice.optString("source") != base.profile.displayNodeCode) return Result.Unavailable
            if (notice.has("reboot_country")) {
                val source = nodeCountry(base.profile.displayNodeCode)
                if (source.isEmpty() || source == "ZZ" || notice.opt("reboot_country") != source ||
                    pinned.isNotEmpty() && source != pinned) return Result.Unavailable
                reboot = true
            }
            val remaining = notice.optLong("remaining_seconds", -1)
            val delay = notice.optLong("switch_after_seconds", -1)
            if (remaining !in 0L..1800L || delay !in 0L..remaining) return Result.Unavailable
            delay
        } else null
        val catalog = reply.getJSONObject("transport_catalog").getJSONArray("candidates")
        val candidates = (0 until catalog.length()).map { catalog.getJSONObject(it) }
            .associateBy { it.getString("candidate_ref") }
        require(candidates.size == catalog.length())
        val materials = reply.getJSONArray("candidate_materials")
        val routes = (0 until materials.length()).mapNotNull { index ->
            val row = materials.getJSONObject(index)
            val candidate = candidates[row.getString("candidate_ref")] ?: return@mapNotNull null
            val nextNode = candidate.getString("node_code")
            val target = candidate.optString("country_code")
            if (!code.matches(nextNode) || review && nextNode == base.profile.displayNodeCode ||
                !review && node.isNotEmpty() && node != nextNode ||
                !reboot && pinned.isNotEmpty() && pinned != target ||
                reboot && (target.isEmpty() || target == "ZZ" || target != nodeCountry(nextNode) ||
                    target == nodeCountry(base.profile.displayNodeCode)) ||
                !candidate.isNull("warp_mode") || candidate.optString("transport") !in setOf("tcp", "grpc", "xhttp", "udp") ||
                row.optString("config_format") != "singbox-json") return@mapNotNull null
            val config = replaceExit(base.config, row.getJSONObject("config_payload"),
                candidate.optString("protocol"), candidate.optString("protection"), review || temporary) ?: return@mapNotNull null
            val profile = base.profile.copy(displayNodeCode = nextNode, displayCountry = "",
                quickSettingsEligible = !reboot && !temporary && base.profile.quickSettingsEligible,
                configDigest = runtimeProfileDigest(config, base.profile.routeMode, true), recoveryUntil = deadline,
                accessExpiresAt = deadline)
            AndroidRecoveryRoute(profile, config, deadline, if (reboot) target else "")
        }.distinctBy { it.profile.configDigest }
        return if (routes.isEmpty()) Result.Unavailable else Result.Fresh(routes, switchAfter)
    }

    // Only the selected protected leaf and its VPN detour may change. The
    // service cannot import DNS, application scope, routes, or listeners from a response.
    private fun replaceExit(active: String, fresh: JSONObject, protocol: String, protection: String, review: Boolean): String? = runCatching {
        val config = JSONObject(active)
        fun graph(source: JSONObject): Map<String, JSONObject> {
            val rows = source.getJSONArray("outbounds")
            val entries = (0 until rows.length()).map { rows.getJSONObject(it) }
            return entries.associateBy { it.getString("tag") }.also { require(it.size == entries.size) }
        }
        fun leaf(source: JSONObject, entries: Map<String, JSONObject>): JSONObject {
            var current = entries.getValue(source.getJSONObject("route").getString("final"))
            val seen = mutableSetOf<String>()
            while (current.getString("type") in setOf("selector", "urltest")) {
                require(seen.add(current.getString("tag")))
                val members = current.getJSONArray("outbounds")
                val next = if (current.getString("type") == "selector") current.getString("default")
                    else members.getString(0)
                require(members.length() == 1 && members.getString(0) == next)
                current = entries.getValue(next)
            }
            return current
        }
        fun requireVpn(row: JSONObject) {
            require(row.getString("type") in setOf("vless", "hysteria2") &&
                !row.has("pokrov_room") && row.getString("server").isNotBlank() &&
                row.getInt("server_port") in 1..65535)
            val tls = row.getJSONObject("tls")
            require(tls.opt("enabled") == true && (!tls.has("insecure") || tls.opt("insecure") == false))
        }
        val original = graph(config).toMutableMap()
        val route = config.getJSONObject("route")
        val finalTag = route.getString("final")
        fun referenced(tags: Set<String>): Boolean {
            fun uses(rows: JSONArray?, field: String) = rows != null &&
                (0 until rows.length()).any { rows.getJSONObject(it).optString(field) in tags }
            return uses(route.optJSONArray("rules"), "outbound") ||
                uses(route.optJSONArray("rule_set"), "download_detour") ||
                uses(config.optJSONObject("dns")?.optJSONArray("servers"), "detour")
        }
        // A refreshed exit carries no grant for the old YouTube reserves.
        // Keep the app's rule target but bind it to the new protected leaf.
        val videoTag = "pokrov-youtube"
        val video = original[videoTag]?.takeIf { it.optString("type") == videoTag }
        if (video != null) {
            val paths = video.getJSONArray("outbounds")
            require(paths.length() >= 2 && finalTag != videoTag)
            val boost = paths.getString(0) == "pokrov-youtube-boost"
            require(!boost || paths.length() == 2)
            val baseTag = paths.getString(if (boost) 1 else 0)
            requireVpn(original.getValue(baseTag))
            val obsolete = mutableSetOf<String>()
            for (i in 1 until paths.length()) {
                val key = if (boost) "pokrov-youtube-boost" else "pokrov-youtube-path-$i"
                require(paths.getString(if (boost) 0 else i) == key)
                val path = original.getValue(key)
                requireVpn(path)
                require(path.getString("type") == "vless")
                obsolete.add(key)
                if (path.has("detour")) {
                    val hop = path.getString("detour")
                    require(hop == "$key-bridge")
                    val relay = original.getValue(hop)
                    requireVpn(relay)
                    require(relay.getString("type") == "vless" && !relay.has("detour"))
                    obsolete.add(hop)
                }
            }
            require(!referenced(obsolete) && baseTag !in obsolete && finalTag !in obsolete)
            for ((key, row) in original) if (key != videoTag && key !in obsolete) {
                require(row.optString("detour") !in obsolete)
                val members = row.optJSONArray("outbounds") ?: continue
                require((0 until members.length()).none { members.getString(it) in obsolete })
            }
            original.keys.removeAll(obsolete)
            original.remove(videoTag)
        }
        // A failed Auto group can be replaced as a unit only when its paths
        // all represent the same exit. Scheduled moves still require an exact leaf.
        val selector = original.getValue(finalTag)
        val auto = original[selector.optString("default")]
        val preferred = auto?.optJSONArray("preferred_outbounds")
        if (!review && selector.optString("type") == "selector" && auto?.optString("type") == "urltest" &&
            preferred?.length() == 1) {
            val choices = selector.getJSONArray("outbounds")
            require(choices.getString(0) == auto.getString("tag") && (0 until choices.length()).all {
                original.getValue(choices.getString(it)).optString("type") == "urltest"
            })
            val members = auto.getJSONArray("outbounds")
            val paths = (0 until members.length()).map { members.getString(it) }.toSet()
            require(paths.size > 1 && preferred.getString(0) in paths)
            val direct = original.getValue(paths.single { !original.getValue(it).has("detour") })
            requireVpn(direct)
            require(direct.getString("type") == "vless" && direct.getString("uuid").isNotBlank())
            val remove = paths.toMutableSet()
            for (key in paths) {
                val path = original.getValue(key)
                if (path === direct) continue
                requireVpn(path)
                require(listOf("type", "uuid", "server", "server_port").all { path.get(it) == direct.get(it) })
                val hop = path.getString("detour")
                val bridge = original.getValue(hop)
                requireVpn(bridge)
                require(hop !in paths && !bridge.has("detour"))
                remove.add(hop)
            }
            for ((key, group) in original) if (group.optString("type") == "urltest") {
                val targets = group.getJSONArray("outbounds")
                require((0 until targets.length()).all { targets.getString(it) in paths })
                remove.add(key)
            }
            require(!referenced(remove) && original.none { (key, entry) ->
                key != finalTag && key !in remove && entry.optString("type") !in setOf("direct", "block", "dns")
            })
            original.keys.removeAll(remove)
            original[finalTag] = direct.put("tag", finalTag)
        }
        val replacement = graph(JSONObject(fresh.toString()))
        val previous = leaf(config, original)
        val target = leaf(fresh, replacement)
        requireVpn(previous)
        requireVpn(target)
        require(target.getString("type") == protocol)
        val reality = target.getJSONObject("tls").optJSONObject("reality")?.opt("enabled") == true
        require(protection == if (reality) "reality" else "tls")
        val oldDetour = previous.optString("detour")
        val newDetour = target.optString("detour")
        if (review) {
            // A service-only handoff must not silently change a pinned transport.
            fun transport(row: JSONObject) = row.optJSONObject("transport")?.optString("type").orEmpty().ifEmpty { "tcp" }
            require(previous.getString("type") == protocol && transport(previous) == transport(target))
            require(previous.optString("flow") == target.optString("flow"))
            require((previous.getJSONObject("tls").optJSONObject("reality")?.opt("enabled") == true) == reality)
            require(oldDetour.isEmpty() == newDetour.isEmpty())
        }
        val tag = previous.getString("tag")
        val rows = JSONArray()
        var skippedDirect = false
        for ((key, entry) in original) {
            if (key == tag || key == oldDetour) continue
            // Pinned bridge materials retain the direct copy used for location selection.
            if (!skippedDirect && oldDetour.isNotEmpty() && entry.optString("type") == "vless") {
                requireVpn(entry)
                require(!entry.has("detour") && previous.getString("uuid").isNotBlank() &&
                    listOf("type", "uuid", "server", "server_port").all { entry.get(it) == previous.get(it) })
                require(original.values.none { row ->
                    val members = row.optJSONArray("outbounds")
                    row.optString("default") == key || row.optString("detour") == key ||
                        members != null && (0 until members.length()).any { members.getString(it) == key }
                })
                require(!referenced(setOf(key)))
                skippedDirect = true
                continue
            }
            require(entry.getString("type") in setOf("selector", "urltest", "direct", "block", "dns"))
            rows.put(entry)
        }
        if (newDetour.isNotEmpty()) {
            val bridge = replacement.getValue(newDetour)
            requireVpn(bridge)
            require(!bridge.has("detour"))
            val detour = oldDetour.ifEmpty { "pokrov-service-bridge" }
            require(detour != tag && (detour == oldDetour || detour !in original))
            rows.put(bridge.put("tag", detour))
            target.put("detour", detour)
        }
        rows.put(target.put("tag", tag))
        if (video != null) {
            rows.put(JSONObject().put("type", "selector").put("tag", videoTag)
                .put("default", tag).put("outbounds", JSONArray().put(tag)))
        }
        config.put("outbounds", rows).toString()
    }.getOrNull()
}
