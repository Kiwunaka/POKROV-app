package space.pokrov.pokrov_android_shell

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

internal data class PersistedRuntimeProfile(
    val configPath: String,
    val configDigest: String = "",
    /** Route mode attached by Flutter to this exact staged config. */
    val routeMode: String = "",
    /**
     * Flutter has confirmed the first-connect route scope for this exact
     * freshly staged profile. Missing legacy metadata is deliberately false.
     */
    val quickSettingsEligible: Boolean = false,
    /** ATS input can start only with a live request/Core/deadline binding. */
    val requiresBoundConnect: Boolean = false,
    /** A catalog app signer snapshot must still exist in this process. */
    val catalogAppIdentityRequired: Boolean = false,
    /** Final client assembler applied explicit LAN scope; legacy profiles need restaging. */
    val lanScopeVersion: Int = 0,
    /** Mandatory for ordinary profiles; false for transport profiles using bound proof. */
    val coreEgressProbeRequired: Boolean = true,
    /** Safe display-only metadata; never contains provider hosts or credentials. */
    val displayCountry: String = "",
    val displayNodeCode: String = "",
    val displayRouteMode: String = "",
    val restartOnly: Boolean = false,
    val recoveryUntil: Long = 0L,
    val accessExpiresAt: Long = 0L,
)

private fun PersistedRuntimeProfile.hasAutonomousScope(): Boolean =
    !requiresBoundConnect && !catalogAppIdentityRequired && lanScopeVersion == 1 &&
        routeMode.isNotBlank() && isRuntimeProfileDigest(configDigest)

private fun PersistedRuntimeProfile.hasCurrentAccess(): Boolean =
    accessExpiresAt == 0L || System.currentTimeMillis() < accessExpiresAt

internal fun PersistedRuntimeProfile.canStartFromQuickSettings(): Boolean =
    !restartOnly && quickSettingsEligible && hasAutonomousScope() && hasCurrentAccess()

private fun PersistedRuntimeProfile.matchesServiceOwner(confirmedDigest: String?): Boolean =
    hasAutonomousScope() && coreEgressProbeRequired && confirmedDigest == configDigest &&
        (!restartOnly || displayRouteMode == "fullTunnel")

internal fun PersistedRuntimeProfile.canResumeService(confirmedDigest: String?): Boolean =
    matchesServiceOwner(confirmedDigest) && hasCurrentAccess()

internal fun PersistedRuntimeProfile.canStageRecovery(owner: String, route: AndroidRecoveryRoute): Boolean {
    // The old route identifies the owner even after its recovery window closes.
    // Only the replacement may start, subject to its own authorization and proof.
    val next = route.profile
    return matchesServiceOwner(owner) && !restartOnly && !next.restartOnly &&
        configPath == next.configPath && routeMode == next.routeMode && displayRouteMode == next.displayRouteMode &&
        next.recoveryUntil == route.untilMillis && System.currentTimeMillis() < route.untilMillis &&
        next.canResumeService(runtimeProfileDigest(route.config, routeMode, true))
}

internal fun PersistedRuntimeProfile.canRetainAfterCatalogControl(confirmedDigest: String?): Boolean =
    displayRouteMode == "fullTunnel" && canResumeService(confirmedDigest)

internal fun restrictCatalogOnServiceRestart(content: String): String {
    val config = JSONObject(content)
    config.optJSONObject("_meta")?.remove("local_dpi")
    // Timed catalog rules can have been withdrawn by the previous process.
    // The compiler already places an untimed reject after each such rule.
    for (name in listOf("route", "dns")) {
        val section = config.optJSONObject(name) ?: continue
        val rules = section.optJSONArray("rules") ?: continue
        val retained = JSONArray()
        for (index in 0 until rules.length()) {
            val rule = rules.getJSONObject(index)
            if (!rule.has("pokrov_catalog_window")) retained.put(rule)
        }
        section.put("rules", retained)
    }
    return config.toString()
}

internal fun activeRuntimeDisplayNodeCode(
    snapshot: Map<String, Any?>,
    loadProfile: () -> PersistedRuntimeProfile?,
): String? {
    if (snapshot["phase"] != "running" || snapshot["hostHealth"] != "healthy" ||
        snapshot["dnsState"] != "healthy" || snapshot["uplinkState"] != "healthy" ||
        snapshot["dns_ready"] == false || snapshot["core_egress_validated"] != true ||
        snapshot["transportProofPending"] == true || snapshot["protectionRetained"] == true) return null
    val effectiveDigest = snapshot["effectiveProfileDigest"] as? String
    if (!isRuntimeProfileDigest(effectiveDigest)) return null
    val profile = loadProfile() ?: return null
    if (profile.configDigest != effectiveDigest) return null
    return profile.displayNodeCode.trim().lowercase()
        .takeIf { it.matches(Regex("[a-z0-9][a-z0-9_-]{0,63}")) }
}

internal fun coreEgressProbeRequiredForRuntime(
    profile: PersistedRuntimeProfile?,
    configPath: String,
): Boolean = profile
    ?.takeIf { it.configPath == configPath }
    ?.coreEgressProbeRequired
    ?: true

internal fun ownsLatestRuntimeServiceCommand(
    completedGeneration: Long?,
    currentGeneration: Long,
): Boolean = completedGeneration == null || completedGeneration == currentGeneration

internal const val RUNTIME_PROFILE_SCHEMA_VERSION = 1

internal enum class RuntimeProfileSchemaRoute {
    LEGACY_V0,
    CURRENT_V1,
    FORWARD_UNKNOWN,
}

internal fun runtimeProfileSchemaRoute(values: Map<String, *>): RuntimeProfileSchemaRoute {
    if (!values.containsKey("schema_version")) {
        return RuntimeProfileSchemaRoute.LEGACY_V0
    }
    return if (values["schema_version"] == RUNTIME_PROFILE_SCHEMA_VERSION) {
        RuntimeProfileSchemaRoute.CURRENT_V1
    } else {
        RuntimeProfileSchemaRoute.FORWARD_UNKNOWN
    }
}

internal fun runtimeProfileStorageValues(profile: PersistedRuntimeProfile): Map<String, Any> = mapOf(
    "schema_version" to RUNTIME_PROFILE_SCHEMA_VERSION,
    "config_path" to profile.configPath,
    "config_digest" to profile.configDigest,
    "route_mode" to profile.routeMode,
    "quick_settings_eligible" to profile.quickSettingsEligible,
    "requires_bound_connect" to profile.requiresBoundConnect,
    "catalog_app_identity_required" to profile.catalogAppIdentityRequired,
    "lan_scope_version" to profile.lanScopeVersion,
    "core_egress_probe_required" to profile.coreEgressProbeRequired,
    "display_country" to profile.displayCountry,
    "display_node_code" to profile.displayNodeCode,
    "display_route_mode" to profile.displayRouteMode,
    "recovery_until" to profile.recoveryUntil,
    "access_expires_at" to profile.accessExpiresAt,
)

internal fun decodeRuntimeProfileStorage(
    values: Map<String, *>,
    configExists: (String) -> Boolean,
): PersistedRuntimeProfile? {
    if (runtimeProfileSchemaRoute(values) == RuntimeProfileSchemaRoute.FORWARD_UNKNOWN) {
        return null
    }
    val configPath = (values["config_path"] as? String)
        ?.trim()
        ?.takeIf { it.isNotEmpty() && configExists(it) }
        ?: return null
    return PersistedRuntimeProfile(
        configPath = configPath,
        configDigest = (values["config_digest"] as? String)
            ?.takeIf(::isRuntimeProfileDigest).orEmpty(),
        routeMode = (values["route_mode"] as? String).orEmpty(),
        quickSettingsEligible = values["quick_settings_eligible"] as? Boolean ?: false,
        requiresBoundConnect = values.containsKey("requires_bound_connect") &&
            values["requires_bound_connect"] != false,
        catalogAppIdentityRequired = values["catalog_app_identity_required"] == true,
        lanScopeVersion = values["lan_scope_version"] as? Int ?: 0,
        coreEgressProbeRequired = values["core_egress_probe_required"] as? Boolean ?: true,
        displayCountry = (values["display_country"] as? String).orEmpty(),
        displayNodeCode = (values["display_node_code"] as? String).orEmpty(),
        displayRouteMode = (values["display_route_mode"] as? String).orEmpty(),
        restartOnly = values["restart_only"] == true,
        recoveryUntil = values["recovery_until"] as? Long ?: 0L,
        accessExpiresAt = values["access_expires_at"] as? Long ?: 0L,
    )
}

/**
 * Keeps only the private materialized runtime path so the Quick Settings tile
 * can reuse the profile after the Flutter activity has left memory. Access
 * tokens, raw provider payloads and routing preferences never enter this store.
 */
internal object AndroidRuntimeProfileStore {
    private const val PREFERENCES_NAME = "pokrov_runtime_profile"
    private const val SERVICE_RESTART_DIGEST = "service_restart_digest"
    private const val RESTART_ONLY = "restart_only"

    @Synchronized
    fun restoreForServiceStart(context: Context, systemAlwaysOn: Boolean): PersistedRuntimeProfile? {
        val profile = load(context, allowRestartOnly = true) ?: return null
        val restartDigest = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            .getString(SERVICE_RESTART_DIGEST, null)
        val eligible = profile.canResumeService(restartDigest) || systemAlwaysOn && profile.canStartFromQuickSettings()
        return if (eligible) restoreIntoRuntimeState(context, profile) else null
    }

    @Synchronized
    fun confirmServiceRestart(context: Context, digest: String) {
        val preferences = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
        if (preferences.getString(SERVICE_RESTART_DIGEST, null) == digest ||
            !AndroidRuntimeState.hasProvenActiveProfile(digest) ||
            load(context)?.canResumeService(digest) != true) return
        preferences.edit().putString(SERVICE_RESTART_DIGEST, digest).commit()
    }

    @Synchronized
    fun renewServiceRecoveryAlarm(context: Context, digest: String): Boolean =
        AndroidVpnRecoveryAlarm.supported &&
            context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
                .getString(SERVICE_RESTART_DIGEST, null) == digest &&
            AndroidVpnRecoveryAlarm.schedule(context)

    @Synchronized
    fun cancelServiceRestart(context: Context) {
        AndroidVpnRecoveryAlarm.cancel(context)
        val preferences = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
        if (preferences.contains(SERVICE_RESTART_DIGEST)) {
            preferences.edit().remove(SERVICE_RESTART_DIGEST).commit()
        }
    }

    fun writePrivateConfig(target: File, content: String) {
        target.parentFile?.mkdirs()
        val next = File(target.parentFile, "${target.name}.next")
        next.writeText(content)
        next.setReadable(false, false)
        next.setWritable(false, false)
        next.setExecutable(false, false)
        check(next.setReadable(true, true)) { "Could not restrict profile read access." }
        check(next.setWritable(true, true)) { "Could not restrict profile write access." }
        // POSIX rename replaces atomically; on failure the previous file remains.
        android.system.Os.rename(next.absolutePath, target.absolutePath)
    }

    @Synchronized
    fun stageRecovery(context: Context, digest: String, route: AndroidRecoveryRoute,
                      eligible: () -> Boolean): PersistedRuntimeProfile? {
        val previous = readStored(context) ?: return null
        val next = route.profile
        if (!previous.canStageRecovery(digest, route) || !eligible()) return null
        save(context, next)
        writePrivateConfig(File(next.configPath), route.config)
        AndroidRuntimeState.markConnectionRequested()
        AndroidRuntimeState.markProfileStaged(next.configPath, preserveConnectionPending = true,
            profileDigest = next.configDigest)
        return next
    }

    @Synchronized
    fun save(context: Context, profile: PersistedRuntimeProfile) {
        AndroidVpnRecoveryAlarm.cancel(context)
        val editor = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
        for ((key, value) in runtimeProfileStorageValues(profile)) {
            when (value) {
                is String -> editor.putString(key, value)
                is Boolean -> editor.putBoolean(key, value)
                is Int -> editor.putInt(key, value)
                is Long -> editor.putLong(key, value)
            }
        }
        check(editor.commit()) { "profile_staging_failed" }
    }

    @Synchronized
    fun load(context: Context, allowRestartOnly: Boolean = false): PersistedRuntimeProfile? =
        readStored(context, allowRestartOnly)?.takeIf {
            it.recoveryUntil == 0L || System.currentTimeMillis() < it.recoveryUntil
        }

    private fun readStored(context: Context, allowRestartOnly: Boolean = false): PersistedRuntimeProfile? {
        val preferences = context.getSharedPreferences(
            PREFERENCES_NAME,
            Context.MODE_PRIVATE,
        )
        val values = preferences.all
        val schemaRoute = runtimeProfileSchemaRoute(values)
        if (schemaRoute == RuntimeProfileSchemaRoute.FORWARD_UNKNOWN) {
            // Do not reuse or erase state owned by a newer app. This keeps the
            // current runtime fail-closed while preserving downgrade recovery.
            return null
        }
        val profile = decodeRuntimeProfileStorage(values) { path -> File(path).isFile }
        if (profile == null) {
            clear(context)
            return null
        }
        if (schemaRoute == RuntimeProfileSchemaRoute.LEGACY_V0) {
            if (runCatching { save(context, profile) }.isFailure) return null
        }
        return profile.takeIf { allowRestartOnly || !it.restartOnly }
    }

    @Synchronized
    fun clear(context: Context) {
        AndroidVpnRecoveryAlarm.cancel(context)
        check(context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()) { "profile_invalidation_failed" }
    }

    /**
     * The egress probe has rejected the selected outbound. Commit the profile
     * deletion synchronously before dropping the in-memory staged pointer, so
     * a Quick Settings click cannot revive this configuration while Flutter is
     * absent.
     */
    @Synchronized
    fun failClosedAfterCoreEgressFailure(
        context: Context,
        failureKind: String,
        message: String,
        stopReason: String,
    ) {
        clear(context)
        AndroidRuntimeState.markStoppedAfterCoreEgressFailure(
            failureKind = failureKind,
            message = message,
            stopReason = stopReason,
        )
    }

    /** A received lease revoke must survive tile/service reuse without Flutter.
     * Keep a concurrently staged different profile and the running TUN intact.
     * A failed commit is not acknowledged as durable invalidation.
     */
    @Synchronized
    fun invalidateMatchingProfile(context: Context, profileDigest: String, retainFullTunnelRestart: Boolean = false): Boolean {
        val durable = try {
            val preferences = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
            val values = preferences.all
            when {
                runtimeProfileSchemaRoute(values) == RuntimeProfileSchemaRoute.FORWARD_UNKNOWN -> false
                values["config_digest"] == profileDigest && retainFullTunnelRestart &&
                    load(context, allowRestartOnly = true)?.canRetainAfterCatalogControl(
                        preferences.getString(SERVICE_RESTART_DIGEST, null)) == true ->
                    preferences.edit().putBoolean(RESTART_ONLY, true).commit()
                values["config_digest"] == profileDigest || values.isEmpty() -> {
                    AndroidVpnRecoveryAlarm.cancel(context)
                    // commit() can clear memory even when the disk write fails.
                    // Retry that write instead of treating empty memory as proof.
                    preferences.edit().clear().commit()
                }
                else -> preferences.edit().commit()
            }
        } catch (_: Exception) { false }
        AndroidRuntimeState.invalidateStagedProfile(expectedDigest = profileDigest)
        return durable
    }

    @Synchronized
    fun restoreIntoRuntimeState(context: Context): PersistedRuntimeProfile? =
        load(context)?.let { restoreIntoRuntimeState(context, it) }

    private fun restoreIntoRuntimeState(context: Context, profile: PersistedRuntimeProfile): PersistedRuntimeProfile? {
        AndroidRuntimeState.resolveEnvironment(context) ?: return null
        if (AndroidRuntimeState.stagedConfigPath().isNullOrBlank()) {
            AndroidRuntimeState.markProfileStaged(
                profile.configPath, profileDigest = profile.configDigest,
                requiresBoundConnect = profile.requiresBoundConnect,
            )
        }
        return profile
    }
}
