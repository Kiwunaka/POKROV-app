# Client bootstrap and runtime preparation

## Local setup

1. Run `scripts/bootstrap-workspace.ps1` from the repository root. It prepares ignored local config from templates, resolves the Flutter workspace and fills missing Android Gradle wrapper files using a temporary Flutter project. It keeps existing host customization.
2. For an affected native host, validate the [selected runtime](../../scripts/README.md#runtime-selection) with `scripts/check-client-version-parity.ps1 -Platforms <platform>`. Pass the same runtime manifest used by the build. Sync only the host that needs a new binding.
3. Run focused Flutter analysis and tests in the affected package. `scripts/run-tests.ps1` is the workspace runner and includes Android direct/store unit tests.
4. Use the host and build entrypoints in the [repository map](folder-structure.md).

## Start, stop and recovery

The shell restores [persisted state](persisted-state-contract.md), reads the installed host and Core capabilities and opens the authenticated account session. Bootstrap can discover readiness without staging a profile or asking for VPN privileges. The connection manager owns one active operation, its selected network, policy snapshot, admitted candidates and cancellation budget.

The runtime package verifies and materializes a managed profile for the selected route mode. The profile can come from the authenticated backend or from the protected cache while ordinary access remains valid. Reevaluate entitlement, policy and catalog restrictions at reuse. Cached location display data cannot restore a connection. Service restrictions or revocation must settle on the affected runtime before another route can use it.

For an automatic bridge connection, the protected cache prioritizes an independent physical bridge and an ordinary direct VPN route when available. Recovery keeps a direct VPN option within its three probes if the first two options both require bridges.

For parallel relay catalogs, the picker groups physical relays by exit and method. The protected cache keeps their individual candidate references. A manual selection can recover on another relay of the same method in the same country. If the method fails, the client can offer a temporary alternative. When the API changes reference formats, a 409 triggers fresh discovery with the original constraints. An explicitly refused candidate is excluded from that attempt.

On Android and Windows, ordinary Auto keeps server priority groups and gives the last proven path on the network a head start. If all three initial Android probes or all four Windows probes would use one network transport, the last slot goes to an eligible peer on the other transport (TCP or UDP) within the same group. This applies to online and cached profiles. Manual choices and recovery keep their existing ordering. Among successful probes with limited UDP, the client retains the first proven path or requires at least a 20% shorter native probe to replace an unpinned choice during the existing UDP wait.

During initial selection, a working bridge with verified UDP takes priority over a TCP-only peer. A limited bridge stays ahead of the direct group. After the tunnel is confirmed, the app warns about calls and games and checks eligible cached alternatives in the background. Switching requires a tap and fresh TCP and UDP proof on the same network with the original settings. Closing the notice leaves the connection alone.

For a manual ordinary server or bridge, try the saved selection first. An equivalent route keeps the country, transport profile, protocol, protection and direct or bridge ingress, including the bridge transport. A confirmed unavailable selection can trigger a fresh country catalog lookup using the last known choice as a constraint. Only currently admitted material is eligible. A proven replacement can recover from the protected cache while the API is unreachable. The replacement leaves preferences unchanged, so the next connection after a user stop starts with the original choice.

When a manual country has no working route, Home and the protection center offer a different country for one session. If both API origins are offline, automatic whitelist probes stay in the selected country until the user accepts a different country from the authorized cache. Only a managed-profile response with HTTP 409 and `country_exit_reboot` permits an automatic switch with a notice. A failed manual protocol offers another admitted protocol in the same country with the same direct or bridge ingress. Acceptance starts a fresh connection check. A temporary route uses a separate protected cache slot, stays selected across reconnects and is excluded from Android Quick Settings. A failed initial switch, user stop or account change restores the saved selection.

Android and Windows require a separate unexpired room grant for paired profiles. After ordinary routes and independently testable alternatives fail, automatic selection may start a single authorized VK Teams call directly on an idle VPN. A temporary probe would leave that call before use. The native host still has to verify egress. A room deadline ends only that route, including offline recovery.

The native host accepts the prepared identity and owns the VPN service or installed privileged helper. Start, cancel, restart, stop and proof results are scoped to that identity. A stale callback or completed previous operation does not settle the current attempt. If route intent or uplink changes while connecting, invalidate the affected work. See the [host runtime contract](platform-privilege-runtime-contract.md).

Use the runtime's owned egress check for the selected route before reporting a usable connection. Windows uses the longer carrier timeout for Slipstream's initial and periodic HTTPS checks. A resolved address, native process start or transport socket alone does not establish protection. A failed reserve or expired grant must not be presented as an active route.

Full mode uses the chosen VPN exit by default. With local access enabled, Discord can use the device's ordinary IP after the platform verifies the signed service rule and the local connection. If local access fails, Discord uses the VPN. On Windows, Full and Russia Direct send downloads from known Steam content servers directly.

After an interrupted Android catalog check, Full and Russia Direct may restore VPN rules for the current connection only. A matching fresh signed catalog and a signed control response for the exact prepared profile are both required. The original expiry, deny rules and revocations stay in force. Direct exceptions from the catalog, local access and gateway grants cannot be restored by this check. Protection history shows the number of interrupted checks and the outcome.

YouTube traffic within the VPN uses BOOST first, including on a manual US connection. The managed response supplies a separate, revision-bound `youtube_boost_material` when the device advertises `pokrov_youtube_boost_v1`. Its VLESS hops are isolated from the general candidate list. If the grant is missing or the path fails, YouTube uses the selected route. Explicit app exclusions and access restrictions still apply. The local bypass toggle no longer applies to YouTube.

## Update handoff

The About sheet can retry a validated update after a failed download or missing install permission. Automatic prompts are deduplicated. Android accepts the stable channel and a bounded metadata record with the canonical GitHub release asset, size and SHA-256. The direct flavor verifies the downloaded APK, package identity, version increase, SDK/ABI and signing continuity before handing it to the OS installer. The store flavor opens only the configured Play listing.
