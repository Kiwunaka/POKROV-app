# Repository map

Android and Windows are the public hosts. Follow the [release procedure](../operations/cutover-readiness.md) and [AGENTS.md](../../AGENTS.md) for operations and approval.

## Packages and source entrypoints

From the package directory run `flutter analyze` and `flutter test test/<file>` for the relevant behavior.

| Feature | Entry point | Focused check |
| --- | --- | --- |
| Bootstrap, shell composition and persisted preferences | [library parts](../../packages/app_shell/lib/app_shell.dart), [shell state](../../packages/app_shell/lib/src/shell/seed_shell.dart) | [bootstrap](../../packages/app_shell/test/app_first_runtime_bootstrap_test.dart) |
| Connection, cancel, recovery and country selection | [connection manager](../../packages/app_shell/lib/src/connection/connection_manager.dart) | [connection](../../packages/app_shell/test/connection_manager_test.dart) |
| Account session and sign-in | [account](../../packages/app_shell/lib/src/features/profile/account_session_coordinator.dart) | [session](../../packages/app_shell/test/account_session_coordinator_test.dart) |
| Managed profile lifecycle | [profile](../../packages/app_shell/lib/src/shell/managed_profile_lifecycle.dart) | [refresh](../../packages/app_shell/test/managed_profile_lifecycle_test.dart) |
| WARP lifecycle | [WARP](../../packages/app_shell/lib/src/warp/pokrov_warp_lifecycle.dart) | [lifecycle](../../packages/app_shell/test/warp_lifecycle_contract_test.dart) |
| Client update | [update](../../packages/app_shell/lib/src/features/update/client_update.dart) | [coordinator](../../packages/app_shell/test/client_update_coordinator_test.dart) |
| Support conversation | [controller](../../packages/app_shell/lib/src/features/support/support_conversation_controller.dart) | [messages](../../packages/app_shell/test/support_conversation_controller_test.dart) |
| Home, Locations, Rules, Profile, rewards and Diagnostics actions | [feature adapters](../../packages/app_shell/lib/src/features/) | [shell tests](../../packages/app_shell/test/) |
| Screens, widgets and view data | [app_ui](../../packages/app_ui/lib/pokrov_app_ui.dart), [widgets](../../packages/app_ui/lib/src/) | [screens](../../packages/app_ui/test/screens_smoke_test.dart) |
| Runtime engine, native bindings and capability negotiation | [runtime_engine](../../packages/runtime_engine/lib/runtime_engine.dart) | [engine](../../packages/runtime_engine/test/runtime_engine_test.dart) |
| Candidate probes | [probe](../../packages/runtime_engine/lib/src/candidate_probe.dart) | [probe](../../packages/runtime_engine/test/candidate_probe_test.dart) |
| Access, routing, platform permissions and lifecycle | [core_domain](../../packages/core_domain/README.md), [platform_contracts](../../packages/platform_contracts/README.md) | [consumers](../../packages/app_shell/test/) |
| Event identities, bounded dispatch and retention | [observability_contracts](../../packages/observability_contracts/README.md), [observability_runtime](../../packages/observability_runtime/README.md) | [dispatch](../../packages/observability_runtime/test/observability_runtime_test.dart) |
| Diagnostic snapshots, encrypted reports and safe support context | [collectors](../../packages/diagnostics_collectors/README.md), [bundle](../../packages/support_bundle/README.md), [context](../../packages/support_context/README.md) | [bundle](../../packages/support_bundle/test/support_bundle_test.dart) |

The new UI's ownership, actions and Diagnostics redaction boundary are in
[DESIGN.md](../../DESIGN.md). Product choices are in the
[product contract](../product/client-product-contract.md). Runtime preparation
and cancellation details belong to [bootstrap workflow](bootstrap-workflow.md).

## Platform hosts

| Path | Owns |
| --- | --- |
| [Android host](../../apps/android_shell/README.md) | Android entrypoint, permissions and Kotlin/JNI boundary. [Manifest test](../../apps/android_shell/test/android_manifest_test.dart) |
| [Android runtime bridge](../../apps/android_shell/android/app/src/main/kotlin/space/pokrov/pokrov_android_shell/AndroidPlatformRuntimeBridge.kt) / [VPN service](../../apps/android_shell/android/app/src/main/kotlin/space/pokrov/pokrov_android_shell/PokrovRuntimeVpnService.kt) | Native lifecycle, TUN/network ownership and foreground VPN service. [Bridge test](../../apps/android_shell/android/app/src/test/kotlin/space/pokrov/pokrov_android_shell/AndroidPlatformRuntimeBridgeTest.kt) |
| [Windows host](../../apps/windows_shell/README.md) / [native sources](../../apps/windows_shell/windows/) | Flutter host, installed privileged service, tray and OS integration. [Service test](../../apps/windows_shell/test/windows_service_bridge_test.dart) |
| [iOS](../../apps/ios_shell/README.md), [macOS](../../apps/macos_shell/README.md), [Linux](../../apps/linux_shell/README.md) | Engineering/readiness hosts; not part of the current public pair |

Host entrypoints use the shared packages. Platform privileges and native
lifecycle stay behind the [runtime contract](platform-privilege-runtime-contract.md);
secure session and preference rules stay in [persisted state](persisted-state-contract.md).
UI widgets do not create authentication, entitlements or connection proof.

## Runtime artifacts and release tooling

| Path | Role |
| --- | --- |
| [scripts guide](../../scripts/README.md) | Platform-specific sync, validation and packaging entrypoints |
| [runtime-artifacts.seed.json](../../config/runtime-artifacts.seed.json) | Default pinned artifact/dependency identities; currently the retained Windows binding |
| [Android builder](../../scripts/build-android-production.ps1) | Production signing and version/ABI checks; supports explicit RuntimeArtifactsPath and platform-scoped sync |
| [Windows builder](../../scripts/build-windows-release.ps1) / [reproducible wrapper](../../scripts/build-windows-release-reproducible.ps1) | Existing desktop binding, packaging and optional trusted signing; wrapper uses a temporary P: mapping |
| [version parity](../../scripts/check-client-version-parity.ps1) / [runtime sync](../../scripts/sync-pokrov-core-runtime.ps1) | Exact source/version/artifact validation and explicit platform selection |
| [test runner](../../scripts/run-tests.ps1) | Listed workspace Flutter checks and Android unit-test flavors; focused checks normally run in the changed package |

`config/local/`, host build outputs and native artifact slots remain generated
and ignored; no credentials, raw profiles or release binaries belong in Git.
Tests live beside their owning packages or hosts.
