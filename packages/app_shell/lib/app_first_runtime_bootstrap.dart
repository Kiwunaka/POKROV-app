import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart'
    show AesGcm, Hkdf, Hmac, KeyPairType, SecretBox, SecretKey, Sha256, SimpleKeyPair, SimplePublicKey, X25519;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pokrov_core_domain/core_domain.dart';

import 'whitelist_preference.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart'
    show KnownOperationalErrorCodes, PortalFailureReason, connectionClosedGuardCodes,
        connectionFailureOperations, managedProfileFailureKinds, localPreparationFailures;
import 'package:pokrov_observability_runtime/observability_runtime.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';
import 'package:pokrov_support_bundle/support_bundle.dart';

import 'routing_catalog_contract.dart';
import 'smart_access_profile.dart';
import 'offline_invitation_contract.dart';
export 'offline_invitation_contract.dart';
import 'app_shell.dart' show ConnectionOperationSuperseded;
import 'client_routing_preferences.dart';
import 'src/connection/candidate_ranker_model.dart';
export 'src/connection/candidate_ranker_model.dart';
import 'routing_catalog_policy.dart';
import 'src/features/rules/routing_catalog_store.dart';
import 'src/features/rules/ru_app_catalog.dart';
import 'src/features/rules/smart_access_policy_store.dart';
import 'src/features/rules/transport_manifest_store.dart';
import 'src/features/rules/transport_manifest_time.dart';
import 'src/observability/release_health_baseline.dart';
import 'src/shared/secure_storage.dart';
import 'src/shell/managed_profile_cache.dart';
import 'src/shell/runtime_connectivity_report.dart';
import 'src/warp/pokrov_warp_direct.dart';

part 'src/features/rules/transport_manifest_loader.dart';
part 'src/features/rules/transport_profile_loader.dart';
part 'src/features/rules/transport_profile_preparation.dart';
part 'src/features/rules/transport_payload_preparation.dart';
part 'src/connection/smart_connect_resolver.dart';
part 'src/connection/candidate_ranker_shadow.dart';
part 'src/connection/managed_manifest_decoder.dart';
part 'src/connection/offline_invitation_bootstrap.dart';
part 'src/features/rewards/rewards_data.dart';
part 'src/observability/runtime_stats_outbox.dart';
part 'src/observability/connection_diagnostics.dart';
part 'src/observability/startup_diagnostics.dart';
part 'src/features/support/client_care.dart';
part 'src/features/support/support_outbox.dart';
part 'src/features/onboarding/device_link_client.dart';
part 'src/features/profile/checkout_client.dart';
part 'src/features/profile/device_session_key.dart';

/// Build identity shared by provisioning, update checks, and diagnostics.
///
/// Release builds pass `--dart-define=POKROV_APP_VERSION=<package-version>`.
/// The fallback keeps ordinary local runs aligned with the current host
/// package base version (without Android's build number).
const pokrovClientVersion = String.fromEnvironment(
  'POKROV_APP_VERSION',
  defaultValue: '2.0.0',
);
const pokrovClientBuildNumber = String.fromEnvironment(
  'POKROV_BUILD_NUMBER',
  defaultValue: '0',
);
const pokrovSupportSigningKeyId = String.fromEnvironment(
  'POKROV_SUPPORT_SIGNING_KEY_ID',
);
const pokrovSupportSigningPublicKeyB64 = String.fromEnvironment(
  'POKROV_SUPPORT_SIGNING_PUBLIC_KEY_B64',
);

const _platformErrorCodeHeader = 'X-POKROV-Auth-Error';
const _correlationIdHeader = 'X-Correlation-ID';
const _androidCoreEgressProbeUrl =
    'https://api.pokrov.space/api/public/authenticated-egress-probe';
const _smartConnectProfileRefreshTimeout = Duration(seconds: 6);
const _attemptTransports = {
  'vless_reality', 'vless_grpc_tls', 'xhttp_reality', 'xhttp_tls',
  'vless_dnstt_noise', 'vless_slipstream_tls', 'vless_mts_noise', 'vless_avito_openflux', 'vless_vk_reality',
  'bitrix_hy2', 'vk_teams_hy2', 'yandex_board_hy2', 'bitrix_board_hy2', 'mtslink_vless', 'ktalk_vless',
  'naive', 'hysteria2', 'awg31', 'warp',
};
String _catalogFeatures(HostPlatform platform, Iterable<RuntimeTransportFeature> features) {
  final names = [
    for (final feature in features) feature.wireName,
    if (platform == HostPlatform.android || platform == HostPlatform.windows) 'pokrov_device_vless_v1',
    if ((platform == HostPlatform.android || platform == HostPlatform.windows) &&
        features.contains(RuntimeTransportFeature.youtubeFailover)) 'pokrov_youtube_boost_v1',
  ]..sort();
  return names.join(',');
}

const _additionalCatalogFeatures = {
  RuntimeTransportFeature.slipstreamVless,
  RuntimeTransportFeature.mtsVless,
  RuntimeTransportFeature.roomHy2,
  RuntimeTransportFeature.roomVless,
};
const _windowsDiscordUpdaterPath =
    r'(?i)[\\/]Discord[\\/](?:app-[^\\/]+[\\/])?Update\.exe$';
const _windowsSelectedServiceDomains = <String, List<String>>{
  'discord.exe': <String>[
    'discord.com', 'discord.gg', 'discordapp.com', 'discordapp.net',
  ],
  'telegram.exe': <String>[
    'telegram.org', 't.me', 'telegram.me', 'telegram.dog',
  ],
  'youtube.exe': <String>[
    'youtube.com', 'youtu.be', 'youtube-nocookie.com',
    'googlevideo.com', 'ytimg.com', 'youtubei.googleapis.com',
  ],
};
const _ownedTransportLabProfiles = <String>{
  'awg2_lab',
  'awg31_lab',
  'hy2_lab',
};
const _appFirstSessionCredentialsVersion = 1;
const _appFirstBootstrapStateVersion = 1;
final _platformErrorCodePattern = RegExp(r'^[a-z0-9_]{1,64}$');

/// Selects the managed TUN MTU before handing the profile to a native host.
///
/// Integer values inside the IPv6-safe 1280..1500 interval are preserved.
/// Missing, malformed, and out-of-range control-plane values fail closed to
/// the conservative default. Native hosts apply their platform interface
/// ceiling again immediately before creating the TUN device.
int selectSafeTunMtu(Object? value) {
  if (value is! int || value < 1280 || value > 1500) {
    return 1280;
  }
  return value;
}

abstract interface class ManagedProfileBootstrapper {
  Future<ManagedProfilePayload> resolveManagedProfile({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    List<String> selectedApps = const <String>[],
    String preferredNodeCode = '',
    String preferredVariantId = 'direct',
    String preferredCountryCode = '',
    String preferredCandidateRef = '',
    Set<String> excludedNodeCodes = const <String>{},
    String tcpFallbackFromRevision = '',
    Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease,
    bool selectCandidate = true,
    bool autoProbe = false,
    void Function(Map<String, int>)? onFirstConnect,
    void Function(bool)? onAccessWaiting,
    String selectedCandidateRef = '',
    bool cacheResult = true,
    bool waitForVpnNode = false,
    Duration? timeout,
    Future<void>? cancelled,
  });
}

class _ManagedProfileCancelled implements Exception {
  const _ManagedProfileCancelled();

  @override
  String toString() => 'managed_profile_cancelled';
}

/// Owns network handles created by one bootstrap operation and its children.
final _managedRequestOwners = Expando<_ManagedProfileRequests>();

class _ManagedProfileRequests {
  _ManagedProfileRequests(Future<void>? cancelled, {this.whitelistPrefetch = false}) {
    if (cancelled != null) {
      unawaited(cancelled.then((_) {
        _cancelled = true;
        _cancelledSignal.complete();
        for (final client in _clients) {
          client.close(force: true);
        }
        _clients.clear();
        for (final connection in _connections) {
          connection.cancel();
        }
        _connections.clear();
      }));
    }
  }

  final bool whitelistPrefetch;
  bool _cancelled = false;
  final _cancelledSignal = Completer<void>();
  final _clients = <HttpClient>{};
  final _connections = <ConnectionTask<Socket>>{};
  bool get isCancelled => _cancelled;

  void requireActive() {
    if (_cancelled) throw const _ManagedProfileCancelled();
  }

  Future<T> wait<T>(Future<T> operation) => Future.any([
    operation,
    _cancelledSignal.future.then<T>((_) => throw const _ManagedProfileCancelled()),
  ]);

  HttpClient attach(HttpClient client) {
    if (_cancelled) {
      client.close(force: true);
      throw const _ManagedProfileCancelled();
    }
    _clients.add(client);
    _managedRequestOwners[client] = this;
    return client;
  }

  void close(HttpClient client) {
    _clients.remove(client);
    client.close(force: true);
  }

  void attachConnection(ConnectionTask<Socket> connection) {
    if (_cancelled) {
      connection.cancel();
    } else {
      _connections.add(connection);
    }
  }

  void closeConnection(ConnectionTask<Socket> connection) {
    _connections.remove(connection);
    connection.cancel();
  }
}

class ManagedProfileCacheInputs {
  const ManagedProfileCacheInputs({
    required this.hostPlatform,
    required this.routeMode,
    this.selectedApps = const <String>[],
    this.preferredNodeCode = '',
    this.preferredVariantId = 'direct',
    this.preferredCountryCode = '',
    this.preferredCandidateRef = '',
    this.temporary = false,
  });

  final bool temporary;
  final HostPlatform hostPlatform;
  final RouteMode routeMode;
  final List<String> selectedApps;
  final String preferredNodeCode;
  final String preferredVariantId;
  final String preferredCountryCode;
  final String preferredCandidateRef;

  String get whitelist => whitelistProfile(preferredCandidateRef);
  // Keep the original proven profile intact while the temporary route is active.
  String get cacheSlot => temporary && whitelist.isEmpty ? 'temporary_route' : whitelist;

  static const autoBridgeTag = 'pokrov-bridge-auto';

  // Probe the chosen bridge in isolation. Only the live tunnel may fall back
  // to the matching direct VLESS exit without a new API request.
  ManagedProfilePayload withAutoBridgeReserve(ManagedProfilePayload payload, String? coreVersion) {
    final selected = payload.materialCandidate;
    if (selected == null || selected.bridgeId == 'rf2-awg-de2' || selected.deliveryEndpointId != null ||
        selected.protocol != 'vless' || selected.warpMode != null || selected.usesWhitelistTransport ||
        preferredCandidateRef.isNotEmpty || preferredNodeCode.isNotEmpty || temporary ||
        payload.outageProbeOnly || !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      return payload;
    }
    // Core 1.2.4 introduced preferred_outbounds.
    final version = RegExp(r'^v?(\d{1,5})\.(\d{1,5})\.(\d{1,5})(?:[+-].*)?$').firstMatch(coreVersion ?? '');
    if (version == null) return payload;
    final release = (int.parse(version[1]!), int.parse(version[2]!), int.parse(version[3]!));
    if (release case (0, _, _) || (1, < 2, _) || (1, 2, < 4)) return payload;
    final peers = payload.transportCatalog!.candidates.where((row) =>
        row.nodeCode == selected.nodeCode && row.profileRef == selected.profileRef &&
        row.warpMode == null && row.deliveryEndpointId == null &&
        row.protocol == selected.protocol && row.transport == selected.transport &&
        row.protection == selected.protection && !row.usesWhitelistTransport);
    if (selected.bridgeId == null) {
      // Only bridges ranked ahead of direct have admission headroom. Keep the
      // proven direct path first at startup until Core gets a live bridge probe.
      final materials = payload.candidateMaterials;
      final bridges = peers.where((row) => row.bridgeId != null && row.bridgeId != 'rf2-awg-de2' &&
          row.priority < selected.priority &&
          materials[row.candidateRef]?.materialCandidate?.candidateRef == row.candidateRef).toList()
        ..sort((a, b) => a.priority.compareTo(b.priority));
      if (bridges.isEmpty) return payload;
      return _preferReturningBridge(payload, bridges.map((row) => materials[row.candidateRef]!));
    }
    if (!peers.any((row) => row.bridgeId == null)) return payload;

    final config = jsonDecode(payload.configPayload) as Map<String, dynamic>;
    final rows = (config['outbounds'] as List).cast<Map<String, dynamic>>();
    final byTag = {for (final row in rows) row['tag']: row};
    final selector = byTag[config['route']?['final']];
    const tag = autoBridgeTag;
    if (selector == null || selector['type'] != 'selector' || byTag.containsKey(tag)) return payload;
    final via = byTag[selector['default']];
    if (via == null || via['type'] != 'vless' || via['detour'] == null || via['uuid'] == null ||
        via['tls']?['enabled'] != true) return payload;
    final direct = rows.where((row) => row['type'] == 'vless' && row['detour'] == null &&
        row['tag'] != via['detour'] && row['tls']?['enabled'] == true &&
        const ['server', 'server_port', 'uuid', 'flow'].every((key) => via[key] == row[key]) &&
        row['tls']?['reality']?['enabled'] == via['tls']?['reality']?['enabled'] &&
        row['transport']?['type'] == via['transport']?['type']).singleOrNull;
    if (direct == null) return payload;
    rows.add({
      'type': 'urltest', 'tag': tag, 'url': _androidCoreEgressProbeUrl, 'interval': '1m',
      'outbounds': [via['tag'], direct['tag']], 'preferred_outbounds': [via['tag']],
      'interrupt_exist_connections': false,
    });
    selector['outbounds'] = [tag];
    selector['default'] = tag;
    return payload.copyWith(configPayload: jsonEncode(config));
  }

  ManagedProfilePayload _preferReturningBridge(
      ManagedProfilePayload payload, Iterable<ManagedProfilePayload> bridges) {
    final config = jsonDecode(payload.configPayload) as Map<String, dynamic>;
    final rows = (config['outbounds'] as List).cast<Map<String, dynamic>>();
    final byTag = {for (final row in rows) row['tag']: row};
    final selector = byTag[config['route']?['final']];
    final group = byTag[selector?['default']];
    if (selector?['type'] != 'selector' || group == null || group['type'] != 'urltest' ||
        group['preferred_outbounds'] is! List || group['outbounds'] is! List) return payload;
    final direct = byTag[(group['preferred_outbounds'] as List).singleOrNull];
    if (direct == null || direct['type'] != 'vless' || direct['detour'] != null) return payload;
    for (final peer in bridges) {
      if (peer.transportCatalog?.revision != payload.transportCatalog!.revision) continue;
      final source = jsonDecode(peer.configPayload) as Map<String, dynamic>;
      final via = (source['outbounds'] as List).whereType<Map>()
          .where((row) => row['type'] == 'vless' && row['detour'] != null).singleOrNull;
      if (via == null || !(group['outbounds'] as List).contains(via['tag'])) continue;
      final path = byTag[via['tag']];
      if (path == null || path['detour'] != via['detour'] ||
          !const ['server', 'server_port', 'uuid'].every((key) => path[key] == direct[key] && path[key] == via[key])) continue;
      group['preferred_outbounds'] = [via['tag']];
      return payload.copyWith(configPayload: jsonEncode(config));
    }
    return payload;
  }

  /// Use the admitted catalog to interpret a manual selection. An opaque ref
  /// alone cannot establish the country, transport or type of ingress.
  TransportCandidate? manualRoute(TransportCandidateCatalog catalog, {TransportCandidate? proven}) {
    if (preferredVariantId != 'direct') return null;
    final ref = preferredCandidateRef;
    if (whitelist.isNotEmpty) {
      if (!relayProfiles.contains(whitelist) || isAutomaticWhitelistPreference(ref)) return null;
      final peers = catalog.candidates.where((row) => row.profileRef == whitelist &&
          row.usesWhitelistTransport && whitelistExit(row.candidateRef) == whitelistExit(ref));
      final pin = peers.where((row) => row.candidateRef == ref).firstOrNull ?? peers.firstOrNull;
      if (pin != null && (relayHost(pin.candidateRef).isNotEmpty || relayHost(ref).isNotEmpty)) return pin;
      return proven != null && relayHost(proven.candidateRef).isNotEmpty &&
          proven.profileRef == whitelist ? proven : null;
    }
    if (ref.isEmpty && preferredNodeCode.isEmpty) return null;
    final original = ref.isNotEmpty
        ? catalog.candidates.where((row) => row.candidateRef == ref).firstOrNull
        : catalog.candidates.where((row) => row.nodeCode == preferredNodeCode &&
            row.bridgeId == null && row.warpMode == null && !row.usesWhitelistTransport).firstOrNull;
    // The latest authorized catalog may omit the retired route. Only a proven
    // profile bound to this exact account, device and preference can stand in.
    final selected = original ?? proven;
    if (selected == null || selected.warpMode != null || selected.usesWhitelistTransport ||
        selected.bridgeId == 'rf2-awg-de2') return null;
    return selected;
  }

  ManagedProfileCacheInputs forReboot(TransportCandidate target) => ManagedProfileCacheInputs(
    hostPlatform: hostPlatform, routeMode: routeMode, selectedApps: selectedApps, temporary: true,
    preferredCountryCode: target.countryCode,
    preferredCandidateRef: preferredNodeCode.isEmpty && preferredCandidateRef.isEmpty ? '' : target.candidateRef,
  );

  bool matchesRoute(TransportCandidate row, TransportCandidate? manual, {bool allowCountryChange = false}) {
    if (!usesSelectedWhitelistProfile(row, preferredCandidateRef)) return false;
    if (manual != null) {
      if (row.candidateRef == manual.candidateRef) return true;
      return row.warpMode == null && (allowCountryChange || row.countryCode == manual.countryCode) &&
          row.profileRef == manual.profileRef && row.protocol == manual.protocol &&
          row.transport == manual.transport && row.protection == manual.protection &&
          row.flow == manual.flow && row.network == manual.network &&
          (row.bridgeId == null) == (manual.bridgeId == null) && row.bridgeId != 'rf2-awg-de2' &&
          row.requiredFeatures.contains(RuntimeTransportFeature.xhttp) ==
              manual.requiredFeatures.contains(RuntimeTransportFeature.xhttp);
    }
    final pin = pinnedCandidatePreference(preferredCandidateRef);
    return (pin.isEmpty || row.candidateRef == pin) &&
        (preferredNodeCode.isEmpty || row.nodeCode == preferredNodeCode || row.warpMode == 'warp_direct');
  }

  List<TransportCandidate> reserves(TransportCandidate selected,
      Iterable<TransportCandidate> candidates, TransportCandidateCatalog catalog,
      {TransportCandidate? proven}) {
    final manual = manualRoute(catalog, proven: proven);
    final allowed = candidates.where((row) =>
        row.candidateRef != selected.candidateRef && matchesRoute(row, manual));
    if (manual == null) {
      return SmartConnectCandidateSelector.cacheAlternatives(selected, allowed,
          countryOnly: preferredCountryCode.isNotEmpty, catalog: catalog);
    }
    final rows = allowed.toList()..sort((a, b) => a.priority.compareTo(b.priority));
    final ingress = SmartConnectCandidateSelector._independentIngress(selected, rows);
    final seen = {selected.nodeCode, if (ingress != null) ingress.nodeCode};
    return [if (ingress != null) ingress, ...rows.where((row) => seen.add(row.nodeCode)),
        ...rows.where((row) => row != ingress && row.nodeCode == selected.nodeCode)].take(2).toList();
  }

  ManagedProfileCacheInputs forWhitelist(String profile) => ManagedProfileCacheInputs(
    hostPlatform: hostPlatform, routeMode: routeMode, selectedApps: selectedApps,
    preferredCandidateRef: automaticWhitelistPreference(profile),
  );

  String storageBinding(String accountId, String installId) =>
      (whitelist.isEmpty ? this : forWhitelist(whitelist)).binding(accountId, installId);

  String binding(String accountId, String installId) {
    final apps = selectedApps.map((app) => app.trim()).toSet().toList()..sort();
    final node = preferredNodeCode.trim().toLowerCase();
    return jsonEncode([
      accountId, installId, hostPlatform.name, routeMode.name, apps, node,
      node.isEmpty ? 'direct' : preferredVariantId.trim().toLowerCase(),
      if (preferredCountryCode.isNotEmpty || preferredCandidateRef.isNotEmpty)
        [preferredCountryCode.trim().toUpperCase(), preferredCandidateRef],
    ]);
  }
}

typedef ExitReview = ({int switchAfter, String rebootCountry, ManagedProfilePayload? profile});
typedef ExitRecoveryGrant = ({
  RuntimeProfileGrant access,
  Future<ExitReview?> Function(String source, String country, Future<void> cancelled) review,
});

abstract interface class ExitContinuityService {
  Future<ExitRecoveryGrant?> requestRecoveryGrant(ManagedProfileCacheInputs inputs,
      {required Set<RuntimeTransportFeature> features, required String? coreRelease,
      required String accessState, required bool Function() current});
}

abstract interface class CachedManagedProfileBootstrapper {
  Future<String?> successfulCandidateRef(
    ManagedProfileCacheInputs inputs, String networkSelectionKey);
  Future<ManagedProfilePayload?> loadCachedManagedProfile(
    ManagedProfileCacheInputs inputs, {
    bool preferProven = false,
    String selectedCandidateRef = '',
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  });
  Future<Map<String, ManagedProfilePayload>> loadCachedManagedCandidateProfiles(
    ManagedProfileCacheInputs inputs, {
    required Set<String> candidateRefs,
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  });
  Future<void> cacheResolvedManagedProfile(
    ManagedProfileCacheInputs inputs,
    ManagedProfilePayload payload, {
    Future<void>? cancelled,
    bool candidateOnly = false,
  });
  Future<void> refreshCachedManagedProfile(
    ManagedProfileCacheInputs inputs, {
    Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease,
    Future<void>? cancelled,
    String selectedCandidateRef = '',
    bool alternativesOnly = false,
  });
  Future<ManagedProfileOfflineState> classifyManagedProfileFailure(
    ManagedProfileCacheInputs inputs, {
    bool? networkAvailable,
    bool? captivePortal,
  });
  Future<void> markManagedProfileProven(
    ManagedProfileCacheInputs inputs,
    String entryId, {
    String? networkSelectionKey,
    String? offlineNetworkSelectionKey,
  });
}

enum ManagedProfileOfflineState {
  noNetwork,
  apiUnavailable,
  accessEnded,
  captivePortal;

  String get message => switch (this) {
    noNetwork => 'Нет сети. Подключись к Wi-Fi или мобильной сети.',
    apiUnavailable => 'Сервис недоступен. Используем сохранённый профиль, если он действителен.',
    accessEnded => 'Доступ закончился. Продли доступ, чтобы подключиться.',
    captivePortal => 'Войди в сеть Wi-Fi, затем повтори подключение.',
  };
}

typedef SmartConnectLatencyProbe = Future<int?> Function(
  SmartConnectNode node,
);

typedef AppFirstDeviceNameResolver = Future<String?> Function(
  HostPlatform hostPlatform,
);

typedef AppFirstAndroidAbiResolver = Future<String?> Function(
  HostPlatform hostPlatform,
);

const MethodChannel _appFirstRuntimeEngineChannel = MethodChannel(
  'space.pokrov/runtime_engine',
);
const _supportedAndroidUpdateAbis = <String>{
  'arm64-v8a',
  'armeabi-v7a',
  'x86_64',
};

Future<String?> _resolveAndroidUpdateAbi(HostPlatform hostPlatform) async {
  if (hostPlatform != HostPlatform.android) {
    return null;
  }
  try {
    final values = await _appFirstRuntimeEngineChannel.invokeListMethod<String>(
      'runtimeEngine.supportedAbis',
    );
    for (final value in values ?? const <String>[]) {
      final normalized = value.trim().toLowerCase();
      if (_supportedAndroidUpdateAbis.contains(normalized)) {
        return normalized;
      }
    }
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
  return null;
}

typedef AppFirstStateFileWriter = Future<void> Function(
  File file,
  String contents,
);

final Map<String, Future<void>> _appFirstStateFileWriteQueues =
    <String, Future<void>>{};

// In-memory cancellation only; no token/identity is exported or persisted here.
final _transportSelectionSessionObservers = <String, Set<void Function(_StoredBootstrapState)>>{};

void _notifyTransportSelectionSessionWrite(File file, _StoredBootstrapState state) {
  final key = file.absolute.path.toLowerCase();
  for (final observer in (_transportSelectionSessionObservers[key] ??
      <void Function(_StoredBootstrapState)>{}).toList(growable: false)) {
    observer(state);
  }
}

Future<T> _withAppFirstStateFileLock<T>(
  File file,
  Future<T> Function() operation,
) async {
  final target = file.absolute.path.toLowerCase();
  final previous = _appFirstStateFileWriteQueues[target];
  final completion = Completer<void>();
  _appFirstStateFileWriteQueues[target] = completion.future;
  if (previous != null) {
    try {
      await previous;
    } catch (_) {
      // A prior writer has already surfaced its failure to its caller.
    }
  }
  try {
    return await operation();
  } finally {
    completion.complete();
    if (identical(_appFirstStateFileWriteQueues[target], completion.future)) {
      _appFirstStateFileWriteQueues.remove(target);
    }
  }
}

Future<void> _writeAppFirstStateFileAtomically(
  File file,
  String contents,
) async {
  final nextFile = File('${file.path}.next');
  final backupFile = File('${file.path}.bak');
  await file.parent.create(recursive: true);

  if (await nextFile.exists()) {
    await nextFile.delete();
  }
  await nextFile.writeAsString(contents, flush: true);
  final decoded = jsonDecode(await nextFile.readAsString());
  if (decoded is! Map) {
    throw const FormatException('App-first state must be a JSON object.');
  }

  if (await backupFile.exists()) {
    await backupFile.delete();
  }
  if (await file.exists()) {
    await file.rename(backupFile.path);
  }

  try {
    await nextFile.rename(file.path);
  } catch (_) {
    if (!await file.exists() && await backupFile.exists()) {
      await backupFile.rename(file.path);
    }
    rethrow;
  }

  if (await backupFile.exists()) {
    await backupFile.delete();
  }
}

const _bootstrapProofHeader = 'X-POKROV-Bootstrap-Proof';

String _newBootstrapProof() {
  final random = Random.secure();
  final bytes = List<int>.generate(32, (_) => random.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}

abstract interface class AppFirstSessionSecretStore {
  Future<String> initialTrialProof(HostPlatform hostPlatform, String installId);
  Future<void> clearInitialTrialProof(HostPlatform hostPlatform, String installId);

  Future<String?> readSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  });

  Future<void> writeSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
    required String sessionToken,
  });

  Future<void> deleteSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  });

  Future<AppFirstSessionCredentials?> readSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
  });

  Future<void> writeSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
    required AppFirstSessionCredentials pair,
  });
}

class AppFirstSessionCredentials {
  const AppFirstSessionCredentials({
    required this.accessToken,
    required this.refreshToken,
  });

  final String accessToken;
  final String refreshToken;

  bool get hasAccessToken => accessToken.trim().isNotEmpty;

  String _encode() => jsonEncode(<String, Object?>{
        'version': _appFirstSessionCredentialsVersion,
        'access_token': accessToken.trim(),
        if (refreshToken.trim().isNotEmpty)
          'refresh_token': refreshToken.trim(),
      });

  static AppFirstSessionCredentials? _decode(String value) {
    final raw = value.trim();
    if (raw.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final version = decoded['version'];
        if (version is! int || version != _appFirstSessionCredentialsVersion) {
          return null;
        }
        final accessToken = decoded['access_token'];
        final refreshToken = decoded['refresh_token'];
        if (accessToken != null && accessToken is! String ||
            refreshToken != null && refreshToken is! String) return null;
        final access = (accessToken as String?)?.trim() ?? '';
        final refresh = (refreshToken as String?)?.trim() ?? '';
        return access.isEmpty && refresh.isEmpty
            ? null
            : AppFirstSessionCredentials(
                accessToken: access,
                refreshToken: refresh,
              );
      }
    } on FormatException {
      // Legacy secure entries contain only the access token.
    }
    return AppFirstSessionCredentials(accessToken: raw, refreshToken: '');
  }

  static bool _isLegacyEncoding(String value) {
    final raw = value.trim();
    if (raw.isEmpty) {
      return false;
    }
    try {
      return jsonDecode(raw) is! Map;
    } on FormatException {
      return true;
    }
  }
}

class FlutterSecureAppFirstSessionSecretStore
    implements AppFirstSessionSecretStore {
  FlutterSecureAppFirstSessionSecretStore({
    FlutterSecureStorage? storage,
  }) : _storage = PokrovSecureStorage(storage);

  final PokrovSecureStorage _storage;

  String _proofKey(HostPlatform hostPlatform, String installId) =>
      'pokrov.app_first.bootstrap.${hostPlatform.name}.${installId.trim()}';

  @override
  Future<String> initialTrialProof(HostPlatform hostPlatform, String installId) async {
    final key = _proofKey(hostPlatform, installId);
    final pending = await _storage.read(key: key);
    if (pending != null && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(pending)) {
      return pending;
    }
    final proof = _newBootstrapProof();
    await _storage.write(key: key, value: proof);
    return proof;
  }

  @override
  Future<void> clearInitialTrialProof(HostPlatform hostPlatform, String installId) =>
      _storage.delete(key: _proofKey(hostPlatform, installId));

  String _key({
    required HostPlatform hostPlatform,
    required String installId,
  }) =>
      'pokrov.app_first.session.${hostPlatform.name}.${installId.trim()}';

  @override
  Future<String?> readSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  }) async =>
      (await _readSessionPairAndMigrate(
        hostPlatform: hostPlatform,
        installId: installId,
      ))
          ?.accessToken;

  @override
  Future<void> writeSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
    required String sessionToken,
  }) async {
    final value = sessionToken.trim();
    if (value.isEmpty) {
      await deleteSessionToken(
          hostPlatform: hostPlatform, installId: installId);
      return;
    }
    await writeSessionPair(
      hostPlatform: hostPlatform,
      installId: installId,
      pair: AppFirstSessionCredentials(accessToken: value, refreshToken: ''),
    );
  }

  @override
  Future<void> deleteSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  }) async {
    final key = _key(hostPlatform: hostPlatform, installId: installId);
    await _storage.delete(key: key);
  }

  @override
  Future<AppFirstSessionCredentials?> readSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
  }) =>
      _readSessionPairAndMigrate(
        hostPlatform: hostPlatform,
        installId: installId,
      );

  Future<AppFirstSessionCredentials?> _readSessionPairAndMigrate({
    required HostPlatform hostPlatform,
    required String installId,
  }) async {
    final key = _key(hostPlatform: hostPlatform, installId: installId);
    final raw = await _storage.read(key: key) ?? '';
    final pair = AppFirstSessionCredentials._decode(raw);
    if (pair != null && AppFirstSessionCredentials._isLegacyEncoding(raw)) {
      try {
        await _storage.write(key: key, value: pair._encode());
      } on Object {
        // The legacy credential remains usable and untouched when its
        // idempotent schema rewrite cannot be persisted.
      }
    }
    return pair;
  }

  @override
  Future<void> writeSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
    required AppFirstSessionCredentials pair,
  }) async {
    final key = _key(hostPlatform: hostPlatform, installId: installId);
    if (!pair.hasAccessToken) {
      await _storage.delete(key: key);
      return;
    }
    await _storage.write(key: key, value: pair._encode());
  }
}

class MemoryAppFirstSessionSecretStore implements AppFirstSessionSecretStore {
  final Map<String, String> _values = <String, String>{};
  final Map<String, String> _pendingTrials = <String, String>{};

  @override
  Future<String> initialTrialProof(HostPlatform hostPlatform, String installId) async =>
      _pendingTrials.putIfAbsent(_key(hostPlatform, installId), _newBootstrapProof);

  @override
  Future<void> clearInitialTrialProof(HostPlatform hostPlatform, String installId) async {
    _pendingTrials.remove(_key(hostPlatform, installId));
  }

  String _key(HostPlatform hostPlatform, String installId) =>
      '${hostPlatform.name}:${installId.trim()}';

  @override
  Future<String?> readSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  }) async =>
      AppFirstSessionCredentials._decode(
        _values[_key(hostPlatform, installId)] ?? '',
      )?.accessToken;

  @override
  Future<void> writeSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
    required String sessionToken,
  }) async {
    await writeSessionPair(
      hostPlatform: hostPlatform,
      installId: installId,
      pair: AppFirstSessionCredentials(
        accessToken: sessionToken,
        refreshToken: '',
      ),
    );
  }

  @override
  Future<void> deleteSessionToken({
    required HostPlatform hostPlatform,
    required String installId,
  }) async {
    _values.remove(_key(hostPlatform, installId));
  }

  @override
  Future<AppFirstSessionCredentials?> readSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
  }) async =>
      AppFirstSessionCredentials._decode(
        _values[_key(hostPlatform, installId)] ?? '',
      );

  @override
  Future<void> writeSessionPair({
    required HostPlatform hostPlatform,
    required String installId,
    required AppFirstSessionCredentials pair,
  }) async {
    if (!pair.hasAccessToken) {
      _values.remove(_key(hostPlatform, installId));
      return;
    }
    _values[_key(hostPlatform, installId)] = pair._encode();
  }
}

abstract interface class AppFirstAccountActionService {
  Future<void> requestEmailLoginCode({
    required HostPlatform hostPlatform,
    required String email,
  });

  Future<DevicePairingClaimResult> recoverEmailSession({
    required HostPlatform hostPlatform,
    required String email,
    required String code,
  });

  Future<DevicePairingClaimResult> claimDevicePairingCode({
    required HostPlatform hostPlatform,
    required String code,
  });

  Future<AppFirstRedeemResult> redeemCode({
    required HostPlatform hostPlatform,
    required String code,
  });

  Future<CabinetHandoff> createCabinetHandoff({
    required HostPlatform hostPlatform,
    String targetPath = '/',
  });
}

abstract interface class AppFirstBonusActionService {
  Future<TelegramLinkResult> createTelegramLink({
    required HostPlatform hostPlatform,
  });

  Future<void> reportTelegramLinkEvent({
    required HostPlatform hostPlatform,
    required String eventName,
  });

  Future<ChannelBonusStatus> checkChannelBonus({
    required HostPlatform hostPlatform,
  });

  Future<ChannelBonusClaimResult> claimChannelBonus({
    required HostPlatform hostPlatform,
  });

  Future<AppFirstBonusSummary> fetchBonusSummary({
    required HostPlatform hostPlatform,
  });

  Future<AppFirstBonusRewardResult> spinBonusWheel({
    required HostPlatform hostPlatform,
  });
}

abstract interface class AppFirstWarpActionService {
  Future<WarpControlStatus> fetchWarpStatus({
    required HostPlatform hostPlatform,
    Future<void>? cancelled,
  });

  Future<WarpControlStatus> setWarpConsent({
    required HostPlatform hostPlatform,
    required bool enabled,
    String reasonCode = '',
  });

  Future<WarpControlStatus> requestWarpRotation({
    required HostPlatform hostPlatform,
    String reasonCode = 'user_requested',
  });

  Future<WarpControlStatus> reportWarpRuntimeEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    String state = '',
    String reasonCode = '',
    String message = '',
    Map<String, Object?> meta = const <String, Object?>{},
  });
}

abstract interface class AppFirstReleaseActionService {
  Future<ClientAppsMetadata> fetchClientApps({
    required HostPlatform hostPlatform,
    required String currentVersion,
    String channel = 'stable',
  });
}

/// Per-report delivery facts, without identity or request content.
final class RuntimeStatsDeliveryReceipt {
  RuntimeStatsDeliveryReceipt({
    required this.appVersion, required this.buildNumber,
    required String runtimePhase, required this.reportSequence,
    required this.attemptNumber, required this.enqueued,
    required this.acknowledged, required DateTime capturedAt,
    int? httpStatus, String? failureKind, this.reportRunId,
  }) : runtimePhase = _phases.contains(runtimePhase.trim().toLowerCase())
           ? runtimePhase.trim().toLowerCase() : null,
       capturedAt = capturedAt.toUtc(),
       httpStatus = OperationalAttributePolicy.prepareFailureAttributes(
           httpStatus: httpStatus)['http_status'] as int?,
       failureKind = OperationalAttributePolicy.prepareFailureAttributes(
           apiFailureKind: failureKind)['api_failure_kind'] as String?;

  static final _phases = <String>{
    for (final phase in RuntimePhase.values) phase.name.toLowerCase(),
    'app_opened', 'connect_requested', 'running', 'failed', 'runtime_observed',
  };

  final String appVersion;
  final String buildNumber;
  final String? runtimePhase;
  final int reportSequence;
  final String? reportRunId;
  final int? attemptNumber;
  final bool? enqueued;
  final bool? acknowledged;
  final int? httpStatus;
  final String? failureKind;
  final DateTime capturedAt;

  Map<String, Object?> toJson() => {
    'app_version': appVersion, 'build_number': buildNumber,
    'runtime_phase': runtimePhase, 'report_sequence': reportSequence,
    'attempt_number': attemptNumber, 'enqueued': enqueued,
    'acknowledged': acknowledged, 'http_status': httpStatus,
    'failure_kind': failureKind, 'captured_at': capturedAt.toIso8601String(),
  };
}

/// Best-effort app UX telemetry. The platform must not treat this as trusted
/// connection evidence; observer traffic remains the verification authority.
abstract interface class AppFirstExperienceService {
  /// Omit connection status for an advisory subscription failure.
  Future<bool> reportRuntimeStats({
    required HostPlatform hostPlatform,
    required String runtimePhase,
    required bool? connected,
    String errorCode = '',
    String failureKind = '',
    String? failureOperation,
    int? failureHttpStatus,
    PortalFailureReason? failureReason,
    String? failureRequestId,
    String selectedNodeCode = '',
    String routeMode = '',
    int? durationMs,
    int? attemptNumber,
    bool? retryable,
    String networkClass = '',
    String carrierMccMnc = '',
    String carrierName = '',
    String candidateTransport = '',
    String candidateRef = '',
    String candidateVariant = '',
    String accessNetworkAsn = '',
    List<Map<String, Object?>> candidateProbes = const [],
    RuntimeSnapshot? connectivitySnapshot,
    RuntimeEgressProbeObservation? egressProbeObservation,
    void Function(RuntimeStatsDeliveryReceipt)? onDeliveryReceipt,
  });

  Future<void> completeAccountOnboarding({
    required HostPlatform hostPlatform,
  });
}

/// Authenticated first-session analytics. Account and device correlation are
/// resolved server-side from the app session; callers must not pass session,
/// profile, acquisition-handle, or other raw identifiers in this envelope.
abstract interface class AppFirstFirstSessionEventService {
  Future<void> reportFirstSessionEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    required String stage,
    required String result,
    String errorCode = '',
    bool? retryable,
  });
}

abstract interface class AppFirstReleaseHealthService {
  Future<bool> submitReleaseHealthBatch({
    required HostPlatform hostPlatform,
    required Map<String, Object?> batch,
    required String correlationId,
  });

  Future<ClientReleaseHealthBaseline> fetchReleaseHealthBaseline({
    required HostPlatform hostPlatform,
    required OperationalBuildIdentity build,
  });
}

/// Consumes an opaque, short-lived acquisition handoff after a person opens
/// the installed app from a POKROV-owned continuation link. The handle is not
/// an identity token and must never be logged or persisted by the client.
abstract interface class AppFirstAcquisitionService {
  Future<void> consumeAcquisitionHandoff({
    required HostPlatform hostPlatform,
    required String handle,
    required String purpose,
  });
}

String? pokrovAcquisitionPurposeForHost(HostPlatform hostPlatform) {
  return switch (hostPlatform) {
    HostPlatform.android => 'android_install',
    HostPlatform.windows => 'windows_install',
    HostPlatform.linux => 'ubuntu_install',
    _ => null,
  };
}

final class PokrovDevicePairingHandoff {
  const PokrovDevicePairingHandoff({required this.code});

  final String code;

  static PokrovDevicePairingHandoff? tryParse(Uri uri) {
    final values = uri.queryParametersAll;
    final code = values['code']?.singleOrNull?.toUpperCase() ?? '';
    if (uri.scheme.toLowerCase() != 'pokrov' ||
        uri.host.toLowerCase() != 'pair' ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasFragment ||
        values.length != 1 ||
        !RegExp(r'^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{4}-?[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{4}$').hasMatch(code)) {
      return null;
    }
    final normalized = code.replaceAll('-', '');
    return PokrovDevicePairingHandoff(
      code: '${normalized.substring(0, 4)}-${normalized.substring(4)}',
    );
  }
}

final class PokrovAcquisitionHandoff {
  const PokrovAcquisitionHandoff({
    required this.handle,
    required this.purpose,
  });

  final String handle;
  final String purpose;

  static PokrovAcquisitionHandoff? tryParse(
    Uri uri, {
    required HostPlatform hostPlatform,
  }) {
    final expectedPurpose = pokrovAcquisitionPurposeForHost(hostPlatform);
    final values = uri.queryParametersAll;
    final handle = values['handle']?.singleOrNull ?? '';
    final purpose = values['purpose']?.singleOrNull ?? '';
    if (expectedPurpose == null ||
        uri.scheme.toLowerCase() != 'pokrov' ||
        uri.host.toLowerCase() != 'acquisition' ||
        uri.path != '/continue' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasFragment ||
        values.length != 2 ||
        !RegExp(r'^[A-Za-z0-9_-]{32,160}$').hasMatch(handle) ||
        purpose != expectedPurpose) {
      return null;
    }
    return PokrovAcquisitionHandoff(handle: handle, purpose: purpose);
  }
}

abstract interface class AppFirstNodePreferenceService {
  Future<SmartConnectPreferenceResult> setPreferredSmartConnectNode({
    required HostPlatform hostPlatform,
    required SmartConnectProfile smartConnect,
    required String nodeCode,
  });
}

abstract interface class AppFirstClientDataService {
  Future<ClientLocationsCatalog> fetchLocationsCatalog({
    required HostPlatform hostPlatform,
    String query = '',
  });

  Future<ClientSubscriptionInfo> fetchClientSubscription({
    required HostPlatform hostPlatform,
    Duration? requestTimeout,
    Future<void>? cancelled,
  });

  Future<ClientDeviceList> fetchClientDevices({
    required HostPlatform hostPlatform,
  });

  Future<ClientDeviceConfirmation?> revokeClientDevice({
    required HostPlatform hostPlatform,
    required ClientDeviceInfo device,
    String? confirmationId,
    String? code,
  });

  Future<ClientDevicePairingCode> issueDevicePairingCode({
    required HostPlatform hostPlatform,
  });

  Future<bool> cancelDevicePairingCode({
    required HostPlatform hostPlatform,
    required String pairingId,
  });

  Future<ClientNotificationInbox> fetchClientNotifications({
    required HostPlatform hostPlatform,
    String after = '',
  });

  Future<bool> markClientNotificationsRead({
    required HostPlatform hostPlatform,
    required List<String> ids,
  });

  Future<void> recordNoticeReaction(HostPlatform platform, String id, String action, String surface);

  Future<bool> dismissClientNotifications({
    required HostPlatform hostPlatform,
    required List<String> ids,
  });

  Future<ClientPushRegistration> registerClientPushToken({
    required HostPlatform hostPlatform,
    required String token,
    required String provider,
    String nodeCode = '',
  });
}

abstract interface class AppFirstRoutingCatalogService {
  Future<void> discardRoutingCatalog();
  bool get routingCatalogEnabled;

  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({
    required HostPlatform hostPlatform,
    bool cacheOnly = false,
    Future<void>? cancelled,
  });
}

abstract interface class AppFirstTransportPayloadService {
  Future<RuntimePayloadProbeExchange> prepareTransportPayloadProbe({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required RuntimeBoundProbeRequest request, required bool Function() operationIsCurrent,
    required Future<void> cancelled,
  });
}

abstract interface class AppFirstTransportManifestService {
  bool get transportManifestEnabled;
  Future<void> discardTransportManifest();
  Future<List<TransportEndpointHint>> shortlistTransportEndpoints({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required TransportEndpointShortlistQuery query,
    required RuntimeBootClockSnapshot budgetStartedAt, required Duration budget,
    required Future<void> cancelled,
  });
  Future<AuthenticatedTransportProfile> resolveTransportProfile({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required TransportProfileQuery query, required RuntimeBootClockSnapshot budgetStartedAt,
    required Duration budget, required Future<void> cancelled,
  });
  Future<PreparedTransportProfile> prepareTransportProfile({
    required AuthenticatedTransportProfile resolved, required TransportRoutingIntent routingIntent,
    required RuntimeSnapshot runtime,
    required RuntimeBootClockSnapshot budgetStartedAt, required Duration budget,
    required bool Function() operationIsCurrent, required Future<void> cancelled,
  });
  Future<TransportManifestSelection?> openTransportSelection({
    required HostPlatform hostPlatform,
    required RuntimeBootClockSnapshot operationStarted,
    required Duration operationBudget,
    required bool Function() operationIsCurrent,
    required Future<void> cancelled,
    bool cacheOnly = false,
  });
  Future<TransportManifestFetchResult?> enrollTransportManifest({
    required HostPlatform hostPlatform,
    required Duration remainingBudget,
    Future<void>? cancelled,
  });
  Future<TransportManifestFetchResult?> fetchTransportManifest({
    required HostPlatform hostPlatform,
    required Duration remainingBudget,
    bool cacheOnly = false,
    Future<void>? cancelled,
  });
}

class _RoutingCatalogFlight {
  final abandoned = Completer<void>();
  late final Future<RoutingCatalogFetchResult?> result;
  bool finished = false;
  int _waiters = 0;

  Future<RoutingCatalogFetchResult?> wait(Future<void>? cancelled) async {
    _waiters += 1;
    final pending = cancelled == null ? result : Future.any<RoutingCatalogFetchResult?>([
      result,
      cancelled.then<RoutingCatalogFetchResult?>((_) => throw const _ManagedProfileCancelled()),
    ]);
    try {
      return await pending;
    } finally {
      _waiters -= 1;
      if (_waiters == 0 && !finished) {
        if (!abandoned.isCompleted) abandoned.complete();
        // The last caller retains ownership until its cancelled HTTP/store
        // work settles; closing the client alone is not a completion receipt.
        try { await result; } on Object { /* Preserve the caller's result. */ }
      }
    }
  }
}

abstract interface class AppFirstSmartAccessRuntimeControlService {
  Future<String> requestSmartAccessRuntimeRenewal({required HostPlatform hostPlatform, required String profileDigest,
    required VerifiedSmartAccessLease grant, required VerifiedRoutingCatalog catalog,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled});
  Future<String> requestSmartAccessRuntimeControl({required HostPlatform hostPlatform, required String profileDigest,
    required String? catalogSha256,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled});
}

abstract interface class AppFirstSmartAccessService {
  bool get smartAccessEnabled;
  bool get smartAccessControlAvailable;
  Future<VerifiedSmartAccessControl> fetchSmartAccessControl({
    required HostPlatform hostPlatform, required String profileDigest,
    required bool Function() operationIsCurrent, required Duration remainingBudget,
    required Future<void> cancelled,
  });
  Future<VerifiedSmartAccessProviderPolicy> fetchSmartAccessProviders({
    required HostPlatform hostPlatform, required bool Function() operationIsCurrent,
    required Duration remainingBudget, required Future<void> cancelled,
  });
  Future<VerifiedSmartAccessLease> requestSmartAccessLease({
    required HostPlatform hostPlatform, required VerifiedRoutingCatalog catalog,
    required VerifiedSmartAccessProviderPolicy providerPolicy, required String capabilityId,
    required String profileSha256, required String origin, required String family, required String feature,
    String routeMode = 'selective',
    required bool Function() operationIsCurrent,
    required Duration remainingBudget, required Future<void> cancelled,
  });
}

String? portalFailureUserMessage(PortalFailureReason? reason) => switch (reason) {
  PortalFailureReason.deviceLimitReached || PortalFailureReason.deviceLimitExceeded =>
    'Все места заняты. Выбери устройство, которое хочешь заменить.',
  PortalFailureReason.pairingNotFound || PortalFailureReason.pairingCodeInvalid =>
    'Код входа не найден или введён неверно. Проверь восемь символов или получи новый код в Telegram либо кабинете.',
  PortalFailureReason.pairingCodeExpired =>
    'Код входа истёк. Получи новый код в Telegram или кабинете.',
  PortalFailureReason.pairingCodeUsed =>
    'Код входа уже использован или отменён. Получи новый код в Telegram или кабинете.',
  PortalFailureReason.deviceAlreadyRegistered =>
    'Устройство уже связано с аккаунтом. Восстанови вход по почте или напиши в поддержку.',
  PortalFailureReason.deviceIdentityConflict =>
    'Устройство связано с другим аккаунтом. Войди в нужный аккаунт или напиши в поддержку.',
  PortalFailureReason.deviceInvalid =>
    'Не удалось определить устройство. Перезапусти приложение; если ошибка повторится, напиши в поддержку.',
  PortalFailureReason.pairingNotConfigured =>
    'Вход по коду временно недоступен. Попробуй восстановить вход по почте или напиши в поддержку.',
  PortalFailureReason.deviceRevoked =>
    'Доступ этого устройства отозван. Открой «Восстановить вход» во вкладке «Доступ». Если код не помогает, используй привязанную почту или напиши в поддержку.',
  PortalFailureReason.authSessionExpired || PortalFailureReason.refreshExpired =>
    'Срок входа истёк. Открой «Восстановить вход» во вкладке «Доступ».',
  PortalFailureReason.sessionRevoked =>
    'Этот сеанс завершён. Открой «Восстановить вход» во вкладке «Доступ».',
  PortalFailureReason.freshAuthRequired =>
    'Подтверди вход ещё раз. Открой «Восстановить вход» во вкладке «Доступ».',
  PortalFailureReason.deviceRecoveryRequired =>
    'На этом устройстве нужно восстановить доступ. Открой «Восстановить вход» во вкладке «Доступ».',
  PortalFailureReason.accessExpired ||
  PortalFailureReason.refreshTokenInvalid || PortalFailureReason.refreshReuseDetected ||
  PortalFailureReason.deviceCredentialChanged || PortalFailureReason.sessionEpochChanged ||
  PortalFailureReason.sessionIdentityChanged =>
    'Войди заново. Открой «Восстановить вход» во вкладке «Доступ». Если код не помогает, используй привязанную почту или напиши в поддержку.',
  PortalFailureReason.accountNotFound || PortalFailureReason.accountUnavailable ||
  PortalFailureReason.accountRestricted =>
    'Аккаунт недоступен. Напиши в поддержку через Telegram или кабинет.',
  PortalFailureReason.rateLimited =>
    'Слишком много попыток. Подожди немного и повтори.',
  PortalFailureReason.serviceUnavailable =>
    'Сервис временно недоступен. Попробуй ещё раз позже.',
  PortalFailureReason.nodeCapacityExhausted =>
    'В выбранной локации нет свободных подключений. Выбери другую локацию.',
  PortalFailureReason.emailOtpInvalid =>
    'Код из письма не подошёл или уже использован. Запроси новый код.',
  PortalFailureReason.emailOtpExpired =>
    'Код из письма истёк. Запроси новый код.',
  PortalFailureReason.redeemCodeRequired => 'Введи код входа или активации.',
  PortalFailureReason.subscriptionLinkNotRedeemCode =>
    'Ссылка подключения не является кодом. Получи код входа в Telegram или кабинете.',
  PortalFailureReason.redeemCodeNotSupported =>
    'Код не найден или не поддерживается. Проверь код либо напиши в поддержку.',
  PortalFailureReason.accessKeyNotFound || PortalFailureReason.promoNotFound ||
  PortalFailureReason.giftCodeInvalid || PortalFailureReason.giftCodeNotFound =>
    'Код активации не найден. Проверь код или обратись к тому, кто его выдал.',
  PortalFailureReason.accessKeyRevoked || PortalFailureReason.giftCodeRevoked =>
    'Код активации отозван. Обратись к тому, кто его выдал, или в поддержку.',
  PortalFailureReason.accessKeyAlreadyRedeemed || PortalFailureReason.promoAlreadyRedeemed ||
  PortalFailureReason.giftCodeAlreadyRedeemed =>
    'Этот код активации уже использован. Проверь подписку или запроси другой код.',
  PortalFailureReason.accessKeySelfRedeem || PortalFailureReason.giftCodeSelfRedeem =>
    'Нельзя активировать собственный подарочный код. Передай его другому человеку.',
  PortalFailureReason.accessKeyTypeUnsupported || PortalFailureReason.giftCodeTypeUnsupported ||
  PortalFailureReason.promoInvalid =>
    'Этот код не поддерживается. Обратись к тому, кто его выдал, или в поддержку.',
  PortalFailureReason.termsRequired =>
    'Перед активацией кода прими условия сервиса в кабинете.',
  PortalFailureReason.promoExhausted =>
    'Лимит активаций промокода исчерпан. Используй другой код.',
  PortalFailureReason.promoExpired =>
    'Промокод истёк. Используй действующий код.',
  PortalFailureReason.promoCampaignRestricted =>
    'Промокод недоступен для этого аккаунта. Проверь условия акции или напиши в поддержку.',
  PortalFailureReason.paymentPending =>
    'Оплата ещё обрабатывается. Подожди и обнови доступ во вкладке «Доступ».',
  PortalFailureReason.paymentClaimReversed =>
    'Платёж отменён или возвращён. Проверь платёж в кабинете или напиши в поддержку.',
  PortalFailureReason.paymentManualReview =>
    'Платёж требует проверки. Напиши в поддержку через Telegram или кабинет.',
  PortalFailureReason.paymentAccountConflict =>
    'Этот платёж связан с другим аккаунтом. Войди в нужный аккаунт или напиши в поддержку.',
  PortalFailureReason.activeAccessRequired =>
    'Для подключения нужен действующий доступ. Проверь доступ во вкладке «Доступ» или напиши в поддержку.',
  PortalFailureReason.sessionNotConfigured =>
    'Сервис входа временно недоступен. Попробуй позже или напиши в поддержку.',
  PortalFailureReason.paymentNotRedeemable =>
    'Не удалось активировать доступ по этому платежу. Проверь платёж в кабинете или напиши в поддержку.',
  PortalFailureReason.giftCampaignRestricted =>
    'Подарочный код недоступен для этого аккаунта. Проверь условия акции или напиши в поддержку.',
  null => null,
};

class BootstrapFailure implements Exception {
  const BootstrapFailure(
    this.message, {
    this.statusCode,
    this.operation,
    this.code = '',
    this.operationalCode,
    this.apiFailureKind,
    this.observedHttpStatus,
    this.osErrorCode,
    this.preparation,
    this.requestId,
    this.sessionRejected = false,
    bool proxyConnectFailure = false,
  }) : _proxyConnectFailure = proxyConnectFailure;

  final String message;
  final int? statusCode;
  final String? operation;
  final String code;
  final String? operationalCode;
  final String? apiFailureKind;
  final int? observedHttpStatus;
  final int? osErrorCode;
  final Map<String, Object>? preparation;
  final String? requestId;
  final bool sessionRejected;
  final bool _proxyConnectFailure;

  PortalFailureReason? get reason => PortalFailureReason.fromCode(code);

  bool get isUnavailableManagedCandidate =>
      statusCode == HttpStatus.conflict &&
      operation?.split('?').first == 'GET /api/client/profile/managed';

  int? get httpStatusForDiagnostics {
    if (observedHttpStatus != null || apiFailureKind != null) return observedHttpStatus;
    final requestOperation = operation ?? '';
    return RegExp(r'^(GET|POST|PUT|PATCH|DELETE) /api/').hasMatch(requestOperation)
        ? statusCode : null;
  }

  String? get localPreparationKind =>
      (operation == null || operation == 'initialize') && localPreparationFailures.containsKey(code)
          ? code : null;

  String get operationalErrorCode =>
      operationalCode ??
      localPreparationFailures[localPreparationKind] ??
      OperationalFailureMapper.portal(
        statusCode: statusCode,
        platformCode: code,
      );

  @override
  String toString() => message;
}

class ManagedProfileTimeout extends TimeoutException {
  ManagedProfileTimeout(this.operation, {this.preparation}) : super('Managed profile refresh');

  final String? operation;
  final Map<String, Object>? preparation;
}

Map<String, dynamic> _clientMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map((key, item) => MapEntry(key.toString(), item));
  }
  return const <String, dynamic>{};
}

Map<String, Object?> _clientObjectMap(Object? value) {
  return _clientMap(value).map((key, item) => MapEntry(key, item));
}

List<Map<String, dynamic>> _clientListOfMaps(Object? value) {
  if (value is! List) {
    return const <Map<String, dynamic>>[];
  }
  return value
      .whereType<Map>()
      .map((item) => item.map((key, value) => MapEntry(key.toString(), value)))
      .toList(growable: false);
}

String _clientText(Object? value, {String fallback = ''}) {
  final text = value == null ? '' : value.toString().trim();
  return text.isEmpty ? fallback : text;
}

bool _clientBool(Object? value) {
  if (value is bool) {
    return value;
  }
  final text = value == null ? '' : value.toString().trim().toLowerCase();
  return text == '1' || text == 'true' || text == 'yes' || text == 'on';
}

int _clientInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  return int.tryParse(value?.toString().trim() ?? '') ?? 0;
}

int? _clientNullableInt(Object? value) {
  if (value == null) {
    return null;
  }
  return _clientInt(value);
}

double? _clientNullableDouble(Object? value) {
  if (value == null) {
    return null;
  }
  if (value is num) {
    return value.toDouble();
  }
  return double.tryParse(value.toString().trim());
}

Uri? _clientUri(Object? value) {
  final text = _clientText(value);
  if (text.isEmpty) {
    return null;
  }
  return Uri.tryParse(text);
}

class ClientLocationsCatalog {
  const ClientLocationsCatalog({
    required this.auto,
    required this.countries,
    required this.freePoolCode,
    required this.profileRevision,
    required this.transportProfile,
    required this.query,
    this.serverStatuses = const [],
    this.incidents = const [],
  });

  final ClientLocationAuto auto;
  final List<ClientLocationCountry> countries;
  final String freePoolCode;
  final String profileRevision;
  final String transportProfile;
  final String query;
  final List<ClientServerStatus> serverStatuses;
  final List<ClientIncident> incidents;

  factory ClientLocationsCatalog.fromJson(Map<String, dynamic> json) {
    return ClientLocationsCatalog(
      auto: ClientLocationAuto.fromJson(_clientMap(json['auto'])),
      countries: _clientListOfMaps(json['countries'])
          .map(ClientLocationCountry.fromJson)
          .toList(growable: false),
      freePoolCode: _clientText(json['freePoolCode'] ?? json['free_pool_code']),
      profileRevision:
          _clientText(json['profileRevision'] ?? json['profile_revision']),
      transportProfile:
          _clientText(json['transportProfile'] ?? json['transport_profile']),
      query: _clientText(json['query']),
      incidents: _clientListOfMaps(json['incidents']).map(ClientIncident.fromJson).toList(growable: false),
      serverStatuses: _clientListOfMaps(json['serverStatuses'])
          .map(ClientServerStatus.fromJson)
          .toList(growable: false),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'auto': auto.toJson(),
        'countries':
            countries.map((item) => item.toJson()).toList(growable: false),
        'freePoolCode': freePoolCode,
        'profileRevision': profileRevision,
        'transportProfile': transportProfile,
        'query': query,
        'serverStatuses': serverStatuses.map((server) => server.toJson()).toList(growable: false),
      };
}

class ClientServerStatus {
  const ClientServerStatus({
    required this.code,
    required this.label,
    required this.country,
    required this.countryCode,
    required this.status,
    required this.selectable,
    required this.number,
    this.maintenanceStartsAt,
    this.maintenanceUntil,
  });

  final String code;
  final String label;
  final String country;
  final String countryCode;
  final String status;
  final bool selectable;
  final int number;
  final DateTime? maintenanceStartsAt;
  final DateTime? maintenanceUntil;

  factory ClientServerStatus.fromJson(Map<String, dynamic> json) => ClientServerStatus(
        code: _clientText(json['code']),
        label: _clientText(json['label']),
        country: _clientText(json['country']),
        countryCode: _clientText(json['countryCode']).toUpperCase(),
        status: _clientText(json['status']),
        selectable: _clientBool(json['selectable']),
        number: _clientInt(json['number']),
        maintenanceStartsAt: DateTime.tryParse(_clientText(json['maintenanceStartsAt'])),
        maintenanceUntil: DateTime.tryParse(_clientText(json['maintenanceUntil'])),
      );

  Map<String, Object?> toJson() => {
        'code': code,
        'label': label,
        'country': country,
        'countryCode': countryCode,
        'status': status,
        'selectable': selectable,
        'number': number,
        'maintenanceStartsAt': maintenanceStartsAt?.toIso8601String(),
        'maintenanceUntil': maintenanceUntil?.toIso8601String(),
      };
}

class ClientLocationAuto {
  const ClientLocationAuto({
    required this.enabled,
    required this.currentCode,
  });

  final bool enabled;
  final String currentCode;

  factory ClientLocationAuto.fromJson(Map<String, dynamic> json) {
    return ClientLocationAuto(
      enabled: _clientBool(json['enabled']),
      currentCode: _clientText(json['currentCode'] ?? json['current_code']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'enabled': enabled,
        'currentCode': currentCode,
      };
}

class ClientLocationCountry {
  const ClientLocationCountry({
    required this.code,
    required this.country,
    required this.cities,
  });

  final String code;
  final String country;
  final List<ClientLocationCity> cities;

  factory ClientLocationCountry.fromJson(Map<String, dynamic> json) {
    return ClientLocationCountry(
      code: _clientText(json['code']),
      country: _clientText(json['country']),
      cities: _clientListOfMaps(json['cities'])
          .map(ClientLocationCity.fromJson)
          .toList(growable: false),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'country': country,
        'cities': cities.map((item) => item.toJson()).toList(growable: false),
      };
}

class ClientLocationCity {
  const ClientLocationCity({
    required this.code,
    required this.city,
    required this.healthScore,
    required this.latencyMs,
    required this.premium,
    required this.load,
    this.measuredAt = '',
    this.latencySource = '',
    this.latencyMeasuredAt = '',
    this.probeHost = '',
    this.probePort = 0,
    this.variants = const <ClientLocationVariant>[],
  });

  final String code;
  final String city;
  final double? healthScore;
  final int? latencyMs;
  final bool premium;
  final double? load;
  final String measuredAt;
  final String latencySource;
  final String latencyMeasuredAt;
  final String probeHost;
  final int probePort;
  final List<ClientLocationVariant> variants;

  factory ClientLocationCity.fromJson(Map<String, dynamic> json) {
    final probe = _clientMap(json['probe']);
    return ClientLocationCity(
      code: _clientText(json['code']),
      city: _clientText(json['city']),
      healthScore: _clientNullableDouble(
        json['healthScore'] ?? json['health_score'],
      ),
      latencyMs: _clientNullableInt(json['latencyMs'] ?? json['latency_ms']),
      premium: _clientBool(json['premium']),
      load: _clientNullableDouble(json['load']),
      measuredAt: _clientText(json['measuredAt'] ?? json['measured_at']),
      latencySource: _clientText(
        json['latencySource'] ?? json['latency_source'],
      ),
      latencyMeasuredAt: _clientText(
        json['latencyMeasuredAt'] ?? json['latency_measured_at'],
      ),
      probeHost: _clientText(probe['host']),
      probePort: _clientInt(probe['port']),
      variants: ClientLocationVariant.parseList(json['variants']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'city': city,
        if (healthScore != null) 'healthScore': healthScore,
        if (latencyMs != null) 'latencyMs': latencyMs,
        'premium': premium,
        if (load != null) 'load': load,
        if (measuredAt.isNotEmpty) 'measuredAt': measuredAt,
        if (latencySource.isNotEmpty) 'latencySource': latencySource,
        if (latencyMeasuredAt.isNotEmpty) 'latencyMeasuredAt': latencyMeasuredAt,
        if (variants.isNotEmpty)
          'variants': variants.map((item) => item.toJson()).toList(
                growable: false,
              ),
      };
}

final _clientLocationVariantIdPattern = RegExp(
  r'^[a-z0-9][a-z0-9._-]{0,63}$',
);

String? normalizeClientLocationVariantId(String value) {
  final normalized = value.trim().toLowerCase();
  return _clientLocationVariantIdPattern.hasMatch(normalized)
      ? normalized
      : null;
}

String _clientLocationVariantText(Object? value, {required int maxLength}) {
  final raw = _clientText(value);
  if (raw.runes.any((codePoint) => codePoint < 32 || codePoint == 127)) {
    return '';
  }
  final normalized = raw.split(RegExp(r'\s+')).join(' ').trim();
  return normalized.length <= maxLength ? normalized : '';
}

class ClientLocationVariant {
  const ClientLocationVariant({
    required this.id,
    required this.label,
    required this.description,
    required this.available,
  });

  final String id;
  final String label;
  final String description;
  final bool available;

  static List<ClientLocationVariant> parseList(Object? value) {
    final variants = <ClientLocationVariant>[];
    final seenIds = <String>{};
    for (final json in _clientListOfMaps(value)) {
      final id = normalizeClientLocationVariantId(_clientText(json['id']));
      final label = _clientLocationVariantText(
        json['label'],
        maxLength: 48,
      );
      if (id == null || label.isEmpty || !seenIds.add(id)) {
        continue;
      }
      variants.add(
        ClientLocationVariant(
          id: id,
          label: label,
          description: _clientLocationVariantText(
            json['description'],
            maxLength: 120,
          ),
          available:
              !json.containsKey('available') || _clientBool(json['available']),
        ),
      );
      if (variants.length == 8) {
        break;
      }
    }
    return List<ClientLocationVariant>.unmodifiable(variants);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'label': label,
        'description': description,
        'available': available,
      };
}

enum TelevisionPlatform {
  android('android_tv', 'Android TV'),
  google('google_tv', 'Google TV');

  const TelevisionPlatform(this.id, this.label);
  final String id;
  final String label;
}

class ClientSubscriptionInfo {
  const ClientSubscriptionInfo({
    required this.lane,
    this.awaitingFirstConnection = false,
    this.trialActivatedAt = '',
    this.firstConnectedAt = '',
    this.lifetime = false,
    this.deviceUsage = '',
    this.familyCanInvite = false,
    this.familyExpiresAt = '',
    this.accessState = '',
    this.smartAccessEligible = false,
    required this.expiresAt,
    required this.daysLeft,
    required this.autoRenew,
    required this.renewUrl,
    required this.plans,
    this.startDeviceChoice,
    required this.trafficPolicy,
    this.trafficUsedBytes = 0,
    this.activeConnections = 0,
    this.lastOnlineAt = '',
    this.usageSource = '',
    this.telegramLinked = false,
    this.telegramUsername = '',
    this.emailAddress = '',
    this.emailVerified = false,
    this.firstProviderQaAdmissionId,
  });

  final String lane;
  final bool awaitingFirstConnection;
  final String trialActivatedAt;
  final String firstConnectedAt;
  final bool lifetime;
  final String deviceUsage;
  final bool familyCanInvite;
  final String familyExpiresAt;
  final String accessState;
  /// Server projection for presentation and preparation, never route authority.
  final bool smartAccessEligible;
  final String expiresAt;
  final int daysLeft;
  final bool autoRenew;
  final Uri? renewUrl;
  final List<ClientSubscriptionPlan> plans;
  final CheckoutDeviceChoice? startDeviceChoice;
  final Map<String, Object?> trafficPolicy;
  final int trafficUsedBytes;
  final int activeConnections;
  final String lastOnlineAt;
  final String usageSource;
  final bool telegramLinked;
  final String telegramUsername;
  final String emailAddress;
  final bool emailVerified;
  /// Availability only. It cannot authorize a route or a native operation.
  final String? firstProviderQaAdmissionId;

  factory ClientSubscriptionInfo.fromJson(Map<String, dynamic> json) {
    final usage = _clientObjectMap(json['usage']);
    final identities = _clientObjectMap(json['identities']);
    final telegram = _clientObjectMap(identities['telegram']);
    final email = _clientObjectMap(identities['email']);
    final qa = _clientObjectMap(json['first_provider_qa']);
    final qaId = _clientText(qa['admission_id']);
    return ClientSubscriptionInfo(
      lane: _clientText(json['lane']),
      awaitingFirstConnection: _clientBool(json['awaitingFirstConnection']),
      trialActivatedAt: _clientText(json['trialActivatedAt']),
      firstConnectedAt: _clientText(json['firstConnectedAt']),
      lifetime: _clientBool(json['hasLifetimeAccess']),
      familyCanInvite: json['familyCanInvite'] == true,
      familyExpiresAt: _clientText(json['familyExpiresAt']),
      deviceUsage: json['deviceCount'] == null ? '' : _deviceUsage(
        _clientInt(json['deviceCount']),
        json['deviceLimit'] == null ? null : _clientInt(json['deviceLimit']),
        json.containsKey('deviceLimit') && json['deviceLimit'] == null,
      ),
      accessState: _clientText(json['accessState'] ?? json['access_state']),
      smartAccessEligible: json['smart_access_eligible'] == true,
      expiresAt: _clientText(json['expiresAt'] ?? json['expires_at']),
      daysLeft: _clientInt(json['daysLeft'] ?? json['days_left']),
      autoRenew: _clientBool(json['autoRenew'] ?? json['auto_renew']),
      renewUrl: _clientUri(json['renewUrl'] ?? json['renew_url']),
      plans: _clientListOfMaps(json['plans'])
          .map(ClientSubscriptionPlan.fromJson)
          .toList(growable: false),
      startDeviceChoice: CheckoutDeviceChoice.parse(_clientObjectMap(json['start_device_choice'])),
      trafficPolicy: _clientObjectMap(
        json['trafficPolicy'] ?? json['traffic_policy'],
      ),
      trafficUsedBytes: _clientInt(
        usage['trafficUsedBytes'] ?? usage['traffic_used_bytes'],
      ),
      activeConnections: _clientInt(
        usage['activeConnections'] ?? usage['active_connections'],
      ),
      lastOnlineAt: _clientText(
        usage['lastOnlineAt'] ?? usage['last_online_at'],
      ),
      usageSource: _clientText(usage['source']),
      telegramLinked: _clientBool(telegram['linked']),
      telegramUsername: _clientText(telegram['username']),
      emailAddress: _clientText(email['address']),
      emailVerified: _clientBool(email['verified']),
      firstProviderQaAdmissionId: qa.length == 2 && qa['state'] == 'pending' &&
              RegExp(r'^[a-f0-9]{32}$').hasMatch(qaId)
          ? qaId : null,
    );
  }
}

class ClientSubscriptionPlan {
  const ClientSubscriptionPlan({
    required this.id,
    required this.title,
    required this.price,
    this.amount = 0,
    this.days = 0,
    this.deviceLimit = 0,
    this.loyaltyDays = 0,
    this.discount = 0,
    this.discountSource = '',
    this.promoPlan = false,
    this.promoEndsAt,
    this.switchDays = 0,
    this.switchUntil,
  });

  final String id;
  final String title;
  final String price;
  final int amount;
  final int days;
  final int deviceLimit;
  final int loyaltyDays;
  final int discount;
  final String discountSource;
  final bool promoPlan;
  final DateTime? promoEndsAt;
  final int switchDays;
  final DateTime? switchUntil;

  factory ClientSubscriptionPlan.fromJson(Map<String, dynamic> json) {
    return ClientSubscriptionPlan(
      id: _clientText(json['id']),
      title: _clientText(json['title']),
      price: _clientText(json['price']),
      amount: _clientInt(json['final_price_rub']),
      days: _clientInt(json['days']),
      deviceLimit: _clientInt(json['deviceLimit']),
      loyaltyDays: _clientInt(json['loyalty_days']),
      discount: _clientInt(json['benefit_rub']),
      discountSource: _clientText(_clientListOfMaps(json['discounts']).firstOrNull?['source']),
      promoPlan: json['promo_plan'] == true,
      promoEndsAt: DateTime.tryParse(_clientText(json['promo_ends_at'])),
      switchDays: _clientInt(_clientObjectMap(json['switch_offer'])['reward_days']),
      switchUntil: DateTime.tryParse(_clientText(_clientObjectMap(json['switch_offer'])['purchase_until'])),
    );
  }
}

class ClientDeviceConfirmation {
  const ClientDeviceConfirmation({required this.id, required this.via});

  final String id;
  final String via;
}

String _deviceUsage(int count, int? limit, bool unlimited) => limit != null
    ? '$count из $limit' : unlimited ? '$count · Без ограничений' : '$count';

class ClientDeviceList {
  const ClientDeviceList({required this.items, this.accountId = '', this.limit, this.unlimited = false, this.deviceCount});

  final List<ClientDeviceInfo> items;
  final String accountId;
  final int? limit;
  final bool unlimited;

  final int? deviceCount;
  int get occupied => deviceCount ?? items.length;
  String get usage => _deviceUsage(occupied, limit, unlimited);
  bool get full => limit != null && occupied >= limit!;

  factory ClientDeviceList.fromJson(Map<String, dynamic> json) {
    return ClientDeviceList(
      accountId: _clientText(json['accountId']),
      deviceCount: json['deviceCount'] == null ? null : _clientInt(json['deviceCount']),
      limit: json['limit'] == null ? null : _clientInt(json['limit']),
      unlimited: json.containsKey('limit') && json['limit'] == null,
      items: _clientListOfMaps(json['items'])
          .where((item) => item['active'] != false && item['state'] != 'revoked' && item['revokedAt'] == null)
          .map(ClientDeviceInfo.fromJson)
          .toList(growable: false),
    );
  }
}

class ClientDeviceInfo {
  const ClientDeviceInfo({
    required this.id,
    this.registryId = '',
    this.version = 0,
    required this.label,
    required this.platform,
    required this.lastSeen,
    required this.current,
  });

  final String id;
  final String registryId;
  final int version;
  final String label;
  final String platform;
  final String lastSeen;
  final bool current;

  factory ClientDeviceInfo.fromJson(Map<String, dynamic> json) {
    return ClientDeviceInfo(
      id: _clientText(json['id']),
      registryId: _clientText(json['registryId']),
      version: _clientInt(json['version']),
      label: _clientText(json['label']),
      platform: _clientText(json['platform']),
      lastSeen: _clientText(json['lastSeen'] ?? json['last_seen']),
      current: _clientBool(json['current']),
    );
  }
}

class ClientNotificationInbox {
  const ClientNotificationInbox({
    required this.items,
    required this.nextCursor,
    required this.unreadCount,
  });

  final List<ClientNotificationItem> items;
  final String nextCursor;
  final int unreadCount;

  factory ClientNotificationInbox.fromJson(Map<String, dynamic> json) {
    final items = _clientListOfMaps(json['items'])
        .map(ClientNotificationItem.fromJson)
        .toList(growable: false);
    return ClientNotificationInbox(
      items: items,
      nextCursor: _clientText(json['nextCursor'] ?? json['next_cursor']),
      unreadCount: _clientInt(json['unreadCount'] ?? json['unread_count']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'items': items.map((item) => item.toJson()).toList(growable: false),
        'nextCursor': nextCursor,
        'unreadCount': unreadCount,
      };
}

class ClientNotificationItem {
  const ClientNotificationItem({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    required this.createdAt,
    required this.ctaLabel,
    required this.ctaHref,
    required this.read,
    this.banner = false,
    this.push = false,
    this.urgent = false,
    this.action = '',
  });

  final String id;
  final String kind;
  final String title;
  final String body;
  final String createdAt;
  final String ctaLabel;
  final Uri? ctaHref;
  final bool read;
  final bool banner;
  final bool push;
  final bool urgent;
  final String action;

  factory ClientNotificationItem.fromJson(Map<String, dynamic> json) {
    return ClientNotificationItem(
      id: _clientText(json['id']),
      kind: _clientText(json['kind']),
      title: _clientText(json['title']),
      body: _clientText(json['body']),
      createdAt: _clientText(json['createdAt'] ?? json['created_at']),
      ctaLabel: _clientText(json['ctaLabel'] ?? json['cta_label']),
      ctaHref: _clientUri(json['ctaHref'] ?? json['cta_href']),
      read: _clientBool(json['read']),
      banner: _clientBool(json['banner']),
      push: _clientBool(json['push']),
      urgent: _clientBool(json['urgent']),
      action: _clientText(json['action']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'kind': kind,
        'title': title,
        'body': body,
        'createdAt': createdAt,
        'ctaLabel': ctaLabel,
        if (ctaHref != null) 'ctaHref': ctaHref.toString(),
        'read': read,
        if (banner) 'banner': true,
        if (push) 'push': true,
        if (urgent) 'urgent': true,
        if (action.isNotEmpty) 'action': action,
      };
}

class ClientPushRegistration {
  const ClientPushRegistration({
    required this.ok,
    required this.provider,
    required this.tokenHash,
  });

  final bool ok;
  final String provider;
  final String tokenHash;

  factory ClientPushRegistration.fromJson(Map<String, dynamic> json) {
    return ClientPushRegistration(
      ok: json['ok'] != false,
      provider: _clientText(json['provider']),
      tokenHash: _clientText(json['tokenHash'] ?? json['token_hash']),
    );
  }
}

class SmartConnectPreferenceResult {
  const SmartConnectPreferenceResult({
    required this.preferredNodeCode,
    required this.acceptedSamples,
  });

  final String preferredNodeCode;
  final int acceptedSamples;

  static SmartConnectPreferenceResult tryParse(Object? value) {
    if (value is! Map) {
      return const SmartConnectPreferenceResult(
        preferredNodeCode: '',
        acceptedSamples: 0,
      );
    }
    final json = value.map((key, value) => MapEntry(key.toString(), value));
    return SmartConnectPreferenceResult(
      preferredNodeCode: _readText(
        json['preferred_node_code'] ?? json['selected_node_code'],
      ),
      acceptedSamples: _readInt(json['accepted_samples']),
    );
  }

  static String _readText(Object? value, {String fallback = ''}) {
    final text = value == null ? '' : value.toString().trim();
    return text.isEmpty ? fallback : text;
  }

  static int _readInt(Object? value) {
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.toInt();
    }
    return int.tryParse(value?.toString().trim() ?? '') ?? 0;
  }
}

class WarpControlStatus {
  const WarpControlStatus({
    required this.feature,
    required this.publicLabel,
    required this.technicalLabel,
    required this.enabled,
    required this.runtimeReady,
    required this.canEnable,
    required this.consented,
    required this.state,
    required this.mode,
    required this.source,
    this.policyState = '',
    this.wireguardConfigAvailable = false,
    this.consentedAt = '',
    this.revokedAt = '',
    this.lastEvent = const <String, Object?>{},
  });

  final String feature;
  final String publicLabel;
  final String technicalLabel;
  final bool enabled;
  final bool runtimeReady;
  final bool canEnable;
  final bool consented;
  final String state;
  final String mode;
  final String source;
  final String policyState;
  final bool wireguardConfigAvailable;
  final String consentedAt;
  final String revokedAt;
  final Map<String, Object?> lastEvent;

  static const unavailable = WarpControlStatus(
    feature: 'extended_protection',
    publicLabel: 'WARP',
    technicalLabel: 'WARP',
    enabled: false,
    runtimeReady: false,
    canEnable: false,
    consented: false,
    state: 'not_ready',
    mode: 'proxy_over_warp',
    source: 'backend_managed',
  );

  WarpControlStatus copyWith({
    String? feature,
    String? publicLabel,
    String? technicalLabel,
    bool? enabled,
    bool? runtimeReady,
    bool? canEnable,
    bool? consented,
    String? state,
    String? mode,
    String? source,
    String? policyState,
    bool? wireguardConfigAvailable,
    String? consentedAt,
    String? revokedAt,
    Map<String, Object?>? lastEvent,
  }) {
    return WarpControlStatus(
      feature: feature ?? this.feature,
      publicLabel: publicLabel ?? this.publicLabel,
      technicalLabel: technicalLabel ?? this.technicalLabel,
      enabled: enabled ?? this.enabled,
      runtimeReady: runtimeReady ?? this.runtimeReady,
      canEnable: canEnable ?? this.canEnable,
      consented: consented ?? this.consented,
      state: state ?? this.state,
      mode: mode ?? this.mode,
      source: source ?? this.source,
      policyState: policyState ?? this.policyState,
      wireguardConfigAvailable:
          wireguardConfigAvailable ?? this.wireguardConfigAvailable,
      consentedAt: consentedAt ?? this.consentedAt,
      revokedAt: revokedAt ?? this.revokedAt,
      lastEvent: lastEvent ?? this.lastEvent,
    );
  }

  WarpRuntimePolicy applyTo(WarpRuntimePolicy policy) {
    final localPolicy = policy.withClientLocalDefaults();
    final backendReady = enabled && runtimeReady;
    final keepLocalRuntime = localPolicy.isClientLocal ||
        (!backendReady && localPolicy.canOfferRuntime);
    final nextEnabled =
        keepLocalRuntime ? localPolicy.enabled : localPolicy.enabled || enabled;
    final nextRuntimeReady = keepLocalRuntime
        ? localPolicy.runtimeReady
        : localPolicy.runtimeReady && runtimeReady;
    final nextSource = keepLocalRuntime
        ? localPolicy.source
        : (source.isEmpty ? localPolicy.source : source);
    final nextState = state.isEmpty
        ? localPolicy.state
        : keepLocalRuntime &&
                (state == 'not_ready' ||
                    state == 'disabled_until_runtime_proof')
            ? localPolicy.state
            : state;
    return policy.copyWith(
      enabled: nextEnabled,
      runtimeReady: nextRuntimeReady,
      state: nextState,
      mode: keepLocalRuntime
          ? localPolicy.mode
          : (mode.isEmpty ? localPolicy.mode : mode),
      source: nextSource,
      userConsented: consented && nextEnabled && nextRuntimeReady,
      id: localPolicy.id,
      licenseKey: localPolicy.licenseKey,
      wireguardConfigJson: localPolicy.wireguardConfigJson,
      accountId: localPolicy.accountId,
      accessToken: localPolicy.accessToken,
      cleanIp: localPolicy.cleanIp,
      cleanPort: localPolicy.cleanPort,
      noise: localPolicy.noise,
      noiseSize: localPolicy.noiseSize,
      noiseDelay: localPolicy.noiseDelay,
      noiseMode: localPolicy.noiseMode,
    );
  }

  static WarpControlStatus fromPolicy(WarpRuntimePolicy policy) {
    return WarpControlStatus(
      feature: 'extended_protection',
      publicLabel: 'WARP',
      technicalLabel: 'WARP',
      enabled: policy.enabled,
      runtimeReady: policy.runtimeReady,
      canEnable: policy.canOfferRuntime && !policy.userConsented,
      consented: policy.userConsented,
      state: policy.userConsented ? 'consented' : policy.state,
      mode: policy.mode,
      source: policy.source,
      wireguardConfigAvailable: policy.wireguardConfigJson.trim().isNotEmpty,
    );
  }

  static WarpControlStatus tryParse(Object? value) {
    final map = _readObjectMap(value);
    if (map.isEmpty) {
      return unavailable;
    }
    return WarpControlStatus(
      feature: _readText(
        map['feature'],
        fallback: 'extended_protection',
      ),
      publicLabel: _readText(
        map['public_label'] ?? map['publicLabel'],
        fallback: 'WARP',
      ),
      technicalLabel: _readText(
        map['technical_label'] ?? map['technicalLabel'],
        fallback: 'WARP',
      ),
      enabled: _readBool(map['enabled']),
      runtimeReady: _readBool(map['runtime_ready'] ?? map['runtimeReady']),
      canEnable: _readBool(map['can_enable'] ?? map['canEnable']),
      consented: _readBool(map['consented']),
      state: _readText(map['state'], fallback: 'not_ready'),
      mode: _readText(map['mode'], fallback: 'proxy_over_warp'),
      source: _readText(map['source'], fallback: 'backend_managed'),
      policyState: _readText(map['policy_state'] ?? map['policyState']),
      wireguardConfigAvailable: _readBool(
        map['wireguard_config_available'] ?? map['wireguardConfigAvailable'],
      ),
      consentedAt: _readText(map['consented_at'] ?? map['consentedAt']),
      revokedAt: _readText(map['revoked_at'] ?? map['revokedAt']),
      lastEvent: _readMap(map['last_event'] ?? map['lastEvent']),
    );
  }

  static Map<String, Object?> _readObjectMap(Object? value) {
    if (value is Map<String, Object?>) {
      return value;
    }
    if (value is Map) {
      return value.map((key, item) => MapEntry(key.toString(), item));
    }
    return const <String, Object?>{};
  }

  static Map<String, Object?> _readMap(Object? value) {
    return _readObjectMap(value);
  }

  static String _readText(Object? value, {String fallback = ''}) {
    final text = value == null ? '' : value.toString().trim();
    return text.isEmpty ? fallback : text;
  }

  static bool _readBool(Object? value) {
    if (value is bool) {
      return value;
    }
    final text = value == null ? '' : value.toString().trim().toLowerCase();
    return text == '1' || text == 'true' || text == 'yes' || text == 'on';
  }
}

class AppFirstRedeemResult {
  const AppFirstRedeemResult({
    required this.ok,
    required this.kind,
    required this.codePreview,
    required this.result,
  });

  final bool ok;
  final String kind;
  final String codePreview;
  final Map<String, dynamic> result;
}

class ClientDevicePairingCode {
  const ClientDevicePairingCode({
    required this.id,
    required this.code,
    required this.pairingUri,
    required this.expiresAt,
    required this.ttlSeconds,
  });

  final String id;
  final String code;
  final String pairingUri;
  final String expiresAt;
  final int ttlSeconds;

  factory ClientDevicePairingCode.fromJson(Map<String, dynamic> json) {
    return ClientDevicePairingCode(
      id: _clientText(json['id']),
      code: _clientText(json['code']),
      pairingUri: _clientText(json['pairing_uri']),
      expiresAt: _clientText(json['expires_at']),
      ttlSeconds: _clientInt(json['ttl_seconds']),
    );
  }
}

class DevicePairingClaimResult {
  const DevicePairingClaimResult({
    required this.ok,
    required this.accountId,
    required this.installId,
    this.existingDevice = false,
  });

  final bool ok;
  final String accountId;
  final String installId;
  final bool existingDevice;
}

class CabinetHandoff {
  const CabinetHandoff({
    required this.token,
    required this.handoffUrl,
    required this.expiresIn,
    required this.targetPath,
    required this.scope,
  });

  final String token;
  final Uri handoffUrl;
  final Duration expiresIn;
  final String targetPath;
  final String scope;
}

class TelegramLinkResult {
  const TelegramLinkResult({
    required this.ok,
    required this.linked,
    required this.linkedTelegramId,
    required this.linkedTelegramUsername,
    required this.startCode,
    required this.botUrl,
    required this.channelUrl,
  });

  final bool ok;
  final bool linked;
  final int? linkedTelegramId;
  final String linkedTelegramUsername;
  final String startCode;
  final Uri botUrl;
  final Uri? channelUrl;
}

class ChannelBonusStatus {
  const ChannelBonusStatus({
    required this.ok,
    required this.subscriber,
    required this.reason,
    required this.pointsGranted,
    required this.campaignMarked,
    required this.linkRequired,
    required this.claimRequired,
    required this.alreadyClaimed,
    required this.bonusDays,
  });

  final bool ok;
  final bool subscriber;
  final String reason;
  final int pointsGranted;
  final bool campaignMarked;
  final bool linkRequired;
  final bool claimRequired;
  final bool alreadyClaimed;
  final int bonusDays;
}

class ChannelBonusClaimResult {
  const ChannelBonusClaimResult({
    required this.ok,
    required this.alreadyClaimed,
    required this.premiumDays,
    required this.claimedAt,
    required this.expiryAt,
    required this.subType,
    required this.channel,
    required this.linkedTelegramId,
    required this.linkedTelegramUsername,
  });

  final bool ok;
  final bool alreadyClaimed;
  final int premiumDays;
  final String claimedAt;
  final String expiryAt;
  final String subType;
  final String channel;
  final int? linkedTelegramId;
  final String linkedTelegramUsername;
}

class AppFirstBonusSummary {
  const AppFirstBonusSummary({
    required this.referralCount,
    required this.referralCode,
    required this.referralBonusDays,
    this.loyalty,
    required this.channelBonusPremiumDays,
    required this.channelBonusClaimedAt,
    required this.openingBonusPremiumDays,
    required this.openingBonusClaimed,
    required this.channelUsername,
    required this.tierKey,
    required this.tierPercent,
    required this.paidReferrals,
    required this.nextTierKey,
    required this.nextTierAt,
    this.rewardAccess = AppFirstRewardAccess.unknown,
    this.channelBonusEligible = true,
    this.channelBonusCanClaim = true,
    this.channelBonusReason = '',
    this.wheelState,
    this.referralSummary = AppFirstReferralSummary.empty,
    this.promoSlots = AppFirstPromoSlots.empty,
    this.historyItems = const <AppFirstBonusHistoryItem>[],
    this.achievementItems = const <AppFirstAchievementItem>[],
    this.questItems = const <AppFirstQuestItem>[],
  });

  final int referralCount;
  final String referralCode;
  final int referralBonusDays;
  final ClientLoyalty? loyalty;
  final int channelBonusPremiumDays;
  final String channelBonusClaimedAt;
  final int openingBonusPremiumDays;
  final bool openingBonusClaimed;
  final String channelUsername;
  final String tierKey;
  final double tierPercent;
  final int paidReferrals;
  final String nextTierKey;
  final int? nextTierAt;
  final AppFirstRewardAccess rewardAccess;
  final bool channelBonusEligible;
  final bool channelBonusCanClaim;
  final String channelBonusReason;
  final ClientBonusWheel? wheelState;
  final AppFirstReferralSummary referralSummary;
  final AppFirstPromoSlots promoSlots;
  final List<AppFirstBonusHistoryItem> historyItems;
  final List<AppFirstAchievementItem> achievementItems;
  final List<AppFirstQuestItem> questItems;

  bool get channelBonusClaimed => channelBonusClaimedAt.trim().isNotEmpty;
}

class AppFirstRewardAccess {
  const AppFirstRewardAccess({
    required this.eligible,
    required this.state,
    required this.reason,
    required this.message,
  });

  static const unknown = AppFirstRewardAccess(
    eligible: false,
    state: 'unknown',
    reason: '',
    message: '',
  );

  final bool eligible;
  final String state;
  final String reason;
  final String message;

  bool get paidRequired => !eligible && state == 'paid_required';
}

abstract interface class AppFirstQuestEventService {
  Future<void> completeRoutingLesson({
    required HostPlatform hostPlatform,
  });
}

abstract interface class AppFirstPromoEventService {
  Future<void> reportPromoEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    required AppFirstPromoSlot slot,
  });
}

class AppFirstAchievementItem {
  const AppFirstAchievementItem({
    required this.id,
    required this.title,
    required this.description,
    required this.unlocked,
  });

  final String id;
  final String title;
  final String description;
  final bool unlocked;
}

class AppFirstQuestItem {
  const AppFirstQuestItem({
    required this.id,
    required this.title,
    required this.description,
    required this.progress,
    required this.target,
    required this.completed,
    required this.actionHref,
    required this.verification,
  });

  final String id;
  final String title;
  final String description;
  final int progress;
  final int target;
  final bool completed;
  final String actionHref;
  final String verification;
}

class AppFirstBonusRewardResult {
  const AppFirstBonusRewardResult({
    required this.ok,
    required this.rewardDays,
    required this.rewardKey,
    this.wheelState,
    required this.expiryAt,
    required this.summary,
    this.rewardKind = 'days',
    this.rewardValue = 0,
    this.discountPct = 0,
  });

  final bool ok;
  final int rewardDays;
  final String rewardKey;
  final ClientBonusWheel? wheelState;
  final String expiryAt;
  final AppFirstBonusSummary? summary;
  final String rewardKind;
  final int rewardValue;
  final int discountPct;
}

class AppFirstReferralSummary {
  const AppFirstReferralSummary({
    required this.count,
    required this.code,
    required this.link,
    required this.bonusDays,
    required this.tierKey,
    required this.tierPercent,
    required this.paidReferrals,
    required this.nextTierKey,
    required this.nextTierAt,
    this.conversion = AppFirstReferralConversion.empty,
    this.history = const <AppFirstReferralHistoryItem>[],
    this.privacy = '',
  });

  static const empty = AppFirstReferralSummary(
    count: 0,
    code: '',
    link: '',
    bonusDays: 0,
    tierKey: '',
    tierPercent: 0,
    paidReferrals: 0,
    nextTierKey: '',
    nextTierAt: null,
    conversion: AppFirstReferralConversion.empty,
    history: <AppFirstReferralHistoryItem>[],
    privacy: '',
  );

  final int count;
  final String code;
  final String link;
  final int bonusDays;
  final String tierKey;
  final double tierPercent;
  final int paidReferrals;
  final String nextTierKey;
  final int? nextTierAt;
  final AppFirstReferralConversion conversion;
  final List<AppFirstReferralHistoryItem> history;
  final String privacy;

  String get shareLink {
    final direct = link.trim();
    if (direct.isNotEmpty) {
      return direct;
    }
    final safeCode = code.trim();
    if (safeCode.isEmpty) {
      return '';
    }
    return 'https://t.me/pokrov_vpnbot?start=ref_$safeCode';
  }
}

class AppFirstReferralConversion {
  const AppFirstReferralConversion({
    required this.invited,
    required this.activated,
    required this.paid,
    required this.rewarded,
    required this.activationPct,
    required this.paidPct,
  });

  static const empty = AppFirstReferralConversion(
    invited: 0,
    activated: 0,
    paid: 0,
    rewarded: 0,
    activationPct: 0,
    paidPct: 0,
  );

  final int invited;
  final int activated;
  final int paid;
  final int rewarded;
  final double activationPct;
  final double paidPct;
}

class AppFirstReferralHistoryItem {
  const AppFirstReferralHistoryItem({
    required this.id,
    required this.status,
    required this.createdAt,
    required this.activatedAt,
    required this.paidAt,
    required this.holdUntil,
    required this.rewardedAt,
  });

  final String id;
  final String status;
  final String createdAt;
  final String activatedAt;
  final String paidAt;
  final String holdUntil;
  final String rewardedAt;
}

class AppFirstPromoSlots {
  const AppFirstPromoSlots({
    required this.surface,
    required this.accessState,
    required this.remoteAvailable,
    required this.fallbackBehavior,
    required this.mode,
    this.serverTime = '',
    required this.slots,
  });

  static const empty = AppFirstPromoSlots(
    surface: 'app',
    accessState: '',
    remoteAvailable: false,
    fallbackBehavior: 'contextual_only_when_remote_unavailable',
    mode: 'whitelist_slots',
    serverTime: '',
    slots: <AppFirstPromoSlot>[],
  );

  final String surface;
  final String accessState;
  final bool remoteAvailable;
  final String fallbackBehavior;
  final String mode;
  final String serverTime;
  final List<AppFirstPromoSlot> slots;

  List<AppFirstPromoSlot> get visibleSlots => slots
      .where(
        (slot) =>
            slot.enabled &&
            (slot.contentId.trim() != 'winback_offer' ||
                slot.hasReadyCommercialOffer) &&
            (slot.title.trim().isNotEmpty ||
                slot.body.trim().isNotEmpty ||
                slot.mediaUrl.trim().isNotEmpty ||
                slot.imageUrl.trim().isNotEmpty),
      )
      .toList(growable: false);

  List<AppFirstPromoSlot> visibleForPlacement(String placement) => visibleSlots
      .where(
        (slot) => slot.placement.trim() == placement.trim(),
      )
      .toList(growable: false);
}

class AppFirstPromoSlot {
  const AppFirstPromoSlot({
    required this.slotId,
    required this.contentId,
    required this.enabled,
    required this.title,
    required this.body,
    this.badgeLabel = '',
    this.imageUrl = '',
    this.imageLayout = 'logo',
    this.mediaType = '',
    this.mediaUrl = '',
    this.posterUrl = '',
    this.fallbackImageUrl = '',
    this.mediaMime = '',
    this.mediaWidth,
    this.mediaHeight,
    this.mediaBytes,
    this.mediaDurationSeconds,
    this.autoplay = false,
    this.loop = true,
    required this.ctaLabel,
    required this.ctaHref,
    this.accentColor = '',
    this.backgroundColor = '',
    this.textColor = '',
    this.buttonColor = '',
    this.buttonTextColor = '',
    this.placement = '',
    this.dismissible = true,
    this.wholeCardClickable = true,
    this.startsAt = '',
    this.endsAt = '',
    this.countdownMode = 'none',
    this.countdownLabel = '',
    this.serverTimeOffsetMs = 0,
    this.pilotId = '',
    this.pilotRevision = '',
    this.pilotContractSha256 = '',
    this.commercialRevision = '',
    this.campaignId = '',
    this.offerId = '',
    this.creativeId = '',
    this.variant = '',
    this.assignmentId = '',
    this.impressionId = '',
    this.clickId = '',
    this.offerState = '',
    this.reasonCode = '',
    this.planCode = '',
    this.currency = '',
    this.basePriceRub,
    this.finalPriceRub,
    this.benefitPercent,
    this.remainingQuotaLowerBound,
    this.termsUrl = '',
    required this.kind,
    required this.goal,
  });

  final String slotId;
  final String contentId;
  final bool enabled;
  final String title;
  final String body;
  final String badgeLabel;
  final String imageUrl;
  final String imageLayout;
  final String mediaType;
  final String mediaUrl;
  final String posterUrl;
  final String fallbackImageUrl;
  final String mediaMime;
  final int? mediaWidth;
  final int? mediaHeight;
  final int? mediaBytes;
  final int? mediaDurationSeconds;
  final bool autoplay;
  final bool loop;
  final String ctaLabel;
  final String ctaHref;
  final String accentColor;
  final String backgroundColor;
  final String textColor;
  final String buttonColor;
  final String buttonTextColor;
  final String placement;
  final bool dismissible;
  final bool wholeCardClickable;
  final String startsAt;
  final String endsAt;
  final String countdownMode;
  final String countdownLabel;
  final int serverTimeOffsetMs;
  final String pilotId;
  final String pilotRevision;
  final String pilotContractSha256;
  final String commercialRevision;
  final String campaignId;
  final String offerId;
  final String creativeId;
  final String variant;
  final String assignmentId;
  final String impressionId;
  final String clickId;
  final String offerState;
  final String reasonCode;
  final String planCode;
  final String currency;
  final int? basePriceRub;
  final int? finalPriceRub;
  final int? benefitPercent;
  final int? remainingQuotaLowerBound;
  final String termsUrl;
  final String kind;
  final String goal;

  bool get hasCommercialLineage =>
      _validPromoCommercialLineage(<String, String>{
        'pilot_id': pilotId,
        'pilot_revision': pilotRevision,
        'pilot_contract_sha256': pilotContractSha256,
        'commercial_revision': commercialRevision,
        'campaign_id': campaignId,
        'offer_id': offerId,
        'creative_id': creativeId,
        'variant': variant,
        'assignment_id': assignmentId,
        'impression_id': impressionId,
        'click_id': clickId,
      });

  bool get hasReadyCommercialOffer {
    final terms = Uri.tryParse(termsUrl.trim());
    final end = DateTime.tryParse(endsAt.trim());
    return hasCommercialLineage &&
        offerState.trim().toLowerCase() == 'ready' &&
        reasonCode.trim().toLowerCase() == 'ready' &&
        planCode.trim().isNotEmpty &&
        currency.trim().toUpperCase() == 'RUB' &&
        basePriceRub != null &&
        finalPriceRub != null &&
        basePriceRub! > finalPriceRub! &&
        finalPriceRub! > 0 &&
        benefitPercent != null &&
        benefitPercent! > 0 &&
        benefitPercent! < 100 &&
        remainingQuotaLowerBound != null &&
        remainingQuotaLowerBound! > 0 &&
        terms != null &&
        terms.scheme == 'https' &&
        terms.host.toLowerCase() == 'pokrov.space' &&
        end != null;
  }
}

const _promoCommercialLineageKeys = <String>{
  'pilot_id',
  'pilot_revision',
  'pilot_contract_sha256',
  'commercial_revision',
  'campaign_id',
  'offer_id',
  'creative_id',
  'variant',
  'assignment_id',
  'impression_id',
  'click_id',
};

bool _validPromoCommercialLineage(Map<String, String> lineage) {
  if (lineage.keys.toSet().containsAll(_promoCommercialLineageKeys) == false) {
    return false;
  }
  bool matches(String key, String pattern) =>
      RegExp(pattern).hasMatch(lineage[key]?.trim().toLowerCase() ?? '');
  return matches('pilot_id', r'^[a-z0-9_]{3,96}$') &&
      matches('pilot_revision', r'^[a-z0-9_.-]{3,64}$') &&
      matches('pilot_contract_sha256', r'^[a-f0-9]{64}$') &&
      matches('commercial_revision', r'^[a-z0-9_.-]{3,64}$') &&
      matches('campaign_id', r'^cmp_[a-f0-9]{32}$') &&
      matches('offer_id', r'^off_[a-f0-9]{32}$') &&
      matches('creative_id', r'^crv_[a-f0-9]{32}$') &&
      matches('variant', r'^[a-z0-9_]{1,32}$') &&
      matches('assignment_id', r'^asg_[a-f0-9]{32}$') &&
      matches('impression_id', r'^imp_[a-f0-9]{32}$') &&
      matches('click_id', r'^clk_[a-f0-9]{32}$');
}

Map<String, String> _readPromoCommercialLineage(Map<String, dynamic> slot) {
  final present = _promoCommercialLineageKeys
      .where((key) => (slot[key]?.toString().trim() ?? '').isNotEmpty)
      .toSet();
  if (present.isEmpty || present.length != _promoCommercialLineageKeys.length) {
    return const <String, String>{};
  }
  final lineage = <String, String>{
    for (final key in _promoCommercialLineageKeys)
      key: slot[key].toString().trim().toLowerCase(),
  };
  return _validPromoCommercialLineage(lineage)
      ? Map<String, String>.unmodifiable(lineage)
      : const <String, String>{};
}

class ClientAppsMetadata {
  const ClientAppsMetadata({
    required this.android,
    required this.windows,
    required this.docsUrl,
    required this.updatedAt,
    required this.updateCheckMode,
    required this.silentUpdate,
  });

  static const empty = ClientAppsMetadata(
    android: ClientAppPlatformMetadata.emptyAndroid,
    windows: ClientAppPlatformMetadata.emptyWindows,
    docsUrl: '',
    updatedAt: '',
    updateCheckMode: 'prompt',
    silentUpdate: false,
  );

  final ClientAppPlatformMetadata android;
  final ClientAppPlatformMetadata windows;
  final String docsUrl;
  final String updatedAt;
  final String updateCheckMode;
  final bool silentUpdate;

  ClientAppUpdateInfo updateFor(HostPlatform hostPlatform) {
    return switch (hostPlatform) {
      HostPlatform.android => android.update,
      HostPlatform.windows => windows.update,
      HostPlatform.ios ||
      HostPlatform.linux ||
      HostPlatform.macos =>
        ClientAppUpdateInfo.none,
    };
  }
}

class ClientAppPlatformMetadata {
  const ClientAppPlatformMetadata({
    required this.platform,
    required this.primaryUrl,
    required this.mirrorUrl,
    required this.version,
    required this.sha256,
    required this.size,
    required this.releaseNotes,
    required this.releaseNotesUrl,
    required this.publishedAt,
    required this.update,
  });

  static const emptyAndroid = ClientAppPlatformMetadata(
    platform: 'android',
    primaryUrl: '',
    mirrorUrl: '',
    version: '',
    sha256: '',
    size: 0,
    releaseNotes: '',
    releaseNotesUrl: '',
    publishedAt: '',
    update: ClientAppUpdateInfo.none,
  );

  static const emptyWindows = ClientAppPlatformMetadata(
    platform: 'windows',
    primaryUrl: '',
    mirrorUrl: '',
    version: '',
    sha256: '',
    size: 0,
    releaseNotes: '',
    releaseNotesUrl: '',
    publishedAt: '',
    update: ClientAppUpdateInfo.none,
  );

  final String platform;
  final String primaryUrl;
  final String mirrorUrl;
  final String version;
  final String sha256;
  final int size;
  final String releaseNotes;
  final String releaseNotesUrl;
  final String publishedAt;
  final ClientAppUpdateInfo update;
}

class ClientAppUpdateInfo {
  const ClientAppUpdateInfo({
    required this.platform,
    required this.channel,
    required this.latestVersion,
    required this.minSupportedVersion,
    required this.updatePolicy,
    required this.url,
    required this.sha256,
    required this.size,
    required this.releaseNotes,
    required this.releaseNotesUrl,
    required this.publishedAt,
  });

  static const none = ClientAppUpdateInfo(
    platform: '',
    channel: 'stable',
    latestVersion: '',
    minSupportedVersion: '',
    updatePolicy: 'none',
    url: '',
    sha256: '',
    size: 0,
    releaseNotes: '',
    releaseNotesUrl: '',
    publishedAt: '',
  );

  final String platform;
  final String channel;
  final String latestVersion;
  final String minSupportedVersion;
  final String updatePolicy;
  final String url;
  final String sha256;
  final int size;
  final String releaseNotes;
  final String releaseNotesUrl;
  final String publishedAt;

  static final RegExp _sha256Pattern = RegExp(r'^[a-fA-F0-9]{64}$');
  static final RegExp _versionPattern =
      RegExp(r'^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?$');
  static const _maxApkBytes = 256 * 1024 * 1024;
  static const _maxReleaseUrlLength = 2048;
  static const _maxVersionLength = 64;
  static const _canonicalReleaseHost = 'github.com';
  static const _canonicalReleaseOwner = 'kiwunaka';
  static const _canonicalReleaseRepository = 'pokrov';

  /// Validates server metadata before any download starts. The Android host
  /// separately verifies the exact size and SHA-256 before opening the system
  /// package installer.
  Uri? get trustedHandoffUri {
    final normalizedVersion = latestVersion.trim();
    final normalizedUrl = url.trim();
    if (!_sha256Pattern.hasMatch(sha256.trim()) ||
        size <= 0 ||
        size > _maxApkBytes ||
        normalizedUrl.length > _maxReleaseUrlLength ||
        normalizedVersion.length > _maxVersionLength ||
        !_versionPattern.hasMatch(normalizedVersion)) {
      return null;
    }
    final uri = Uri.tryParse(normalizedUrl);
    if (uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.toLowerCase() != _canonicalReleaseHost ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final segments = uri.pathSegments;
    if (segments.length != 6 ||
        segments[0].toLowerCase() != _canonicalReleaseOwner ||
        segments[1].toLowerCase() != _canonicalReleaseRepository ||
        segments[2].toLowerCase() != 'releases' ||
        segments[3].toLowerCase() != 'download' ||
        segments[4].trim().isEmpty ||
        segments[5].trim().isEmpty ||
        (platform.trim().toLowerCase() == 'android' &&
            !segments[5].toLowerCase().endsWith('.apk'))) {
      return null;
    }
    return uri;
  }

  bool get shouldPrompt =>
      trustedHandoffUri != null &&
      (updatePolicy == 'recommended' || updatePolicy == 'required');

  bool get isRequired => updatePolicy == 'required';
}

class AppFirstBonusHistoryItem {
  const AppFirstBonusHistoryItem({
    required this.kind,
    required this.source,
    required this.title,
    required this.occurredAt,
    required this.days,
    required this.discountPct,
    required this.codePreview,
  });

  final String kind;
  final String source;
  final String title;
  final String occurredAt;
  final int days;
  final int discountPct;
  final String codePreview;
}

class AppFirstRuntimeBootstrapper
    implements
        ManagedProfileBootstrapper,
        CachedManagedProfileBootstrapper,
        ExitContinuityService,
        AppFirstAccountActionService,
        AppFirstBonusActionService,
        AppFirstWarpActionService,
        AppFirstReleaseActionService,
        AppFirstReleaseHealthService,
        AppFirstExperienceService,
        AppFirstFirstSessionEventService,
        AppFirstAcquisitionService,
        AppFirstQuestEventService,
        AppFirstPromoEventService,
        AppFirstNodePreferenceService,
        AppFirstClientDataService,
        AppFirstRoutingCatalogService,
        AppFirstTransportManifestService,
        AppFirstTransportPayloadService,
        AppFirstSmartAccessService,
        AppFirstSmartAccessRuntimeControlService {
  AppFirstRuntimeBootstrapper({
    this.television,
    String apiBaseUrl = 'https://app.pokrov.space',
    List<String>? apiFallbackBaseUrls,
    ({String boardUrl, String publicKey}) mtsApiBootstrap = const (
      boardUrl: String.fromEnvironment('POKROV_MTS_BOOTSTRAP_BOARD'),
      publicKey: String.fromEnvironment('POKROV_MTS_BOOTSTRAP_PUBLIC_KEY'),
    ),
    String managedCatalogClientRelease = '$pokrovClientVersion+$pokrovClientBuildNumber',
    Future<Directory> Function()? supportDirectoryResolver,
    HttpClient Function()? httpClientFactory,
    Future<void> Function(Duration delay)? delayScheduler,
    this.connectionTimeout = const Duration(seconds: 8),
    this.requestTimeout = const Duration(seconds: 15),
    this.supportAssistantRequestTimeout = const Duration(seconds: 120),
    this.smartConnectProbeTimeout = const Duration(milliseconds: 900),
    this.smartConnectTelemetryDeadline = const Duration(seconds: 3),
    this.smartConnectProbeConcurrency = 3,
    this.maxRequestAttempts = 3,
    Duration allExceptRuRuleSetCacheMaxAge = const Duration(hours: 6),
    List<String> Function(String tag)? allExceptRuRuleSetUrlsResolver,
    this.smartConnectLatencyProbe,
    this.deviceNameResolver,
    AppFirstSessionSecretStore? sessionSecretStore,
    AppFirstStateFileWriter? stateFileWriter,
    AppFirstAndroidAbiResolver? androidAbiResolver,
    ManagedProfileCache? managedProfileCache,
    RoutingCatalogStore? routingCatalogStore,
    TransportManifestStore? transportManifestStore,
    SmartAccessPolicyStore? smartAccessPolicyStore,
    OfflineInvitationReceiver? invitationReceiver,
  })  : apiBaseUrl = _normalizeApiBaseUrl(apiBaseUrl),
        _mtsApiBootstrap = mtsApiBootstrap,
        _managedCatalogClientRelease = managedCatalogClientRelease,
        _apiBaseUrls = _buildApiBaseUrls(
          apiBaseUrl,
          apiFallbackBaseUrls,
        ),
        _supportDirectoryResolver =
            supportDirectoryResolver ?? getApplicationSupportDirectory,
        _httpClientFactory = httpClientFactory ?? HttpClient.new,
        _delayScheduler = delayScheduler ?? Future<void>.delayed,
        _allExceptRuRuleSetCacheMaxAge = allExceptRuRuleSetCacheMaxAge,
        _allExceptRuRuleSetUrlsResolver = allExceptRuRuleSetUrlsResolver,
        _sessionSecretStore =
            sessionSecretStore ?? FlutterSecureAppFirstSessionSecretStore(),
        _stateFileWriter = stateFileWriter ?? _writeAppFirstStateFileAtomically,
        _androidAbiResolver = androidAbiResolver ?? _resolveAndroidUpdateAbi,
        _managedProfileCache = managedProfileCache ?? ManagedProfileCache(),
        _routingCatalogStore = routingCatalogStore ?? RoutingCatalogStore.pinned(),
        _transportManifestStore = transportManifestStore,
        _smartAccessPolicyStore = smartAccessPolicyStore ?? SmartAccessPolicyStore.pinned(),
        _invitationReceiver = invitationReceiver;

  final OfflineInvitationReceiver? _invitationReceiver;
  bool _invitationNetworkDeferred = false;
  int _invitationDeferUntil = 0;
  Future<void>? _invitationDeferInitialization;
  bool get invitationNetworkDeferred {
    final now = (_invitationReceiver?.now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    return _invitationNetworkDeferred && now < _invitationDeferUntil && _invitationDeferUntil - now <= 600;
  }

  final String apiBaseUrl;
  final ({String boardUrl, String publicKey}) _mtsApiBootstrap;
  final String _managedCatalogClientRelease;
  List<String> _apiBaseUrls;
  final Future<Directory> Function() _supportDirectoryResolver;
  final HttpClient Function() _httpClientFactory;
  final Future<void> Function(Duration delay) _delayScheduler;
  final Duration connectionTimeout;
  final Duration requestTimeout;
  final Duration supportAssistantRequestTimeout;
  final Duration smartConnectProbeTimeout;
  final Duration smartConnectTelemetryDeadline;
  final int smartConnectProbeConcurrency;
  final int maxRequestAttempts;
  final Duration _allExceptRuRuleSetCacheMaxAge;
  Future<void> _ruleSetWrites = Future<void>.value();
  final List<String> Function(String tag)? _allExceptRuRuleSetUrlsResolver;
  final SmartConnectLatencyProbe? smartConnectLatencyProbe;
  final AppFirstDeviceNameResolver? deviceNameResolver;
  final TelevisionPlatform? television;
  final AppFirstSessionSecretStore _sessionSecretStore;
  final AppFirstStateFileWriter _stateFileWriter;
  final AppFirstAndroidAbiResolver _androidAbiResolver;
  final ManagedProfileCache _managedProfileCache;
  final _resolvedProfileCache = Expando<({
    _StoredBootstrapState state,
    _ManagedManifestEnvelope manifest,
    String binding,
    int generation,
    Set<RuntimeTransportFeature> runtimeFeatures,
    String? coreRelease,
  })>();
  final RoutingCatalogStore _routingCatalogStore;
  final TransportManifestStore? _transportManifestStore;
  final SmartAccessPolicyStore _smartAccessPolicyStore;
  ({VerifiedFirstProviderQaPermit permit, _StoredBootstrapState state, HostPlatform hostPlatform})? _firstProviderQaClaim;
  final Map<HostPlatform, _RoutingCatalogFlight> _routingCatalogFlights = {};
  final Map<HostPlatform, RoutingCatalogFailure> _catalogVerificationFailure = {};
  final String _runtimeReportRunId = OperationalIdFactory().uuidV4();
  int _runtimeReportSequence = 0;
  final Map<HostPlatform, _RuntimeStatsBinding> _runtimeStatsBindings = {};
  late final _RuntimeStatsOutbox _runtimeStatsOutbox = _RuntimeStatsOutbox(this);
  late final AppFirstConnectionDiagnostics connectionDiagnostics = AppFirstConnectionDiagnostics._(this);
  String? _runtimeProbeAttempt;
  final Map<String, ({String packetKey, bool accepted})> _runtimeProbeReports = {};
  bool _networkContextInFlight = false;
  DateTime? _lastNetworkContextAt;
  String _lastNetworkContextAccount = '';
  final Map<String, Future<_StoredBootstrapState>> _initialStateFlights =
      <String, Future<_StoredBootstrapState>>{};
  final Map<String, Future<_StoredBootstrapState>> _initialTrialFlights =
      <String, Future<_StoredBootstrapState>>{};
  final Map<String, Future<_StoredBootstrapState>> _refreshFlights =
      <String, Future<_StoredBootstrapState>>{};
  void _rememberRuntimeStatsBinding(HostPlatform platform, _StoredBootstrapState? state) {
    if (state?.hasSession == true && state!.accountId.isNotEmpty && state.installId.isNotEmpty) {
      _runtimeStatsBindings[platform] = _RuntimeStatsBinding(state.accountId, state.installId);
    } else {
      _runtimeStatsBindings.remove(platform);
    }
  }
  String? _activeApiBaseUrl;
  late final _SmartConnectResolver _smartConnectResolver =
      _SmartConnectResolver(this);

  static const _defaultManagedManifestPath = '/api/client/profile/managed';
  // Current managed manifests are compact JSON and the checked-in rule-set
  // fixtures are well below these limits. Keep a bounded margin for releases
  // while preventing an untrusted response from growing without limit.
  static const _maxJsonResponseBytes = 8 * 1024 * 1024;
  static const _maxRuleSetResponseBytes = 32 * 1024 * 1024;
  static const _androidShellPackageName = 'space.pokrov.pokrov_android_shell';
  static const _ownedApiHosts = <String>{
    'app.pokrov.space',
    'api.pokrov.space',
  };

  @override
  Future<bool> submitReleaseHealthBatch({
    required HostPlatform hostPlatform,
    required Map<String, Object?> batch,
    required String correlationId,
  }) async {
    try {
      final revision = connectionDiagnostics._preferenceRevision;
      if (!await connectionDiagnostics.enabled(hostPlatform)) return false;
      final state = await _loadState(hostPlatform);
      if (state == null || !state.hasSession || invitationNetworkDeferred ||
          revision != connectionDiagnostics._preferenceRevision) return false;
      await PortalCorrelationScope.run(
        correlationId,
        () => _requestClientJsonWithSession(
          method: 'POST',
          path: '/api/client/observability/release-health/batches',
          hostPlatform: hostPlatform,
          requiredBinding: _RuntimeStatsBinding(state.accountId, state.installId),
          body: batch,
        ),
      );
      return true;
    } on BootstrapFailure {
      return false;
    }
  }

  @override
  Future<ClientReleaseHealthBaseline> fetchReleaseHealthBaseline({
    required HostPlatform hostPlatform,
    required OperationalBuildIdentity build,
  }) async {
    final parameters = <String, String>{
      'app_version': build.appVersion,
      'build_number': build.buildNumber,
      'channel': build.channel,
      'candidate_label': build.candidateLabel,
      'git_revision': build.gitRevision,
      if (build.coreAbi != null) 'core_abi': build.coreAbi.toString(),
      'platform': build.platform,
      'architecture': build.architecture,
    };
    final path = Uri(
      path: '/api/client/observability/release-health/baseline',
      queryParameters: parameters,
    ).toString();
    try {
      final state = await _loadState(hostPlatform);
      if (state == null || !state.hasSession) {
        return const ClientReleaseHealthBaseline.unavailable();
      }
      final response = await _requestClientJsonWithSession(
        method: 'GET',
        path: path,
        hostPlatform: hostPlatform,
        requiredBinding: _RuntimeStatsBinding(state.accountId, state.installId),
      );
      return ClientReleaseHealthBaseline.parse(
        response.cast<String, Object?>(),
        expectedBuild: build,
      );
    } on BootstrapFailure {
      return const ClientReleaseHealthBaseline.unavailable();
    } on FormatException {
      return const ClientReleaseHealthBaseline.unavailable();
    }
  }

  static const _allExceptRuRuleSetCacheDirectoryName =
      'all-except-ru-rule-sets';
  static const _ruDomainWhitelistRuleSetTag = 'pokrov-ru-domain-whitelist';
  static const _ruDomainCategoryRuleSetTag = 'pokrov-ru-domain-category';
  static const _ruIpCountryRuleSetTag = 'pokrov-ru-ip-country';
  static const _ruIpWhitelistRuleSetTag = 'pokrov-ru-ip-whitelist';
  // Keep the main service domains available before the regional feeds load.
  static const _androidRuDirectDomainSuffixes = <String>[
    '.ru',
    '.xn--p1ai',
    '.su',
    '2gis.com',
    'ae04.alicdn.com',
    'alfa.me',
    'alfabank.gcdn.co',
    'aviasales.com',
    'bitrix.info',
    'cdn-p.cian.site',
    'cdn.cian.site',
    'dodobrands.io',
    'dodois.com',
    'dodois.io',
    'dodopizza.com',
    'dodostatic.net',
    'edu22.info',
    'emias.info',
    'habr.com',
    'habrastorage.org',
    'img.avs.io',
    'kinopoisk-ru.clstorage.net',
    'korona.com',
    'mileonair.com',
    'netschool.website',
    'okkoapi.tv',
    'onetwotrip.com',
    'ozon.travel',
    'photo.hotellook.com',
    'premier.one',
    'promo.cian.site',
    'sberbank-tele.com',
    'sberbank.com',
    'shikimori.io',
    'shikimori.one',
    'sign.me',
    'survey.cian.site',
    'userapi.com',
    'vk-cdn.me',
    'vk-cdn.net',
    'vk.com',
    'vkuser.net',
    'volganet.net',
    'vtosters.app',
    'wbstatic.net',
    'whoosh.bike',
    'wildberries.com',
    'yandex.com',
    'yandex.net',
    'yandex.taxi',
    'yastatic.net',
    'ymetrica1.com',
  ];
  static const Map<String, List<String>> _defaultAllExceptRuRuleSetUrlsByTag =
      <String, List<String>>{
    _ruDomainWhitelistRuleSetTag: <String>[
      'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/sing-box/whitelist.srs',
      'https://fastly.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/sing-box/whitelist.srs',
      'https://raw.githubusercontent.com/hydraponique/roscomvpn-geosite/master/release/sing-box/whitelist.srs',
    ],
    _ruDomainCategoryRuleSetTag: <String>[
      'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/sing-box/category-ru.srs',
      'https://fastly.jsdelivr.net/gh/hydraponique/roscomvpn-geosite/release/sing-box/category-ru.srs',
      'https://raw.githubusercontent.com/hydraponique/roscomvpn-geosite/master/release/sing-box/category-ru.srs',
    ],
    _ruIpCountryRuleSetTag: <String>[
      'https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-ru.srs',
      'https://github.com/SagerNet/sing-geoip/raw/rule-set/geoip-ru.srs',
      'https://cdn.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-ru.srs',
    ],
    _ruIpWhitelistRuleSetTag: <String>[
      'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/sing-box/whitelist.srs',
      'https://fastly.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/sing-box/whitelist.srs',
      'https://raw.githubusercontent.com/hydraponique/roscomvpn-geoip/master/release/sing-box/whitelist.srs',
    ],
  };

  @override
  Future<String?> successfulCandidateRef(
      ManagedProfileCacheInputs inputs, String networkSelectionKey) async {
    final state = await _loadState(inputs.hostPlatform);
    if (state == null || !state.hasSession || state.accountId.isEmpty) return null;
    return _managedProfileCache.successfulCandidateRef(
      platform: inputs.hostPlatform.name,
      binding: inputs.storageBinding(state.accountId, state.installId),
      whitelist: inputs.cacheSlot,
      networkSelectionKey: networkSelectionKey,
    );
  }

  @override
  Future<ManagedProfilePayload?> loadCachedManagedProfile(
    ManagedProfileCacheInputs inputs, {
    bool preferProven = false,
    String selectedCandidateRef = '',
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) async {
    final ref = selectedCandidateRef.isEmpty && inputs.whitelist.isNotEmpty
        ? pinnedCandidatePreference(inputs.preferredCandidateRef) : selectedCandidateRef;
    final profiles = await _loadCachedManagedProfiles(inputs,
      candidateRefs: {ref}, preferProven: preferProven,
      runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
    final primary = profiles[ref];
    if (primary == null || profiles.length == 1) return primary;
    // The cached bridge only identifies an existing route. Do not expose it
    // as a new bundled candidate to service-specific routing or probes.
    final matched = inputs.withAutoBridgeReserve(primary.copyWith(candidateMaterials: {
      for (final entry in profiles.entries)
        if (entry.key != ref && !entry.value.outageProbeOnly) entry.key: entry.value,
    }), coreRelease);
    return primary.copyWith(configPayload: matched.configPayload);
  }

  @override
  Future<Map<String, ManagedProfilePayload>> loadCachedManagedCandidateProfiles(
    ManagedProfileCacheInputs inputs, {
    required Set<String> candidateRefs,
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) => _loadCachedManagedProfiles(inputs, candidateRefs: candidateRefs,
      preferProven: false, runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);

  Future<Map<String, ManagedProfilePayload>> _loadCachedManagedProfiles(
    ManagedProfileCacheInputs inputs, {
    required Set<String> candidateRefs,
    required bool preferProven,
    required Set<RuntimeTransportFeature>? runtimeFeatures,
    required String? coreRelease,
  }) async {
    if (candidateRefs.isEmpty) return const {};
    try {
      final state = await _loadState(inputs.hostPlatform);
      if (state == null || !state.hasSession || state.accountId.isEmpty) {
        return const {};
      }
      final cacheGeneration = _managedProfileCache.generation(inputs.hostPlatform.name);
      final values = await _managedProfileCache.readProfiles(
        platform: inputs.hostPlatform.name,
        binding: inputs.storageBinding(state.accountId, state.installId),
        whitelist: inputs.cacheSlot,
        legacyBinding: inputs.whitelist.isEmpty ? null : inputs.binding(state.accountId, state.installId),
        preferProven: preferProven,
        includeResumeBridges: preferProven && inputs.preferredNodeCode.isEmpty &&
            inputs.preferredCandidateRef.isEmpty && !inputs.temporary,
        selectedCandidateRefs: candidateRefs,
      );
      if (values.isEmpty) return const {};
      final current = await _loadState(inputs.hostPlatform);
      if (current == null || !current.hasSession || current.accountId != state.accountId ||
          current.installId != state.installId || current.sessionToken != state.sessionToken ||
          _managedProfileCache.generation(inputs.hostPlatform.name) != cacheGeneration) return const {};
      final profiles = <String, ManagedProfilePayload>{};
      for (final entry in values.entries) {
        try {
          final profile = _decodeCachedManagedProfile(entry.value, inputs,
              installId: state.installId, runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
          if (profile != null) profiles[entry.key] = profile;
        } on Object {
          // A bad candidate entry does not invalidate the other checked material.
        }
      }
      return profiles;
    } on Object {
      return const {};
    }
  }

  ManagedProfilePayload? _decodeCachedManagedProfile(
    Map<String, dynamic> value, ManagedProfileCacheInputs inputs, {
    required String installId,
    required Set<RuntimeTransportFeature>? runtimeFeatures,
    required String? coreRelease,
  }) {
    final config = value['config_payload'];
    final revision = _readText(value['revision']);
    if (config is! String || revision.isEmpty) return null;
    final decodedConfig = _readMap(jsonDecode(config));
    if (decodedConfig['outbounds'] is! List) return null;
    final storedFeatures = (value['runtime_features'] is List ? value['runtime_features'] as List : const [])
        .map((name) => RuntimeTransportFeature.values.where((feature) => feature.wireName == name))
        .expand((features) => features).toSet();
    final features = runtimeFeatures ?? storedFeatures;
    final catalog = value.containsKey('transport_catalog')
        ? decodeManagedTransportCatalog(value['transport_catalog'],
            platform: inputs.hostPlatform, clientRelease: _managedCatalogClientRelease,
            runtimeFeatures: features,
            coreRelease: coreRelease ?? (runtimeFeatures == null ? _readText(value['core_release']) : null))
        : null;
    final materialRef = _readText(value['material_candidate_ref']);
    if (materialRef.isNotEmpty &&
        catalog?.candidates.any((candidate) => candidate.candidateRef == materialRef) != true) return null;
    final materialCandidate = materialRef.isEmpty ? catalog?.selected
        : catalog?.candidates.firstWhere((candidate) => candidate.candidateRef == materialRef);
    if (inputs.whitelist.isNotEmpty && (materialCandidate == null ||
        !usesSelectedWhitelistProfile(materialCandidate, inputs.preferredCandidateRef))) return null;
    final probeOnly = value['outage_probe_only'] == true;
    if (probeOnly && (materialCandidate == null || materialCandidate.protocol != 'vless' ||
        materialCandidate.bridgeId != null || materialCandidate.warpMode != null ||
        materialCandidate.usesWhitelistTransport)) return null;
    _validateDnsttMaterial(decodedConfig, materialCandidate, value['access'], features);
    _validateMtsMaterial(decodedConfig, materialCandidate, value['access'], features);
    _validateAvitoMaterial(decodedConfig, materialCandidate, value['access'], features, kind: '');
    _validateRoomMaterial(decodedConfig, materialCandidate, value['access'], features);
    _validateVkMaterial(decodedConfig, materialCandidate, value['access'], features);
    _validateSlipstreamMaterial(decodedConfig, materialCandidate, value['access'], features);
    _validateNaiveMaterial(decodedConfig, materialCandidate, value['access'], features);
    final warpPolicy = WarpRuntimePolicy.tryParse(value['warp_policy']);
    return ManagedProfilePayload(
      cacheEntryId: _readText(value['cache_entry_id']),
      disableMemoryLimit: inputs.hostPlatform == HostPlatform.windows,
      provenNetworkSelectionKey: value['proven_network_selection_key'] as String?,
      resumeProven: value['resume_proven'] == true,
      outageProbeOnly: probeOnly,
      accessExpiresAt: managedAccessExpiry(value['effective_expiry_at']),
      recoveryUntil: DateTime.tryParse(_readText(value['recovery_until'])),
      profileName: _profileName(
        hostPlatform: inputs.hostPlatform, profileRevision: revision),
      configPayload: config,
      materializedForRuntime: true,
      source: RuntimeProfileSource(
        revision: revision, origin: RuntimeProfileSourceOrigin.managedManifest,
        protocol: _readText(value['protocol'])),
      tcpFallbackFromRevision: _readText(value['tcp_fallback_from_revision']),
      routeMode: inputs.routeMode,
      resolvedNodeCode: _readText(value['resolved_node_code']),
      smartConnect: SmartConnectProfile.tryParse(value['smart_connect']),
      transportCatalog: catalog,
      materialCandidateRef: materialRef,
      youtubeBoostOutbounds: probeOnly ? const [] : _youtubeBoostOutbounds(
        value['youtube_boost_material'], catalog, inputs.hostPlatform, features,
        coreRelease ?? (runtimeFeatures == null ? _readText(value['core_release']) : null)),
      warpPolicy: materialCandidate?.warpMode == 'warp_direct'
          ? pokrovDirectWarpPolicy(installId).withUserConsent(warpPolicy.userConsented)
          : warpPolicy,
      freeProfileAccess: FreeProfileAccess.tryParse(
        access: value['access'], freeCaps: value['free_caps']),
    );
  }

  Future<void> migrateCachedManagedProfileInputs(
      ManagedProfileCacheInputs previous, ManagedProfileCacheInputs current) async {
    if (previous.hostPlatform != current.hostPlatform || previous.routeMode != current.routeMode ||
        previous.selectedApps.join('\n') != current.selectedApps.join('\n') ||
        current.preferredNodeCode.isNotEmpty || current.preferredCandidateRef.isNotEmpty ||
        current.preferredVariantId != 'direct') return;
    try {
      final state = await _loadState(previous.hostPlatform);
      if (state == null || !state.hasSession || state.accountId.isEmpty) return;
      final generation = _managedProfileCache.generation(previous.hostPlatform.name);
      final cached = await loadCachedManagedProfile(previous);
      final catalog = cached?.transportCatalog;
      if (catalog == null) return;
      final entries = <String>{};
      for (final candidate in catalog.candidates.where((candidate) =>
          candidate.warpMode == null && (current.preferredCountryCode.isEmpty ||
            candidate.nodeCountryCode(catalog.candidates) == current.preferredCountryCode))) {
        final profile = await loadCachedManagedProfile(previous,
            selectedCandidateRef: candidate.candidateRef);
        if (profile != null && profile.cacheEntryId.isNotEmpty) entries.add(profile.cacheEntryId);
      }
      final latest = await _loadState(previous.hostPlatform);
      if (entries.isEmpty || latest == null || !latest.hasSession ||
          latest.accountId != state.accountId || latest.installId != state.installId ||
          latest.sessionToken != state.sessionToken) return;
      await _managedProfileCache.rebindInputs(
        platform: previous.hostPlatform.name,
        previousBinding: previous.binding(state.accountId, state.installId),
        currentBinding: current.binding(state.accountId, state.installId),
        entryIds: entries, expectedGeneration: generation,
      );
    } on Object {
      // An unavailable cache cannot delay the preference upgrade or gain authority.
    }
  }

  @override
  Future<void> cacheResolvedManagedProfile(
    ManagedProfileCacheInputs inputs,
    ManagedProfilePayload payload, {
    Future<void>? cancelled,
    bool candidateOnly = false,
    bool rememberManifest = true,
  }) async {
    const superseded = BootstrapFailure('Подготовка подключения отменена.',
      code: 'managed_profile_superseded', statusCode: 409, operation: 'managed_profile');
    final primary = _resolvedProfileCache[payload];
    if (primary == null) throw superseded;
    final requests = _ManagedProfileRequests(cancelled);
    requests.requireActive();
    final file = await _stateFile(inputs.hostPlatform);
    await _withAppFirstStateFileLock(file, () async {
      final current = await _loadStateFromFile(inputs.hostPlatform, file);
      requests.requireActive();
      if (current == null || !current.hasSession) throw superseded;
      final generation = _managedProfileCache.generation(inputs.hostPlatform.name);
      final binding = inputs.binding(current.accountId, current.installId);

      ({String revision, DateTime verifiedAt, Map<String, Object?> payload}) download(ManagedProfilePayload material) {
        final record = _resolvedProfileCache[material];
        if (record == null || current.accountId != record.state.accountId ||
            current.installId != record.state.installId || current.sessionToken != record.state.sessionToken ||
            binding != record.binding || generation != record.generation) throw superseded;
        final manifest = record.manifest;
        final response = manifest.response;
        return (revision: manifest.profileRevision, verifiedAt: manifest.verifiedAt, payload: <String, Object?>{
          'cache_entry_id': material.cacheEntryId,
          'revision': manifest.profileRevision,
          'protocol': material.source?.protocol,
          'config_payload': material.configPayload,
          'resolved_node_code': material.resolvedNodeCode,
          'tcp_fallback_from_revision': material.tcpFallbackFromRevision,
          'smart_connect': material.smartConnect == null ? null : response['smart_connect'],
          if (response.containsKey('transport_catalog')) 'transport_catalog': response['transport_catalog'],
          if (material.youtubeBoostOutbounds.isNotEmpty) 'youtube_boost_material': response['youtube_boost_material'],
          if (material.materialCandidateRef.isNotEmpty) 'material_candidate_ref': material.materialCandidateRef,
          'runtime_features': record.runtimeFeatures.map((feature) => feature.wireName).toList(),
          'core_release': record.coreRelease,
          'warp_policy': response['warp_policy'] ?? _readMap(response['client_policy'])['warp_policy'],
          'access': response['access'], 'free_caps': response['free_caps'],
        });
      }

      final selected = download(payload);
      final bundledCandidates = <({String revision, DateTime verifiedAt, Map<String, Object?> payload})>[];
      final bundled = payload.candidateMaterials;
      if (!candidateOnly && bundled.isNotEmpty) {
        final catalog = payload.transportCatalog!;
        final eligible = catalog.candidates.where((candidate) =>
            bundled.containsKey(candidate.candidateRef) &&
            usesSelectedWhitelistProfile(candidate, inputs.preferredCandidateRef));
        final alternatives = inputs.whitelist.isNotEmpty
            ? eligible.where((candidate) => candidate.candidateRef != payload.materialCandidate!.candidateRef)
            : inputs.reserves(payload.materialCandidate!, eligible, catalog);
        for (final candidate in alternatives) {
          bundledCandidates.add(download(bundled[candidate.candidateRef]!));
        }
      }

      if (!candidateOnly && rememberManifest && !inputs.temporary) {
        await _persistStateToFile(hostPlatform: inputs.hostPlatform, file: file, state: current.copyWith(
          profileRevision: selected.revision,
          managedManifestPath: primary.manifest.managedManifestPath,
        ));
      }
      requests.requireActive();
      await _managedProfileCache.saveDownloaded(
        platform: inputs.hostPlatform.name,
        deviceCredentialVersion: _readInt(_readMap(primary.manifest.response['provisioning'])['device_credential_version']),
        binding: inputs.storageBinding(current.accountId, current.installId),
        whitelist: inputs.cacheSlot,
        revision: selected.revision, verifiedAt: selected.verifiedAt,
        expectedGeneration: generation,
        candidateOnly: candidateOnly,
        isCurrent: () => !requests.isCancelled,
        payload: selected.payload,
        bundledCandidates: bundledCandidates,
      );
      requests.requireActive();
      if (_managedProfileCache.generation(inputs.hostPlatform.name) != generation) throw superseded;
    });
  }

  @override
  Future<void> refreshCachedManagedProfile(
    ManagedProfileCacheInputs inputs, {
    Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease,
    Future<void>? cancelled,
    String selectedCandidateRef = '',
    bool alternativesOnly = false,
  }) async {
    final state = await _loadState(inputs.hostPlatform);
    if (state == null || !state.hasSession) return;
    final generation = _managedProfileCache.generation(inputs.hostPlatform.name);
    final requests = _ManagedProfileRequests(cancelled);
    Future<ManagedProfilePayload> resolve(String candidateRef, {bool includeReserves = false}) => resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      selectedApps: inputs.selectedApps, preferredNodeCode: inputs.preferredNodeCode,
      preferredVariantId: inputs.preferredVariantId,
      preferredCountryCode: inputs.preferredCountryCode,
      preferredCandidateRef: inputs.preferredCandidateRef,
      runtimeFeatures: runtimeFeatures, coreRelease: coreRelease,
      selectCandidate: false, selectedCandidateRef: candidateRef, cacheResult: false,
      includeCandidateReserves: includeReserves,
      timeout: requestTimeout, cancelled: cancelled,
    );
    Future<void> requireCurrent() async {
      requests.requireActive();
      final current = await _loadState(inputs.hostPlatform);
      requests.requireActive();
      if (current == null || current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken ||
          _managedProfileCache.generation(inputs.hostPlatform.name) != generation) {
        throw const BootstrapFailure('Подготовка подключения отменена.',
          code: 'managed_profile_superseded', statusCode: 409, operation: 'managed_profile');
      }
    }
    final pinnedCandidate = pinnedCandidatePreference(inputs.preferredCandidateRef);
    var currentCandidateRef = pinnedCandidate.isNotEmpty ? pinnedCandidate : selectedCandidateRef;
    if (alternativesOnly) {
      final cached = await loadCachedManagedProfile(inputs, preferProven: true,
          selectedCandidateRef: selectedCandidateRef, runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
      await requireCurrent();
      currentCandidateRef = cached?.materialCandidate?.candidateRef ?? '';
      if (currentCandidateRef.isEmpty) return;
    }
    // An exact refresh discovers credentials acknowledged after initial device
    // provisioning, without choosing another profile or claiming a new proof.
    final selected = await resolve(currentCandidateRef, includeReserves: alternativesOnly &&
        inputs.hostPlatform == HostPlatform.windows && pinnedCandidate.isEmpty);
    await requireCurrent();
    await cacheResolvedManagedProfile(inputs, selected, cancelled: cancelled);
    final catalog = selected.transportCatalog;
    if (catalog == null) return;
    if (pinnedCandidate.isNotEmpty && inputs.manualRoute(catalog) == null) return;
    final bundled = selected.candidateMaterials;
    final alternatives = inputs.reserves(selected.materialCandidate!,
        catalog.candidates.where((candidate) => bundled.isEmpty || bundled.containsKey(candidate.candidateRef)),
        catalog);
    final refs = <String>{};
    for (final (index, candidate) in alternatives.indexed) {
      // The extra network-family reserve must not add an exact-profile request.
      if (index == 2 && candidate.network != selected.materialCandidate!.network &&
          alternatives.take(2).every((alternate) => alternate.network == selected.materialCandidate!.network) &&
          !bundled.containsKey(candidate.candidateRef)) continue;
      refs.add(candidate.candidateRef);
    }
    if (refs.isEmpty) return;
    final fresh = await _managedProfileCache.readProfiles(platform: inputs.hostPlatform.name,
        binding: inputs.storageBinding(state.accountId, state.installId), whitelist: inputs.cacheSlot,
        selectedCandidateRefs: refs, requireFresh: true);
    await requireCurrent();
    Future<ManagedProfilePayload> resolveCurrent(String ref) async {
      await requireCurrent();
      final material = await resolve(ref);
      await requireCurrent();
      return material;
    }
    for (final ref in refs.where((ref) => !fresh.containsKey(ref))) {
      try {
        final alternate = bundled[ref] ?? await resolveCurrent(ref);
        await cacheResolvedManagedProfile(inputs, alternate, cancelled: cancelled, candidateOnly: true);
      } on BootstrapFailure catch (error) {
        if (error.statusCode == 401 || error.statusCode == 403 || error.code == 'managed_profile_superseded') rethrow;
        // A missing alternative never changes the healthy selected profile.
      } on TimeoutException {
        // This finite refresh is best effort; the next existing refresh can retry.
      }
    }
  }

  Future<void> prefetchWhitelistProfiles(ManagedProfileCacheInputs inputs, TransportCandidateCatalog catalog, {
    required Set<RuntimeTransportFeature> runtimeFeatures,
    required String? coreRelease,
    required Future<void> cancelled,
  }) async {
    final groups = <String, Set<String>>{};
    for (final candidate in catalog.candidates.where((candidate) => candidate.usesWhitelistTransport)) {
      groups.putIfAbsent(candidate.profileRef, () => {}).add(candidate.candidateRef);
    }
    if (groups.isEmpty) return;
    final state = await _loadState(inputs.hostPlatform);
    if (state == null || !state.hasSession) return;
    final requests = _ManagedProfileRequests(cancelled);
    final pairedProfiles = catalog.candidates.where((candidate) => pairedRoomProviders.contains(candidate.transport))
        .map((candidate) => candidate.profileRef).toSet();
    await Future.wait(groups.entries.map((group) async {
      final selection = inputs.forWhitelist(group.key);
      final existing = await _managedProfileCache.readProfiles(platform: selection.hostPlatform.name,
          binding: selection.storageBinding(state.accountId, state.installId), whitelist: group.key,
          selectedCandidateRefs: group.value);
      if (existing.length == group.value.length && existing.values.every((entry) {
        // Fetch a bounded grant immediately when upgrading from a legacy cache.
        if (pairedProfiles.contains(group.key) && !_readMap(entry['access']).containsKey('room_expires_at')) return false;
        final catalogData = _readMap(entry['transport_catalog']);
        final verifiedAt = DateTime.tryParse(_readText(entry['cache_verified_at']));
        return catalogData['revision'] == catalog.revision && verifiedAt != null &&
            DateTime.now().toUtc().difference(verifiedAt) < ManagedProfileCache.refreshInterval;
      })) return;
      try {
        requests.requireActive();
        final payload = await resolveManagedProfile(hostPlatform: selection.hostPlatform,
            routeMode: selection.routeMode, selectedApps: selection.selectedApps,
            preferredCandidateRef: selection.preferredCandidateRef, runtimeFeatures: runtimeFeatures,
            coreRelease: coreRelease, selectCandidate: false, cacheResult: false, whitelistPrefetch: true,
            timeout: requestTimeout, cancelled: cancelled);
        if (payload.materialCandidate?.profileRef != group.key) return;
        await cacheResolvedManagedProfile(selection, payload, cancelled: cancelled, rememberManifest: false);
      } on Object {
        // Each route can be unavailable independently. Retain its last authorized download.
      }
    }));
  }

  Future<List<TransportCandidate>> loadCachedWhitelistCandidates(ManagedProfileCacheInputs inputs, {
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) async => (await loadCachedWhitelistProfiles(inputs,
      runtimeFeatures: runtimeFeatures, coreRelease: coreRelease))
      .values.map((payload) => payload.materialCandidate!).toList(growable: false);

  Future<Map<String, ManagedProfilePayload>> loadCachedWhitelistProfiles(ManagedProfileCacheInputs inputs, {
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) async {
    final groups = await Future.wait(whitelistProfiles.map((profile) async {
      final selection = inputs.forWhitelist(profile);
      final cached = await loadCachedManagedProfile(selection,
          runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
      final catalog = cached?.transportCatalog;
      if (catalog == null) {
        if (inputs.whitelist != profile) return const <String, ManagedProfilePayload>{};
        final legacy = await loadCachedManagedProfile(inputs,
            runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
        final candidate = legacy?.materialCandidate;
        return {if (candidate != null) candidate.candidateRef: legacy!};
      }
      final candidates = catalog.candidates.where((candidate) =>
          usesSelectedWhitelistProfile(candidate, selection.preferredCandidateRef));
      return loadCachedManagedCandidateProfiles(selection,
          candidateRefs: candidates.map((candidate) => candidate.candidateRef).toSet(),
          runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
    }));
    return {for (final group in groups) ...group};
  }

  @override
  Future<ManagedProfileOfflineState> classifyManagedProfileFailure(
    ManagedProfileCacheInputs inputs, {
    bool? networkAvailable,
    bool? captivePortal,
  }) async {
    if (networkAvailable == false) return ManagedProfileOfflineState.noNetwork;
    if (captivePortal == true) return ManagedProfileOfflineState.captivePortal;
    final state = await _loadState(inputs.hostPlatform);
    if (state != null && state.hasSession) {
      final cached = await _managedProfileCache.readResult(
        platform: inputs.hostPlatform.name,
        binding: inputs.storageBinding(state.accountId, state.installId),
        whitelist: inputs.cacheSlot,
      );
      if (cached.accessEnded) return ManagedProfileOfflineState.accessEnded;
    }
    return ManagedProfileOfflineState.apiUnavailable;
  }

  @override
  Future<void> markManagedProfileProven(
    ManagedProfileCacheInputs inputs,
    String entryId, {
    String? networkSelectionKey,
    String? offlineNetworkSelectionKey,
  }) async {
    try {
      final state = await _loadState(inputs.hostPlatform);
      if (state == null || !state.hasSession || entryId.isEmpty) return;
      await _managedProfileCache.markProven(
        platform: inputs.hostPlatform.name,
        binding: inputs.storageBinding(state.accountId, state.installId),
        whitelist: inputs.cacheSlot,
        entryId: entryId,
        networkSelectionKey: networkSelectionKey,
        offlineNetworkSelectionKey: offlineNetworkSelectionKey,
      );
    } on Object {
      // A cache write cannot change the state of an already proven tunnel.
    }
  }

  ManagedProfilePayload buildLocalSmartAccessBase({required HostPlatform hostPlatform}) {
    if (!const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('catalog_host_unsupported');
    }
    const mode = RouteMode.selectiveServices;
    final outbounds = <Map<String, dynamic>>[{'type': 'direct', 'tag': 'direct'}];
    final dns = hostPlatform == HostPlatform.android
        ? _buildAndroidDnsBlock(baseDns: const {}, outbounds: outbounds,
            directTag: 'direct', finalOutboundTag: 'direct', routeMode: mode,
            clientRuleSetCatalog: _ClientRuleSetCatalog.empty)
        : _buildDnsBlock(baseDns: const {}, outbounds: outbounds,
            directTag: 'direct', finalOutboundTag: 'direct', hostPlatform: hostPlatform,
            routeMode: mode, selectedApps: const [], clientRuleSetCatalog: _ClientRuleSetCatalog.empty);
    dns['servers'] = _readListOfMaps(dns['servers'])
        .where((server) => _readText(server['tag']) != 'dns-remote').toList();
    dns['final'] = 'dns-direct';
    final route = hostPlatform == HostPlatform.android
        ? _buildAndroidRouteBlock(baseRoute: const {}, directTag: 'direct',
            legacyDnsOutboundTags: const {}, finalOutboundTag: 'direct', routeMode: mode,
            clientRuleSetCatalog: _ClientRuleSetCatalog.empty)
        : _buildRouteBlock(baseRoute: const {}, directTag: 'direct', dnsOutboundTag: null,
            finalOutboundTag: 'direct', hostPlatform: hostPlatform, routeMode: mode,
            selectedApps: const [], clientRuleSetCatalog: _ClientRuleSetCatalog.empty);
    return ManagedProfilePayload(profileName: 'pokrov-smart-dns',
      disableMemoryLimit: hostPlatform == HostPlatform.windows,
      configPayload: jsonEncode({
        'log': _buildLogBlock(null), 'dns': dns,
        'inbounds': _buildInbounds(hostPlatform: hostPlatform, routeMode: mode,
            selectedApps: const [], supportContext: const {}),
        'outbounds': outbounds, 'route': route,
      }), materializedForRuntime: true, routeMode: mode, quickSettingsEligible: false);
  }

  @override
  Future<ManagedProfilePayload> resolveManagedProfile({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    List<String> selectedApps = const <String>[],
    String preferredNodeCode = '',
    String preferredVariantId = 'direct',
    String preferredCountryCode = '',
    String preferredCandidateRef = '',
    Set<String> excludedNodeCodes = const <String>{},
    String tcpFallbackFromRevision = '',
    Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease,
    bool selectCandidate = true,
    bool autoProbe = false,
    void Function(Map<String, int>)? onFirstConnect,
    void Function(bool)? onAccessWaiting,
    String selectedCandidateRef = '',
    bool cacheResult = true,
    bool waitForVpnNode = false,
    bool whitelistPrefetch = false,
    Duration? timeout,
    Future<void>? cancelled,
    bool includeCandidateReserves = false,
  }) async {
    final requests = _ManagedProfileRequests(cancelled, whitelistPrefetch: whitelistPrefetch);
    var cacheGeneration = _managedProfileCache.generation(hostPlatform.name);
    if (routeMode == RouteMode.selectiveServices &&
        (!_routingCatalogStore.available ||
          (hostPlatform != HostPlatform.android && hostPlatform != HostPlatform.windows))) {
      throw const BootstrapFailure('Режим выбранных сервисов пока недоступен.',
        code: 'catalog_selective_unavailable', operation: 'routing_catalog');
    }
    final normalizedSelectedApps = _normalizeSelectedAppIdentifiers(
      selectedApps,
    );
    final normalizedExcludedNodeCodes = excludedNodeCodes
        .map((code) => code.trim().toLowerCase())
        .where((code) => code.isNotEmpty)
        .take(8)
        .toSet();
    if ((routeMode == RouteMode.selectedApps ||
            routeMode == RouteMode.excludedApps) &&
        (normalizedSelectedApps.isEmpty ||
            (hostPlatform == HostPlatform.windows &&
                _selectedWindowsProcessNames(
                        hostPlatform, normalizedSelectedApps)
                    .isEmpty))) {
      throw const BootstrapFailure(
        'Выбери хотя бы одно приложение в Настройках → «Что идёт через POKROV».',
      );
    }
    final preparationClock = Stopwatch()..start();
    final initialState = whitelistPrefetch ? await _loadState(hostPlatform)
        : await _loadOrCreateState(hostPlatform, timeout: timeout);
    if (initialState == null || whitelistPrefetch && !initialState.hasSession) {
      throw const BootstrapFailure('Подготовка подключения отменена.',
        code: 'managed_profile_superseded', statusCode: 409, operation: 'managed_profile');
    }
    var state = initialState;
    requests.requireActive();
    final client = requests.attach(_createHttpClient(hostPlatform));
    var timedOut = false;
    final preparationExpired = Completer<void>();
    var accessPreparing = false;
    String? currentOperation;
    String? deadlineOperation;
    Map<String, Object>? deadlinePreparation;
    var preparationStage = 'session';
    int? preparationHttpStatus;
    Map<String, Object> preparation() => {
      'stage': preparationStage, 'elapsed_ms': preparationClock.elapsedMilliseconds,
      if (preparationHttpStatus != null) 'http_status': preparationHttpStatus!,
    };
    void progress(String stage, int? status) {
      preparationStage = stage;
      if (status != null) preparationHttpStatus = status;
    }
    Future<void> waitForRetry(Duration delay) {
      requests.requireActive();
      if (timedOut) throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation);
      return requests.wait(Future.any<void>([
        _delayScheduler(delay),
        preparationExpired.future.then<void>((_) =>
            throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation)),
      ]));
    }
    void expireProfile() {
      if (!timedOut) {
        deadlineOperation = currentOperation;
        deadlinePreparation = preparation();
      }
      timedOut = true;
      if (!preparationExpired.isCompleted) preparationExpired.complete();
      client.close(force: true);
    }
    var timer = timeout == null ? null : Timer(timeout - preparationClock.elapsed, expireProfile);

    void activationPending() {
      requests.requireActive();
      if (timedOut) throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation);
      onAccessWaiting?.call(true);
      if (timeout != null) {
        timer?.cancel();
        timer = Timer(timeout, expireProfile);
      }
    }

    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        requests.requireActive();
        accessPreparing = false;
        Duration? lastPoolOutage;
        while (!state.hasSession) {
          requests.requireActive();
          currentOperation = null;
          try {
            state = await requests.wait(Future.any([
              _startTrial(state: state, hostPlatform: hostPlatform, client: client),
              preparationExpired.future.then<_StoredBootstrapState>((_) =>
                  throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation)),
            ]));
          } on BootstrapFailure catch (failure) {
            final startUnavailable = failure.operation == 'POST /api/client/session/start-trial' &&
                failure.statusCode == HttpStatus.serviceUnavailable &&
                const {'database_writer_unavailable', 'api_pool_unavailable'}.contains(failure.code);
            // Readiness probes can disconnect while a new writer takes over.
            // Only a confirmed outage extends the initial activation wait.
            if (startUnavailable || failure.code == 'api_pool_unavailable') {
              lastPoolOutage = preparationClock.elapsed;
            }
            final discoveryUnavailable = failure.operationalCode == 'API-002' &&
                state.refreshToken.isEmpty && lastPoolOutage != null &&
                preparationClock.elapsed - lastPoolOutage < const Duration(minutes: 1) &&
                (failure.code == 'api_pool_unavailable' ||
                    const {'origin_socket', 'origin_http', 'origin_timeout'}.contains(failure.apiFailureKind));
            if (onAccessWaiting == null || !(startUnavailable || discoveryUnavailable)) rethrow;
            activationPending();
            await waitForRetry(const Duration(seconds: 2));
            final current = await requests.wait(_loadState(hostPlatform));
            if (current == null || current.installId != state.installId || current.accountId != state.accountId ||
                current.hasSession || current.expectsSecureSessionToken || current.refreshToken.isNotEmpty) {
              throw const BootstrapFailure('Сессия изменилась. Повтори вход.', code: 'session_changed');
            }
            continue;
          }
          onAccessWaiting?.call(false);
          // Node confirms a new key after the trial request returns. Give the
          // profile its normal deadline from that point, not from trial start.
          if (timeout != null) {
            timer?.cancel();
            timer = Timer(timeout, expireProfile);
          }
        }

        try {
          requests.requireActive();
          // The catalog refresh already synchronized routing for these inputs.
          if (!whitelistPrefetch) {
            currentOperation = 'route_policy';
            progress('route_policy', null);
            await _syncRoutePolicy(
              state: state,
              hostPlatform: hostPlatform,
              routeMode: routeMode,
              client: client,
              onProgress: (_, status) => progress('route_policy', status),
            );
          }
          requests.requireActive();
          currentOperation = 'managed_fetch';
          preparationHttpStatus = null;
          var manifest = await _fetchManagedManifest(
            onFirstConnect: onFirstConnect,
            autoProbe: autoProbe && !selectCandidate && !cacheResult && !whitelistPrefetch &&
                preferredCandidateRef.isEmpty && selectedCandidateRef.isEmpty && preferredNodeCode.isEmpty &&
                preferredCountryCode.isEmpty && tcpFallbackFromRevision.isEmpty && preferredVariantId == 'direct',
            runtimeFeatures: runtimeFeatures,
            coreRelease: coreRelease,
            selectedCandidateRef: selectedCandidateRef,
            manualWhitelistProfile: whitelistProfile(preferredCandidateRef),
            waitForVpnNode: waitForVpnNode,
            includeReserves: includeCandidateReserves || preferredCandidateRef.isNotEmpty &&
                preferredCandidateRef == selectedCandidateRef &&
                (whitelistProfile(preferredCandidateRef).isEmpty || relayHost(preferredCandidateRef).isNotEmpty ||
                    runtimeFeatures.contains(RuntimeTransportFeature.youtubeFailover)),
            tcpFallbackFromRevision: tcpFallbackFromRevision,
            state: state,
            hostPlatform: hostPlatform,
            routeMode: routeMode,
            selectedApps: normalizedSelectedApps,
            preferredNodeCode: preferredNodeCode,
            preferredVariantId: preferredVariantId,
            preferredCountryCode: preferredCountryCode,
            client: client,
            profileTimeout: timeout,
            waitForRetry: waitForRetry,
            onAccessPreparing: () => accessPreparing = true,
            onActivationPending: onAccessWaiting == null ? null : activationPending,
            onProgress: progress,
            onMaterialize: () {
              if (accessPreparing) onAccessWaiting?.call(false);
              currentOperation = 'materialize';
              progress('materialize', null);
            },
          );
          currentOperation = null;
          accessPreparing = false;
          requests.requireActive();
          if (selectCandidate && manifest.payload.candidateMaterials.isEmpty &&
              selectedCandidateRef.isEmpty && preferredNodeCode.trim().isEmpty && preferredCountryCode.isEmpty &&
              manifest.payload.smartConnect != null) {
            final deadline = DateTime.now().add(smartConnectTelemetryDeadline);
            final smartConnect = manifest.payload.smartConnect;
            final resolution =
                await _smartConnectResolver._resolveSmartConnectNode(
              smartConnect: manifest.payload.smartConnect,
              state: state,
              hostPlatform: hostPlatform,
              deadline: deadline,
              excludedNodeCodes: normalizedExcludedNodeCodes,
              requests: requests,
            );
            requests.requireActive();
            final selectedNodeCode = resolution.selectedNodeCode;
            if (normalizedExcludedNodeCodes.isNotEmpty &&
                selectedNodeCode.isEmpty) {
              throw const BootstrapFailure(
                'Не удалось найти доступную автоматическую локацию.',
                apiFailureKind: 'profile_auto_empty',
              );
            }
            if (selectedNodeCode.isNotEmpty) {
              final catalog = manifest.payload.transportCatalog;
              if (catalog != null) {
                final candidate = catalog.selected.nodeCode == selectedNodeCode
                    ? catalog.selected
                    : catalog.candidates.firstWhere((item) => item.nodeCode == selectedNodeCode);
                if (candidate.candidateRef != catalog.selectedCandidateRef) {
                  var waitingForManifest = true;
                  accessPreparing = false;
                  try {
                    currentOperation = 'managed_fetch';
                    manifest = await _fetchManagedManifest(
                      runtimeFeatures: runtimeFeatures, coreRelease: coreRelease,
                      selectedCandidateRef: candidate.candidateRef,
                      manualWhitelistProfile: whitelistProfile(preferredCandidateRef),
                      tcpFallbackFromRevision: tcpFallbackFromRevision,
                      state: state, hostPlatform: hostPlatform, routeMode: routeMode,
                      selectedApps: normalizedSelectedApps, preferredNodeCode: selectedNodeCode,
                      preferredVariantId: 'direct', client: client,
                      waitForRetry: waitForRetry,
                      onAccessPreparing: () {
                        if (waitingForManifest) accessPreparing = true;
                      },
                      onMaterialize: () {
                        if (waitingForManifest) currentOperation = 'materialize';
                      },
                    ).timeout(_smartConnectProfileRefreshTimeout);
                    accessPreparing = false;
                  } on Object catch (error) {
                    if (error is! TimeoutException &&
                        (error is! BootstrapFailure || !error.isUnavailableManagedCandidate)) {
                      rethrow;
                    }
                    requests.requireActive();
                    if (normalizedExcludedNodeCodes.isNotEmpty) rethrow;
                    // The first catalog profile is already authorized and usable.
                  } finally {
                    waitingForManifest = false;
                    currentOperation = null;
                    if (!timedOut) accessPreparing = false;
                  }
                }
              } else {
                try {
                  manifest = _promoteSelectedSmartConnectNode(
                    manifest: manifest,
                    selectedNodeCode: selectedNodeCode,
                  );
                } on Object {
                  requests.requireActive();
                  var waitingForManifest = true;
                  accessPreparing = false;
                  try {
                    currentOperation = 'managed_fetch';
                    manifest = await _fetchManagedManifest(
                      manualWhitelistProfile: whitelistProfile(preferredCandidateRef),
                      tcpFallbackFromRevision: tcpFallbackFromRevision,
                      state: state,
                      hostPlatform: hostPlatform,
                      routeMode: routeMode,
                      selectedApps: normalizedSelectedApps,
                      preferredNodeCode: selectedNodeCode,
                      preferredVariantId: 'direct',
                      client: client,
                      waitForRetry: waitForRetry,
                      onAccessPreparing: () {
                        if (waitingForManifest) accessPreparing = true;
                      },
                      onMaterialize: () {
                        if (waitingForManifest) currentOperation = 'materialize';
                      },
                    ).timeout(_smartConnectProfileRefreshTimeout);
                    accessPreparing = false;
                  } on Object {
                    requests.requireActive();
                    if (normalizedExcludedNodeCodes.isNotEmpty) {
                      rethrow;
                    }
                    // The preliminary managed profile is already authorized and
                    // usable. A bounded Smart Connect refresh must not turn a
                    // transient selection/refetch failure into a dead-end.
                  } finally {
                    waitingForManifest = false;
                    currentOperation = null;
                    if (!timedOut) accessPreparing = false;
                  }
                }
              }
            }
            if (smartConnect != null && resolution.samplePayload.isNotEmpty) {
              requests.requireActive();
              unawaited(
                _smartConnectResolver._uploadSmartConnectLatencySamples(
                  state: state,
                  hostPlatform: hostPlatform,
                  smartConnect: smartConnect,
                  selectedNodeCode: selectedNodeCode,
                  selection: resolution.selection,
                  samplePayload: resolution.samplePayload,
                  requests: requests,
                ),
              );
            }
          }
          if (timedOut) throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation);
          requests.requireActive();
          currentOperation = 'state_read';
          progress('state_read', null);
          final currentState = await _loadState(hostPlatform);
          currentOperation = null;
          requests.requireActive();
          if (currentState == null || !currentState.hasSession ||
              currentState.accountId != state.accountId || currentState.installId != state.installId ||
              currentState.sessionToken != state.sessionToken ||
              _managedProfileCache.generation(hostPlatform.name) != cacheGeneration) {
            throw const BootstrapFailure('Подготовка подключения отменена.',
              code: 'managed_profile_superseded', statusCode: 409, operation: 'managed_profile');
          }
          final inputs = ManagedProfileCacheInputs(
            hostPlatform: hostPlatform, routeMode: routeMode,
            selectedApps: normalizedSelectedApps,
            preferredNodeCode: preferredNodeCode,
            preferredVariantId: preferredVariantId,
            preferredCountryCode: preferredCountryCode,
            preferredCandidateRef: preferredCandidateRef,
          );
          _rememberResolvedProfiles(inputs, state, manifest, cacheGeneration, runtimeFeatures, coreRelease);
          if (cacheResult) {
            try {
              await cacheResolvedManagedProfile(inputs, manifest.payload, cancelled: cancelled);
            } on BootstrapFailure catch (error) {
              if (error.code == 'managed_profile_superseded') rethrow;
            } on Object {
              // Keep online connect available if protected cache storage fails.
            }
          }
          requests.requireActive();
          return manifest.payload;
        } on BootstrapFailure catch (error) {
          requests.requireActive();
          if (error.statusCode == HttpStatus.forbidden) {
            final current = await _loadState(hostPlatform);
            requests.requireActive();
            if (current == null || current.accountId != state.accountId || current.installId != state.installId ||
                current.sessionToken != state.sessionToken ||
                _managedProfileCache.generation(hostPlatform.name) != cacheGeneration) {
              throw const BootstrapFailure('Подготовка подключения отменена.',
                code: 'managed_profile_superseded', statusCode: 409, operation: 'managed_profile');
            }
            try {
              await _managedProfileCache.clear(hostPlatform.name);
            } on Object {
              // The explicit denial still propagates; no offline fall-through.
            }
          }
          requests.requireActive();
          if (whitelistPrefetch) rethrow;
          if (attempt == 0 && error.statusCode == HttpStatus.unauthorized) {
            if (timedOut) throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation);
            if (state.refreshToken.isNotEmpty && timeout != null && timeout < requestTimeout) {
              // The session retry needs its normal online budget while the
              // existing authorized offline profile remains available.
              timer?.cancel();
              timer = Timer(requestTimeout, expireProfile);
            }
            currentOperation = null;
            state = await requests.wait(Future.any([
              _startTrial(
                state: state,
                hostPlatform: hostPlatform,
                client: client,
              ),
              preparationExpired.future.then<_StoredBootstrapState>((_) =>
                  throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation)),
            ]));
            cacheGeneration = _managedProfileCache.generation(hostPlatform.name);
            continue;
          }
          if (error.statusCode == HttpStatus.unauthorized) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure(
        'POKROV не смог завершить подготовку устройства.',
      );
    } on Object catch (error) {
      requests.requireActive();
      if (timedOut && !(error is BootstrapFailure &&
          (error.statusCode == 401 || error.statusCode == 403 || error.code == 'managed_profile_superseded'))) {
        if (accessPreparing) {
          throw const BootstrapFailure(
            'Доступ ещё готовится. Нажми «Подключить», чтобы повторить попытку.',
            code: 'access_preparing', operationalCode: 'API-011',
            operation: 'managed_profile',
          );
        }
        throw ManagedProfileTimeout(deadlineOperation, preparation: deadlinePreparation);
      }
      if (error is BootstrapFailure) {
        throw BootstrapFailure(error.message, statusCode: error.statusCode,
          operation: error.operation, code: error.code, operationalCode: error.operationalCode,
          requestId: error.requestId, sessionRejected: error.sessionRejected,
          apiFailureKind: error.apiFailureKind, observedHttpStatus: error.observedHttpStatus,
          osErrorCode: error.osErrorCode, preparation: preparation());
      }
      rethrow;
    } finally {
      timer?.cancel();
      onAccessWaiting?.call(false);
      preparationClock.stop();
      requests.close(client);
    }
  }

  Future<AppFirstRedeemResult> redeemCode({
    required HostPlatform hostPlatform,
    required String code,
  }) async {
    final trimmedCode = code.trim();
    if (trimmedCode.isEmpty) {
      throw const BootstrapFailure('Activation code is required.');
    }

    var state = await _loadOrCreateState(hostPlatform);
    final client = _createHttpClient(hostPlatform);
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          final response = await _requestJson(
            method: 'POST',
            path: '/api/redeem',
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
            body: <String, Object?>{
              'code': trimmedCode,
            },
          );
          return AppFirstRedeemResult(
            ok: response['ok'] == true,
            kind: _readText(response['kind']),
            codePreview: _readText(response['code_preview']),
            result: _readMap(response['result']),
          );
        } on BootstrapFailure catch (error) {
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure('POKROV could not redeem this code.');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> requestEmailLoginCode({
    required HostPlatform hostPlatform,
    required String email,
  }) async {
    final client = _createHttpClient(hostPlatform);
    try {
      await _requestJson(
        method: 'POST', path: '/api/auth/email/otp/start',
        hostPlatform: hostPlatform, client: client,
        body: <String, Object?>{'email': email.trim()},
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<DevicePairingClaimResult> recoverEmailSession({
    required HostPlatform hostPlatform,
    required String email,
    required String code,
  }) async {
    final file = await _stateFile(hostPlatform);
    final state = await _withAppFirstStateFileLock(file,
        () => _loadStateFromFile(hostPlatform, file, allowMissingSession: true));
    if (state == null || state.installId.trim().isEmpty) {
      throw const BootstrapFailure(
        'Данные этого устройства не найдены. Напиши в поддержку.',
      );
    }
    final client = _createHttpClient(hostPlatform);
    var recoveredInstallId = state.installId;
    try {
      // Email OTP is fresh account proof. An old bearer/refresh is not needed.
      Map<String, dynamic>? response;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          response = await _requestJson(
            method: 'POST', path: '/api/auth/email/otp/finish',
            hostPlatform: hostPlatform, client: client,
            body: <String, Object?>{
              'email': email.trim(), 'code': code.trim(),
              'install_id': recoveredInstallId,
              'device_name': await _deviceName(hostPlatform),
              'platform': hostPlatform.name,
              'os_version': _trim(Platform.operatingSystemVersion, 64),
              'app_version': pokrovClientVersion,
              'locale': _trim(Platform.localeName, 32),
              'time_zone': _trim(DateTime.now().timeZoneName, 64),
            },
          );
          break;
        } on BootstrapFailure catch (error) {
          if (attempt != 0 || error.statusCode != HttpStatus.conflict ||
              error.code != 'device_identity_conflict') rethrow;
          // The server rolled back OTP consumption for another account's
          // install. Give the proven account its own device identity.
          recoveredInstallId = _generateInstallId(hostPlatform);
        }
      }
      final session = _readMap(response!['session']);
      final pair = _sessionPairFromResponse(response);
      final accountId = _readText(session['canonical_account_id'] ?? session['account_id']);
      if (pair == null || pair.refreshToken.isEmpty || accountId.isEmpty ||
          session['scope'] != 'client') {
        throw const BootstrapFailure('Не удалось подтвердить вход на этом устройстве.');
      }
      return await _withAppFirstStateFileLock(file, () async {
        final current = await _loadStateFromFile(hostPlatform, file, allowMissingSession: true);
        if (current == null || current.installId != state.installId ||
            current.accountId != state.accountId ||
            current.sessionToken != state.sessionToken ||
            current.refreshToken != state.refreshToken ||
            current.expectsSecureSessionToken != state.expectsSecureSessionToken) {
          throw const BootstrapFailure('Сессия изменилась. Повтори вход.', code: 'session_changed');
        }
        final nextState = current.copyWith(
          installId: recoveredInstallId,
          sessionToken: pair.accessToken, refreshToken: pair.refreshToken,
          accountId: accountId, expectsSecureSessionToken: true,
          managedManifestPath: _defaultManagedManifestPath, profileRevision: '',
        );
        // Keep metadata and the previous secret until the replacement is saved.
        await _sessionSecretStore.writeSessionPair(
          hostPlatform: hostPlatform, installId: recoveredInstallId, pair: pair);
        try {
          await _stateFileWriter(file, jsonEncode(nextState.toJson()));
        } on Object {
          if (recoveredInstallId != current.installId) {
            await _sessionSecretStore.deleteSessionToken(
              hostPlatform: hostPlatform, installId: recoveredInstallId);
          } else if (current.hasSession) {
            await _sessionSecretStore.writeSessionPair(hostPlatform: hostPlatform,
              installId: current.installId, pair: AppFirstSessionCredentials(
                accessToken: current.sessionToken, refreshToken: current.refreshToken));
          } else {
            await _sessionSecretStore.deleteSessionToken(
              hostPlatform: hostPlatform, installId: current.installId);
          }
          rethrow;
        }
        await _forgetDeviceKey(hostPlatform, current);
        if (current.installId != recoveredInstallId) {
          try {
            await _sessionSecretStore.deleteSessionToken(
              hostPlatform: hostPlatform, installId: current.installId);
          } on Object {
            // The new account is durable; obsolete-secret cleanup is separate.
          }
        }
        if (current.installId != nextState.installId || current.accountId != nextState.accountId) {
          try {
            await _managedProfileCache.clear(hostPlatform.name);
          } on Object {
            // Cached entries remain bound to the previous account/install.
          }
        }
        _rememberRuntimeStatsBinding(hostPlatform, nextState);
        _notifyTransportSelectionSessionWrite(file, nextState);
        return DevicePairingClaimResult(ok: true, accountId: accountId,
          installId: nextState.installId,
          existingDevice: recoveredInstallId == state.installId);
      });
    } finally {
      client.close(force: true);
    }
  }

  Future<DevicePairingClaimResult> claimDevicePairingCode({
    required HostPlatform hostPlatform,
    required String code,
  }) async {
    final normalized = code.trim().toUpperCase().replaceAll(
      RegExp(r'[^A-Z0-9]'),
      '',
    );
    if (normalized.length != 8) {
      throw const BootstrapFailure(
        'Код входа должен содержать восемь символов.',
      );
    }

    final file = await _stateFile(hostPlatform);
    // The one-time code supplies fresh account proof even if the old secure
    // pair is missing. Keep the saved identity for the guarded replacement.
    var state = await _withAppFirstStateFileLock(file,
        () => _loadStateFromFile(hostPlatform, file, allowMissingSession: true)) ??
        await _loadOrCreateState(hostPlatform);
    // A different account still gets a fresh install. For the current account,
    // the server can confirm the bound device without replacing its session.
    final pairedInstallId = _generateInstallId(hostPlatform);
    final client = _createHttpClient(hostPlatform);
    try {
      Map<String, dynamic>? response;
      var requestAccountId = state.accountId;
      for (var attempt = 0; attempt < 2; attempt += 1) {
        final proof = _sessionAccountProof(state);
        requestAccountId = proof.accountId;
        try {
          response = await _requestJson(
            method: 'POST',
            path: '/api/client/device-pairing/claim',
            client: client,
            bearerToken: proof.legacySession ? '' : state.sessionToken,
            hostPlatform: hostPlatform,
            body: <String, Object?>{
              'code': normalized,
              'install_id': pairedInstallId,
              'device_name': await _deviceName(hostPlatform),
              'platform': hostPlatform.name,
              'os_version': _trim(Platform.operatingSystemVersion, 64),
              'app_version': pokrovClientVersion,
              'locale': _trim(Platform.localeName, 32),
              'time_zone': _trim(DateTime.now().timeZoneName, 64),
            },
          );
          break;
        } on BootstrapFailure catch (error) {
          if (attempt != 0 ||
              error.statusCode != HttpStatus.unauthorized ||
              !state.hasSession ||
              state.refreshToken.isEmpty)
            rethrow;
          _requireSamePairingSession(state, await _loadState(hostPlatform));
          state = await _refreshSession(
            state: state,
            hostPlatform: hostPlatform,
          );
        }
      }
      return await _acceptPairingReceipt(
        hostPlatform: hostPlatform, file: file, state: state,
        requestAccountId: requestAccountId, pairedInstallId: pairedInstallId, receipt: response!,
      );
    } finally {
      client.close(force: true);
    }
  }

  void _requireSamePairingSession(_StoredBootstrapState state, _StoredBootstrapState? current) {
    if (current?.installId != state.installId ||
        current?.accountId != state.accountId ||
        current?.sessionToken != state.sessionToken ||
        current?.refreshToken != state.refreshToken) {
      throw const BootstrapFailure(
        'Сессия изменилась. Открой ссылку ещё раз.',
        code: 'pairing_session_changed',
      );
    }
  }

  Future<DevicePairingClaimResult> _acceptPairingReceipt({
    required HostPlatform hostPlatform,
    required File file,
    required _StoredBootstrapState state,
    required String requestAccountId,
    required String pairedInstallId,
    required Map<String, dynamic> receipt,
  }) async {
    return await _withAppFirstStateFileLock(file, () async {
      final current = await _loadStateFromFile(hostPlatform, file, allowMissingSession: true);
      _requireSamePairingSession(state, current);
      if (receipt['existing_device'] == true) {
        if (receipt['ok'] != true ||
            !state.hasSession ||
            state.accountId.isEmpty ||
            _readText(receipt['canonical_account_id']) != requestAccountId ||
            _readText(receipt['install_id']) != state.installId) {
          throw const BootstrapFailure(
            'POKROV не подтвердил текущее устройство.',
          );
        }
        return DevicePairingClaimResult(
          ok: true,
          accountId: requestAccountId,
          installId: state.installId,
          existingDevice: true,
        );
      }
      final session = _readMap(receipt['session']);
      final pair = _sessionPairFromResponse(receipt);
      final accountId = _readText(
        receipt['canonical_account_id'] ?? session['account_id'],
      );
      if (pair == null || accountId.isEmpty) {
        throw const BootstrapFailure(
          'POKROV не получил подтверждённую сессию устройства.',
        );
      }

      final nextState = current!.copyWith(
        installId: pairedInstallId,
        sessionToken: pair.accessToken,
        refreshToken: pair.refreshToken,
        accountId: accountId,
        managedManifestPath: _defaultManagedManifestPath,
        profileRevision: '',
        expectsSecureSessionToken: true,
      );
      await _persistStateToFile(
        hostPlatform: hostPlatform,
        file: file,
        state: nextState,
      );
      try {
        await _managedProfileCache.clear(hostPlatform.name);
      } on Object {
        // The fresh install cannot load the previous account's cache.
      }
      await _forgetDeviceKey(hostPlatform, state);
      if (state.installId != pairedInstallId) {
        // Retain the previous pair until the replacement metadata is durable.
        // A failed write must leave the previous account usable.
        try {
          await _sessionSecretStore.deleteSessionToken(
            hostPlatform: hostPlatform,
            installId: state.installId,
          );
        } on Object {
          // The replacement is already authoritative. Obsolete-pair cleanup
          // cannot turn a completed account switch into a reported failure.
        }
      }
      return DevicePairingClaimResult(
        ok: receipt['ok'] != false,
        accountId: accountId,
        installId: pairedInstallId,
      );
    });
  }
  Future<CabinetHandoff> createCabinetHandoff({
    required HostPlatform hostPlatform,
    String targetPath = '/',
  }) async {
    final target = Uri.tryParse(targetPath.trim().isEmpty ? '/' : targetPath);
    if (target == null || target.hasScheme || target.hasAuthority ||
        !target.path.startsWith('/') || target.hasQuery) {
      throw const BootstrapFailure('Не удалось определить страницу кабинета.');
    }
    final response = await _requestClientJsonWithSession(
      method: 'POST',
      path: '/api/client/cabinet-token',
      hostPlatform: hostPlatform,
      allowInitialTrial: false,
      body: <String, Object?>{
        'target_path': target.toString(),
      },
    );
    final token = _readText(response['token']);
    final handoffUrl = target.replace(
      scheme: 'https', host: 'app.pokrov.space',
      queryParameters: {'handoff_token': token},
    );
    if (token.isEmpty || Uri.tryParse(_readText(response['handoff_url'])) != handoffUrl) {
      throw const BootstrapFailure(
        'Не удалось подтвердить ссылку на кабинет.',
      );
    }
    return CabinetHandoff(
      token: token,
      handoffUrl: handoffUrl,
      expiresIn: Duration(
        seconds: max(0, _readInt(response['expires_in'])),
      ),
      targetPath: _readText(response['target_path']).isEmpty
          ? '/'
          : _readText(response['target_path']),
      scope: _readText(response['scope']),
    );
  }

  @override
  Future<WarpControlStatus> fetchWarpStatus({
    required HostPlatform hostPlatform,
    Future<void>? cancelled,
  }) async {
    final requests = _ManagedProfileRequests(cancelled);
    final response = await _requestWarpJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'GET',
      path: '/api/client/warp/status',
      requests: requests,
    );
    requests.requireActive();
    final status = WarpControlStatus.tryParse(response);
    await _saveWarpConsentCache(hostPlatform, status);
    requests.requireActive();
    return status;
  }

  @override
  Future<WarpControlStatus> setWarpConsent({
    required HostPlatform hostPlatform,
    required bool enabled,
    String reasonCode = '',
  }) async {
    final response = await _requestWarpJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: enabled ? '/api/client/warp/consent' : '/api/client/warp/revoke',
      body: enabled
          ? <String, Object?>{
              'consent': true,
              if (reasonCode.trim().isNotEmpty)
                'reason_code': reasonCode.trim(),
            }
          : <String, Object?>{
              if (reasonCode.trim().isNotEmpty)
                'reason_code': reasonCode.trim(),
            },
    );
    final status = WarpControlStatus.tryParse(response);
    await _saveWarpConsentCache(hostPlatform, status);
    return status;
  }

  @override
  Future<WarpControlStatus> requestWarpRotation({
    required HostPlatform hostPlatform,
    String reasonCode = 'user_requested',
  }) async {
    final response = await _requestWarpJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/warp/rotate',
      body: <String, Object?>{
        'reason_code':
            reasonCode.trim().isEmpty ? 'user_requested' : reasonCode.trim(),
      },
    );
    final status = WarpControlStatus.tryParse(response);
    await _saveWarpConsentCache(hostPlatform, status);
    return status;
  }

  @override
  Future<WarpControlStatus> reportWarpRuntimeEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    String state = '',
    String reasonCode = '',
    String message = '',
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final safeMessage = _sanitizeWarpRuntimeMessage(message);
    final response = await _requestWarpJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/warp/events',
      body: <String, Object?>{
        'event_name': _safeWarpToken(eventName, fallback: 'runtime_event'),
        if (state.trim().isNotEmpty)
          'state': _safeWarpToken(state, fallback: 'fallback'),
        if (reasonCode.trim().isNotEmpty)
          'reason_code': _safeWarpToken(
            reasonCode,
            fallback: 'runtime_event',
          ),
        if (safeMessage.isNotEmpty) 'message': safeMessage,
        'meta': _sanitizeWarpRuntimeMeta(meta),
      },
    );
    final status = WarpControlStatus.tryParse(response);
    await _saveWarpConsentCache(hostPlatform, status);
    return status;
  }

  @override
  Future<bool> reportRuntimeStats({
    required HostPlatform hostPlatform,
    required String runtimePhase,
    required bool? connected,
    String errorCode = '',
    String failureKind = '',
    String? failureOperation,
    int? failureHttpStatus,
    PortalFailureReason? failureReason,
    String? failureRequestId,
    String selectedNodeCode = '',
    String routeMode = '',
    int? durationMs,
    int? attemptNumber,
    bool? retryable,
    String networkClass = '',
    String carrierMccMnc = '',
    String carrierName = '',
    String candidateTransport = '',
    String candidateRef = '',
    String candidateVariant = '',
    String accessNetworkAsn = '',
    List<Map<String, Object?>> candidateProbes = const [],
    RuntimeSnapshot? connectivitySnapshot,
    RuntimeEgressProbeObservation? egressProbeObservation,
    void Function(RuntimeStatsDeliveryReceipt)? onDeliveryReceipt,
  }) async {
    final occurredAt = DateTime.now().toUtc();
    final binding = _runtimeStatsBindings[hostPlatform];
    final revision = connectionDiagnostics._preferenceRevision;
    if (!await connectionDiagnostics.enabled(hostPlatform) ||
        revision != connectionDiagnostics._preferenceRevision) {
      // The first cold caller must still restore the offline invitation guard.
      if (_invitationReceiver != null && binding == null) await _loadState(hostPlatform);
      return false;
    }
    final phase = runtimePhase.trim().toLowerCase();
    final catalogErrorCode = errorCode.trim().toUpperCase();
    final safeErrorCode = KnownOperationalErrorCodes.contains(catalogErrorCode)
        ? catalogErrorCode : errorCode.trim().toLowerCase();
    final safeFailureKind = (failureKind.trim().isEmpty
            ? connectivitySnapshot?.lastFailureKind ?? ''
            : failureKind)
        .trim()
        .toLowerCase();
    final safeFailureHttpStatus = OperationalAttributePolicy.prepareFailureAttributes(
      httpStatus: failureHttpStatus)['http_status'];
    final safeNodeCode = selectedNodeCode.trim().toLowerCase();
    final safeRouteMode = routeMode.trim().toLowerCase();
    final safeNetworkClass = networkClass.trim().toLowerCase();
    final safeCarrierMccMnc = carrierMccMnc.trim();
    final safeCarrierName = carrierName.trim();
    final safeCandidateTransport = candidateTransport.trim().toLowerCase();
    final safeCandidateRef = candidateRef.trim().toLowerCase();
    final safeCandidateVariant = candidateVariant.trim().toLowerCase();
    final safeAccessNetworkAsn = accessNetworkAsn.trim().toUpperCase();
    final safeCandidateProbes = <Map<String, Object?>>[];
    Map<String, Object?>? latestDetailedProbe;
    for (final probe in candidateProbes.take(16)) {
      final ref = probe['candidate_ref'];
      final transport = probe['candidate_transport'];
      final variant = probe['candidate_variant'];
      final stage = probe['stage'];
      final probeStage = probe['probe_stage'];
      final outcome = probe['connected'];
      final failure = probe['failure_kind'];
      final duration = probe['duration_ms'];
      if (ref is! String || transport is! String || stage != 'probe' || outcome is! bool ||
          duration is! int || !RegExp(r'^[a-z0-9][a-z0-9_.:-]{0,127}$').hasMatch(ref) ||
          !_attemptTransports.contains(transport)) continue;
      if (!outcome && (failure is! String ||
          !RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(failure))) continue;
      final safeProbe = <String, Object?>{
        'candidate_ref': ref,
        'candidate_transport': transport,
        if (variant is String && variant != 'direct' &&
            normalizeClientLocationVariantId(variant) == variant)
          'candidate_variant': variant,
        'stage': stage,
        if (RuntimeCandidateProbeResult.probeStages.contains(probeStage))
          'probe_stage': probeStage,
        'connected': outcome,
        'duration_ms': duration.clamp(0, 3600000),
        if (!outcome)
          'failure_kind': failure,
      };
      final nativeDetail = !outcome ? RuntimeCandidateProbeResult.probeErrorFromWire(probe['probe_error']) : null;
      final detail = nativeDetail == null ? null : (Map<String, Object>.from(nativeDetail)..remove('awg'));
      if (transport == 'awg31' && nativeDetail?['awg'] != null) {
        // Keep the small current-device snapshot even if a later fallback wins.
        safeProbe['awg'] = nativeDetail!['awg'];
      }
      if (detail != null) {
        // Keep every candidate outcome and the last failure's detail inside
        // the existing 8 KiB D8 record budget. Local events retain each detail.
        latestDetailedProbe?.remove('probe_error');
        safeProbe['probe_error'] = detail;
        latestDetailedProbe = safeProbe;
      }
      final preparation = !outcome
          ? OperationalAttributePolicy.managedProfilePreparation(probe['preparation'])
          : null;
      if (preparation != null) safeProbe['preparation'] = preparation;
      safeCandidateProbes.add(safeProbe);
    }
    final reportProbes = safeCandidateProbes.isNotEmpty &&
        (phase == 'running' || phase == 'failed' ||
            (phase == 'runtime_observed' && connected == true));
    final probeAttempt = jsonEncode([hostPlatform.name, binding?.accountId, binding?.installId, attemptNumber]);
    if (connected != null && _runtimeProbeAttempt != probeAttempt) {
      _runtimeProbeAttempt = probeAttempt;
      _runtimeProbeReports.clear();
    }
    final reportSequence = ++_runtimeReportSequence;
    final newProbes = <Map<String, Object?>>[];
    final newProbeSignatures = <String>[];
    final relatedPackets = <String, bool>{};
    if (reportProbes) {
      for (final probe in safeCandidateProbes) {
        final signature = jsonEncode(probe);
        final previous = _runtimeProbeReports[signature];
        if (previous == null) {
          newProbes.add(probe);
          newProbeSignatures.add(signature);
        } else {
          relatedPackets[previous.packetKey] = previous.accepted;
        }
      }
    }
    final deviceModel = phase == 'app_opened'
        ? await _deviceModel(hostPlatform) : null;
    final egressObservation = phase == 'failed' && safeFailureKind.startsWith('core_egress_') &&
        egressProbeObservation != null ? egressProbeObservation
        : connectivitySnapshot?.lastFailureKind == safeFailureKind
            ? connectivitySnapshot?.egressProbeObservation : null;
    final body = <String, Object?>{
        'runtime_phase': phase.length <= 32 ? phase : phase.substring(0, 32),
        if (connected != null) 'connected': connected,
        'client_application': 'pokrov',
        'platform': hostPlatform.name,
        if (pokrovClientVersion.isNotEmpty) 'app_version': pokrovClientVersion,
        'build_number': pokrovClientBuildNumber,
        if (deviceModel != null) 'device_model': deviceModel,
        'report_run_id': _runtimeReportRunId,
        'report_sequence': reportSequence,
        'occurred_at': occurredAt.toIso8601String(),
        if (connected != null) 'connectivity': runtimeConnectivityReport(connectivitySnapshot),
        if (egressObservation case final observation?)
          'egress_probe': _egressObservationJson(observation),
        if (KnownOperationalErrorCodes.contains(safeErrorCode) ||
            RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(safeErrorCode))
          'error_code': safeErrorCode,
        if (RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(safeFailureKind) ||
            connectionClosedGuardCodes.contains(safeFailureKind) ||
            managedProfileFailureKinds.contains(safeFailureKind))
          'failure_kind': safeFailureKind,
        if (connectionFailureOperations.contains(failureOperation)) 'failure_operation': failureOperation,
        if (phase == 'failed' && safeFailureHttpStatus != null) 'failure_http_status': safeFailureHttpStatus,
        if (phase == 'failed' && failureReason != null) 'failure_reason': failureReason.wireValue,
        if (phase == 'failed' && PortalCorrelationScope.isValid(failureRequestId))
          'failure_request_id': failureRequestId,
        if (RegExp(r'^[a-z0-9_.-]{1,32}$').hasMatch(safeNodeCode))
          'selected_node_code': safeNodeCode,
        if (RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(safeRouteMode))
          'route_mode': safeRouteMode,
        if (durationMs != null) 'duration_ms': durationMs.clamp(0, 3600000),
        if (attemptNumber != null)
          'attempt_number': attemptNumber.clamp(1, 2147483647),
        if (retryable != null) 'retryable': retryable,
        if (const {'cellular', 'wifi', 'ethernet', 'other'}.contains(safeNetworkClass))
          'network_class': safeNetworkClass,
        if (safeNetworkClass == 'cellular' && RegExp(r'^\d{5,6}$').hasMatch(safeCarrierMccMnc))
          'carrier_mcc_mnc': safeCarrierMccMnc,
        if (safeNetworkClass == 'cellular' && safeCarrierName.isNotEmpty &&
            safeCarrierName.length <= 80 &&
            !RegExp(r'[\x00-\x1f\x7f]').hasMatch(safeCarrierName))
          'carrier_name': safeCarrierName,
        if (_attemptTransports.contains(safeCandidateTransport))
          'candidate_transport': safeCandidateTransport,
        if (RegExp(r'^[a-z0-9][a-z0-9_.:-]{0,127}$').hasMatch(safeCandidateRef))
          'candidate_ref': safeCandidateRef,
        if (safeCandidateVariant != 'direct' &&
            RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(safeCandidateVariant))
          'candidate_variant': safeCandidateVariant,
        if (RegExp(r'^AS[0-9]{1,10}$').hasMatch(safeAccessNetworkAsn))
          'access_network_asn': safeAccessNetworkAsn,
        if (newProbes.isNotEmpty)
          'candidate_probes': newProbes,
      };
    // Freeze before asynchronous state reads; a later account cannot own this event.
    final record = binding == null ? null : _RuntimeStatsRecord(binding, jsonEncode(body));
    if (record != null) {
      for (final signature in newProbeSignatures) {
        _runtimeProbeReports[signature] = (packetKey: record.key, accepted: false);
      }
    }
    _StoredBootstrapState? state;
    var stored = false;
    bool? enqueued;
    bool? currentAcknowledged;
    var currentRequestObserved = false;
    int? httpStatus;
    String? deliveryFailureKind;
    try {
      try {
        state = await _loadState(hostPlatform);
        if (revision != connectionDiagnostics._preferenceRevision) return false;
        if (record != null && binding!.matches(state)) {
          stored = await _runtimeStatsOutbox.enqueue(hostPlatform, record);
          enqueued = stored;
        }
      } finally {
        if (!stored && record != null) {
          for (final signature in newProbeSignatures) {
            if (_runtimeProbeReports[signature]?.packetKey == record.key) {
              _runtimeProbeReports.remove(signature);
            }
          }
        }
      }
      if (connected != null && state?.hasSession == true && !invitationNetworkDeferred &&
          const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) &&
          const {'app_opened', 'connect_requested', 'running', 'failed'}.contains(phase)) {
        unawaited(_reportAutomaticNetworkContext(phase, hostPlatform, loadedState: state));
      }
      final accepted = await _runtimeStatsOutbox.flush(hostPlatform,
          priorityPacketKey: stored ? record!.key : null,
          onCurrentPacketResult: (status, failureKind) {
            currentRequestObserved = true;
            if (status != null) httpStatus = status;
            deliveryFailureKind = failureKind;
          });
      if (stored) {
        currentAcknowledged = accepted.contains(record!.key)
            ? true : currentRequestObserved ? false : null;
      }
      for (final entry in _runtimeProbeReports.entries.toList()) {
        if (accepted.contains(entry.value.packetKey)) {
          _runtimeProbeReports[entry.key] = (packetKey: entry.value.packetKey, accepted: true);
        }
      }
      final acknowledged = stored && accepted.contains(record!.key) &&
          relatedPackets.entries.every((entry) => entry.value || accepted.contains(entry.key));
      if (acknowledged) {
        for (final probe in safeCandidateProbes) {
          _runtimeProbeReports.remove(jsonEncode(probe));
        }
      }
      return acknowledged;
    } on BootstrapFailure catch (error) {
      if (error.sessionRejected || error.code == 'device_recovery_required') return false;
      rethrow;
    } finally {
      onDeliveryReceipt?.call(RuntimeStatsDeliveryReceipt(
        appVersion: pokrovClientVersion, buildNumber: pokrovClientBuildNumber,
        reportRunId: _runtimeReportRunId,
        runtimePhase: phase, reportSequence: reportSequence,
        attemptNumber: body['attempt_number'] as int?, enqueued: enqueued,
        acknowledged: currentAcknowledged, httpStatus: httpStatus,
        failureKind: deliveryFailureKind, capturedAt: DateTime.now().toUtc(),
      ));
    }
  }

  Future<void> refreshNetworkContext({required HostPlatform hostPlatform}) =>
      _reportAutomaticNetworkContext('runtime_observed', hostPlatform);

  Future<void> _reportAutomaticNetworkContext(String phase, HostPlatform hostPlatform,
      {_StoredBootstrapState? loadedState}) async {
    if (_networkContextInFlight || invitationNetworkDeferred) return;
    _networkContextInFlight = true;
    try {
      final revision = connectionDiagnostics._preferenceRevision;
      if (!await connectionDiagnostics.enabled(hostPlatform)) return;
      final state = loadedState ?? await _loadState(hostPlatform);
      if (state == null || !state.hasSession || state.accountId.isEmpty) return;
      final now = DateTime.now();
      // Read only the expiry hint from the existing signed session envelope.
      // This cannot authorize anything; the server still verifies the token.
      // Analytics never refreshes credentials or retries an expired session.
      try {
        final parts = state.sessionToken.split('.');
        if (parts.length != 2) return;
        final claims = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts.first))));
        if (claims is! Map || claims['exp'] is! int ||
            (claims['exp'] as int) <= now.millisecondsSinceEpoch ~/ 1000 + 6) return;
      } on FormatException {
        return;
      }
      if (loadedState != null) {
        final current = await _loadState(hostPlatform);
        if (current == null || current.accountId != state.accountId ||
            current.installId != state.installId ||
            current.sessionToken != state.sessionToken ||
            current.refreshToken != state.refreshToken) return;
      }
      if (_lastNetworkContextAccount == state.accountId && _lastNetworkContextAt != null &&
          now.difference(_lastNetworkContextAt!) < const Duration(hours: 1)) return;
      if (revision != connectionDiagnostics._preferenceRevision) return;
      _lastNetworkContextAccount = state.accountId;
      _lastNetworkContextAt = now;
      final result = await _appFirstRuntimeEngineChannel.invokeMapMethod<String, dynamic>(
        'runtimeEngine.observeNetworkContext', <String, Object?>{
          'apiBaseUrl': apiBaseUrl, 'sessionToken': state.sessionToken,
          'appVersion': pokrovClientVersion, 'profileRevision': state.profileRevision,
          'runtimePhase': phase,
          'reportRunId': _runtimeReportRunId,
        },
      ).timeout(const Duration(seconds: 6), onTimeout: () => {'status': 'unavailable', 'network_class': 'unknown'});
      // An ACK confirms delivery, not an ASN/region readback. A failed bound
      // request remains unknown; never infer the physical network from VPN egress.
      if (revision != connectionDiagnostics._preferenceRevision) return;
      if (result?['status'] == 'skipped') _lastNetworkContextAt = null;
      if (result?['status'] == 'unavailable') {
        final network = _readText(result?['network_class']);
        await _runtimeStatsOutbox.enqueue(hostPlatform, _RuntimeStatsRecord(
          _RuntimeStatsBinding(state.accountId, state.installId), jsonEncode({
            'runtime_phase': 'network_observed',
            'client_application': 'pokrov', 'platform': hostPlatform.name,
            'app_version': pokrovClientVersion, 'build_number': pokrovClientBuildNumber,
            'report_run_id': _runtimeReportRunId, 'report_sequence': ++_runtimeReportSequence,
            'occurred_at': now.toUtc().toIso8601String(),
            'network_observation': {'source_network': 'unknown', 'outcome': 'unavailable',
              'network_class': const {'cellular', 'wifi', 'ethernet', 'other'}.contains(network) ? network : 'unknown'},
          }),
        ));
      }
    } on Object {
      // Automatic diagnostics cannot block connect or trigger session renewal.
    } finally {
      _networkContextInFlight = false;
    }
  }

  @override
  Future<void> reportFirstSessionEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    required String stage,
    required String result,
    String errorCode = '',
    bool? retryable,
  }) async {
    if (!await connectionDiagnostics.enabled(hostPlatform)) return;
    const allowedEvents = <String>{
      'app_first_open',
      'acquisition_handoff_received',
      'acquisition_handoff_failed',
      'trial_start_selected',
      'existing_access_selected',
      'vpn_permission_explainer_shown',
      'vpn_permission_result',
      'first_home_seen',
      'connect_requested',
      'first_verified_connect',
    };
    const allowedResults = <String>{
      'shown',
      'received',
      'selected',
      'started',
      'seen',
      'success',
      'failure',
      'dismissed',
    };
    final safeEvent = eventName.trim().toLowerCase();
    final safeStage = stage.trim().toLowerCase();
    final safeResult = result.trim().toLowerCase();
    final safeErrorCode = errorCode.trim().toLowerCase();
    if (!allowedEvents.contains(safeEvent) ||
        !RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(safeStage) ||
        !allowedResults.contains(safeResult) ||
        (safeErrorCode.isNotEmpty &&
            !RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(safeErrorCode))) {
      return;
    }
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/events',
      body: <String, Object?>{
        'event_name': safeEvent,
        'source': 'app',
        'platform': hostPlatform.name,
        'app_version': pokrovClientVersion,
        'surface': 'first_session',
        'subsystem': 'onboarding',
        'stage': safeStage,
        'result': safeResult,
        if (safeErrorCode.isNotEmpty) 'error_category': 'first_session',
        if (safeErrorCode.isNotEmpty) 'error_code': safeErrorCode,
        if (retryable != null) 'retryable': retryable,
      },
    );
  }

  @override
  Future<void> reportPromoEvent({
    required HostPlatform hostPlatform,
    required String eventName,
    required AppFirstPromoSlot slot,
  }) async {
    const allowed = <String>{'impression', 'click', 'dismiss', 'expired'};
    final normalized = eventName.trim().toLowerCase();
    if (!allowed.contains(normalized) || slot.slotId.trim().isEmpty) {
      return;
    }
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/events',
      body: <String, Object?>{
        'event_name': 'promo_$normalized',
        'source': 'app',
        'meta': <String, Object?>{
          'slot_id': slot.slotId.trim().substring(
                0,
                min(120, slot.slotId.trim().length),
              ),
          'content_id': slot.contentId.trim().substring(
                0,
                min(120, slot.contentId.trim().length),
              ),
          'placement': slot.placement.trim().substring(
                0,
                min(64, slot.placement.trim().length),
              ),
          if (slot.hasCommercialLineage) ...<String, Object?>{
            'pilot_id': slot.pilotId.trim(),
            'pilot_revision': slot.pilotRevision.trim(),
            'pilot_contract_sha256': slot.pilotContractSha256.trim(),
            'commercial_revision': slot.commercialRevision.trim(),
            'campaign_id': slot.campaignId.trim(),
            'offer_id': slot.offerId.trim(),
            'creative_id': slot.creativeId.trim(),
            'variant': slot.variant.trim(),
            'assignment_id': slot.assignmentId.trim(),
            'impression_id': slot.impressionId.trim(),
            'click_id': slot.clickId.trim(),
          },
        },
      },
    );
  }

  @override
  Future<void> consumeAcquisitionHandoff({
    required HostPlatform hostPlatform,
    required String handle,
    required String purpose,
  }) async {
    final safeHandle = handle.trim();
    final safePurpose = purpose.trim().toLowerCase();
    if (!RegExp(r'^[A-Za-z0-9_-]{32,160}$').hasMatch(safeHandle) ||
        safePurpose != pokrovAcquisitionPurposeForHost(hostPlatform)) {
      throw const BootstrapFailure('POKROV continuation link is invalid.');
    }
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/acquisition/handoffs/consume',
      allowInitialTrial: false,
      body: <String, Object?>{'handle': safeHandle, 'purpose': safePurpose},
    );
  }

  @override
  Future<void> completeAccountOnboarding({
    required HostPlatform hostPlatform,
  }) async {
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/account/experience/onboarding',
      body: <String, Object?>{'status': 'completed'},
    );
  }

  @override
  Future<void> completeRoutingLesson({
    required HostPlatform hostPlatform,
  }) async {
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/events',
      body: const <String, Object?>{
        'event_name': 'routing_lesson_completed',
        'source': 'app',
        'meta': <String, Object?>{'surface': 'route_explainer'},
      },
    );
  }

  Future<Map<String, dynamic>> _requestWarpJsonWithSession({
    required HostPlatform hostPlatform,
    required String method,
    required String path,
    Map<String, Object?>? body,
    _ManagedProfileRequests? requests,
  }) async {
    final ownedRequests = requests ?? _ManagedProfileRequests(null);
    var state = await _loadOrCreateState(hostPlatform);
    ownedRequests.requireActive();
    final client = ownedRequests.attach(_createHttpClient(hostPlatform));
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        ownedRequests.requireActive();
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          ownedRequests.requireActive();
          final response = await _requestJson(
            method: method,
            path: path,
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
            body: body,
          );
          ownedRequests.requireActive();
          return response;
        } on BootstrapFailure catch (error) {
          if (ownedRequests.isCancelled &&
              (error.statusCode == HttpStatus.unauthorized || error.statusCode == HttpStatus.forbidden)) rethrow;
          ownedRequests.requireActive();
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure(
        'POKROV could not update extended protection.',
      );
    } finally {
      ownedRequests.close(client);
    }
  }

  @override
  Future<ClientLocationsCatalog> fetchLocationsCatalog({
    required HostPlatform hostPlatform,
    String query = '',
  }) async {
    final params = <String, String>{'platform': hostPlatform.name};
    final trimmedQuery = query.trim();
    if (trimmedQuery.isNotEmpty) {
      params['q'] = trimmedQuery;
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'GET',
      path: Uri(
        path: '/api/client/locations',
        queryParameters: params,
      ).toString(),
    );
    return ClientLocationsCatalog.fromJson(response);
  }

  @override
  bool get routingCatalogEnabled => _routingCatalogStore.enabled;

  @override
  Future<void> discardRoutingCatalog() => _routingCatalogStore.discardEnvelope();

  @override
  bool get transportManifestEnabled => _transportManifestStore?.enabled ?? false;

  @override
  Future<List<TransportEndpointHint>> shortlistTransportEndpoints({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required TransportEndpointShortlistQuery query,
    required RuntimeBootClockSnapshot budgetStartedAt, required Duration budget,
    required Future<void> cancelled,
  }) => _TransportProfileLoader(this).shortlist(hostPlatform: hostPlatform, selection: selection,
    query: query, budgetStartedAt: budgetStartedAt, budget: budget, cancelled: cancelled);

  @override
  Future<AuthenticatedTransportProfile> resolveTransportProfile({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required TransportProfileQuery query, required RuntimeBootClockSnapshot budgetStartedAt,
    required Duration budget, required Future<void> cancelled,
  }) => _TransportProfileLoader(this).resolve(hostPlatform: hostPlatform, selection: selection,
    query: query, budgetStartedAt: budgetStartedAt, budget: budget, cancelled: cancelled);

  @override
  Future<PreparedTransportProfile> prepareTransportProfile({
    required AuthenticatedTransportProfile resolved, required TransportRoutingIntent routingIntent,
    required RuntimeSnapshot runtime,
    required RuntimeBootClockSnapshot budgetStartedAt, required Duration budget,
    required bool Function() operationIsCurrent, required Future<void> cancelled,
  }) => _TransportProfilePreparation(this).prepare(resolved: resolved, routingIntent: routingIntent,
    runtime: runtime, budgetStartedAt: budgetStartedAt, budget: budget,
    operationIsCurrent: operationIsCurrent, cancelled: cancelled);

  @override
  Future<void> discardTransportManifest() async {
    final store = _transportManifestStore;
    if (store != null && store.enabled) await store.discardEnvelopes();
  }

  @override
  Future<TransportManifestSelection?> openTransportSelection({
    required HostPlatform hostPlatform, required RuntimeBootClockSnapshot operationStarted,
    required Duration operationBudget, required bool Function() operationIsCurrent,
    required Future<void> cancelled, bool cacheOnly = false,
  }) => _TransportManifestLoader(this).openSelection(hostPlatform: hostPlatform,
    operationStarted: operationStarted, operationBudget: operationBudget,
    operationIsCurrent: operationIsCurrent, cancelled: cancelled, cacheOnly: cacheOnly);

  @override
  Future<TransportManifestFetchResult?> enrollTransportManifest({
    required HostPlatform hostPlatform, required Duration remainingBudget,
    Future<void>? cancelled,
  }) => _TransportManifestLoader(this).fetch(hostPlatform: hostPlatform,
    remainingBudget: remainingBudget, cancelled: cancelled, enrollment: true);

  @override
  Future<TransportManifestFetchResult?> fetchTransportManifest({
    required HostPlatform hostPlatform, required Duration remainingBudget,
    bool cacheOnly = false, Future<void>? cancelled,
  }) => _TransportManifestLoader(this).fetch(hostPlatform: hostPlatform,
    remainingBudget: remainingBudget, cacheOnly: cacheOnly, cancelled: cancelled);

  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({
    required HostPlatform hostPlatform,
    bool cacheOnly = false,
    Future<void>? cancelled,
  }) {
    if (!_routingCatalogStore.enabled) return Future.value(null);
    if (!_routingCatalogStore.available) {
      return Future.error(const RoutingCatalogFailure('catalog_trust_unconfigured'));
    }
    if (cacheOnly) return _fetchRoutingCatalog(hostPlatform, cacheOnly: true, cancelled: cancelled);
    final existing = _routingCatalogFlights[hostPlatform];
    if (existing != null && !existing.abandoned.isCompleted) return existing.wait(cancelled);
    final flight = _RoutingCatalogFlight();
    // Register waiters before dispatch so an already-cancelled sole caller
    // can abandon the flight without starting its HTTP request.
    flight.result = Future<RoutingCatalogFetchResult?>(() {
      if (flight.abandoned.isCompleted) throw const _ManagedProfileCancelled();
      return _fetchRoutingCatalog(hostPlatform, cancelled: flight.abandoned.future);
    }).whenComplete(() {
      flight.finished = true;
      if (identical(_routingCatalogFlights[hostPlatform], flight)) {
        _routingCatalogFlights.remove(hostPlatform);
      }
    });
    _routingCatalogFlights[hostPlatform] = flight;
    return flight.wait(cancelled);
  }

  Future<RoutingCatalogFetchResult?> _fetchRoutingCatalog(HostPlatform platform, {
    bool cacheOnly = false,
    Future<void>? cancelled,
  }) async {
    final requests = _ManagedProfileRequests(cancelled);
    final generation = _routingCatalogStore.invalidationGeneration;
    final state = await _loadOrCreateState(platform);
    requests.requireActive();
    // A policy read must not create a trial/account or replace a denied session.
    if (!state.hasSession) {
      throw const BootstrapFailure('Для обновления правил нужен вход.',
        statusCode: HttpStatus.unauthorized);
    }
    Future<void> requireSameSession() async {
      final current = await _loadOrCreateState(platform);
      if (_routingCatalogStore.invalidationGeneration != generation) {
        throw const RoutingCatalogFailure('catalog_fetch_superseded');
      }
      if (current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken) {
        throw const RoutingCatalogFailure('catalog_session_changed');
      }
    }
    if (cacheOnly) {
      final rejected = _catalogVerificationFailure[platform];
      if (rejected != null) throw rejected;
      final cached = await _routingCatalogStore.read();
      await requireSameSession();
      requests.requireActive();
      if (cached == null) throw const RoutingCatalogFailure('catalog_cache_unavailable');
      return RoutingCatalogFetchResult(catalog: cached, usingCache: true);
    }
    final client = requests.attach(_createHttpClient(platform));
    try {
      final response = await _requestJson(
        method: 'GET', path: '/api/client/routing-catalog?smart_safe_local_dpi=1&social_local_dpi=1&full_local_dpi=1',
        hostPlatform: platform,
        client: client, bearerToken: state.sessionToken,
        maximumResponseBytes: routingCatalogMaximumBytes + 1024,
      );
      await requireSameSession();
      requests.requireActive();
      if (response.length != 2 || response['schema'] != 'routing-catalog-response-v1' ||
          !response.containsKey('envelope')) {
        throw const RoutingCatalogFailure('catalog_response_invalid');
      }
      late final VerifiedRoutingCatalog catalog;
      try {
        catalog = await _routingCatalogStore.accept(
          response['envelope'], expectedGeneration: generation,
        );
      } on RoutingCatalogFailure catch (error) {
        await requireSameSession();
        requests.requireActive();
        _catalogVerificationFailure[platform] = error;
        rethrow;
      }
      await requireSameSession();
      requests.requireActive();
      _catalogVerificationFailure.remove(platform);
      return RoutingCatalogFetchResult(catalog: catalog, usingCache: false);
    } on BootstrapFailure catch (error) {
      await requireSameSession();
      if (error.statusCode == HttpStatus.unauthorized ||
          error.statusCode == HttpStatus.forbidden ||
          error.code == 'routing_catalog_disabled') {
        // Known denial/disable wins over cache. Storage failure cannot turn it
        // into a cached success; retained monotonic floors are never deleted.
        try {
          await _routingCatalogStore.discardEnvelope();
        } on Object {
          // The store keeps its process-local suspension if persistence fails.
        }
        rethrow;
      }
      requests.requireActive();
      final transient = error.operationalCode == 'API-002' || const {
        HttpStatus.requestTimeout, HttpStatus.tooManyRequests, HttpStatus.badGateway,
        HttpStatus.serviceUnavailable, HttpStatus.gatewayTimeout,
      }.contains(error.statusCode);
      if (transient) {
        final cached = await _routingCatalogStore.read();
        await requireSameSession();
        requests.requireActive();
        if (cached != null) return RoutingCatalogFetchResult(catalog: cached, usingCache: true);
      }
      rethrow;
    } finally {
      requests.close(client);
    }
  }

  @override
  bool get smartAccessEnabled => _smartAccessPolicyStore.available && _routingCatalogStore.available;
  @override
  bool get smartAccessControlAvailable => _smartAccessPolicyStore.verifier.controlConfigured;

  bool get firstProviderQaConfigured => smartAccessControlAvailable && _routingCatalogStore.available;

  Future<VerifiedFirstProviderQaPermit> claimFirstProviderQa({
    required String admissionId, required String baseProfile, required VerifiedRoutingCatalog catalog,
    required HostPlatform hostPlatform,
    required String coreVersion, required String coreModuleSha256,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled,
  }) async {
    if (!firstProviderQaConfigured) throw const RoutingCatalogFailure('smart_access_qa_unconfigured');
    final state = await _loadState(hostPlatform);
    if (state == null || !state.hasSession) throw const BootstrapFailure('Для проверки нужен вход.', statusCode: HttpStatus.unauthorized);
    final policyGeneration = _smartAccessPolicyStore.generation;
    final catalogGeneration = _routingCatalogStore.invalidationGeneration;
    final elapsed = Stopwatch()..start();
    Future<void> requireCurrent() async {
      final current = await _loadState(hostPlatform);
      if (!operationIsCurrent() || elapsed.elapsed >= remainingBudget || current == null ||
          current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken || policyGeneration != _smartAccessPolicyStore.generation ||
          catalogGeneration != _routingCatalogStore.invalidationGeneration) {
        throw const RoutingCatalogFailure('smart_access_qa_superseded');
      }
    }
    final random = Random.secure();
    final request = <String, Object?>{
      'schema_version': 'pokrov-smart-access-first-provider-qa-claim-v1', 'admission_id': admissionId,
      'request_nonce': List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join(),
      'profile_sha256': await smartAccessProfileSha256(baseProfile), 'route_mode': 'selective',
      'client_release': '$pokrovClientVersion+$pokrovClientBuildNumber', 'core_version': coreVersion,
      'core_module_sha256': coreModuleSha256,
    };
    await requireCurrent();
    final client = _createHttpClient(hostPlatform);
    final timer = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'POST', path: '/api/client/smart-access/first-provider-qa/claim',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
        maximumResponseBytes: smartAccessLeaseMaximumBytes + 1024, allowRetries: false);
      await requireCurrent();
      if (response.length != 2 || response['schema'] != 'smart-access-first-provider-qa-response-v1') {
        throw const RoutingCatalogFailure('smart_access_qa_response_invalid');
      }
      Future<VerifiedFirstProviderQaPermit> verify(DateTime now) =>
          _smartAccessPolicyStore.verifier.verifyFirstProviderQa(response['envelope'],
            request: request, accountId: state.accountId, installId: state.installId,
            catalog: catalog, platform: hostPlatform.name, now: now);
      final observedNow = DateTime.now().toUtc();
      VerifiedFirstProviderQaPermit permit;
      try {
        permit = await verify(observedNow);
      } on RoutingCatalogFailure catch (error) {
        if (error.code != 'smart_access_qa_not_current') rethrow;
        // This error follows signature and subject checks. Wait only for a
        // sub-second issuer skew; keep every verifier and expiry check strict.
        final payload = (response['envelope'] as Map)['payload'] as Map;
        final issued = DateTime.parse(payload['issued_at'] as String).toUtc();
        final expires = DateTime.parse(payload['expires_at'] as String).toUtc();
        final ahead = issued.difference(observedNow);
        if (ahead <= Duration.zero || ahead > const Duration(seconds: 1) ||
            !expires.isAfter(issued) || expires.difference(issued) > const Duration(minutes: 10) ||
            issued.isBefore(catalog.issuedAt) || expires.isAfter(catalog.expiresAt)) rethrow;
        final micros = issued.difference(DateTime.now().toUtc()).inMicroseconds;
        final wait = Duration(milliseconds: micros > 0 ? (micros + 999) ~/ 1000 : 0);
        if (wait > const Duration(seconds: 1) || wait >= remainingBudget - elapsed.elapsed) rethrow;
        if (wait > Duration.zero) {
          await Future.any<void>([_delayScheduler(wait), cancelled.then<void>((_) =>
              throw const RoutingCatalogFailure('smart_access_qa_superseded'))]);
        }
        await requireCurrent();
        permit = await verify(DateTime.now().toUtc());
      }
      await requireCurrent();
      _firstProviderQaClaim = (permit: permit, state: state, hostPlatform: hostPlatform);
      return permit;
    } finally { finished = true; timer.cancel(); client.close(force: true); }
  }

  Future<({VerifiedSmartAccessControl control, String? runtimeCapability})> fetchFirstProviderQaControl({
    required VerifiedFirstProviderQaPermit permit, required String profileDigest,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled,
  }) async {
    final captured = _firstProviderQaClaim;
    if (captured == null || !identical(captured.permit, permit)) throw const RoutingCatalogFailure('smart_access_qa_superseded');
    final state = captured.state;
    final hostPlatform = captured.hostPlatform;
    final elapsed = Stopwatch()..start();
    Future<void> requireCurrent() async {
      final current = await _loadState(hostPlatform);
      if (!operationIsCurrent() || elapsed.elapsed >= remainingBudget || current == null ||
          current.accountId != state.accountId || current.installId != state.installId || current.sessionToken != state.sessionToken) {
        _firstProviderQaClaim = null;
        throw const RoutingCatalogFailure('smart_access_qa_superseded');
      }
    }
    await requireCurrent();
    final random = Random.secure();
    final request = <String, Object?>{'schema_version': 'pokrov-smart-access-first-provider-qa-control-v1',
      'permit_id': permit.permitId, 'request_nonce': List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join(),
      'profile_digest': profileDigest};
    final client = _createHttpClient(hostPlatform);
    final deadline = Completer<Map<String, dynamic>>();
    final timer = Timer(remainingBudget - elapsed.elapsed, () {
      // Closing an in-flight TLS handshake can surface a later SocketException.
      // Complete the operation with its actual cause before closing the handle.
      deadline.completeError(const BootstrapFailure('Сервис не ответил вовремя. Попробуй ещё раз.',
        operation: 'POST /api/client/smart-access/first-provider-qa/control',
        operationalCode: 'API-002', apiFailureKind: 'request_timeout'));
      client.close(force: true);
    });
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await Future.any([
        _requestJson(method: 'POST', path: '/api/client/smart-access/first-provider-qa/control',
          hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
          maximumResponseBytes: smartAccessControlMaximumBytes + 8192, allowRetries: false),
        deadline.future,
      ]);
      await requireCurrent();
      Future<({VerifiedSmartAccessControl control, String? runtimeCapability})> verify(DateTime now) =>
          _smartAccessPolicyStore.verifier.verifyFirstProviderQaControl(response,
            request: request, permit: permit, accountId: state.accountId, installId: state.installId, now: now);
      final observedNow = DateTime.now().toUtc();
      ({VerifiedSmartAccessControl control, String? runtimeCapability}) result;
      try {
        result = await verify(observedNow);
      } on RoutingCatalogFailure catch (error) {
        if (error.code != 'smart_access_control_not_current') rethrow;
        final payload = (response['envelope'] as Map)['payload'] as Map;
        final issued = DateTime.parse(payload['issued_at'] as String).toUtc();
        final expires = DateTime.parse(payload['expires_at'] as String).toUtc();
        final ahead = issued.difference(observedNow);
        if (ahead <= Duration.zero || ahead > const Duration(seconds: 1) ||
            !expires.isAfter(issued) || expires.difference(issued) > const Duration(seconds: 60)) rethrow;
        final micros = issued.difference(DateTime.now().toUtc()).inMicroseconds;
        final wait = Duration(milliseconds: micros > 0 ? (micros + 999) ~/ 1000 : 0);
        if (wait > const Duration(seconds: 1) || wait >= remainingBudget - elapsed.elapsed) rethrow;
        if (wait > Duration.zero) {
          await Future.any<void>([_delayScheduler(wait), cancelled.then<void>((_) =>
              throw const RoutingCatalogFailure('smart_access_qa_superseded'))]);
        }
        await requireCurrent();
        result = await verify(DateTime.now().toUtc());
      }
      await requireCurrent();
      return result;
    } finally { finished = true; timer.cancel(); client.close(force: true); }
  }

  String firstProviderQaRuntimeConfig(VerifiedFirstProviderQaPermit permit, String profileDigest, String capability) =>
      _smartAccessPolicyStore.verifier.firstProviderQaRuntimeConfig(permit: permit, profileDigest: profileDigest,
        capability: capability, apiBaseUrl: _activeApiBaseUrl ?? _apiBaseUrls.single, now: DateTime.now().toUtc());

  @override
  Future<String> requestSmartAccessRuntimeRenewal({required HostPlatform hostPlatform, required String profileDigest,
    required VerifiedSmartAccessLease grant, required VerifiedRoutingCatalog catalog,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled}) async {
    final elapsed = Stopwatch()..start();
    if (!smartAccessEnabled || !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    final catalogGeneration = _routingCatalogStore.invalidationGeneration;
    final policyGeneration = _smartAccessPolicyStore.generation;
    final state = await _loadOrCreateState(hostPlatform);
    if (!state.hasSession) throw const BootstrapFailure('Для Smart Access нужен вход.', statusCode: HttpStatus.unauthorized);
    Future<void> requireCurrent() async {
      final current = await _loadOrCreateState(hostPlatform);
      final now = DateTime.now().toUtc();
      if (elapsed.elapsed >= remainingBudget) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
      if (!operationIsCurrent() || catalogGeneration != _routingCatalogStore.invalidationGeneration ||
          policyGeneration != _smartAccessPolicyStore.generation || current.accountId != state.accountId ||
          current.installId != state.installId || current.sessionToken != state.sessionToken ||
          !grant.admitsNewFlows(now) || grant.lease['platform'] != hostPlatform.name ||
          grant.lease['catalog_sha256'] != catalog.payloadSha256 || now.isBefore(catalog.issuedAt) ||
          !now.isBefore(catalog.expiresAt)) throw const RoutingCatalogFailure('smart_access_fetch_superseded');
    }
    await requireCurrent();
    final random = Random.secure();
    final nonce = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final request = <String, Object?>{'schema_version': 'pokrov-smart-access-runtime-renewal-mint-v1',
      'request_nonce': nonce, 'profile_digest': profileDigest, 'platform': hostPlatform.name, 'grant': grant.envelope};
    final client = _createHttpClient(hostPlatform);
    final expiry = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'POST', path: '/api/client/smart-access/runtime-renewal-capability',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
        maximumResponseBytes: 8192, allowRetries: false);
      await requireCurrent();
      return _smartAccessPolicyStore.verifier.runtimeRenewalConfig(response, nonce: nonce, profileDigest: profileDigest,
        platform: hostPlatform.name, grant: grant, catalog: catalog, now: DateTime.now().toUtc());
    } finally { finished = true; expiry.cancel(); client.close(force: true); }
  }

  @override
  Future<RuntimePayloadProbeExchange> prepareTransportPayloadProbe({
    required HostPlatform hostPlatform, required TransportManifestSelection selection,
    required RuntimeBoundProbeRequest request, required bool Function() operationIsCurrent,
    required Future<void> cancelled,
  }) => _TransportPayloadPreparation(this).prepare(hostPlatform: hostPlatform, selection: selection,
      request: request, operationIsCurrent: operationIsCurrent, cancelled: cancelled);

  // This method never refreshes a session. The foreground session owner is
  // the only writer of rotating credentials.
  void _rememberResolvedProfiles(ManagedProfileCacheInputs inputs, _StoredBootstrapState state,
      _ManagedManifestEnvelope manifest, int cacheGeneration, Set<RuntimeTransportFeature> runtimeFeatures,
      String? coreRelease, {bool reboot = false}) {
    for (final material in {manifest.payload, ...manifest.payload.candidateMaterials.values}) {
      final target = material.materialCandidate;
      if (reboot && target == null) continue;
      final selection = reboot ? inputs.forReboot(target!) : inputs;
      _resolvedProfileCache[material] = (
        state: state, manifest: _ManagedManifestEnvelope(payload: material,
            response: manifest.response, profileRevision: manifest.profileRevision,
            managedManifestPath: manifest.managedManifestPath, verifiedAt: manifest.verifiedAt),
        binding: selection.binding(state.accountId, state.installId),
        generation: cacheGeneration,
        runtimeFeatures: Set.unmodifiable(runtimeFeatures), coreRelease: coreRelease,
      );
    }
  }

  Future<ExitReview?> _reviewExit(ManagedProfileCacheInputs inputs, RuntimeProfileGrant grant,
      String account, String install, String source, String country, Set<RuntimeTransportFeature> features,
      String? coreRelease, Future<void> cancelled) async {
    final platform = inputs.hostPlatform;
    final requests = _ManagedProfileRequests(cancelled);
    final state = await _loadState(platform);
    requests.requireActive();
    if (state == null || !state.hasSession || state.accountId != account || state.installId != install ||
        !grant.until.isAfter(DateTime.now().toUtc()) || !RegExp(r'^[a-z0-9][a-z0-9_-]{0,19}$').hasMatch(source)) return null;
    final generation = _managedProfileCache.generation(platform.name);
    final client = requests.attach(_createHttpClient(platform));
    final timer = Timer(const Duration(seconds: 12), () => client.close(force: true));
    try {
      final query = Uri(queryParameters: {
        'client_platform': platform.name, 'catalog_version': '1', 'candidate_material_limit': '6',
        'client_release': grant.clientRelease, 'runtime_features': grant.features, 'whitelist_profile': 'none',
        if (grant.coreRelease.isNotEmpty) 'core_release': grant.coreRelease,
        if (country.isNotEmpty) 'selected_country_code': country,
      });
      int? status;
      final response = await _requestJson(method: 'GET', path: '$_defaultManagedManifestPath$query',
          hostPlatform: platform, client: client, bearerToken: grant.capability, requireHttps: true,
          headers: {'X-POKROV-Continuity-Exit': source, 'X-POKROV-Access-Preparing': '1'},
          onResponse: (code, _) => status = code,
          responseDecoder: (text) => status == 200 ? _readMap(jsonDecode(text)) : {});
      requests.requireActive();
      if (status == 204) return null;
      if (status == 202) return (switchAfter: 30, rebootCountry: '', profile: null);
      final notice = _readMap(response['exit_continuity']);
      final reboot = notice['reboot_country'] ?? '';
      if (reboot is! String || reboot.isNotEmpty &&
          (!RegExp(r'^[A-Z]{2}$').hasMatch(reboot) || country.isNotEmpty && reboot != country)) return null;
      final wait = notice['switch_after_seconds'];
      final remaining = notice['remaining_seconds'];
      final access = _readMap(response['access']);
      final rawExpiry = access['expiry_at'];
      final expiry = managedAccessExpiry(rawExpiry);
      final now = DateTime.now().toUtc();
      if (status != 200 || notice['source'] != source || remaining is! int || remaining > 1800 ||
          wait is! int || wait < 0 || wait > remaining || access['access_state'] != grant.accessState ||
          !access.containsKey('expiry_at') || rawExpiry != null && expiry?.isAfter(now) != true) {
        return null;
      }
      final manifest = await _decodeManagedManifestResponse(response, state: state, hostPlatform: platform,
          routeMode: inputs.routeMode, selectedApps: inputs.selectedApps, normalizedPreferredNode: '',
          preferredVariantId: 'direct', preferredCountryCode: reboot.isEmpty ? country : '', path: _defaultManagedManifestPath,
          verifiedAt: now, client: client, runtimeFeatures: features, coreRelease: coreRelease);
      requests.requireActive();
      _rememberResolvedProfiles(inputs, state, manifest, generation, features, coreRelease, reboot: reboot.isNotEmpty);
      return (switchAfter: wait, rebootCountry: reboot, profile: manifest.payload);
    } finally {
      timer.cancel();
      requests.close(client);
    }
  }

  @override
  Future<ExitRecoveryGrant?> requestRecoveryGrant(ManagedProfileCacheInputs inputs,
      {required Set<RuntimeTransportFeature> features, required String? coreRelease,
      required String accessState, required bool Function() current}) async {
    final platform = inputs.hostPlatform;
    if ((platform != HostPlatform.android && platform != HostPlatform.windows) || transportManifestEnabled ||
        invitationNetworkDeferred || _apiBaseUrls.any((base) =>
            !_ownedApiHosts.contains(Uri.parse(base).host) || !base.startsWith('https://'))) return null;
    final state = await _loadState(platform);
    if (!current() || state == null || !state.hasSession || state.invitationId.isNotEmpty) return null;
    final client = _createHttpClient(platform);
    final timer = Timer(const Duration(seconds: 8), () => client.close(force: true));
    try {
      final reply = await _requestJson(method: 'POST',
          path: '/api/client/profile/runtime-capability?client_platform=${platform.name}',
          hostPlatform: platform, client: client, bearerToken: state.sessionToken,
          maximumResponseBytes: 4096, requireHttps: true, allowRetries: false);
      final active = await _loadState(platform);
      if (!current() || active == null || active.accountId != state.accountId ||
          active.installId != state.installId || active.sessionToken != state.sessionToken ||
          reply['schema'] != 'vpn-profile-capability-v1' || reply['platform'] != platform.name) return null;
      final until = DateTime.tryParse(_readText(reply['expires_at']));
      final capability = _readText(reply['capability']);
      if (until == null || !until.isUtc || !until.isAfter(DateTime.now().toUtc()) ||
          !RegExp(r'^pkr_vpn1\.[a-f0-9-]{36}\.[a-f0-9]{64}$').hasMatch(capability)) return null;
      final grant = RuntimeProfileGrant(
        capability: capability, until: until, accessState: accessState,
        country: inputs.preferredCountryCode.trim().toUpperCase(), node: inputs.preferredNodeCode,
        clientRelease: _managedCatalogClientRelease, coreRelease: coreRelease ?? '',
        features: _catalogFeatures(platform, features.where((feature) => const {
          RuntimeTransportFeature.vless, RuntimeTransportFeature.reality,
          RuntimeTransportFeature.tls, RuntimeTransportFeature.utls,
          RuntimeTransportFeature.grpc, RuntimeTransportFeature.xhttp,
          RuntimeTransportFeature.hysteria2,
        }.contains(feature))),
      );
      return (access: grant, review: (source, country, cancelled) => _reviewExit(inputs, grant,
          state.accountId, state.installId, source, country, features, coreRelease, cancelled));
    } finally {
      timer.cancel();
      client.close(force: true);
    }
  }

  @override
  Future<String> requestSmartAccessRuntimeControl({required HostPlatform hostPlatform, required String profileDigest,
    required String? catalogSha256,
    required bool Function() operationIsCurrent, required Duration remainingBudget, required Future<void> cancelled}) async {
    final elapsed = Stopwatch()..start();
    if (!smartAccessControlAvailable || !_routingCatalogStore.available ||
        !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    final catalogGeneration = _routingCatalogStore.invalidationGeneration;
    final state = await _loadOrCreateState(hostPlatform);
    if (!state.hasSession) throw const BootstrapFailure('Для Smart Access нужен вход.', statusCode: HttpStatus.unauthorized);
    Future<void> requireCurrent() async {
      final current = await _loadOrCreateState(hostPlatform);
      if (elapsed.elapsed >= remainingBudget) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
      if (!operationIsCurrent() || catalogGeneration != _routingCatalogStore.invalidationGeneration ||
          current.accountId != state.accountId || current.installId != state.installId || current.sessionToken != state.sessionToken) {
        throw const RoutingCatalogFailure('smart_access_fetch_superseded');
      }
    }
    await requireCurrent();
    final random = Random.secure();
    final nonce = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final request = <String, Object?>{'schema_version': 'pokrov-smart-access-runtime-control-request-v1',
      'request_nonce': nonce, 'profile_digest': profileDigest, 'platform': hostPlatform.name};
    final client = _createHttpClient(hostPlatform);
    final expiry = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'POST', path: '/api/client/smart-access/runtime-capability',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
        maximumResponseBytes: 8192, allowRetries: false);
      await requireCurrent();
      return _smartAccessPolicyStore.verifier.runtimeControlConfig(response, nonce: nonce, profileDigest: profileDigest,
        catalogSha256: catalogSha256,
        platform: hostPlatform.name, apiBaseUrl: _activeApiBaseUrl ?? _apiBaseUrls.single,
        now: DateTime.now().toUtc());
    } finally { finished = true; expiry.cancel(); client.close(force: true); }
  }

  @override
  Future<VerifiedSmartAccessControl> fetchSmartAccessControl({
    required HostPlatform hostPlatform, required String profileDigest,
    required bool Function() operationIsCurrent, required Duration remainingBudget,
    required Future<void> cancelled,
  }) async {
    final elapsed = Stopwatch()..start();
    if (!_smartAccessPolicyStore.verifier.controlConfigured ||
        !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    final state = await _loadOrCreateState(hostPlatform);
    if (!state.hasSession) throw const BootstrapFailure('Для Smart Access нужен вход.', statusCode: HttpStatus.unauthorized);
    Future<void> requireCurrent() async {
      final current = await _loadOrCreateState(hostPlatform);
      if (elapsed.elapsed >= remainingBudget) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
      if (!operationIsCurrent() || current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken) throw const RoutingCatalogFailure('smart_access_fetch_superseded');
    }
    await requireCurrent();
    final random = Random.secure();
    final nonce = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final request = <String, Object?>{'schema_version': 'pokrov-smart-access-control-request-v1',
      'request_nonce': nonce, 'profile_digest': profileDigest, 'platform': hostPlatform.name};
    final client = _createHttpClient(hostPlatform);
    final expiry = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'POST', path: '/api/client/smart-access/control',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
        maximumResponseBytes: smartAccessControlMaximumBytes + 1024, allowRetries: false);
      await requireCurrent();
      if (response.length != 2 || response['schema'] != 'smart-access-control-response-v1') {
        throw const RoutingCatalogFailure('smart_access_response_invalid');
      }
      final control = await _smartAccessPolicyStore.verifier.verifyControl(response['envelope'], request: request,
        accountId: state.accountId, installId: state.installId, now: DateTime.now().toUtc());
      await requireCurrent();
      if (!DateTime.now().toUtc().isBefore(control.expiresAt)) {
        throw const RoutingCatalogFailure('smart_access_control_not_current');
      }
      return control;
    } finally { finished = true; expiry.cancel(); client.close(force: true); }
  }

  @override
  Future<VerifiedSmartAccessProviderPolicy> fetchSmartAccessProviders({
    required HostPlatform hostPlatform, required bool Function() operationIsCurrent,
    required Duration remainingBudget, required Future<void> cancelled,
  }) async {
    final elapsed = Stopwatch()..start();
    if (!smartAccessEnabled || !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    final generation = _smartAccessPolicyStore.generation;
    final state = await _loadOrCreateState(hostPlatform);
    if (!state.hasSession) throw const BootstrapFailure('Для Smart Access нужен вход.', statusCode: HttpStatus.unauthorized);
    Future<void> requireCurrent() async {
      final current = await _loadOrCreateState(hostPlatform);
      if (elapsed.elapsed >= remainingBudget) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
      if (!operationIsCurrent() || generation != _smartAccessPolicyStore.generation ||
          current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken) {
        throw const RoutingCatalogFailure('smart_access_fetch_superseded');
      }
    }
    await requireCurrent();
    final client = _createHttpClient(hostPlatform);
    final expiry = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'GET', path: '/api/client/smart-access/providers?resolver_bootstrap_ip=1',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken,
        maximumResponseBytes: smartAccessPolicyMaximumBytes + 1024, allowRetries: false);
      await requireCurrent();
      if (response.length != 2 || response['schema'] != 'smart-access-providers-response-v1') {
        throw const RoutingCatalogFailure('smart_access_response_invalid');
      }
      final policy = await _smartAccessPolicyStore.accept(response['envelope'], expectedGeneration: generation);
      await requireCurrent();
      if (!DateTime.now().toUtc().isBefore(policy.expiresAt)) {
        throw const RoutingCatalogFailure('smart_access_policy_not_current');
      }
      return policy;
    } on BootstrapFailure catch (error) {
      if (error.statusCode == HttpStatus.unauthorized || error.statusCode == HttpStatus.forbidden ||
          error.code.startsWith('smart_access_')) _smartAccessPolicyStore.invalidate();
      rethrow;
    } finally { finished = true; expiry.cancel(); client.close(force: true); }
  }

  @override
  Future<VerifiedSmartAccessLease> requestSmartAccessLease({
    required HostPlatform hostPlatform, required VerifiedRoutingCatalog catalog,
    required VerifiedSmartAccessProviderPolicy providerPolicy, required String capabilityId,
    required String profileSha256, required String origin, required String family, required String feature,
    String routeMode = 'selective',
    required bool Function() operationIsCurrent,
    required Duration remainingBudget, required Future<void> cancelled,
  }) async {
    final elapsed = Stopwatch()..start();
    if (!smartAccessEnabled || !const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform)) {
      throw const RoutingCatalogFailure('smart_access_disabled');
    }
    final generation = _smartAccessPolicyStore.generation;
    final catalogGeneration = _routingCatalogStore.invalidationGeneration;
    final state = await _loadOrCreateState(hostPlatform);
    if (!state.hasSession) throw const BootstrapFailure('Для Smart Access нужен вход.', statusCode: HttpStatus.unauthorized);
    Future<void> requireCurrent() async {
      final current = await _loadOrCreateState(hostPlatform);
      final now = DateTime.now().toUtc();
      if (elapsed.elapsed >= remainingBudget) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
      if (!operationIsCurrent() || generation != _smartAccessPolicyStore.generation ||
          catalogGeneration != _routingCatalogStore.invalidationGeneration ||
          current.accountId != state.accountId || current.installId != state.installId ||
          current.sessionToken != state.sessionToken || now.isBefore(catalog.issuedAt) ||
          now.isBefore(providerPolicy.issuedAt) || !now.isBefore(catalog.expiresAt) ||
          !now.isBefore(providerPolicy.expiresAt)) {
        throw const RoutingCatalogFailure('smart_access_fetch_superseded');
      }
    }
    await requireCurrent();
    final random = Random.secure();
    final nonce = List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final request = <String, Object?>{
      'schema_version': 'pokrov-smart-access-lease-request-v1', 'request_nonce': nonce,
      'capability_id': capabilityId, 'catalog_sha256': catalog.payloadSha256,
      'provider_policy_sha256': providerPolicy.payloadSha256, 'profile_sha256': profileSha256,
      'platform': hostPlatform.name, 'origin': origin, 'family': family, 'feature': feature, 'route_mode': routeMode,
    };
    final client = _createHttpClient(hostPlatform);
    final expiry = Timer(remainingBudget - elapsed.elapsed, () => client.close(force: true));
    var finished = false;
    unawaited(cancelled.then((_) { if (!finished) client.close(force: true); }));
    try {
      final response = await _requestJson(method: 'POST', path: '/api/client/smart-access/lease',
        hostPlatform: hostPlatform, client: client, bearerToken: state.sessionToken, body: request,
        maximumResponseBytes: smartAccessLeaseMaximumBytes + 1024, allowRetries: false);
      await requireCurrent();
      if (response.length != 2 || response['schema'] != 'smart-access-lease-response-v1') {
        throw const RoutingCatalogFailure('smart_access_response_invalid');
      }
      final lease = await _smartAccessPolicyStore.verifier.verifyLease(response['envelope'], request: request,
        accountId: state.accountId, installId: state.installId, catalog: catalog, providerPolicy: providerPolicy,
        now: DateTime.now().toUtc());
      await requireCurrent();
      if (!lease.admitsNewFlows(DateTime.now())) throw const RoutingCatalogFailure('smart_access_lease_not_current');
      return lease;
    } on BootstrapFailure catch (error) {
      if (error.statusCode == HttpStatus.unauthorized || error.statusCode == HttpStatus.forbidden ||
          error.code.startsWith('smart_access_')) _smartAccessPolicyStore.invalidate();
      rethrow;
    } finally { finished = true; expiry.cancel(); client.close(force: true); }
  }

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({
    required HostPlatform hostPlatform,
    Duration? requestTimeout,
    Future<void>? cancelled,
  }) async {
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'GET',
      path: '/api/client/subscription',
      requestTimeoutOverride: requestTimeout,
      cancelled: cancelled,
    );
    final info = ClientSubscriptionInfo.fromJson(response);
    if (info.lane == 'expiredOrBlocked') {
      try {
        await _managedProfileCache.clear(hostPlatform.name);
      } on Object {
        // Preserve the explicit denial even if protected storage is unavailable.
      }
    }
    return info;
  }

  @override
  Future<ClientDeviceList> fetchClientDevices({
    required HostPlatform hostPlatform,
  }) async {
    try {
      await _requestClientJsonWithSession(
        hostPlatform: hostPlatform,
        method: 'PATCH',
        path: '/api/client/devices/current',
        body: <String, Object?>{
          'device_name': await _deviceName(hostPlatform),
          'platform': television?.id ?? hostPlatform.name,
          'os_version': _trim(Platform.operatingSystemVersion, 64),
          'app_version': pokrovClientVersion,
        },
      );
    } on BootstrapFailure catch (error) {
      if (error.statusCode != HttpStatus.notFound &&
          error.statusCode != HttpStatus.methodNotAllowed) {
        rethrow;
      }
      // Keeps an updated client compatible with the brief deployment window
      // before the metadata endpoint reaches every production instance.
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'GET',
      path: '/api/client/devices',
    );
    return ClientDeviceList.fromJson(response);
  }

  @override
  Future<ClientDeviceConfirmation?> revokeClientDevice({
    required HostPlatform hostPlatform,
    required ClientDeviceInfo device,
    String? confirmationId,
    String? code,
  }) async {
    if (device.current || device.registryId.isEmpty || device.version < 1) {
      throw const BootstrapFailure('Обнови список устройств.', code: 'device_changed');
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/devices/${Uri.encodeComponent(device.registryId)}/unlink',
      allowInitialTrial: false,
      body: <String, Object?>{
        'version': device.version,
        if (confirmationId != null) 'confirmation_id': confirmationId,
        if (code != null) 'code': code,
      },
    );
    if (response['status'] == 'removed') return null;
    final id = _clientText(response['confirmation_id']);
    final via = _clientText(response['via']);
    if (response['status'] != 'confirm' || id.isEmpty || !{'email', 'telegram'}.contains(via)) {
      throw const BootstrapFailure('Не удалось проверить результат отвязки.');
    }
    return ClientDeviceConfirmation(id: id, via: via);
  }

  @override
  Future<ClientDevicePairingCode> issueDevicePairingCode({
    required HostPlatform hostPlatform,
  }) async {
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/device-pairing/codes',
    );
    final pairing = ClientDevicePairingCode.fromJson(
      _readMap(response['pairing']),
    );
    if (pairing.id.isEmpty || pairing.code.isEmpty) {
      throw const BootstrapFailure(
        'POKROV не получил одноразовый код устройства.',
      );
    }
    return pairing;
  }

  @override
  Future<bool> cancelDevicePairingCode({
    required HostPlatform hostPlatform,
    required String pairingId,
  }) async {
    final id = pairingId.trim();
    if (id.isEmpty) {
      return true;
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'DELETE',
      path: '/api/client/device-pairing/codes/${Uri.encodeComponent(id)}',
    );
    return response['ok'] != false;
  }

  @override
  Future<ClientNotificationInbox> fetchClientNotifications({
    required HostPlatform hostPlatform,
    String after = '',
  }) async {
    final params = <String, String>{};
    final cursor = after.trim();
    if (cursor.isNotEmpty) {
      params['after'] = cursor;
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'GET',
      path: Uri(
        path: '/api/client/notifications',
        queryParameters: params.isEmpty ? null : params,
      ).toString(),
    );
    return ClientNotificationInbox.fromJson(response);
  }

  @override
  Future<void> recordNoticeReaction(HostPlatform platform, String id, String action, String surface) async {
    await _requestClientJsonWithSession(
      hostPlatform: platform,
      method: 'POST',
      path: '/api/client/notifications/reaction',
      body: <String, Object?>{'notice': id, 'action': action, 'surface': surface},
    );
  }

  @override
  Future<bool> markClientNotificationsRead({
    required HostPlatform hostPlatform,
    required List<String> ids,
  }) async {
    final normalizedIds = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .take(100)
        .toList(growable: false);
    if (normalizedIds.isEmpty) {
      return true;
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/notifications/read',
      body: <String, Object?>{'ids': normalizedIds},
    );
    return response['ok'] != false;
  }

  @override
  Future<bool> dismissClientNotifications({
    required HostPlatform hostPlatform,
    required List<String> ids,
  }) async {
    final normalizedIds = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .take(100)
        .toList(growable: false);
    if (normalizedIds.isEmpty) {
      return true;
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/notifications/dismiss',
      body: <String, Object?>{'ids': normalizedIds},
    );
    return response['ok'] != false;
  }

  @override
  Future<ClientPushRegistration> registerClientPushToken({
    required HostPlatform hostPlatform,
    required String token,
    required String provider,
    String nodeCode = '',
  }) async {
    final safeToken = token.trim();
    if (safeToken.isEmpty) {
      throw const BootstrapFailure('Push token is required.');
    }
    final response = await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/push/register',
      body: <String, Object?>{
        'platform': hostPlatform.name,
        'token': safeToken,
        'provider': provider.trim().isEmpty ? 'poll' : provider.trim(),
        if (nodeCode.isNotEmpty) 'node_code': nodeCode,
      },
    );
    return ClientPushRegistration.fromJson(response);
  }

  Future<String?> notificationCacheOwner({
    required HostPlatform hostPlatform,
  }) async {
    try {
      final state = await _loadState(hostPlatform);
      if (state == null || !state.hasSession ||
          state.accountId.isEmpty || state.installId.isEmpty) return null;
      return jsonEncode([state.accountId, state.installId]);
    } on BootstrapFailure {
      return null;
    }
  }

  Future<Map<String, dynamic>> _requestClientJsonWithSession({
    required HostPlatform hostPlatform,
    required String method,
    required String path,
    Map<String, Object?>? body,
    Duration? requestTimeoutOverride,
    Future<void>? cancelled,
    _RuntimeStatsBinding? requiredBinding,
    bool allowInitialTrial = true,
  }) async {
    final requests = _ManagedProfileRequests(cancelled);
    final initial = allowInitialTrial
        ? await _loadOrCreateState(hostPlatform, timeout: requestTimeoutOverride)
        : await _loadState(hostPlatform);
    if (initial == null || (!allowInitialTrial && !initial.hasSession)) {
      throw const BootstrapFailure('Чтобы продолжить по ссылке, выбери способ входа.', code: 'login_required');
    }
    var state = initial;
    requests.requireActive();
    final client = requests.attach(_createHttpClient(hostPlatform));
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        requests.requireActive();
        if (requiredBinding != null && !requiredBinding.matches(state)) {
          throw const BootstrapFailure(
              'Сессия изменилась. Повтори вход.', code: 'session_changed');
        }
        if (!state.hasSession) {
          state = await requests.wait(_startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          ));
          requests.requireActive();
        }

        try {
          final response = await _requestJson(
            method: method,
            path: path,
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
            body: body,
            requestTimeoutOverride: requestTimeoutOverride,
          );
          requests.requireActive();
          if (path == '/api/client/subscription' && method == 'GET') {
            await _ensureDeviceKey(hostPlatform, state);
            requests.requireActive();
          }
          final current = await _loadState(hostPlatform);
          requests.requireActive();
          if (current == null || !current.hasSession ||
              current.installId != state.installId ||
              current.accountId != state.accountId ||
              current.refreshToken != state.refreshToken ||
              current.sessionToken != state.sessionToken) {
            throw const BootstrapFailure(
              'Сессия изменилась. Повтори вход.', code: 'session_changed');
          }
          return response;
        } on BootstrapFailure catch (error) {
          requests.requireActive();
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await requests.wait(allowInitialTrial
                ? _startTrial(state: state, hostPlatform: hostPlatform, client: client)
                : _refreshSession(state: state, hostPlatform: hostPlatform));
            requests.requireActive();
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure('POKROV could not update app data.');
    } finally {
      requests.close(client);
    }
  }

  Future<TelegramLinkResult> createTelegramLink({
    required HostPlatform hostPlatform,
  }) async {
    final response = await _requestClientJsonWithSession(
      method: 'POST',
      path: '/api/client/telegram/link',
      hostPlatform: hostPlatform,
    );
    final botUrlText = _readText(response['bot_url']);
    if (botUrlText.isEmpty) {
      throw const BootstrapFailure(
        'POKROV could not create a Telegram link.',
      );
    }
    return TelegramLinkResult(
      ok: response['ok'] == true,
      linked: response['linked'] == true,
      linkedTelegramId: _readNullableInt(response['linked_telegram_id']),
      linkedTelegramUsername:
          _readText(response['linked_telegram_username']),
      startCode: _readText(response['start_code']),
      botUrl: Uri.parse(botUrlText),
      channelUrl: _readOptionalUri(response['channel_url']),
    );
  }

  @override
  Future<void> reportTelegramLinkEvent({
    required HostPlatform hostPlatform,
    required String eventName,
  }) async {
    const allowed = <String>{
      'handoff_opened',
      'handoff_open_failed',
      'verify_requested',
    };
    final normalized = eventName.trim().toLowerCase();
    if (!allowed.contains(normalized)) {
      return;
    }
    await _requestClientJsonWithSession(
      hostPlatform: hostPlatform,
      method: 'POST',
      path: '/api/client/telegram/link/events',
      body: <String, Object?>{'event_name': normalized},
    );
  }

  Future<ChannelBonusStatus> checkChannelBonus({
    required HostPlatform hostPlatform,
  }) async {
    final response = await _requestClientJsonWithSession(
      method: 'POST',
      path: '/api/channel/subscriber/check',
      hostPlatform: hostPlatform,
    );
    return ChannelBonusStatus(
      ok: response['ok'] == true,
      subscriber: response['subscriber'] == true,
      reason: _readText(response['reason']),
      pointsGranted: _readInt(response['points_granted']),
      campaignMarked: response['campaign_marked'] == true,
      linkRequired: response['link_required'] == true,
      claimRequired: response['claim_required'] == true,
      alreadyClaimed: response['already_claimed'] == true,
      bonusDays: _readInt(response['bonus_days']),
    );
  }

  Future<ChannelBonusClaimResult> claimChannelBonus({
    required HostPlatform hostPlatform,
  }) async {
    final response = await _requestClientJsonWithSession(
      method: 'POST',
      path: '/api/bonuses/channel/claim',
      hostPlatform: hostPlatform,
    );
    return ChannelBonusClaimResult(
      ok: response['ok'] == true,
      alreadyClaimed: response['already_claimed'] == true,
      premiumDays: _readInt(response['premium_days']),
      claimedAt: _readText(response['claimed_at']),
      expiryAt: _readText(response['expiry_at']),
      subType: _readText(response['sub_type']),
      channel: _readText(response['channel']),
      linkedTelegramId: _readNullableInt(response['linked_telegram_id']),
      linkedTelegramUsername: _readText(response['linked_telegram_username']),
    );
  }

  ClientAppPlatformMetadata _readClientAppPlatformMetadata({
    required String platform,
    required Map<String, Object?> response,
  }) {
    final update = _readMap(response['update']);
    final primaryUrl = platform == 'android'
        ? _readText(response['apk_url'])
        : _readText(response['exe_url']);
    return ClientAppPlatformMetadata(
      platform: platform,
      primaryUrl: primaryUrl,
      mirrorUrl: _readText(response['mirror_url']),
      version: _readText(response['version']),
      sha256: _readText(response['sha256']),
      size: _readInt(response['size']),
      releaseNotes: _readText(response['release_notes']),
      releaseNotesUrl: _readText(response['release_notes_url']),
      publishedAt: _readText(response['published_at']),
      update: ClientAppUpdateInfo(
        platform: _readText(update['platform'], fallback: platform),
        channel: _readText(update['channel'], fallback: 'stable'),
        latestVersion: _readText(update['latest_version']),
        minSupportedVersion: _readText(update['min_supported_version']),
        updatePolicy: _readText(update['update_policy'], fallback: 'none'),
        url: _readText(update['url']),
        sha256: _readText(update['sha256']),
        size: _readInt(update['size']),
        releaseNotes: _readText(update['release_notes']),
        releaseNotesUrl: _readText(update['release_notes_url']),
        publishedAt: _readText(update['published_at']),
      ),
    );
  }

  @override
  Future<ClientAppsMetadata> fetchClientApps({
    required HostPlatform hostPlatform,
    required String currentVersion,
    String channel = 'stable',
  }) async {
    final client = _createHttpClient(hostPlatform);
    try {
      final platformLabel = switch (hostPlatform) {
        HostPlatform.android => 'android',
        HostPlatform.windows => 'windows',
        HostPlatform.ios => 'ios',
        HostPlatform.linux => 'linux',
        HostPlatform.macos => 'macos',
      };
      final androidAbi = hostPlatform == HostPlatform.android
          ? (await _androidAbiResolver(hostPlatform))?.trim().toLowerCase() ??
              ''
          : '';
      final query = Uri(
        queryParameters: <String, String>{
          'platform': platformLabel,
          'current_version': currentVersion.trim(),
          'channel': channel.trim().isEmpty ? 'stable' : channel.trim(),
          if (_supportedAndroidUpdateAbis.contains(androidAbi))
            'android_abi': androidAbi,
        },
      ).query;
      // Update discovery must work before sign-in, during an expired session,
      // and while the account API is degraded. It is public release metadata;
      // never create or repair a trial merely to check for a new APK/EXE.
      final response = await _requestJson(
        method: 'GET',
        path: '/api/public/client-apps?$query',
        client: client,
        hostPlatform: hostPlatform,
      );
      final updateCheck = _readMap(response['update_check']);
      return ClientAppsMetadata(
        android: _readClientAppPlatformMetadata(
          platform: 'android',
          response: _readMap(response['android']),
        ),
        windows: _readClientAppPlatformMetadata(
          platform: 'windows',
          response: _readMap(response['windows']),
        ),
        docsUrl: _readText(response['docs_url']),
        updatedAt: _readText(response['updated_at']),
        updateCheckMode: _readText(
          updateCheck['mode'],
          fallback: 'prompt',
        ),
        silentUpdate: updateCheck['silent_update'] == true,
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<SmartConnectPreferenceResult> setPreferredSmartConnectNode({
    required HostPlatform hostPlatform,
    required SmartConnectProfile smartConnect,
    required String nodeCode,
  }) async {
    final normalizedNode = nodeCode.trim().toLowerCase();
    if (normalizedNode.isEmpty) {
      throw const BootstrapFailure('Выбери локацию из списка.');
    }
    final allowedCodes = {
      for (final node in smartConnect.shortlist) node.code.trim().toLowerCase(),
    }..remove('');
    if (allowedCodes.isNotEmpty && !allowedCodes.contains(normalizedNode)) {
      throw const BootstrapFailure(
        'Эта локация недоступна для текущего доступа.',
      );
    }

    var state = await _loadOrCreateState(hostPlatform);
    final client = _createHttpClient(hostPlatform);
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          final response = await _requestJson(
            method: 'POST',
            path: '/api/client/nodes/select',
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
            body: <String, Object?>{
              'mode': 'manual',
              'profile_revision': smartConnect.profileRevision,
              'transport_profile': smartConnect.transportProfile,
              'selected_node_code': normalizedNode,
              'previous_node_code':
                  smartConnect.stickiness.preferredNodeCode.trim().isEmpty
                      ? null
                      : smartConnect.stickiness.preferredNodeCode.trim(),
              'samples': const <Map<String, Object?>>[],
            },
          );
          return SmartConnectPreferenceResult.tryParse(response);
        } on BootstrapFailure catch (error) {
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure(
        'POKROV не смог сохранить выбранную локацию.',
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<AppFirstBonusSummary> fetchBonusSummary({
    required HostPlatform hostPlatform,
  }) async {
    var state = await _loadOrCreateState(hostPlatform);
    final client = _createHttpClient(hostPlatform);
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          final response = await _requestJson(
            method: 'GET',
            path: '/api/bonuses/summary',
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
          );
          final tier = _readMap(response['points_tier']);
          final wheel = _readMap(response['wheel']);
          final loyalty = _readMap(response['loyalty']);
          final achievements = _readMap(response['achievements']);
          final rewardAccess = _readMap(response['reward_access']);
          final channelBonus = _readMap(response['channel_bonus']);
          final referralCount = _readInt(response['referral_count']);
          final referralCode = _readText(response['referral_code']);
          final referralBonusDays = _readInt(response['referral_bonus_days']);
          final referralSummaryFallback = _readReferralSummary(
            _readMap(response['referral']),
            fallbackCount: referralCount,
            fallbackCode: referralCode,
            fallbackBonusDays: referralBonusDays,
            fallbackTier: tier,
          );
          final historyItems = await _fetchBonusHistoryItems(
            summaryResponse: response,
            hostPlatform: hostPlatform,
            client: client,
            bearerToken: state.sessionToken,
          );
          final referralSummary = await _fetchReferralSummary(
            hostPlatform: hostPlatform,
            client: client,
            bearerToken: state.sessionToken,
            fallback: referralSummaryFallback,
          );
          final promoSlots = await _fetchPromoSlots(
            hostPlatform: hostPlatform,
            client: client,
            bearerToken: state.sessionToken,
          );
          final current = await _loadState(hostPlatform);
          if (current == null || !current.hasSession ||
              current.installId != state.installId ||
              current.accountId != state.accountId ||
              current.refreshToken != state.refreshToken ||
              current.sessionToken != state.sessionToken) {
            throw const BootstrapFailure(
              'Сессия изменилась. Повтори вход.', code: 'session_changed');
          }
          return AppFirstBonusSummary(
            referralCount: referralCount,
            referralCode: referralCode,
            referralBonusDays: referralBonusDays,
            loyalty: loyalty.isEmpty ? null : ClientLoyalty.fromJson(loyalty),
            channelBonusPremiumDays:
                _readInt(response['channel_bonus_premium_days']),
            channelBonusClaimedAt:
                _readText(response['channel_bonus_claimed_at']),
            openingBonusPremiumDays:
                _readInt(response['opening_bonus_premium_days']),
            openingBonusClaimed: response['opening_bonus_claimed'] == true,
            channelUsername: _readText(response['channel_username']),
            tierKey: _readText(tier['tier_key']),
            tierPercent: _readDouble(tier['percent']),
            paidReferrals: _readInt(tier['paid_referrals']),
            nextTierKey: _readText(tier['next_tier_key']),
            nextTierAt: _readNullableInt(tier['next_tier_at']),
            rewardAccess: AppFirstRewardAccess(
              eligible: rewardAccess['eligible'] == true,
              state: _readText(rewardAccess['state']),
              reason: _readText(rewardAccess['reason']),
              message: _readText(rewardAccess['message']),
            ),
            channelBonusEligible: channelBonus['eligible'] == true,
            channelBonusCanClaim: channelBonus['can_claim'] == true,
            channelBonusReason: _readText(channelBonus['reason']),
            wheelState: ClientBonusWheel.fromJson(wheel),
            referralSummary: referralSummary,
            promoSlots: promoSlots,
            historyItems: historyItems,
            achievementItems: _readListOfMaps(achievements['items'])
                .map(
                  (item) => AppFirstAchievementItem(
                    id: _readText(item['id']),
                    title: _readText(item['title']),
                    description: _readText(item['description']),
                    unlocked: item['unlocked'] == true,
                  ),
                )
                .where((item) => item.id.isNotEmpty && item.title.isNotEmpty)
                .take(20)
                .toList(growable: false),
            questItems: _readListOfMaps(achievements['quests'])
                .map(
                  (item) => AppFirstQuestItem(
                    id: _readText(item['id']),
                    title: _readText(item['title']),
                    description: _readText(item['description']),
                    progress: _readInt(item['progress']),
                    target: _readInt(item['target']),
                    completed: item['completed'] == true,
                    actionHref: _readText(item['action_href']),
                    verification: _readText(item['verification']),
                  ),
                )
                .where(
                  (item) =>
                      item.id.isNotEmpty &&
                      item.title.isNotEmpty &&
                      item.target > 0,
                )
                .take(10)
                .toList(growable: false),
          );
        } on BootstrapFailure catch (error) {
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      throw const BootstrapFailure(
        'POKROV could not load the bonus summary.',
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<AppFirstBonusRewardResult> spinBonusWheel({
    required HostPlatform hostPlatform,
  }) async {
    var state = await _loadOrCreateState(hostPlatform);
    final client = _createHttpClient(hostPlatform);
    Map<String, dynamic>? rewardResponse;
    var rewardAccountId = state.accountId;
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          final response = await _requestJson(
            method: 'POST',
            path: '/api/bonuses/wheel/spin',
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
          );
          rewardResponse = response;
          rewardAccountId = _sessionAccountProof(state).accountId;
          break;
        } on BootstrapFailure catch (error) {
          if (attempt == 0 && _isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          if (_isSessionFailure(error.statusCode)) {
            await _rejectSession(hostPlatform, state, error);
          }
          rethrow;
        }
      }

      if (rewardResponse == null || rewardResponse['ok'] != true) {
        throw const BootstrapFailure('Не удалось подтвердить результат рулетки.');
      }
      final current = await _loadState(hostPlatform);
      if (current == null || !current.hasSession ||
          current.installId != state.installId ||
          current.accountId != state.accountId ||
          current.refreshToken != state.refreshToken ||
          current.sessionToken != state.sessionToken) {
        throw const BootstrapFailure(
          'Сессия изменилась. Повтори вход.', code: 'session_changed');
      }
      // The mutation already succeeded. A summary read/refresh failure must
      // not enter the POST retry loop and claim the same reward again.
      AppFirstBonusSummary? summary;
      try {
        summary = await fetchBonusSummary(hostPlatform: hostPlatform);
      } on Object {
        // Preserve the server acknowledgement without borrowing a cached
        // summary. The account binding is checked again before publication.
      }
      final afterSummary = await _loadState(hostPlatform);
      if (afterSummary == null || !afterSummary.hasSession ||
          afterSummary.installId != state.installId ||
          (afterSummary.accountId != state.accountId &&
              afterSummary.accountId != rewardAccountId)) {
        throw const BootstrapFailure(
          'Сессия изменилась. Повтори вход.', code: 'session_changed');
      }
      return AppFirstBonusRewardResult(
        ok: rewardResponse['ok'] == true,
        rewardDays: _readInt(rewardResponse['reward_days']),
        rewardKey: _readText(rewardResponse['sector_key']),
        wheelState: ClientBonusWheel.fromJson(_readMap(rewardResponse['state'])),
        expiryAt: _readText(rewardResponse['expiry_at']),
        summary: summary,
        rewardKind: _readText(rewardResponse['reward_kind']).isEmpty
            ? 'days'
            : _readText(rewardResponse['reward_kind']),
        rewardValue: _readInt(rewardResponse['reward_value']),
        discountPct: _readInt(rewardResponse['discount_pct']),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<AppFirstPromoSlots> _fetchPromoSlots({
    required HostPlatform hostPlatform,
    required HttpClient client,
    required String bearerToken,
  }) async {
    try {
      final response = await _requestJson(
        method: 'GET',
        path: '/api/client/promo-slots?surface=app',
        client: client,
        bearerToken: bearerToken,
        hostPlatform: hostPlatform,
      );
      final serverTime = _readText(response['server_time']);
      final parsedServerTime = DateTime.tryParse(serverTime)?.toUtc();
      final serverTimeOffsetMs = parsedServerTime == null
          ? 0
          : parsedServerTime.difference(DateTime.now().toUtc()).inMilliseconds;
      return AppFirstPromoSlots(
        surface: _readText(response['surface']).isEmpty
            ? 'app'
            : _readText(response['surface']),
        accessState: _readText(response['access_state']),
        remoteAvailable: response['remote_available'] == true,
        fallbackBehavior: _readText(response['fallback_behavior']),
        mode: _readText(response['mode']),
        serverTime: serverTime,
        slots: _readListOfMaps(response['slots'])
            .map((slot) {
              final lineage = _readPromoCommercialLineage(slot);
              return AppFirstPromoSlot(
                slotId: _readText(slot['slot_id']),
                contentId: _readText(slot['content_id']),
                enabled: slot['enabled'] != false,
                title: _readText(slot['title']),
                body: _readText(slot['body']),
                badgeLabel: _readText(slot['badge_label']),
                imageUrl: _readText(slot['image_url']),
                imageLayout: _readText(slot['image_layout']).isEmpty
                    ? 'logo'
                    : _readText(slot['image_layout']),
                mediaType: _readText(slot['media_type']),
                mediaUrl: _readText(slot['media_url']),
                posterUrl: _readText(slot['poster_url']),
                fallbackImageUrl: _readText(slot['fallback_image_url']),
                mediaMime: _readText(slot['media_mime']),
                mediaWidth: _readNullableInt(slot['media_width']),
                mediaHeight: _readNullableInt(slot['media_height']),
                mediaBytes: _readNullableInt(slot['media_bytes']),
                mediaDurationSeconds:
                    _readNullableInt(slot['media_duration_seconds']),
                autoplay: slot['autoplay'] == true,
                loop: slot['loop'] != false,
                ctaLabel: _readText(slot['cta_label']),
                ctaHref: _readText(slot['cta_href']),
                accentColor: _readText(slot['accent_color']),
                backgroundColor: _readText(slot['background_color']),
                textColor: _readText(slot['text_color']),
                buttonColor: _readText(slot['button_color']),
                buttonTextColor: _readText(slot['button_text_color']),
                placement: _readText(slot['placement']),
                dismissible: slot['dismissible'] != false,
                wholeCardClickable: slot['whole_card_clickable'] != false,
                startsAt: _readText(slot['starts_at']),
                endsAt: _readText(slot['ends_at']),
                countdownMode: _readText(slot['countdown_mode']).isEmpty
                    ? 'none'
                    : _readText(slot['countdown_mode']),
                countdownLabel: _readText(slot['countdown_label']),
                serverTimeOffsetMs: serverTimeOffsetMs,
                pilotId: lineage['pilot_id'] ?? '',
                pilotRevision: lineage['pilot_revision'] ?? '',
                pilotContractSha256: lineage['pilot_contract_sha256'] ?? '',
                commercialRevision: lineage['commercial_revision'] ?? '',
                campaignId: lineage['campaign_id'] ?? '',
                offerId: lineage['offer_id'] ?? '',
                creativeId: lineage['creative_id'] ?? '',
                variant: lineage['variant'] ?? '',
                assignmentId: lineage['assignment_id'] ?? '',
                impressionId: lineage['impression_id'] ?? '',
                clickId: lineage['click_id'] ?? '',
                offerState:
                    lineage.isEmpty ? '' : _readText(slot['offer_state']),
                reasonCode:
                    lineage.isEmpty ? '' : _readText(slot['reason_code']),
                planCode: lineage.isEmpty ? '' : _readText(slot['plan_code']),
                currency: lineage.isEmpty ? '' : _readText(slot['currency']),
                basePriceRub: lineage.isEmpty
                    ? null
                    : _readNullableInt(slot['base_price_rub']),
                finalPriceRub: lineage.isEmpty
                    ? null
                    : _readNullableInt(slot['final_price_rub']),
                benefitPercent: lineage.isEmpty
                    ? null
                    : _readNullableInt(slot['benefit_percent']),
                remainingQuotaLowerBound: lineage.isEmpty
                    ? null
                    : _readNullableInt(slot['remaining_quota_lower_bound']),
                termsUrl: lineage.isEmpty ? '' : _readText(slot['terms_url']),
                kind: _readText(slot['kind']),
                goal: _readText(slot['goal']),
              );
            })
            .where((slot) => slot.slotId.isNotEmpty)
            .toList(growable: false),
      );
    } on BootstrapFailure {
      return AppFirstPromoSlots.empty;
    }
  }

  Future<AppFirstReferralSummary> _fetchReferralSummary({
    required HostPlatform hostPlatform,
    required HttpClient client,
    required String bearerToken,
    required AppFirstReferralSummary fallback,
  }) async {
    try {
      final response = await _requestJson(
        method: 'GET',
        path: '/api/bonuses/referral/summary',
        client: client,
        bearerToken: bearerToken,
        hostPlatform: hostPlatform,
      );
      return _readReferralSummary(
        response,
        fallbackCount: fallback.count,
        fallbackCode: fallback.code,
        fallbackBonusDays: fallback.bonusDays,
        fallbackTier: <String, Object?>{
          'tier_key': fallback.tierKey,
          'percent': fallback.tierPercent,
          'paid_referrals': fallback.paidReferrals,
          'next_tier_key': fallback.nextTierKey,
          'next_tier_at': fallback.nextTierAt,
        },
      );
    } on BootstrapFailure {
      return fallback;
    }
  }

  AppFirstReferralSummary _readReferralSummary(
    Map<String, dynamic> data, {
    required int fallbackCount,
    required String fallbackCode,
    required int fallbackBonusDays,
    required Map<String, Object?> fallbackTier,
  }) {
    final tier = _readMap(data['tier']).isEmpty
        ? _readMap(data['points_tier'])
        : _readMap(data['tier']);
    final resolvedTier = tier.isEmpty ? fallbackTier : tier;
    final conversion = _readMap(data['conversion']);
    return AppFirstReferralSummary(
      count: data.containsKey('count')
          ? _readInt(data['count'])
          : _readInt(data['referral_count']) == 0
              ? fallbackCount
              : _readInt(data['referral_count']),
      code: _readText(data['code']).isNotEmpty
          ? _readText(data['code'])
          : _readText(data['referral_code']).isNotEmpty
              ? _readText(data['referral_code'])
              : fallbackCode,
      link: _readText(data['link']),
      bonusDays: data.containsKey('bonus_days')
          ? _readInt(data['bonus_days'])
          : _readInt(data['referral_bonus_days']) == 0
              ? fallbackBonusDays
              : _readInt(data['referral_bonus_days']),
      tierKey: _readText(resolvedTier['tier_key']),
      tierPercent: _readDouble(resolvedTier['percent']),
      paidReferrals: _readInt(resolvedTier['paid_referrals']),
      nextTierKey: _readText(resolvedTier['next_tier_key']),
      nextTierAt: _readNullableInt(resolvedTier['next_tier_at']),
      conversion: AppFirstReferralConversion(
        invited: _readInt(conversion['invited']),
        activated: _readInt(conversion['activated']),
        paid: _readInt(conversion['paid']),
        rewarded: _readInt(conversion['rewarded']),
        activationPct: _readDouble(conversion['activation_pct']),
        paidPct: _readDouble(conversion['paid_pct']),
      ),
      history: _readListOfMaps(data['history'])
          .map(
            (item) => AppFirstReferralHistoryItem(
              id: _readText(item['id']),
              status: _readText(item['status']),
              createdAt: _readText(item['created_at']),
              activatedAt: _readText(item['activated_at']),
              paidAt: _readText(item['paid_at']),
              holdUntil: _readText(item['hold_until']),
              rewardedAt: _readText(item['rewarded_at']),
            ),
          )
          .where((item) => item.id.isNotEmpty && item.status.isNotEmpty)
          .take(20)
          .toList(growable: false),
      privacy: _readText(data['privacy']),
    );
  }

  Future<List<AppFirstBonusHistoryItem>> _fetchBonusHistoryItems({
    required Map<String, dynamic> summaryResponse,
    required HostPlatform hostPlatform,
    required HttpClient client,
    required String bearerToken,
  }) async {
    final history = _readMap(summaryResponse['history']);
    var endpoint = _readText(history['endpoint']);
    if (endpoint.isEmpty) {
      endpoint = '/api/bonuses/history';
    }
    if (!endpoint.startsWith('/api/bonuses/')) {
      return const <AppFirstBonusHistoryItem>[];
    }

    try {
      final response = await _requestJson(
        method: 'GET',
        path: endpoint,
        client: client,
        bearerToken: bearerToken,
        hostPlatform: hostPlatform,
      );
      return _readListOfMaps(response['items'])
          .map(
            (item) => AppFirstBonusHistoryItem(
              kind: _readText(item['kind']),
              source: _readText(item['source']),
              title: _readText(item['title']),
              occurredAt: _readText(item['occurred_at']),
              days: _readInt(item['days']),
              discountPct: _readInt(item['discount_pct']),
              codePreview: _readText(item['code_preview']),
            ),
          )
          .where((item) => item.title.isNotEmpty)
          .toList(growable: false);
    } on BootstrapFailure {
      return const <AppFirstBonusHistoryItem>[];
    }
  }

  HttpClient _createHttpClient(HostPlatform _) =>
      _httpClientFactory()..connectionTimeout = connectionTimeout;

  Future<T> _waitForLocalState<T>(Future<T> pending, {Duration? timeout}) =>
      pending.timeout(timeout ?? requestTimeout, onTimeout: () {
        throw const BootstrapFailure(
          'Локальное хранилище POKROV не ответило вовремя. Попробуй ещё раз.',
          code: 'local_state_timeout', operation: 'local_state',
          operationalCode: 'APP-BOOT-004',
        );
      });

  Future<_StoredBootstrapState> _loadOrCreateState(
    HostPlatform hostPlatform, {
    Duration? timeout,
  }) {
    final key = hostPlatform.name;
    final inFlight = _initialStateFlights[key];
    if (inFlight != null) {
      return _waitForLocalState(inFlight, timeout: timeout);
    }
    final creation = _loadOrCreateStateWithFileLock(hostPlatform).then<_StoredBootstrapState>((state) {
      // Refresh outside the file lock. A partial pair is never an access grant.
      if (!state.hasSession && state.refreshToken.isNotEmpty) {
        return _refreshSession(state: state, hostPlatform: hostPlatform);
      }
      if (!state.hasSession && state.expectsSecureSessionToken) {
        return _resumeWithDeviceKey(hostPlatform, state, _missingDeviceSession);
      }
      return state;
    });
    _initialStateFlights[key] = creation;
    creation.then<void>(
      (_) => _removeInitialStateFlight(key, creation),
      onError: (_, __) => _removeInitialStateFlight(key, creation),
    );
    // Keep the original operation in the flight and file queue after a caller
    // times out; releasing either would let later account writes race its IO.
    return _waitForLocalState(creation, timeout: timeout);
  }

  Future<void> seedProvisionedSession({
    required HostPlatform hostPlatform,
    required String installId,
    required String accountId,
    required AppFirstSessionCredentials credentials,
  }) async {
    final file = await _stateFile(hostPlatform);
    await _withAppFirstStateFileLock(file, () async {
      if (await _loadStateFromFile(hostPlatform, file) != null) return;
      await _persistStateToFile(
        hostPlatform: hostPlatform,
        file: file,
        state: _StoredBootstrapState(
          installId: installId,
          accountId: accountId,
          sessionToken: credentials.accessToken,
          refreshToken: credentials.refreshToken,
          managedManifestPath: _defaultManagedManifestPath,
          profileRevision: '',
        ),
      );
    });
  }

  Future<_StoredBootstrapState> _loadOrCreateStateWithFileLock(
    HostPlatform hostPlatform,
  ) async {
    final file = await _stateFile(hostPlatform);
    return _withAppFirstStateFileLock(file, () async {
      final existing = await _loadStateFromFile(hostPlatform, file, resumeSession: true);
      if (existing != null) {
        _rememberRuntimeStatsBinding(hostPlatform, existing);
        return existing;
      }
      final created = _StoredBootstrapState(
        installId: _generateInstallId(hostPlatform),
        managedManifestPath: _defaultManagedManifestPath,
        sessionToken: '',
        accountId: '',
        profileRevision: '',
      );
      await _persistStateToFile(
        hostPlatform: hostPlatform,
        file: file,
        state: created,
      );
      return created;
    });
  }

  void _removeInitialStateFlight(
    String key,
    Future<_StoredBootstrapState> creation,
  ) {
    if (identical(_initialStateFlights[key], creation)) {
      _initialStateFlights.remove(key);
    }
  }

  Future<_StoredBootstrapState?> _loadState(HostPlatform hostPlatform) => _waitForLocalState(() async {
    final file = await _stateFile(hostPlatform);
    return _withAppFirstStateFileLock(
      file,
      () async {
        final state = await _loadStateFromFile(hostPlatform, file);
        final now = (_invitationReceiver?.now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
        if (state != null && state.invitationId.isNotEmpty && state.invitationPendingUntil <= now) {
          final cleared = state.copyWith(invitationId: '', invitationPendingUntil: 0);
          await _persistStateToFile(hostPlatform: hostPlatform, file: file, state: cleared);
          return cleared;
        }
        _rememberRuntimeStatsBinding(hostPlatform, state);
        return state;
      },
    );
  }());

  static const _localReadFailure = BootstrapFailure(
    'Не удалось прочитать данные входа на устройстве. Попробуй ещё раз.',
    code: 'local_state_unavailable', operation: 'local_state', operationalCode: 'APP-BOOT-004',
  );

  // A missing welcome marker is not evidence that the account is new.
  // This check neither starts a trial nor grants access to a saved account.
  Future<bool> hasPreviousAccount(HostPlatform hostPlatform) => _waitForLocalState(() async {
    final file = await _stateFile(hostPlatform);
    final state = await _withAppFirstStateFileLock(file, () => _readSavedState(file));
    return state != null && (state.expectsSecureSessionToken || state.hasSession);
  }());

  Future<_StoredBootstrapState?> _readSavedState(File file) async {
    const invalid = BootstrapFailure(
      'Данные входа на устройстве повреждены. Обратись в поддержку.',
      code: 'local_state_invalid', operation: 'local_state', operationalCode: 'APP-BOOT-004',
    );
    try {
      String contents;
      try {
        contents = await file.readAsString();
      } on PathNotFoundException {
        final backupFile = File('${file.path}.bak');
        if (!await backupFile.exists()) return null;
        await backupFile.rename(file.path);
        contents = await file.readAsString();
      }
      final decoded = jsonDecode(contents);
      if (decoded is! Map<String, dynamic>) throw invalid;
      final state = _StoredBootstrapState.fromJson(decoded);
      if (state.installId.trim().isEmpty) throw invalid;
      return state;
    } on FileSystemException {
      throw _localReadFailure;
    } on FormatException {
      throw invalid;
    }
  }

  Future<AppFirstSessionCredentials?> _readSessionPair(
      HostPlatform hostPlatform, String installId) async {
    try {
      return await _sessionSecretStore.readSessionPair(
        hostPlatform: hostPlatform, installId: installId,
      );
    } on PlatformException {
      throw _localReadFailure;
    } on FileSystemException {
      throw _localReadFailure;
    }
  }

  Future<_StoredBootstrapState?> _loadStateFromFile(
    HostPlatform hostPlatform,
    File file, {
    bool allowMissingSession = false,
    bool resumeSession = false,
  }) async {
    final parsed = await _readSavedState(file);
    if (parsed == null) return null;
    final invitationNow = (_invitationReceiver?.now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    _invitationDeferUntil = parsed.invitationPendingUntil;
    _invitationNetworkDeferred = parsed.invitationId.isNotEmpty &&
        _invitationDeferUntil > invitationNow && _invitationDeferUntil - invitationNow <= 600;
    _invitationDeferInitialization ??= Future<void>.value();
    // A persisted path is untrusted input. Validate it before reading secrets
    // or allowing any authenticated route-policy/profile request.
    _validatedManagedManifestPath(parsed.managedManifestPath);
    var securePair = await _readSessionPair(hostPlatform, parsed.installId);
    if (resumeSession && securePair == null && parsed.expectsSecureSessionToken &&
        parsed.sessionToken.isEmpty) {
      // An empty first read during startup need not mean the session was lost.
      await _delayScheduler(const Duration(milliseconds: 200));
      securePair = await _readSessionPair(hostPlatform, parsed.installId);
    }
    if (allowMissingSession) {
      // Recovery reads the saved install without provisioning or repairing it.
      return parsed.copyWith(
        sessionToken: securePair?.accessToken ?? parsed.sessionToken,
        refreshToken: securePair?.refreshToken ?? '',
      );
    }
    if (securePair != null && securePair.hasAccessToken) {
      if (parsed.sessionToken.isNotEmpty || parsed.requiresSchemaMigration) {
        await _persistStateToFile(
          hostPlatform: hostPlatform,
          file: file,
          state: parsed.copyWith(
            sessionToken: securePair.accessToken,
            refreshToken: securePair.refreshToken,
            expectsSecureSessionToken: true,
          ),
        );
      }
      await _cleanupStateWriteArtifacts(file);
      return parsed.copyWith(
        sessionToken: securePair.accessToken,
        refreshToken: securePair.refreshToken,
        expectsSecureSessionToken: true,
      );
    }
    if (resumeSession && parsed.expectsSecureSessionToken && parsed.accountId.isNotEmpty &&
        parsed.sessionToken.isEmpty && parsed.invitationId.isEmpty &&
        securePair != null && securePair.refreshToken.isNotEmpty) {
      return parsed.copyWith(refreshToken: securePair.refreshToken);
    }
    if (parsed.sessionToken.isNotEmpty) {
      await _sessionSecretStore.writeSessionToken(
        hostPlatform: hostPlatform,
        installId: parsed.installId,
        sessionToken: parsed.sessionToken,
      );
      final migrated = parsed.copyWith(
        refreshToken: '',
        expectsSecureSessionToken: true,
      );
      await _persistStateToFile(
        hostPlatform: hostPlatform,
        file: file,
        state: migrated,
      );
      await _cleanupStateWriteArtifacts(file);
      return migrated;
    }
    if (parsed.expectsSecureSessionToken) {
      if (resumeSession && parsed.accountId.isNotEmpty && parsed.invitationId.isEmpty) return parsed;
      throw _missingDeviceSession;
    }
    if (parsed.requiresSchemaMigration) {
      await _persistStateToFile(
        hostPlatform: hostPlatform,
        file: file,
        state: parsed,
      );
    }
    await _cleanupStateWriteArtifacts(file);
    return parsed;
  }

  Future<void> _cleanupStateWriteArtifacts(File file) async {
    for (final suffix in const <String>['.bak', '.next']) {
      final artifact = File('${file.path}$suffix');
      if (await artifact.exists()) {
        await artifact.delete();
      }
    }
  }

  Future<void> _persistStateToFile({
    required HostPlatform hostPlatform,
    required File file,
    required _StoredBootstrapState state,
  }) async {
    _invitationDeferUntil = state.invitationPendingUntil;
    _invitationNetworkDeferred = state.invitationId.isNotEmpty && state.invitationPendingUntil >
        (_invitationReceiver?.now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    _invitationDeferInitialization ??= Future<void>.value();
    _notifyTransportSelectionSessionWrite(file, state);
    await file.parent.create(recursive: true);
    if (state.sessionToken.trim().isNotEmpty) {
      await _sessionSecretStore.writeSessionPair(
        hostPlatform: hostPlatform,
        installId: state.installId,
        pair: AppFirstSessionCredentials(
          accessToken: state.sessionToken,
          refreshToken: state.refreshToken,
        ),
      );
    } else {
      await _sessionSecretStore.deleteSessionToken(
        hostPlatform: hostPlatform,
        installId: state.installId,
      );
    }
    await _stateFileWriter(file, jsonEncode(state.toJson()));
    _rememberRuntimeStatsBinding(hostPlatform, state);
  }

  Future<File> _stateFile(HostPlatform hostPlatform) async {
    final supportDirectory = await _supportDirectoryResolver();
    return File(
      '${supportDirectory.path}${Platform.pathSeparator}'
      'app-first-session-${hostPlatform.name}.json',
    );
  }

  Future<void> _saveWarpConsentCache(
    HostPlatform hostPlatform,
    WarpControlStatus status,
  ) async {
    final file = await _warpConsentCacheFile(hostPlatform);
    await file.parent.create(recursive: true);
    final updatedAt =
        status.consented ? status.consentedAt.trim() : status.revokedAt.trim();
    await file.writeAsString(
      jsonEncode(
        <String, Object?>{
          'schema_version': 1,
          'feature': 'extended_protection',
          'public_label': _safeWarpPublicLabel(status.publicLabel),
          'consented': status.consented,
          'state': _safeWarpToken(status.state, fallback: 'not_ready'),
          if (updatedAt.isNotEmpty) 'consent_updated_at': updatedAt,
        },
      ),
    );
  }

  Future<File> _warpConsentCacheFile(HostPlatform hostPlatform) async {
    final supportDirectory = await _supportDirectoryResolver();
    return File(
      '${supportDirectory.path}${Platform.pathSeparator}'
      'warp-consent-${hostPlatform.name}.json',
    );
  }

  String _safeWarpPublicLabel(String value) {
    final text = value.trim();
    if (text.isEmpty) {
      return 'WARP';
    }
    return text.length > 80 ? text.substring(0, 80) : text;
  }

  Future<_StoredBootstrapState> _startTrial({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required HttpClient client,
  }) {
    // An existing install must refresh its device session, never bootstrap a
    // second trial identity. Keep the original pair for the replacement guard.
    if (state.refreshToken.trim().isNotEmpty) {
      return _refreshSession(
        state: state,
        hostPlatform: hostPlatform,
      );
    }
    if (state.expectsSecureSessionToken) {
      return _rejectSession(hostPlatform, state, const BootstrapFailure(
        'Сессия устройства истекла. Используй почту или код, чтобы восстановить доступ.',
        statusCode: HttpStatus.unauthorized,
      ));
    }
    final key = '${hostPlatform.name}:${state.installId.trim()}';
    final inFlight = _initialTrialFlights[key];
    if (inFlight != null) {
      return inFlight;
    }
    final provisioning = _provisionInitialTrial(
      state: state,
      hostPlatform: hostPlatform,
      client: client,
    );
    _initialTrialFlights[key] = provisioning;
    provisioning.then<void>(
      (_) => _removeInitialTrialFlight(key, provisioning),
      onError: (_, __) => _removeInitialTrialFlight(key, provisioning),
    );
    return provisioning;
  }

  Future<_StoredBootstrapState> _provisionInitialTrial({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required HttpClient client,
  }) async {
    final latest = await _loadState(hostPlatform);
    if (latest != null && latest.hasSession) {
      return latest;
    }
    final effectiveState =
        latest != null && latest.installId == state.installId ? latest : state;
    final file = await _stateFile(hostPlatform);
    // Keep an interrupted attempt across restarts without writing any
    // credential into the bootstrap JSON or using the public install ID as proof.
    final proof = await _withAppFirstStateFileLock(
      file,
      () => _sessionSecretStore.initialTrialProof(hostPlatform, effectiveState.installId),
    );
    final Map<String, dynamic> response;
    try {
      response = await _requestJson(
        method: 'POST',
        path: '/api/client/session/start-trial',
        client: client,
        headers: {_bootstrapProofHeader: proof},
        requireHttps: !_loopbackHosts.contains(Uri.parse(apiBaseUrl).host),
        body: <String, Object?>{
          'install_id': effectiveState.installId,
          'device_name': await _deviceName(hostPlatform),
          'platform': hostPlatform.name,
          if (!transportManifestEnabled &&
              (hostPlatform == HostPlatform.android || hostPlatform == HostPlatform.windows))
            'prepare_device_vless': true,
          if (hostPlatform == HostPlatform.windows && !transportManifestEnabled) ...{
            'prepare_awg31': true,
            'prepare_hy2': true,
          },
          'os_version': _trim(Platform.operatingSystemVersion, 64),
          'app_version': pokrovClientVersion,
          'locale': _trim(Platform.localeName, 32),
          'time_zone': _trim(DateTime.now().timeZoneName, 64),
        },
        hostPlatform: hostPlatform,
      );
    } on BootstrapFailure catch (failure) {
      if (failure.code == 'device_recovery_required') {
        await _sessionSecretStore.clearInitialTrialProof(hostPlatform, effectiveState.installId);
      }
      rethrow;
    }

    final session = _readMap(response['session']);
    final provisioning = _readMap(response['provisioning']);
    final managedManifest = _readMap(provisioning['managed_manifest']);
    final pair = _sessionPairFromResponse(response);
    if (pair == null) {
      throw const BootstrapFailure(
        'POKROV не смог завершить подготовку устройства.',
      );
    }

    final accountId = _readText(
      session['canonical_account_id'] ??
          response['canonical_account_id'] ??
          session['account_id'] ??
          response['account_id'],
    );
    final managedManifestPath = _readText(managedManifest['url']);

    return _withAppFirstStateFileLock(file, () async {
      final current = await _loadStateFromFile(hostPlatform, file);
      if (current != null && current.installId == effectiveState.installId &&
          current.hasSession && accountId.isNotEmpty &&
          current.accountId == accountId) {
        // Another initial request or login already won for this same account.
        // Keep its complete state and credentials; never overwrite them.
        return current;
      }
      if (current == null || current.installId != effectiveState.installId ||
          current.accountId != effectiveState.accountId ||
          current.sessionToken != effectiveState.sessionToken ||
          current.refreshToken != effectiveState.refreshToken ||
          current.expectsSecureSessionToken != effectiveState.expectsSecureSessionToken) {
        throw const BootstrapFailure(
          'Сессия изменилась. Повтори вход.', code: 'session_changed');
      }
      final nextState = current.copyWith(
        sessionToken: pair.accessToken,
        refreshToken: pair.refreshToken,
        accountId: accountId,
        managedManifestPath: _validatedManagedManifestPath(managedManifestPath),
        expectsSecureSessionToken: true,
      );
      await _runtimeStatsOutbox.rebindAccount(hostPlatform,
        legacyAccountId: _readText(session['account_id'] ?? response['account_id']),
        canonicalAccountId: _readText(session['canonical_account_id'] ?? response['canonical_account_id']),
        installId: nextState.installId);
      await _persistStateToFile(hostPlatform: hostPlatform, file: file, state: nextState);
      await _sessionSecretStore.clearInitialTrialProof(hostPlatform, effectiveState.installId);
      return nextState;
    });
  }

  void _removeInitialTrialFlight(
    String key,
    Future<_StoredBootstrapState> provisioning,
  ) {
    if (identical(_initialTrialFlights[key], provisioning)) {
      _initialTrialFlights.remove(key);
    }
  }

  AppFirstSessionCredentials? _sessionPairFromResponse(
    Map<String, dynamic> response,
  ) {
    final session = _readMap(response['session']);
    final accessToken = _readText(
      session['access_token'] ??
          session['session_token'] ??
          response['access_token'] ??
          response['session_token'],
    );
    if (accessToken.isEmpty) {
      return null;
    }
    return AppFirstSessionCredentials(
      accessToken: accessToken,
      refreshToken: _readText(
        session['refresh_token'] ?? response['refresh_token'],
      ),
    );
  }

  ({bool legacySession, String accountId}) _sessionAccountProof(
    _StoredBootstrapState state,
  ) {
    var legacySession = false;
    var accountId = state.accountId;
    // This only classifies the envelope and binds an authenticated reply to
    // its request. The server remains responsible for authentication.
    try {
      final parts = state.sessionToken.split('.');
      if (parts.length == 2) {
        final claims = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts.first))),
        );
        if (claims is Map) {
          legacySession = state.refreshToken.isEmpty &&
              claims['id'] is num && claims['exp'] is num &&
              claims['session_id'] == null && claims['device_id'] == null;
          if (claims['session_id'] is String && claims['device_id'] is String &&
              _readText(claims['account_id']).isNotEmpty) {
            accountId = _readText(claims['account_id']);
          }
        }
      }
    } on FormatException {
      // Unknown/malformed credentials must be rejected as supplied proof.
    }
    return (legacySession: legacySession, accountId: accountId);
  }

  Future<_StoredBootstrapState> _refreshSession({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
  }) {
    final key = '${hostPlatform.name}:${state.installId.trim()}:${state.accountId}:${state.refreshToken}';
    final inFlight = _refreshFlights[key];
    if (inFlight != null) {
      return inFlight;
    }
    final refresh = _refreshSessionWithLatestCredentials(
      state: state,
      hostPlatform: hostPlatform,
    );
    _refreshFlights[key] = refresh;
    refresh.then<void>(
      (_) => _removeRefreshFlight(key, refresh),
      onError: (_, __) => _removeRefreshFlight(key, refresh),
    );
    return refresh;
  }

  void _removeRefreshFlight(
    String key,
    Future<_StoredBootstrapState> refresh,
  ) {
    if (identical(_refreshFlights[key], refresh)) {
      _refreshFlights.remove(key);
    }
  }

  Future<_StoredBootstrapState> _refreshSessionWithLatestCredentials({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
  }) async {
    final refreshToken = state.refreshToken.trim();
    if (refreshToken.isEmpty) {
      throw const BootstrapFailure(
        'Сессия устройства истекла. Используй почту или код, чтобы восстановить доступ.',
        statusCode: HttpStatus.unauthorized,
      );
    }
    final latest = await _loadRefreshSuccessor(hostPlatform, state);
    if (latest.refreshToken != state.refreshToken ||
        latest.sessionToken != state.sessionToken) {
      return latest;
    }
    // Rotation belongs to the saved session, not to a caller's cancellable
    // profile/account operation. Always finish its guarded secure write.
    final client = _createHttpClient(hostPlatform);
    try {
      Map<String, dynamic>? response;
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          response = await _requestJson(
            method: 'POST', path: '/api/client/session/refresh',
            client: client, hostPlatform: hostPlatform,
            body: <String, Object?>{'refresh_token': refreshToken},
          );
          break;
        } on BootstrapFailure catch (error) {
          // The server can return the same unused successor for this exact
          // refresh. Retry a lost response once while that window is open.
          if (attempt != 0 ||
              !(error.operationalCode == 'API-002' ||
                error.operationalCode == 'API-003' ||
                const {500, 502, 503, 504}.contains(error.statusCode))) rethrow;
          await _delayScheduler(const Duration(milliseconds: 500));
          final current = await _loadRefreshSuccessor(hostPlatform, state);
          if (current.refreshToken != state.refreshToken ||
              current.sessionToken != state.sessionToken) return current;
        }
      }
      final receipt = response!;
      final pair = _sessionPairFromResponse(receipt);
      if (pair == null || pair.refreshToken.trim().isEmpty) {
        throw const BootstrapFailure(
          'POKROV не получил полную сессию устройства. Повтори запрос.',
          operationalCode: 'API-008',
        );
      }
      final session = _readMap(receipt['session']);
      final file = await _stateFile(hostPlatform);
      return await _withAppFirstStateFileLock(file, () async {
        final current = await _loadStateFromFile(hostPlatform, file, resumeSession: !state.hasSession);
        // A refresh response cannot resurrect credentials after logout/login.
        // Keep concurrent profile updates while replacing only this pair.
        if (current == null ||
            current.installId != state.installId ||
            current.accountId != state.accountId ||
            current.sessionToken != state.sessionToken ||
            current.refreshToken != refreshToken) {
          throw const BootstrapFailure(
            'Сессия изменилась. Повтори вход.',
            code: 'session_changed',
          );
        }
        final nextState = current.copyWith(
          sessionToken: pair.accessToken,
          refreshToken: pair.refreshToken,
          accountId: _readText(
            session['canonical_account_id'] ??
                receipt['canonical_account_id'] ??
                session['account_id'] ??
                receipt['account_id'],
            fallback: current.accountId,
          ),
          expectsSecureSessionToken: true,
        );
        await _runtimeStatsOutbox.rebindAccount(
          hostPlatform,
          legacyAccountId: _readText(
            session['account_id'] ?? receipt['account_id'],
          ),
          canonicalAccountId: _readText(
            session['canonical_account_id'] ?? receipt['canonical_account_id'],
          ),
          installId: nextState.installId,
        );
        await _persistStateToFile(
          hostPlatform: hostPlatform,
          file: file,
          state: nextState,
        );
        return nextState;
      });
    } on BootstrapFailure catch (error) {
      if (const {
        'auth_session_expired', 'fresh_auth_required', 'device_recovery_required',
        'refresh_token_invalid', 'refresh_reuse_detected', 'refresh_expired',
        'session_revoked', 'session_state_changed', 'device_revoked',
        'device_not_found', 'account_not_found', 'account_unavailable',
        'device_credential_changed', 'session_epoch_changed', 'session_identity_changed',
      }.contains(error.code)) {
        final latest = await _readSessionPair(hostPlatform, state.installId);
        if (_credentialsHaveAdvanced(latest, state)) {
          return _loadRefreshSuccessor(hostPlatform, state);
        }
        if (const {'refresh_expired', 'refresh_token_invalid', 'session_revoked',
            'auth_session_expired'}.contains(error.code)) {
          return _resumeWithDeviceKey(hostPlatform, state, error);
        }
        return _rejectSession(hostPlatform, state, error);
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  Future<Never> _rejectSession(HostPlatform hostPlatform,
      _StoredBootstrapState state, BootstrapFailure error) async {
    final file = await _stateFile(hostPlatform);
    await _withAppFirstStateFileLock(file, () async {
      final current = await _loadStateFromFile(
          hostPlatform, file, allowMissingSession: true);
      if (current == null || current.installId != state.installId ||
          current.accountId != state.accountId ||
          current.sessionToken != state.sessionToken ||
          current.refreshToken != state.refreshToken) {
        throw const BootstrapFailure(
            'Сессия изменилась. Повтори вход.', code: 'session_changed');
      }
      // An access denial by a feature endpoint does not revoke the device.
      if (const {'session_revoked', 'device_revoked', 'device_not_found',
          'device_credential_changed', 'account_unavailable', 'account_not_found',
          'session_epoch_changed', 'session_identity_changed', 'refresh_reuse_detected'}
          .contains(error.code)) {
        await _forgetDeviceKey(hostPlatform, current);
      }
      await _persistStateToFile(hostPlatform: hostPlatform, file: file,
        state: current.copyWith(sessionToken: '', refreshToken: '',
            expectsSecureSessionToken: true));
      try {
        await _managedProfileCache.clear(hostPlatform.name);
      } on Object {
        // The missing secure pair also prevents loading a cached profile.
      }
    });
    throw BootstrapFailure(
      error.reason != null ? error.message
          : 'Сессия устройства истекла. Используй почту или код, чтобы восстановить доступ.',
      statusCode: HttpStatus.unauthorized,
      operation: error.operation,
      code: error.code.isEmpty ? 'auth_session_expired' : error.code,
      requestId: error.requestId,
      sessionRejected: true,
    );
  }

  bool _credentialsHaveAdvanced(
    AppFirstSessionCredentials? credentials,
    _StoredBootstrapState state,
  ) {
    if (credentials == null || !credentials.hasAccessToken) {
      return false;
    }
    if (credentials.refreshToken.trim() != state.refreshToken.trim()) {
      return true;
    }
    return state.sessionToken.trim().isNotEmpty &&
        credentials.accessToken.trim() != state.sessionToken.trim();
  }

  Future<_StoredBootstrapState> _loadRefreshSuccessor(
    HostPlatform hostPlatform,
    _StoredBootstrapState previous,
  ) async {
    final file = await _stateFile(hostPlatform);
    return _withAppFirstStateFileLock(file, () async {
      final current = await _loadStateFromFile(hostPlatform, file, resumeSession: !previous.hasSession);
      if (current == null ||
          (!current.hasSession && (current.refreshToken.isEmpty || current.refreshToken != previous.refreshToken)) ||
          current.installId != previous.installId ||
          previous.accountId.isEmpty || current.accountId != previous.accountId) {
        throw const BootstrapFailure(
          'Сессия изменилась. Повтори вход.', code: 'session_changed');
      }
      // A concurrent rotation may win, but its tokens must travel with its
      // own account and profile state, not a copy of the previous identity.
      return current;
    });
  }

  Future<void> _syncRoutePolicy({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required HttpClient client,
    void Function(String, int?)? onProgress,
  }) async {
    await _requestJson(
      method: 'POST',
      path: '/api/client/route-policy',
      client: client,
      onProgress: onProgress,
      bearerToken: state.sessionToken,
      hostPlatform: hostPlatform,
      body: <String, Object?>{
        'route_mode': _routeModeWireValue(routeMode),
        'requires_elevated_privileges': hostPlatform.supportsSelectedAppsMode &&
            routeMode == RouteMode.selectedApps,
      },
    );
  }

  Future<Map<String, dynamic>> _waitForSecondExit(
    Map<String, dynamic> profile, {
    required HostPlatform platform,
    required _ManagedProfileRequests owner,
    required Future<Map<String, dynamic>> Function(HttpClient) refresh,
    required Future<void> Function(Duration) delay,
    required Stopwatch profileClock,
    required int requestMs,
    required void Function(Map<String, int>) record,
  }) async {
    final initial = _readMap(_readMap(profile['provisioning'])['first_connect']);
    if (initial.isEmpty) return profile;
    final wait = Stopwatch()..start();
    int remaining(Map<String, dynamic> info) {
      final ms = info['reserve_remaining_ms'];
      if (info['ready_exits'] != 1 || ms is! int) return 0;
      return ms.clamp(0, 4000);
    }

    // Subtract the network part of the first round trip. A response from a
    // different API may shorten this deadline, never start another window.
    final serverMs = initial['server_ms'];
    var budget = remaining(initial) - (serverMs is int ? max<int>(0, requestMs - serverMs) : 0);
    var info = initial;
    HttpClient? reserve;
    try {
      while (budget - wait.elapsedMilliseconds > 100) {
        await delay(Duration(milliseconds: min(500, budget - wait.elapsedMilliseconds - 100)));
        owner.requireActive();
        final left = budget - wait.elapsedMilliseconds;
        if (left <= 0) break;
        reserve ??= owner.attach(_createHttpClient(platform));
        final next = await owner.wait(refresh(reserve).timeout(Duration(milliseconds: left)));
        owner.requireActive();
        if (next['status'] == 'access_preparing') return next;
        final updated = _readMap(_readMap(next['provisioning'])['first_connect']);
        if (updated.isEmpty) break;
        profile = next;
        info = updated;
        budget = min(budget, wait.elapsedMilliseconds + remaining(info));
      }
    } on TimeoutException {
      owner.requireActive();
    } on BootstrapFailure catch (error) {
      owner.requireActive();
      final status = error.observedHttpStatus ?? error.statusCode;
      if (error.sessionRejected || status == 401 || status == 403 ||
          !((status != null && status >= 500) || const {
            'request_socket', 'request_timeout', 'origin_socket', 'origin_timeout',
          }.contains(error.apiFailureKind))) rethrow;
    } finally {
      if (reserve != null) owner.close(reserve);
    }
    owner.requireActive();
    record({
      for (final field in const ['rights_ms', 'first_ack_age_ms', 'reserve_ready_ms', 'ready_exits', 'ready_bridges'])
        if (info[field] case final int value when value >= 0 &&
            value <= (field.startsWith('ready_') ? 10000 : 86400000)) field: value,
      'profile_ms': profileClock.elapsedMilliseconds.clamp(0, 3600000),
      'reserve_wait_ms': wait.elapsedMilliseconds.clamp(0, 3600000),
    });
    return profile;
  }

  Future<_ManagedManifestEnvelope> _fetchManagedManifest({
    void Function()? onActivationPending,
    bool autoProbe = false,
    void Function(Map<String, int>)? onFirstConnect,
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required String preferredNodeCode,
    required String preferredVariantId,
    required HttpClient client,
    String tcpFallbackFromRevision = '',
    Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease,
    String selectedCandidateRef = '',
    String manualWhitelistProfile = '',
    bool includeReserves = false,
    bool waitForVpnNode = false,
    String preferredCountryCode = '',
    Duration? profileTimeout,
    Future<void> Function(Duration)? waitForRetry,
    void Function()? onAccessPreparing,
    void Function()? onMaterialize,
    void Function(String, int?)? onProgress,
  }) async {
    final path = _validatedManagedManifestPath(state.managedManifestPath);
    // The user preference remains in cache inputs; an exact candidate can use
    // another exit in that country and must request/validate its own node.
    final normalizedPreferredNode = selectedCandidateRef.isEmpty
        ? preferredNodeCode.trim().toLowerCase()
        : selectedCandidateRef == pokrovDirectWarpCandidateRef
            ? '' : selectedCandidateRef.split(':').first;
    var requestPath = normalizedPreferredNode.isEmpty
        ? path
        : '$path${path.contains('?') ? '&' : '?'}selected_node_code=${Uri.encodeQueryComponent(normalizedPreferredNode)}';
    if (preferredCountryCode.isNotEmpty) {
      requestPath += '${requestPath.contains('?') ? '&' : '?'}selected_country_code=${Uri.encodeQueryComponent(preferredCountryCode)}';
    }
    if (tcpFallbackFromRevision.isNotEmpty) {
      requestPath +=
          '${requestPath.contains('?') ? '&' : '?'}fallback_from_revision=${Uri.encodeQueryComponent(tcpFallbackFromRevision)}';
    }
    if (!transportManifestEnabled && runtimeFeatures.isNotEmpty && preferredVariantId == 'direct') {
      final query = <String, String>{
        'catalog_version': '1', 'client_platform': hostPlatform.name,
        'candidate_material_limit': selectedCandidateRef.isNotEmpty && !includeReserves ? '1'
            : '${6 + runtimeFeatures.intersection(_additionalCatalogFeatures).length}',
        'client_release': _managedCatalogClientRelease,
        'runtime_features': _catalogFeatures(hostPlatform, runtimeFeatures.where(
            (feature) => feature != RuntimeTransportFeature.vkVless && feature != RuntimeTransportFeature.avitoVless)),
        if (coreRelease != null && coreRelease.isNotEmpty) 'core_release': coreRelease,
        if (selectedCandidateRef.isNotEmpty) 'selected_candidate_ref': selectedCandidateRef,
        if (preferredNodeCode.isNotEmpty && selectedCandidateRef.isEmpty && manualWhitelistProfile.isEmpty)
          'selected_ingress': 'direct',
        'whitelist_profile': manualWhitelistProfile.isEmpty ? 'none' : manualWhitelistProfile,
        'relay_catalog': 'true',
      };
      requestPath += '${requestPath.contains('?') ? '&' : '?'}${Uri(queryParameters: query).query}';
    } else if (!transportManifestEnabled &&
        (hostPlatform == HostPlatform.android || hostPlatform == HostPlatform.windows)) {
      requestPath += '${requestPath.contains('?') ? '&' : '?'}runtime_features=pokrov_device_vless_v1'
          '&client_platform=${hostPlatform.name}';
    }
    requestPath += '${requestPath.contains('?') ? '&' : '?'}report_run_id=$_runtimeReportRunId';
    String? carrierHeader;
    if (hostPlatform == HostPlatform.android) {
      onProgress?.call('candidate_network', null);
      try {
        final network = await _appFirstRuntimeEngineChannel
            .invokeMapMethod<String, dynamic>('runtimeEngine.candidateNetwork')
            .timeout(const Duration(seconds: 2));
        final mccMnc = network?['mcc_mnc'];
        if (network?['network_class'] == 'cellular' && mccMnc is String &&
            RegExp(r'^\d{5,6}$').hasMatch(mccMnc)) {
          carrierHeader = 'mcc_mnc:$mccMnc';
        }
      } on Object {
        // A missing cellular observation must not block profile delivery.
      }
    }
    final preparingPullLimit =
        profileTimeout == const Duration(seconds: 40) ? 16 : 6;
    Map<String, dynamic> response;
    int? responseStatus;
    String? responseRequestId;
    final profileClock = Stopwatch()..start();
    Future<Map<String, dynamic>> pull(HttpClient transport) => _requestJson(
        method: 'GET',
        path: requestPath,
        client: transport,
        allowRetries: identical(transport, client),
        bearerToken: state.sessionToken,
        hostPlatform: hostPlatform,
        headers: {'X-POKROV-Access-Preparing': '1',
          if (waitForVpnNode) 'X-POKROV-Require-Exit': '1',
          if (autoProbe) 'X-POKROV-Auto-Probe': '1',
          if (onFirstConnect != null) 'X-POKROV-First-Connect': '1',
          if (carrierHeader != null) 'X-Portal-Carrier': carrierHeader},
        onProgress: onProgress,
        onResponse: (status, requestId) {
          responseStatus = status;
          responseRequestId = requestId;
        },
        waitForRetry: waitForRetry,
      );
    var checkedReserve = false;
    for (var attempt = 0; ; attempt += 1) {
      final started = profileClock.elapsedMilliseconds;
      response = await pull(client);
      if (onFirstConnect != null && !checkedReserve && response['status'] != 'access_preparing') {
        final owner = _managedRequestOwners[client]!;
        if (_readMap(_readMap(response['provisioning'])['first_connect'])['ready_exits'] == 1) {
          checkedReserve = true;
        }
        response = await _waitForSecondExit(response, platform: hostPlatform, owner: owner,
            refresh: pull, delay: waitForRetry ?? _delayScheduler, profileClock: profileClock,
            requestMs: profileClock.elapsedMilliseconds - started, record: onFirstConnect);
      }
      final onlyLocalWarp = waitForVpnNode && switch (response['transport_catalog']) {
        {'candidates': [{'candidate_ref': pokrovDirectWarpCandidateRef}]} => true,
        _ => false,
      };
      if (response['status'] != 'access_preparing' && !onlyLocalWarp) break;
      onAccessPreparing?.call();
      if (onActivationPending != null && (onlyLocalWarp ||
          responseStatus == HttpStatus.accepted && response['status'] == 'access_preparing')) {
        onActivationPending();
      } else if (attempt >= preparingPullLimit - 1) {
        throw BootstrapFailure(
          'Доступ ещё готовится. Нажми «Подключить», чтобы повторить попытку.',
          code: 'access_preparing', operationalCode: 'API-011',
          operation: 'GET $_defaultManagedManifestPath',
          observedHttpStatus: responseStatus, requestId: responseRequestId,
        );
      }
      final retrySeconds = response['retry_after_seconds'];
      var delay = const Duration(seconds: 2);
      if (retrySeconds is int) {
        delay = Duration(seconds: retrySeconds.clamp(1, 5));
      } else if (onlyLocalWarp && attempt == 0) {
        // The API may already have waited for the first exit before sending WARP.
        final serverMs = _readMap(_readMap(response['provisioning'])['first_connect'])['server_ms'];
        delay = serverMs is int && serverMs >= 1000
            ? const Duration(milliseconds: 250)
            : const Duration(seconds: 1);
      }
      await (waitForRetry ?? _delayScheduler)(delay);
    }
    onMaterialize?.call();
    try {
      return await _decodeManagedManifestResponse(response, state: state, hostPlatform: hostPlatform,
          routeMode: routeMode, selectedApps: selectedApps, normalizedPreferredNode: normalizedPreferredNode,
          preferredVariantId: preferredVariantId, path: path, verifiedAt: DateTime.now().toUtc(), client: client,
          tcpFallbackFromRevision: tcpFallbackFromRevision, runtimeFeatures: runtimeFeatures, coreRelease: coreRelease,
          selectedCandidateRef: selectedCandidateRef, preferredCountryCode: preferredCountryCode);
    } on BootstrapFailure catch (error) {
      if (error.operation != null || (!managedProfileFailureKinds.contains(error.apiFailureKind) &&
          error.operationalCode != 'API-011')) rethrow;
      throw BootstrapFailure(error.message, code: error.code, operationalCode: error.operationalErrorCode,
          operation: 'GET $_defaultManagedManifestPath', apiFailureKind: error.apiFailureKind,
          observedHttpStatus: responseStatus, requestId: responseRequestId);
    } on TransportManifestFailure catch (error) {
      if (!managedProfileFailureKinds.contains(error.managedProfileFailureKind)) rethrow;
      throw TransportManifestFailure(error.code,
          observedHttpStatus: responseStatus, requestId: responseRequestId);
    }
  }

  String _validatedManagedManifestPath(String value) {
    final candidate = value.trim();
    if (candidate.isEmpty) {
      return _defaultManagedManifestPath;
    }
    final uri = Uri.tryParse(candidate);
    final safeQueryValue = RegExp(r'^[a-zA-Z0-9._~-]{0,96}$');
    final hasSafeQuery = uri != null &&
        uri.queryParametersAll.length <= 8 &&
        uri.queryParametersAll.entries.every(
          (entry) =>
              RegExp(r'^[a-zA-Z0-9_]{1,32}$').hasMatch(entry.key) &&
              entry.value.length <= 4 &&
              entry.value.every(safeQueryValue.hasMatch),
        );
    if (uri == null ||
        uri.hasScheme ||
        uri.hasAuthority ||
        uri.host.isNotEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.fragment.isNotEmpty ||
        uri.path != _defaultManagedManifestPath ||
        !hasSafeQuery) {
      throw const BootstrapFailure(
        'Не удалось прочитать сохранённые настройки VPN. Обнови доступ и попробуй подключиться снова.',
        operation: 'managed_profile', apiFailureKind: 'managed_path_invalid',
      );
    }
    return uri.toString();
  }

  Future<String> _materializeRuntimeConfig({
    required String rawConfigPayload,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required String preferredNodeCode,
    required String preferredVariantId,
    required SmartConnectProfile? smartConnect,
    required Map<String, dynamic> supportContext,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
    bool directWarp = false,
  }) async {
    if ((routeMode == RouteMode.selectedApps ||
            routeMode == RouteMode.excludedApps) &&
        selectedApps.isEmpty) {
      throw const BootstrapFailure(
        'Выбери хотя бы одно приложение в Настройках → «Что идёт через POKROV».',
        apiFailureKind: 'profile_apps_empty',
      );
    }
    final baseConfig = _decodeManagedConfig(rawConfigPayload);
    _applyRealityTlsFragmentPolicy(
      baseConfig: baseConfig,
      supportContext: supportContext,
    );
    final preferredNode = _verifiedPreferredSmartConnectNode(
      preferredNodeCode: preferredNodeCode,
      smartConnect: smartConnect,
    );
    final normalizedPreferredVariant = preferredNode == null
        ? 'direct'
        : normalizeClientLocationVariantId(preferredVariantId);
    if (normalizedPreferredVariant == null) {
      throw const BootstrapFailure('Выбранный вариант подключения недоступен.', apiFailureKind: 'profile_variant_invalid');
    }
    final ruBridgeEndpoints = _readSafeRuBridgeEndpoints(baseConfig);
    if (hostPlatform != HostPlatform.android &&
        _looksRuntimeReady(baseConfig)) {
      final sanitized = _sanitizeRuntimeReadyConfig(
        baseConfig: baseConfig,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
      _promotePreferredSmartConnectOutbound(
        config: sanitized,
        preferredNode: preferredNode,
        preferredVariantId: normalizedPreferredVariant,
        ruBridgeEndpoints: ruBridgeEndpoints,
        allowDirectInsertion: true,
      );
      return const JsonEncoder.withIndent('  ').convert(sanitized);
    }
    final runtimeConfig = _buildRuntimeConfig(
      baseConfig: baseConfig,
      hostPlatform: hostPlatform,
      routeMode: routeMode,
      selectedApps: selectedApps,
      supportContext: supportContext,
      clientRuleSetCatalog: clientRuleSetCatalog,
      directWarp: directWarp,
    );
    _promotePreferredSmartConnectOutbound(
      config: runtimeConfig,
      preferredNode: preferredNode,
      preferredVariantId: normalizedPreferredVariant,
      ruBridgeEndpoints: ruBridgeEndpoints,
      allowDirectInsertion: true,
    );
    return const JsonEncoder.withIndent('  ').convert(runtimeConfig);
  }

  SmartConnectNode? _verifiedPreferredSmartConnectNode({
    required String preferredNodeCode,
    required SmartConnectProfile? smartConnect,
  }) {
    final code = preferredNodeCode.trim().toLowerCase();
    if (code.isEmpty) {
      return null;
    }
    if (smartConnect == null || !smartConnect.eligible) {
      throw const BootstrapFailure('Выбранная локация недоступна.', apiFailureKind: 'profile_location_unavailable');
    }
    final matches = smartConnect.shortlist
        .where((node) => node.code.trim().toLowerCase() == code)
        .toList(growable: false);
    if (matches.length != 1) {
      throw const BootstrapFailure('Выбранная локация недоступна.', apiFailureKind: 'profile_location_unavailable');
    }
    return matches.single;
  }

  void _promotePreferredSmartConnectOutbound({
    required Map<String, dynamic> config,
    required SmartConnectNode? preferredNode,
    String preferredVariantId = 'direct',
    List<_SafeRuBridgeEndpoint> ruBridgeEndpoints =
        const <_SafeRuBridgeEndpoint>[],
    bool allowDirectInsertion = false,
  }) {
    if (preferredNode == null) {
      return;
    }
    final outbounds = _readListOfMaps(config['outbounds'])
        .map((outbound) => Map<String, dynamic>.from(outbound))
        .toList(growable: true);
    final expectedTags = <String>{
      preferredNode.outboundTag.trim(),
      preferredNode.code.trim(),
      _legacySmartConnectOutboundTag(preferredNode),
    }..removeWhere((tag) => tag.isEmpty);
    final host = preferredNode.probeHost.trim().toLowerCase();
    final port = preferredNode.probePort;
    var matchingProxyOutbounds = outbounds.where((outbound) {
      return _isProxyTransportOutbound(outbound) &&
          _readText(outbound['detour']).isEmpty &&
          expectedTags.contains(_readText(outbound['tag']).trim());
    }).toList(growable: false);
    if (matchingProxyOutbounds.isEmpty && host.isNotEmpty && port > 0) {
      matchingProxyOutbounds = outbounds.where((outbound) {
        return _isProxyTransportOutbound(outbound) &&
            _readText(outbound['detour']).isEmpty &&
            _readText(outbound['server']).trim().toLowerCase() == host &&
            _readInt(outbound['server_port']) == port &&
            _readText(outbound['tag']).isNotEmpty;
      }).toList(growable: false);
    }
    if (matchingProxyOutbounds.length != 1) {
      throw const BootstrapFailure('Выбранная локация недоступна.', apiFailureKind: 'profile_outbound_mismatch');
    }
    final route = _readMap(config['route']);
    var finalTag = _readText(route['final']);
    var finalOutbounds = outbounds
        .where((outbound) => _readText(outbound['tag']) == finalTag)
        .toList(growable: false);
    if (finalOutbounds.length == 1 &&
        _readText(finalOutbounds.single['type']).toLowerCase() == 'direct') {
      // Selected Windows apps use a process rule; the default stays direct.
      final processTags = _readListOfMaps(route['rules'])
          .where((rule) => rule.containsKey('process_name'))
          .map((rule) => _readText(rule['outbound']))
          .toSet();
      finalOutbounds = outbounds.where((outbound) {
        return processTags.contains(_readText(outbound['tag'])) &&
            _readText(outbound['type']).toLowerCase() == 'selector';
      }).toList(growable: false);
      if (finalOutbounds.length == 1) {
        finalTag = _readText(finalOutbounds.single['tag']);
      }
    }
    if (finalTag.isEmpty ||
        finalOutbounds.length != 1 ||
        _readText(finalOutbounds.single['type']).toLowerCase() != 'selector') {
      throw const BootstrapFailure('Выбранная локация недоступна.', apiFailureKind: 'profile_selector_invalid');
    }
    final selector = finalOutbounds.single;
    final baseSelectedTag = _readText(matchingProxyOutbounds.single['tag']);
    final finalSelectorTargets = _readTagList(selector['outbounds']);
    final normalizedVariant =
        normalizeClientLocationVariantId(preferredVariantId);
    if (normalizedVariant == null) {
      throw const BootstrapFailure('Выбранный вариант подключения недоступен.', apiFailureKind: 'profile_variant_invalid');
    }
    final nestedSelectors = outbounds.where((outbound) {
      return _readText(outbound['tag']) != finalTag &&
          _readText(outbound['type']).toLowerCase() == 'selector' &&
          _readTagList(outbound['outbounds']).contains(baseSelectedTag);
    }).toList(growable: false);
    if (nestedSelectors.length > 1) {
      throw const BootstrapFailure('Выбранная локация недоступна.', apiFailureKind: 'profile_selector_invalid');
    }
    final usesNestedSelector = nestedSelectors.length == 1 &&
        finalSelectorTargets.contains(_readText(nestedSelectors.single['tag']));
    final targetSelector =
        usesNestedSelector ? nestedSelectors.single : selector;
    final targetSelectorTag = _readText(targetSelector['tag']);
    final targetSelectorTargets = _readTagList(targetSelector['outbounds']);
    final baseLocationTag = baseSelectedTag.endsWith(' · Обычный')
        ? baseSelectedTag.substring(
            0,
            baseSelectedTag.length - ' · Обычный'.length,
          )
        : baseSelectedTag;
    var selectedTag = baseSelectedTag;
    if (normalizedVariant != 'direct') {
      final endpointMatches = ruBridgeEndpoints
          .where((endpoint) => endpoint.id == normalizedVariant)
          .toList(growable: false);
      if (endpointMatches.length != 1) {
        throw const BootstrapFailure(
          'Выбранный вариант подключения недоступен.',
          apiFailureKind: 'profile_bridge_missing',
        );
      }
      final expectedBridgeTags = <String>{
        '$baseLocationTag · ${endpointMatches.single.label}',
        '$baseSelectedTag · ${endpointMatches.single.label}',
      };
      final bridgeMatches = outbounds.where((outbound) {
        return _isProxyTransportOutbound(outbound) &&
            expectedBridgeTags.contains(_readText(outbound['tag'])) &&
            targetSelectorTargets.contains(_readText(outbound['tag'])) &&
            _readText(outbound['detour']).isNotEmpty;
      }).toList(growable: false);
      if (bridgeMatches.length != 1) {
        throw const BootstrapFailure(
          'Выбранный вариант подключения недоступен.',
          apiFailureKind: 'profile_bridge_invalid',
        );
      }
      final bridgeDetour = _readText(bridgeMatches.single['detour']);
      final detourMatches = outbounds.where((outbound) {
        return _isProxyTransportOutbound(outbound) &&
            _readText(outbound['tag']) == bridgeDetour;
      }).toList(growable: false);
      if (detourMatches.length != 1) {
        throw const BootstrapFailure(
          'Выбранный вариант подключения недоступен.',
          apiFailureKind: 'profile_detour_invalid',
        );
      }
      selectedTag = _readText(bridgeMatches.single['tag']);
    }
    if (!targetSelectorTargets.contains(selectedTag) &&
        !(allowDirectInsertion && normalizedVariant == 'direct')) {
      throw const BootstrapFailure('Выбранный вариант подключения недоступен.', apiFailureKind: 'profile_variant_invalid');
    }
    targetSelector['outbounds'] = <String>[
      selectedTag,
      ...targetSelectorTargets.where((tag) => tag != selectedTag),
    ];
    targetSelector['default'] = selectedTag;
    final finalSelectedTag =
        usesNestedSelector ? targetSelectorTag : selectedTag;
    if (!finalSelectorTargets.contains(finalSelectedTag) &&
        !(!usesNestedSelector &&
            allowDirectInsertion &&
            normalizedVariant == 'direct')) {
      throw const BootstrapFailure('Выбранный вариант подключения недоступен.', apiFailureKind: 'profile_selector_invalid');
    }
    selector['outbounds'] = <String>[
      finalSelectedTag,
      ...finalSelectorTargets.where((tag) => tag != finalSelectedTag),
    ];
    selector['default'] = finalSelectedTag;
    _installRuntimeVariantProbe(
      config: config,
      outbounds: outbounds,
      baseSelectedTag: baseSelectedTag,
      baseLocationTag: baseLocationTag,
      selectedVariantId: normalizedVariant,
      ruBridgeEndpoints: ruBridgeEndpoints,
      targetSelectorTargets: targetSelectorTargets,
    );
    config['outbounds'] = outbounds;
  }

  void _installRuntimeVariantProbe({
    required Map<String, dynamic> config,
    required List<Map<String, dynamic>> outbounds,
    required String baseSelectedTag,
    required String baseLocationTag,
    required String selectedVariantId,
    required List<_SafeRuBridgeEndpoint> ruBridgeEndpoints,
    required List<String> targetSelectorTargets,
  }) {
    final mappings = <Map<String, String>>[
      <String, String>{'id': 'direct', 'outbound_tag': baseSelectedTag},
    ];
    for (final endpoint in ruBridgeEndpoints) {
      final expectedTags = <String>{
        '$baseLocationTag · ${endpoint.label}',
        '$baseSelectedTag · ${endpoint.label}',
      };
      final matches = outbounds.where((outbound) {
        final tag = _readText(outbound['tag']);
        return _isProxyTransportOutbound(outbound) &&
            expectedTags.contains(tag) &&
            targetSelectorTargets.contains(tag) &&
            _readText(outbound['detour']).isNotEmpty;
      }).toList(growable: false);
      if (matches.length == 1) {
        mappings.add(<String, String>{
          'id': endpoint.id,
          'outbound_tag': _readText(matches.single['tag']),
        });
      }
    }
    final scopedMappings = selectedVariantId == 'direct'
        ? mappings
        : mappings
            .where((mapping) => mapping['id'] == selectedVariantId)
            .toList(growable: false);
    final uniqueTags = scopedMappings
        .map((mapping) => mapping['outbound_tag'] ?? '')
        .where((tag) => tag.isNotEmpty)
        .toSet();
    if (uniqueTags.length != scopedMappings.length || uniqueTags.isEmpty) {
      return;
    }
    final existingTags = outbounds
        .map((outbound) => _readText(outbound['tag']))
        .where((tag) => tag.isNotEmpty)
        .toSet();
    var groupTag = 'pokrov-variant-probe';
    var suffix = 2;
    while (existingTags.contains(groupTag)) {
      groupTag = 'pokrov-variant-probe-$suffix';
      suffix += 1;
    }
    outbounds.add(<String, dynamic>{
      'type': 'urltest',
      'tag': groupTag,
      'outbounds': uniqueTags.toList(growable: false),
      'url': _androidCoreEgressProbeUrl,
      'interval': '10m0s',
      'tolerance': 1,
      'interrupt_exist_connections': false,
    });
    final meta = Map<String, dynamic>.from(_readMap(config['_meta']));
    meta['runtime_variant_probe'] = <String, dynamic>{
      'group_tag': groupTag,
      'mappings': scopedMappings,
    };
    config['_meta'] = meta;
  }

  List<_SafeRuBridgeEndpoint> _readSafeRuBridgeEndpoints(
    Map<String, dynamic> config,
  ) {
    final ruBridge = _readMap(_readMap(config['_meta'])['ru_bridge']);
    if (!_readBool(ruBridge['enabled'])) {
      return const <_SafeRuBridgeEndpoint>[];
    }
    final endpoints = <_SafeRuBridgeEndpoint>[];
    for (final item in _readListOfMaps(ruBridge['endpoints'])) {
      final id = normalizeClientLocationVariantId(_readText(item['id']));
      final label = _clientLocationVariantText(
        item['label'],
        maxLength: 48,
      );
      if (id == null || id == 'direct' || label.isEmpty) {
        continue;
      }
      endpoints.add(_SafeRuBridgeEndpoint(id: id, label: label));
    }
    return List<_SafeRuBridgeEndpoint>.unmodifiable(endpoints);
  }

  String _legacySmartConnectOutboundTag(SmartConnectNode node) {
    final rawCode = node.code.trim().toLowerCase();
    if (rawCode.contains('free')) {
      return '🇳🇱 NL Free';
    }
    final base = rawCode.split(RegExp(r'[_.-]')).first;
    const flags = <String, String>{
      'pl': '🇵🇱',
      'it': '🇮🇹',
      'us': '🇺🇸',
      'nl': '🇳🇱',
      'brain': '🇩🇪',
      'de': '🇩🇪',
      'ru': '🇷🇺',
    };
    const names = <String, String>{
      'pl': 'Польша',
      'it': 'Италия',
      'us': 'США',
      'nl': 'Нидерланды',
      'brain': 'Германия',
      'de': 'Германия',
      'ru': 'Россия',
    };
    final fallbackName = node.country.trim();
    final name = names[base] ??
        (fallbackName.isNotEmpty
            ? fallbackName
            : base.isNotEmpty
                ? base.toUpperCase()
                : rawCode);
    var suffix = rawCode.startsWith(base)
        ? rawCode.substring(base.length).replaceFirst(RegExp(r'^[._ -]+'), '')
        : '';
    suffix = suffix
        .split(RegExp(r'[._-]+'))
        .where((part) => part.isNotEmpty)
        .map(
          (part) => int.tryParse(part) != null
              ? part
              : '${part.substring(0, 1).toUpperCase()}${part.substring(1).toLowerCase()}',
        )
        .join(' ');
    return <String>[
      flags[base] ?? '🏳️',
      name,
      if (suffix.isNotEmpty) suffix,
    ].join(' ');
  }

  Map<String, dynamic> _decodeManagedConfig(Object payload) {
    const message = 'Не удалось прочитать настройки VPN. Попробуй подключиться ещё раз.';
    final Object? decoded;
    try {
      decoded = payload is String ? jsonDecode(payload) : payload;
    } on FormatException {
      throw const BootstrapFailure(message, apiFailureKind: 'config_json_syntax');
    }
    if (decoded is! Map) {
      throw const BootstrapFailure(message, apiFailureKind: 'config_not_object');
    }
    return _readMap(decoded);
  }

  _ManagedManifestEnvelope _promoteSelectedSmartConnectNode({
    required _ManagedManifestEnvelope manifest,
    required String selectedNodeCode,
  }) {
    final preferredNode = _verifiedPreferredSmartConnectNode(
      preferredNodeCode: selectedNodeCode,
      smartConnect: manifest.payload.smartConnect,
    );
    final config = _decodeManagedConfig(manifest.payload.configPayload);
    _promotePreferredSmartConnectOutbound(
      config: config,
      preferredNode: preferredNode,
      allowDirectInsertion: true,
    );
    return _ManagedManifestEnvelope(
      payload: manifest.payload.copyWith(
        configPayload: const JsonEncoder.withIndent('  ').convert(config),
        resolvedNodeCode: selectedNodeCode.trim().toLowerCase(),
      ),
      profileRevision: manifest.profileRevision,
      managedManifestPath: manifest.managedManifestPath,
      response: manifest.response,
      verifiedAt: manifest.verifiedAt,
    );
  }

  bool _looksRuntimeReady(Map<String, dynamic> config) {
    final inbounds = config['inbounds'];
    if (inbounds is! List || inbounds.isEmpty) {
      return false;
    }
    final route = config['route'];
    return route is Map && route.isNotEmpty;
  }

  Map<String, dynamic> _sanitizeRuntimeReadyConfig({
    required Map<String, dynamic> baseConfig,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    final sanitized = Map<String, dynamic>.from(baseConfig)..remove('_meta');
    if (hostPlatform == HostPlatform.linux) {
      sanitized.remove('experimental');
    }
    if (hostPlatform == HostPlatform.windows ||
        (hostPlatform == HostPlatform.linux &&
            routeMode == RouteMode.fullTunnel)) {
      final outbounds = _readListOfMaps(sanitized['outbounds']);
      final directTag = _ensureAuxiliaryOutbound(
        outbounds,
        outbounds.map((outbound) => _readText(outbound['tag'])).toSet(),
        preferredTag: 'direct',
        type: 'direct',
      );
      final transportTags = <String>[
        ...outbounds
            .where(_isProxyTransportOutbound)
            .map((outbound) => _readText(outbound['tag'])),
        ..._readListOfMaps(sanitized['endpoints'])
            .where((endpoint) =>
                _readText(endpoint['type']).toLowerCase() == 'awg')
            .map((endpoint) => _readText(endpoint['tag'])),
      ].where((tag) => tag.isNotEmpty).toList(growable: false);
      _normalizeVpnOutboundChains(
        outbounds: outbounds,
        proxyOutboundTags: transportTags,
        directTag: directTag,
      );
      sanitized['outbounds'] = outbounds;
      final route = Map<String, dynamic>.from(_readMap(sanitized['route']));
      final safeTags = _computeVpnSafeOutboundTags(
          outbounds: outbounds, proxyOutboundTags: transportTags);
      var vpnTag = _readText(route['final']);
      if (!safeTags.contains(vpnTag)) {
        vpnTag = outbounds
                .map((outbound) => _readText(outbound['tag']))
                .where(safeTags.contains)
                .firstOrNull ??
            '';
      }
      if (vpnTag.isEmpty) {
        throw const BootstrapFailure('Не удалось подготовить параметры VPN.', apiFailureKind: 'profile_final_missing');
      }
      // Replace prior per-process routing; the current mode and selection own
      // it. Non-routing actions and the rest of the materialized profile stay.
      route['rules'] = _readListOfMaps(route['rules'])
          .where((rule) => !((rule.containsKey('process_name') ||
                  rule.containsKey('process_path') ||
                  rule.containsKey('process_path_regex')) &&
              _readText(rule['outbound']).isNotEmpty))
          .toList();
      sanitized['route'] = _buildRouteBlock(
        baseRoute: route,
        directTag: directTag,
        dnsOutboundTag: null,
        finalOutboundTag: vpnTag,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
      sanitized['dns'] = _buildDesktopDnsBlock(
        baseDns: sanitized['dns'],
        outbounds: outbounds,
        finalOutboundTag: vpnTag,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
      return sanitized;
    }
    if (hostPlatform != HostPlatform.android) {
      if (routeMode == RouteMode.allExceptRu && !clientRuleSetCatalog.isEmpty) {
        _injectAllExceptRuRuleSetCatalog(
          config: sanitized,
          hostPlatform: hostPlatform,
          clientRuleSetCatalog: clientRuleSetCatalog,
        );
      }
      return sanitized;
    }

    final route = _readMap(sanitized['route']);
    if (route.isNotEmpty) {
      final routeCopy = Map<String, dynamic>.from(route)
        ..['auto_detect_interface'] = false
        ..remove('override_android_vpn');
      sanitized['route'] = routeCopy;
    }
    final inbounds = _readListOfMaps(sanitized['inbounds'])
        .map((inbound) => Map<String, dynamic>.from(inbound))
        .toList(growable: true);
    for (final inbound in inbounds) {
      if (_readText(inbound['type']) == 'tun') {
        if (routeMode == RouteMode.selectedApps) {
          inbound['include_package'] = selectedApps;
          inbound.remove('exclude_package');
        } else {
          inbound.remove('include_package');
          inbound['exclude_package'] = <String>[
            _androidShellPackageName,
            if (routeMode == RouteMode.excludedApps) ...selectedApps,
            ..._readTagList(inbound['exclude_package'])
                .where((value) => value != _androidShellPackageName),
          ];
        }
      }
    }
    if (inbounds.isNotEmpty) {
      sanitized['inbounds'] = inbounds;
    }
    return sanitized;
  }

  Map<String, dynamic> _buildRuntimeConfig({
    required Map<String, dynamic> baseConfig,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required Map<String, dynamic> supportContext,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
    bool directWarp = false,
  }) {
    final outbounds = _readListOfMaps(baseConfig['outbounds']);
    final endpoints = _readListOfMaps(baseConfig['endpoints']);
    final awgEndpointTags = endpoints
        .where(
          (endpoint) => _readText(endpoint['type']).toLowerCase() == 'awg',
        )
        .map((endpoint) => _readText(endpoint['tag']))
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    if (outbounds.isEmpty && awgEndpointTags.isEmpty) {
      throw const BootstrapFailure(
        'The connection details for this device were incomplete.',
        apiFailureKind: 'profile_outbounds_empty',
      );
    }
    if (hostPlatform == HostPlatform.android) {
      _useOwnedAndroidEgressProbe(outbounds);
    }

    final existingTags = outbounds
        .map((outbound) => _readText(outbound['tag']))
        .where((tag) => tag.isNotEmpty)
        .toSet();
    final proxyOutboundTags = outbounds
        .where(_isProxyTransportOutbound)
        .map((outbound) => _readText(outbound['tag']))
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    final transportPathTags = <String>{
      ...proxyOutboundTags,
      ...awgEndpointTags,
      // This blocked placeholder becomes WARP only after explicit consent.
      if (directWarp) 'block',
    }.toList(growable: false);
    final selectorTag = _findOutboundTag(outbounds, 'selector');
    final urlTestTag = _findOutboundTag(outbounds, 'urltest');
    if (proxyOutboundTags.isEmpty &&
        awgEndpointTags.isEmpty &&
        selectorTag == null &&
        urlTestTag == null) {
      throw const BootstrapFailure(
        'В настройках VPN нет доступного маршрута. Попробуй «Авто» или выбери другую локацию.',
        apiFailureKind: 'vpn_path_missing',
      );
    }

    final directTag = _ensureAuxiliaryOutbound(
      outbounds,
      existingTags,
      preferredTag: 'direct',
      type: 'direct',
    );
    _ensureAuxiliaryOutbound(
      outbounds,
      existingTags,
      preferredTag: 'block',
      type: 'block',
    );
    final usesModernDns = hostPlatform == HostPlatform.android ||
        hostPlatform == HostPlatform.windows ||
        hostPlatform == HostPlatform.linux;
    final legacyDnsOutboundTags = usesModernDns
        ? _removeLegacyDnsOutbounds(outbounds)
        : const <String>{};
    existingTags.removeAll(legacyDnsOutboundTags);
    final dnsOutboundTag = usesModernDns
        ? null
        : _ensureAuxiliaryOutbound(
            outbounds,
            existingTags,
            preferredTag: 'dns-out',
            type: 'dns',
          );

    final baseRoute = _readMap(baseConfig['route']);
    var finalOutboundTag = _readText(baseRoute['final']);
    if ((!existingTags.contains(finalOutboundTag) &&
            !awgEndpointTags.contains(finalOutboundTag)) ||
        _isAuxiliaryTag(finalOutboundTag)) {
      finalOutboundTag = '';
    }

    if (hostPlatform == HostPlatform.android ||
        hostPlatform == HostPlatform.windows) {
      _normalizeVpnOutboundChains(
        outbounds: outbounds,
        proxyOutboundTags: transportPathTags,
        directTag: directTag,
      );
    }

    if (finalOutboundTag.isEmpty && selectorTag != null) {
      finalOutboundTag = selectorTag;
    }
    if (finalOutboundTag.isEmpty && urlTestTag != null) {
      finalOutboundTag = urlTestTag;
    }
    if (finalOutboundTag.isEmpty && proxyOutboundTags.isNotEmpty) {
      finalOutboundTag = _synthesizeSelectorOutbounds(
        outbounds: outbounds,
        existingTags: existingTags,
        proxyOutboundTags: proxyOutboundTags,
      );
    }
    if (finalOutboundTag.isEmpty && awgEndpointTags.length == 1) {
      finalOutboundTag = awgEndpointTags.single;
    }
    if (finalOutboundTag.isEmpty) {
      throw const BootstrapFailure(
        'The connection details for this device did not include a working connection path.',
        apiFailureKind: 'profile_final_missing',
      );
    }

    if (hostPlatform == HostPlatform.android) {
      finalOutboundTag = _normalizeAndroidFinalOutboundTag(
        outbounds: outbounds,
        proxyOutboundTags: transportPathTags,
        routeMode: routeMode,
        directTag: directTag,
        currentFinalOutboundTag: finalOutboundTag,
      );
      final runtimeConfig = <String, dynamic>{
        'log': _buildLogBlock(baseConfig['log']),
        'dns': _buildAndroidDnsBlock(
          baseDns: baseConfig['dns'],
          outbounds: outbounds,
          directTag: directTag,
          finalOutboundTag: finalOutboundTag,
          routeMode: routeMode,
          clientRuleSetCatalog: clientRuleSetCatalog,
        ),
        'inbounds': _buildInbounds(
          hostPlatform: hostPlatform,
          routeMode: routeMode,
          selectedApps: selectedApps,
          supportContext: supportContext,
        ),
        'outbounds': outbounds,
        'route': _buildAndroidRouteBlock(
          baseRoute: baseConfig['route'],
          directTag: directTag,
          legacyDnsOutboundTags: legacyDnsOutboundTags,
          finalOutboundTag: finalOutboundTag,
          routeMode: routeMode,
          clientRuleSetCatalog: clientRuleSetCatalog,
        ),
      };
      final experimental = _readMap(baseConfig['experimental']);
      if (experimental.isNotEmpty) {
        runtimeConfig['experimental'] = experimental;
      }
      _preserveManagedTransportRuntimeContract(
        runtimeConfig: runtimeConfig,
        baseConfig: baseConfig,
        endpoints: endpoints,
        awgEndpointTags: awgEndpointTags,
      );
      return runtimeConfig;
    }

    final runtimeConfig = <String, dynamic>{
      'log': _buildLogBlock(baseConfig['log']),
      'dns': _buildDnsBlock(
        baseDns: baseConfig['dns'],
        outbounds: outbounds,
        directTag: directTag,
        finalOutboundTag: finalOutboundTag,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      ),
      'inbounds': _buildInbounds(
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        supportContext: supportContext,
      ),
      'outbounds': outbounds,
      'route': _buildRouteBlock(
        baseRoute: baseConfig['route'],
        directTag: directTag,
        dnsOutboundTag: dnsOutboundTag,
        finalOutboundTag: finalOutboundTag,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      ),
    };
    _preserveManagedTransportRuntimeContract(
      runtimeConfig: runtimeConfig,
      baseConfig: baseConfig,
      endpoints: endpoints,
      awgEndpointTags: awgEndpointTags,
    );
    return runtimeConfig;
  }

  void _preserveManagedTransportRuntimeContract({
    required Map<String, dynamic> runtimeConfig,
    required Map<String, dynamic> baseConfig,
    required List<Map<String, dynamic>> endpoints,
    required List<String> awgEndpointTags,
  }) {
    if (awgEndpointTags.isNotEmpty) {
      final dnsResolver = _readText(_readMap(runtimeConfig['dns'])['final']);
      runtimeConfig['endpoints'] = [
        for (final endpoint in endpoints)
          <String, dynamic>{
            ...endpoint,
            if (awgEndpointTags.contains(_readText(endpoint['tag'])))
              'domain_resolver': <String, dynamic>{
                'server': dnsResolver,
                'strategy': 'ipv4_only',
              },
          },
      ];
    } else if (!_readListOfMaps(runtimeConfig['outbounds']).any(
      (outbound) => _readText(outbound['type']).toLowerCase() == 'hysteria2',
    )) {
      return;
    }
    final transportContract = _readMap(
      _readMap(baseConfig['_meta'])['transport_contract'],
    );
    if (transportContract.isEmpty) {
      return;
    }
    runtimeConfig['_meta'] = <String, dynamic>{
      'transport_contract': Map<String, dynamic>.from(transportContract),
    };
  }

  Map<String, dynamic> _buildAndroidDnsBlock({
    required Object? baseDns,
    required List<Map<String, dynamic>> outbounds,
    required String directTag,
    required String finalOutboundTag,
    required RouteMode routeMode,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    final dns = _readMap(baseDns).isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(_readMap(baseDns));
    final baseServers = _readListOfMaps(dns['servers'])
        .where((server) => !_isLoopbackDnsServer(server))
        .map((server) => Map<String, dynamic>.from(server))
        .toList(growable: true);
    final serverDomains = outbounds
        .map((outbound) => _readText(outbound['server']))
        .where((domain) => domain.isNotEmpty)
        .toSet()
        .toList(growable: false);
    var directServerTag = 'dns-direct';
    var localServerTag = 'dns-local';
    final existingTags = baseServers
        .map((server) => _readText(server['tag']))
        .where((tag) => tag.isNotEmpty)
        .toSet();
    final existingRules = _readListOfMaps(dns['rules'])
        .map((rule) => Map<String, dynamic>.from(rule))
        .toList(growable: true);
    if (existingTags.contains(localServerTag)) {
      var suffix = 2;
      while (existingTags.contains('dns-local-$suffix')) {
        suffix += 1;
      }
      localServerTag = 'dns-local-$suffix';
    }
    if (existingTags.contains(directServerTag)) {
      var suffix = 2;
      while (existingTags.contains('dns-direct-$suffix')) {
        suffix += 1;
      }
      directServerTag = 'dns-direct-$suffix';
    }
    var remoteServerTag = 'dns-remote';
    if (existingTags.contains(remoteServerTag)) {
      var suffix = 2;
      while (existingTags.contains('dns-remote-$suffix')) {
        suffix += 1;
      }
      remoteServerTag = 'dns-remote-$suffix';
    }

    var localBootstrapServerTag = _selectAndroidBootstrapDnsServerTag(
      baseServers,
      directTag: directTag,
    );
    if (baseServers.isNotEmpty && localBootstrapServerTag == null) {
      baseServers.add(<String, dynamic>{
        'tag': localServerTag,
        'type': 'local',
        'detour': directTag,
      });
      localBootstrapServerTag = localServerTag;
    } else if (localBootstrapServerTag != null) {
      for (final server in baseServers) {
        if (_readText(server['tag']) == localBootstrapServerTag) {
          // Legacy `address: local` does not use Android's platform DNS
          // transport in the current core. Normalize it to the typed local
          // server so endpoint hostnames resolve on the underlying network.
          server['type'] = 'local';
          server.remove('address');
          server.remove('address_resolver');
          server['detour'] = directTag;
          break;
        }
      }
    }
    if (baseServers.isNotEmpty && localBootstrapServerTag != null) {
      _ensureAndroidOutboundDomainResolvers(
        outbounds: outbounds,
        serverTag: localBootstrapServerTag,
      );
      _ensureDnsServerDomainRule(
        rules: existingRules,
        serverDomains: serverDomains,
        serverTag: localBootstrapServerTag,
      );
      _ensureDnsIpPrivateRule(
        rules: existingRules,
        serverTag: localBootstrapServerTag,
      );
      if (routeMode == RouteMode.allExceptRu) {
        for (final suffix in _androidRuDirectDomainSuffixes) {
          _ensureDnsDomainSuffixRule(
              existingRules, suffix, localBootstrapServerTag);
        }
        _ensureDnsRuleSetServerRule(
          rules: existingRules,
          ruleSetTags: clientRuleSetCatalog.domainRuleSetTags,
          serverTag: localBootstrapServerTag,
        );
      }
      dns['servers'] = baseServers;
      dns['rules'] = existingRules;
      final existingFinal = _readText(dns['final']);
      final existingFinalServer = baseServers.where(
        (server) => _readText(server['tag']) == existingFinal,
      ).firstOrNull;
      var resolvedFinal = existingFinalServer != null &&
              _isAndroidProtectedDnsServer(
                existingFinalServer,
                finalOutboundTag: finalOutboundTag,
              )
          ? existingFinal
          : _selectAndroidSafeDnsFinalServerTag(
                baseServers,
                finalOutboundTag: finalOutboundTag,
              ) ??
              '';
      if (resolvedFinal.isEmpty) {
        baseServers.add(<String, dynamic>{
          'tag': remoteServerTag,
          'address': _preferredAndroidRemoteDnsAddress(baseServers),
          'address_resolver': localBootstrapServerTag,
          'detour': finalOutboundTag,
        });
        resolvedFinal = remoteServerTag;
      }
      dns['final'] = resolvedFinal;
      dns['independent_cache'] = true;
      return dns;
    }

    final remoteDnsAddress = _preferredAndroidRemoteDnsAddress(baseServers);
    dns['servers'] = <Map<String, dynamic>>[
      <String, dynamic>{
        'tag': remoteServerTag,
        'address': remoteDnsAddress,
        'address_resolver': directServerTag,
        'detour': finalOutboundTag,
      },
      <String, dynamic>{
        'tag': directServerTag,
        'address': remoteDnsAddress,
        'address_resolver': localServerTag,
        'detour': directTag,
      },
      <String, dynamic>{
        'tag': localServerTag,
        'type': 'local',
        'detour': directTag,
      },
    ];
    _ensureAndroidOutboundDomainResolvers(
      outbounds: outbounds,
      serverTag: localServerTag,
    );
    dns['rules'] = <Map<String, dynamic>>[
      if (serverDomains.isNotEmpty)
        <String, dynamic>{
          'domain': serverDomains,
          'server': localServerTag,
        },
      <String, dynamic>{
        'ip_is_private': true,
        'server': localServerTag,
      },
      if (routeMode == RouteMode.allExceptRu)
        for (final suffix in _androidRuDirectDomainSuffixes)
          <String, dynamic>{
            'domain_suffix': suffix,
            'server': localServerTag,
          },
      if (routeMode == RouteMode.allExceptRu &&
          clientRuleSetCatalog.domainRuleSetTags.isNotEmpty)
        <String, dynamic>{
          'rule_set': clientRuleSetCatalog.domainRuleSetTags,
          'server': localServerTag,
        },
    ];
    dns['final'] = remoteServerTag;
    dns['independent_cache'] = true;
    return dns;
  }

  Map<String, dynamic> _buildAndroidRouteBlock({
    required Object? baseRoute,
    required String directTag,
    required Set<String> legacyDnsOutboundTags,
    required String finalOutboundTag,
    required RouteMode routeMode,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    final route = _readMap(baseRoute).isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(_readMap(baseRoute));
    final existingRules = _readListOfMaps(route['rules'])
        .map((rule) => Map<String, dynamic>.from(rule))
        .toList(growable: true);

    _normalizeAndroidRouteModeRules(
      rules: existingRules,
      routeMode: routeMode,
      directTag: directTag,
    );
    _ensureAndroidSelfBypassRule(
      rules: existingRules,
      directTag: directTag,
    );

    if (routeMode == RouteMode.allExceptRu) {
      _mergeRouteRuleSetDefinitions(
        route: route,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
      _ensureRouteRuleSetDirectRule(
        rules: existingRules,
        ruleSetTags: clientRuleSetCatalog.allRuleSetTags,
        directTag: directTag,
      );
      for (final suffix in _androidRuDirectDomainSuffixes) {
        _ensureDomainSuffixDirectRule(existingRules, suffix, directTag);
      }
    }

    // DNS must win before private-address and package bypass rules. Android's
    // TUN resolver is the private address derived from the TUN subnet, so a
    // preceding `ip_is_private -> direct` rule would black-hole every lookup.
    _ensureAndroidDnsHijackRules(
      rules: existingRules,
      legacyDnsOutboundTags: legacyDnsOutboundTags,
    );
    existingRules.removeWhere(
      (rule) => _readText(rule['action']).toLowerCase() == 'sniff',
    );
    existingRules.insert(1, <String, dynamic>{'action': 'sniff'});

    // The Android VpnService excludes its own package from the TUN. Letting
    // sing-box auto-detect the Android VPN interface loops or rejects outbound
    // sessions on some runtimes, including the supported LDPlayer lane.
    route
      ..['auto_detect_interface'] = false
      ..remove('override_android_vpn')
      ..remove('find_process')
      ..['rules'] = existingRules
      ..['final'] = finalOutboundTag;
    return route;
  }

  void _normalizeAndroidRouteModeRules({
    required List<Map<String, dynamic>> rules,
    required RouteMode routeMode,
    required String directTag,
  }) {
    if (routeMode == RouteMode.allExceptRu) {
      rules.removeWhere(
        (rule) =>
            _readText(rule['outbound']) == directTag &&
            !_isRuBypassRule(
              rule: rule,
              directTag: directTag,
            ),
      );
      return;
    }

    rules.removeWhere(
      (rule) => _readText(rule['outbound']) == directTag,
    );
  }

  void _normalizeVpnOutboundChains({
    required List<Map<String, dynamic>> outbounds,
    required List<String> proxyOutboundTags,
    required String directTag,
  }) {
    final safeProxyTags = proxyOutboundTags
        .where((tag) => tag.isNotEmpty && tag != directTag)
        .toList(growable: false);
    for (var pass = 0; pass < outbounds.length + 1; pass += 1) {
      final safeTags = _computeVpnSafeOutboundTags(
        outbounds: outbounds,
        proxyOutboundTags: safeProxyTags,
      );
      var changed = false;

      for (final outbound in outbounds) {
        if (!_isSelectorLikeOutbound(outbound)) {
          continue;
        }

        final originalTargets = _readTagList(outbound['outbounds']);
        final filteredTargets = originalTargets
            .where((tag) => tag != directTag && safeTags.contains(tag))
            .toList(growable: false);
        final nextTargets = filteredTargets.isEmpty
            ? List<String>.from(safeProxyTags)
            : filteredTargets;
        if (!_sameStringList(originalTargets, nextTargets)) {
          outbound['outbounds'] = nextTargets;
          changed = true;
        }
        if (_readText(outbound['type']).toLowerCase() == 'selector') {
          changed = _normalizeSelectorDefault(
                outbound,
                allowedTargets: nextTargets,
              ) ||
              changed;
        }
      }

      if (!changed) {
        break;
      }
    }
  }

  String _normalizeAndroidFinalOutboundTag({
    required List<Map<String, dynamic>> outbounds,
    required List<String> proxyOutboundTags,
    required RouteMode routeMode,
    required String directTag,
    required String currentFinalOutboundTag,
  }) {
    if (routeMode != RouteMode.fullTunnel &&
        routeMode != RouteMode.selectiveServices &&
        routeMode != RouteMode.excludedApps) {
      return currentFinalOutboundTag;
    }

    final safeTags = _computeVpnSafeOutboundTags(
      outbounds: outbounds,
      proxyOutboundTags: proxyOutboundTags
          .where((tag) => tag.isNotEmpty && tag != directTag)
          .toList(growable: false),
    );
    if (currentFinalOutboundTag.isNotEmpty &&
        safeTags.contains(currentFinalOutboundTag)) {
      return currentFinalOutboundTag;
    }

    for (final outbound in outbounds) {
      final tag = _readText(outbound['tag']);
      if (tag.isNotEmpty && safeTags.contains(tag)) {
        return tag;
      }
    }

    throw const BootstrapFailure(
      'Не удалось подготовить подключение на Android.',
      apiFailureKind: 'profile_final_missing',
    );
  }

  Set<String> _computeVpnSafeOutboundTags({
    required List<Map<String, dynamic>> outbounds,
    required List<String> proxyOutboundTags,
  }) {
    final safeTags = proxyOutboundTags.toSet();
    var changed = true;
    while (changed) {
      changed = false;
      for (final outbound in outbounds) {
        if (!_isSelectorLikeOutbound(outbound)) {
          continue;
        }
        final tag = _readText(outbound['tag']);
        final targets = _readTagList(outbound['outbounds']);
        if (tag.isEmpty ||
            targets.isEmpty ||
            !targets.every(safeTags.contains)) {
          continue;
        }
        if (safeTags.add(tag)) {
          changed = true;
        }
      }
    }
    return safeTags;
  }

  bool _isSelectorLikeOutbound(Map<String, dynamic> outbound) {
    final type = _readText(outbound['type']).toLowerCase();
    return type == 'selector' || type == 'urltest';
  }

  void _useOwnedAndroidEgressProbe(
    List<Map<String, dynamic>> outbounds,
  ) {
    for (final outbound in outbounds) {
      if (_readText(outbound['type']).toLowerCase() == 'urltest') {
        outbound['url'] = _androidCoreEgressProbeUrl;
      }
    }
  }

  bool _normalizeSelectorDefault(
    Map<String, dynamic> outbound, {
    required List<String> allowedTargets,
  }) {
    final currentDefault = _readText(outbound['default']);
    if (allowedTargets.contains(currentDefault)) {
      return false;
    }
    if (allowedTargets.isEmpty) {
      return outbound.remove('default') != null;
    }
    outbound['default'] = allowedTargets.first;
    return true;
  }

  bool _sameStringList(List<String> left, List<String> right) {
    if (left.length != right.length) {
      return false;
    }
    for (var index = 0; index < left.length; index += 1) {
      if (left[index] != right[index]) {
        return false;
      }
    }
    return true;
  }

  bool _isAndroidProtectedDnsServer(
    Map<String, dynamic> server, {
    required String finalOutboundTag,
  }) {
    final address = _readText(server['address']).toLowerCase();
    return _readText(server['detour']) == finalOutboundTag &&
        _readText(server['type']).toLowerCase() != 'local' &&
        address != 'local' &&
        !address.startsWith('rcode://');
  }

  String? _selectAndroidSafeDnsFinalServerTag(
    List<Map<String, dynamic>> servers, {
    required String finalOutboundTag,
  }) {
    for (final server in servers) {
      final tag = _readText(server['tag']);
      if (tag.isEmpty ||
          !_isAndroidProtectedDnsServer(
            server,
            finalOutboundTag: finalOutboundTag,
          )) {
        continue;
      }
      return tag;
    }
    return null;
  }

  bool _isRuBypassRule({
    required Map<String, dynamic> rule,
    required String directTag,
  }) {
    if (_readText(rule['outbound']) != directTag) {
      return false;
    }
    final ruleSet = _readTagSet(rule['rule_set']);
    if (ruleSet.contains('geoip-ru') ||
        ruleSet.any(_isAllExceptRuClientRuleSetTag)) {
      return true;
    }
    final suffixes = _readTagSet(rule['domain_suffix']);
    return _androidRuDirectDomainSuffixes.any(suffixes.contains);
  }

  Map<String, dynamic> _buildLogBlock(Object? value) {
    final existing = _readMap(value);
    final logBlock = <String, dynamic>{
      'disabled': false,
      'level': 'info',
    };
    if (existing.isNotEmpty) {
      logBlock.addAll(existing);
      logBlock['disabled'] = existing['disabled'] ?? false;
      logBlock['level'] = _readText(existing['level']).isEmpty
          ? 'info'
          : _readText(existing['level']);
    }
    return logBlock;
  }

  Map<String, dynamic> _buildDnsBlock({
    required Object? baseDns,
    required List<Map<String, dynamic>> outbounds,
    required String directTag,
    required String finalOutboundTag,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    if (hostPlatform == HostPlatform.windows ||
        hostPlatform == HostPlatform.linux) {
      return _buildDesktopDnsBlock(
        baseDns: baseDns,
        outbounds: outbounds,
        finalOutboundTag: finalOutboundTag,
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
    }
    final dns = _readMap(baseDns).isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(_readMap(baseDns));
    final serverDomains = outbounds
        .map((outbound) => _readText(outbound['server']))
        .where((domain) => domain.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final servers = _readListOfMaps(dns['servers'])
        .map((server) => Map<String, dynamic>.from(server))
        .toList(growable: true);
    _ensureDnsServerDefinition(
      servers: servers,
      tag: 'dns-local',
      definition: <String, dynamic>{
        'tag': 'dns-local',
        'address': 'local',
        'detour': directTag,
      },
    );
    _ensureDnsServerDefinition(
      servers: servers,
      tag: 'dns-direct',
      definition: <String, dynamic>{
        'tag': 'dns-direct',
        'address': '1.1.1.1',
        'address_resolver': 'dns-local',
        'detour': directTag,
      },
    );
    _ensureDnsServerDefinition(
      servers: servers,
      tag: 'dns-remote',
      definition: <String, dynamic>{
        'tag': 'dns-remote',
        'address': '1.1.1.1',
        'address_resolver': 'dns-direct',
        'detour': finalOutboundTag,
      },
    );
    _ensureDnsServerDefinition(
      servers: servers,
      tag: 'dns-block',
      definition: <String, dynamic>{
        'tag': 'dns-block',
        'address': 'rcode://success',
      },
    );
    final rules = _readListOfMaps(dns['rules'])
        .map((rule) => Map<String, dynamic>.from(rule))
        .toList(growable: true);
    _ensureDnsServerDomainRule(
      rules: rules,
      serverDomains: serverDomains,
      serverTag: 'dns-direct',
    );
    _ensureDnsIpPrivateRule(
      rules: rules,
      serverTag: 'dns-direct',
    );
    final selectedProcessNames =
        _selectedWindowsProcessNames(hostPlatform, selectedApps);
    if (selectedProcessNames.isNotEmpty) {
      _ensureWindowsSelectedProcessDnsRule(
        rules: rules,
        processNames: selectedProcessNames,
        serverTag: 'dns-remote',
      );
    }
    if (routeMode == RouteMode.allExceptRu) {
      _ensureDnsDomainSuffixRule(rules, '.ru', 'dns-direct');
      _ensureDnsDomainSuffixRule(rules, '.xn--p1ai', 'dns-direct');
      _ensureDnsDomainSuffixRule(rules, '.su', 'dns-direct');
      _ensureDnsRuleSetServerRule(
        rules: rules,
        ruleSetTags: clientRuleSetCatalog.domainRuleSetTags,
        serverTag: 'dns-direct',
      );
    }

    dns
      ..['servers'] = servers
      ..['rules'] = rules
      ..['final'] = selectedProcessNames.isNotEmpty
          ? 'dns-direct'
          : (dns['final'] ?? 'dns-remote')
      ..['independent_cache'] = dns['independent_cache'] ?? false;
    return dns;
  }

  Map<String, dynamic> _buildDesktopDnsBlock({
    required Object? baseDns,
    required List<Map<String, dynamic>> outbounds,
    required String finalOutboundTag,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    final serverDomains = outbounds
        .map((outbound) => _readText(outbound['server']))
        .where((domain) => domain.isNotEmpty)
        .toSet()
        .toList(growable: false);
    final processNames = _selectedWindowsProcessNames(hostPlatform, selectedApps);
    final base = _readMap(baseDns);
    final baseServers = _readListOfMaps(base['servers']);
    final directTag = _findOutboundTag(outbounds, 'direct') ?? 'direct';
    bool isNetworkDns(Map<String, dynamic> server) =>
        _readText(server['type']).toLowerCase() != 'local' &&
        _readText(server['address']).toLowerCase() != 'local' &&
        !_readText(server['address']).startsWith('rcode://');
    final candidates = baseServers.where(isNetworkDns).toList();
    final template = candidates
            .where((server) => _readText(server['tag']) == 'dns-remote')
            .firstOrNull ??
        candidates
            .where((server) =>
                _readText(server['tag']) == _readText(base['final']))
            .firstOrNull ??
        candidates.firstOrNull;
    final linux = hostPlatform == HostPlatform.linux;
    final servers = <Map<String, dynamic>>[
      for (final server in baseServers)
        if (linux && _readText(server['detour']) == directTag)
          Map<String, dynamic>.from(server)..remove('detour')
        else
          server,
    ];
    void putLane(String tag, String detour, Map<String, dynamic> fallback) {
      final index =
          servers.indexWhere((server) => _readText(server['tag']) == tag);
      final existing = index < 0 ? null : servers[index];
      final directOnLinux = linux && tag == 'dns-direct';
      final source = directOnLinux
          ? <String, dynamic>{'type': 'https', 'server': '1.1.1.1'}
          : (tag == 'dns-remote' && existing != null && !isNetworkDns(existing)
                  ? template
                  : existing ?? template) ??
              fallback;
      final definition = <String, dynamic>{
        ...source,
        'tag': tag,
        if (!directOnLinux) 'detour': detour,
      };
      if (tag == 'dns-direct') {
        // The VPN resolver can bootstrap through direct DNS. Its direct copy
        // must not point back to either generated lane.
        const laneTags = <String>{'dns-direct', 'dns-remote'};
        final resolver = definition['domain_resolver'];
        if (resolver is Map &&
            laneTags.contains(_readText(resolver['server']))) {
          definition['domain_resolver'] = <String, dynamic>{
            ..._readMap(resolver),
            'server': 'dns-local',
          };
        } else if (resolver is String && laneTags.contains(resolver)) {
          definition['domain_resolver'] = 'dns-local';
        }
        if (laneTags.contains(_readText(definition['address_resolver']))) {
          definition['address_resolver'] = 'dns-local';
        }
      }
      if (index < 0) {
        servers.add(definition);
      } else {
        servers[index] = definition;
      }
    }

    putLane('dns-remote', finalOutboundTag,
        <String, dynamic>{'type': 'tcp', 'server': '1.1.1.1'});
    putLane('dns-direct', directTag, <String, dynamic>{
      'type': 'udp',
      'server': '1.1.1.1',
      'connect_timeout': '5s',
      'disable_tcp_keep_alive': true
    });
    _ensureDnsServerDefinition(
        servers: servers,
        tag: 'dns-local',
        definition: <String, dynamic>{
          'type': 'local',
          'tag': 'dns-local',
          'prefer_go': true
        });
    // Keep non-routing DNS actions, replace stale process/domain server choices.
    final preservedActions = _readListOfMaps(base['rules'])
        .where((rule) => _readText(rule['server']).isEmpty)
        .toList();
    final rules = <Map<String, dynamic>>[];

    _ensureDnsServerDomainRule(
      rules: rules,
      serverDomains: serverDomains,
      serverTag: 'dns-direct',
    );
    _ensureDnsIpPrivateRule(
      rules: rules,
      serverTag: 'dns-direct',
    );
    if (processNames.isNotEmpty) {
      _ensureWindowsSelectedProcessDnsRule(
        rules: rules,
        processNames: processNames,
        serverTag:
            routeMode == RouteMode.excludedApps ? 'dns-direct' : 'dns-remote',
      );
      if (routeMode == RouteMode.selectedApps) {
        _ensureWindowsSelectedServiceRules(
          rules: rules,
          processNames: processNames,
          targetKey: 'server',
          targetTag: 'dns-remote',
          insertAt: 1,
        );
      }
    }
    if (routeMode == RouteMode.allExceptRu) {
      _ensureDnsDomainSuffixRule(rules, '.ru', 'dns-direct');
      _ensureDnsDomainSuffixRule(rules, '.xn--p1ai', 'dns-direct');
      _ensureDnsDomainSuffixRule(rules, '.su', 'dns-direct');
      _ensureDnsRuleSetServerRule(
        rules: rules,
        ruleSetTags: clientRuleSetCatalog.domainRuleSetTags,
        serverTag: 'dns-direct',
      );
    }

    return <String, dynamic>{
      ...base,
      'servers': servers,
      'rules': <Map<String, dynamic>>[...preservedActions, ...rules],
      // Windows resolves app DNS through shared system processes. Keep that
      // traffic protected even when non-selected app connections go directly.
      'final': 'dns-remote',
      if (routeMode == RouteMode.selectedApps &&
          _selectedWindowsServiceDomains(processNames).isNotEmpty)
        'reverse_mapping': true,
      'disable_expire': true,
      'independent_cache': true,
    };
  }

  List<Map<String, dynamic>> _buildInbounds({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required Map<String, dynamic> supportContext,
  }) {
    final ipVersionPreference =
        _readText(supportContext['ip_version_preference']).toLowerCase();
    final tunMtu = selectSafeTunMtu(supportContext['tun_mtu']);
    final tunInbound = <String, dynamic>{
      'type': 'tun',
      'tag': 'tun-in',
      'mtu': tunMtu,
      'auto_route': true,
      'strict_route': true,
      'stack': hostPlatform == HostPlatform.android ? 'gvisor' : 'system',
    };
    if (ipVersionPreference == 'ipv6_only') {
      tunInbound['address'] = <String>['fdfe:dcba:9876::1/126'];
    } else if (ipVersionPreference == 'ipv4_only') {
      tunInbound['address'] = <String>['172.19.0.1/28'];
    } else {
      tunInbound['address'] = <String>[
        '172.19.0.1/28',
        'fdfe:dcba:9876::1/126',
      ];
    }
    if (hostPlatform == HostPlatform.android) {
      if (routeMode == RouteMode.selectedApps) {
        tunInbound['include_package'] = selectedApps;
      } else {
        tunInbound['exclude_package'] = <String>[
          _androidShellPackageName,
          if (routeMode == RouteMode.allExceptRu)
            ...pokrovRuAppCatalog.map((entry) => entry.packageId),
          if (routeMode == RouteMode.excludedApps) ...selectedApps,
        ];
      }
    }

    return <Map<String, dynamic>>[tunInbound];
  }

  Map<String, dynamic> _buildRouteBlock({
    required Object? baseRoute,
    required String directTag,
    required String? dnsOutboundTag,
    required String finalOutboundTag,
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required List<String> selectedApps,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    final route = _readMap(baseRoute).isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(_readMap(baseRoute));
    final rules = _readListOfMaps(route['rules'])
        .map((rule) => Map<String, dynamic>.from(rule))
        .toList(growable: true);
    if (hostPlatform == HostPlatform.windows ||
        hostPlatform == HostPlatform.linux) {
      _normalizeDesktopRouteModeRules(
        rules: rules,
        routeMode: routeMode,
        directTag: directTag,
      );
      rules.removeWhere(
        (rule) =>
            _readText(rule['inbound']) == 'dns-in' ||
            _readText(rule['protocol']).toLowerCase() == 'dns' ||
            rule['port'] == 53 ||
            _readText(rule['outbound']) == 'dns-out' ||
            _readText(rule['action']).toLowerCase() == 'sniff' ||
            _readText(rule['action']).toLowerCase() == 'hijack-dns',
      );
      rules.insert(0, <String, dynamic>{
        // The Windows system resolver sends UDP/TCP to the LAN DNS address.
        // This Core generation does not classify that packet as `protocol:
        // dns` before the private-address rule runs, so match port 53
        // explicitly and keep DNS inside POKROV.
        'port': 53,
        'action': 'hijack-dns',
      });
      rules.insert(1, <String, dynamic>{'action': 'sniff'});
    } else {
      final resolvedDnsOutboundTag = dnsOutboundTag!;
      final hasDnsInboundRule = rules.any(
        (rule) =>
            _readText(rule['inbound']) == 'dns-in' &&
            _readText(rule['outbound']) == resolvedDnsOutboundTag,
      );
      if (!hasDnsInboundRule) {
        rules.insert(0, <String, dynamic>{
          'inbound': 'dns-in',
          'outbound': resolvedDnsOutboundTag,
        });
      }
      final hasDnsPortRule = rules.any(
        (rule) =>
            rule['port'] == 53 &&
            _readText(rule['outbound']) == resolvedDnsOutboundTag,
      );
      if (!hasDnsPortRule) {
        rules.insert(0, <String, dynamic>{
          'port': 53,
          'outbound': resolvedDnsOutboundTag,
        });
      }
    }
    final hasPrivateRule = rules.any(
      (rule) =>
          rule['ip_is_private'] == true &&
          _readText(rule['outbound']) == directTag,
    );
    if (!hasPrivateRule) {
      rules.add(<String, dynamic>{
        'ip_is_private': true,
        'outbound': directTag,
      });
    }
    final selectedProcessNames =
        _selectedWindowsProcessNames(hostPlatform, selectedApps);
    if (selectedProcessNames.isNotEmpty) {
      _ensureWindowsSelectedProcessRouteRule(
        rules: rules,
        processNames: selectedProcessNames,
        outboundTag:
            routeMode == RouteMode.excludedApps ? directTag : finalOutboundTag,
      );
      if (routeMode == RouteMode.selectedApps) {
        _ensureWindowsSelectedServiceRules(
          rules: rules,
          processNames: selectedProcessNames,
          targetKey: 'outbound',
          targetTag: finalOutboundTag,
          insertAt: 3,
        );
      }
    }
    if (routeMode == RouteMode.allExceptRu) {
      _mergeRouteRuleSetDefinitions(
        route: route,
        clientRuleSetCatalog: clientRuleSetCatalog,
      );
      _ensureRouteRuleSetDirectRule(
        rules: rules,
        ruleSetTags: clientRuleSetCatalog.allRuleSetTags,
        directTag: directTag,
      );
      _ensureDomainSuffixDirectRule(rules, '.ru', directTag);
      _ensureDomainSuffixDirectRule(rules, '.xn--p1ai', directTag);
      _ensureDomainSuffixDirectRule(rules, '.su', directTag);
    }

    route
      ..['rules'] = rules
      ..['final'] =
          routeMode == RouteMode.selectedApps ? directTag : finalOutboundTag;
    if (hostPlatform != HostPlatform.android) {
      route['auto_detect_interface'] = true;
    } else {
      route
        ..['auto_detect_interface'] = false
        ..remove('override_android_vpn');
    }
    if (hostPlatform == HostPlatform.windows) {
      route['find_process'] = true;
    }
    if (hostPlatform == HostPlatform.windows ||
        hostPlatform == HostPlatform.linux) {
      // Once Linux redirects resolved into TUN, system DNS cannot bootstrap
      // the proxy that carries those same DNS requests.
      route['default_domain_resolver'] = <String, dynamic>{
        'server': 'dns-direct',
        'strategy': 'ipv4_only',
      };
    }
    return route;
  }

  void _normalizeDesktopRouteModeRules({
    required List<Map<String, dynamic>> rules,
    required RouteMode routeMode,
    required String directTag,
  }) {
    rules.removeWhere((rule) {
      if (_readText(rule['outbound']) != directTag) {
        return false;
      }
      if (rule['ip_is_private'] == true) {
        return false;
      }
      return routeMode != RouteMode.allExceptRu ||
          !_isRuBypassRule(rule: rule, directTag: directTag);
    });
  }

  Future<_ClientRuleSetCatalog> _ensureAllExceptRuRuleSetCatalog({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required HttpClient client,
  }) async {
    if (routeMode != RouteMode.allExceptRu ||
        (hostPlatform != HostPlatform.android &&
            hostPlatform != HostPlatform.windows)) {
      return _ClientRuleSetCatalog.empty;
    }

    final cacheDirectory = await _ruleSetCacheDirectory();
    if (!await cacheDirectory.exists()) {
      await cacheDirectory.create(recursive: true);
    }

    final definitions = <_ClientRuleSetDefinition>[];
    final domainRuleSetTags = <String>[];
    final ipRuleSetTags = <String>[];
    final specs = _allExceptRuRuleSetSpecs().toList();
    final resolved = await Future.wait([
      for (final spec in specs) _resolveCachedRuleSetDefinition(
        spec: spec,
        cacheDirectory: cacheDirectory,
        hostPlatform: hostPlatform,
        client: client,
      ),
    ]);
    for (final (index, definition) in resolved.indexed) {
      if (definition == null) {
        continue;
      }
      definitions.add(definition);
      if (specs[index].appliesToDns) {
        domainRuleSetTags.add(definition.tag);
      } else {
        ipRuleSetTags.add(definition.tag);
      }
    }

    if (definitions.isEmpty) {
      return _ClientRuleSetCatalog.empty;
    }
    return _ClientRuleSetCatalog(
      definitions: definitions,
      domainRuleSetTags: domainRuleSetTags,
      ipRuleSetTags: ipRuleSetTags,
    );
  }

  Future<Directory> _ruleSetCacheDirectory() async {
    final supportDirectory = await _supportDirectoryResolver();
    return Directory(
      '${supportDirectory.path}${Platform.pathSeparator}'
      'pokrov-runtime${Platform.pathSeparator}'
      'data${Platform.pathSeparator}'
      'rule-set${Platform.pathSeparator}'
      '$_allExceptRuRuleSetCacheDirectoryName',
    );
  }

  Iterable<_CachedRuleSetSpec> _allExceptRuRuleSetSpecs() sync* {
    yield _CachedRuleSetSpec(
      tag: _ruDomainWhitelistRuleSetTag,
      fileName: 'ru-domain-whitelist.srs',
      appliesToDns: true,
      urls: _allExceptRuRuleSetUrlsForTag(_ruDomainWhitelistRuleSetTag),
    );
    yield _CachedRuleSetSpec(
      tag: _ruDomainCategoryRuleSetTag,
      fileName: 'ru-domain-category.srs',
      appliesToDns: true,
      urls: _allExceptRuRuleSetUrlsForTag(_ruDomainCategoryRuleSetTag),
    );
    yield _CachedRuleSetSpec(
      tag: _ruIpCountryRuleSetTag,
      fileName: 'ru-ip-country.srs',
      appliesToDns: false,
      urls: _allExceptRuRuleSetUrlsForTag(_ruIpCountryRuleSetTag),
    );
    yield _CachedRuleSetSpec(
      tag: _ruIpWhitelistRuleSetTag,
      fileName: 'ru-ip-whitelist.srs',
      appliesToDns: false,
      urls: _allExceptRuRuleSetUrlsForTag(_ruIpWhitelistRuleSetTag),
    );
  }

  List<String> _allExceptRuRuleSetUrlsForTag(String tag) {
    return _allExceptRuRuleSetUrlsResolver?.call(tag) ??
        _defaultAllExceptRuRuleSetUrlsByTag[tag] ?? const <String>[];
  }

  Future<_ClientRuleSetDefinition?> _resolveCachedRuleSetDefinition({
    required _CachedRuleSetSpec spec,
    required Directory cacheDirectory,
    required HostPlatform hostPlatform,
    required HttpClient client,
  }) async {
    final cachedFile = File(
      '${cacheDirectory.path}${Platform.pathSeparator}${spec.fileName}',
    );
    final hasCachedFile = await cachedFile.exists();
    if (hasCachedFile) {
      final lastModified = await cachedFile.lastModified();
      if (DateTime.now().difference(lastModified) <=
          _allExceptRuRuleSetCacheMaxAge) {
        return spec.toDefinition(cachedFile.path);
      }
    }

    final bytes = await _downloadRuleSetBytes(
      spec: spec,
      hostPlatform: hostPlatform,
      client: client,
    );
    if (bytes != null && bytes.isNotEmpty) {
      await _writeRuleSetBytes(
        cachedFile: cachedFile,
        bytes: bytes,
      );
      return spec.toDefinition(cachedFile.path);
    }
    if (hasCachedFile) {
      return spec.toDefinition(cachedFile.path);
    }
    return null;
  }

  Future<List<int>?> _downloadRuleSetBytes({
    required _CachedRuleSetSpec spec,
    required HostPlatform hostPlatform,
    required HttpClient client,
  }) async {
    final owner = _managedRequestOwners[client] ?? _ManagedProfileRequests(null);
    for (final url in spec.urls) {
      final uri = Uri.tryParse(url);
      if (uri == null) {
        continue;
      }
      // Each mirror gets one attempt. A stalled feed must not close the API connection.
      final download = owner.attach(_createHttpClient(hostPlatform));
      try {
        final bytes = await _requestRuleSet(download, uri, hostPlatform)
            .timeout(const Duration(milliseconds: 750));
        if (bytes.isNotEmpty) return bytes;
      } on IOException {
        owner.requireActive();
      } on TimeoutException {
        owner.requireActive();
      } on BootstrapFailure {
        continue;
      } finally {
        owner.close(download);
      }
    }
    return null;
  }

  Future<void> _writeRuleSetBytes({
    required File cachedFile,
    required List<int> bytes,
  }) {
    final next = _ruleSetWrites.then((_) async {
      final tempFile = File('${cachedFile.path}.download');
      try {
        await cachedFile.parent.create(recursive: true);
        await tempFile.writeAsBytes(bytes, flush: true);
        if (await cachedFile.exists()) {
          await cachedFile.delete();
        }
        await tempFile.rename(cachedFile.path);
      } finally {
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      }
    });
    _ruleSetWrites = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  void _injectAllExceptRuRuleSetCatalog({
    required Map<String, dynamic> config,
    required HostPlatform hostPlatform,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    if (clientRuleSetCatalog.isEmpty) {
      return;
    }
    final outbounds = _readListOfMaps(config['outbounds'])
        .map((outbound) => Map<String, dynamic>.from(outbound))
        .toList(growable: true);
    if (outbounds.isEmpty) {
      return;
    }
    final existingTags = outbounds
        .map((outbound) => _readText(outbound['tag']))
        .where((tag) => tag.isNotEmpty)
        .toSet();
    final directTag = _ensureAuxiliaryOutbound(
      outbounds,
      existingTags,
      preferredTag: 'direct',
      type: 'direct',
    );
    _ensureAuxiliaryOutbound(
      outbounds,
      existingTags,
      preferredTag: 'block',
      type: 'block',
    );
    final legacyDnsOutboundTags = hostPlatform == HostPlatform.windows
        ? _removeLegacyDnsOutbounds(outbounds)
        : const <String>{};
    existingTags.removeAll(legacyDnsOutboundTags);
    final dnsOutboundTag = hostPlatform == HostPlatform.windows
        ? null
        : _ensureAuxiliaryOutbound(
            outbounds,
            existingTags,
            preferredTag: 'dns-out',
            type: 'dns',
          );
    final proxyOutboundTags = outbounds
        .where(_isProxyTransportOutbound)
        .map((outbound) => _readText(outbound['tag']))
        .where((tag) => tag.isNotEmpty)
        .toList(growable: false);
    var finalOutboundTag = _readText(_readMap(config['route'])['final']);
    if (!existingTags.contains(finalOutboundTag) ||
        _isAuxiliaryTag(finalOutboundTag)) {
      finalOutboundTag = '';
    }
    final selectorTag = _findOutboundTag(outbounds, 'selector');
    final urlTestTag = _findOutboundTag(outbounds, 'urltest');
    if (finalOutboundTag.isEmpty && selectorTag != null) {
      finalOutboundTag = selectorTag;
    }
    if (finalOutboundTag.isEmpty && urlTestTag != null) {
      finalOutboundTag = urlTestTag;
    }
    if (finalOutboundTag.isEmpty && proxyOutboundTags.isNotEmpty) {
      finalOutboundTag = proxyOutboundTags.first;
    }
    if (finalOutboundTag.isEmpty) {
      return;
    }

    config['outbounds'] = outbounds;
    config['dns'] = _buildDnsBlock(
      baseDns: config['dns'],
      outbounds: outbounds,
      directTag: directTag,
      finalOutboundTag: finalOutboundTag,
      hostPlatform: hostPlatform,
      routeMode: RouteMode.allExceptRu,
      selectedApps: const <String>[],
      clientRuleSetCatalog: clientRuleSetCatalog,
    );
    config['route'] = _buildRouteBlock(
      baseRoute: config['route'],
      directTag: directTag,
      dnsOutboundTag: dnsOutboundTag,
      finalOutboundTag: finalOutboundTag,
      hostPlatform: hostPlatform,
      routeMode: RouteMode.allExceptRu,
      selectedApps: const <String>[],
      clientRuleSetCatalog: clientRuleSetCatalog,
    );
  }

  void _ensureDomainSuffixDirectRule(
    List<Map<String, dynamic>> rules,
    String suffix,
    String directTag,
  ) {
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['domain_suffix']) == suffix &&
          _readText(rule['outbound']) == directTag,
    );
    if (!alreadyPresent) {
      rules.add(<String, dynamic>{
        'domain_suffix': suffix,
        'outbound': directTag,
      });
    }
  }

  void _ensureAndroidSelfBypassRule({
    required List<Map<String, dynamic>> rules,
    required String directTag,
  }) {
    final alreadyPresent = rules.any(
      (rule) =>
          (_readTagList(rule['inbound']).contains('tun-in') ||
              _readText(rule['inbound']) == 'tun-in') &&
          (_readTagList(rule['package_name'])
                  .contains(_androidShellPackageName) ||
              _readText(rule['package_name']) == _androidShellPackageName) &&
          _readText(rule['outbound']) == directTag,
    );
    if (!alreadyPresent) {
      final insertAt = rules.takeWhile(_isAndroidDnsHijackRule).length;
      rules.insert(insertAt, <String, dynamic>{
        'inbound': const <String>['tun-in'],
        'package_name': const <String>[_androidShellPackageName],
        'outbound': directTag,
      });
    }
  }

  void _ensureAndroidDnsHijackRules({
    required List<Map<String, dynamic>> rules,
    required Set<String> legacyDnsOutboundTags,
  }) {
    rules.removeWhere(
      (rule) =>
          _isAndroidDnsHijackRule(rule) ||
          (legacyDnsOutboundTags.contains(_readText(rule['outbound'])) &&
              (_readText(rule['protocol']).toLowerCase() == 'dns' ||
                  rule['port'] == 53)),
    );
    rules.insert(0, <String, dynamic>{
      'protocol': 'dns',
      'action': 'hijack-dns',
    });
  }

  bool _isAndroidDnsHijackRule(Map<String, dynamic> rule) =>
      _readText(rule['protocol']).toLowerCase() == 'dns' &&
      _readText(rule['action']).toLowerCase() == 'hijack-dns';

  void _ensureDnsServerDomainRule({
    required List<Map<String, dynamic>> rules,
    required List<String> serverDomains,
    required String serverTag,
  }) {
    if (serverDomains.isEmpty) {
      return;
    }
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['server']) == serverTag &&
          (rule['domain'] as List?)
                  ?.map((value) => value?.toString())
                  .whereType<String>()
                  .toSet()
                  .containsAll(serverDomains) ==
              true,
    );
    if (!alreadyPresent) {
      rules.insert(0, <String, dynamic>{
        'domain': serverDomains,
        'server': serverTag,
      });
    }
  }

  void _ensureDnsIpPrivateRule({
    required List<Map<String, dynamic>> rules,
    required String serverTag,
  }) {
    final alreadyPresent = rules.any(
      (rule) =>
          rule['ip_is_private'] == true &&
          _readText(rule['server']) == serverTag,
    );
    if (!alreadyPresent) {
      rules.add(<String, dynamic>{
        'ip_is_private': true,
        'server': serverTag,
      });
    }
  }

  void _ensureDnsDomainSuffixRule(
    List<Map<String, dynamic>> rules,
    String suffix,
    String serverTag,
  ) {
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['domain_suffix']) == suffix &&
          _readText(rule['server']) == serverTag,
    );
    if (!alreadyPresent) {
      rules.add(<String, dynamic>{
        'domain_suffix': suffix,
        'server': serverTag,
      });
    }
  }

  void _ensureDnsRuleSetServerRule({
    required List<Map<String, dynamic>> rules,
    required List<String> ruleSetTags,
    required String serverTag,
  }) {
    if (ruleSetTags.isEmpty) {
      return;
    }
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['server']) == serverTag &&
          _sameStringList(_readTagList(rule['rule_set']), ruleSetTags),
    );
    if (!alreadyPresent) {
      rules.add(<String, dynamic>{
        'rule_set': ruleSetTags,
        'server': serverTag,
      });
    }
  }

  void _ensureDnsServerDefinition({
    required List<Map<String, dynamic>> servers,
    required String tag,
    required Map<String, dynamic> definition,
  }) {
    final existingIndex = servers.indexWhere(
      (server) => _readText(server['tag']) == tag,
    );
    if (existingIndex >= 0) {
      return;
    }
    servers.add(definition);
  }

  void _ensureRouteRuleSetDirectRule({
    required List<Map<String, dynamic>> rules,
    required List<String> ruleSetTags,
    required String directTag,
  }) {
    if (ruleSetTags.isEmpty) {
      return;
    }
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['outbound']) == directTag &&
          _sameStringList(_readTagList(rule['rule_set']), ruleSetTags),
    );
    if (!alreadyPresent) {
      rules.add(<String, dynamic>{
        'rule_set': ruleSetTags,
        'outbound': directTag,
      });
    }
  }

  void _ensureWindowsSelectedProcessDnsRule({
    required List<Map<String, dynamic>> rules,
    required List<String> processNames,
    required String serverTag,
  }) {
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['server']) == serverTag &&
          _sameStringList(_readTagList(rule['process_name']), processNames),
    );
    if (!alreadyPresent) {
      rules.insert(0, <String, dynamic>{
        'process_name': processNames,
        'server': serverTag,
      });
    }
  }

  void _ensureWindowsSelectedProcessRouteRule({
    required List<Map<String, dynamic>> rules,
    required List<String> processNames,
    required String outboundTag,
  }) {
    final alreadyPresent = rules.any(
      (rule) =>
          _readText(rule['outbound']) == outboundTag &&
          _sameStringList(_readTagList(rule['process_name']), processNames),
    );
    if (!alreadyPresent) {
      rules.insert(min(2, rules.length), <String, dynamic>{
        'process_name': processNames,
        'outbound': outboundTag,
      });
    }
  }

  List<String> _selectedWindowsServiceDomains(List<String> processNames) {
    final domains = <String>{};
    for (final processName in processNames) {
      domains.addAll(_windowsSelectedServiceDomains[processName] ?? const []);
    }
    return domains.toList(growable: false);
  }

  void _ensureWindowsSelectedServiceRules({
    required List<Map<String, dynamic>> rules,
    required List<String> processNames,
    required String targetKey,
    required String targetTag,
    required int insertAt,
  }) {
    var index = insertAt;
    if (processNames.contains('discord.exe')) {
      final updater = <String>[_windowsDiscordUpdaterPath];
      if (!rules.any((rule) =>
          _readText(rule[targetKey]) == targetTag &&
          _sameStringList(_readTagList(rule['process_path_regex']), updater))) {
        rules.insert(min(index, rules.length), <String, dynamic>{
          'process_path_regex': updater,
          targetKey: targetTag,
        });
      }
      index += 1;
    }
    final domains = _selectedWindowsServiceDomains(processNames);
    if (domains.isEmpty) {
      return;
    }
    final suffixes = domains.map((domain) => '.$domain').toList();
    if (!rules.any((rule) =>
        _readText(rule[targetKey]) == targetTag &&
        _sameStringList(_readTagList(rule['domain']), domains) &&
        _sameStringList(_readTagList(rule['domain_suffix']), suffixes))) {
      rules.insert(min(index, rules.length), <String, dynamic>{
        'domain': domains,
        'domain_suffix': suffixes,
        targetKey: targetTag,
      });
    }
  }

  void _mergeRouteRuleSetDefinitions({
    required Map<String, dynamic> route,
    required _ClientRuleSetCatalog clientRuleSetCatalog,
  }) {
    if (clientRuleSetCatalog.isEmpty) {
      return;
    }
    final existing = _readListOfMaps(route['rule_set'])
        .map((ruleSet) => Map<String, dynamic>.from(ruleSet))
        .toList(growable: true);
    final definitionsByTag = <String, Map<String, dynamic>>{};
    for (final ruleSet in existing) {
      final tag = _readText(ruleSet['tag']);
      if (tag.isNotEmpty) {
        definitionsByTag[tag] = ruleSet;
      }
    }
    for (final definition in clientRuleSetCatalog.definitions) {
      definitionsByTag[definition.tag] = definition.toJson();
    }
    route['rule_set'] = definitionsByTag.values.toList(growable: false);
  }

  bool _isLoopbackDnsServer(Map<String, dynamic> server) {
    final address = _readText(server['address']).toLowerCase();
    return address.contains('127.0.0.1') ||
        address.contains('localhost') ||
        address.contains('::1');
  }

  String? _selectAndroidBootstrapDnsServerTag(
    List<Map<String, dynamic>> servers, {
    required String directTag,
  }) {
    for (final server in servers) {
      if ((_readText(server['type']).toLowerCase() == 'local' ||
              _readText(server['address']).toLowerCase() == 'local') &&
          _readText(server['detour']) == directTag) {
        final tag = _readText(server['tag']);
        if (tag.isNotEmpty) {
          return tag;
        }
      }
    }
    return null;
  }

  String _preferredAndroidRemoteDnsAddress(List<Map<String, dynamic>> servers) {
    for (final server in servers) {
      if (_readText(server['type']).toLowerCase() == 'local') {
        continue;
      }
      final address = _readText(server['address']);
      final normalizedAddress = address.toLowerCase();
      if (normalizedAddress.isEmpty || normalizedAddress == 'local') {
        continue;
      }
      if (normalizedAddress.startsWith('https://')) {
        return address;
      }
    }
    return 'https://1.1.1.1/dns-query';
  }

  void _ensureAndroidOutboundDomainResolvers({
    required List<Map<String, dynamic>> outbounds,
    required String serverTag,
  }) {
    for (final outbound in outbounds) {
      final server = _readText(outbound['server']);
      // A detoured hop must pass its FQDN through the preceding proxy. Local
      // resolution here breaks detour chains and is contrary to sing-box
      // detour semantics.
      if (_readText(outbound['detour']).isNotEmpty) {
        outbound.remove('domain_resolver');
        continue;
      }
      if (server.isEmpty || InternetAddress.tryParse(server) != null) {
        continue;
      }
      final resolver = outbound['domain_resolver'];
      outbound['domain_resolver'] = resolver is Map
          ? <String, dynamic>{..._readMap(resolver), 'server': serverTag}
          : serverTag;
    }
  }

  void _applyRealityTlsFragmentPolicy({
    required Map<String, dynamic> baseConfig,
    required Map<String, dynamic> supportContext,
  }) {
    final policy = _readMap(supportContext['reality_tls_fragment']);
    if (!_readBool(policy['enabled'])) {
      return;
    }

    final fragment =
        policy.containsKey('fragment') ? _readBool(policy['fragment']) : false;
    final recordFragment = policy.containsKey('record_fragment')
        ? _readBool(policy['record_fragment'])
        : true;
    if (!fragment && !recordFragment) {
      return;
    }
    final fallbackDelay = _readText(policy['fragment_fallback_delay']);
    final validFallbackDelay =
        RegExp(r'^\d+(?:ns|us|µs|ms|s|m|h)$').hasMatch(fallbackDelay);

    final outbounds = _readListOfMaps(baseConfig['outbounds'])
        .map((outbound) => Map<String, dynamic>.from(outbound))
        .toList(growable: false);
    var changed = false;
    for (final outbound in outbounds) {
      if (_readText(outbound['type']).toLowerCase() != 'vless') {
        continue;
      }
      final transport = _readMap(outbound['transport']);
      if (_readText(transport['type']).isNotEmpty) {
        continue;
      }
      final tls = _readMap(outbound['tls']);
      final reality = _readMap(tls['reality']);
      if (!_readBool(reality['enabled'])) {
        continue;
      }

      final patchedTls = Map<String, dynamic>.from(tls);
      if (!patchedTls.containsKey('fragment')) {
        patchedTls['fragment'] = fragment;
      }
      if (!patchedTls.containsKey('record_fragment')) {
        patchedTls['record_fragment'] = recordFragment;
      }
      if (validFallbackDelay &&
          !patchedTls.containsKey('fragment_fallback_delay')) {
        patchedTls['fragment_fallback_delay'] = fallbackDelay;
      }
      outbound['tls'] = patchedTls;
      outbound['tcp_fast_open'] = false;
      changed = true;
    }
    if (changed) {
      baseConfig['outbounds'] = outbounds;
    }
  }

  bool _isProxyTransportOutbound(Map<String, dynamic> outbound) {
    final type = _readText(outbound['type']).toLowerCase();
    return !const {'direct', 'block', 'dns', 'selector', 'urltest', 'dnstt', 'slipstream', 'mts', 'vk', 'avito'}
        .contains(type);
  }

  Set<String> _removeLegacyDnsOutbounds(
    List<Map<String, dynamic>> outbounds,
  ) {
    final removedTags = <String>{'dns-out'};
    for (final outbound in outbounds) {
      if (_readText(outbound['type']).toLowerCase() == 'dns') {
        final tag = _readText(outbound['tag']);
        if (tag.isNotEmpty) {
          removedTags.add(tag);
        }
      }
    }
    outbounds.removeWhere(
      (outbound) => _readText(outbound['type']).toLowerCase() == 'dns',
    );
    return removedTags;
  }

  String _ensureAuxiliaryOutbound(
    List<Map<String, dynamic>> outbounds,
    Set<String> existingTags, {
    required String preferredTag,
    required String type,
  }) {
    final existing = outbounds.firstWhere(
      (outbound) => _readText(outbound['tag']) == preferredTag,
      orElse: () => const <String, dynamic>{},
    );
    if (existing.isNotEmpty) {
      return preferredTag;
    }

    var tag = preferredTag;
    var suffix = 2;
    while (existingTags.contains(tag)) {
      tag = '$preferredTag-$suffix';
      suffix += 1;
    }
    outbounds.add(<String, dynamic>{
      'type': type,
      'tag': tag,
    });
    existingTags.add(tag);
    return tag;
  }

  String? _findOutboundTag(
    List<Map<String, dynamic>> outbounds,
    String type,
  ) {
    for (final outbound in outbounds) {
      if (_readText(outbound['type']).toLowerCase() == type) {
        final tag = _readText(outbound['tag']);
        if (tag.isNotEmpty) {
          return tag;
        }
      }
    }
    return null;
  }

  String _synthesizeSelectorOutbounds({
    required List<Map<String, dynamic>> outbounds,
    required Set<String> existingTags,
    required List<String> proxyOutboundTags,
  }) {
    var urlTestTag = 'auto';
    var urlTestSuffix = 2;
    while (existingTags.contains(urlTestTag)) {
      urlTestTag = 'auto-$urlTestSuffix';
      urlTestSuffix += 1;
    }

    outbounds.add(<String, dynamic>{
      'type': 'urltest',
      'tag': urlTestTag,
      'outbounds': proxyOutboundTags,
      'url': 'http://cp.cloudflare.com',
      'interval': '10m0s',
      'tolerance': 1,
      'interrupt_exist_connections': false,
    });
    existingTags.add(urlTestTag);

    var selectorTag = 'select';
    var selectorSuffix = 2;
    while (existingTags.contains(selectorTag)) {
      selectorTag = 'select-$selectorSuffix';
      selectorSuffix += 1;
    }

    outbounds.add(<String, dynamic>{
      'type': 'selector',
      'tag': selectorTag,
      'outbounds': <String>[
        urlTestTag,
        ...proxyOutboundTags,
      ],
      'default': urlTestTag,
      'interrupt_exist_connections': true,
    });
    existingTags.add(selectorTag);
    return selectorTag;
  }

  bool _isAuxiliaryTag(String tag) =>
      tag == 'direct' || tag == 'block' || tag == 'dns-out';

  bool _isAllExceptRuClientRuleSetTag(String tag) =>
      tag == _ruDomainWhitelistRuleSetTag ||
      tag == _ruDomainCategoryRuleSetTag ||
      tag == _ruIpCountryRuleSetTag ||
      tag == _ruIpWhitelistRuleSetTag;

  List<String> _readTagList(Object? value) {
    if (value is! List) {
      return const <String>[];
    }
    final seen = <String>{};
    final tags = <String>[];
    for (final item in value) {
      final tag = item?.toString().trim() ?? '';
      if (tag.isEmpty || !seen.add(tag)) {
        continue;
      }
      tags.add(tag);
    }
    return tags;
  }

  Set<String> _readTagSet(Object? value) {
    if (value is List) {
      return _readTagList(value).toSet();
    }
    final text = _readText(value);
    if (text.isEmpty) {
      return <String>{};
    }
    return <String>{text};
  }

  List<String> _normalizeSelectedAppIdentifiers(List<String> selectedApps) {
    final seen = <String>{};
    final normalized = <String>[];
    for (final item in selectedApps) {
      final value = _trim(item, 96);
      if (value.isEmpty || !seen.add(value)) {
        continue;
      }
      normalized.add(value);
      if (normalized.length >= 128) {
        break;
      }
    }
    return normalized;
  }

  List<String> _selectedWindowsProcessNames(
    HostPlatform hostPlatform,
    List<String> selectedApps,
  ) {
    if (hostPlatform != HostPlatform.windows || selectedApps.isEmpty) {
      return const <String>[];
    }
    final seen = <String>{};
    final processNames = <String>[];
    final safeProcessName = RegExp(r'^[a-z0-9_.-]+\.exe$');
    for (final item in selectedApps) {
      var value = _trim(item, 96).replaceAll(r'\', '/').toLowerCase();
      if (value.isEmpty) {
        continue;
      }
      final separator = value.lastIndexOf('/');
      if (separator >= 0) {
        value = value.substring(separator + 1);
      }
      if (!value.endsWith('.exe')) {
        value = '$value.exe';
      }
      if (!safeProcessName.hasMatch(value) || !seen.add(value)) {
        continue;
      }
      processNames.add(value);
      if (processNames.length >= 128) {
        break;
      }
    }
    return processNames;
  }

  List<Map<String, dynamic>> _readListOfMaps(Object? value) {
    if (value is! List) {
      return <Map<String, dynamic>>[];
    }
    return value
        .whereType<Map>()
        .map(
          (item) => item.map(
            (key, nestedValue) => MapEntry(key.toString(), nestedValue),
          ),
        )
        .toList(growable: true);
  }

  Future<List<int>> _requestRuleSet(HttpClient client, Uri uri, HostPlatform platform) async {
    final request = await client.getUrl(uri);
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    request.headers.set(HttpHeaders.userAgentHeader, _userAgent(platform));
    final response = await request.close().timeout(requestTimeout);
    if (response.statusCode != HttpStatus.ok) return const [];
    return _readBoundedResponseBytes(response, maxBytes: _maxRuleSetResponseBytes);
  }

  static Future<int?>? _apiLoopbackProxy;
  static bool _preferApiProxy = false;

  static Future<int?> _startApiLoopbackProxy(String board, String key) {
    final existing = _apiLoopbackProxy;
    if (existing != null) return existing;
    late final Future<int?> pending;
    pending = (() async {
      try {
        return await _appFirstRuntimeEngineChannel.invokeMethod<int>(
          'runtimeEngine.startApiLoopbackProxy', {'boardUrl': board, 'publicKey': key});
      } finally {
        if (identical(_apiLoopbackProxy, pending)) _apiLoopbackProxy = null;
      }
    })();
    return _apiLoopbackProxy = pending;
  }

  Future<Map<String, dynamic>> _requestJson({
    required String method, required String path, required HostPlatform hostPlatform,
    required HttpClient client, String bearerToken = '', Map<String, Object?>? body,
    Map<String, String> headers = const <String, String>{}, List<int>? rawBody,
    String rawContentType = 'application/octet-stream', Duration? requestTimeoutOverride,
    int maximumResponseBytes = _maxJsonResponseBytes, bool allowRetries = true,
    Map<String, dynamic> Function(String)? responseDecoder, bool requireHttps = false,
    void Function(String, int?)? onProgress, Future<void> Function(Duration)? waitForRetry,
    void Function(int, String?)? onResponse,
  }) async {
    final startup = bearerToken.isEmpty && method == 'POST'
        ? connectionDiagnostics._startup.begin(hostPlatform, path) : null;
    Future<Map<String, dynamic>> request({required bool retries}) => _requestJsonDirect(
      method: method, path: path, hostPlatform: hostPlatform, client: client,
      bearerToken: bearerToken, body: body, headers: headers, rawBody: rawBody,
      rawContentType: rawContentType, requestTimeoutOverride: requestTimeoutOverride,
      maximumResponseBytes: maximumResponseBytes, allowRetries: retries,
      responseDecoder: responseDecoder, requireHttps: requireHttps,
      onProgress: onProgress, waitForRetry: waitForRetry, onResponse: onResponse, startup: startup);
    final board = _mtsApiBootstrap.boardUrl;
    final key = _mtsApiBootstrap.publicKey;
    final eligible = hostPlatform == HostPlatform.android && path.startsWith('/api/') &&
        _ownedApiHosts.contains(Uri.parse(apiBaseUrl).host) && board.isNotEmpty && key.isNotEmpty;
    void useProxy(int port) {
      client.findProxy = (uri) => uri.scheme == 'https' && _ownedApiHosts.contains(uri.host)
          ? 'PROXY 127.0.0.1:$port' : 'DIRECT';
    }
    bool networkFailure(BootstrapFailure error) =>
        !const {HttpStatus.unauthorized, HttpStatus.forbidden}.contains(error.observedHttpStatus) &&
        (error._proxyConnectFailure ||
            (headers.containsKey(_bootstrapProofHeader) && error.apiFailureKind == 'request_http') || const {
          'origin_socket', 'origin_timeout', 'request_socket', 'request_timeout',
        }.contains(error.apiFailureKind));
    bool canRetry(BootstrapFailure error) => const {'origin_socket', 'origin_timeout'}
        .contains(error.apiFailureKind) ||
        (error._proxyConnectFailure && error.apiFailureKind == 'origin_http') ||
        headers.containsKey(_bootstrapProofHeader) ||
        const {'GET', 'HEAD'}.contains(method.toUpperCase());
    Future<bool> prepareProxy() async {
      _managedRequestOwners[client]?.requireActive();
      int? port;
      try {
        port = await _startApiLoopbackProxy(board, key);
      } on Object {
        _managedRequestOwners[client]?.requireActive();
        return false;
      }
      _managedRequestOwners[client]?.requireActive();
      if (port == null || port < 1 || port > 65535) return false;
      useProxy(port);
      return true;
    }
    Future<Map<String, dynamic>> send() async {
      final proxyFirst = eligible && _preferApiProxy;
      final usingProxy = proxyFirst && await prepareProxy();
      final proxyUnavailable = proxyFirst && !usingProxy;
      if (proxyUnavailable) _preferApiProxy = false;
      if (eligible && !usingProxy) client.findProxy = (_) => 'DIRECT';
      try {
        return await request(retries: eligible ? false : allowRetries);
      } on BootstrapFailure catch (error) {
        if (!eligible || !networkFailure(error)) rethrow;
        startup?.retry(error);
        if (usingProxy) {
          _preferApiProxy = false;
          if (!canRetry(error)) rethrow;
          _managedRequestOwners[client]?.requireActive();
          client.findProxy = (_) => 'DIRECT';
          return request(retries: false);
        }
        if (proxyUnavailable || !canRetry(error) || !await prepareProxy()) rethrow;
        try {
          final response = await request(retries: false);
          _preferApiProxy = true;
          return response;
        } on BootstrapFailure catch (proxyError) {
          if (networkFailure(proxyError)) _preferApiProxy = false;
          rethrow;
        }
      }
    }
    return startup == null ? send() : startup.track(send);
  }

  Future<Map<String, dynamic>> _requestJsonDirect({
    _StartupAttempt? startup,
    required String method,
    required String path,
    required HostPlatform hostPlatform,
    required HttpClient client,
    String bearerToken = '',
    Map<String, Object?>? body,
    Map<String, String> headers = const <String, String>{},
    List<int>? rawBody,
    String rawContentType = 'application/octet-stream',
    Duration? requestTimeoutOverride,
    int maximumResponseBytes = _maxJsonResponseBytes,
    bool allowRetries = true,
    Map<String, dynamic> Function(String)? responseDecoder,
    bool requireHttps = false,
    void Function(String, int?)? onProgress,
    Future<void> Function(Duration)? waitForRetry,
    void Function(int, String?)? onResponse,
  }) async {
    if (_invitationReceiver != null) {
      await (_invitationDeferInitialization ??= _loadState(hostPlatform).then<void>((_) {}));
      if (invitationNetworkDeferred) {
        throw const BootstrapFailure('Первое подключение использует приглашение без API.',
            code: 'offline_invitation_network_deferred', operationalCode: 'API-002');
      }
    }
    if (body != null && rawBody != null) {
      throw ArgumentError('JSON body and raw body are mutually exclusive.');
    }
    BootstrapFailure? lastFailure;
    final operation = '$method $path';
    final initialTrial = headers.containsKey(_bootstrapProofHeader);
    final retryable = allowRetries && (method.trim().toUpperCase() == 'GET' || initialTrial);
    final attemptLimit = !retryable ? 1 : initialTrial ? min(2, maxRequestAttempts) : maxRequestAttempts;
    final managedProfileRequest =
        method == 'GET' && path.split('?').first == _defaultManagedManifestPath;
    for (var attempt = 0; attempt < attemptLimit; attempt += 1) {
      Uri? requestUri;
      int? observedHttpStatus;
      String? requestId;
      try {
        startup?.started();
        onProgress?.call('api_origin', null);
        final selectedBaseUrl = await _resolveApiBaseUrl(
          client: client,
          hostPlatform: hostPlatform,
        );
        requestUri = Uri.parse(selectedBaseUrl).resolve(path);
        if (requireHttps && (requestUri.scheme != 'https' || requestUri.userInfo.isNotEmpty)) {
          throw const BootstrapFailure('Для получения политики требуется защищённое соединение.',
            code: 'transport_https_required', operationalCode: 'API-008');
        }
        onProgress?.call('http_connect', null);
        final request = await client.openUrl(
          method,
          requestUri,
        );
        if (requireHttps || initialTrial) {
          request.followRedirects = false;
        }
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        request.headers.set(
          HttpHeaders.userAgentHeader,
          _userAgent(hostPlatform),
        );
        request.headers.set(
          _correlationIdHeader,
          PortalCorrelationScope.currentOrCreate(),
        );
        if (bearerToken.isNotEmpty) {
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $bearerToken',
          );
        }
        for (final entry in headers.entries) {
          request.headers.set(entry.key, entry.value);
        }
        if (body != null) {
          request.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/json; charset=utf-8',
          );
          request.write(jsonEncode(body));
        } else if (rawBody != null) {
          request.headers.set(HttpHeaders.contentTypeHeader, rawContentType);
          request.add(rawBody);
        }

        final effectiveRequestTimeout =
            requestTimeoutOverride ?? requestTimeout;
        onProgress?.call('http_headers', null);
        final response = await request.close().timeout(effectiveRequestTimeout);
        observedHttpStatus = response.statusCode;
        final responseRequestIds = response.headers['X-Request-ID'];
        final responseRequestId = responseRequestIds?.length == 1 ? responseRequestIds!.single : null;
        requestId = PortalCorrelationScope.isValid(responseRequestId) ? responseRequestId : null;
        onResponse?.call(observedHttpStatus, requestId);
        onProgress?.call('http_body', observedHttpStatus);
        final bytes = await _readBoundedResponseBytes(
          response,
          maxBytes: maximumResponseBytes,
          timeout: effectiveRequestTimeout,
        );
        final text = utf8.decode(bytes, allowMalformed: responseDecoder == null ||
            response.statusCode < 200 || response.statusCode >= 300);
        if (response.statusCode < 200 || response.statusCode >= 300 ||
            (method == 'POST' && path == '/api/client/runtime/stats' &&
                response.statusCode != HttpStatus.ok)) {
          final smartAccessDenial = switch ((response.statusCode, method, requestUri.path)) {
            (HttpStatus.forbidden, 'GET', '/api/client/smart-access/providers') => (
              code: 'smart_access_access_denied',
              message: 'Для SmartDNS нужен действующий Premium. Проверь статус во вкладке «Доступ».',
            ),
            (HttpStatus.forbidden, 'POST', '/api/client/smart-access/control') => (
              code: 'smart_access_device_unavailable',
              message: 'Не удалось подтвердить устройство для SmartDNS. Проверь, что оно активно в кабинете.',
            ),
            _ => null,
          };
          final responseCode = _platformErrorCode(response, body: text, legacyDetailCode: smartAccessDenial?.code);
          if (response.statusCode == HttpStatus.serviceUnavailable &&
              const {'database_writer_unavailable', 'api_pool_unavailable'}.contains(responseCode)) {
            _invalidateApiBaseUrl(requestUri);
          }
          final reason = PortalFailureReason.fromCode(responseCode);
          final accessDenialMessage = switch ((response.statusCode, method, requestUri.path)) {
            (HttpStatus.forbidden, 'GET', '/api/client/profile/managed') =>
              'Сервер отклонил запрос настроек VPN. Проверь доступ во вкладке «Доступ». Если доступ активен, отправь отчёт из «Диагностики».',
            (HttpStatus.forbidden, 'GET', '/api/client/subscription') =>
              'Сервер отклонил проверку доступа. Проверь, что выбран нужный аккаунт POKROV. Если ошибка повторится, отправь отчёт из «Диагностики».',
            (HttpStatus.forbidden, 'POST', '/api/client/session/refresh') =>
              'Сервер отклонил обновление входа. Обнови доступ в приложении. Если ошибка повторится, отправь отчёт из «Диагностики».',
            _ => null,
          };
          final message = switch (smartAccessDenial) {
            null when accessDenialMessage != null => portalFailureUserMessage(reason) ?? accessDenialMessage,
            null when managedProfileRequest => portalFailureUserMessage(reason) ?? switch (response.statusCode) {
              HttpStatus.unauthorized => 'Не удалось подтвердить вход для загрузки настроек VPN. Обнови доступ и попробуй снова.',
              HttpStatus.conflict => 'Выбранный маршрут сейчас недоступен. Попробуй «Авто» или выбери другую локацию.',
              HttpStatus.tooManyRequests => 'Сервис временно ограничил загрузку настроек VPN. Попробуй подключиться позже.',
              >= HttpStatus.internalServerError => 'Сервис не выдал настройки VPN. Попробуй подключиться через минуту.',
              _ => 'Не удалось загрузить настройки VPN. Попробуй ещё раз. Если ошибка повторится, отправь отчёт из «Диагностики».',
            },
            null => _errorMessageForResponse(text, response.statusCode, code: responseCode),
            (code: final code, message: final copy) when code == responseCode => copy,
            _ => portalFailureUserMessage(reason) ??
              'Сервер не подтвердил доступ к SmartDNS. Проверь статус доступа в кабинете.',
          };
          final failure = BootstrapFailure(
            !managedProfileRequest && smartAccessDenial == null && accessDenialMessage == null && reason == null && requestId != null
                ? '$message Код обращения: $requestId.' : message,
            statusCode: response.statusCode,
            operation: operation,
            code: responseCode,
            requestId: requestId,
          );
          if (managedProfileRequest && response.statusCode == HttpStatus.serviceUnavailable &&
              responseCode == 'profile_no_compatible_route' &&
              _managedRequestOwners[client]?.whitelistPrefetch == true) {
            // The next catalog refresh will try this optional profile again.
            throw failure;
          }
          if (!retryable ||
              !_shouldRetryStatus(response.statusCode) ||
              attempt >= attemptLimit - 1) {
            throw failure;
          }
          var delay = _retryDelayForAttempt(attempt);
          if (initialTrial && responseCode == 'trial_busy') {
            final seconds = int.tryParse(response.headers.value(HttpHeaders.retryAfterHeader) ?? '');
            if (seconds != null && seconds > 0) {
              if (seconds > requestTimeout.inSeconds) throw failure;
              delay = Duration(seconds: seconds);
            }
          }
          lastFailure = failure;
          startup?.retry(failure);
          onProgress?.call('http_retry', null);
          await (waitForRetry ?? _delayScheduler)(delay);
          continue;
        }

        if (responseDecoder != null) return responseDecoder(text);

        if (!managedProfileRequest && text.trim().isEmpty) {
          return const <String, dynamic>{};
        }

        final Object? decoded;
        try {
          decoded = jsonDecode(text);
        } on FormatException {
          if (!managedProfileRequest) rethrow;
          throw BootstrapFailure(
            'Не удалось прочитать ответ с настройками VPN. Попробуй подключиться ещё раз.',
            operation: operation, operationalCode: 'API-008',
            apiFailureKind: 'response_json_syntax', observedHttpStatus: observedHttpStatus, requestId: requestId,
          );
        }
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
        if (decoded is Map) {
          return decoded.map(
            (key, value) => MapEntry(key.toString(), value),
          );
        }
        throw BootstrapFailure(
          managedProfileRequest
              ? 'Сервис прислал настройки VPN в неожиданном формате. Попробуй подключиться ещё раз.'
              : 'POKROV получил неожиданный ответ во время подготовки устройства.',
          operation: operation,
          operationalCode: 'API-008',
          apiFailureKind: managedProfileRequest ? 'response_json_not_object' : null,
          observedHttpStatus: observedHttpStatus, requestId: requestId,
        );
      } on SocketException catch (error) {
        _invalidateApiBaseUrl(requestUri);
        final failure = BootstrapFailure(
          'Не удалось связаться с сервисом. Проверь сеть и попробуй ещё раз.',
          operation: operation,
          operationalCode: 'API-002',
          apiFailureKind: 'request_socket',
          observedHttpStatus: observedHttpStatus,
          requestId: requestId,
          osErrorCode: error.osError?.errorCode,
        );
        if (attempt >= attemptLimit - 1) {
          throw failure;
        }
        lastFailure = failure;
      } on HttpException catch (error) {
        _invalidateApiBaseUrl(requestUri);
        final failure = BootstrapFailure(
          'Не удалось связаться с сервисом. Проверь сеть и попробуй ещё раз.',
          operation: operation,
          operationalCode: 'API-002',
          apiFailureKind: 'request_http',
          proxyConnectFailure: _isProxyConnectFailure(error),
          observedHttpStatus: observedHttpStatus,
          requestId: requestId,
        );
        if (attempt >= attemptLimit - 1) {
          throw failure;
        }
        lastFailure = failure;
      } on HandshakeException {
        _invalidateApiBaseUrl(requestUri);
        final failure = BootstrapFailure(
          'Не удалось безопасно подключиться к сервису. Проверь дату, время и интернет.',
          operation: operation,
          operationalCode: 'API-003',
          apiFailureKind: 'request_tls',
          observedHttpStatus: observedHttpStatus,
          requestId: requestId,
        );
        if (attempt >= attemptLimit - 1) {
          throw failure;
        }
        lastFailure = failure;
      } on TimeoutException {
        _invalidateApiBaseUrl(requestUri);
        final failure = BootstrapFailure(
          'Сервис не ответил вовремя. Попробуй ещё раз.',
          statusCode: HttpStatus.gatewayTimeout,
          operation: operation,
          operationalCode: 'API-002',
          apiFailureKind: 'request_timeout',
          observedHttpStatus: observedHttpStatus,
          requestId: requestId,
        );
        if (attempt >= attemptLimit - 1) {
          throw failure;
        }
        lastFailure = failure;
      } on BootstrapFailure catch (error) {
        if (managedProfileRequest && error.operationalCode == 'API-010') {
          throw BootstrapFailure('Ответ с настройками VPN слишком большой. Попробуй подключиться ещё раз.',
            operation: operation, operationalCode: 'API-010',
            observedHttpStatus: observedHttpStatus, requestId: requestId);
        }
        rethrow;
      }

      startup?.retry(lastFailure);
      onProgress?.call('http_retry', null);
      await (waitForRetry ?? _delayScheduler)(_retryDelayForAttempt(attempt));
    }

    throw lastFailure ??
        BootstrapFailure(
          'POKROV не смог связаться с сервисом подготовки.',
          operation: operation,
        );
  }

  Future<String> _resolveApiBaseUrl({
    required HttpClient client,
    required HostPlatform hostPlatform,
  }) async {
    if (_apiBaseUrls.length == 1) {
      return _apiBaseUrls.single;
    }
    final active = _activeApiBaseUrl;
    if (active != null) {
      return active;
    }
    // The caller owns this client's cancellation and deadline. A new operation
    // must not inherit discovery IO running on another owner's closed client.
    return _selectApiBaseUrl(
      client: client,
      hostPlatform: hostPlatform,
    );
  }

  Future<String> _selectApiBaseUrl({
    required HttpClient client,
    required HostPlatform hostPlatform,
  }) async {
    String? lastFailureKind;
    int? lastHttpStatus;
    int? lastOsErrorCode;
    String? securityFailureKind;
    int? securityHttpStatus;
    var poolUnavailable = false;
    var lastProxyConnectFailure = false;
    for (final candidate in _apiBaseUrls) {
      int? observedHttpStatus;
      try {
        final request = await client.getUrl(
          Uri.parse(candidate).resolve('/api/health/ready'),
        );
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        request.headers.set(
          HttpHeaders.userAgentHeader,
          _userAgent(hostPlatform),
        );
        request.headers.set(
          _correlationIdHeader,
          PortalCorrelationScope.currentOrCreate(),
        );
        final response = await request.close().timeout(requestTimeout);
        observedHttpStatus = response.statusCode;
        final contentType = response.headers.contentType;
        final bytes = await _readBoundedResponseBytes(
          response,
          maxBytes: 64 * 1024,
          timeout: requestTimeout,
        );
        if (response.statusCode < 200 ||
            response.statusCode >= 300 ||
            contentType?.mimeType.toLowerCase() != 'application/json') {
          lastFailureKind = contentType?.mimeType.toLowerCase() != 'application/json'
              ? 'origin_content_type' : 'origin_http_status';
          lastHttpStatus = observedHttpStatus;
          lastOsErrorCode = null;
          lastProxyConnectFailure = false;
          if (response.statusCode == HttpStatus.serviceUnavailable) {
            if (response.headers.value('X-POKROV-Error') == 'api_pool_unavailable') {
              poolUnavailable = true;
            } else if (contentType?.mimeType == 'application/json') {
              final status = jsonDecode(utf8.decode(bytes));
              if (status is Map && status['database'] == 'unavailable') {
                poolUnavailable = true;
              }
            }
          }
          if (response.statusCode == HttpStatus.unauthorized ||
              response.statusCode == HttpStatus.forbidden) {
            securityFailureKind = 'origin_http_status';
            securityHttpStatus = observedHttpStatus;
          }
          continue;
        }
        final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
        if (decoded is! Map) {
          lastFailureKind = 'origin_json_not_object';
          lastHttpStatus = observedHttpStatus;
          lastOsErrorCode = null;
          lastProxyConnectFailure = false;
          continue;
        }
        if (decoded['status'] != 'ok' || decoded['database'] != 'ok') {
          lastFailureKind = 'origin_not_ready';
          lastHttpStatus = observedHttpStatus;
          lastOsErrorCode = null;
          lastProxyConnectFailure = false;
          continue;
        }
        _activeApiBaseUrl = candidate;
        return candidate;
      } on Object catch (error) {
        if (error is! SocketException &&
            error is! HttpException &&
            error is! HandshakeException &&
            error is! TimeoutException &&
            error is! FormatException &&
            error is! BootstrapFailure) {
          rethrow;
        }
        lastFailureKind = switch (error) {
          SocketException() => 'origin_socket',
          HttpException() => 'origin_http',
          HandshakeException() => 'origin_tls',
          TimeoutException() => 'origin_timeout',
          FormatException() => 'origin_json_syntax',
          _ => 'origin_response_rejected',
        };
        lastHttpStatus = observedHttpStatus;
        lastOsErrorCode = error is SocketException ? error.osError?.errorCode : null;
        lastProxyConnectFailure = error is HttpException && _isProxyConnectFailure(error);
        if (error is HandshakeException) {
          securityFailureKind = 'origin_tls';
          securityHttpStatus = observedHttpStatus;
        }
      }
    }
    throw BootstrapFailure(
      'Не удалось связаться с сервисом. Проверь сеть и попробуй ещё раз.',
      operationalCode: 'API-002',
      code: securityFailureKind == null && poolUnavailable ? 'api_pool_unavailable' : '',
      apiFailureKind: securityFailureKind ?? lastFailureKind,
      observedHttpStatus: securityFailureKind != null ? securityHttpStatus : lastHttpStatus,
      osErrorCode: securityFailureKind != null ? null : lastOsErrorCode,
      proxyConnectFailure: securityFailureKind == null && lastProxyConnectFailure,
    );
  }

  // Dart reports the local proxy's failed CONNECT as an HttpException.
  static bool _isProxyConnectFailure(HttpException error) =>
      error.message.startsWith('Proxy failed to establish tunnel (502 ');

  void _invalidateApiBaseUrl(Uri? requestUri) {
    final active = _activeApiBaseUrl;
    if (active == null || requestUri == null) {
      return;
    }
    final activeUri = Uri.parse(active);
    if (activeUri.scheme == requestUri.scheme &&
        activeUri.host == requestUri.host &&
        activeUri.port == requestUri.port) {
      _activeApiBaseUrl = null;
      // Health can stay green while this origin cannot serve a real request.
      // Replace the list so concurrent discovery keeps its own iteration order.
      _apiBaseUrls = [for (final url in _apiBaseUrls) if (url != active) url, active];
    }
  }

  static String _normalizeApiBaseUrl(String rawValue) {
    final value = rawValue.trim();
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError.value(rawValue, 'apiBaseUrl', 'Invalid API URL.');
    }
    final normalizedPath = uri.path.isEmpty
        ? '/'
        : (uri.path.endsWith('/') ? uri.path : '${uri.path}/');
    return uri.replace(path: normalizedPath).toString();
  }

  static List<String> _buildApiBaseUrls(
    String rawPrimary,
    List<String>? rawFallbacks,
  ) {
    final primary = _normalizeApiBaseUrl(rawPrimary);
    final primaryUri = Uri.parse(primary);
    final fallbacks = rawFallbacks ?? _implicitOwnedApiFallbacks(primaryUri);
    final result = <String>[primary];
    for (final rawFallback in fallbacks) {
      final fallback = _normalizeApiBaseUrl(rawFallback);
      if (result.contains(fallback)) {
        continue;
      }
      final fallbackUri = Uri.parse(fallback);
      if (!_isTrustedApiFallback(primaryUri, fallbackUri)) {
        throw ArgumentError.value(
          rawFallback,
          'apiFallbackBaseUrls',
          'API fallback must stay inside the owned API pair or loopback.',
        );
      }
      result.add(fallback);
    }
    return List<String>.unmodifiable(result);
  }

  static List<String> _implicitOwnedApiFallbacks(Uri primary) {
    if (primary.scheme != 'https' ||
        primary.hasPort ||
        primary.path != '/' ||
        !_ownedApiHosts.contains(primary.host.toLowerCase())) {
      return const <String>[];
    }
    return primary.host.toLowerCase() == 'app.pokrov.space'
        ? const <String>['https://api.pokrov.space/']
        : const <String>['https://app.pokrov.space/'];
  }

  static const _loopbackHosts = <String>{'127.0.0.1', '::1', 'localhost'};

  static bool _isTrustedApiFallback(Uri primary, Uri fallback) {
    final primaryHost = primary.host.toLowerCase();
    final fallbackHost = fallback.host.toLowerCase();
    final ownedPair = primary.scheme == 'https' &&
        fallback.scheme == 'https' &&
        !primary.hasPort &&
        !fallback.hasPort &&
        primary.path == '/' &&
        fallback.path == '/' &&
        _ownedApiHosts.contains(primaryHost) &&
        _ownedApiHosts.contains(fallbackHost);
    if (ownedPair) {
      return true;
    }
    return primary.scheme == 'http' &&
        fallback.scheme == 'http' &&
        primary.path == '/' &&
        fallback.path == '/' &&
        _loopbackHosts.contains(primaryHost) &&
        _loopbackHosts.contains(fallbackHost);
  }

  Future<List<int>> _readBoundedResponseBytes(
    HttpClientResponse response, {
    required int maxBytes,
    Duration? timeout,
  }) async {
    final contentLength = response.contentLength;
    if (contentLength > maxBytes) {
      throw const BootstrapFailure(
        'Ответ сервиса оказался слишком большим. Попробуй ещё раз.',
        operationalCode: 'API-010',
      );
    }

    final iterator = StreamIterator<List<int>>(response);
    final bytes = <int>[];
    final deadline = DateTime.now().add(timeout ?? requestTimeout);
    try {
      while (true) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          throw TimeoutException('response body deadline exceeded');
        }
        final hasNext = await iterator.moveNext().timeout(remaining);
        if (!hasNext) {
          return bytes;
        }
        final chunk = iterator.current;
        if (chunk.length > maxBytes - bytes.length) {
          throw const BootstrapFailure(
            'Ответ сервиса оказался слишком большим. Попробуй ещё раз.',
            operationalCode: 'API-010',
          );
        }
        bytes.addAll(chunk);
      }
    } finally {
      await iterator.cancel();
    }
  }

  bool _isSessionFailure(int? statusCode) =>
      statusCode == HttpStatus.unauthorized;

  bool _shouldRetryStatus(int statusCode) =>
      statusCode == HttpStatus.requestTimeout ||
      statusCode == HttpStatus.tooManyRequests ||
      statusCode == HttpStatus.badGateway ||
      statusCode == HttpStatus.serviceUnavailable ||
      statusCode == HttpStatus.gatewayTimeout;

  String _platformErrorCode(HttpClientResponse response, {String body = '', String? legacyDetailCode}) {
    final serviceCode = response.headers.value('X-POKROV-Error');
    final normalized = (serviceCode ??
            response.headers.value(_platformErrorCodeHeader) ?? '')
        .trim()
        .toLowerCase();
    final validHeader = _platformErrorCodePattern.hasMatch(normalized);
    // Older servers add a generic auth header to these string-detail denials.
    if (validHeader && (legacyDetailCode == null || serviceCode != null || normalized != 'forbidden')) {
      return normalized;
    }
    try {
      final decoded = jsonDecode(body);
      final detail = decoded is Map ? decoded['detail'] : null;
      if (legacyDetailCode != null && detail == legacyDetailCode) return legacyDetailCode;
      if (validHeader) return normalized;
      final code = detail is Map ? detail['code'] : null;
      if (code is String) {
        final normalizedCode = code.trim().toLowerCase();
        if (_platformErrorCodePattern.hasMatch(normalizedCode)) return normalizedCode;
      }
    } on FormatException {
      // Error pages without a JSON reason keep their original HTTP status.
    }
    return validHeader ? normalized : '';
  }

  Duration _retryDelayForAttempt(int attempt) {
    final baseMs = 350 * (attempt + 1) * (attempt + 1);
    return Duration(milliseconds: baseMs);
  }

  String _routeModeWireValue(RouteMode routeMode) {
    switch (routeMode) {
      case RouteMode.selectedApps:
        return 'selected_apps';
      case RouteMode.excludedApps:
      case RouteMode.selectiveServices:
      case RouteMode.fullTunnel:
      case RouteMode.allExceptRu:
        return 'all_traffic';
    }
  }

  String _safeWarpToken(String value, {required String fallback}) {
    final cleaned = value.trim().toLowerCase();
    if (cleaned.isEmpty || !RegExp(r'^[a-z0-9_:-]{2,64}$').hasMatch(cleaned)) {
      return fallback;
    }
    return cleaned;
  }

  Map<String, Object?> _sanitizeWarpRuntimeMeta(
    Map<String, Object?> meta,
  ) {
    final sanitized = <String, Object?>{};
    for (final entry in meta.entries) {
      final key = entry.key.trim();
      if (key.isEmpty || _isUnsafeWarpMetaKey(key)) {
        continue;
      }
      final value = _sanitizeWarpRuntimeMetaValue(entry.value);
      if (value != null) {
        sanitized[key] = value;
      }
    }
    return sanitized;
  }

  Object? _sanitizeWarpRuntimeMetaValue(Object? value) {
    if (value == null) {
      return null;
    }
    if (value is bool || value is num) {
      return value;
    }
    if (value is String) {
      final cleaned = value.trim();
      if (cleaned.isEmpty) {
        return null;
      }
      final lowered = cleaned.toLowerCase();
      if (lowered.contains('://') ||
          lowered.contains('private-key') ||
          lowered.contains('access-token') ||
          lowered.contains('bearer ')) {
        return '[redacted]';
      }
      return cleaned.length > 500 ? cleaned.substring(0, 500) : cleaned;
    }
    if (value is Map) {
      return _sanitizeWarpRuntimeMeta(
        value.map((key, child) => MapEntry(key.toString(), child)),
      );
    }
    if (value is Iterable) {
      return value
          .take(20)
          .map(_sanitizeWarpRuntimeMetaValue)
          .where((item) => item != null)
          .toList(growable: false);
    }
    return value.toString();
  }

  String _sanitizeWarpRuntimeMessage(String value) {
    final sanitized = _sanitizeWarpRuntimeMetaValue(value);
    if (sanitized is! String) {
      return '';
    }
    return sanitized.length > 240 ? sanitized.substring(0, 240) : sanitized;
  }

  bool _isUnsafeWarpMetaKey(String key) {
    final lowered = key.toLowerCase().replaceAll('-', '_');
    const unsafeFragments = <String>[
      'account',
      'auth',
      'cookie',
      'key',
      'private',
      'secret',
      'subscription',
      'token',
      'url',
      'warp_config',
      'wireguard',
    ];
    return unsafeFragments.any((fragment) => lowered.contains(fragment));
  }

  String _profileName({
    required HostPlatform hostPlatform,
    required String profileRevision,
  }) {
    final revision = profileRevision.isEmpty ? 'managed' : profileRevision;
    final normalized = revision.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '-');
    return 'pokrov-${hostPlatform.name}-$normalized';
  }

  Future<String> _deviceName(HostPlatform hostPlatform) async {
    if (television case final tv?) return 'POKROV для ${tv.label}';
    var host = '';
    try {
      host = _trim(
        (await deviceNameResolver?.call(hostPlatform)) ?? '',
        80,
      );
    } catch (_) {
      // A platform identity is helpful presentation data, never a bootstrap
      // dependency. Fall back without exposing a native channel failure.
    }
    if (host.isEmpty && hostPlatform != HostPlatform.windows) {
      host = _safeLocalHostName();
    }
    final normalized = host.trim().toLowerCase();
    final usefulHost = normalized.isEmpty ||
            normalized == 'localhost' ||
            normalized == 'localhost.localdomain' ||
            normalized == 'device'
        ? ''
        : host.trim();
    return _trim(
      usefulHost.isEmpty
          ? 'POKROV ${hostPlatform.label}'
          : 'POKROV ${hostPlatform.label} $usefulHost',
      120,
    );
  }

  Future<String?> _deviceModel(HostPlatform hostPlatform) async {
    try {
      final model = (await deviceNameResolver?.call(hostPlatform))?.trim();
      return model == null || model.isEmpty || model.length > 80 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(model) ? null : model;
    } on Object {
      return null;
    }
  }

  String _userAgent(HostPlatform hostPlatform) =>
      'POKROV/${hostPlatform.name}/$pokrovClientVersion';

  String _generateInstallId(HostPlatform hostPlatform) {
    final random = Random.secure();
    final bytes = List<int>.generate(12, (_) => random.nextInt(256));
    final suffix = base64Url.encode(bytes).replaceAll('=', '');
    return '${hostPlatform.name}-$suffix';
  }

  String _safeLocalHostName() {
    try {
      return _trim(Platform.localHostname, 48);
    } catch (_) {
      return 'device';
    }
  }

  String _errorMessageForResponse(String text, int statusCode, {String code = ''}) {
    final knownMessage = portalFailureUserMessage(PortalFailureReason.fromCode(code));
    if (knownMessage != null) return knownMessage;
    if (statusCode >= HttpStatus.internalServerError && statusCode < 600) {
      return 'Сервис подготовки временно недоступен. Попробуй ещё раз.';
    }
    if (statusCode >= HttpStatus.badRequest &&
        statusCode < HttpStatus.internalServerError) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) {
          final detailValue = decoded['detail'];
          final detail = detailValue is Map
              ? _readText(detailValue['message'] ?? detailValue['detail'])
              : _readText(detailValue);
          if (detail == 'selected node is not eligible') {
            return 'Эта локация сейчас недоступна. Выбери другую.';
          }
          final safeDetail = _safeUserCopy(detail);
          if (safeDetail.isNotEmpty) {
            return safeDetail;
          }
        }
      } catch (_) {
        // Non-JSON error bodies are not consumer copy.
      }
    }
    return 'Не удалось выполнить запрос. Попробуй ещё раз.';
  }

  String _safeUserCopy(String value) {
    final normalized = _trim(value.replaceAll(RegExp(r'\s+'), ' '), 180);
    if (normalized.isEmpty) {
      return '';
    }
    final unsafeMarker = RegExp(
      r'(?:\b[a-z][a-z0-9+.-]*://|\b(?:\d{1,3}\.){3}\d{1,3}\b|:\d{1,5}\b|\b(?:port|порт)\s*[:=]?\s*\d+|\b(?:exception|stack(?:trace)?|traceback|platformexception|socketexception|handshake|protocol|vless|vmess|trojan|socks|(?:access|refresh)[ _-]?token|token|secret|password|authorization|bearer|cookie|session|api[ _-]?key|credential)\b)',
      caseSensitive: false,
    );
    return unsafeMarker.hasMatch(normalized) ? '' : normalized;
  }

  Map<String, dynamic> _readMap(Object? value) {
    if (value is Map<String, dynamic>) {
      return value;
    }
    if (value is Map) {
      return value.map(
        (key, item) => MapEntry(
          key.toString(),
          item,
        ),
      );
    }
    return const <String, dynamic>{};
  }

  String _readText(Object? value, {String fallback = ''}) {
    final text = value == null ? '' : value.toString().trim();
    return text.isEmpty ? fallback : text;
  }

  bool _readBool(Object? value) {
    if (value is bool) {
      return value;
    }
    final text = value == null ? '' : value.toString().trim().toLowerCase();
    return text == '1' || text == 'true' || text == 'yes' || text == 'on';
  }

  int _readInt(Object? value) {
    if (value is int) {
      return value;
    }
    return int.tryParse((value ?? '').toString()) ?? 0;
  }

  double _readDouble(Object? value) {
    if (value is double) {
      return value;
    }
    if (value is int) {
      return value.toDouble();
    }
    return double.tryParse((value ?? '').toString()) ?? 0;
  }

  int? _readNullableInt(Object? value) {
    if (value == null) {
      return null;
    }
    final parsed = _readInt(value);
    return parsed == 0 ? null : parsed;
  }

  Uri? _readOptionalUri(Object? value) {
    final text = _readText(value);
    if (text.isEmpty) {
      return null;
    }
    return Uri.tryParse(text);
  }

  String _trim(String value, int maxLength) {
    final text = value.trim();
    if (text.length <= maxLength) {
      return text;
    }
    return text.substring(0, maxLength);
  }
}

abstract interface class SupportTicketService {
  Future<List<SupportTicketThread>> listTickets({
    required HostPlatform hostPlatform,
    int limit,
  });

  Future<SupportTicketThread> getTicket({
    required HostPlatform hostPlatform,
    required int ticketId,
  });

  Future<SupportTicketReceipt> createTicket({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required String statusLabel,
    required String body,
    required String clientMessageId,
    bool requestOperator,
    String? incidentId,
    String subject,
    Map<String, Object?> diagnostics,
  });

  Future<SupportTicketThread> sendMessage({
    required HostPlatform hostPlatform,
    required int ticketId,
    required String body,
    required String clientMessageId,
    bool requestOperator,
    int? expectedVersion,
    RouteMode? routeMode,
    String statusLabel,
    Map<String, Object?> diagnostics,
  });

  Future<({String summary, int version})> prepareHandoff(HostPlatform platform, int ticketId);

  Future<SupportTicketThread> setTicketClosed(HostPlatform platform, int ticketId, bool closed);

  Future<SupportActionResult> decideTicketAction(
    HostPlatform platform, int ticketId, String actionId, bool confirm, {String? confirmationId, String? code}
  );
}

typedef SupportVerification = ({String id, String via, int expiresIn});
typedef SupportActionResult = ({SupportTicketThread ticket, SupportVerification? verification});
typedef SupportProposedAction = ({String id, String label, String detail, String confirmLabel});

class SupportTicketThread {
  const SupportTicketThread({
    required this.id,
    required this.status,
    required this.statusTitle,
    required this.subject,
    required this.createdAt,
    required this.updatedAt,
    required this.closedAt,
    required this.lastMessagePreview,
    required this.messages,
    this.assistantOnly = false,
    this.waitingOn = '',
    this.version = 0,
    this.proposedAction,
  });

  final int id;
  final String status;
  final String statusTitle;
  final String subject;
  final String createdAt;
  final String updatedAt;
  final String closedAt;
  final String lastMessagePreview;
  final List<SupportTicketMessage> messages;
  final bool assistantOnly;
  final String waitingOn;
  final int version;
  final SupportProposedAction? proposedAction;

  bool get isClosed => status.toLowerCase() == 'closed';
}

class SupportTicketMessage {
  const SupportTicketMessage({
    required this.id,
    required this.ticketId,
    required this.senderRole,
    required this.body,
    required this.mediaType,
    required this.mediaFileId,
    required this.mediaPayload,
    required this.createdAt,
  });

  final int id;
  final int ticketId;
  final String senderRole;
  final String body;
  final String mediaType;
  final String mediaFileId;
  final String mediaPayload;
  final String createdAt;

  bool get isUser => senderRole.toLowerCase() == 'user';
}

class SupportTicketReceipt {
  const SupportTicketReceipt({
    required this.ticketId,
    required this.statusTitle,
    required this.messageCount,
  });

  final int ticketId;
  final String statusTitle;
  final int messageCount;
}

class SupportTicketFailure implements Exception {
  const SupportTicketFailure(
    this.message, {
    this.statusCode,
  });

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

abstract interface class SupportBundleTransferService {
  bool get supportBundleEncryptionConfigured;

  Future<List<String>> listPendingSupportBundles();

  Future<SupportBundleDeliveryResult> retrySupportBundle({
    required HostPlatform hostPlatform,
    required String diagnosticId,
  });

  Future<SupportModeActivation> redeemSupportMode({
    required HostPlatform hostPlatform,
    required String activationCode,
    required String appVersion,
    required String buildNumber,
  });

  Future<SupportBundleExportResult> exportSupportBundle({
    required HostPlatform hostPlatform,
    required PreparedSupportBundle prepared,
  });

  Future<SupportBundleDeliveryResult> deliverSupportBundle({
    required HostPlatform hostPlatform,
    required PreparedSupportBundle prepared,
    required String caseSummary,
    int? ticketId,
  });
}

abstract interface class SupportBundleExportDestination {
  Future<bool> save({
    required HostPlatform hostPlatform,
    required EncryptedSupportBundle bundle,
  });
}

final class PokrovPlatformSupportBundleExportDestination
    implements SupportBundleExportDestination {
  const PokrovPlatformSupportBundleExportDestination();

  static const _androidChannel = MethodChannel('space.pokrov/support-export');

  @override
  Future<bool> save({
    required HostPlatform hostPlatform,
    required EncryptedSupportBundle bundle,
  }) async {
    if (hostPlatform == HostPlatform.android) {
      final selected = await _androidChannel.invokeMethod<String?>(
        'saveEncryptedBundle',
        <String, Object?>{
          'bytes': bundle.bytes,
          'name': bundle.suggestedFileName,
        },
      );
      return selected != null && selected.isNotEmpty;
    }
    if (hostPlatform == HostPlatform.windows) {
      final location = await getSaveLocation(
        suggestedName: bundle.suggestedFileName,
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(
            label: 'POKROV encrypted support bundle',
            extensions: <String>['pokrov-support'],
          ),
        ],
      );
      if (location == null) {
        return false;
      }
      final file = XFile.fromData(
        bundle.bytes,
        mimeType: 'application/vnd.pokrov.support-bundle+json',
        name: bundle.suggestedFileName,
      );
      await file.saveTo(location.path);
      return true;
    }
    throw const SupportBundleTransferFailure(
      'support_export_unsupported',
      'Экспорт диагностики недоступен на этой платформе.',
    );
  }
}

final class SupportModeActivation {
  SupportModeActivation({
    required Map<String, Object?> signedPolicy,
    required this.policy,
  }) : signedPolicy = Map<String, Object?>.unmodifiable(signedPolicy);

  final Map<String, Object?> signedPolicy;
  final VerifiedSupportCollectionPolicy policy;
}

class SupportBundleTransferFailure implements Exception {
  const SupportBundleTransferFailure(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => message;
}

class PokrovFileSupportBundleOutbox implements SupportBundleEncryptedOutbox {
  const PokrovFileSupportBundleOutbox({
    Future<Directory> Function()? directoryResolver,
  }) : _directoryResolver = directoryResolver ?? getApplicationSupportDirectory;

  static const _maximumEnvelopeBytes = 2621440;
  static const _maximumOutboxBytes = 24 * 1024 * 1024;
  final Future<Directory> Function() _directoryResolver;

  Future<Directory> _root() async {
    final support = await _directoryResolver();
    final root = Directory(
      '${support.path}${Platform.pathSeparator}support-bundle-outbox',
    );
    await root.create(recursive: true);
    return root;
  }

  String _validateDiagnosticId(String value) {
    if (!RegExp(r'^diag-[a-f0-9]{24}$').hasMatch(value)) {
      throw const SupportBundleTransferFailure(
        'outbox_name_invalid',
        'Не удалось безопасно сохранить пакет диагностики.',
      );
    }
    return value;
  }

  Future<File> _file(String diagnosticId) async {
    final root = await _root();
    final safeId = _validateDiagnosticId(diagnosticId);
    return File('${root.path}${Platform.pathSeparator}$safeId.pokrov-support');
  }

  @override
  Future<List<String>> listDiagnosticIds() async {
    final root = await _root();
    final ids = <String>[];
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! File) {
        continue;
      }
      final name = entry.uri.pathSegments.last;
      final match = RegExp(r'^(diag-[a-f0-9]{24})\.pokrov-support$')
          .firstMatch(name);
      if (match != null) {
        ids.add(match.group(1)!);
      }
    }
    return ids..sort();
  }

  @override
  Future<StoredEncryptedSupportBundle?> load(String diagnosticId) async {
    final file = await _file(diagnosticId);
    if (!await file.exists()) {
      return null;
    }
    final length = await file.length();
    if (length <= 0 || length > _maximumEnvelopeBytes) {
      throw const SupportBundleTransferFailure(
        'outbox_content_invalid',
        'Сохраненный пакет диагностики поврежден.',
      );
    }
    final bytes = await file.readAsBytes();
    _validateEncryptedEnvelope(bytes, diagnosticId);
    return StoredEncryptedSupportBundle(
      diagnosticId: diagnosticId,
      reference: file.path,
      bytes: bytes,
    );
  }

  @override
  Future<StoredEncryptedSupportBundle> save(
    EncryptedSupportBundle bundle,
  ) async {
    final root = await _root();
    // All service instances in the app isolate share admission for this spool.
    return _withAppFirstStateFileLock(File('${root.path}/.admission'),
        () async {
      final existing = await load(bundle.diagnosticId);
      if (existing != null) {
        return existing;
      }
      final file = await _file(bundle.diagnosticId);
      final next = File('${file.path}.next');
      final bytes = bundle.bytes;
      if (bytes.isEmpty || bytes.length > _maximumEnvelopeBytes) {
        throw const SupportBundleTransferFailure(
          'outbox_content_invalid',
          'Размер пакета диагностики превышает допустимый предел.',
        );
      }
      _validateEncryptedEnvelope(bytes, bundle.diagnosticId);
      if (await next.exists()) {
        await next.delete();
      }
      var occupied = 0;
      await for (final entry in root.list(followLinks: false)) {
        if (entry is File) {
          occupied += await entry.length();
        }
      }
      if (occupied + bytes.length > _maximumOutboxBytes) {
        throw const SupportBundleTransferFailure(
          'outbox_full',
          'Хранилище диагностики заполнено. Повтори отправку сохранённого пакета.',
        );
      }
      await next.writeAsBytes(bytes, flush: true);
      try {
        await next.rename(file.path);
      } on FileSystemException {
        if (await file.exists()) {
          try {
            await next.delete();
          } on FileSystemException {
            // The canonical encrypted object already won the race. A stale
            // temporary file is harmless and will be replaced on the next save.
          }
        } else {
          rethrow;
        }
      }
      return (await load(bundle.diagnosticId))!;
    });
  }

  @override
  Future<void> remove(StoredEncryptedSupportBundle stored) async {
    final file = await _file(stored.diagnosticId);
    if (file.path != stored.reference) {
      throw const SupportBundleTransferFailure(
        'outbox_reference_invalid',
        'Не удалось безопасно удалить отправленный пакет.',
      );
    }
    if (await file.exists()) {
      await file.delete();
    }
  }

  void _validateEncryptedEnvelope(List<int> bytes, String diagnosticId) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
      const expectedFields = <String>{
        'algorithm',
        'bundle_sha256',
        'ciphertext_b64',
        'diagnostic_id',
        'ephemeral_public_key_b64',
        'mac_b64',
        'manifest_sha256',
        'nonce_b64',
        'recipient_key_id',
        'schema_version',
      };
      final actualFields = decoded is Map
          ? decoded.keys.map((key) => key.toString()).toSet()
          : const <String>{};
      if (decoded is! Map ||
          actualFields.length != expectedFields.length ||
          !actualFields.containsAll(expectedFields) ||
          decoded['schema_version'] != 1 ||
          decoded['algorithm'] != 'X25519-HKDF-SHA256-AES-256-GCM' ||
          decoded['diagnostic_id'] != diagnosticId ||
          decoded['bundle_sha256'] is! String ||
          decoded['ciphertext_b64'] is! String ||
          decoded['ephemeral_public_key_b64'] is! String ||
          decoded['mac_b64'] is! String ||
          decoded['manifest_sha256'] is! String ||
          decoded['nonce_b64'] is! String ||
          decoded['recipient_key_id'] is! String) {
        throw const FormatException('invalid encrypted envelope');
      }
    } on Object {
      throw const SupportBundleTransferFailure(
        'outbox_content_invalid',
        'Сохраненный пакет диагностики поврежден.',
      );
    }
  }
}

class _SupportBundleSignedKeySetCache {
  const _SupportBundleSignedKeySetCache(this._directoryResolver);

  final Future<Directory> Function() _directoryResolver;

  Future<File> _file() async {
    final directory = await _directoryResolver();
    await directory.create(recursive: true);
    return File(
      '${directory.path}${Platform.pathSeparator}support-key-set-v1.json',
    );
  }

  Future<Map<String, Object?>?> read() async {
    try {
      final file = await _file();
      if (!await file.exists() || await file.length() > 24 * 1024) {
        return null;
      }
      final value = jsonDecode(await file.readAsString());
      return value is Map
          ? value.map((key, item) => MapEntry(key.toString(), item))
          : null;
    } on Object {
      return null;
    }
  }

  Future<void> write(Map<String, Object?> envelope) async {
    final file = await _file();
    final next = File('${file.path}.next');
    await next.writeAsString(jsonEncode(envelope), flush: true);
    if (await file.exists()) {
      await file.delete();
    }
    await next.rename(file.path);
  }
}

Map<String, String> _compiledSupportSigningKeys() {
  if (pokrovSupportSigningKeyId.isEmpty ||
      pokrovSupportSigningPublicKeyB64.isEmpty) {
    return const <String, String>{};
  }
  return <String, String>{
    pokrovSupportSigningKeyId: pokrovSupportSigningPublicKeyB64,
  };
}

class AppFirstSupportTicketService
    implements SupportTicketService, SupportBundleTransferService {
  AppFirstSupportTicketService({
    AppFirstRuntimeBootstrapper? bootstrapper,
    String apiBaseUrl = 'https://app.pokrov.space',
    Future<Directory> Function()? supportDirectoryResolver,
    HttpClient Function()? httpClientFactory,
    Future<void> Function(Duration delay)? delayScheduler,
    Duration connectionTimeout = const Duration(seconds: 8),
    Duration requestTimeout = const Duration(seconds: 15),
    int maxRequestAttempts = 3,
    Map<String, String>? supportSigningPublicKeysById,
    SupportBundleEncryptedOutbox? supportBundleOutbox,
    SupportBundleExportDestination? supportBundleExportDestination,
  })  : _supportSigningPublicKeysById = Map<String, String>.unmodifiable(
          supportSigningPublicKeysById ?? _compiledSupportSigningKeys(),
        ),
        _supportBundleOutbox = supportBundleOutbox ??
            PokrovFileSupportBundleOutbox(
              directoryResolver: supportDirectoryResolver,
            ),
        _supportBundleExportDestination = supportBundleExportDestination ??
            const PokrovPlatformSupportBundleExportDestination(),
        _supportKeySetCache = _SupportBundleSignedKeySetCache(
          supportDirectoryResolver ?? getApplicationSupportDirectory,
        ),
        _bootstrapper = bootstrapper ?? AppFirstRuntimeBootstrapper(
          apiBaseUrl: apiBaseUrl,
          supportDirectoryResolver: supportDirectoryResolver,
          httpClientFactory: httpClientFactory,
          delayScheduler: delayScheduler,
          connectionTimeout: connectionTimeout,
          requestTimeout: requestTimeout,
          maxRequestAttempts: maxRequestAttempts,
        );

  final AppFirstRuntimeBootstrapper _bootstrapper;
  late final SupportOutbox outbox = SupportOutbox(_bootstrapper);
  final Map<String, String> _supportSigningPublicKeysById;
  final SupportBundleEncryptedOutbox _supportBundleOutbox;
  final SupportBundleExportDestination _supportBundleExportDestination;
  final _SupportBundleSignedKeySetCache _supportKeySetCache;

  static const _defaultSubject = 'Поддержка POKROV';
  static const _diagnosticMediaType = 'app_diagnostics';
  static const _allowedDiagnosticKeys = <String>{
    'app_version',
    'build_number',
    'report_run_id',
    'report_sequence',
    'attempt_number',
    'runtime_phase',
    'failure_kind',
    'failure_operation',
    'native_phase',
    'egress_stage',
    'egress_outcome',
    'egress_error_domain',
    'egress_error_code',
    'egress_elapsed_ms',
    'egress_target',
    'egress_owner_remaining_ms_at_entry',
    'egress_dns_a_accepted',
    'egress_http_local_is_tun',
    'error_code',
    'probe_stage',
    'probe_operation',
    'probe_cause',
    'probe_target',
    'probe_request',
    'probe_os_error_code',
    'probe_status',
    'platform',
    'os_version',
    'route_mode',
    'connection_status',
    'entitlement_state',
    'recent_error_category',
    'selected_region',
    'selected_country',
    'tunnel_health',
    'egress_health',
    'dns_health',
    'uplink_health',
    'device_name',
    'app_build',
    'enhanced_protection_state',
    'enhanced_protection_consent',
    'enhanced_protection_available',
    'enhanced_protection_error',
  };

  @override
  bool get supportBundleEncryptionConfigured =>
      _supportSigningPublicKeysById.isNotEmpty;

  @override
  Future<List<String>> listPendingSupportBundles() =>
      _supportBundleOutbox.listDiagnosticIds();

  @override
  Future<SupportBundleDeliveryResult> retrySupportBundle({
    required HostPlatform hostPlatform,
    required String diagnosticId,
  }) =>
      SupportBundleDeliveryCoordinator(
        transport: _AppFirstSupportBundleUploadTransport(
          service: this,
          hostPlatform: hostPlatform,
        ),
        outbox: _supportBundleOutbox,
        delayScheduler: _bootstrapper._delayScheduler,
      ).retry(
        diagnosticId: diagnosticId,
        caseSummary: 'Повторная отправка сохранённой диагностики POKROV.',
      );

  @override
  Future<SupportModeActivation> redeemSupportMode({
    required HostPlatform hostPlatform,
    required String activationCode,
    required String appVersion,
    required String buildNumber,
  }) async {
    if (!supportBundleEncryptionConfigured ||
        (hostPlatform != HostPlatform.android &&
            hostPlatform != HostPlatform.windows)) {
      throw const SupportBundleTransferFailure(
        'support_mode_unavailable',
        'Временный режим поддержки недоступен в этой сборке.',
      );
    }
    final response = await _requestJsonWithSession(
      method: 'POST',
      path: '/api/client/support/mode/redeem',
      hostPlatform: hostPlatform,
      body: <String, Object?>{
        'app_version': appVersion,
        'build_number': buildNumber,
        'code': activationCode.trim(),
        'platform': hostPlatform.name,
      },
    );
    final rawPolicy = response['policy'];
    if (rawPolicy is! Map) {
      throw const SupportBundleTransferFailure(
        'support_mode_policy_invalid',
        'Сервер вернул недействительную политику поддержки.',
      );
    }
    final envelope = rawPolicy.map<String, Object?>(
      (key, value) => MapEntry(key.toString(), value),
    );
    try {
      final policy = await SupportSignedContractVerifier(
        signingPublicKeysById: _supportSigningPublicKeysById,
      ).verifyCollectionPolicy(
        envelope,
        now: DateTime.now().toUtc(),
        platform: hostPlatform.name,
        appVersion: appVersion,
        buildNumber: buildNumber,
      );
      return SupportModeActivation(signedPolicy: envelope, policy: policy);
    } on SupportBundleFailure {
      throw const SupportBundleTransferFailure(
        'support_mode_policy_invalid',
        'Подпись или параметры режима поддержки недействительны.',
      );
    }
  }

  @override
  Future<SupportBundleExportResult> exportSupportBundle({
    required HostPlatform hostPlatform,
    required PreparedSupportBundle prepared,
  }) async {
    if (!supportBundleEncryptionConfigured) {
      throw const SupportBundleTransferFailure(
        'support_signing_key_unavailable',
        'Подписанный ключ поддержки не настроен в этой сборке.',
      );
    }
    final now = DateTime.now().toUtc();
    final resolution = await _resolveSupportRecipient(
      hostPlatform: hostPlatform,
      now: now,
    );
    final recipient = resolution.recipient;
    if (recipient == null) {
      if (resolution.onlineFailure case final SupportBundleFailure failure) {
        throw failure;
      }
      throw SupportBundleTransferFailure(
        'support_recipient_unavailable',
        resolution.onlineFailure is SupportTicketFailure
            ? (resolution.onlineFailure! as SupportTicketFailure).message
            : 'Не удалось получить проверенный ключ поддержки.',
      );
    }
    final encrypted = await prepared.encrypt(recipient: recipient, now: now);
    final saved = await _supportBundleExportDestination.save(
      hostPlatform: hostPlatform,
      bundle: encrypted,
    );
    return SupportBundleExportResult(
      state: saved
          ? SupportBundleExportState.exported
          : SupportBundleExportState.cancelled,
      fileName: encrypted.suggestedFileName,
    );
  }

  @override
  Future<SupportBundleDeliveryResult> deliverSupportBundle({
    required HostPlatform hostPlatform,
    required PreparedSupportBundle prepared,
    required String caseSummary,
    int? ticketId,
  }) async {
    if (!supportBundleEncryptionConfigured) {
      throw const SupportBundleTransferFailure(
        'support_signing_key_unavailable',
        'Подписанный ключ поддержки не настроен в этой сборке.',
      );
    }
    final now = DateTime.now().toUtc();
    final resolution = await _resolveSupportRecipient(
      hostPlatform: hostPlatform,
      now: now,
    );
    final recipient = resolution.recipient;
    final onlineFailure = resolution.onlineFailure;
    final existing = await _supportBundleOutbox.load(
      prepared.preview.diagnosticId,
    );
    if (recipient == null && existing == null) {
      if (onlineFailure case final SupportBundleFailure failure) {
        throw failure;
      }
      throw SupportBundleTransferFailure(
        'support_recipient_unavailable',
        onlineFailure is SupportTicketFailure
            ? onlineFailure.message
            : 'Не удалось получить проверенный ключ поддержки.',
      );
    }
    return SupportBundleDeliveryCoordinator(
      transport: _AppFirstSupportBundleUploadTransport(
        service: this,
        hostPlatform: hostPlatform,
      ),
      outbox: _supportBundleOutbox,
      delayScheduler: _bootstrapper._delayScheduler,
    ).deliver(
      prepared: prepared,
      recipient: recipient,
      now: now,
      caseSummary: _trimForTicket(caseSummary, 500),
      ticketId: ticketId,
    );
  }

  Future<({VerifiedSupportRecipient? recipient, Object? onlineFailure})>
      _resolveSupportRecipient({
    required HostPlatform hostPlatform,
    required DateTime now,
  }) async {
    final verifier = SupportSignedContractVerifier(
      signingPublicKeysById: _supportSigningPublicKeysById,
    );
    VerifiedSupportRecipient? recipient;
    Object? onlineFailure;
    final client = _bootstrapper._createHttpClient(hostPlatform);
    try {
      final envelope = await _bootstrapper._requestJson(
        method: 'GET',
        path: '/api/client/support/bundles/key-set',
        hostPlatform: hostPlatform,
        client: client,
      );
      final normalized = envelope.map<String, Object?>(
        (key, value) => MapEntry(key, value),
      );
      final keySet = await verifier.verifyKeySet(normalized, now: now);
      recipient = keySet.activeRecipient(now);
      await _supportKeySetCache.write(normalized);
    } on Object catch (error) {
      onlineFailure = error is BootstrapFailure && error.code == 'support_key_set_expired'
          ? const SupportBundleFailure('support_key_set_expired') : error;
      final cached = await _supportKeySetCache.read();
      if (cached != null) {
        try {
          final keySet = await verifier.verifyKeySet(cached, now: now);
          recipient = keySet.activeRecipient(now);
        } on Object {
          recipient = null;
        }
      }
    } finally {
      client.close(force: true);
    }
    return (
      recipient: recipient,
      onlineFailure: onlineFailure,
    );
  }

  @override
  Future<List<SupportTicketThread>> listTickets({
    required HostPlatform hostPlatform,
    int limit = 5,
  }) async {
    final boundedLimit = limit.clamp(1, 50);
    final response = await _requestJsonWithSession(
      method: 'GET',
      path: '/api/tickets?limit=$boundedLimit',
      hostPlatform: hostPlatform,
    );
    final rawTickets = response['tickets'];
    if (rawTickets is! List) {
      return const <SupportTicketThread>[];
    }
    return rawTickets
        .map((item) => _ticketThreadFromMap(_bootstrapper._readMap(item)))
        .where((ticket) => ticket.id > 0)
        .toList(growable: false);
  }

  @override
  Future<SupportTicketThread> getTicket({
    required HostPlatform hostPlatform,
    required int ticketId,
  }) async {
    final response = await _requestJsonWithSession(
      method: 'GET',
      path: '/api/tickets/$ticketId',
      hostPlatform: hostPlatform,
    );
    return _ticketThreadFromResponse(response);
  }

  @override
  Future<SupportTicketReceipt> createTicket({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required String statusLabel,
    required String body,
    required String clientMessageId,
    bool requestOperator = false,
    String? incidentId,
    String subject = _defaultSubject,
    Map<String, Object?> diagnostics = const <String, Object?>{},
  }) async {
    final cleanBody = _trimForTicket(body, 2000);
    if (cleanBody.isEmpty) {
      throw const SupportTicketFailure('Сообщение не должно быть пустым.');
    }

    final response = await outbox.submit(hostPlatform, null, {
      'subject': _trimForTicket(subject, 200).isEmpty ? _defaultSubject : _trimForTicket(subject, 200),
      'body': cleanBody,
      'client_message_id': clientMessageId,
      if (requestOperator) 'request_operator': true,
      if (incidentId != null) 'incident_id': incidentId,
      if (diagnostics.isNotEmpty) ...{
        'media_type': _diagnosticMediaType,
        'media_payload': _diagnosticsPayload(
          hostPlatform: hostPlatform, routeMode: routeMode, statusLabel: statusLabel,
          diagnostics: diagnostics,
        ),
      },
    });
    return _receiptFromResponse(response);
  }

  @override
  Future<SupportTicketThread> sendMessage({
    required HostPlatform hostPlatform,
    required int ticketId,
    required String body,
    required String clientMessageId,
    bool requestOperator = false,
    int? expectedVersion,
    RouteMode? routeMode,
    String statusLabel = '',
    Map<String, Object?> diagnostics = const <String, Object?>{},
  }) async {
    final cleanBody = _trimForTicket(body, 2000);
    if (cleanBody.isEmpty) {
      throw const SupportTicketFailure('Сообщение не должно быть пустым.');
    }

    final payload = <String, Object?>{
      'body': cleanBody,
      if (expectedVersion != null) 'expected_version': expectedVersion,
      'client_message_id': clientMessageId,
      if (requestOperator) 'request_operator': true,
    };
    if (diagnostics.isNotEmpty) {
      payload
        ..['media_type'] = _diagnosticMediaType
        ..['media_payload'] = _diagnosticsPayload(
          hostPlatform: hostPlatform,
          routeMode: routeMode ?? RouteMode.allExceptRu,
          statusLabel: statusLabel,
          diagnostics: diagnostics,
        );
    }

    return _ticketThreadFromResponse(await outbox.submit(hostPlatform, ticketId, payload));
  }

  @override
  Future<({String summary, int version})> prepareHandoff(HostPlatform platform, int ticketId) async {
    final result = await _bootstrapper._requestClientJsonWithSession(
      hostPlatform: platform, method: 'POST', path: '/api/tickets/$ticketId/summary',
      allowInitialTrial: false, requestTimeoutOverride: _bootstrapper.supportAssistantRequestTimeout,
    );
    return (summary: _clientText(result['summary']), version: _readInt(result['version']));
  }

  @override
  Future<SupportTicketThread> setTicketClosed(HostPlatform platform, int ticketId, bool closed) async =>
      _ticketThreadFromResponse(await _bootstrapper._requestClientJsonWithSession(
        hostPlatform: platform, method: 'POST', allowInitialTrial: false,
        path: '/api/tickets/$ticketId/${closed ? 'close' : 'reopen'}',
      ));

  @override
  Future<SupportActionResult> decideTicketAction(
    HostPlatform platform, int ticketId, String actionId, bool confirm, {String? confirmationId, String? code}
  ) async {
    final result = await _bootstrapper._requestClientJsonWithSession(
      hostPlatform: platform, method: 'POST', allowInitialTrial: false,
      path: '/api/tickets/$ticketId/actions/${Uri.encodeComponent(actionId)}',
      body: {
        'decision': confirm ? 'confirm' : 'cancel',
        if (confirm && confirmationId != null) 'confirmation_id': confirmationId,
        if (confirm && code != null) 'code': code,
      },
    );
    final step = _bootstrapper._readMap(result['verification']);
    return (ticket: _ticketThreadFromResponse(result), verification: step.isEmpty ? null : (
      id: _clientText(step['confirmation_id']),
      via: _clientText(step['via']),
      expiresIn: _readInt(step['expires_in']),
    ));
  }

  Future<Map<String, dynamic>> _requestJsonWithSession({
    required String method,
    required String path,
    required HostPlatform hostPlatform,
    Map<String, Object?>? body,
    Map<String, String> headers = const <String, String>{},
    List<int>? rawBody,
    String rawContentType = 'application/octet-stream',
    Duration? requestTimeoutOverride,
  }) async {
    var state = await _bootstrapper._loadOrCreateState(hostPlatform);
    final client = _bootstrapper._createHttpClient(hostPlatform);
    try {
      for (var attempt = 0; attempt < 2; attempt += 1) {
        if (!state.hasSession) {
          state = await _startTrial(
            state: state,
            hostPlatform: hostPlatform,
            client: client,
          );
        }

        try {
          return await _bootstrapper._requestJson(
            method: method,
            path: path,
            client: client,
            bearerToken: state.sessionToken,
            hostPlatform: hostPlatform,
            body: body,
            headers: headers,
            rawBody: rawBody,
            rawContentType: rawContentType,
            requestTimeoutOverride: requestTimeoutOverride,
          );
        } on BootstrapFailure catch (error) {
          if (path == '/api/client/support/bundles/key-set' &&
              error.code == 'support_key_set_expired') {
            throw const SupportBundleFailure('support_key_set_expired');
          }
          if (attempt == 0 &&
              _bootstrapper._isSessionFailure(error.statusCode)) {
            state = await _startTrial(
              state: state,
              hostPlatform: hostPlatform,
              client: client,
            );
            continue;
          }
          throw SupportTicketFailure(
            error.message,
            statusCode: error.statusCode,
          );
        }
      }
    } finally {
      client.close(force: true);
    }

    throw const SupportTicketFailure(
      'POKROV не смог обновить чат поддержки.',
    );
  }

  Future<_StoredBootstrapState> _startTrial({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required HttpClient client,
  }) {
    return _bootstrapper._startTrial(
      state: state,
      hostPlatform: hostPlatform,
      client: client,
    );
  }

  SupportTicketThread _ticketThreadFromResponse(Map<String, dynamic> response) {
    return _ticketThreadFromMap(_bootstrapper._readMap(response['ticket']));
  }

  SupportTicketThread _ticketThreadFromMap(Map<String, dynamic> ticket) {
    final rawMessages = ticket['messages'];
    final action = _bootstrapper._readMap(ticket['proposed_action']);
    final messages = rawMessages is List
        ? rawMessages
            .map((item) => _ticketMessageFromMap(_bootstrapper._readMap(item)))
            .where((message) => message.id > 0 || message.body.isNotEmpty)
            .toList(growable: false)
        : const <SupportTicketMessage>[];
    return SupportTicketThread(
      id: _readInt(ticket['id']),
      status: _bootstrapper._readText(ticket['status']),
      assistantOnly: _clientBool(ticket['assistant_only']),
      waitingOn: _clientText(ticket['waiting_on']),
      version: _readInt(ticket['version']),
      proposedAction: _clientText(action['id']).isEmpty ? null : (
        id: _clientText(action['id']),
        label: _clientText(action['label']),
        detail: _clientText(action['detail']),
        confirmLabel: _clientText(action['confirm_label'], fallback: 'Подтвердить'),
      ),
      statusTitle: _bootstrapper._readText(ticket['status_title']),
      subject: _bootstrapper._readText(ticket['subject']),
      createdAt: _bootstrapper._readText(ticket['created_at']),
      updatedAt: _bootstrapper._readText(ticket['updated_at']),
      closedAt: _bootstrapper._readText(ticket['closed_at']),
      lastMessagePreview:
          _bootstrapper._readText(ticket['last_message_preview']),
      messages: messages,
    );
  }

  SupportTicketMessage _ticketMessageFromMap(Map<String, dynamic> message) {
    return SupportTicketMessage(
      id: _readInt(message['id']),
      ticketId: _readInt(message['ticket_id']),
      senderRole: _bootstrapper._readText(message['sender_role']),
      body: _bootstrapper._readText(message['body']),
      mediaType: _bootstrapper._readText(message['media_type']),
      mediaFileId: _bootstrapper._readText(message['media_file_id']),
      mediaPayload: _bootstrapper._readText(message['media_payload']),
      createdAt: _bootstrapper._readText(message['created_at']),
    );
  }

  SupportTicketReceipt _receiptFromResponse(Map<String, dynamic> response) {
    final ticket = _bootstrapper._readMap(response['ticket']);
    final messages =
        ticket['messages'] is List ? (ticket['messages'] as List).length : 0;
    return SupportTicketReceipt(
      ticketId: _readInt(ticket['id']),
      statusTitle: _bootstrapper._readText(ticket['status_title']).isEmpty
          ? _bootstrapper._readText(ticket['status'])
          : _bootstrapper._readText(ticket['status_title']),
      messageCount: messages,
    );
  }

  String _diagnosticsPayload({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    required String statusLabel,
    required Map<String, Object?> diagnostics,
  }) {
    final safe = <String, Object?>{
      'app_version': pokrovClientVersion,
      'build_number': pokrovClientBuildNumber,
      'platform': hostPlatform.name,
      'route_mode': _routeModeDiagnosticValue(routeMode),
      'connection_status': _safeDiagnosticValue(statusLabel),
    };

    for (final entry in diagnostics.entries) {
      final key = entry.key.trim();
      if (!_allowedDiagnosticKeys.contains(key)) {
        continue;
      }
      if (key == 'egress_http_local_is_tun' && entry.value != null && entry.value is! bool) continue;
      final value = _safeDiagnosticValue(entry.value);
      if (value != null || (entry.value == null && const {
        'egress_owner_remaining_ms_at_entry', 'egress_dns_a_accepted', 'egress_http_local_is_tun',
      }.contains(key))) {
        safe[key] = value;
      }
    }

    final encoded = jsonEncode(safe);
    if (encoded.length <= 1900) {
      return encoded;
    }
    return jsonEncode(<String, Object?>{
      'app_version': safe['app_version'],
      'build_number': safe['build_number'],
      for (final key in const ['report_run_id', 'report_sequence', 'attempt_number',
        'failure_kind', 'failure_operation', 'native_phase', 'error_code', 'probe_stage',
        'egress_stage', 'egress_outcome', 'egress_error_domain', 'egress_error_code', 'egress_elapsed_ms',
        'egress_target', 'egress_owner_remaining_ms_at_entry', 'egress_dns_a_accepted', 'egress_http_local_is_tun',
        'probe_operation', 'probe_cause', 'probe_target', 'probe_request',
        'probe_os_error_code', 'probe_status'])
        if (safe.containsKey(key)) key: safe[key],
      'platform': safe['platform'],
      'route_mode': safe['route_mode'],
      'connection_status': safe['connection_status'],
    });
  }

  Object? _safeDiagnosticValue(Object? value) {
    if (value == null) {
      return null;
    }
    if (value is bool || value is int || value is double) {
      return value;
    }
    final text = _trimForTicket(value.toString(), 160);
    if (text.isEmpty || _looksSensitive(text)) {
      return null;
    }
    return text;
  }

  bool _looksSensitive(String value) {
    final normalized = value.toLowerCase();
    return normalized.contains('://') ||
        normalized.contains('vless') ||
        normalized.contains('vmess') ||
        normalized.contains('trojan') ||
        normalized.contains('wireguard') ||
        normalized.contains('subscription') ||
        normalized.contains('access_key') ||
        normalized.contains('secret') ||
        normalized.contains('token=') ||
        normalized.contains('uuid=') ||
        normalized.contains('server=');
  }

  String _routeModeDiagnosticValue(RouteMode routeMode) {
    return switch (routeMode) {
      RouteMode.allExceptRu => 'all_except_ru',
      RouteMode.fullTunnel => 'full_tunnel',
      RouteMode.selectiveServices => 'selective_services',
      RouteMode.selectedApps => 'selected_apps',
      RouteMode.excludedApps => 'excluded_apps',
    };
  }

  int _readInt(Object? value) {
    if (value is int) {
      return value;
    }
    return int.tryParse((value ?? '').toString()) ?? 0;
  }

  String _trimForTicket(String value, int maxLength) {
    final text = value.trim();
    if (text.length <= maxLength) {
      return text;
    }
    return text.substring(0, maxLength);
  }
}

class _AppFirstSupportBundleUploadTransport
    implements SupportBundleUploadTransport {
  const _AppFirstSupportBundleUploadTransport({
    required this.service,
    required this.hostPlatform,
  });

  final AppFirstSupportTicketService service;
  final HostPlatform hostPlatform;

  @override
  Future<SupportBundleUploadTicket> issue(
    SupportBundleUploadRequest request,
  ) async {
    final response = await service._requestJsonWithSession(
      method: 'POST',
      path: '/api/client/support/bundles/upload-tickets',
      hostPlatform: hostPlatform,
      body: <String, Object?>{
        'bundle_id': request.bundleId,
        'case_summary': request.caseSummary,
        'content_type': request.contentType,
        'idempotency_key': request.idempotencyKey,
        'sha256': request.sha256,
        'size_bytes': request.sizeBytes,
        if (request.ticketId != null) 'ticket_id': request.ticketId,
      },
    );
    final uploadId = (response['upload_id'] ?? '').toString();
    final uploadTicket = (response['upload_ticket'] ?? '').toString();
    final ticketId = service._readInt(response['ticket_id']);
    final nextOffset = service._readInt(response['next_offset']);
    final status = (response['status'] ?? '').toString();
    if (!RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(uploadId) ||
        uploadTicket.isEmpty ||
        ticketId <= 0 ||
        nextOffset < 0 ||
        !<String>{
          'issued',
          'uploading',
          'queued',
          'validated',
        }.contains(status)) {
      throw const SupportBundleTransferFailure(
        'upload_ticket_invalid',
        'Сервис вернул некорректный тикет загрузки.',
      );
    }
    return SupportBundleUploadTicket(
      uploadId: uploadId,
      uploadTicket: uploadTicket,
      ticketId: ticketId,
      nextOffset: nextOffset,
      status: status,
    );
  }

  @override
  Future<SupportBundleChunkReceipt> putChunk({
    required SupportBundleUploadTicket ticket,
    required int offset,
    required String sha256,
    required List<int> bytes,
  }) async {
    final response = await service._requestJsonWithSession(
      method: 'PUT',
      path: '/api/client/support/bundles/uploads/${ticket.uploadId}/chunks',
      hostPlatform: hostPlatform,
      headers: <String, String>{
        'X-Pokrov-Upload-Ticket': ticket.uploadTicket,
        'X-Pokrov-Chunk-Offset': '$offset',
        'X-Pokrov-Chunk-Sha256': sha256,
      },
      rawBody: bytes,
    );
    final nextOffset = service._readInt(response['next_offset']);
    if (nextOffset <= offset || response['complete'] is! bool) {
      throw const SupportBundleTransferFailure(
        'chunk_receipt_invalid',
        'Сервис вернул некорректное подтверждение части пакета.',
      );
    }
    return SupportBundleChunkReceipt(
      nextOffset: nextOffset,
      complete: response['complete'] as bool,
    );
  }

  @override
  Future<String> complete(SupportBundleUploadTicket ticket) async {
    final response = await service._requestJsonWithSession(
      method: 'POST',
      path: '/api/client/support/bundles/uploads/${ticket.uploadId}/complete',
      hostPlatform: hostPlatform,
      headers: <String, String>{
        'X-Pokrov-Upload-Ticket': ticket.uploadTicket,
      },
    );
    return (response['status'] ?? '').toString();
  }
}

class _ManagedManifestEnvelope {
  const _ManagedManifestEnvelope({
    required this.payload,
    required this.profileRevision,
    required this.managedManifestPath,
    required this.response,
    required this.verifiedAt,
  });

  final ManagedProfilePayload payload;
  final String profileRevision;
  final String managedManifestPath;
  final Map<String, dynamic> response;
  final DateTime verifiedAt;
}

class _SafeRuBridgeEndpoint {
  const _SafeRuBridgeEndpoint({required this.id, required this.label});

  final String id;
  final String label;
}

class _StoredBootstrapState {
  const _StoredBootstrapState({
    required this.installId,
    required this.sessionToken,
    required this.accountId,
    required this.managedManifestPath,
    required this.profileRevision,
    this.refreshToken = '',
    this.expectsSecureSessionToken = false,
    this.sourceSchemaVersion = _appFirstBootstrapStateVersion,
    this.invitationId = '',
    this.invitationPendingUntil = 0,
  });

  final String installId;
  final String sessionToken;
  final String accountId;
  final String managedManifestPath;
  final String profileRevision;
  final String refreshToken;
  final bool expectsSecureSessionToken;
  final int sourceSchemaVersion;
  final String invitationId;
  final int invitationPendingUntil;

  bool get hasSession => sessionToken.trim().isNotEmpty;
  bool get requiresSchemaMigration => sourceSchemaVersion == 0;

  _StoredBootstrapState copyWith({
    String? installId,
    String? sessionToken,
    String? accountId,
    String? managedManifestPath,
    String? profileRevision,
    String? refreshToken,
    bool? expectsSecureSessionToken,
    String? invitationId,
    int? invitationPendingUntil,
  }) {
    final replaced = installId != null && installId != this.installId ||
        accountId != null && accountId != this.accountId ||
        sessionToken != null && this.sessionToken.isNotEmpty && sessionToken != this.sessionToken;
    return _StoredBootstrapState(
      installId: installId ?? this.installId,
      sessionToken: sessionToken ?? this.sessionToken,
      accountId: accountId ?? this.accountId,
      managedManifestPath: managedManifestPath ?? this.managedManifestPath,
      profileRevision: profileRevision ?? this.profileRevision,
      refreshToken: refreshToken ?? this.refreshToken,
      expectsSecureSessionToken:
          expectsSecureSessionToken ?? this.expectsSecureSessionToken,
      sourceSchemaVersion: sourceSchemaVersion,
      invitationId: invitationId ?? (replaced ? '' : this.invitationId),
      invitationPendingUntil: invitationPendingUntil ?? (replaced ? 0 : this.invitationPendingUntil),
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'schema_version': _appFirstBootstrapStateVersion,
      'install_id': installId,
      if (sessionToken.trim().isNotEmpty || expectsSecureSessionToken)
        'session_token_storage': 'secure',
      'account_id': accountId,
      'managed_manifest_path': managedManifestPath,
      'profile_revision': profileRevision,
      if (invitationId.isNotEmpty) 'offline_invitation_id': invitationId,
      if (invitationPendingUntil > 0) 'offline_invitation_pending_until': invitationPendingUntil,
    };
  }

  static _StoredBootstrapState fromJson(Map<String, dynamic> json) {
    final sourceSchemaVersion = _appFirstBootstrapSchemaVersion(json);
    return _StoredBootstrapState(
      installId: (json['install_id'] ?? '').toString(),
      sessionToken: (json['session_token'] ?? '').toString(),
      accountId: (json['account_id'] ?? '').toString(),
      managedManifestPath: (json['managed_manifest_path'] ??
              AppFirstRuntimeBootstrapper._defaultManagedManifestPath)
          .toString(),
      profileRevision: (json['profile_revision'] ?? '').toString(),
      expectsSecureSessionToken:
          (json['session_token_storage'] ?? '').toString() == 'secure',
      sourceSchemaVersion: sourceSchemaVersion,
      invitationId: json['offline_invitation_id'] is String ? json['offline_invitation_id'] as String : '',
      invitationPendingUntil: json['offline_invitation_pending_until'] is int
          ? json['offline_invitation_pending_until'] as int : 0,
    );
  }
}

int _appFirstBootstrapSchemaVersion(Map<String, dynamic> json) {
  if (!json.containsKey('schema_version')) {
    return 0;
  }
  final version = json['schema_version'];
  if (version is int && version == _appFirstBootstrapStateVersion) {
    return version;
  }
  throw const BootstrapFailure(
    'Эта версия POKROV не может безопасно прочитать сохраненное состояние. '
    'Обнови приложение или восстанови совместимую версию.',
  );
}

class _ClientRuleSetCatalog {
  const _ClientRuleSetCatalog({
    required this.definitions,
    required this.domainRuleSetTags,
    required this.ipRuleSetTags,
  });

  static const empty = _ClientRuleSetCatalog(
    definitions: <_ClientRuleSetDefinition>[],
    domainRuleSetTags: <String>[],
    ipRuleSetTags: <String>[],
  );

  final List<_ClientRuleSetDefinition> definitions;
  final List<String> domainRuleSetTags;
  final List<String> ipRuleSetTags;

  bool get isEmpty => definitions.isEmpty;

  List<String> get allRuleSetTags => <String>[
        ...domainRuleSetTags,
        ...ipRuleSetTags,
      ];
}

class _ClientRuleSetDefinition {
  const _ClientRuleSetDefinition({
    required this.tag,
    required this.path,
  });

  final String tag;
  final String path;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'type': 'local',
      'tag': tag,
      'format': 'binary',
      'path': path,
    };
  }
}

class _CachedRuleSetSpec {
  const _CachedRuleSetSpec({
    required this.tag,
    required this.fileName,
    required this.appliesToDns,
    required this.urls,
  });

  final String tag;
  final String fileName;
  final bool appliesToDns;
  final List<String> urls;

  _ClientRuleSetDefinition toDefinition(String path) {
    return _ClientRuleSetDefinition(
      tag: tag,
      path: path,
    );
  }
}
