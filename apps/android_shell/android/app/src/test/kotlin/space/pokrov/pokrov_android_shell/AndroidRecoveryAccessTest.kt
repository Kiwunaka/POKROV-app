package space.pokrov.pokrov_android_shell

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.net.URL
import java.security.cert.Certificate
import javax.net.ssl.HttpsURLConnection

internal fun recoveryGrant(until: Long, country: String = "") = checkNotNull(AndroidRecoveryAccess.parse(mapOf(
    "capability" to ("pkr_vpn1." + "a".repeat(36) + "." + "b".repeat(64)),
    "until" to until, "accessState" to "active", "country" to country, "node" to "",
    "clientRelease" to "qa", "coreRelease" to "", "features" to "singbox_vless_v1",
)))

class AndroidRecoveryAccessTest {
    private val grant = recoveryGrant(System.currentTimeMillis() + 60_000, "DE")
    private val config = """{"route":{"final":"chosen","rules":[{"action":"reject"}]},
        "inbounds":[{"type":"tun","include_package":["fixture.local"]}],"dns":{"final":"local"},
        "outbounds":[{"tag":"chosen","type":"selector","default":"exit","outbounds":["exit"]},
        {"type":"vless","tag":"exit","server":"old.invalid","server_port":443,"tls":{"enabled":true}}]}"""
    private val base = AndroidRecoveryRoute(PersistedRuntimeProfile(configPath = "/test/runtime",
        configDigest = "d".repeat(64), routeMode = "device", lanScopeVersion = 1), config, 100)
    private fun reply() = JSONObject("""{"access":{"access_state":"active","expiry_at":null},
        "transport_catalog":{"candidates":[{"candidate_ref":"a","node_code":"de-1","country_code":"DE",
        "protocol":"vless","transport":"tcp","protection":"tls"}]},"candidate_materials":[{"candidate_ref":"a",
        "config_format":"singbox-json","config_payload":{"dns":{"final":"remote"},"route":{"final":"server"},
        "outbounds":[{"type":"vless","tag":"server","server":"new.invalid","server_port":443,
        "tls":{"enabled":true}}]}}]}""")

    private class Response(url: URL, val status: Int, val body: String = "") : HttpsURLConnection(url) {
        override fun connect() {}
        override fun disconnect() {}
        override fun usingProxy() = false
        override fun getResponseCode() = status
        override fun getInputStream() = body.byteInputStream()
        override fun getHeaderField(name: String?) = when (name) {
            "Retry-After" -> "19"
            "X-POKROV-Error" -> "runtime_profile_unavailable"
            else -> null
        }
        override fun getCipherSuite() = "fixture"
        override fun getLocalCertificates() = null
        override fun getServerCertificates() = emptyArray<Certificate>()
    }

    @Test fun backupReplacesOnlyTheExitAfterTimeout() {
        val hosts = mutableListOf<String>()
        val result = grant.fetch(base, { true }) {
            hosts.add(it.host)
            if (hosts.size == 1) throw java.net.SocketTimeoutException()
            Response(it, 200, reply().toString())
        }
        assertEquals(listOf("api.pokrov.space", "app.pokrov.space"), hosts)
        val route = (result as AndroidRecoveryAccess.Result.Fresh).routes.single()
        val updated = JSONObject(route.config)
        for (key in listOf("route", "inbounds", "dns")) {
            assertTrue(updated.get(key).toString() == JSONObject(config).get(key).toString())
        }
        val outbound = updated.getJSONArray("outbounds").getJSONObject(1)
        assertTrue(outbound.getString("tag") == "exit" && outbound.getString("server") == "new.invalid")
        assertEquals("de-1", route.profile.displayNodeCode)
        assertEquals(grant.until, route.untilMillis)
    }

    @Test fun serviceCanReplaceAnExpiredDayOldRouteOnlyWithAnAuthorizedSuccessor() {
        val now = System.currentTimeMillis()
        val first = (grant.decode(reply(), base, now - 25 * 3_600_000L) as AndroidRecoveryAccess.Result.Fresh)
            .routes.single()
        val old = first.profile
        val owner = old.configDigest
        assertFalse(old.canResumeService(owner))
        assertFalse(old.copy(quickSettingsEligible = true).canStartFromQuickSettings())
        val nextReply = JSONObject(reply().toString().replace("new.invalid", "second.invalid"))
        val fresh = (grant.decode(nextReply, first, now) as AndroidRecoveryAccess.Result.Fresh).routes.single()
        assertNotEquals(owner, fresh.profile.configDigest)
        assertTrue(old.canStageRecovery(owner, fresh))
        assertFalse(old.canStageRecovery(owner, first))
        assertFalse(old.canStageRecovery("a".repeat(64), fresh))
        assertFalse(old.copy(requiresBoundConnect = true).canStageRecovery(owner, fresh))
        assertFalse(old.copy(catalogAppIdentityRequired = true).canStageRecovery(owner, fresh))
        fun allowed(profile: PersistedRuntimeProfile) = old.canStageRecovery(owner,
            AndroidRecoveryRoute(profile, fresh.config, fresh.untilMillis))
        assertFalse(allowed(fresh.profile.copy(accessExpiresAt = now)))
        assertFalse(allowed(fresh.profile.copy(configPath = "/test/other")))
        assertFalse(allowed(fresh.profile.copy(routeMode = "selected_apps")))
        assertFalse(allowed(fresh.profile.copy(configDigest = owner)))
        assertFalse(allowed(fresh.profile.copy(coreEgressProbeRequired = false)))
    }

    @Test fun refreshKeepsVideoRulesOnTheNewExitWithoutReusingOldKeys() {
        val active = JSONObject(config)
        val rows = active.getJSONArray("outbounds")
        val reserve = "pokrov-youtube-path-1"
        rows.put(JSONObject(rows.getJSONObject(1).toString()).put("tag", reserve))
        rows.put(JSONObject("""{"type":"pokrov-youtube","tag":"pokrov-youtube","outbounds":["exit","$reserve"]}"""))
        val rule = JSONObject().put("outbound", "pokrov-youtube")
        active.getJSONObject("route").getJSONArray("rules").put(rule)
        fun refresh() = grant.decode(reply(), AndroidRecoveryRoute(base.profile, active.toString(), 100),
            System.currentTimeMillis())
        val updated = (refresh() as AndroidRecoveryAccess.Result.Fresh).routes.single()
        val result = JSONObject(updated.config)
        assertEquals(active.getJSONObject("route").toString(), result.getJSONObject("route").toString())
        assertFalse(updated.config.contains(reserve) || updated.config.contains("old.invalid"))
        val alias = result.getJSONArray("outbounds").getJSONObject(2)
        assertEquals("pokrov-youtube", alias.getString("tag"))
        assertEquals("exit", alias.getString("default"))
        rule.put("outbound", reserve)
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
    }

    @Test fun refreshRetiresTheSeparateBoostGrantAndItsBridge() {
        val active = JSONObject(config)
        val rows = active.getJSONArray("outbounds")
        val boost = "pokrov-youtube-boost"
        rows.put(JSONObject(rows.getJSONObject(1).toString()).put("tag", "$boost-bridge"))
        rows.put(JSONObject(rows.getJSONObject(1).toString()).put("tag", boost).put("detour", "$boost-bridge"))
        rows.put(JSONObject("""{"type":"pokrov-youtube","tag":"pokrov-youtube","outbounds":["$boost","exit"]}"""))
        val rule = JSONObject().put("outbound", "pokrov-youtube")
        active.getJSONObject("route").getJSONArray("rules").put(rule)
        fun refresh() = grant.decode(reply(), AndroidRecoveryRoute(base.profile, active.toString(), 100),
            System.currentTimeMillis())
        val updated = (refresh() as AndroidRecoveryAccess.Result.Fresh).routes.single()
        assertFalse(updated.config.contains(boost) || updated.config.contains("old.invalid"))
        val alias = JSONObject(updated.config).getJSONArray("outbounds").getJSONObject(2)
        assertEquals("pokrov-youtube", alias.getString("tag"))
        assertEquals("exit", alias.getString("default"))
        rule.put("outbound", boost)
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
    }

    @Test fun pinnedBridgeWithUnusedDirectCopyCanRecoverDirectly() {
        val active = JSONObject(config)
        val rows = active.getJSONArray("outbounds")
        val exit = rows.getJSONObject(1).put("uuid", "fixture")
        rows.put(JSONObject(exit.toString()).put("tag", "unused"))
        rows.put(JSONObject(exit.toString()).put("tag", "hop").put("server", "bridge.invalid"))
        exit.put("detour", "hop")
        fun refresh() = grant.decode(reply(), AndroidRecoveryRoute(base.profile, active.toString(), 100),
            System.currentTimeMillis())
        val direct = (refresh() as AndroidRecoveryAccess.Result.Fresh).routes.single()
        val updated = JSONObject(direct.config).getJSONArray("outbounds")
        assertEquals(2, updated.length())
        assertEquals("new.invalid", updated.getJSONObject(1).getString("server"))
        val back = reply()
        back.getJSONArray("candidate_materials").getJSONObject(0).put("config_payload", active)
        val restored = grant.decode(back, direct, System.currentTimeMillis()) as AndroidRecoveryAccess.Result.Fresh
        val restoredRows = JSONObject(restored.routes.single().config).getJSONArray("outbounds")
        assertEquals(3, restoredRows.length())
        assertEquals(restoredRows.getJSONObject(1).getString("tag"), restoredRows.getJSONObject(2).getString("detour"))
        val rule = active.getJSONObject("route").getJSONArray("rules").getJSONObject(0)
        rule.put("outbound", "unused")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
        rule.remove("outbound")
        rows.getJSONObject(2).put("uuid", "different")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
        rows.put(JSONObject("""{"type":"urltest","tag":"auto","outbounds":["unused","exit"],"preferred_outbounds":["unused"]}"""))
        rows.getJSONObject(0).put("default", "auto").getJSONArray("outbounds").put(0, "auto")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
        rows.getJSONObject(2).put("uuid", "fixture")
        val recovered = (refresh() as AndroidRecoveryAccess.Result.Fresh).routes.single()
        val single = JSONObject(recovered.config).getJSONArray("outbounds")
        assertEquals(1, single.length())
        assertEquals("chosen", single.getJSONObject(0).getString("tag"))
        val priority = rows.getJSONObject(rows.length() - 1).getJSONArray("preferred_outbounds")
        priority.put(0, "missing")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
        priority.put(0, "exit")
        assertEquals(recovered.config, (refresh() as AndroidRecoveryAccess.Result.Fresh).routes.single().config)
        rule.put("outbound", "exit")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, refresh())
    }

    @Test fun refuseWrongCountryInsecureTlsAndExpiredAccess() {
        fun decode(json: String) = grant.decode(JSONObject(json), base, System.currentTimeMillis())
        val raw = reply().toString()
        assertSame(AndroidRecoveryAccess.Result.Unavailable, decode(raw.replace("DE", "ES")))
        assertSame(AndroidRecoveryAccess.Result.Unavailable, decode(raw.replace("\"enabled\":true",
            "\"enabled\":true,\"insecure\":\"true\"")))
        assertSame(AndroidRecoveryAccess.Result.Denied, decode(raw.replace("null", "\"2021-01-01T00:00:00\"")))
    }

    @Test fun continuityRequiresMatchingSourceIndependentExitAndFreshInstruction() {
        val active = AndroidRecoveryRoute(base.profile.copy(displayNodeCode = "de"), config, grant.until)
        val payload = reply().put("exit_continuity", JSONObject()
            .put("source", "de").put("remaining_seconds", 1000).put("switch_after_seconds", 750))
        val response = grant.fetch(active, { true }, true) {
            Response(it, 200, payload.toString())
        } as AndroidRecoveryAccess.Result.Fresh
        assertEquals(750L, response.switchAfter)
        assertEquals("de-1", response.routes.single().profile.displayNodeCode)
        assertSame(AndroidRecoveryAccess.Result.Stable, grant.fetch(active, { true }, true) { Response(it, 204) })
        fun decode(raw: JSONObject) = grant.decode(raw, active, System.currentTimeMillis(), true)
        assertSame(AndroidRecoveryAccess.Result.Unavailable, decode(reply()))
        payload.getJSONObject("exit_continuity").put("source", "other")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, decode(payload))
        payload.getJSONObject("exit_continuity").put("source", "de").put("switch_after_seconds", 0)
        payload.getJSONObject("transport_catalog").getJSONArray("candidates").getJSONObject(0).put("node_code", "de")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, decode(payload))
    }

    @Test fun rebootNeedsTwoMatchingChecksAndKeepsTheNewCountryOnlyWhileRunning() {
        val pinned = recoveryGrant(grant.until, "ES")
        val active = AndroidRecoveryRoute(base.profile.copy(displayNodeCode = "es", quickSettingsEligible = true),
            config, grant.until)
        val owner = active.profile.configDigest
        val notice = JSONObject().put("source", "es").put("remaining_seconds", 90).put("switch_after_seconds", 30)
        val body = reply().put("exit_continuity", notice)
        fun review() = pinned.decode(body, active, System.currentTimeMillis(), true)
        assertSame(AndroidRecoveryAccess.Result.Unavailable, review())
        notice.put("reboot_country", "NL")
        assertSame(AndroidRecoveryAccess.Result.Unavailable, review())
        notice.put("reboot_country", "ES")
        var tick = 0L
        val pool = AndroidServiceRecovery(elapsed = { tick })
        pool.install(active, emptyList())
        assertTrue(pool.attach(owner, pinned))
        val first = checkNotNull(pool.beginReview(owner, 1))
        val early = pool.review(first, review()).single()
        assertFalse(early.profile.canStartFromQuickSettings())
        pool.rememberProbe(first, early)
        pool.finish(first)
        val failure = checkNotNull(pool.begin(owner, 1))
        assertTrue(failure.routes.isEmpty())
        pool.finish(failure)
        tick += 30_000L
        val ready = checkNotNull(pool.beginReview(owner, 1))
        notice.put("switch_after_seconds", 0)
        val next = pool.review(ready, review()).single()
        notice.remove("reboot_country")
        assertNull(pool.confirmReview(ready, next, review()))
        assertFalse(pool.activate(ready, next))
        notice.put("reboot_country", "ES")
        val probe = pool.review(ready, review()).single()
        val winner = checkNotNull(pool.confirmReview(ready, probe, review()))
        assertTrue(pool.activate(ready, winner))
        pool.finish(ready)
        val current = winner.profile.configDigest
        assertEquals("DE", pool.temporaryCountry(current))
        val retry = checkNotNull(pool.begin(current, 2))
        checkNotNull(retry.access).fetch(winner, { true }) {
            assertTrue(it.query.contains("selected_country_code=DE"))
            assertFalse(it.query.contains("selected_country_code=ES"))
            Response(it, 204)
        }
        pool.clear()
        assertNull(pool.temporaryCountry(current))
        assertTrue(active.profile.canStartFromQuickSettings())
    }

    @Test fun reviewRateLimitAlsoAppliesAfterAnOutage() {
        var elapsed = 0L
        val pool = AndroidServiceRecovery({ 1L }, { elapsed })
        val owner = base.profile.configDigest
        val primary = AndroidRecoveryRoute(base.profile.copy(displayNodeCode = "de-1", recoveryUntil = 60_000),
            config, 60_000)
        val reserve = AndroidRecoveryRoute(primary.profile.copy(configDigest = "e".repeat(64),
            displayNodeCode = "de-2"), config, 60_000)
        pool.install(primary, listOf(reserve))
        assertTrue(pool.attach(owner, grant))
        val review = checkNotNull(pool.beginReview(owner, 1))
        pool.review(review, grant.fetch(primary, { true }, review = true) { Response(it, 429) })
        pool.finish(review)
        val outage = checkNotNull(pool.begin(owner, 2))
        assertSame(reserve, outage.routes.single())
        assertFalse(pool.mayFetch(outage))
        elapsed = 19_000
        assertTrue(pool.mayFetch(outage))
    }

    @Test fun refusalBackoffAndStaleOwnerNeverTryAnotherHost() {
        for (status in listOf(401, 429, 202, 200)) {
            var calls = 0
            var current = true
            val result = grant.fetch(base, { current }) {
                calls++
                if (status == 200) current = false
                Response(it, status, reply().toString())
            }
            assertEquals(1, calls)
            when (status) {
                401 -> assertSame(AndroidRecoveryAccess.Result.Denied, result)
                200 -> assertSame(AndroidRecoveryAccess.Result.Unavailable, result)
                else -> assertEquals(19L, (result as AndroidRecoveryAccess.Result.Wait).seconds)
            }
        }
    }
}
