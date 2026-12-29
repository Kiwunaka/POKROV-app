import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind, SemanticsAction, SemanticsActionEvent;

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pokrov_app_shell/app_shell.dart' hide TransportCandidate;
import 'package:pokrov_app_ui/pokrov_app_ui.dart' as ui;
import 'package:pokrov_app_shell/routing_catalog_contract.dart';
import 'package:pokrov_app_shell/routing_catalog_policy.dart';
import 'package:pokrov_app_shell/smart_access_profile.dart';
import 'package:pokrov_app_shell/src/features/rules/routing_catalog_store.dart';
import 'package:pokrov_app_shell/src/features/rules/smart_access_policy_store.dart';
import 'package:pokrov_app_shell/src/shell/managed_profile_cache.dart';
import 'package:pokrov_app_shell/src/shell/runtime_connectivity_report.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_diagnostics_collectors/diagnostics_collectors.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart' show ObservabilityPrivacyClass, PortalFailureReason;
import 'package:pokrov_observability_runtime/observability_runtime.dart'
    show OperationalAttributePolicy, OperationalBreadcrumb, OperationalFailureMapper;
import 'package:pokrov_runtime_engine/runtime_engine.dart';
import 'package:pokrov_support_bundle/support_bundle.dart' show PreparedSupportBundle;

Future<void> _deleteTestDirectory(Directory directory) async {
  // Synchronous disposal can leave bootstrap reads or atomic-file cleanup settling.
  for (var attempt = 0;; attempt++) {
    try {
      await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (Platform.isWindows && code == 2 && !await directory.exists()) return;
      if (!Platform.isWindows || !const {2, 32, 145}.contains(code) || attempt == 24) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

final _candidates = List.generate(4, (index) => TransportCandidate(
  candidateRef: 'de:profile_$index', profileRef: 'profile_$index', nodeCode: 'de',
  countryCode: 'DE', protocol: 'vless', transport: 'tcp', protection: 'reality',
  priority: index, network: 'tcp', flow: '', minimumClientRelease: '1.2.0',
  minimumCoreRelease: null, platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {},
));

class _Bootstrapper implements ManagedProfileBootstrapper, AppFirstNodePreferenceService {
  _Bootstrapper({this.warpEnabled = false, this.catalog = false, this.bundle = false});
  final bool catalog;
  final bool bundle;
  Set<String>? bundledCandidateRefs;
  List<TransportCandidate> candidates = _candidates;
  Duration exactProfileDelay = Duration.zero;
  Object? exactProfileFailure;
  String? rebootingCountry;
  String? rebootingNode;
  String accessNetworkAsn = '';
  String? materialConfigPayload;
  List<Map<String, dynamic>> youtubeBoost = const [];
  FreeProfileAccess? profileAccess;
  final cancelledExactProfiles = <String>[];
  SmartConnectProfile? smartConnect;
  final nodePreferences = <SmartConnectProfile>[];
  final resolutions = <({String selected, bool select, bool cache})>[];
  final requestedCountries = <String>[];
  final bool warpEnabled;
  Completer<void>? gate;
  Object? failure;
  StackTrace? failureStack;
  String? lastCoreRelease;
  bool lastAutoProbe = false;
  void Function(bool)? signalAccessWait;
  Set<RuntimeTransportFeature> lastRuntimeFeatures = const {};
  Duration? lastProfileTimeout;
  final profileTimeouts = <Duration?>[];
  final entered = Completer<void>();
  bool cancelled = false;

  @override
  Future<SmartConnectPreferenceResult> setPreferredSmartConnectNode({
    required HostPlatform hostPlatform, required SmartConnectProfile smartConnect, required String nodeCode,
  }) async {
    nodePreferences.add(smartConnect);
    return SmartConnectPreferenceResult(preferredNodeCode: nodeCode, acceptedSamples: 0);
  }

  @override
  Future<ManagedProfilePayload> resolveManagedProfile({
    required HostPlatform hostPlatform,
    required RouteMode routeMode,
    List<String> selectedApps = const [],
    String preferredNodeCode = '',
    String preferredVariantId = 'direct',
    String preferredCountryCode = '',
    String preferredCandidateRef = '',
    Set<String> excludedNodeCodes = const {},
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
  }) async {
    lastCoreRelease = coreRelease;
    lastAutoProbe = autoProbe;
    signalAccessWait = onAccessWaiting;
    lastRuntimeFeatures = runtimeFeatures;
    lastProfileTimeout = timeout;
    profileTimeouts.add(timeout);
    requestedCountries.add(preferredCountryCode);
    if (rebootingCountry == preferredCountryCode ||
        rebootingNode == (selectedCandidateRef.isEmpty ? preferredNodeCode : selectedCandidateRef.split(':').first)) {
      throw const BootstrapFailure('Scheduled reboot', code: 'country_exit_reboot',
          statusCode: 409, operation: 'GET /api/client/profile/managed');
    }
    resolutions.add((selected: selectedCandidateRef, select: selectCandidate, cache: cacheResult));
    if (!entered.isCompleted) entered.complete();
    unawaited(cancelled?.then((_) => this.cancelled = true));
    await gate?.future;
    if (selectedCandidateRef.isNotEmpty && exactProfileDelay > Duration.zero) {
      var stopped = false;
      unawaited(cancelled?.then((_) => stopped = true));
      final pending = Future<void>.delayed(exactProfileDelay);
      await (timeout == null ? pending : pending.timeout(timeout));
      if (stopped) cancelledExactProfiles.add(selectedCandidateRef);
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack ?? StackTrace.current);
    if (selectedCandidateRef.isNotEmpty && exactProfileFailure != null) throw exactProfileFailure!;
    final nodeCode = preferredNodeCode.isEmpty ? candidates.first.nodeCode : preferredNodeCode;
    final selected = candidates.firstWhere((candidate) => candidate.candidateRef ==
        (selectedCandidateRef.isEmpty ? candidates.first.candidateRef : selectedCandidateRef));
    ManagedProfilePayload material(TransportCandidate candidate) => ManagedProfilePayload(
      accessNetworkAsn: accessNetworkAsn,
      youtubeBoostOutbounds: youtubeBoost,
      freeProfileAccess: profileAccess,
      profileName: catalog ? candidate.candidateRef : '$nodeCode:profile_0',
      transportCatalog: catalog ? TransportCandidateCatalog(revision: 'test',
          selectedCandidateRef: selected.candidateRef, candidates: candidates) : null,
      materialCandidateRef: bundle ? candidate.candidateRef : '',
      smartConnect: smartConnect,
      source: RuntimeProfileSource(revision: 'test', origin: RuntimeProfileSourceOrigin.managedManifest,
          protocol: candidate.protocol),
      resolvedNodeCode: nodeCode,
      configPayload: materialConfigPayload ??
          '{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[{"type":"socks","tag":"node","server":"127.0.0.1","server_port":1080},{"type":"selector","tag":"proxy","outbounds":["node"]},{"type":"direct","tag":"direct"}],"route":{"final":"proxy"}}',
      materializedForRuntime: true,
      routeMode: routeMode,
      warpPolicy: WarpRuntimePolicy.clientLocalDefault.copyWith(
          mode: candidate.warpMode == 'warp_direct' ? 'warp_direct' : 'warp_over_proxy',
          id: candidate.warpMode == 'warp_direct' ? 'warp-direct:test-install' : 'p1',
          userConsented: warpEnabled),
    );
    final payload = material(selected);
    return bundle ? payload.copyWith(candidateMaterials: {
      for (final candidate in candidates)
        if (bundledCandidateRefs?.contains(candidate.candidateRef) ?? true)
          candidate.candidateRef: material(candidate),
    }) : payload;
  }
}

class _ManifestBootstrapper extends _Bootstrapper implements AppFirstTransportManifestService {
  @override
  bool get transportManifestEnabled => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CachedBootstrapper extends _Bootstrapper implements CachedManagedProfileBootstrapper {
  String? lastSuccessfulNetworkKey;
  final provenNetworks = <(String?, String?)>[];
  @override
  Future<String?> successfulCandidateRef(ManagedProfileCacheInputs inputs,
      String networkSelectionKey) async {
    lastSuccessfulNetworkKey = networkSelectionKey;
    return null;
  }
  _CachedBootstrapper({bool warpEnabled = false, bool bundle = false})
      : super(catalog: true, warpEnabled: warpEnabled, bundle: bundle);
  bool cacheAvailable = true;
  bool alreadyProven = false;
  Future<ManagedProfilePayload?>? cacheLoadGate;
  Future<void>? cacheRefreshGate;
  Object? nextCacheRefreshFailure;
  final cacheRefreshEntered = Completer<void>();
  bool cacheRefreshCancelled = false;
  final refreshedCoreReleases = <String?>[];
  final refreshedInputs = <ManagedProfileCacheInputs>[];
  final refreshedFeatures = <Set<RuntimeTransportFeature>>[];
  TransportCandidateCatalog? cachedCatalog;
  String? invalidReserve;
  String? expiredReserve;
  TransportCandidateCatalog? refreshedCatalog;
  static final alternatives = [
    _candidates.first,
    for (final (index, protocol, protection) in [(1, 'awg', 'awg31'), (2, 'hysteria2', 'tls')])
      TransportCandidate(candidateRef: 'de:cached_$index', profileRef: 'cached_$index', nodeCode: 'de',
        countryCode: 'DE', protocol: protocol, transport: 'udp', protection: protection,
        priority: index, network: 'udp', flow: '', minimumClientRelease: '1.2.0',
        minimumCoreRelease: null, platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {}),
  ];

  @override
  Future<Map<String, ManagedProfilePayload>> loadCachedManagedCandidateProfiles(
    ManagedProfileCacheInputs inputs, {
    required Set<String> candidateRefs,
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) async {
    final profiles = <String, ManagedProfilePayload>{};
    for (final ref in candidateRefs) {
      final profile = await loadCachedManagedProfile(inputs, selectedCandidateRef: ref,
          runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);
      if (profile != null) profiles[ref] = ref == invalidReserve ? profile.copyWith(configPayload: '{}') : profile;
    }
    return profiles;
  }

  @override
  Future<ManagedProfilePayload?> loadCachedManagedProfile(ManagedProfileCacheInputs inputs, {
    bool preferProven = false, String selectedCandidateRef = '',
    Set<RuntimeTransportFeature>? runtimeFeatures, String? coreRelease,
  }) async {
    final pending = cacheLoadGate;
    if (pending != null) return pending;
    if (!cacheAvailable) return null;
    final cachedCandidates = cachedCatalog?.candidates ?? alternatives;
    final selected = cachedCandidates.firstWhere((candidate) =>
        candidate.candidateRef == (selectedCandidateRef.isEmpty ? cachedCatalog?.selectedCandidateRef ?? 'de:profile_0' : selectedCandidateRef));
    return ManagedProfilePayload(profileName: selected.candidateRef, cacheEntryId: selected.candidateRef,
      materialCandidateRef: selected.candidateRef,
      resumeProven: preferProven && alreadyProven,
      recoveryUntil: alreadyProven ? DateTime.now().toUtc().add(
          Duration(hours: selected.candidateRef == expiredReserve ? -1 : 1)) : null,
      freeProfileAccess: alreadyProven ? FreeProfileAccess.tryParse(access: {'access_state': 'paid_unlimited'}) : null,
      transportCatalog: cachedCatalog ?? TransportCandidateCatalog(revision: 'cached',
          selectedCandidateRef: selected.candidateRef, candidates: alternatives),
      source: RuntimeProfileSource(revision: 'cached', origin: RuntimeProfileSourceOrigin.managedManifest,
          protocol: selected.protocol),
      configPayload: materialConfigPayload ?? '{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[{"type":"socks","tag":"node","server":"127.0.0.1","server_port":1080},{"type":"selector","tag":"proxy","outbounds":["node"]},{"type":"direct","tag":"direct"}],"route":{"final":"proxy"}}',
      materializedForRuntime: true, routeMode: inputs.routeMode, resolvedNodeCode: selected.nodeCode);
  }
  @override
  Future<void> cacheResolvedManagedProfile(ManagedProfileCacheInputs inputs, ManagedProfilePayload payload,
      {Future<void>? cancelled, bool candidateOnly = false}) async {}
  @override
  Future<void> refreshCachedManagedProfile(ManagedProfileCacheInputs inputs, {
    Set<RuntimeTransportFeature> runtimeFeatures = const {}, String? coreRelease, Future<void>? cancelled,
    String selectedCandidateRef = '', bool alternativesOnly = false,
  }) async {
    refreshedCoreReleases.add(coreRelease);
    unawaited(cancelled?.then((_) => cacheRefreshCancelled = true));
    refreshedInputs.add(inputs);
    refreshedFeatures.add(runtimeFeatures);
    if (!cacheRefreshEntered.isCompleted) cacheRefreshEntered.complete();
    await cacheRefreshGate;
    final failure = nextCacheRefreshFailure;
    nextCacheRefreshFailure = null;
    if (failure != null) throw failure;
    if (refreshedCatalog != null) cachedCatalog = refreshedCatalog;
  }
  @override
  Future<void> markManagedProfileProven(ManagedProfileCacheInputs inputs, String entryId,
      {String? networkSelectionKey, String? offlineNetworkSelectionKey}) async {
    provenNetworks.add((networkSelectionKey, offlineNetworkSelectionKey));
  }
  @override
  Future<ManagedProfileOfflineState> classifyManagedProfileFailure(ManagedProfileCacheInputs inputs,
      {bool? networkAvailable, bool? captivePortal}) async => ManagedProfileOfflineState.apiUnavailable;
}

class _ContinuityBootstrapper extends _CachedBootstrapper implements ExitContinuityService {
  final requested = <(String, String)>[];
  final confirmed = Completer<void>();
  final reply = Completer<ExitReview?>();
  late ExitReview initial;
  ManagedProfileCacheInputs? temporary;
  final cached = <String>[];

  @override
  Future<ExitRecoveryGrant?> requestRecoveryGrant(ManagedProfileCacheInputs inputs,
      {required Set<RuntimeTransportFeature> features, required String? coreRelease,
      required String accessState, required bool Function() current}) async {
    return (access: RuntimeProfileGrant(capability: '', until: DateTime.now().toUtc().add(const Duration(hours: 1)),
        accessState: accessState, country: inputs.preferredCountryCode, node: inputs.preferredNodeCode,
        clientRelease: '', coreRelease: '', features: ''), review: (source, country, cancelled) async {
      requested.add((source, country));
      if (requested.length == 1) return initial;
      if (requested.length > 2) return null;
      confirmed.complete();
      return reply.future;
    });
  }

  @override
  Future<void> cacheResolvedManagedProfile(ManagedProfileCacheInputs inputs, ManagedProfilePayload payload,
      {Future<void>? cancelled, bool candidateOnly = false}) async {
    if (candidateOnly) cached.add(payload.materialCandidateRef);
    if (inputs.temporary) temporary = inputs;
  }
}

class _ControlledWarpBootstrapper extends _CachedBootstrapper implements AppFirstWarpActionService {
  _ControlledWarpBootstrapper() : super(warpEnabled: true) { cacheAvailable = false; }
  WarpControlStatus warpStatus = WarpControlStatus.fromPolicy(
      WarpRuntimePolicy.clientLocalDefault.withUserConsent(true));
  int warpStatusReads = 0;
  final statusReplies = <WarpControlStatus>[];
  final consentStarted = Completer<void>();
  Future<void>? consentGate;

  @override
  Future<WarpControlStatus> fetchWarpStatus({
    required HostPlatform hostPlatform,
    Future<void>? cancelled,
  }) async {
    warpStatusReads++;
    return statusReplies.isEmpty ? warpStatus : statusReplies.removeAt(0);
  }
  @override
  Future<WarpControlStatus> setWarpConsent({required HostPlatform hostPlatform, required bool enabled,
      String reasonCode = ''}) async {
    if (!consentStarted.isCompleted) consentStarted.complete();
    await consentGate;
    return warpStatus = warpStatus.copyWith(consented: enabled, state: enabled ? 'consented' : 'revoked');
  }
  @override
  Future<WarpControlStatus> requestWarpRotation({required HostPlatform hostPlatform,
      String reasonCode = 'user_requested'}) async => warpStatus;
  @override
  Future<WarpControlStatus> reportWarpRuntimeEvent({required HostPlatform hostPlatform,
      required String eventName, String state = '', String reasonCode = '', String message = '',
      Map<String, Object?> meta = const {}}) async => warpStatus;
}

class _StatsBootstrapper extends _Bootstrapper implements AppFirstExperienceService {
  _StatsBootstrapper({bool warpEnabled = false, bool bundle = false})
      : super(catalog: true, warpEnabled: warpEnabled, bundle: bundle);
  final reports = <Map<String, Object?>>[];
  final runtimeCalls = <Map<String, Object?>>[];
  bool failFirstRunningReport = false;
  bool failRunningDelivery = false;
  final failedProbeReportCandidates = <String>{};
  int failedRunningReports = 0;
  Completer<void>? runningReportGate;
  Completer<void>? failedReportGate;
  Completer<void>? appOpenedReportGate;
  final actualReports = <Map<String, Object?>>[];
  int reportSequence = 0;

  @override
  Future<bool> reportRuntimeStats({
    required HostPlatform hostPlatform, required String runtimePhase,
    required bool? connected, String errorCode = '', String failureKind = '',
    String? failureOperation,
    int? failureHttpStatus,
    PortalFailureReason? failureReason,
    String? failureRequestId,
    String selectedNodeCode = '', String routeMode = '', int? durationMs,
    int? attemptNumber, bool? retryable, String networkClass = '',
    String carrierMccMnc = '', String carrierName = '', String candidateTransport = '',
    String candidateRef = '', String candidateVariant = '',
    String accessNetworkAsn = '', List<Map<String, Object?>> candidateProbes = const [],
    RuntimeSnapshot? connectivitySnapshot,
    RuntimeEgressProbeObservation? egressProbeObservation,
    void Function(RuntimeStatsDeliveryReceipt)? onDeliveryReceipt,
  }) async {
    final sequence = ++reportSequence;
    runtimeCalls.add({'runtime_phase': runtimePhase, 'error_code': errorCode});
    actualReports.add({'runtime_phase': runtimePhase, 'duration_ms': durationMs,
      'attempt_number': attemptNumber, 'error_code': errorCode, 'retryable': retryable,
      'connected': connected, 'has_delivery_receipt': onDeliveryReceipt != null,
      'failure_kind': failureKind, 'connectivity': runtimeConnectivityReport(connectivitySnapshot),
      'failure_operation': failureOperation,
      'failure_http_status': failureHttpStatus,
      'failure_reason': failureReason?.wireValue,
      'failure_request_id': failureRequestId,
      'egress_probe': egressProbeObservation,
      'native_kind': connectivitySnapshot?.lastFailureKind,
      'candidate_ref': candidateRef, 'candidate_variant': candidateVariant,
      'selected_node_code': selectedNodeCode});
    if (runtimePhase == 'running') await runningReportGate?.future;
    if (runtimePhase == 'failed') await failedReportGate?.future;
    if (runtimePhase == 'app_opened') await appOpenedReportGate?.future;
    if (runtimePhase == 'running' && failFirstRunningReport) {
      failFirstRunningReport = false;
      failedRunningReports += 1;
      return false;
    }
    if (candidateProbes.isNotEmpty && failedProbeReportCandidates.contains(candidateRef)) {
      throw const BootstrapFailure('temporary stats failure', operationalCode: 'API-002');
    }
    if (candidateProbes.isNotEmpty) reports.add({
      'runtime_phase': runtimePhase,
      'attempt_number': attemptNumber,
      'connected': connected,
      'candidate_ref': candidateRef,
      'candidate_transport': candidateTransport,
      'candidate_probes': candidateProbes,
    });
    final deliveryAccepted = runtimePhase != 'running' || !failRunningDelivery;
    onDeliveryReceipt?.call(RuntimeStatsDeliveryReceipt(
      appVersion: pokrovClientVersion, buildNumber: pokrovClientBuildNumber,
      runtimePhase: runtimePhase, reportSequence: sequence,
      attemptNumber: attemptNumber, enqueued: deliveryAccepted, acknowledged: deliveryAccepted,
      httpStatus: deliveryAccepted ? 200 : null, capturedAt: DateTime.now().toUtc(),
    ));
    if (!deliveryAccepted) failedRunningReports++;
    return deliveryAccepted;
  }

  @override
  Future<void> completeAccountOnboarding({required HostPlatform hostPlatform}) async {}
}

class _CatalogFailureBootstrapper extends _StatsBootstrapper implements AppFirstRoutingCatalogService {
  Object? catalogFailure = const RoutingCatalogFailure('catalog_response_invalid');

  @override
  bool get routingCatalogEnabled => true;

  @override
  Future<void> discardRoutingCatalog() async {}

  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({
    required HostPlatform hostPlatform, bool cacheOnly = false, Future<void>? cancelled,
  }) async {
    if (catalogFailure != null) throw catalogFailure!;
    return null;
  }
}

class _PersistentCatalogBootstrapper extends _StatsBootstrapper
    implements AppFirstRoutingCatalogService, AppFirstSmartAccessService {
  _PersistentCatalogBootstrapper(this.routingCatalog, {this.recoveryUsesCache = false}) : super(bundle: true) {
    profileAccess = FreeProfileAccess.tryParse(access: {'access_state': 'paid_unlimited'});
    materialConfigPayload = '{"inbounds":[{"type":"tun","tag":"tun-in","auto_route":true,"strict_route":true}],"outbounds":[{"type":"socks","tag":"proxy","server":"127.0.0.1","server_port":1080},{"type":"direct","tag":"direct"}],"dns":{"servers":[{"type":"https","tag":"dns-remote","server":"1.1.1.1","detour":"proxy"},{"type":"local","tag":"dns-direct","detour":"direct"}],"final":"dns-remote"},"route":{"final":"proxy"}}';
  }
  final VerifiedRoutingCatalog routingCatalog;
  final bool recoveryUsesCache;
  int catalogReads = 0;
  int catalogDiscards = 0;
  @override
  Future<void> discardRoutingCatalog() async { catalogDiscards++; }
  Future<VerifiedSmartAccessControl> Function(String)? onControl;
  @override
  Future<VerifiedSmartAccessControl> fetchSmartAccessControl({
    required HostPlatform hostPlatform, required String profileDigest,
    required bool Function() operationIsCurrent, required Duration remainingBudget,
    required Future<void> cancelled,
  }) async {
    if (onControl == null) throw const BootstrapFailure('control unavailable');
    return onControl!(profileDigest);
  }
  @override
  bool get routingCatalogEnabled => true;
  @override
  bool get smartAccessControlAvailable => true;
  @override
  bool get smartAccessEnabled => false;
  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({required HostPlatform hostPlatform,
    bool cacheOnly = false, Future<void>? cancelled}) async {
    catalogReads++;
    return RoutingCatalogFetchResult(catalog: routingCatalog, usingCache: recoveryUsesCache && catalogReads > 1);
  }
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _QaProfileFailureBootstrapper extends AppFirstRuntimeBootstrapper {
  _QaProfileFailureBootstrapper(Directory directory)
      : super(supportDirectoryResolver: () async => directory,
          sessionSecretStore: MemoryAppFirstSessionSecretStore(),
          httpClientFactory: () => throw StateError('unexpected QA fixture HTTP')) {
    cached.failure = const BootstrapFailure('fixture profile request failed',
      operation: 'GET /api/client/profile/managed', operationalCode: 'API-002',
      apiFailureKind: 'request_socket', osErrorCode: 10013);
  }

  final cached = _CachedBootstrapper();
  int offlineCatalogReads = 0;

  @override
  bool get firstProviderQaConfigured => true;
  @override
  bool get routingCatalogEnabled => true;
  @override
  bool get transportManifestEnabled => false;

  @override
  Future<ManagedProfilePayload> resolveManagedProfile({
    required HostPlatform hostPlatform, required RouteMode routeMode,
    List<String> selectedApps = const [], String preferredNodeCode = '',
    String preferredVariantId = 'direct', String preferredCountryCode = '',
    String preferredCandidateRef = '', Set<String> excludedNodeCodes = const {},
    String tcpFallbackFromRevision = '', Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease, bool selectCandidate = true, bool autoProbe = false, String selectedCandidateRef = '',
    void Function(Map<String, int>)? onFirstConnect,
    void Function(bool)? onAccessWaiting,
    bool cacheResult = true, bool waitForVpnNode = false, bool whitelistPrefetch = false,
    bool includeCandidateReserves = false,
    Duration? timeout, Future<void>? cancelled,
  }) => cached.resolveManagedProfile(hostPlatform: hostPlatform, routeMode: routeMode,
      timeout: timeout, cancelled: cancelled);

  @override
  Future<ManagedProfilePayload?> loadCachedManagedProfile(ManagedProfileCacheInputs inputs, {
    bool preferProven = false, String selectedCandidateRef = '',
    Set<RuntimeTransportFeature>? runtimeFeatures, String? coreRelease,
  }) => cached.loadCachedManagedProfile(inputs, preferProven: preferProven,
      selectedCandidateRef: selectedCandidateRef, runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);

  @override
  Future<Map<String, ManagedProfilePayload>> loadCachedManagedCandidateProfiles(
    ManagedProfileCacheInputs inputs, {
    required Set<String> candidateRefs,
    Set<RuntimeTransportFeature>? runtimeFeatures,
    String? coreRelease,
  }) => cached.loadCachedManagedCandidateProfiles(inputs, candidateRefs: candidateRefs,
      runtimeFeatures: runtimeFeatures, coreRelease: coreRelease);

  @override
  Future<ManagedProfileOfflineState> classifyManagedProfileFailure(ManagedProfileCacheInputs inputs, {
    bool? networkAvailable, bool? captivePortal,
  }) async => ManagedProfileOfflineState.apiUnavailable;

  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({
    required HostPlatform hostPlatform, bool cacheOnly = false, Future<void>? cancelled,
  }) async {
    if (cacheOnly) offlineCatalogReads++;
    throw const RoutingCatalogFailure('catalog_cache_unavailable');
  }

  @override
  Future<bool> reportRuntimeStats({
    required HostPlatform hostPlatform, required String runtimePhase, required bool? connected,
    String errorCode = '', String failureKind = '', String? failureOperation,
    int? failureHttpStatus,
    PortalFailureReason? failureReason,
    String? failureRequestId,
    String selectedNodeCode = '', String routeMode = '', int? durationMs, int? attemptNumber,
    bool? retryable, String networkClass = '', String carrierMccMnc = '', String carrierName = '',
    String candidateTransport = '', String candidateRef = '', String candidateVariant = '',
    String accessNetworkAsn = '', List<Map<String, Object?>> candidateProbes = const [],
    RuntimeSnapshot? connectivitySnapshot, RuntimeEgressProbeObservation? egressProbeObservation,
    void Function(RuntimeStatsDeliveryReceipt)? onDeliveryReceipt,
  }) async => true;
}

class _SmartDnsBootstrapper extends _QaProfileFailureBootstrapper {
  _SmartDnsBootstrapper(Directory directory, this.catalog, this.providers, this.issueLease)
      : super(directory) {
    cached.cacheAvailable = false;
    cached.profileAccess = FreeProfileAccess.tryParse(access: {'access_state': 'paid_unlimited'});
    cached.materialConfigPayload = jsonEncode({
      'inbounds': [{'type': 'tun', 'tag': 'tun-in'}],
      'outbounds': [
        {'type': 'socks', 'tag': 'node', 'server': '127.0.0.1', 'server_port': 1080},
        {'type': 'selector', 'tag': 'proxy', 'outbounds': ['node']},
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {'final': 'proxy'},
      'dns': {'servers': [
        {'tag': 'dns-remote', 'address': 'tls://1.1.1.1', 'detour': 'proxy'},
        {'tag': 'dns-direct', 'address': 'local', 'detour': 'direct'},
      ], 'final': 'dns-remote'},
    });
  }
  final VerifiedRoutingCatalog catalog;
  final VerifiedSmartAccessProviderPolicy providers;
  final Future<VerifiedSmartAccessLease> Function(String) issueLease;
  Future<VerifiedSmartAccessProviderPolicy> Function()? loadProviders;
  int providerReads = 0;
  int leaseRequests = 0;

  @override
  Future<ClientLocationsCatalog> fetchLocationsCatalog({required HostPlatform hostPlatform, String query = ''}) async =>
      ClientLocationsCatalog.fromJson({'countries': []});

  @override
  Future<String?> notificationCacheOwner({required HostPlatform hostPlatform}) async => null;
  @override
  Future<ClientNotificationInbox> fetchClientNotifications({required HostPlatform hostPlatform,
      String after = ''}) async => ClientNotificationInbox.fromJson({});
  @override
  Future<AppFirstBonusSummary> fetchBonusSummary({required HostPlatform hostPlatform}) async =>
      throw const BootstrapFailure('synthetic bonus unavailable');
  @override
  Future<ClientAppsMetadata> fetchClientApps({required HostPlatform hostPlatform,
      required String currentVersion, String channel = 'stable'}) async =>
      throw const BootstrapFailure('synthetic metadata unavailable');
  @override
  Future<void> completeAccountOnboarding({required HostPlatform hostPlatform}) async {}
  @override
  Future<void> reportFirstSessionEvent({required HostPlatform hostPlatform,
      required String eventName, required String stage, required String result, String errorCode = '',
      bool? retryable}) async {}

  @override
  bool get firstProviderQaConfigured => false;
  @override
  bool get smartAccessEnabled => true;
  @override
  bool get smartAccessControlAvailable => true;
  @override
  Future<WarpControlStatus> fetchWarpStatus({required HostPlatform hostPlatform,
      Future<void>? cancelled}) async => WarpControlStatus.fromPolicy(WarpRuntimePolicy.clientLocalDefault);
  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({required HostPlatform hostPlatform,
      Duration? requestTimeout, Future<void>? cancelled}) async => ClientSubscriptionInfo.fromJson({
        'lane': 'paidUnlimited', 'access_state': 'paid_unlimited', 'smart_access_eligible': true,
      });
  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({required HostPlatform hostPlatform,
      bool cacheOnly = false, Future<void>? cancelled}) async =>
      RoutingCatalogFetchResult(catalog: catalog, usingCache: false);
  @override
  Future<VerifiedSmartAccessProviderPolicy> fetchSmartAccessProviders({required HostPlatform hostPlatform,
      required bool Function() operationIsCurrent, required Duration remainingBudget,
      required Future<void> cancelled}) async {
    providerReads++;
    return await loadProviders?.call() ?? providers;
  }
  @override
  Future<VerifiedSmartAccessLease> requestSmartAccessLease({required HostPlatform hostPlatform,
      required VerifiedRoutingCatalog catalog, required VerifiedSmartAccessProviderPolicy providerPolicy,
      required String capabilityId, required String profileSha256, required String origin,
      required String family, required String feature, String routeMode = 'selective',
      required bool Function() operationIsCurrent, required Duration remainingBudget,
      required Future<void> cancelled}) {
    leaseRequests++;
    return issueLease(profileSha256);
  }
}

Future<Map<String, Object?>> _signedSmartDns(Map<String, Object?> payload,
    String purpose, SimpleKeyPair key) async {
  Object? sorted(Object? value) {
    if (value is Map) return {for (final key in value.keys.cast<String>().toList()..sort()) key: sorted(value[key])};
    if (value is List) return value.map(sorted).toList();
    return value;
  }
  final body = jsonEncode(sorted(payload));
  final signature = await Ed25519().sign(utf8.encode('$purpose\n$body'), keyPair: key);
  return {'algorithm': 'Ed25519', 'key_id': 'fixture', 'payload': payload,
    'payload_sha256': await smartAccessProfileSha256(body),
    'signature_b64': base64UrlEncode(signature.bytes).replaceAll('=', '')};
}

String _smartDnsTime(DateTime time) => '${time.toUtc().toIso8601String().split('.').first}Z';

Future<({VerifiedRoutingCatalog catalog, VerifiedSmartAccessProviderPolicy providers,
    SmartAccessVerifier verifier, SimpleKeyPair key})> _smartDnsFixture({bool completeIpv4Scope = false,
      String? resolverBootstrapIp, String audience = 'lab'}) async {
  final now = DateTime.now().toUtc();
  final start = _smartDnsTime(now.subtract(const Duration(minutes: 1)));
  final end = _smartDnsTime(now.add(const Duration(hours: 1)));
  final key = await Ed25519().newKeyPair();
  final public = base64Encode((await key.extractPublicKey()).bytes);
  final verifier = SmartAccessVerifier(providerKeysById: {'fixture': public},
      leaseKeysById: {'fixture': public}, audience: audience);
  final digest = await smartAccessProfileSha256('synthetic SmartDNS fixture');
  const domains = [
    {'name': 'gemini.google.com', 'match': 'exact'},
    {'name': 'geminiweb-pa.clients6.google.com', 'match': 'exact'},
  ];
  final catalog = await RoutingCatalogVerifier(publicKeysById: {'fixture': public}, audience: audience).verify(
      await _signedSmartDns({
        'schema_version': 'pokrov-routing-catalog-v1', 'revision': 1, 'security_revision': 1,
        'audience': audience, 'issued_at': start, 'expires_at': end,
        'sources': [{'source_id': 'fixture', 'url': 'https://fixture.example.test/', 'revision': '1',
          'sha256': digest, 'license': 'test', 'retrieved_at': start, 'expires_at': end}],
        'evidence': [{'evidence_id': 'fixture', 'service_id': 'gemini', 'source_ids': ['fixture'],
          'sha256': digest, 'origin': 'current-origin', 'observed_at': start, 'expires_at': end}],
        'services': [{'service_id': 'gemini', 'display_name': 'Gemini', 'categories': ['ai'],
          'enabled': true, 'classification': 'geo_restricted', 'reason': 'Synthetic test',
          'evidence_status': 'verified', 'source_ids': ['fixture'], 'evidence_ids': ['fixture'],
          'platforms': ['windows'], 'access_states': ['paid_unlimited'],
          'route_intents': [
            {'mode': 'selective', 'action': 'approved_gateway'},
            {'mode': 'smart_safe', 'action': 'approved_gateway'},
          ],
          'android': [], 'windows': [], 'networks': [], 'external_gateway_policy': 'approved',
          'provider_capability_refs': ['gemini-old', 'gemini-complete'],
          'domains': [for (final domain in domains) {...domain, 'shared': false, 'role': 'web', 'source_ids': ['fixture']}]}],
      }, 'pokrov-routing-catalog-v1', key), now: now, minimumRevision: 0,
      minimumSecurityRevision: 1, currentPayloadSha256: null);
  final providers = await verifier.verifyProvider(await _signedSmartDns({
    'schema_version': 'pokrov-smart-access-providers-v1', 'revision': 1, 'security_revision': 1,
    'audience': audience, 'issued_at': start, 'expires_at': end,
    'permissions': [for (final id in ['old', 'complete']) {
      'permission_id': id, 'provider_id': id, 'revision': 1, 'status': 'approved', 'embedded_use_allowed': true,
      'review_ref': 'fixture', 'review_sha256': digest, 'issued_at': start, 'expires_at': end,
      'max_new_connections_per_minute': 1, 'max_concurrent_connections_per_lease': 1, 'relay_connect_policy': null}],
    'providers': [for (final id in ['old', 'complete']) {
      'provider_id': id, 'revision': 1, 'kind': id == 'old' ? 'owned' : 'external', 'enabled': true,
      'permission_id': id, 'resolver_url': 'https://dns.example.test/dns-query',
      if (resolverBootstrapIp != null) 'resolver_bootstrap_ip': resolverBootstrapIp,
      'relay_addresses': [id == 'old' ? '1.1.1.1' : '2606:4700:4700::1111'],
      'privacy_review_ref': 'fixture', 'privacy_review_sha256': digest}],
    'capabilities': [for (final id in ['old', 'complete']) {
      'capability_id': 'gemini-$id', 'provider_id': id, 'provider_revision': 1, 'service_id': 'gemini',
      'enabled': true, 'verification': 'verified', 'platform': 'windows', 'origin': 'current-origin',
      'family': id == 'old' ? 'ipv4' : 'ipv6', 'feature': 'web_request', 'transport': 'tls_tcp_443_visible_sni',
      'checks': {for (final name in ['resolver_transport', 'dns_answer', 'tls_certificate', 'feature_request']) name: 'PASS'},
      'domains': id == 'old' && !completeIpv4Scope ? [domains.first] : domains,
      'proof_ref': 'fixture', 'proof_sha256': digest, 'observed_at': start, 'expires_at': end}],
  }, 'pokrov-smart-access-providers-v1', key), now: now, minimumRevision: 0,
      minimumSecurityRevision: 1, currentPayloadSha256: null);
  return (catalog: catalog, providers: providers, verifier: verifier, key: key);
}

Future<VerifiedSmartAccessLease> _smartDnsLease({required VerifiedRoutingCatalog catalog,
    required VerifiedSmartAccessProviderPolicy providers, required SmartAccessVerifier verifier,
    required SimpleKeyPair key, required String profile, String? resolverBootstrapIpOverride}) async {
  final capability = (providers.payload['capabilities']! as List).cast<Map>()
      .singleWhere((row) => row['capability_id'] == 'gemini-old');
  final provider = (providers.payload['providers']! as List).cast<Map>()
      .singleWhere((row) => row['provider_id'] == 'old');
  final resolverBootstrapIp = resolverBootstrapIpOverride ?? provider['resolver_bootstrap_ip'];
  const nonce = '0123456789abcdef0123456789abcdef';
  final issued = DateTime.now().toUtc().subtract(const Duration(seconds: 1));
  final request = <String, Object?>{'request_nonce': nonce, 'profile_sha256': profile,
    'route_mode': 'selective', 'capability_id': 'gemini-old',
    'catalog_sha256': catalog.payloadSha256, 'provider_policy_sha256': providers.payloadSha256,
    for (final field in ['platform', 'origin', 'family', 'feature']) field: capability[field]};
  final envelope = await _signedSmartDns({
    'schema_version': 'pokrov-smart-access-grant-v1', 'request_nonce': nonce,
    'device_binding': await smartAccessProfileSha256(
      'pokrov-smart-access-device-v1\u0000$nonce\u0000synthetic-account\u0000synthetic-install'),
    'profile_sha256': profile, 'route_mode': 'selective',
    'lease': {'schema_version': 'pokrov-smart-access-lease-v1', 'lease_id': nonce, 'audience': providers.payload['audience'],
      'provider_id': 'old', 'provider_revision': 1, 'permission_id': 'old', 'permission_revision': 1,
      'capability_id': 'gemini-old', 'provider_policy_revision': 1, 'provider_security_revision': 1,
      'provider_policy_sha256': providers.payloadSha256, 'catalog_revision': 1, 'catalog_security_revision': 1,
      'catalog_sha256': catalog.payloadSha256,
      for (final field in ['service_id', 'platform', 'origin', 'family', 'feature', 'transport', 'domains']) field: capability[field],
      'issued_at': _smartDnsTime(issued),
      'new_flows_until': _smartDnsTime(issued.add(const Duration(minutes: 5))),
      'active_flows_until': _smartDnsTime(issued.add(const Duration(minutes: 10))),
      'resolver_url': 'https://dns.example.test/dns-query', 'relay_addresses': ['1.1.1.1'],
      if (resolverBootstrapIp != null) 'resolver_bootstrap_ip': resolverBootstrapIp,
      'max_new_connections_per_minute': 1, 'max_concurrent_connections': 1, 'relay_connect_policy': null},
  }, 'pokrov-smart-access-grant-v1', key);
  return verifier.verifyLease(envelope, request: request,
    accountId: 'synthetic-account', installId: 'synthetic-install', catalog: catalog,
    providerPolicy: providers, now: DateTime.now().toUtc());
}

class _StartupAccountBootstrapper extends _StatsBootstrapper implements AppFirstClientDataService {
  int subscriptionReads = 0;
  ClientSubscriptionInfo? subscription;
  BootstrapFailure? subscriptionFailure;
  Completer<ClientSubscriptionInfo>? subscriptionGate;
  Completer<ClientNotificationInbox>? notificationsGate;

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({required HostPlatform hostPlatform,
    Duration? requestTimeout, Future<void>? cancelled}) async {
    subscriptionReads++;
    if (subscriptionGate case final gate?) return gate.future;
    if (subscriptionFailure case final failure?) throw failure;
    return subscription ?? const ClientSubscriptionInfo(lane: 'trialPremium', accessState: 'trial_premium',
      expiresAt: '', daysLeft: 1, autoRenew: false, renewUrl: null,
      plans: [], trafficPolicy: {});
  }

  @override
  Future<ClientNotificationInbox> fetchClientNotifications({
    required HostPlatform hostPlatform,
    String after = '',
  }) async =>
      await notificationsGate?.future ??
      const ClientNotificationInbox(items: [], nextCursor: '', unreadCount: 0);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CheckoutAccount extends _StartupAccountBootstrapper implements CheckoutClient {
  CheckoutTicket? stored;
  String? selection;
  String? resumed;
  Future<String> Function()? readPending;
  int invoices = 0;
  bool granted = false;
  bool awaitingConnection = false;
  int approvals = 0;
  int annualViews = 0;
  final opened = <Uri>[];

  @override
  Future<CheckoutTicket?> pending() async => stored == null ? null : CheckoutTicket.fromJson(stored!.toJson());
  @override
  Future<void> save(CheckoutTicket ticket, {CheckoutQuote? quote}) async { stored = ticket; }
  @override
  Future<void> clear({bool purchased = false}) async { stored = null; }
  @override
  Future<void> select(String plan) async { selection = plan; }
  @override
  Future<String?> selected() async => selection;
  @override
  Future<String> resume({CheckoutTicket? ticket, String? ref}) async {
    resumed = ticket?.id;
    if (ticket == null && readPending != null) return readPending!();
    return ticket == null ? '' : 'fixture';
  }
  @override
  Future<CheckoutQuote> preview(String plan) async {
    final chosen = subscription!.plans.singleWhere((p) => p.id == plan);
    final added = chosen.days + chosen.loyaltyDays;
    final remaining = subscription!.daysLeft;
    return CheckoutQuote.fromJson({
      'valid': true, 'plan_code': plan, 'currency': 'RUB', 'offer_token': 'fixture',
      'device_limit': chosen.deviceLimit, 'final_price_rub': chosen.amount, 'loyalty_days': chosen.loyaltyDays,
      'added_days': added, 'remaining_days': remaining,
      'new_expires_at': DateTime.utc(2026, 12, 13, 13).add(Duration(days: added + remaining)).toIso8601String(),
    });
  }
  @override
  Future<CheckoutTicket> start({required String platform, ClientSubscriptionPlan? plan, String? keepDeviceId,
      bool request = false}) async => CheckoutTicket(
    id: (plan == null ? 'b' : 'a') * 32, code: '4321', amount: plan?.amount ?? 0, plan: plan?.id ?? '',
    url: Uri.https('pay.pokrov.space', '/checkout/', {
      'checkout_ticket': 'fixture', 'source': plan == null ? 'tv' : 'app', if (plan != null) 'plan': plan.id,
    }), expiresAt: DateTime.now().add(const Duration(minutes: 15)),
  );
  @override
  Future<void> notice(String action, String plan) async {}
  @override
  Future<void> recordRenewal(String event) async {}
  @override
  Future<List<CheckoutMethod>> methods(String plan) async => CheckoutMethod.available({
    'providers': [
      {'code': 'platega', 'supported_plan_codes': [plan], 'payment_methods': [
        {'code': 'sbp', 'available': true}, {'code': 'crypto', 'available': true, 'requires_email': true},
        {'code': 'foreign_card', 'available': false},
      ]},
      {'code': 'lavatop', 'supported_plan_codes': [plan], 'payment_methods': [
        {'code': 'sbp', 'available': true}, {'code': 'card', 'available': true},
      ]},
    ]
  }, plan);
  @override
  Future<({String token, Uri? cashier})> create(CheckoutTicket ticket, CheckoutQuote quote, CheckoutMethod method,
      String email, {String? retryToken}) async {
    expect(stored, same(ticket));
    expect([ticket.plan, ticket.amount, method.code, email], ['start_99', 100, 'sbp', '']);
    invoices++;
    return (token: 'fixture', cashier: Uri.https('cashier.example', '/test'));
  }
  @override
  Future<CheckoutOrder> status(String token, {String? action}) async => CheckoutOrder.fromJson({
    'state': 'paid', 'order_ref': 'PKR-123', 'amount': 100, 'plan_code': 'start_99',
    'access_status': granted ? 'active' : 'pending',
    if (granted && !awaitingConnection) 'access_until': '2027-01-19T13:00:00Z',
    'awaiting_first_connection': awaitingConnection,
    'next_poll_seconds': granted ? 0 : 6,
  });
  @override
  Future<String> renewalPlan(String code) async => '1_month';
  @override
  Future<void> approve(String code) async { approvals++; }
  @override
  Future<Map<String, dynamic>?> annualOffer() async => {
    'id': 'year', 'label': 'Экономия 20%', 'comparison': 'По сравнению с 12 платежами по 300 ₽',
  };
  @override
  Future<void> viewAnnualOffer(String id) async { annualViews++; }
}

class _RecoveringAccount extends _StartupAccountBootstrapper {
  int countryReads = 0;
  final initialCountries = Completer<ClientLocationsCatalog>();

  @override
  Future<ClientLocationsCatalog> fetchLocationsCatalog({required HostPlatform hostPlatform, String query = ''}) async {
    if (++countryReads == 1) return initialCountries.future;
    return ClientLocationsCatalog.fromJson({'countries': [
      {'country': 'Germany', 'code': 'DE', 'cities': [{'code': 'de', 'city': 'Berlin'}]},
    ]});
  }
}

class _SmartDnsAccountBootstrapper extends _StartupAccountBootstrapper
    implements AppFirstSmartAccessService {
  Future<VerifiedSmartAccessProviderPolicy> Function()? providerLoader;

  @override
  bool get smartAccessEnabled => true;

  @override
  Future<VerifiedSmartAccessProviderPolicy> fetchSmartAccessProviders({
    required HostPlatform hostPlatform, required bool Function() operationIsCurrent,
    required Duration remainingBudget, required Future<void> cancelled,
  }) => providerLoader!();
}

class _SwitchingAccountBootstrapper extends _StartupAccountBootstrapper
    implements AppFirstAccountActionService {
  final previousSubscription = Completer<ClientSubscriptionInfo>();
  final pairingStarted = Completer<void>();
  final pairingRelease = Completer<void>();
  bool switched = false;

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({required HostPlatform hostPlatform,
      Duration? requestTimeout, Future<void>? cancelled}) async {
    subscriptionReads++;
    if (!switched) return previousSubscription.future;
    return const ClientSubscriptionInfo(lane: 'trialPremium', accessState: 'trial_premium',
      expiresAt: '', daysLeft: 7, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
  }

  @override
  Future<DevicePairingClaimResult> claimDevicePairingCode({required HostPlatform hostPlatform,
      required String code}) async {
    pairingStarted.complete();
    await pairingRelease.future;
    switched = true;
    return const DevicePairingClaimResult(ok: true, accountId: 'account-B', installId: 'install-B');
  }
}

class _Runtime implements PokrovRuntimeEngine, RuntimeConnectCancellation, RuntimeConnectProgress, RuntimeCandidateProbing, RuntimeProtectedHandoff, RuntimeNetworkAvailability {
  _Runtime({this.heldOperation, this.hostPlatform = HostPlatform.android});
  final String? heldOperation;
  final udpResults = <String, bool>{};
  bool supportsCandidates = false;
  Iterable<RuntimeTransportFeature> candidateFeatures = RuntimeTransportFeature.values;
  bool supportsSlipstreamClient = true;
  bool coreInitializationPending = false;
  int routingCatalogWindowVersion = 0;
  int routingCatalogControlVersion = 0;
  int smartAccessLeaseVersion = 0;
  int smartAccessRuntimeControlVersion = 0;
  Duration probeDelay = Duration.zero;
  Duration probeDuration = Duration.zero;
  final probeTimeouts = <Duration>[];
  String? coreVersion;
  bool holdProbes = false;
  bool honorProbeDeadline = false;
  bool failProbeCancellation = false;
  bool failHandoff = false;
  bool failedHandoffKeepsRunning = false;
  bool omitUnverifiedEffectiveDigest = false;
  bool stagedReuseInvalidated = false;
  String? nativeHandoffFailureKind;
  final failedProbeProtocols = <String>{};
  final failedProbeProfiles = <String>{};
  final failedProbeCandidates = <String>{};
  final heldProbeCandidates = <String>{};
  final probedPayloads = <ManagedProfilePayload>[];
  final probedWarpModes = <String>[];
  final heldProbeProtocols = <String>{};
  final heldProbeProfiles = <String>{};
  Future<void>? alternateProbeGate;
  final probedProtocols = <String>[];
  final handoffProfiles = <String>[];
  final stagedPayloads = <ManagedProfilePayload>[];
  String? failedHandoffProfile;
  String? failedHandoffProtocol;
  bool declineNextHandoff = false;
  bool failFirstActivation = false;
  int guardFailures = 0;
  String activationFailureKind = 'core_egress_timeout';
  String periodicFailureKind = 'core_egress_probe_failed';
  RuntimeProfileSource? profileSource;
  String? profileDigest;
  DateTime? proofObservedAt;
  String? activeDisplayNodeCode;
  String? temporaryCountry;
  bool? transportProofPending;
  Object? connectFailure;
  Object? stageFailure;
  bool restoredHandoffGuard = false;
  String restoredGuardFailureKind = 'protected_handoff_failed';
  bool guardPeriodicEgressFailure = false;
  final probeRelease = Completer<void>();
  final probeStarted = Completer<void>();
  final alternateProbeStarted = Completer<void>();
  final handoffStarted = Completer<void>();
  Completer<void>? handoffRelease;
  final activeProbes = <String, Completer<void>>{};
  String? stagedProfile;
  int handoffCalls = 0;
  bool? networkAvailable = true;
  bool? captivePortal;
  Future<RuntimeNetworkStatusObservation> Function()? networkAvailabilityProbe;
  String candidateKey = 'network-a';
  String candidateContext = 'context-a';
  String candidateNetworkClass = 'wifi';
  String? lastStopReason;
  Completer<RuntimeCandidateNetwork>? nextNetworkRead;
  final networkReadEntered = Completer<void>();
  final probeContexts = <String>[];
  final probeStages = <String, String>{};
  final probeHTTP64KFailures = <String, String>{};
  final probeHTTP64KObservations = <String, Map<String, Object>>{};
  final probeErrors = <String, Map<String, Object>>{};
  final probeFailureKinds = <String, String>{};

  @override
  Future<RuntimeNetworkStatusObservation> readNetworkAvailability() async {
    final probe = networkAvailabilityProbe;
    if (probe != null) return probe();
    return RuntimeNetworkStatusObservation(
      networkAvailable: networkAvailable, captivePortal: captivePortal);
  }

  @override
  Future<RuntimeCandidateNetwork> readCandidateNetwork() async {
    final gate = nextNetworkRead;
    if (gate != null) {
      nextNetworkRead = null;
      if (!networkReadEntered.isCompleted) networkReadEntered.complete();
      return gate.future;
    }
    return RuntimeCandidateNetwork(selectionKey: candidateKey, contextRef: candidateContext,
        networkAvailable: networkAvailable, captivePortal: captivePortal, networkClass: candidateNetworkClass);
  }
  @override
  Future<RuntimeCandidateProbeResult> probeCandidate({required String probeId,
      required ManagedProfilePayload payload, required Duration timeout, required String expectedNetworkContext}) async {
    probeContexts.add(expectedNetworkContext);
    probeTimeouts.add(timeout);
    expectSync(value(phase).transportCapabilities, isNotNull);
    final protocol = payload.source?.protocol ?? 'vless';
    probedPayloads.add(payload);
    probedProtocols.add(protocol);
    probedWarpModes.add(payload.warpPolicy.canEnableRuntime ? payload.warpPolicy.mode : '');
    final cancelled = Completer<void>();
    activeProbes[probeId] = cancelled;
    if (!probeStarted.isCompleted) probeStarted.complete();
    if (protocol != 'vless' && !alternateProbeStarted.isCompleted) alternateProbeStarted.complete();
    if (probeDelay > Duration.zero) {
      await Future.any<void>([
        Future<void>.delayed(probeDelay), cancelled.future,
      ]);
    }
    if (holdProbes) {
      if (payload.profileName == 'de:profile_1') { await Future.any([probeRelease.future, cancelled.future]); }
      else { await cancelled.future; }
    }
    if (heldProbeProtocols.contains(protocol)) await cancelled.future;
    var nativeDeadlineExpired = false;
    if (heldProbeProfiles.contains(payload.profileName)) {
      await Future.any<void>([
        cancelled.future,
        if (honorProbeDeadline)
          Future<void>.delayed(timeout, () => nativeDeadlineExpired = true),
      ]);
    }
    if (heldProbeCandidates.contains(payload.materialCandidate?.candidateRef)) {
      await Future.any([probeRelease.future, cancelled.future]);
    }
    if (alternateProbeGate != null && protocol != 'vless') {
      await Future.any([alternateProbeGate!, cancelled.future]);
    }
    activeProbes.remove(probeId);
    final success = !cancelled.isCompleted && !nativeDeadlineExpired && !failedProbeProtocols.contains(protocol) &&
        !failedProbeCandidates.contains(payload.materialCandidate?.candidateRef) &&
        !failedProbeProfiles.contains(payload.profileName);
    return RuntimeCandidateProbeResult(success: success, udpAvailable: udpResults[payload.profileName],
        failureKind: success ? '' : probeFailureKinds[payload.profileName] ??
            (nativeDeadlineExpired ? 'timeout' : 'cancelled'),
        duration: probeDuration, probeStage: probeStages[payload.profileName],
        http64kFailure: probeHTTP64KFailures[payload.profileName],
        http64kObservation: probeHTTP64KObservations[payload.profileName], probeError: probeErrors[payload.profileName]);
  }
  @override
  Future<void> cancelCandidateProbe(String probeId) async {
    final pending = activeProbes[probeId];
    if (pending != null && !pending.isCompleted) {
      if (failProbeCancellation) {
        unawaited(Future<void>.delayed(const Duration(milliseconds: 10), pending.complete));
        throw StateError('candidate_cancel_channel_unavailable');
      }
      pending.complete();
    }
  }
  @override
  Future<RuntimeSnapshot> replaceManagedProfile(ManagedProfilePayload payload, {
    required bool Function() operationIsCurrent,
    Future<String> Function(String, RuntimeSnapshot)? persistRestrictions,
  }) async {
    calls.add('replace');
    if (declineNextHandoff) {
      declineNextHandoff = false;
      phase = RuntimePhase.configStaged;
      throw StateError('protected_handoff_unavailable');
    }
    stagedProfile = payload.profileName;
    stagedPayloads.add(payload);
    handoffProfiles.add(payload.profileName);
    handoffCalls++;
    _request = 'handoff-$handoffCalls';
    expectSync(activeProbes, isEmpty);
    if (!handoffStarted.isCompleted) handoffStarted.complete();
    await handoffRelease?.future;
    warpEgressFailure = failHandoff || failedHandoffProfile == payload.profileName ||
        (failedHandoffProtocol != null && failedHandoffProtocol == payload.source?.protocol) ||
        cancelled.contains(_request);
    if (!warpEgressFailure) restoredHandoffGuard = false;
    pendingFirstEgress = pendingHandoffEgress;
    phase = hostPlatform == HostPlatform.windows && warpEgressFailure && !failedHandoffKeepsRunning
        ? RuntimePhase.configStaged : RuntimePhase.running;
    return value(phase);
  }

  final HostPlatform hostPlatform;
  final operationEntered = Completer<void>();
  final releaseOperation = Completer<void>();
  final stopReadEntered = Completer<void>();
  Completer<void>? releaseStopRead;
  final calls = <String>[];
  final cancelled = <String>{};
  RuntimePhase phase = RuntimePhase.artifactReady;
  int connectCalls = 0;
  bool mutationPending = false;
  bool releaseConnectOnCancel = false;
  bool overlappingMutation = false;
  bool pendingFirstEgress = false;
  bool vpnPermissionPending = false;
  int? startAfterPermissionAgeMs;
  bool pendingHandoffEgress = false;
  bool resolveFirstEgressOnSnapshot = true;
  bool connectionPending = false;
  String statusMessage = '';
  bool warpEgressFailure = false;
  String? _request;

  RuntimeSnapshot value(RuntimePhase phase) => RuntimeSnapshot(
        hostPlatform: hostPlatform,
        lane: hostPlatform == HostPlatform.android
            ? RuntimeLane.mobileArtifact
            : RuntimeLane.windowsService,
        phase: phase,
        artifactDirectory: null,
        coreBinaryPath: null,
        helperBinaryPath: null,
         stagedConfigPath: phase.index >= RuntimePhase.configStaged.index && !stagedReuseInvalidated
            ? '/test/profile.json'
            : null,
        supportsLiveConnect: true,
        routingCatalogWindowVersion: routingCatalogWindowVersion,
        routingCatalogControlVersion: routingCatalogControlVersion,
        smartAccessLeaseVersion: smartAccessLeaseVersion,
        smartAccessRuntimeControlVersion: smartAccessRuntimeControlVersion,
        protectionRetained: restoredHandoffGuard || (guardPeriodicEgressFailure && warpEgressFailure),
        canInitialize: phase == RuntimePhase.artifactReady || coreInitializationPending,
        // The Windows bridge clears canConnect on a rejected command even
        // when the same staged profile remains available for another Start.
        canConnect: phase.index >= RuntimePhase.configStaged.index && !(guardFailures > 0 && restoredHandoffGuard),
        message: statusMessage,
        connectionPending: connectionPending || vpnPermissionPending,
        lastStopReason: lastStopReason,
        fetchedProfileSource: profileSource,
         stagedProfileSource: stagedReuseInvalidated ? null : profileSource,
        effectiveProfileSource: profileDigest != null && phase == RuntimePhase.running &&
             !stagedReuseInvalidated && !warpEgressFailure && !pendingFirstEgress ? profileSource : null,
         stagedProfileDigest: stagedProfile == null || stagedReuseInvalidated ? null : profileDigest,
        effectiveProfileDigest: phase == RuntimePhase.running &&
            (!omitUnverifiedEffectiveDigest || !warpEgressFailure && !pendingFirstEgress)
            ? profileDigest : null,
        profileIdentityOrigin: profileDigest == null ? null : hostPlatform == HostPlatform.android
            ? 'android_private_stage_request_sha256' : 'windows_service_stage_request_sha256',
        proofObservedAt: phase == RuntimePhase.running && !warpEgressFailure ? proofObservedAt : null,
        activeDisplayNodeCode: activeDisplayNodeCode,
        temporaryCountry: temporaryCountry,
        vpnPermissionPending: vpnPermissionPending,
        startAfterPermissionAgeMs: startAfterPermissionAgeMs,
        transportProofPending: transportProofPending,
        transportCapabilities: supportsCandidates && phase != RuntimePhase.artifactReady && !coreInitializationPending
            ? RuntimeTransportCapabilities.fromWire(jsonEncode({'schema': 1,
                'features': candidateFeatures.map((feature) => feature.wireName).toList()..sort()})) : null,
        slipstreamClientReady: supportsCandidates && supportsSlipstreamClient &&
            phase != RuntimePhase.artifactReady && !coreInitializationPending,
        coreVersion: phase == RuntimePhase.artifactReady || coreInitializationPending ? null : coreVersion,
        hostHealth: phase == RuntimePhase.running
            ? RuntimeHostHealth.healthy
            : RuntimeHostHealth.unknown,
        dnsState: phase == RuntimePhase.running
            ? RuntimeDiagnosticState.healthy
            : RuntimeDiagnosticState.unknown,
        uplinkState: phase == RuntimePhase.running
            ? RuntimeDiagnosticState.healthy
            : RuntimeDiagnosticState.unknown,
        dnsReady: phase == RuntimePhase.running,
        coreEgressValidated:
            phase == RuntimePhase.running && !pendingFirstEgress
                ? !warpEgressFailure
                : null,
        coreEgressValidationRequired: true,
        lastFailureKind: handoffCalls > 0 && warpEgressFailure && nativeHandoffFailureKind != null
            ? nativeHandoffFailureKind : failedHandoffProfile != null && warpEgressFailure && phase == RuntimePhase.configStaged
            ? 'core_egress_dns_failed' : failFirstActivation && connectCalls == 1 && phase == RuntimePhase.configStaged
            ? activationFailureKind : restoredHandoffGuard ? restoredGuardFailureKind : phase == RuntimePhase.running &&
                warpEgressFailure &&
                !pendingFirstEgress
            ? periodicFailureKind
            : null,
      );

  Future<RuntimeSnapshot> mutate(String name, RuntimePhase next) async {
    calls.add(name);
    if (mutationPending) overlappingMutation = true;
    mutationPending = true;
    if (name == heldOperation && !operationEntered.isCompleted) {
      operationEntered.complete();
      await releaseOperation.future;
    }
    mutationPending = false;
    phase = name == 'connect' && cancelled.contains(_request)
        ? RuntimePhase.configStaged
        : next;
    // The old native call can return its pre-cancellation success snapshot.
    return value(next);
  }

  @override
  Future<RuntimeSnapshot> snapshot() async {
    calls.add('snapshot');
    if (heldOperation == 'snapshot' && !operationEntered.isCompleted) {
      operationEntered.complete();
      await releaseOperation.future;
    }
    if (phase == RuntimePhase.running && resolveFirstEgressOnSnapshot) pendingFirstEgress = false;
    if (cancelled.isNotEmpty && releaseStopRead != null) {
      if (!stopReadEntered.isCompleted) stopReadEntered.complete();
      await releaseStopRead!.future;
    }
    return value(phase);
  }

  @override
  Future<RuntimeSnapshot> snapshotForConnectRequest(String requestId) {
    expect(requestId, _request);
    if (requestId.startsWith('handoff-')) throw StateError('connect_progress_superseded');
    return snapshot();
  }

  @override
  Future<RuntimeSnapshot> initialize() {
    coreInitializationPending = false;
    return mutate('initialize', RuntimePhase.initialized);
  }
  @override
  Future<RuntimeSnapshot> stageManagedProfile(ManagedProfilePayload payload) {
    expectSync(activeProbes, isEmpty, reason: 'all candidate workers must settle before the single TUN owner starts');
    stagedProfile = payload.profileName;
    stagedPayloads.add(payload);
    if (stageFailure != null) throw stageFailure!;
    return mutate('stage', RuntimePhase.configStaged);
  }
  @override
  Future<RuntimeSnapshot> invalidateManagedProfile() async {
    calls.add('invalidate');
    return value(phase);
  }
  @override
  Future<RuntimeSnapshot> connect() {
    _request = 'request-${++connectCalls}';
    if (connectFailure != null) return Future.error(connectFailure!);
    if (guardFailures > 0) {
      restoredHandoffGuard = connectCalls <= guardFailures;
      restoredGuardFailureKind = 'transition_guard_failed';
      if (restoredHandoffGuard) return mutate('connect', RuntimePhase.configStaged);
    }
    return mutate('connect', failFirstActivation && connectCalls == 1
        ? RuntimePhase.configStaged : RuntimePhase.running);
  }

  @override
  Future<RuntimeSnapshot> disconnect() =>
      mutate('disconnect', RuntimePhase.configStaged);
  @override
  Future<WarpApplyResult> applyWarp({required bool enabled}) async {
    if (heldOperation != 'warp')
      return const WarpApplyResult.notApplied(reason: 'not_used');
    calls.add('warp');
    mutationPending = true;
    operationEntered.complete();
    await releaseOperation.future;
    mutationPending = false;
    return const WarpApplyResult(
        applied: true, effectiveAt: 'next_connect', fallbackUsed: true);
  }

  RuntimeLiveStats traffic = const RuntimeLiveStats.unavailable();
  @override
  Future<RuntimeLiveStats> liveStats() async => traffic;
  @override
  Future<RuntimePushToken> pushToken() async =>
      const RuntimePushToken.unavailable();
  @override
  String? get activeConnectRequestId => _request;
  @override
  String? connectRequestForSnapshot(RuntimeSnapshot snapshot) => _request;
  @override
  Future<void> cancelConnectRequest(String requestId) async {
    calls.add('cancel:$requestId');
    cancelled.add(requestId);
    if (releaseConnectOnCancel && heldOperation == 'connect' && !releaseOperation.isCompleted) {
      releaseOperation.complete();
    }
  }
}

class _RecoveryRuntime extends _Runtime implements RuntimeRecoveryProfiles {
  _RecoveryRuntime({required super.hostPlatform});
  int? changeAfterReads;
  @override
  Future<RuntimeCandidateNetwork> readCandidateNetwork() {
    if (changeAfterReads == 0) candidateContext = 'new-network';
    if (changeAfterReads != null) changeAfterReads = changeAfterReads! - 1;
    return super.readCandidateNetwork();
  }
  final offered = Completer<List<ManagedProfilePayload>>();
  String? owner;
  @override
  Future<void> configureRecoveryProfiles(String digest, List<ManagedProfilePayload> profiles, DateTime? primaryUntil) async {
    owner = digest;
    if (!offered.isCompleted) offered.complete(profiles);
  }
}

class _SmartDnsRuntime extends _Runtime implements RuntimeSmartAccessControl {
  _SmartDnsRuntime() : super(hostPlatform: HostPlatform.windows) {
    routingCatalogWindowVersion = 1;
    routingCatalogControlVersion = 4;
    smartAccessLeaseVersion = 1;
  }

  @override
  Future<RuntimeSnapshot> stageSmartAccessProfile(ManagedProfilePayload payload, {
    required Future<String> Function(String, RuntimeSnapshot) persistRestrictions,
    required bool Function() operationIsCurrent,
  }) async {
    profileDigest = await smartAccessProfileSha256(payload.configPayload);
    return stageManagedProfile(payload);
  }

  @override
  Future<RuntimeSnapshot> replaceManagedProfile(ManagedProfilePayload payload, {
    required bool Function() operationIsCurrent,
    Future<String> Function(String, RuntimeSnapshot)? persistRestrictions,
  }) async {
    profileDigest = await smartAccessProfileSha256(payload.configPayload);
    return super.replaceManagedProfile(payload, operationIsCurrent: operationIsCurrent,
      persistRestrictions: persistRestrictions);
  }

  @override
  Future<bool> revokeSmartAccessLease({required String profileDigest,
    required String leaseId, required bool terminateActive}) async => true;
}

class _PersistentCatalogRuntime extends _Runtime implements RuntimeSmartAccessControl, RuntimeSmartAccessBackgroundControl {
  _PersistentCatalogRuntime({super.hostPlatform}) {
    routingCatalogWindowVersion = 1;
    routingCatalogControlVersion = 4;
    smartAccessLeaseVersion = 1;
    smartAccessRuntimeControlVersion = 1;
    supportsCandidates = true;
  }
  bool retainedWorker = true;
  bool workerStops = true;
  String? activeWorker;
  String? crashedCatalogDigest;
  bool catalogWithdrawn = false;
  String? attemptedProfileDigest;
  RuntimePhase stageNativePhase = RuntimePhase.configStaged;
  final acknowledgedDigests = <String>[];
  int get acknowledgements => acknowledgedDigests.length;
  PlatformException? leaseReadFailure;
  PlatformException? acknowledgementFailure;
  final failedAcknowledgement = Completer<void>();
  @override
  Future<RuntimeSnapshot> stageSmartAccessProfile(ManagedProfilePayload payload, {
    required Future<String> Function(String, RuntimeSnapshot) persistRestrictions,
    required bool Function() operationIsCurrent,
  }) async {
    attemptedProfileDigest = await smartAccessProfileSha256(payload.configPayload);
    profileDigest = await persistRestrictions(payload.configPayload, value(stageNativePhase));
    return stageManagedProfile(payload);
  }
  @override
  Future<RuntimeSnapshot> replaceManagedProfile(ManagedProfilePayload payload, {
    required bool Function() operationIsCurrent,
    Future<String> Function(String, RuntimeSnapshot)? persistRestrictions,
  }) async {
    if (persistRestrictions != null) {
      attemptedProfileDigest = await smartAccessProfileSha256(payload.configPayload);
      profileDigest = await persistRestrictions(payload.configPayload, value(phase));
    }
    return super.replaceManagedProfile(payload, operationIsCurrent: operationIsCurrent);
  }
  @override
  Future<String> readSmartAccessRestrictions() async {
    final entries = <Object>[
      if (acknowledgements == 0 || activeWorker != null) {
        'catalog_sha256': crashedCatalogDigest ?? 'c' * 64, 'catalog_withdrawn': catalogWithdrawn,
        'expires_at': _smartDnsTime(DateTime.now().toUtc().add(const Duration(hours: 1))),
        'generation': 'd' * 32, 'leases': <Object>[], 'live': retainedWorker || activeWorker != null,
        'pending': retainedWorker || activeWorker != null || crashedCatalogDigest != null,
        'policy_action': catalogWithdrawn ? 'terminate' : 'none',
        'profile_digest': activeWorker ?? 'e' * 64, 'scope_actions': <String, Object>{},
      },
    ];
    return jsonEncode({'schema': 1,
      'snapshot_sha256': await smartAccessProfileSha256(jsonEncode(entries)), 'entries': entries});
  }
  @override
  Future<RuntimeSnapshot> disconnect() async {
    final stopped = await super.disconnect();
    if (workerStops) unawaited(Future<void>.delayed(const Duration(milliseconds: 200), () => retainedWorker = false));
    return stopped;
  }
  @override
  Future<bool> acknowledgeSmartAccessRestrictions(String snapshotSha256) async {
    expect(retainedWorker, isFalse, reason: 'the running worker must settle before its final receipt is acknowledged');
    acknowledgedDigests.add(snapshotSha256);
    if (acknowledgementFailure case final error?) {
      acknowledgementFailure = null;
      failedAcknowledgement.complete();
      throw error;
    }
    return true;
  }
  @override
  Future<RuntimeSmartAccessLeaseState> readSmartAccessLeases(String profileDigest) async {
    if (leaseReadFailure case final error?) {
      leaseReadFailure = null;
      failedAcknowledgement.complete();
      throw error;
    }
    return RuntimeSmartAccessLeaseState(profileDigest: profileDigest, leaseIds: {}, selections: {});
  }
  @override
  Future<bool> revokeSmartAccessLease({required String profileDigest, required String leaseId,
    required bool terminateActive}) async => true;
  @override
  Future<bool> configureSmartAccessRuntimeControl({required String profileDigest, required String configJson}) async => true;
  @override
  Future<bool> configureSmartAccessRenewal({required String profileDigest, required String configJson}) async => true;
}

class _ExperienceStore implements PokrovClientExperienceStore {
  PokrovClientExperienceState saved = const PokrovClientExperienceState.empty();
  @override
  Future<PokrovClientExperienceState> read() async =>
      const PokrovClientExperienceState.empty();
  @override
  Future<void> write(PokrovClientExperienceState state) async { saved = state; }
}

class _FirstLaunchStore implements PokrovFirstLaunchStore {
  _FirstLaunchStore({this.completed = true});
  bool completed;
  @override
  Future<bool> isCompleted() async => completed;
  @override
  Future<void> markCompleted() async { completed = true; }
}

class _RewardsBootstrapper extends _StartupAccountBootstrapper
    implements AppFirstBonusActionService, AppFirstAccountActionService {
  final completed = Completer<void>();
  final targets = <String>[];
  bool claimed = false;
  int spins = 0;
  int months = 3;

  AppFirstBonusSummary get summary => AppFirstBonusSummary(
    referralCount: 0, referralCode: 'SWAZTEST', referralBonusDays: 10,
    channelBonusPremiumDays: 0, channelBonusClaimedAt: '',
    openingBonusPremiumDays: 0, openingBonusClaimed: false, channelUsername: '',
    tierKey: '', tierPercent: 0, paidReferrals: 0, nextTierKey: '', nextTierAt: null,
    rewardAccess: const AppFirstRewardAccess(eligible: true, state: 'paid', reason: '', message: ''),
    loyalty: ClientLoyalty.fromJson({
      'paid_months': months, 'awarded_days': 9, 'next_months': 6, 'next_days': 14,
      'levels': [
        {'months': 1, 'days': 2, 'credited_days': 2, 'awarded': true},
        {'months': 3, 'days': 7, 'credited_days': 7, 'awarded': true},
        {'months': 6, 'days': 14, 'credited_days': 0, 'awarded': false},
        {'months': 12, 'days': 30, 'credited_days': 0, 'awarded': false},
      ],
    }),
    wheelState: ClientBonusWheel.fromJson({
      'enabled': true, 'eligible': true, 'can_spin': !claimed, 'cooldown_hours': 336,
      'state': claimed ? 'cooldown' : 'ready', 'next_spin_at': claimed ? '2030-01-15T12:00:00Z' : null,
      'display_sectors': [
        {'key': 'days:1', 'kind': 'days', 'value': 1, 'chance_pct': 92.5},
        {'key': 'discount:5', 'kind': 'discount', 'value': 5, 'chance_pct': 7.5},
      ],
    }),
    historyItems: claimed ? const [AppFirstBonusHistoryItem(kind: 'wheel_spin', source: 'bonus_wheel',
      title: 'Приз рулетки', occurredAt: '', days: 1, discountPct: 0, codePreview: '')] : const [],
  );

  @override
  Future<AppFirstBonusSummary> fetchBonusSummary({required HostPlatform hostPlatform}) async => summary;

  @override
  Future<ClientDeviceList> fetchClientDevices({required HostPlatform hostPlatform}) async =>
      const ClientDeviceList(items: [], limit: 5);

  @override
  Future<AppFirstBonusRewardResult> spinBonusWheel({required HostPlatform hostPlatform}) async {
    spins++;
    await completed.future;
    claimed = true;
    return AppFirstBonusRewardResult(ok: true, rewardDays: 1, rewardKey: 'days:1',
      expiryAt: '2030-03-01T12:00:00Z', summary: summary);
  }

  @override
  Future<CabinetHandoff> createCabinetHandoff({required HostPlatform hostPlatform, String targetPath = '/'}) async {
    targets.add(targetPath);
    return CabinetHandoff(token: '', handoffUrl: Uri.https('example.invalid', '/cabinet'),
        expiresIn: const Duration(minutes: 1), targetPath: targetPath, scope: '');
  }
}

class _CatalogPickerBootstrapper extends _CachedBootstrapper implements
    AppFirstRoutingCatalogService, AppFirstClientDataService, AppFirstSmartAccessService {
  _CatalogPickerBootstrapper(this.result, {this.coldAccess = false});
  final RoutingCatalogFetchResult result;
  final bool coldAccess;
  int subscriptionReads = 0;
  int catalogReads = 0;
  ClientLocationsCatalog? locationsCatalog;
  Future<ClientLocationsCatalog>? locationsGate;
  @override
  Future<ClientLocationsCatalog> fetchLocationsCatalog({required HostPlatform hostPlatform, String query = ''}) async {
    final pending = locationsGate;
    return pending != null ? await pending : locationsCatalog ?? ClientLocationsCatalog.fromJson({'countries': []});
  }
  @override
  bool get routingCatalogEnabled => true;
  @override
  bool get smartAccessEnabled => false;
  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({required HostPlatform hostPlatform,
    Duration? requestTimeout, Future<void>? cancelled}) async {
    subscriptionReads++;
    return ClientSubscriptionInfo(lane: 'trial',
      accessState: coldAccess && subscriptionReads == 1 ? '' : 'trial_premium',
      expiresAt: '', daysLeft: 4, autoRenew: false, renewUrl: null,
      plans: const [], trafficPolicy: const {});
  }
  @override
  Future<RoutingCatalogFetchResult?> fetchRoutingCatalog({required HostPlatform hostPlatform,
    bool cacheOnly = false, Future<void>? cancelled}) async {
    catalogReads++;
    return result;
  }
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CatalogPickerExperience extends _ExperienceStore {
  _CatalogPickerExperience({this.preferences = const PokrovRoutingPreferences.defaults(), this.routeMode,
    this.interfaceMode = PokrovInterfaceMode.advanced});
  final PokrovRoutingPreferences preferences;
  final RouteMode? routeMode;
  final PokrovInterfaceMode interfaceMode;

  @override
  Future<PokrovClientExperienceState> read() async =>
      saved = const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: interfaceMode, routingPreferences: preferences,
        selectedAppIds: routeMode == RouteMode.selectedApps ? const ['msedge.exe'] : const [],
        firstRouteScopeConfirmed: routeMode != null, firstRouteScopeMode: routeMode);
}

Future<_CatalogPickerExperience> _openDnsSettings(WidgetTester tester, {
  PokrovRoutingPreferences preferences = const PokrovRoutingPreferences.defaults(),
  RouteMode? routeMode,
}) async {
  const channel = MethodChannel('space.pokrov/runtime_engine');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => {'phase': 'initialized',
    'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
  tester.view.physicalSize = const Size(1280, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  final store = _CatalogPickerExperience(preferences: preferences, routeMode: routeMode);
  await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
    appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
    bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
    clientExperienceStore: store, themeMode: ThemeMode.light,
    onThemeModeChanged: (_) {},
  )));
  await tester.pumpAndSettle();
  await _openRules(tester);
  await tester.pumpAndSettle();
  final advanced = find.byKey(const ValueKey('rules-advanced-toggle'));
  await tester.scrollUntilVisible(advanced, 400, scrollable: find.descendant(
    of: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'),
    matching: find.byType(Scrollable)).first);
  await tester.tap(advanced);
  await tester.pumpAndSettle();
  return store;
}

Future<RoutingCatalogFetchResult> _pickerCatalog() async {
  final now = DateTime.now().toUtc();
  final issued = '${now.subtract(const Duration(minutes: 1)).toIso8601String().split('.').first}Z';
  final expires = '${now.add(const Duration(hours: 1)).toIso8601String().split('.').first}Z';
  final payload = <String, Object?>{
    'audience': 'lab', 'evidence': <Object>[], 'expires_at': expires,
    'issued_at': issued, 'revision': 1, 'schema_version': 'pokrov-routing-catalog-v1',
    'security_revision': 1,
    'services': [{
      'access_states': ['trial_premium'], 'android': <Object>[], 'categories': ['test'],
      'classification': 'unknown', 'display_name': 'Fixture service', 'domains': <Object>[],
      'enabled': false, 'evidence_ids': <Object>[], 'evidence_status': 'source_only',
      'external_gateway_policy': 'forbidden', 'networks': <Object>[], 'platforms': ['windows'],
      'provider_capability_refs': <Object>[], 'reason': 'No route authority',
      'route_intents': <Object>[], 'service_id': 'test-service', 'source_ids': ['fixture'],
      'windows': <Object>[],
    }],
    'sources': [{
      'expires_at': expires, 'license': 'test', 'retrieved_at': issued,
      'revision': 'test', 'sha256': List.filled(32, '01').join(),
      'source_id': 'fixture', 'url': 'https://fixture.invalid/catalog',
    }],
  };
  final body = utf8.encode(jsonEncode(payload));
  final algorithm = Ed25519();
  final key = await algorithm.newKeyPair();
  final public = await key.extractPublicKey();
  final signature = await algorithm.sign(
      [...utf8.encode('pokrov-routing-catalog-v1\n'), ...body], keyPair: key);
  final digest = (await Sha256().hash(body)).bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final catalog = await RoutingCatalogVerifier(publicKeysById: {'fixture': base64Encode(public.bytes)},
      audience: 'lab').verify({
    'algorithm': 'Ed25519', 'key_id': 'fixture', 'payload': payload,
    'payload_sha256': digest, 'signature_b64': base64UrlEncode(signature.bytes).replaceAll('=', ''),
  }, now: now, minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
  RoutingCatalogPolicy.fromVerified(catalog);
  return RoutingCatalogFetchResult(catalog: catalog, usingCache: false);
}

Future<void> _openPicker(WidgetTester tester, _CatalogPickerBootstrapper bootstrapper,
    {bool holdNativeSnapshot = false}) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('space.pokrov/runtime_engine');
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, isNot(anyOf('runtimeEngine.stageManagedProfile', 'runtimeEngine.connect')));
    if (holdNativeSnapshot && bootstrapper.catalogReads > 0 && call.method == 'runtimeEngine.snapshot') {
      return Completer<Map<String, Object?>>().future;
    }
    return {'phase': 'initialized', 'coreVersion': '1.2.10',
      'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
      'routingCatalogWindowVersion': 1};
  });
  await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
    appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
    bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
    clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
    onThemeModeChanged: (_) {}, runtimeActionTimeout: const Duration(seconds: 2),
  )));
  await tester.pumpAndSettle();
  await _openRules(tester);
  await tester.pumpAndSettle();
  final action = find.text('Выбрать сервисы и режим');
  await tester.ensureVisible(action);
  await tester.tap(action);
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

ConnectionManager _manager(
  _Runtime runtime,
  ManagedProfileBootstrapper bootstrapper, {
  Future<PokrovWindowsTunnelAuthorization> Function()? authorizeWindows,
  _ExperienceStore? experienceStore,
  PokrovWifiProbe? currentWifiProbe,
  PokrovForegroundConnectPolicy? foregroundConnectPolicy,
  List<String>? notices,
  Future<bool> Function()? authorizeAndroid,
  PokrovClientObservability? observability,
  AccountSessionCoordinator? accountSessionCoordinator,
  FirstSessionCoordinator? firstSessionCoordinator,
  Future<CandidateRankerShadow>? candidateRankerShadow,
  Duration actionTimeout = const Duration(seconds: 18),
}) =>
    ConnectionManager(
      appContext: buildSeedAppContext(hostPlatform: runtime.hostPlatform),
      runtimeEngine: runtime,
      bootstrapper: bootstrapper,
      observability: observability,
      candidateRankerShadow: candidateRankerShadow,
      actionTimeout: actionTimeout,
      accountSessionCoordinator:
          accountSessionCoordinator ?? AccountSessionCoordinator(accountActions: null),
      firstSessionCoordinator:
          firstSessionCoordinator ?? FirstSessionCoordinator(store: _FirstLaunchStore()),
      clientExperienceStore: experienceStore ?? _ExperienceStore(),
      connectHintStore: const PokrovFileConnectHintStore(),
      currentWifiProbe: currentWifiProbe,
      foregroundConnectPolicy: foregroundConnectPolicy,
      authorizeAndroidConnect: authorizeAndroid ?? (() async => true),
      windowsTunnelAuthorizer: authorizeWindows,
      refreshSubscription: () async => true,
      onNotice: (text, _) => notices?.add(text),
    );

PokrovWifiNetworkStatus _foregroundWifi(_Runtime runtime, {String? name = 'Cafe',
    bool eligible = true, bool foreground = true, bool suppressed = false}) =>
  PokrovWifiNetworkStatus(connected: runtime.candidateNetworkClass == 'wifi', name: name,
    permissionRequired: name == null, reason: null,
    foreground: foreground, autoConnectEligible: eligible, manualStopSuppressed: suppressed,
    networkContextRef: runtime.candidateContext, networkSelectionKey: runtime.candidateKey, manualStopEpoch: 0);

Future<void> _openTechnicalDiagnostics(WidgetTester tester) async {
  final screen = find.byType(ui.DiagnosticsScreen);
  expect(screen, findsOneWidget);
  final display = tester.widget<ui.DiagnosticsScreen>(screen);
  final raw = tester.widget<PokrovDiagnosticsScreen>(find.byType(PokrovDiagnosticsScreen)).initialReport.supportCode;
  expect(display.data.supportCode, contains('••••'));
  expect(display.data.supportCode, isNot(raw));
  expect(find.text(raw), findsNothing);
  final action = find.byKey(const ValueKey('diagnostics-technical-details'));
  await tester.ensureVisible(action);
  await tester.tap(action);
  await tester.pumpAndSettle();
  expect(find.text(raw), findsNothing);
}

void main() {
  for (final scenario in [
    (name: 'settles a stopped native worker before staging a proven candidate', liveTunnel: false, workerStops: true, crashMode: null),
    (name: 'keeps the live tunnel when its catalog worker is active', liveTunnel: true, workerStops: true, crashMode: null),
    (name: 'rejects stage when the stopped native worker cannot settle', liveTunnel: false, workerStops: false, crashMode: null),
    (name: 'reconnects the full tunnel after a catalog worker crash', liveTunnel: false, workerStops: true, crashMode: RouteMode.fullTunnel),
    (name: 'reconnects Russia Direct after a catalog worker crash', liveTunnel: false, workerStops: true, crashMode: RouteMode.allExceptRu),
  ]) {
    test('Android ${scenario.name}', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final originalStorage = FlutterSecureStoragePlatform.instance;
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
      addTearDown(() => FlutterSecureStoragePlatform.instance = originalStorage);
      final crashMode = scenario.crashMode;
      final fixture = await _smartDnsFixture(audience: 'production');
      final payload = jsonDecode(jsonEncode(fixture.catalog.payload)) as Map<String, Object?>;
      final service = (payload['services'] as List).single as Map;
      service['platforms'] = ['android'];
      service['classification'] = 'ordinary';
      service['route_intents'] = [{'mode': crashMode == RouteMode.fullTunnel ? 'full' : 'smart_safe', 'action': 'vpn'}];
      service['provider_capability_refs'] = <String>[];
      service['external_gateway_policy'] = 'forbidden';
      final catalog = await RoutingCatalogVerifier(publicKeysById: {
        'fixture': base64Encode((await fixture.key.extractPublicKey()).bytes)}, audience: 'production').verify(
        await _signedSmartDns(payload, 'pokrov-routing-catalog-v1', fixture.key), now: DateTime.now().toUtc(),
        minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
      final bootstrapper = _PersistentCatalogBootstrapper(catalog);
      if (crashMode == RouteMode.allExceptRu) {
        final base = jsonDecode(bootstrapper.materialConfigPayload!) as Map;
        (base['route'] as Map)['rules'] = [
          {'domain_suffix': ['.ru'], 'outbound': 'direct'},
        ];
        (base['dns'] as Map)['rules'] = [
          {'domain_suffix': ['.ru'], 'server': 'dns-direct'},
        ];
        bootstrapper.materialConfigPayload = jsonEncode(base);
      }
      final runtime = _PersistentCatalogRuntime()
        ..phase = RuntimePhase.configStaged..stagedProfile = 'old-profile'..profileDigest = 'e' * 64
        ..stageNativePhase = scenario.liveTunnel ? RuntimePhase.running : RuntimePhase.configStaged
        ..retainedWorker = crashMode == null
        ..crashedCatalogDigest = crashMode == null ? null : catalog.payloadSha256
        ..workerStops = scenario.workerStops;
      final store = _ExperienceStore();
      final manager = _manager(runtime, bootstrapper, experienceStore: store,
        actionTimeout: scenario.workerStops ? const Duration(seconds: 18) : const Duration(seconds: 1));
      addTearDown(manager.dispose);
      if (crashMode != null) manager.selectRouteMode(crashMode);
      await manager.connect();
      final succeeds = !scenario.liveTunnel && scenario.workerStops;
      expect(manager.status.phase, succeeds ? ConnectionPhase.connected : ConnectionPhase.actionRequired,
        reason: '${store.saved.protectionEvents.map((event) => event.detail).join('; ')} ${bootstrapper.actualReports}');
      expect(runtime.calls.where((call) => call == 'disconnect'), hasLength(scenario.liveTunnel || crashMode != null ? 0 : 1));
      expect(runtime.connectCalls, succeeds ? 1 : 0);
      expect(runtime.stagedPayloads, hasLength(succeeds ? 1 : 0));
      expect(runtime.acknowledgements, succeeds ? 1 : 0);
      if (succeeds && crashMode == null) {
        // A live catalogue monitor belongs to the running tunnel until handoff.
        runtime.activeWorker = runtime.profileDigest!;
        await manager.chooseCountry('DE');
        expect(runtime.handoffCalls, 1);
        expect(manager.presentation.isVerified, isTrue);
        expect(runtime.acknowledgements, 2);
        runtime.activeWorker = 'f' * 64;
        await manager.chooseAuto();
        expect(runtime.acknowledgements, 2);
        expect(runtime.handoffCalls, 1);
        expect(runtime.calls.where((call) => call == 'disconnect'), hasLength(1));
      }
      if (crashMode != null) {
        final staged = runtime.stagedPayloads.single;
        expect(staged.routeMode, crashMode);
        expect(staged.coreEgressProbeRequired, isTrue);
        expect(manager.presentation.isVerified, isTrue);
        final config = jsonDecode(staged.configPayload) as Map;
        expect((config['route'] as Map)['final'], 'proxy');
        expect((config['dns'] as Map)['final'], 'dns-remote');
        for (final (key, lane, direct) in [('route', 'outbound', 'direct'), ('dns', 'server', 'dns-direct')]) {
          final rules = ((config[key] as Map)['rules'] as List).cast<Map>();
          expect(rules.any((rule) => rule.containsKey('pokrov_catalog_window')), isFalse);
          expect(rules.any((rule) => rule['action'] == 'reject' &&
            (rule['domain'] as List?)?.contains('gemini.google.com') == true), isTrue);
          if (crashMode == RouteMode.allExceptRu) {
            expect(rules, contains(allOf(containsPair('domain_suffix', ['.ru']), containsPair(lane, direct))));
          }
        }
      }
    });
  }
  for (final (mode, decision) in [
    for (final state in ['current', 'catalog_disabled', 'unavailable', 'cached', 'withdrawn'])
      (RouteMode.fullTunnel, state),
    (RouteMode.allExceptRu, 'current'),
  ]) {
    test('Android ${mode.name} checks fresh video catalog after worker crash ($decision)', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final originalStorage = FlutterSecureStoragePlatform.instance;
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
      addTearDown(() => FlutterSecureStoragePlatform.instance = originalStorage);
      final fixture = await _smartDnsFixture(audience: 'production');
      final payload = jsonDecode(jsonEncode(fixture.catalog.payload)) as Map<String, Object?>;
      final service = (payload['services'] as List).single as Map<String, dynamic>;
      final evidence = (payload['evidence'] as List).single as Map<String, dynamic>;
      final smart = mode == RouteMode.allExceptRu;
      final hosts = {'youtube': 'www.youtube.com', 'discord': 'discord.com', if (smart) 'bank': 'bank.example.test'};
      payload['evidence'] = [for (final id in hosts.keys) {...evidence, 'service_id': id, 'evidence_id': id}];
      payload['services'] = [for (final entry in hosts.entries) {
        ...service, 'service_id': entry.key, 'display_name': entry.key, 'evidence_ids': [entry.key],
        'platforms': ['android'], 'classification': 'ordinary', 'provider_capability_refs': <String>[],
        'external_gateway_policy': 'forbidden',
        'route_intents': [if (smart && entry.key != 'bank')
            {'mode': 'full', 'action': 'vpn', 'local_dpi_control_host': entry.value},
          {'mode': smart ? 'smart_safe' : 'full',
          'action': entry.key == 'bank' ? 'direct' : 'vpn',
          if (entry.key != 'bank') 'local_dpi_control_host': entry.value}],
        'domains': [{'name': entry.value, 'match': 'exact', 'role': 'web', 'shared': false, 'source_ids': ['fixture']}],
      }];
      final catalog = await RoutingCatalogVerifier(publicKeysById: {
        'fixture': base64Encode((await fixture.key.extractPublicKey()).bytes)}, audience: 'production').verify(
        await _signedSmartDns(payload, 'pokrov-routing-catalog-v1', fixture.key), now: DateTime.now().toUtc(),
        minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
      final requests = <String>[];
      final cached = decision == 'cached';
      final withdrawn = decision == 'withdrawn';
      VerifiedSmartAccessControl? response;
      final bootstrapper = _PersistentCatalogBootstrapper(catalog, recoveryUsesCache: cached)..onControl = (digest) async {
        requests.add(digest);
        if (decision == 'unavailable') throw const BootstrapFailure('offline');
        final now = DateTime.now().toUtc();
        final nonce = 'b' * 32;
        final request = {'schema_version': 'pokrov-smart-access-control-request-v1',
          'request_nonce': nonce, 'profile_digest': digest, 'platform': 'android'};
        final verified = await fixture.verifier.verifyControl(await _signedSmartDns({
          ...request, 'schema_version': 'pokrov-smart-access-control-v1', 'audience': 'production',
          'device_binding': await smartAccessProfileSha256(
              'pokrov-smart-access-device-v1\u0000$nonce\u0000account\u0000install'),
          'action': decision == 'current' ? 'none' : 'terminate', 'reason': decision,
          'issued_at': _smartDnsTime(now), 'expires_at': _smartDnsTime(now.add(const Duration(seconds: 60))),
        }, 'pokrov-smart-access-control-v1', fixture.key),
          request: request, accountId: 'account', installId: 'install', now: now);
        response = verified;
        return verified;
      };
      final runtime = _PersistentCatalogRuntime()
        ..coreVersion = '1.2.29'
        ..phase = RuntimePhase.configStaged..stagedProfile = 'old-profile'..profileDigest = 'e' * 64
        ..retainedWorker = false..crashedCatalogDigest = catalog.payloadSha256..catalogWithdrawn = withdrawn;
      final allowed = decision == 'current';
      if (allowed) {
        bootstrapper.youtubeBoost = const [{'type': 'vless', 'server': 'boost.example.test', 'server_port': 443}];
        final base = jsonDecode(bootstrapper.materialConfigPayload!) as Map;
        base['outbounds'][0] = {'type': 'selector', 'tag': 'proxy', 'outbounds': ['exit'], 'default': 'exit'};
        (base['outbounds'] as List).add({'type': 'vless', 'tag': 'exit', 'server': 'exit.example.test', 'server_port': 1080});
        base['route']['rules'] = [{'port': 53, 'action': 'hijack-dns'}, {'action': 'sniff'}];
        bootstrapper.materialConfigPayload = jsonEncode(base);
        bootstrapper.candidates = [TransportCandidate(candidateRef: 'us:reality', profileRef: 'reality',
          nodeCode: 'us', countryCode: 'US', protocol: 'vless', transport: 'tcp', protection: 'reality',
          priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.2.0', minimumCoreRelease: null,
          platforms: {HostPlatform.android}, requiredFeatures: const {})];
      }
      final manager = _manager(runtime, bootstrapper);
      addTearDown(manager.dispose);
      manager.selectRouteMode(mode);
      if (allowed) await manager.chooseCountry('US');
      await manager.connect();
      expect(manager.presentation.isVerified, isTrue);
      expect(bootstrapper.catalogReads, withdrawn ? 1 : 2);
      expect(bootstrapper.catalogDiscards, decision == 'catalog_disabled' ? 1 : 0);
      expect(requests, cached || withdrawn ? isEmpty : [runtime.attemptedProfileDigest]);
      if (!cached && !withdrawn && decision != 'unavailable') expect(response?.reason, decision);
      expect(runtime.attemptedProfileDigest, isNot('e' * 64));
      void checkRoutes(ManagedProfilePayload staged) {
        final config = jsonDecode(staged.configPayload) as Map;
        expect((config['_meta'] as Map?)?['local_dpi'], isNull);
        if (ownedDnsConfigured) {
          final dns = config['dns'] as Map;
          final protected = (dns['servers'] as List).singleWhere((s) => s['tag'] == dns['final']);
          expect(protected['type'], 'tls');
          expect(protected['detour'], 'proxy');
          expect(protected['pokrov_quad9_fallback'], isTrue);
        }
        if (allowed) {
          expect((config['outbounds'] as List).last['outbounds'], ['pokrov-youtube-boost', 'exit']);
          expect(config['route']['final'], 'proxy');
          expect(config['route']['rules'][1]['action'], 'sniff');
        }
        for (final key in ['route', 'dns']) {
          final rules = (config[key]['rules'] as List).cast<Map>();
          for (final entry in hosts.entries) {
            if (entry.key == 'bank' && staged.routeMode == RouteMode.fullTunnel) continue;
            final index = rules.indexWhere((rule) => rule['pokrov_catalog_window']?['service_id'] == entry.key);
            final deny = rules.indexWhere((rule) => rule['action'] == 'reject' &&
                (rule['domain'] as List?)?.contains(entry.value) == true);
            expect(deny, isNonNegative);
            if (allowed && entry.key != 'bank') {
              expect(index, inInclusiveRange(0, deny - 1));
              expect(rules[index][key == 'route' ? 'outbound' : 'server'],
                  key == 'route' && entry.key == 'youtube' ? 'pokrov-youtube' : config[key]['final']);
            } else {
              expect(index, -1);
            }
          }
        }
      }
      checkRoutes(runtime.stagedPayloads.single);
      if (allowed) {
        expect(manager.materialCandidate?.nodeCode, 'us');
        if (smart) {
          runtime.activeWorker = runtime.profileDigest!;
          // The selected US route now needs its own material request.
          final initial = TransportCandidate(candidateRef: 'us:grpc', profileRef: 'grpc',
            nodeCode: 'us', countryCode: 'US', protocol: 'vless', transport: 'grpc', protection: 'tls',
            priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.2.0', minimumCoreRelease: null,
            platforms: {HostPlatform.android}, requiredFeatures: const {});
          bootstrapper.candidates = [initial, ...bootstrapper.candidates];
          bootstrapper.bundledCandidateRefs = {initial.candidateRef};
          runtime.failedProbeCandidates.add(initial.candidateRef);
          manager.stageRoute(RouteMode.fullTunnel);
          expect(await manager.applyPendingSettings(), isTrue);
          expect(runtime.stagedPayloads.last.routeMode, RouteMode.fullTunnel);
          expect(manager.materialCandidate?.nodeCode, 'us');
          expect(bootstrapper.requestedCountries.last, 'US');
          expect(bootstrapper.resolutions.last.selected, 'us:reality');
          bootstrapper.bundledCandidateRefs = null;
          checkRoutes(runtime.stagedPayloads.last);
        }
        runtime.activeWorker = runtime.profileDigest!;
        final beforeHandoff = runtime.acknowledgements;
        bootstrapper.candidates = [_candidates.first];
        bootstrapper.materialConfigPayload = bootstrapper.materialConfigPayload!.replaceFirst('1080', '1081');
        await manager.chooseCountry('DE');
        expect(runtime.calls, isNot(contains('disconnect')));
        expect(runtime.handoffCalls, smart ? 2 : 1);
        expect(manager.presentation.isVerified, isTrue);
        expect(manager.materialCandidate?.nodeCode, 'de');
        expect(runtime.acknowledgements, beforeHandoff + 2);
        expect(requests.skip(smart ? 1 : 0), [runtime.activeWorker, runtime.attemptedProfileDigest]);
        expect(requests.first, isNot(requests.last));
        checkRoutes(runtime.stagedPayloads.last);
      }
    });
  }
  test('Windows exit verifies service Stop even with stale UI and refuses a late running state', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows, heldOperation: 'snapshot')
      ..phase = RuntimePhase.running;
    final manager = _manager(runtime, _CachedBootstrapper());
    addTearDown(manager.dispose);
    final stopping = manager.disconnectForExit();
    await runtime.operationEntered.future.timeout(const Duration(seconds: 2));
    expect(runtime.calls, ['disconnect', 'snapshot']);
    runtime.phase = RuntimePhase.running;
    runtime.releaseOperation.complete();
    expect(await stopping, isFalse);
    expect(manager.headline, contains('Повтори'));
    expect(await manager.disconnectForExit(), isTrue);
    expect(runtime.calls, ['disconnect', 'snapshot', 'disconnect', 'snapshot']);
    expect(runtime.connectCalls, 0);
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
    test('${platform.name} keeps direct recovery past an invalid bridge and an expired direct route', () async {
      final runtime = _RecoveryRuntime(hostPlatform: platform)..supportsCandidates = true..profileDigest = 'a' * 64;
      TransportCandidate bridge(String id, int priority) => TransportCandidate(
          candidateRef: 'de:profile_0:bridge_$id', profileRef: 'profile_0', nodeCode: 'de',
          countryCode: 'DE', protocol: 'vless', transport: 'tcp', protection: 'reality',
          priority: priority, network: 'tcp', flow: '', minimumClientRelease: '1.2.0',
          minimumCoreRelease: null, platforms: {platform}, requiredFeatures: const {}, bridgeId: id);
      final primary = bridge('runode', 0);
      final backup = bridge('lampa', 1);
      final expired = _candidates[2];
      final direct = _candidates[3];
      final cache = _CachedBootstrapper()
        ..alreadyProven = true
        ..invalidReserve = backup.candidateRef
        ..expiredReserve = expired.candidateRef
        ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
            selectedCandidateRef: primary.candidateRef, candidates: [primary, backup, expired, direct]);
      final manager = _manager(runtime, cache,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
          preferredCountryCode: 'DE', firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
      await manager.connect();
      expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
      final profiles = await runtime.offered.future.timeout(const Duration(seconds: 2));
      expect(profiles.single.materialCandidateRef, direct.candidateRef);
      expect(runtime.stagedPayloads.single.materialCandidateRef, primary.candidateRef);
    });

    test('${platform.name} gives the service eligible cached routes without staging a second profile', () async {
      final runtime = _RecoveryRuntime(hostPlatform: platform)..supportsCandidates = true..profileDigest = 'a' * 64;
      final cache = _CachedBootstrapper()..alreadyProven = true;
      final manager = _manager(runtime, cache,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      final alternatives = _CachedBootstrapper.alternatives;
      final otherCountry = TransportCandidate(candidateRef: 'es:other', profileRef: 'other', nodeCode: 'es',
          countryCode: 'ES', protocol: 'vless', transport: 'tcp', protection: 'reality',
          priority: 1, network: 'tcp', flow: '', minimumClientRelease: '1.2.0',
          minimumCoreRelease: null, platforms: {platform}, requiredFeatures: const {});
      cache.cachedCatalog = TransportCandidateCatalog(revision: 'cached',
          selectedCandidateRef: alternatives.first.candidateRef, candidates: [...alternatives, otherCountry]);
      manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
          preferredCountryCode: 'DE', firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
      await manager.connect();
      expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
      final profiles = await runtime.offered.future.timeout(const Duration(seconds: 2));
      expect(runtime.owner, runtime.profileDigest);
      expect(profiles.map((row) => row.materialCandidate!.candidateRef), ['de:cached_1', 'de:cached_2']);
      expect(profiles.every((row) => row.routeMode == RouteMode.fullTunnel && row.lanScopeVersion == 1), isTrue);
      expect(runtime.stagedPayloads.single.materialCandidate!.candidateRef, alternatives.first.candidateRef);
      expect(manager.materialCandidate!.candidateRef, alternatives.first.candidateRef);
      expect(runtime.connectCalls, 1);
      expect(runtime.handoffCalls, 0);
    });
  }

  testWidgets('resumed Windows Start joins its cancelled writer before using a verified reserve', (tester) async {
    final runtime = _Runtime(heldOperation: 'connect', hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true
      ..releaseConnectOnCancel = true;
    final cache = _CachedBootstrapper()..alreadyProven = true;
    final manager = _manager(runtime, cache,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    try {
      final connecting = manager.connect();
      await tester.pump();
      expect(runtime.connectCalls, 1);
      expect(runtime.probedPayloads.single.profileName, 'de:cached_1');
      expect(manager.presentation.isVerified, isFalse);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(runtime.cancelled, isEmpty);
      expect(runtime.stagedPayloads, hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(runtime.cancelled, ['request-1']);
      expect(runtime.connectCalls, 2);
      await connecting;
      expect(runtime.overlappingMutation, isFalse);
      expect(runtime.stagedPayloads.last.profileName, 'de:cached_1');
      expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
    } finally {
      manager.dispose();
    }
  });

  testWidgets('resumed Android egress starts the reserve clock after system VPN permission', (tester) async {
    final runtime = _Runtime()..supportsCandidates = true..pendingFirstEgress = true
      ..resolveFirstEgressOnSnapshot = false..vpnPermissionPending = true;
    final manager = _manager(runtime, _CachedBootstrapper()..alreadyProven = true);
    try {
      final connecting = manager.connect();
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      expect(runtime.connectCalls, 1);
      expect(runtime.probeContexts, isEmpty);
      expect(runtime.cancelled, isEmpty);
      runtime..vpnPermissionPending = false..candidateKey = 'network-b'..candidateContext = 'context-b'
        ..startAfterPermissionAgeMs = 450;
      await tester.pump(const Duration(milliseconds: 4999));
      expect(runtime.probeContexts, ['context-b']);
      expect(runtime.handoffCalls, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(runtime.handoffCalls, 1);
      await connecting;
      expect(manager.presentation.isVerified, isTrue);
    } finally {
      manager.dispose();
    }
  });

  for (final scenario in ['early', 'late', 'tie', 'failure', 'network', 'cancel', 'revoked', 'changed']) {
    testWidgets('resumed Android egress and verified reserve - $scenario', (tester) async {
      final runtime = _Runtime()..supportsCandidates = true..pendingFirstEgress = true..resolveFirstEgressOnSnapshot = false;
      final release = Completer<void>();
      runtime.alternateProbeGate = release.future;
      final refresh = Completer<void>();
      final cache = _CachedBootstrapper()..alreadyProven = true;
      if (scenario == 'revoked') {
        cache..cacheRefreshGate = refresh.future
          ..nextCacheRefreshFailure = const BootstrapFailure('withdrawn', statusCode: 403, code: 'device_revoked');
      }
      final manager = _manager(runtime, cache);
      try {
        final connecting = manager.connect();
        await tester.pump();
        expect(runtime.connectCalls, 1);
        expect(runtime.probedPayloads.single.profileName, 'de:cached_1');
        expect(manager.presentation.isVerified, isFalse);
        if (scenario == 'cancel') {
          final cancelling = manager.cancel();
          await tester.pump(const Duration(milliseconds: 500));
          release.complete();
          await tester.pump(const Duration(seconds: 6));
          await cancelling;
          await connecting;
          expect(runtime.handoffCalls, 0);
          expect(runtime.activeProbes, isEmpty);
          expect(manager.presentation.isVerified, isFalse);
          return;
        }
        final late = scenario == 'late';
        await tester.pump(Duration(milliseconds: late ? 6500 : 2000));
        expect(runtime.handoffCalls, 0);
        expect(runtime.calls, isNot(contains('disconnect')));
        release.complete();
        await tester.pump();
        if (scenario == 'revoked' || scenario == 'changed') {
          if (scenario == 'revoked') {
            refresh.complete();
          } else {
            cache.materialConfigPayload = '{"outbounds":[]}';
          }
          await tester.pump(const Duration(seconds: 6));
          expect(runtime.handoffCalls, 0);
          expect(manager.presentation.isVerified, isFalse);
          if (scenario == 'revoked') {
            expect(runtime.calls, contains('disconnect'));
          } else {
            runtime.pendingFirstEgress = false;
            await tester.pump(const Duration(milliseconds: 450));
            expect(manager.presentation.isVerified, isTrue);
          }
          await connecting;
          return;
        }
        if (scenario == 'failure') {
          runtime..pendingFirstEgress = false..warpEgressFailure = true;
          await tester.pump(const Duration(milliseconds: 500));
        } else if (!late) {
          await tester.pump(const Duration(milliseconds: 2999));
          expect(runtime.handoffCalls, 0);
          if (scenario == 'tie') runtime.pendingFirstEgress = false;
          if (scenario == 'network') {
            runtime..candidateContext = 'context-b'..candidateKey = 'network-b';
            runtime.alternateProbeGate = runtime.probeRelease.future;
          }
          await tester.pump(const Duration(milliseconds: 1));
          if (scenario == 'network') {
            expect(runtime.probeContexts, ['context-a', 'context-b']);
            expect(runtime.handoffCalls, 0);
            runtime.probeRelease.complete();
            await tester.pump();
          }
        }
        expect(runtime.handoffCalls, scenario == 'tie' ? 0 : 1, reason: manager.headline);
        expect(runtime.connectCalls, 1);
        expect(runtime.calls, isNot(contains('disconnect')));
        expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
        await connecting;
        expect(cache.provenNetworks.last.$1, scenario == 'network' ? 'network-b' : 'network-a');
      } finally {
        manager.dispose();
      }
    });
  }

  testWidgets('aggregate Connect deadline cancels and joins a hung native phase and allows a fresh attempt', (tester) async {
    final runtime = _Runtime(heldOperation: 'connect', hostPlatform: HostPlatform.windows)
      ..releaseConnectOnCancel = true;
    final bootstrapper = _StatsBootstrapper();
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    try {
    final connecting = manager.connect();
    await runtime.operationEntered.future;
    expect(runtime.mutationPending, isTrue);
    await tester.pump(const Duration(minutes: 5));
    await connecting;
    expect(runtime.calls, contains('cancel:request-1'));
    expect(runtime.mutationPending, isFalse, reason: 'the aggregate deadline joins the owned native action');
    expect(runtime.overlappingMutation, isFalse);
    expect(manager.busy, isFalse);
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    final failure = bootstrapper.actualReports.singleWhere((report) => report['runtime_phase'] == 'failed');
    expect(failure['error_code'], 'CONN-008');
    expect(failure['failure_kind'], 'connect_deadline');
    expect(failure['failure_operation'], 'core_connect');
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.connectCalls, 2);
    expect(runtime.overlappingMutation, isFalse);
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed'), hasLength(1));
    } finally {
      manager.dispose();
    }
  });

  testWidgets('a late rejected account A subscription cannot deny account B during pairing', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var disconnects = 0;
    var invalidations = 0;
    var phase = 'running';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.disconnect') { disconnects++; phase = 'configStaged'; }
      if (call.method == 'runtimeEngine.invalidateManagedProfile') invalidations++;
      return {'phase': phase, 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final bootstrapper = _SwitchingAccountBootstrapper();
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    dynamic profile() => tester.widget(find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_ProfileSection'));
    profile().onOpenHandoff('redeem', 'ABCD-EFGH');
    await tester.pump();
    expect(bootstrapper.pairingStarted.isCompleted, isTrue);
    bootstrapper.previousSubscription.completeError(const BootstrapFailure(
      'Session A rejected', code: 'auth_session_expired', statusCode: 401, sessionRejected: true));
    await tester.pumpAndSettle();
    expect(profile().loginRecoveryRequired, isFalse);
    expect(disconnects, 0, reason: 'the old rejection cannot acquire a new runtime stop owner');
    bootstrapper.pairingRelease.complete();
    await tester.pumpAndSettle();
    expect(profile().loginRecoveryRequired, isFalse);
    expect((profile().subscriptionInfo as ClientSubscriptionInfo?)?.daysLeft, 7);
    expect(disconnects, 1, reason: 'account replacement explicitly stops the old TUN');
    expect(invalidations, 2, reason: 'tile/widget/always-on cannot reuse the old profile');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('a restored tunnel keeps its speed result on resume until the route changes', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var active = 'a' * 64;
    var tests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.checkServices') {
        expect(call.arguments['profileDigest'], active);
        return jsonEncode({'youtube': 200, 'telegram': 302, 'instagram': 403,
          'chatgpt': 0, 'gemini': 200, 'discord': 200, 'tiktok': 429});
      }
      if (call.method == 'runtimeEngine.connectionSpeedTest') {
        tests++;
        expect(call.arguments['profileDigest'], active);
        return jsonEncode({'latency_ms': 123, 'download_mbps': 27, 'upload_mbps': 16});
      }
      return {'phase': 'running', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
        'stagedProfileDigest': active, 'effectiveProfileDigest': active,
        'profileIdentityOrigin': 'android_private_stage_request_sha256',
        'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
        'dns_ready': true, 'core_egress_validated': true};
    });
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byKey(const ValueKey('toggle-session-stats')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final measure = find.byKey(const ValueKey('home-speed-test'));
    expect(measure, findsOneWidget);
    expect(tests, 0);
    await tester.ensureVisible(measure);
    await tester.tap(measure);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final result = find.text('123 мс');
    expect(result, findsOneWidget);
    Future<void> resume() async {
      (tester.state(find.byType(PokrovSeedShell)) as WidgetsBindingObserver)
          .didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }
    await resume();
    expect(result, findsOneWidget);
    final services = find.byKey(const ValueKey('check-services'));
    await tester.ensureVisible(services);
    await tester.tap(services);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Доступ закрыт'), findsOneWidget);
    expect(find.text('Нет ответа'), findsOneWidget);
    expect(find.text('Открывается'), findsNWidgets(3));
    active = 'b' * 64;
    await resume();
    expect(find.text('Подключение изменилось. Повтори проверку.'), findsOneWidget);
    expect(result, findsNothing);
    expect(tests, 1);
  });

  testWidgets('rejected session keeps the paid healthy tunnel and reusable native profile', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final mutations = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.disconnect' || call.method == 'runtimeEngine.invalidateManagedProfile') {
        mutations.add(call.method);
      }
      return {'phase': 'running', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
        'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
        'dns_ready': true, 'core_egress_validated': true};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    const paid = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
      expiresAt: '', daysLeft: 7, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
    final bootstrapper = _StartupAccountBootstrapper()..subscription = paid;
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    dynamic profile() => tester.widget(find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_ProfileSection'));
    expect(profile().subscriptionInfo, same(paid));
    bootstrapper.subscriptionFailure = BootstrapFailure(
      portalFailureUserMessage(PortalFailureReason.refreshExpired)!,
      code: 'refresh_expired', statusCode: 401, sessionRejected: true);
    (tester.state(find.byType(PokrovSeedShell)) as WidgetsBindingObserver)
        .didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(profile().loginRecoveryRequired, isTrue);
    expect(profile().subscriptionInfo, same(paid));
    expect(profile().connectionPresentation.isVerified, isTrue);
    expect(profile().runtimeHeadline, isNot(contains('Продли')));
    expect(mutations, isEmpty, reason: 'a dead API session does not revoke node-accepted paid access');
    expect(find.text('Нужно восстановить вход'), findsOneWidget);
    expect(find.textContaining('Срок входа истёк'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
    test('${platform.name} resumes after permission on the current network and honors background withdrawal', () async {
      final permission = Completer<bool>();
      final requested = Completer<void>();
      final refresh = Completer<void>();
      final bootstrapper = _CachedBootstrapper()
        ..alreadyProven = true
        ..cacheRefreshGate = refresh.future
        ..nextCacheRefreshFailure = const BootstrapFailure('withdrawn', statusCode: 403, code: 'device_revoked');
      final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true;
      final manager = _manager(runtime, bootstrapper,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
          authorizeAndroid: () {
            if (!requested.isCompleted) requested.complete();
            return permission.future;
          });
      addTearDown(manager.dispose);
      final connecting = manager.connect();
      await requested.future.timeout(const Duration(seconds: 2));
      expect(runtime.connectCalls, 0);
      expect(bootstrapper.cacheRefreshEntered.isCompleted, isFalse);
      runtime..candidateKey = 'network-b'..candidateContext = 'context-b';
      permission.complete(true);
      await connecting.timeout(const Duration(seconds: 2));
      expect(runtime.connectCalls, 1);
      expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
      expect(bootstrapper.provenNetworks.last.$1, 'network-b');
      await bootstrapper.cacheRefreshEntered.future.timeout(const Duration(seconds: 2));
      refresh.complete();
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (!runtime.calls.contains('disconnect') && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(runtime.calls.where((call) => call == 'disconnect'), hasLength(1));
      expect(manager.presentation.isVerified, isFalse);
    });
  }

  test('refresh and resume preserve an in-flight background cache refresh', () async {
    final gate = Completer<void>();
    final bootstrapper = _CachedBootstrapper()
      ..cacheRefreshGate = gate.future
      ..refreshedCatalog = TransportCandidateCatalog(revision: 'fresh-observation',
          selectedCandidateRef: _candidates.first.candidateRef, candidates: _candidates);
    final runtime = _Runtime()..phase = RuntimePhase.initialized..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    addTearDown(() { if (!gate.isCompleted) gate.complete(); });
    await manager.refresh();
    final refreshing = manager.refreshTransportCatalog(force: true);
    await bootstrapper.cacheRefreshEntered.future;
    await manager.resume();
    await manager.refresh();
    expect(bootstrapper.cacheRefreshCancelled, isFalse);
    gate.complete();
    expect(await refreshing, isTrue);
    expect(manager.transportCatalog?.revision, 'fresh-observation');
  });

  test('a hanging runtime snapshot is bounded by the existing action timeout', () async {
    final runtime = _Runtime(heldOperation: 'snapshot');
    final manager = _manager(runtime, _Bootstrapper(), actionTimeout: const Duration(milliseconds: 20));
    addTearDown(manager.dispose);
    final refresh = manager.refresh();
    await runtime.operationEntered.future;
    await expectLater(refresh, throwsA(isA<TimeoutException>()));
    expect(manager.busy, isFalse);
    runtime.releaseOperation.complete();
    await manager.refresh();
    expect(manager.snapshot?.phase, RuntimePhase.initialized);
  });

  test('explicit disconnect never connects a pending attempt that has already stopped', () async {
    final runtime = _Runtime()..phase = RuntimePhase.configStaged..connectionPending = true;
    final manager = _manager(runtime, _Bootstrapper());
    addTearDown(manager.dispose);
    await manager.refresh();
    expect(manager.snapshot?.connectionPending, isTrue);
    runtime.connectionPending = false;
    await manager.disconnect();
    expect(runtime.connectCalls, 0);
    expect(runtime.calls, contains('disconnect'));
    expect(manager.status.phase, ConnectionPhase.disconnected);
  });

  test('cancel bounds a hung native Connect without releasing its mutation owner', () async {
    final runtime = _Runtime(heldOperation: 'connect', hostPlatform: HostPlatform.windows);
    final manager = _manager(runtime, _Bootstrapper(),
      actionTimeout: const Duration(milliseconds: 20),
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    final connecting = manager.connect();
    await runtime.operationEntered.future;
    await manager.cancel().timeout(const Duration(seconds: 1));
    expect(manager.busy, isFalse);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(runtime.mutationPending, isTrue);
    await manager.connect().timeout(const Duration(seconds: 1));
    expect(runtime.connectCalls, 1, reason: 'a timed-out cleanup cannot authorize another native mutation');
    expect(runtime.overlappingMutation, isFalse);
    runtime.releaseOperation.complete();
    await connecting;
    await manager.disconnect();
    expect(runtime.calls, contains('disconnect'), reason: 'explicit Stop resolves the unconfirmed cancellation');
    expect(runtime.overlappingMutation, isFalse);
  });

  test('resume settles typed pending state regardless of localized message words', () async {
    final runtime = _Runtime()
      ..phase = RuntimePhase.configStaged
      ..connectionPending = true
      ..statusMessage = 'Ошибок нет, ожидается подключение.';
    final manager = _manager(runtime, _Bootstrapper());
    addTearDown(manager.dispose);
    await manager.refresh();
    final resume = manager.resume();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    runtime..phase = RuntimePhase.running..connectionPending = false;
    await resume;
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(runtime.connectCalls, 0);
  });

  test('account replacement stops the old TUN and invalidates its reusable native profile', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _Bootstrapper(catalog: true);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    final oldProfile = runtime.stagedPayloads.single.profileName;
    await manager.invalidateAccountSession();
    expect(runtime.calls.where((call) => call == 'invalidate'), hasLength(2));
    expect(runtime.calls, contains('disconnect'));
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
    expect(manager.transportCatalog, isNull);
    expect(manager.status.routes.profileDirty, isTrue);
    bootstrapper.candidates = [_candidates[1]];
    await manager.connect();
    expect(runtime.stagedPayloads.last.profileName, _candidates[1].candidateRef);
    expect(runtime.stagedPayloads.last.profileName, isNot(oldProfile));
    expect(runtime.connectCalls, 2);
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
    test('${platform.name} Auto refreshes the catalog when candidate material is gone', () async {
      final [unreachable, retired, replacement, ...] = _candidates;
      final bootstrapper = _Bootstrapper(catalog: true)
        ..candidates = [unreachable, retired]
        ..exactProfileFailure = const BootstrapFailure('Transport candidate unavailable',
            statusCode: 409, operation: 'GET /api/client/profile/managed?catalog_version=1',
            preparation: {'stage': 'managed_fetch', 'elapsed_ms': 10, 'http_status': 409});
      final runtime = _Runtime(hostPlatform: platform)
        ..supportsCandidates = true
        ..failedProbeProfiles.add(unreachable.candidateRef);
      final manager = _manager(runtime, bootstrapper,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);

      final connecting = manager.connect();
      await runtime.probeStarted.future.timeout(const Duration(seconds: 3));
      bootstrapper.candidates = [replacement];
      await connecting;

      expect(bootstrapper.resolutions.map((attempt) => attempt.selected),
          ['', retired.candidateRef, '']);
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.stagedPayloads.single.materialCandidate?.candidateRef, replacement.candidateRef);
    });
  }

  test('access denial received during protected recovery stops its retained TUN', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    runtime.failHandoff = true;
    runtime.handoffRelease = Completer<void>();
    final reconnecting = manager.reconnect();
    await runtime.handoffStarted.future;
    expect(manager.retainsProtection, isTrue);
    await manager.denyAccess();
    runtime.handoffRelease!.complete();
    await reconnecting;
    expect(runtime.calls, contains('disconnect'));
    expect(manager.retainsProtection, isFalse);
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
  test('${platform.name} recovers an unexpected clean native stop and preserves explicit Stop', () async {
    final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true),
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    runtime..phase = RuntimePhase.configStaged..lastStopReason = 'service_destroyed';
    await manager.refresh();
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((runtime.connectCalls < 2 || manager.busy) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(runtime.connectCalls, 2);
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(runtime.handoffCalls, 0, reason: 'a stopped native runtime needs stage/connect');
    runtime..phase = RuntimePhase.configStaged..lastStopReason = 'user_requested';
    await manager.refresh();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.connectCalls, 2);
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
  });
  }

  testWidgets('Diagnostics separates current native receipt from platform failure and clears prior attempt', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const boot = 'windows:0123456789abcdef0123456789abcdef';
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map? ?? {};
      if (call.method == 'runtimeEngine.clockSnapshot') {
        return {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1};
      }
      if (call.method == 'runtimeEngine.connectWithCoreIdentity') {
        throw PlatformException(code: 'core_identity_connect_failed', message: 'private-native-message',
          details: {'schema': 1, 'requestId': args['requestId'], 'operation': 'core_connect',
            'nativePhase': 'config_staged', 'failureKind': 'core_egress_probe_failed',
            'moduleMatches': true, 'profileMatches': true,
            'egressProbeObservation': {'stage': 'response', 'outcome': 'timeout',
              'error_domain': 'winhttp', 'error_code': 12002, 'elapsed_ms': 6000}});
      }
      if (call.method == 'runtimeEngine.cancelAndConfirmConnectStopped') {
        return {'schema': 1, 'requestId': args['requestId'], 'settled': true};
      }
      throw StateError('unexpected native receipt fixture call');
    });
    RuntimeBoundConnectFailure? nativeFailure;
    await tester.runAsync(() async {
      final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
      try {
        await (engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
          expectedCoreModuleSha256: 'a' * 64, expectedProfileDigest: 'b' * 64,
          expectedNetworkContextRef: 'network_0123456789abcdef0123456789abcdef',
          budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
            {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
          budget: const Duration(seconds: 18), onRequestCreated: (_) {});
      } on RuntimeBoundConnectFailure catch (failure) {
        nativeFailure = failure;
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
    expect(nativeFailure, isNotNull);
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..connectFailure = nativeFailure;
    final bootstrapper = _StatsBootstrapper();
    final manager = _manager(runtime, bootstrapper,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    try {
      await tester.runAsync(manager.connect);
      final terminal = bootstrapper.actualReports.singleWhere(
        (report) => report['runtime_phase'] == 'failed');
      expect(terminal['failure_operation'], 'core_connect');
      expect(terminal['failure_kind'], 'core_egress_probe_failed');
      expect(terminal['error_code'], 'EGRESS-001');
      expect(manager.headline, 'Не удалось подтвердить выход через VPN.');
      expect(terminal['egress_probe'], nativeFailure!.egressProbeObservation);
      expect(nativeFailure!.egressProbeObservation?.errorCode, 12002);
      expect(terminal.toString(), isNot(contains('private-native-message')));
      PokrovDiagnosticsReport report() => PokrovDiagnosticsPresenter.fromRuntime(
        hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
        snapshot: manager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
        appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
        encryptedDeliveryAvailable: false, connectionFailure: manager.connectionFailureDiagnostic,
      );
      expect(report().copyWith(checkedAtUtc: DateTime.now().toUtc()).connectionFailure?.nativeFailure?.cleanupConfirmed,
        isTrue);
      expect(report().egressProbeObservation, nativeFailure!.egressProbeObservation);
      await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
        initialReport: report(), onRefresh: () async => report(), onOpenProtection: () {}, onOpenSupport: () {},
      )));
      await tester.pump();
      await _openTechnicalDiagnostics(tester);
      final diagnosticsScroll = find.descendant(of: find.byKey(const ValueKey('diagnostics-scroll')),
        matching: find.byType(Scrollable)).first;
      await tester.scrollUntilVisible(find.byKey(const ValueKey('diagnostics-connect-failure')), 200,
        scrollable: diagnosticsScroll);
      expect(find.text('Источник отказа: подтверждённый ответ нативного сервиса'), findsOneWidget);
      expect(find.text('Нативное состояние: config_staged'), findsOneWidget);
      expect(find.text('Совпадение модуля: true; профиля: true'), findsOneWidget);
      expect(find.text('Очистка подтверждена: true'), findsOneWidget);
      for (final private in ['private-native-message', 'a' * 64, 'b' * 64, boot]) {
        expect(find.textContaining(private), findsNothing);
      }
      var clearedAtStart = false;
      manager.addListener(() {
        if (manager.status.phase == ConnectionPhase.preparing) {
          clearedAtStart = manager.connectionFailureDiagnostic == null;
        }
      });
      runtime.connectFailure = PlatformException(code: 'operation_cancelled', message: 'private-platform-message');
      await tester.runAsync(manager.connect);
      expect(bootstrapper.actualReports.lastWhere(
        (report) => report['runtime_phase'] == 'failed')['egress_probe'], isNull);
      expect(clearedAtStart, isTrue);
      expect(manager.connectionFailureDiagnostic?.nativeFailure, isNull);
      await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.byKey(const ValueKey('diagnostics-connect-failure')), 200,
        scrollable: diagnosticsScroll);
      expect(find.text('Источник отказа: PlatformException; нативное подтверждение не получено'), findsOneWidget);
      expect(find.textContaining('Нативное состояние:'), findsNothing);
      expect(find.textContaining('private-platform-message'), findsNothing);
    } finally {
      manager.dispose();
    }
  });

  test('observability keeps complete native flags unverified until the connection owner confirms', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-unverified-proof-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory);
    addTearDown(observability.flush);
    final runtime = _Runtime(hostPlatform: HostPlatform.android)
      ..phase = RuntimePhase.running..transportProofPending = true;
    await observability.runConnectionAction(() async {
      observability.observeConnection(ConnectionConnectedUnverified(
        stage: ConnectionStage.egress, snapshot: await runtime.snapshot()));
      expect(observability.connectionTimelineBreadcrumbs.any((entry) =>
        entry.name == 'app.connection.verified.finished' || entry.name == 'app.connection.attempt.finished' ||
        entry.name == 'app.connection.proof.observed'), isFalse);
      runtime.transportProofPending = false;
      observability.observeConnection(ConnectionConnectedVerified(snapshot: await runtime.snapshot()));
      expect(observability.connectionTimelineBreadcrumbs.where((entry) =>
        entry.name == 'app.connection.verified.finished'), hasLength(1));
      expect(observability.connectionTimelineBreadcrumbs.last.name, 'app.connection.attempt.finished');
      expect(observability.connectionTimelineBreadcrumbs.last.outcome.name, 'succeeded');
    }, beginsWithDisconnect: false);
  });

  testWidgets('Diagnostics opens after proof and completed connection with loaded shadow', (tester) async {
    final fixture = await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('pokrov-diagnostics-completed-');
      final observability = await PokrovClientObservability.start(
          hostPlatform: HostPlatform.windows, directoryResolver: () async => directory);
      final runtime = _Runtime(hostPlatform: HostPlatform.windows)
        ..phase = RuntimePhase.running
        ..coreVersion = '1.2.15'
        ..pendingFirstEgress = true;
      final pending = runtime.value(RuntimePhase.running);
      late List<OperationalBreadcrumb> pendingBreadcrumbs;
      late RuntimeSnapshot verified;
      await observability.runConnectionAction(() async {
        observability.observeConnection(ConnectionConnectedUnverified(
          stage: ConnectionStage.egress, snapshot: pending));
        pendingBreadcrumbs = observability.connectionTimelineBreadcrumbs;
        runtime.pendingFirstEgress = false;
        verified = runtime.value(RuntimePhase.running);
        observability.observeConnection(ConnectionConnectedVerified(snapshot: verified));
      }, beginsWithDisconnect: false);
      return (directory: directory, observability: observability, pending: pending,
          pendingBreadcrumbs: pendingBreadcrumbs, verified: verified,
          verifiedBreadcrumbs: observability.connectionTimelineBreadcrumbs);
    });
    addTearDown(() => _deleteTestDirectory(fixture!.directory));
    expect(fixture!.pendingBreadcrumbs.last.name, 'app.connection.proof.observed');
    expect(fixture.verifiedBreadcrumbs.last.name, 'app.connection.attempt.finished');
    final now = DateTime.utc(2026, 10, 30);
    PokrovDiagnosticsReport report(RuntimeSnapshot snapshot, List<OperationalBreadcrumb> breadcrumbs) =>
        PokrovDiagnosticsPresenter.fromRuntime(
          hostPlatform: HostPlatform.windows, routeMode: RouteMode.selectiveServices,
          snapshot: snapshot, statusLabel: 'connected', warpState: 'disabled', now: now,
          appVersion: '1.5.0', buildNumber: '4247', releaseChannel: 'private', candidateLabel: 'fixture',
          encryptedDeliveryAvailable: false, attemptedTransport: 'vless_reality',
          timelineBreadcrumbs: breadcrumbs, candidateRankerState: CandidateRankerDiagnosticState.ready,
        );
    String networkHash(PreparedSupportBundle bundle) => bundle.preview.files
        .singleWhere((file) => file.path == 'network/summary.json').sha256;
    String expectedNetworkHash(RuntimeSnapshot snapshot, String phase) => networkHash(
      preparePokrovClientSupportBundle(
        hostPlatform: HostPlatform.windows, routeMode: RouteMode.selectiveServices,
        snapshot: snapshot, warpState: 'disabled', now: now, appVersion: '1.5.0',
        buildNumber: '4247', releaseChannel: 'private', candidateLabel: 'fixture',
        connectionDiagnostic: {'core_version': '1.2.15', 'attempted_transport': 'vless_reality',
          'latest_attempt_phase': phase, 'dns_ready': true},
      ),
    );
    final verifiedReport = report(fixture.verified, fixture.verifiedBreadcrumbs);
    expect(networkHash(verifiedReport.preparedBundle), expectedNetworkHash(fixture.verified, 'verified'));
    final pendingReport = report(fixture.pending, fixture.pendingBreadcrumbs);
    expect(networkHash(pendingReport.preparedBundle), expectedNetworkHash(fixture.pending, 'egress'));
    await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: verifiedReport, onRefresh: () async => verifiedReport,
      onOpenProtection: () {}, onOpenSupport: () {},
    )));
    expect(find.byKey(const ValueKey('diagnostics-screen')), findsOneWidget);
    await _openTechnicalDiagnostics(tester);
    expect(find.text('Теневой ML: модель загружена, сравнение не подтверждено.'), findsOneWidget);
    await tester.runAsync(fixture.observability.flush);
  });

  test('pending QA preserves fresh profile deadline and primary failure instead of offline catalog fallback', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-qa-profile-failure-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.windows, directoryResolver: () async => directory);
    addTearDown(observability.flush);
    final bootstrapper = _QaProfileFailureBootstrapper(directory);
    const admission = '1234567890abcdef1234567890abcdef';
    final account = AccountSessionCoordinator(accountActions: null)
      ..updateSubscriptionInfo(ClientSubscriptionInfo.fromJson({
        'lane': 'paid', 'access_state': 'paid_unlimited',
        'first_provider_qa': {'admission_id': admission, 'state': 'pending'},
      }));
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..phase = RuntimePhase.initialized..coreVersion = '1.2.13';
    final experience = _ExperienceStore();
    final manager = ConnectionManager(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows), runtimeEngine: runtime,
      bootstrapper: bootstrapper, accountSessionCoordinator: account,
      firstSessionCoordinator: FirstSessionCoordinator(store: _FirstLaunchStore()),
      clientExperienceStore: experience, connectHintStore: const PokrovFileConnectHintStore(),
      actionTimeout: const Duration(seconds: 20),
      authorizeAndroidConnect: () async => true,
      windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
      refreshSubscription: () async => true,
      onNotice: (_, __) => throw StateError('private fixture message must stay hidden'), observability: observability,
    );
    addTearDown(manager.dispose);
    await manager.refresh();
    expect(manager.firstProviderQaAdmissionId, admission);
    await expectLater(manager.startFirstProviderQa(admission), throwsStateError);
    final terminal = observability.connectionTimelineBreadcrumbs.lastWhere(
      (entry) => entry.name == 'app.connection.attempt.finished');
    expect((terminal.errorCode, terminal.failureOperation, terminal.failureKind,
        bootstrapper.cached.lastProfileTimeout, bootstrapper.offlineCatalogReads),
      ('API-002', 'managed_profile', 'request_socket', const Duration(seconds: 20), 0));
    expect(runtime.stagedPayloads, isEmpty);
    final controlDiagnostic = await manager.readFirstProviderQaContext();
    expect(controlDiagnostic?['control_delivery'], 'failed');
    expect(controlDiagnostic?['control_reason'], 'start_exception');
    expect(controlDiagnostic?['start_error'], contains('StateError'));
    expect(controlDiagnostic?['start_error'], isNot(contains('private fixture')));
    expect(experience.saved.protectionEvents.first.kind, 'qa_start_failed');
    expect(experience.saved.protectionEvents.first.detail, controlDiagnostic?['start_error']);
    expect(() => controlDiagnostic!['untrusted'] = 'value', throwsUnsupportedError);
    await observability.flush();
  });

  testWidgets('Diagnostics shows current auth progress and allowlisted failure facts', (tester) async {
    final directory = await tester.runAsync(
      () => Directory.systemTemp.createTemp('pokrov-auth-diagnostic-'),
    );
    final observability = await tester.runAsync(() => PokrovClientObservability.start(
      hostPlatform: HostPlatform.windows, directoryResolver: () async => directory!,
    ));
    addTearDown(() => directory!.delete(recursive: true));
    PokrovDiagnosticsReport report() => PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: null, statusLabel: 'idle', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, authRequest: observability!.authRequestDiagnostic,
    );
    await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: report(), onRefresh: () async => report(),
      onOpenProtection: () {}, onOpenSupport: () {},
    )));
    await tester.pump();
    await _openTechnicalDiagnostics(tester);
    expect(find.text('Запрос доступа: не наблюдался в этом запуске.'), findsOneWidget);

    observability!.recordAuthRequestStarted();
    await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
    await tester.pumpAndSettle();
    expect(find.text('Запрос доступа: начат, завершение не наблюдалось.'), findsOneWidget);

    observability.recordAuthRequestFinished(errorCode: 'API-002', failure: const BootstrapFailure(
      'private exception fixture', operation: '/private-operation',
      apiFailureKind: 'request_socket', observedHttpStatus: 401, osErrorCode: 10060,
    ));
    expect(report().copyWith(checkedAtUtc: DateTime.now().toUtc()).authRequest?.httpStatus, 401);
    await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
    await tester.pumpAndSettle();
    expect(find.text('Запрос доступа: завершён с ошибкой. API-002 · request_socket · HTTP 401 · IO 10060'),
        findsOneWidget);
    expect(find.textContaining('private'), findsNothing);

    final rejected = PokrovAuthRequestDiagnostic.finished(errorCode: 'private unknown code',
      failure: const BootstrapFailure('private', apiFailureKind: 'private failure',
        observedHttpStatus: 999, osErrorCode: -1));
    expect((rejected.errorCode, rejected.apiFailureKind, rejected.httpStatus, rejected.osErrorCode),
        (null, null, null, null));

    observability.recordAuthRequestStarted();
    observability.recordAuthRequestFinished();
    await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
    await tester.pumpAndSettle();
    expect(find.text('Запрос доступа: завершён успешно.'), findsOneWidget);
    expect(find.textContaining('HTTP 401'), findsNothing);
    await tester.runAsync(observability.flush);
  });

  testWidgets('QA start exception retains closed context when diagnostics refresh fails', (tester) async {
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: null, statusLabel: 'idle', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false,
    );
    Map<String, Object?>? closedContext;
    var refreshes = 0;
    var refreshFails = false;
    Widget screen({required bool admitted}) => MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: report, onRefresh: () async {
        refreshes++;
        if (refreshFails) throw StateError('private refresh failure');
        return report;
      },
      onOpenProtection: () {}, onOpenSupport: () {},
      onStartFirstProviderQa: !admitted ? null : () async {
        refreshFails = true;
        closedContext = const {'control_reason': 'core_egress_timeout', 'start_error': 'qa_start: StateError'};
        throw StateError('private fixture message must stay hidden');
      },
      onReadFirstProviderQaContext: () async => closedContext,
    ));
    await tester.pumpWidget(screen(admitted: true));
    await tester.pump();
    await _openTechnicalDiagnostics(tester);
    final button = find.byKey(const ValueKey('diagnostics-first-provider-qa-start'));
    await tester.ensureVisible(button);
    final refreshesBeforeStart = refreshes;
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(refreshes, refreshesBeforeStart + 1);
    expect(find.textContaining('qa_start: StateError'), findsOneWidget);
    expect(find.textContaining('core_egress_timeout'), findsOneWidget);
    expect(find.textContaining('private fixture message'), findsNothing);
    expect(find.textContaining('private refresh failure'), findsNothing);
    refreshFails = false;
    closedContext = null;
    await tester.pumpWidget(screen(admitted: false));
    await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('diagnostics-first-provider-qa')), findsOneWidget);
    expect(find.textContaining('Проверка сейчас недоступна.'), findsOneWidget);
    expect(find.byKey(const ValueKey('diagnostics-first-provider-qa-start')), findsNothing);
  });

  testWidgets('production pinned pending QA admission reflects Windows DNS ownership without starting', (tester) async {
    const admissionId = '1234567890abcdef1234567890abcdef';
    var httpCalls = 0;
    var claimClicks = 0;
    final bootstrapper = AppFirstRuntimeBootstrapper(
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
      supportDirectoryResolver: () async => Directory('${Directory.systemTemp.path}/pokrov-qa-visibility-${DateTime.now().microsecondsSinceEpoch}'),
      httpClientFactory: () { httpCalls++; throw StateError('unexpected QA fixture HTTP'); },
    );
    expect(bootstrapper.firstProviderQaConfigured, isTrue,
        reason: 'this focused fixture uses the actual production D2 define file');
    final account = AccountSessionCoordinator(accountActions: bootstrapper)
      ..updateSubscriptionInfo(ClientSubscriptionInfo.fromJson({
        'lane': 'paid', 'access_state': 'paid_unlimited',
        'first_provider_qa': {'admission_id': admissionId, 'state': 'pending'},
      }));
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..phase = RuntimePhase.initialized
      ..coreVersion = '1.2.12';
    final manager = ConnectionManager(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows), runtimeEngine: runtime,
      bootstrapper: bootstrapper, accountSessionCoordinator: account,
      firstSessionCoordinator: FirstSessionCoordinator(store: _FirstLaunchStore()),
      clientExperienceStore: _ExperienceStore(), connectHintStore: const PokrovFileConnectHintStore(),
      authorizeAndroidConnect: () async => true, refreshSubscription: () async => true, onNotice: (_, __) {},
    );
    try {
      await tester.runAsync(manager.refresh);
      expect(manager.snapshot?.phase, RuntimePhase.initialized);
      expect(manager.snapshot?.coreVersion, '1.2.12');
      expect(manager.firstProviderQaAdmissionId, ownedDnsConfigured ? isNull : admissionId);
      expect(manager.firstProviderQaAvailability,
          (pendingPresent: true, reason: ownedDnsConfigured
              ? PokrovFirstProviderQaAvailabilityReason.managedWindowsDns
              : PokrovFirstProviderQaAvailabilityReason.ready));
      final report = PokrovDiagnosticsPresenter.fromRuntime(
        hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
        snapshot: manager.snapshot, statusLabel: 'idle', warpState: 'disabled', now: DateTime.now().toUtc(),
        appVersion: '1.5.0', buildNumber: '4119', releaseChannel: 'private', candidateLabel: 'fixture',
        encryptedDeliveryAvailable: false,
      );
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(() { tester.view.resetPhysicalSize(); tester.view.resetDevicePixelRatio(); });
      await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
        initialReport: report, onRefresh: () async => report, onOpenProtection: () {}, onOpenSupport: () {},
        onStartFirstProviderQa: manager.firstProviderQaAdmissionId == null ? null : () async {
          claimClicks++;
          await manager.startFirstProviderQa(manager.firstProviderQaAdmissionId!);
        },
        onReadFirstProviderQaAvailability: () => manager.firstProviderQaAvailability,
      )));
      await tester.pump();
      await _openTechnicalDiagnostics(tester);
      final card = find.byKey(const ValueKey('diagnostics-first-provider-qa'));
      final start = find.byKey(const ValueKey('diagnostics-first-provider-qa-start'));
      if (ownedDnsConfigured) {
        expect(card, findsNothing);
        expect(start, findsNothing);
      } else {
        expect(card, findsOneWidget);
        await tester.ensureVisible(card);
        expect(start, findsOneWidget);
        expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
      }
      final details = find.byKey(const ValueKey('diagnostics-first-provider-qa-details'));
      await tester.ensureVisible(details);
      await tester.tap(find.descendant(of: details, matching: find.text('Технические сведения')));
      await tester.pumpAndSettle();
      expect(find.text('Допуск в приложении: да'), findsOneWidget);
      expect(find.textContaining(ownedDnsConfigured ? 'DNS от POKROV' : '(ready)'), findsOneWidget);
      account.updateSubscriptionInfo(ClientSubscriptionInfo.fromJson({'lane': 'paid', 'access_state': 'paid_unlimited'}));
      await tester.tap(find.byKey(const ValueKey('diagnostics-refresh-action')));
      await tester.pumpAndSettle();
      expect(find.text('Допуск в приложении: нет'), findsOneWidget);
      expect(find.textContaining(ownedDnsConfigured ? '(managedWindowsDns)' : '(pendingAbsent)'), findsOneWidget,
          reason: 'normal Diagnostics refresh reads current eligibility instead of the initial open value');
      expect(claimClicks, 0);
      expect(httpCalls, 0);
      expect(runtime.stagedPayloads, isEmpty);
      expect(runtime.connectCalls, 0);
    } finally {
      manager.dispose();
    }
  }, skip: !const bool.fromEnvironment('POKROV_ROUTING_CATALOG_ENABLED'));

  final originalHttpOverrides = HttpOverrides.current;
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = originalHttpOverrides;

  testWidgets('rewards show loyalty and odds, prevent duplicate spins and refresh after cabinet return', (tester) async {
    final bootstrapper = _RewardsBootstrapper()
      ..subscription = ClientSubscriptionInfo.fromJson({'lane': 'paidUnlimited', 'familyCanInvite': true});
    final opened = <Uri>[];
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async =>
      {'phase': 'initialized', 'coreVersion': '1.2.14', 'supportsLiveConnect': true,
       'canInitialize': false, 'canConnect': true});
    addTearDown(() {
      if (!bootstrapper.completed.isCompleted) bootstrapper.completed.complete();
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _ExperienceStore(), themeMode: ThemeMode.light,
      handoffLauncher: (uri) async { opened.add(uri); return true; },
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Доступ'));
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(tester.element(find.text('Бонусы и друзья')), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Бонусы и друзья'));
    await tester.pumpAndSettle();
    expect(find.byType(ui.BonusesScreen), findsOneWidget);
    expect(find.text('3 месяца'), findsOneWidget);
    expect(find.text('2 из 4'), findsOneWidget);
    await tester.tap(find.text('Награды за стаж'));
    await tester.pumpAndSettle();
    expect(find.text('6 месяцев · +14 дней'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Рулетка'));
    await tester.pumpAndSettle();
    expect(bootstrapper.spins, 0);
    expect(find.text('7,5%'), findsOneWidget);
    expect(find.descendant(of: find.byType(BottomSheet),
        matching: find.text('Одна попытка раз в 14 дней')), findsOneWidget);
    await tester.tap(find.text('Крутить рулетку'));
    await tester.pump();
    await tester.tap(find.text('Проверяем…'));
    expect(bootstrapper.spins, 1);
    bootstrapper.completed.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('Добавили 1 день. Доступ до 01.03.2030'), findsOneWidget);
    expect(find.descendant(of: find.byType(BottomSheet),
        matching: find.textContaining('Следующая попытка 15.01.2030')), findsOneWidget);
    expect(find.text('Крутить рулетку'), findsNothing);
    await tester.tap(find.text('Понятно'));
    await tester.pumpAndSettle();
    expect(find.byType(ui.BonusesScreen), findsOneWidget);
    expect(find.textContaining('Следующая попытка 15.01.2030'), findsOneWidget);
    await tester.tap(find.text('Рулетка'));
    await tester.pumpAndSettle();
    expect(find.text('Крутить рулетку'), findsNothing);
    await tester.tap(find.text('Понятно'));
    await tester.pumpAndSettle();
    expect(bootstrapper.spins, 1);
    await tester.tap(find.text('Пригласить друга'));
    await tester.pumpAndSettle();
    expect(find.textContaining('72 часа'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('rewards-referral-share-action')));
    await tester.pumpAndSettle();
    expect(opened.single.path, '/share/url');
    expect(opened.single.queryParameters['url'], 'https://t.me/pokrov_vpnbot?start=ref_SWAZTEST');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(360, 740);
    await tester.pumpAndSettle();
    Future<void> tapAction(String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    await tapAction('Подарить подписку');
    await tapAction('Оформить открытку');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    bootstrapper.months = 4;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(tester.widget<ui.BonusesScreen>(find.byType(ui.BonusesScreen)).data.total, '4 месяца');
    await tapAction('Пригласить близкого');
    await tapAction('Уже оплатил другой VPN?');
    await tapAction('Открыть заявку');
    expect(bootstrapper.targets, ['/gift/', '/devices/', '/programs/#competitor_switch']);
    expect(opened.skip(1).map((uri) => uri.path), ['/cabinet', '/cabinet', '/cabinet']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  Future<void> checkoutShell(WidgetTester tester, _CheckoutAccount account,
      {TelevisionPlatform? tv, Uri? link, HostPlatform host = HostPlatform.android}) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async =>
        {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.reset();
    });
    tester.view.physicalSize = tv != null || host == HostPlatform.linux ? const Size(1280, 720) : const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    account.subscription = ClientSubscriptionInfo.fromJson({
      'lane': 'trialPremium', 'daysLeft': 5, 'plans': [
        for (final (id, name, days, cost, bonus) in [
          ('start_99', 'Первый месяц', 30, 100, 2), ('1_month', '1 месяц', 30, 300, 2),
          ('3_months', '3 месяца', 91, 770, 9), ('6_months', '6 месяцев', 182, 1620, 23),
          ('12_months', '12 месяцев', 365, 2880, 53),
        ]) {
          'id': id, 'title': name, 'days': days, 'price': '$cost ₽', 'final_price_rub': cost,
          'deviceLimit': id == 'start_99' ? 1 : 5, 'loyalty_days': bonus, 'promo_plan': id == '3_months',
          if (id == '3_months') ...{'benefit_rub': 85, 'discounts': [{'source': 'promo_code'}]},
        }
      ],
    });
    await tester.pumpWidget(MaterialApp(theme: ui.pokrovUiTheme(), home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: host, television: tv), initialAcquisitionUri: link,
      bootstrapper: account, firstLaunchStore: _FirstLaunchStore(), clientExperienceStore: _CatalogPickerExperience(),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
      handoffLauncher: (uri) async { account.opened.add(uri); return true; },
    )));
    await tester.pumpAndSettle();
  }

  testWidgets('native checkout keeps the cancelled Android selection across a failed payment check', (tester) async {
    final account = _CheckoutAccount()..selection = '1_month';
    await checkoutShell(tester, account);
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    await tap('Выбрать тариф от 100 ₽');
    await tap('100 ₽');
    await tap('Выбрать оплату · 100 ₽');
    await tap('Отменить оформление');
    expect(account.selection, 'start_99');

    account.readPending = () async => throw const BootstrapFailure('timeout', apiFailureKind: 'request_timeout');
    await tap('Выбрать тариф от 100 ₽');
    expect(find.textContaining('Не удалось связаться с POKROV'), findsOneWidget);
    expect(find.byType(ui.RenewScreen), findsNothing);

    final pending = Completer<String>();
    account.readPending = () => pending.future;
    await tester.tap(find.text('Повторить'));
    await tester.pump();
    expect(find.byType(ui.RenewScreen), findsNothing);
    pending.complete('');
    await tester.pumpAndSettle();
    expect(find.text('Выбрать оплату · 100 ₽'), findsOneWidget);
    expect(account.stored, isNull);
    expect(account.invoices, 0);
    expect(account.opened, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native checkout restores the saved plan once the catalog is available', (tester) async {
    final account = _CheckoutAccount()
      ..selection = '1_month'
      ..subscriptionGate = (Completer<ClientSubscriptionInfo>()
        ..complete(ClientSubscriptionInfo.fromJson({'lane': 'trialPremium', 'daysLeft': 5, 'plans': []})));
    await checkoutShell(tester, account);
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выбрать тариф'));
    await tester.pumpAndSettle();
    expect(find.text('Тарифы временно недоступны'), findsOneWidget);
    expect(find.textContaining('Условия изменились'), findsNothing);
    account.subscriptionGate = null;
    await tester.tap(find.text('Обновить'));
    await tester.pumpAndSettle();
    expect(find.text('Выбрать оплату · 300 ₽'), findsOneWidget);
    expect(account.invoices, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native checkout selects a supported method and resumes just the issued Android order', (tester) async {
    final account = _CheckoutAccount();
    await checkoutShell(tester, account);
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    await tap('Выбрать тариф от 100 ₽');
    expect(find.text('30 дней · 1 устройство'), findsOneWidget);
    expect(find.text('3 месяца'), findsOneWidget);
    expect(find.text('По акции −85 ₽'), findsOneWidget);
    expect(find.text('770 ₽'), findsOneWidget);
    expect(find.text('Год'), findsNothing);
    await tap('Все сроки');
    expect(find.text('+53 дня за стаж'), findsOneWidget);
    await tap('Выбрать оплату · 100 ₽');
    expect(find.text('Карта российского банка'), findsOneWidget);
    expect(find.text('Карта иностранного банка'), findsNothing);
    await tap('Криптовалюта');
    expect(find.text('Почта для чека'), findsOneWidget);
    await tap('СБП');
    expect(find.text('Почта для чека'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap('Выбрать оплату · 100 ₽');
    await tap('СБП');
    await tap('Оплатить 100 ₽');
    expect(account.opened.single.host, 'cashier.example');
    expect(find.text('Платёж получен. Обновляем доступ'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    account.granted = true;
    await checkoutShell(tester, account);
    expect(account.resumed, 'a' * 32);
    expect(account.invoices, 1);
    expect(account.stored, isNull);
    expect(find.text('Подписка оплачена'), findsOneWidget);
    expect(find.textContaining('Доступ до 19.01.2027'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native checkout offers first connection and recovery without inventing an expiry date', (tester) async {
    final account = _CheckoutAccount()..granted = true..awaitingConnection = true;
    account.stored = await account.start(platform: 'android');
    await checkoutShell(tester, account);
    expect(find.text('Подключить VPN'), findsOneWidget);
    expect(find.text('Срок начнётся после первого подключения.'), findsOneWidget);
    expect(find.textContaining('Доступ до '), findsNothing);
    expect(find.text('Резервный код'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native checkout restores the same TV order without making another QR or using a phone session', (tester) async {
    final account = _CheckoutAccount();
    await checkoutShell(tester, account, tv: TelevisionPlatform.google);
    for (final key in [LogicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowRight,
                       LogicalKeyboardKey.select, LogicalKeyboardKey.select]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
    expect(find.text('№ 4321'), findsOneWidget);
    expect(account.stored!.url.queryParameters.containsKey('plan'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await checkoutShell(tester, account, tv: TelevisionPlatform.google);
    expect(account.resumed, 'b' * 32);
    expect(account.invoices, 0);
    expect(find.text('Платёж получен. Обновляем доступ'), findsOneWidget);
    expect(find.text('Оплатить на компьютере'), findsNothing);
    account.granted = true;
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Подписка оплачена'), findsOneWidget);
    expect(account.stored, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('native checkout requires explicit approval for a site renewal on Linux', (tester) async {
    final account = _CheckoutAccount();
    final link = Uri.parse('pokrov://renew?code=abcdefghijklmnopqrstuv');
    expect(pokrovRenewalCode(link.replace(fragment: 'extra')), isNull);
    expect(pokrovRenewalCode(link.replace(query: 'code=abcdefghijklmnopqrstuv&x=1')), isNull);
    await checkoutShell(tester, account, host: HostPlatform.linux, link: link);
    expect(find.text('Продлить на сайте?'), findsOneWidget);
    expect(account.approvals, 0);
    await tester.tap(find.text('Подтвердить'));
    await tester.pumpAndSettle();
    expect(account.approvals, 1);
    expect(find.text('Подписка подтверждена'), findsOneWidget);
    expect(find.byType(ui.RenewScreen), findsNothing);
    expect(account.invoices, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('startup refreshes subscription while app-open telemetry is pending', (tester) async {
    final telemetry = Completer<void>();
    final opened = <Uri>[];
    final bootstrapper = _CheckoutAccount()..appOpenedReportGate = telemetry
      ..subscription = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
        expiresAt: '', daysLeft: 29, autoRenew: false, renewUrl: null, trafficPolicy: const {},
        plans: const [
          ClientSubscriptionPlan(id: '1_month', title: '1 месяц', price: '300 ₽', days: 30, deviceLimit: 5, amount: 300),
          ClientSubscriptionPlan(id: '3_months', title: '3 месяца', price: '855 ₽', days: 91, deviceLimit: 5, amount: 855, loyaltyDays: 7),
          ClientSubscriptionPlan(id: '6_months', title: '6 месяцев', price: '1620 ₽', days: 182, deviceLimit: 5, amount: 1620, loyaltyDays: 21),
          ClientSubscriptionPlan(id: '12_months', title: '12 месяцев', price: '2880 ₽', days: 365, deviceLimit: 5, amount: 2880, loyaltyDays: 51),
        ]);
    const channel = MethodChannel('space.pokrov/runtime_engine');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async =>
      {'phase': 'initialized', 'coreVersion': '1.2.13', 'supportsLiveConnect': true,
       'canInitialize': false, 'canConnect': true});
    addTearDown(() {
      if (!telemetry.isCompleted) telemetry.complete();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
      handoffLauncher: (uri) async { opened.add(uri); return true; },
    )));
    await tester.pumpAndSettle();
    expect(bootstrapper.subscriptionReads, 1,
      reason: 'best-effort telemetry must not hold the authenticated access refresh');
    expect(telemetry.isCompleted, isFalse);
    expect(bootstrapper.runtimeCalls.any((call) => call['runtime_phase'] == 'app_opened'), isTrue);
    expect(find.text('Статус доступа уточняется'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Продлить доступ'));
    await tester.pumpAndSettle();
    expect(find.text('Первый месяц — 100 ₽, один раз'), findsNothing);
    expect(find.text('300 ₽'), findsOneWidget);
    expect(find.text('Экономия 20%'), findsOneWidget);
    expect(find.text('+51 день за стаж'), findsOneWidget);
    expect(find.text('6 месяцев'), findsNothing);
    await tester.tap(find.text('Все сроки'));
    await tester.pumpAndSettle();
    expect(bootstrapper.annualViews, 1);
    expect(find.text('Экономия 20%'), findsOneWidget);
    await tester.tap(find.text('3 месяца'));
    await tester.pumpAndSettle();
    expect(find.text('855 ₽'), findsOneWidget);
    await tester.tap(find.text('Показать QR-код · 855 ₽'));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
    expect(find.text('№ 4321'), findsOneWidget);
    expect(bootstrapper.stored!.plan, '3_months');
    await tester.tap(find.text('Оплатить на компьютере'));
    await tester.pumpAndSettle();
    expect(opened, [bootstrapper.stored!.url], reason: 'the browser opens the same order as the QR');
    telemetry.complete();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('access pull-to-refresh retries subscription after a temporary failure', (tester) async {
    const paid = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
      expiresAt: '', daysLeft: 7, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
    const renewed = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
      expiresAt: '', daysLeft: 30, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
    final initial = Completer<ClientSubscriptionInfo>();
    final bootstrapper = _StartupAccountBootstrapper()..subscription = paid..subscriptionGate = initial;
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async =>
      {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(400, 700);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Узнать срок'));
    await tester.pumpAndSettle();
    expect(find.text('Продлить доступ'), findsNothing, reason: 'a lifetime plan may still be loading');
    expect(find.text('Добавить'), findsNothing, reason: 'the linked identities are unknown');
    bootstrapper.subscriptionGate = null;
    initial.completeError(const SocketException('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось проверить доступ'), findsOneWidget);
    expect(find.text('Открыть кабинет'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('access-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('Продлить доступ'), findsOneWidget);
    expect(find.text('Не удалось проверить доступ'), findsNothing);
    dynamic profile() => tester.widget(find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_ProfileSection'));
    expect(profile().subscriptionInfo, same(paid));

    bootstrapper.subscriptionFailure = const BootstrapFailure(
      'Сервис временно недоступен. Попробуй ещё раз позже.', statusCode: 503);
    final pendingBackground = Completer<ClientSubscriptionInfo>();
    bootstrapper.subscriptionGate = pendingBackground;
    final beforeBackground = bootstrapper.subscriptionReads;
    (tester.state(find.byType(PokrovSeedShell)) as WidgetsBindingObserver)
        .didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(bootstrapper.subscriptionReads, beforeBackground + 1,
      reason: 'the silent subscription request must already be in flight');
    final previousReads = bootstrapper.subscriptionReads;
    await tester.drag(find.byType(ui.AccessScreen), const Offset(0, 400));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    bootstrapper.subscriptionGate = null;
    pendingBackground.completeError(bootstrapper.subscriptionFailure!);
    await tester.pumpAndSettle();
    expect(bootstrapper.subscriptionReads, previousReads + 1);
    expect(profile().subscriptionInfo, same(paid));
    expect(find.text('Сервис временно недоступен. Попробуй ещё раз позже.'), findsOneWidget);
    expect(find.textContaining('Показаны последние данные'), findsOneWidget);

    bootstrapper.subscriptionFailure = null;
    bootstrapper.subscription = renewed;
    await tester.drag(find.byType(ui.AccessScreen), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(bootstrapper.subscriptionReads, previousReads + 2);
    expect(profile().subscriptionInfo, same(renewed));
    expect(find.textContaining('Показаны последние данные'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('TV remote restores focus through servers and keeps a settings draft on Back', (tester) async {
    final bootstrapper = _CatalogPickerBootstrapper((await tester.runAsync(_pickerCatalog))!)
      ..locationsCatalog = ClientLocationsCatalog.fromJson({
        'countries': [
          {'code': 'DE', 'country': 'Germany', 'cities': [{'code': 'de', 'city': 'Germany'}]},
        ],
        'serverStatuses': [
          {'code': 'de', 'countryCode': 'DE', 'number': 1, 'selectable': true, 'status': 'operational'},
        ],
      });
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, isNot(anyOf('runtimeEngine.connect', 'runtimeEngine.disconnect')));
      if (call.method == 'runtimeEngine.mtsBridgeStatus') return 'stopped';
      return {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true};
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.reset();
    });
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2;
    final experience = _CatalogPickerExperience(routeMode: RouteMode.allExceptRu);
    await tester.pumpWidget(MaterialApp(theme: ui.pokrovUiTheme(), home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android, television: TelevisionPlatform.google),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(), clientExperienceStore: experience,
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    Future<void> key(LogicalKeyboardKey value) async {
      await tester.sendKeyEvent(value);
      await tester.pumpAndSettle();
    }
    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }
    void focused(String id) {
      final selected = find.byWidgetPredicate((w) => w is Semantics && w.properties.focused == true
          && w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('tv-'));
      expect(selected, findsOneWidget);
      expect(tester.widget(selected).key, ValueKey('tv-$id'));
    }
    focused('power');
    await key(LogicalKeyboardKey.arrowDown);
    final update = Completer<ClientLocationsCatalog>();
    bootstrapper.locationsGate = update.future;
    await key(LogicalKeyboardKey.select);
    await key(LogicalKeyboardKey.arrowDown);
    focused('country-DE');
    // While the remote is on Germany the new list puts another country first.
    update.complete(ClientLocationsCatalog.fromJson({
      'countries': [
        {'code': 'PL', 'country': 'Poland', 'cities': [{'code': 'pl', 'city': 'Poland'}]},
        {'code': 'DE', 'country': 'Germany', 'cities': [{'code': 'de', 'city': 'Germany'}]},
      ],
      'serverStatuses': [
        {'code': 'de', 'countryCode': 'DE', 'number': 1, 'selectable': true, 'status': 'operational'},
      ],
    }));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tv-country-PL')), findsOneWidget);
    focused('country-DE');
    await key(LogicalKeyboardKey.arrowRight);
    await key(LogicalKeyboardKey.arrowDown);
    focused('server-de');
    await back();
    focused('country-DE');
    await back();
    focused('country');
    await key(LogicalKeyboardKey.arrowRight);
    await key(LogicalKeyboardKey.select);
    await key(LogicalKeyboardKey.arrowDown);
    await key(LogicalKeyboardKey.select);
    await back();
    focused('settings');
    expect(experience.saved.firstRouteScopeMode, RouteMode.allExceptRu);
    await key(LogicalKeyboardKey.arrowUp);
    focused('apply');
    await key(LogicalKeyboardKey.select);
    expect(experience.saved.firstRouteScopeMode, RouteMode.fullTunnel);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('one Android welcome tap connects, then offers only a confirmed trial reminder', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final service = _StartupAccountBootstrapper()
      ..subscription = ClientSubscriptionInfo.fromJson({
        'lane': 'trialPremium', 'daysLeft': 5, 'awaitingFirstConnection': true,
      });
    final store = _FirstLaunchStore(completed: false);
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final phase = <String, Object?>{'phase': 'initialized', 'supportsLiveConnect': true,
        'canInitialize': false, 'canConnect': true, 'coreVersion': '1.2.15'};
    var connects = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.mtsBridgeStatus') return 'stopped';
      if (call.method == 'runtimeEngine.stageManagedProfile') {
        phase.addAll({'phase': 'configStaged', 'stagedConfigPath': 'test', 'stagedProfileDigest': 'a' * 64});
      }
      if (call.method == 'runtimeEngine.connect') {
        connects++;
        phase.addAll({'phase': 'running', 'effectiveProfileDigest': phase['stagedProfileDigest'],
          'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
          'dnsReady': true, 'coreEgressValidated': true, 'defaultNetworkInterface': 'network_available'});
      }
      return {...phase};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: service, firstLaunchStore: store, clientExperienceStore: _ExperienceStore(),
    ));
    await tester.pumpAndSettle();
    expect(connects, 0);
    expect(service.subscriptionReads, 0);
    await tester.tap(find.text('Подключиться бесплатно'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(connects, 1);
    expect(find.text('Напомнить за сутки'), findsNothing);
    service.subscription = ClientSubscriptionInfo.fromJson({
      'lane': 'trialPremium', 'daysLeft': 5,
      'expiresAt': DateTime.now().toUtc().add(const Duration(days: 5)).toIso8601String(),
    });
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(find.text('Автосписаний нет'), findsOneWidget);
    expect(find.text('Напомнить за сутки'), findsOneWidget);
    expect(find.text('Подпишись на канал'), findsNothing);
    await tester.ensureVisible(find.text('Позже'));
    await tester.pump();
    await tester.tap(find.text('Позже'));
    await tester.pump();
    expect(find.text('Напомнить за сутки'), findsNothing);
    expect(connects, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows retries a failed subscription and late country error once on verified connection', (tester) async {
    final service = _RecoveringAccount()
      ..subscriptionFailure = const BootstrapFailure('Нет связи', statusCode: 503);
    final controller = PokrovShellController();
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final phase = <String, Object?>{'phase': 'initialized', 'supportsLiveConnect': true,
        'canInitialize': false, 'canConnect': true, 'coreVersion': '1.2.15'};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.mtsBridgeStatus') return 'stopped';
      if (call.method == 'runtimeEngine.stageManagedProfile') {
        phase.addAll({'phase': 'configStaged', 'stagedConfigPath': 'service://managed-profile',
          'stagedProfileDigest': 'a' * 64, 'profileIdentityOrigin': 'windows_service_stage_request_sha256'});
      }
      if (call.method == 'runtimeEngine.connect') {
        phase.addAll({'phase': 'running', 'effectiveProfileDigest': phase['stagedProfileDigest'],
          'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
          'dnsReady': true, 'coreEgressValidated': true, 'defaultNetworkInterface': 'network_available'});
      }
      if (call.method == 'runtimeEngine.replaceManagedProfile') {
        return {...phase, 'phase': 'configStaged', 'protectionRetained': true,
          'lastFailureKind': 'core_egress_dns_failed', 'coreEgressValidated': false, 'dnsReady': false};
      }
      return {...phase};
    });
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      controller.dispose();
      tester.view.reset();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: service, firstLaunchStore: _FirstLaunchStore(), shellController: controller,
      windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
      clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(service.subscriptionReads, 1);
    expect(service.countryReads, 1);
    service.subscriptionFailure = null;
    await tester.runAsync(controller.toggleConnection);
    await tester.pump();
    expect(controller.isConnected, isTrue);
    service.initialCountries.completeError(const BootstrapFailure('Нет связи', statusCode: 503));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 2));
    expect(service.subscriptionReads, 2);
    expect(service.countryReads, 2);
    expect(find.byKey(const ValueKey('locations-country-DE')), findsOneWidget);
    expect(find.text('Нет связи'), findsNothing);

    tester.view.physicalSize = const Size(700, 640);
    final close = controller.chooseWindowsExit();
    await tester.pumpAndSettle();
    expect(find.text('Закрыть приложение, оставив VPN'), findsOneWidget);
    await tester.tap(find.text('Отключить VPN и выйти'));
    await tester.pumpAndSettle();
    expect(await close, PokrovWindowsExitChoice.disconnect);
    final retry = controller.chooseWindowsExit(retry: true);
    await tester.pumpAndSettle();
    expect(find.text('Повторить проверку'), findsOneWidget);
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    expect(await retry, isNull);
    expect(controller.isConnected, isTrue);

    // The full picker hides the scrolled home list. Its offset must not become
    // the expansion state of the support code when a switch fails.
    tester.view.physicalSize = const Size(720, 560);
    await tester.pumpAndSettle();
    final homeList = find.descendant(of: find.byKey(const PageStorageKey('desktop-connection')),
        matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('all-countries')), 250, scrollable: homeList);
    for (final key in ['all-countries', 'locations-country-DE', 'locations-review-failure']) {
      final item = find.byKey(ValueKey(key));
      expect(item, findsOneWidget);
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }
    await tester.scrollUntilVisible(find.byKey(const ValueKey('home-apply-changes')), -200, scrollable: homeList);
    expect(find.text('Вернуть прежние настройки'), findsOneWidget);
    final code = find.text('Код для поддержки');
    await tester.ensureVisible(code);
    await tester.pumpAndSettle();
    await tester.tap(code);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows keeps country search and focus while the window changes size', (tester) async {
    final bootstrapper = _CatalogPickerBootstrapper((await tester.runAsync(_pickerCatalog))!)
      ..locationsCatalog = ClientLocationsCatalog.fromJson({'countries': [
        for (final (code, name) in [('DE', 'Germany'), ('PL', 'Poland')])
          {'code': code, 'country': name, 'cities': [{'code': code.toLowerCase(), 'city': name}]},
      ]});
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final mutations = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (const {'runtimeEngine.stageManagedProfile', 'runtimeEngine.connect', 'runtimeEngine.disconnect'}
        .contains(call.method)) mutations.add(call.method);
      return {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true};
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.reset();
    });
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    final experience = _CatalogPickerExperience();
    final theme = ui.pokrovUiTheme().copyWith(platform: TargetPlatform.windows);
    await tester.pumpWidget(MaterialApp(theme: theme, home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(), clientExperienceStore: experience,
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('connect-action'));
    final all = find.byKey(const ValueKey('all-countries'));
    expect(tester.getTopRight(toggle).dx, lessThan(tester.getTopLeft(all).dx));
    await tester.tap(all, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('country-search'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    final opener = tester.widget<TextButton>(all).focusNode!;
    opener.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
    await tester.enterText(search, 'Поль');
    await tester.pumpAndSettle();
    for (final width in [960.0, 720.0, 1600.0, 1280.0, 720.0]) {
      tester.view.physicalSize = Size(width, 720);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, 'Поль');
      expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
      expect(find.byKey(const ValueKey('locations-country-DE')), findsNothing);
      expect(find.byKey(const ValueKey('locations-country-PL')), findsOneWidget);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search, findsNothing);
    expect(all, findsOneWidget);
    expect(opener.hasFocus, isTrue, reason: 'Escape returns focus to the opener even in a single pane');
    tester.view.physicalSize = const Size(1280, 720);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-settings')), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    final settings = find.byKey(const ValueKey('settings-search'));
    await tester.enterText(settings, 'wifi');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-Доверенный Wi-Fi')), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rules-trusted-wifi-detect')).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(settings, findsOneWidget, reason: 'Escape also works after the focused field leaves the page.');
    expect(tester.widget<TextField>(settings).controller!.text, 'wifi');
    expect(mutations, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Windows access button refreshes with a mouse and reports the fresh result', (tester) async {
    const paid = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
      expiresAt: '', daysLeft: 7, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
    const renewed = ClientSubscriptionInfo(lane: 'paidUnlimited', accessState: 'paid_unlimited',
      expiresAt: '', daysLeft: 30, autoRenew: false, renewUrl: null, plans: [], trafficPolicy: {});
    final bootstrapper = _StartupAccountBootstrapper()..subscription = paid;
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async =>
      {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    });
    tester.view.physicalSize = const Size(400, 700);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('nav-access')), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    dynamic profile() => tester.widget(find.byWidgetPredicate(
      (widget) => widget.runtimeType.toString() == '_ProfileSection'));
    final button = find.byKey(const ValueKey('access-refresh'));
    expect(find.text('Обновить доступ'), findsOneWidget);
    expect(profile().subscriptionInfo, same(paid));

    bootstrapper.subscriptionFailure = const BootstrapFailure(
      'Сервис временно недоступен. Попробуй ещё раз позже.', statusCode: 503);
    final background = Completer<ClientSubscriptionInfo>();
    bootstrapper.subscriptionGate = background;
    final beforeBackground = bootstrapper.subscriptionReads;
    (tester.state(find.byType(PokrovSeedShell)) as WidgetsBindingObserver)
        .didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(bootstrapper.subscriptionReads, beforeBackground + 1);
    await tester.tap(button, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    expect(find.text('Обновляем…'), findsOneWidget);
    expect(find.text('Данные доступа обновлены'), findsNothing);
    bootstrapper.subscriptionGate = null;
    background.completeError(bootstrapper.subscriptionFailure!);
    await tester.pumpAndSettle();
    expect(bootstrapper.subscriptionReads, beforeBackground + 2,
      reason: 'manual refresh must make a fresh read after the older background request');
    expect(profile().subscriptionInfo, same(paid));
    expect(find.text('Сервис временно недоступен. Попробуй ещё раз позже.'), findsOneWidget);
    expect(find.text('Данные доступа обновлены'), findsNothing);

    bootstrapper.subscriptionFailure = null;
    final fresh = Completer<ClientSubscriptionInfo>();
    final inbox = Completer<ClientNotificationInbox>();
    bootstrapper.subscriptionGate = fresh;
    bootstrapper.notificationsGate = inbox;
    await tester.tap(button, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(bootstrapper.subscriptionReads, beforeBackground + 3);
    expect(find.text('Данные доступа обновлены'), findsNothing);
    expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
    fresh.complete(renewed);
    await tester.pumpAndSettle();
    expect(profile().subscriptionInfo, same(renewed));
    expect(find.text('Данные доступа обновлены'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
    inbox.complete(
      const ClientNotificationInbox(items: [], nextCursor: '', unreadCount: 0),
    );
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('subscription failure diagnostics distinguish local denial from an HTTP response', (tester) async {
    for (final failure in const [
      BootstrapFailure('local session unavailable', statusCode: 401),
      BootstrapFailure('service unavailable', statusCode: 503, operation: 'GET /api/client/subscription'),
    ]) {
      final bootstrapper = _StartupAccountBootstrapper()..subscriptionFailure = failure;
      await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
        appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
        bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
        clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
        onThemeModeChanged: (_) {},
      )));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final report = bootstrapper.actualReports.singleWhere(
        (value) => value['error_code'] == 'subscription_refresh_failed');
      expect(report['connected'], isNull);
      expect(report['attempt_number'], isNull);
      expect(report['has_delivery_receipt'], isFalse);
      final isHttpResponse = failure.operation != null;
      expect(report['failure_operation'], isHttpResponse ? 'subscription_refresh' : null);
      expect(report['failure_http_status'], isHttpResponse ? 503 : null);
      expect(PokrovAuthRequestDiagnostic.finished(errorCode: failure.operationalErrorCode,
        failure: failure).httpStatus, isHttpResponse ? 503 : null);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  test('retired Xbox DNS preference returns to automatic without direct AI routing', () async {
    final preferences = PokrovRoutingPreferences.fromJson({
      'dnsPreset': 'xbox',
      'dnsTransport': 'direct',
      'customDnsUrl': 'https://dns.comss.one/dns-query',
      'externalSmartDnsEnabled': true,
      'purposeRoutes': ['ai'],
    });
    expect(preferences.dnsPreset, PokrovDnsPreset.automatic);
    expect(preferences.effectiveDnsAddress, isNull);
    expect(preferences.toJson(), isNot(contains('externalSmartDnsEnabled')));
    final payload = await _Bootstrapper().resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    final configured = applyPokrovRoutingPreferences(payload, preferences,
        hostPlatform: HostPlatform.windows);
    final config = jsonDecode(configured.configPayload) as Map;
    final aiRule = (config['route']['rules'] as List).cast<Map>().singleWhere(
      (rule) => (rule['domain_suffix'] as List? ?? []).contains('gemini.google.com'),
    );
    expect(aiRule['outbound'], 'proxy');
  });

  test('legacy custom SmartDNS flag cannot move AI and games outside VPN', () async {
    final stored = {
      'dnsPreset': 'custom',
      'dnsTransport': 'direct',
      'customDnsUrl': 'https://dns.example/dns-query',
      'externalSmartDnsEnabled': true,
      'purposeRoutes': ['ai', 'games'],
    };
    final preferences = PokrovRoutingPreferences.fromJson(stored);
    expect(preferences.dnsPreset, PokrovDnsPreset.automatic);
    final base = await _Bootstrapper().resolveManagedProfile(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel);
    final payload = base.copyWith(configPayload: jsonEncode({
      ...jsonDecode(base.configPayload) as Map,
      'dns': {'servers': [{'tag': 'local', 'address': 'local'}]},
    }));
    final configured = applyPokrovRoutingPreferences(payload, preferences,
        hostPlatform: HostPlatform.windows);
    final config = jsonDecode(configured.configPayload) as Map;
    final rules = (config['route']['rules'] as List).cast<Map>();
    expect(rules.where((rule) => (rule['domain_suffix'] as List? ?? []).any(
      (domain) => domain == 'gemini.google.com' || domain == 'xbox.com'))
      .map((rule) => rule['outbound']), ['proxy', 'proxy']);
    expect((config['dns']['servers'] as List).cast<Map>()
        .where((server) => server['tag'] == 'pokrov-user-dns'), isEmpty);
    final ordinary = applyPokrovRoutingPreferences(payload,
      PokrovRoutingPreferences.fromJson({...stored, 'externalSmartDnsEnabled': false}),
      hostPlatform: HostPlatform.windows);
    final ordinaryConfig = jsonDecode(ordinary.configPayload) as Map;
    final ordinaryDns = (ordinaryConfig['dns']['servers'] as List).cast<Map>()
        .singleWhere((server) => server['tag'] == 'pokrov-user-dns');
    expect(ordinaryDns['type'], 'https');
    expect(ordinaryDns['server'], 'dns.example');
    expect(ordinaryDns['detour'], 'proxy', reason: 'Full keeps saved direct DNS inside the VPN');
    expect(ordinaryDns['domain_resolver'], 'local');
    expect(preferences.toJson(), isNot(contains('externalSmartDnsEnabled')));
  });

  testWidgets('custom DoH sheet rejects query and fragment before saving', (tester) async {
    final store = await _openDnsSettings(tester);
    final picker = find.byKey(const ValueKey('rules-dns-picker'));
    await Scrollable.ensureVisible(tester.element(picker), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('rules-dns-custom-input'));
    final save = find.byKey(const ValueKey('rules-dns-custom-save'));
    for (final url in [
      'https://dns.example/dns-query?profile=test',
      'https://dns.example/dns-query#profile',
    ]) {
      await tester.enterText(input, url);
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(input, findsOneWidget);
      expect(find.text('Параметры после ? и фрагменты после # в DoH-адресе пока не поддерживаются.'), findsOneWidget);
      expect(store.saved.routingPreferences.dnsPreset, PokrovDnsPreset.automatic);
    }
    const valid = 'https://dns.example:8443/account/path';
    await tester.enterText(input, valid);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(store.saved.routingPreferences.dnsPreset, PokrovDnsPreset.automatic);
    await _saveSettings(tester);
    expect(store.saved.routingPreferences.effectiveDnsAddress, valid);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('saved unsupported custom DoH explicitly shows profile DNS fallback', (tester) async {
    const saved = 'https://dns.example/dns-query?profile=test';
    final store = await _openDnsSettings(tester,
      preferences: PokrovRoutingPreferences.fromJson({
        'dnsPreset': 'custom', 'dnsTransport': 'direct', 'customDnsUrl': saved,
      }));
    const warning = 'Сохранённый адрес DNS не подходит. Сейчас работает DNS от POKROV. Укажи другой адрес.';
    expect(find.text(warning), findsOneWidget);
    expect(find.byKey(const ValueKey('rules-dns-direct-toggle')), findsNothing);
    final picker = find.byKey(const ValueKey('rules-dns-picker'));
    await Scrollable.ensureVisible(tester.element(picker), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('rules-dns-custom-input'));
    expect(tester.widget<TextFormField>(input).initialValue, saved);
    expect(find.text('Параметры после ? и фрагменты после # в DoH-адресе пока не поддерживаются.'), findsOneWidget);
    final automatic = find.byKey(const ValueKey('rules-dns-automatic'));
    await tester.ensureVisible(automatic);
    await tester.tap(automatic);
    await tester.pumpAndSettle();
    expect(store.saved.routingPreferences.customDnsUrl, saved);
    await _saveSettings(tester);
    expect(store.saved.routingPreferences.dnsPreset, PokrovDnsPreset.automatic);
    expect(store.saved.routingPreferences.customDnsUrl, isEmpty);
    expect(store.saved.routingPreferences.effectiveDnsTransport, PokrovDnsTransport.vpn);
    expect(find.text(warning), findsNothing);
    expect(find.text('DoH идёт напрямую. Внешний IP не меняется, доступ к сервисам не гарантируется.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('full tunnel explains that saved direct DNS and routes are not applied', (tester) async {
    final store = await _openDnsSettings(tester, routeMode: RouteMode.fullTunnel,
      preferences: const PokrovRoutingPreferences.defaults().copyWith(
        dnsPreset: PokrovDnsPreset.cloudflare, dnsTransport: PokrovDnsTransport.direct,
        purposeRoutes: {PokrovPurposeRoute.ruDirect},
      ));
    expect(find.text('DNS напрямую сохранён, но в режиме «Всё через POKROV» DNS идёт через VPN.'), findsOneWidget);
    expect(find.text('Настройка сохранена. В режиме «Всё через POKROV» DoH идёт через VPN.'), findsOneWidget);
    expect(find.text('Не применяется в режиме «Всё через POKROV».'), findsOneWidget);
    expect(find.text('В режиме «Всё через POKROV» правила «напрямую» не применяются.'), findsOneWidget);
    expect(store.preferences.dnsTransport, PokrovDnsTransport.direct);
  });

  testWidgets('Windows saves a protected DoH preset through Apply', (tester) async {
    final store = await _openDnsSettings(tester, routeMode: RouteMode.fullTunnel);
    final picker = find.byKey(const ValueKey('rules-dns-picker'));
    await Scrollable.ensureVisible(tester.element(picker), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    expect(find.text('WLrus'), findsOneWidget);
    expect(find.byKey(const ValueKey('rules-dns-custom-input')), findsNothing);
    final quad9 = find.text('Quad9 · 9.9.9.9');
    await tester.ensureVisible(quad9);
    await tester.pumpAndSettle();
    await tester.tap(quad9);
    await tester.pumpAndSettle();
    await _saveSettings(tester);
    expect(store.saved.routingPreferences.dnsPreset, PokrovDnsPreset.quad9);
    expect(store.saved.routingPreferences.dnsTransport, PokrovDnsTransport.vpn);
  }, skip: !ownedDnsConfigured);

  testWidgets('Windows app scope explains shared DNS and permits disabling saved direct DNS', (tester) async {
    final store = await _openDnsSettings(tester, routeMode: RouteMode.selectedApps,
      preferences: const PokrovRoutingPreferences.defaults().copyWith(
        dnsPreset: PokrovDnsPreset.cloudflare, dnsTransport: PokrovDnsTransport.direct));
    expect(find.text('Системный DNS всех приложений идёт через VPN, включая приложения с прямым маршрутом. Собственный DoH приложения следует маршруту его данных.'), findsOneWidget);
    final toggle = find.byKey(const ValueKey('rules-dns-direct-toggle'));
    final control = find.descendant(of: toggle, matching: find.byType(Switch));
    tester.widget<Switch>(control).onChanged!(false);
    await tester.pumpAndSettle();
    expect(store.saved.routingPreferences.dnsTransport, PokrovDnsTransport.direct);
    await _saveSettings(tester);
    expect(store.saved.routingPreferences.dnsTransport, PokrovDnsTransport.vpn);
    final dynamic disabledToggle = tester.widget(toggle);
    expect(disabledToggle.enabled, isFalse);
    expect(tester.widget<Switch>(control).onChanged, isNull);
    expect(store.saved.routingPreferences.dnsTransport, PokrovDnsTransport.vpn);
  });

  testWidgets('Kill Switch defaults on and stores the explicit choice after Apply', (tester) async {
    final store = await _openDnsSettings(tester, routeMode: RouteMode.fullTunnel);
    final toggle = find.byKey(const ValueKey('rules-kill-switch'));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    expect((tester.widget(toggle) as dynamic).value, isTrue);
    expect(find.textContaining('Звонки могут прерваться'), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect((tester.widget(toggle) as dynamic).value, isFalse);
    expect(store.saved.routingPreferences.killSwitch, isTrue);
    final apply = find.byKey(const ValueKey('rules-apply-changes'));
    await tester.ensureVisible(apply);
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(store.saved.routingPreferences.killSwitch, isFalse);
    expect(PokrovRoutingPreferences.fromJson(store.saved.routingPreferences.toJson()).killSwitch, isFalse);
    expect(PokrovRoutingPreferences.fromJson({}).killSwitch, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Android profile bypass entry works in simple mode and saves without connecting', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final nativeMutations = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.stageManagedProfile' || call.method == 'runtimeEngine.connect') {
        nativeMutations.add(call.method);
      }
      return {'phase': 'initialized', 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true};
    });
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final store = _CatalogPickerExperience(routeMode: RouteMode.allExceptRu, interfaceMode: PokrovInterfaceMode.simple,
      preferences: const PokrovRoutingPreferences.defaults().copyWith(localDpiEnabled: false));
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: store, themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('nav-rules')), findsNothing);
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('settings-Обход блокировок'));
    await tester.scrollUntilVisible(entry, 300, scrollable: find.descendant(
      of: find.byType(ui.SettingsScreen), matching: find.byType(Scrollable)).first);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('rules-local-dpi'));
    expect(find.byKey(const ValueKey('rules-advanced-open')), findsNothing);
    expect(find.text('Доступно с Android 10.'), findsOneWidget);
    expect(find.textContaining('При прямом подключении сервис видит твой обычный IP-адрес'), findsOneWidget);
    expect(find.textContaining('Для YouTube в VPN приоритет у сервера «Германия Буст».'), findsOneWidget);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    expect((tester.widget(toggle) as dynamic).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect((tester.widget(toggle) as dynamic).value, isTrue);
    expect(store.saved.routingPreferences.localDpiEnabled, isFalse);
    final apply = find.byKey(const ValueKey('profile-local-dpi-apply'));
    await tester.ensureVisible(apply);
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(store.saved.routingPreferences.localDpiEnabled, isTrue);
    expect(find.byKey(const ValueKey('rules-local-dpi-card')), findsNothing);
    expect(find.byKey(const ValueKey('rules-advanced-open')), findsNothing);
    expect(store.saved.interfaceMode, PokrovInterfaceMode.simple);
    expect(nativeMutations, isEmpty, reason: 'saving a stopped connection must keep the normal Connect path');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Android keeps app search while picking several apps', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const disk = 'ru.yandex.disk';
    const music = 'ru.yandex.music';
    final iconRequests = <String>{};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.listInstalledApps') {
        return [
          {'identifier': disk, 'label': 'Диск'},
          {'identifier': music, 'label': 'Музыка'},
        ];
      }
      if (call.method == 'runtimeEngine.installedAppIcon') {
        iconRequests.add(call.arguments['identifier'] as String);
        return null;
      }
      return {'phase': 'initialized', 'supportsLiveConnect': true,
        'canInitialize': false, 'canConnect': true};
    });
    tester.view.physicalSize = const Size(450, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final store = _CatalogPickerExperience(routeMode: RouteMode.excludedApps);
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: store, themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await _openRules(tester);
    await tester.ensureVisible(find.text('Приложения'));
    await tester.tap(find.text('Приложения'));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('rules-selected-app-search'));
    expect(search, findsOneWidget, reason: 'two taps from the home screen reach the installed apps');
    await tester.enterText(search, 'Яндекс');
    await tester.pumpAndSettle();
    for (final id in [disk, music]) {
      final option = find.byKey(ValueKey('rules-selected-app-option-$id'));
      if (id == disk) {
        tester.binding.platformDispatcher.onSemanticsActionEvent!(SemanticsActionEvent(
          type: SemanticsAction.tap, nodeId: tester.getSemantics(option).id, viewId: tester.view.viewId,
        ));
      } else {
        await tester.tap(option);
      }
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, 'Яндекс');
    }
    expect(iconRequests, containsAll([disk, music]));
    expect(store.saved.selectedAppIds, isEmpty);
    await tester.tap(find.text('Выбрать (2)'));
    await tester.pumpAndSettle();
    expect(store.saved.selectedAppIds, isEmpty);

    await _saveSettings(tester);
    expect(store.saved.selectedAppIds, unorderedEquals([disk, music]));
    await tester.tap(find.text('Приложения'));
    await tester.pumpAndSettle();
    expect(find.text('Диск'), findsOneWidget);
    expect(find.text('Музыка'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('rules-selected-app-option-$disk')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Выбрать (1)'));
    await tester.pumpAndSettle();
    expect(store.saved.selectedAppIds, unorderedEquals([disk, music]));
    expect(find.text('Музыка'), findsOneWidget, reason: 'review the app by name before applying its route');
    await _saveSettings(tester);
    expect(store.saved.selectedAppIds, [music]);
  });

  testWidgets('Rules keeps failed apply and later edits available for retry', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {
      'phase': 'running', 'supportsLiveConnect': true, 'canInitialize': false,
      'canConnect': true, 'coreEgressValidated': true,
    });
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    final bootstrapper = _Bootstrapper();
    addTearDown(() async {
      if (bootstrapper.gate?.isCompleted == false) bootstrapper.gate!.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await _openRules(tester);
    await tester.pumpAndSettle();
    final advanced = find.byKey(const ValueKey('rules-advanced-toggle'));
    await tester.scrollUntilVisible(advanced, 400, scrollable: find.descendant(
      of: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'),
      matching: find.byType(Scrollable)).first);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    dynamic dns() => tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_DnsAndLanCard'));
    dns().onChanged((dns().preferences as PokrovRoutingPreferences).copyWith(dnsPreset: PokrovDnsPreset.cloudflare));
    await tester.pumpAndSettle();
    bootstrapper.gate = Completer<void>();
    bootstrapper.failure = const BootstrapFailure('test profile failure');
    final apply = find.byKey(const ValueKey('rules-apply-changes'));
    await tester.ensureVisible(apply);
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    expect(bootstrapper.resolutions, isNotEmpty);
    dns().onChanged((dns().preferences as PokrovRoutingPreferences).copyWith(allowLan: false));
    await tester.pump();
    bootstrapper.gate!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    expect((dns().preferences as PokrovRoutingPreferences).dnsPreset, PokrovDnsPreset.cloudflare);
    expect((dns().preferences as PokrovRoutingPreferences).allowLan, isFalse);
    final previousAttempts = bootstrapper.resolutions.length;
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(bootstrapper.resolutions.length, previousAttempts + 1);
    expect(apply, findsOneWidget);
  });

  testWidgets('Rules clears saved changes while stopped', (tester) async {
    await _openDnsSettings(tester);
    final dynamic dns = tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_DnsAndLanCard'));
    dns.onChanged((dns.preferences as PokrovRoutingPreferences).copyWith(dnsPreset: PokrovDnsPreset.cloudflare));
    await tester.pumpAndSettle();
    final apply = find.byKey(const ValueKey('rules-apply-changes'));
    await tester.ensureVisible(apply);
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(apply, findsNothing);
  });

  testWidgets('Profile bypass can retry a failed apply after reopening', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {
      'phase': 'running', 'supportsLiveConnect': true, 'canInitialize': false,
      'canConnect': true, 'coreEgressValidated': true,
    });
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    final bootstrapper = _Bootstrapper();
    addTearDown(() async {
      if (bootstrapper.gate?.isCompleted == false) bootstrapper.gate!.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu,
        interfaceMode: PokrovInterfaceMode.simple,
        preferences: const PokrovRoutingPreferences.defaults().copyWith(localDpiEnabled: false)),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Настройки'));
    await tester.pumpAndSettle();
    final entry = find.byKey(const ValueKey('settings-Обход блокировок'));
    await tester.scrollUntilVisible(entry, 300, scrollable: find.descendant(
      of: find.byType(ui.SettingsScreen), matching: find.byType(Scrollable)).first);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rules-local-dpi')));
    await tester.pumpAndSettle();
    bootstrapper.gate = Completer<void>();
    bootstrapper.failure = const BootstrapFailure('test profile failure');
    final apply = find.byKey(const ValueKey('profile-local-dpi-apply'));
    await tester.ensureVisible(apply);
    await tester.pumpAndSettle();
    await tester.tap(apply);
    await tester.pump();
    expect(tester.widget<FilledButton>(apply).onPressed, isNull);
    bootstrapper.gate!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    expect((tester.widget(find.byKey(const ValueKey('rules-local-dpi'))) as dynamic).value, isTrue);
    Navigator.of(tester.element(apply)).pop();
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('profile-local-dpi-apply')), findsOneWidget);
  });

  testWidgets('Windows bypass entry explains missing native readiness and enables only an admitted installation', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    for (final ready in [false, true]) {
      messenger.setMockMethodCallHandler(channel, (_) async => {'phase': 'initialized',
        'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
        'windowsLocalDpiAdmissionVersion': ready ? 1 : 0});
      await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
        key: ValueKey(ready), appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
        bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
        clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu,
          preferences: const PokrovRoutingPreferences.defaults().copyWith(localDpiEnabled: false)),
        themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
      )));
      await tester.pumpAndSettle();
      await _openRules(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('rules-advanced-open')), findsNothing);
      expect(find.text('Обход блокировок'), findsWidgets);
      expect(find.byKey(const ValueKey('rules-local-dpi')), ready ? findsOneWidget : findsNothing);
      expect(find.textContaining('Обход пока недоступен.'),
        ready ? findsNothing : findsOneWidget);
      if (ready) {
        await tester.tap(find.text('Всё через POKROV'));
        await tester.pumpAndSettle();
        await _saveSettings(tester);
        await tester.pumpAndSettle();
        expect(find.textContaining('Если Discord не откроется напрямую'), findsOneWidget);
        expect(find.textContaining('Если он недоступен, используем выбранный сервер.'), findsOneWidget);
        expect(find.byKey(const ValueKey('rules-local-dpi')), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('Windows bypass can be switched off when saved on but native readiness is absent', (tester) async {
    final store = await _openDnsSettings(tester, routeMode: RouteMode.allExceptRu,
      preferences: const PokrovRoutingPreferences.defaults().copyWith(localDpiEnabled: true));
    final toggle = find.byKey(const ValueKey('rules-local-dpi'));
    expect(toggle, findsOneWidget);
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing, reason: 'an unavailable component cannot be switched back on');
    final save = find.byKey(const ValueKey('rules-apply-changes'));
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(store.saved.routingPreferences.localDpiEnabled, isFalse);
    expect(save, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('SmartDNS picker follows authenticated Premium eligibility', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {'phase': 'initialized',
      'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    expect(ClientSubscriptionInfo.fromJson({'lane': 'paidUnlimited',
      'access_state': 'paid_unlimited'}).smartAccessEligible, isFalse);
    for (final eligible in [false, true]) {
      final bootstrapper = _SmartDnsAccountBootstrapper()
        ..subscription = ClientSubscriptionInfo.fromJson({'lane': eligible ? 'trialPremium' : 'freeMonthly',
          'access_state': eligible ? 'trial_premium' : 'free_monthly',
          'smart_access_eligible': eligible});
      await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
        key: ValueKey(eligible), appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
        bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
        clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
        onThemeModeChanged: (_) {},
      )));
      await tester.pumpAndSettle();
      await _openRules(tester);
      await tester.pumpAndSettle();
      final advanced = find.byKey(const ValueKey('rules-advanced-toggle'));
      await tester.scrollUntilVisible(advanced, 400, scrollable: find.descendant(
        of: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'),
        matching: find.byType(Scrollable)).first);
      await tester.tap(advanced);
      await tester.pumpAndSettle();
      final dynamic picker = tester.widget(find.byKey(const ValueKey('rules-smart-dns-provider-picker')));
      expect(picker.onTap, eligible ? isNotNull : isNull);
      expect(find.byKey(const ValueKey('rules-external-smart-dns-toggle')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  testWidgets('SmartDNS picker retries provider failures and updates withdrawn or expired permissions', (tester) async {
    final policies = (await tester.runAsync(() async {
      final fixture = await _smartDnsFixture();
      final payload = fixture.providers.payload;
      final withdrawn = await fixture.verifier.verifyProvider(await _signedSmartDns({
        ...payload, 'revision': 2,
        'permissions': [for (final row in (payload['permissions']! as List).cast<Map<String, Object?>>())
          {...row, 'status': 'revoked'}],
      }, 'pokrov-smart-access-providers-v1', fixture.key), now: DateTime.now().toUtc(),
        minimumRevision: 1, minimumSecurityRevision: 1, currentPayloadSha256: null);
      return (available: fixture.providers, withdrawn: withdrawn, fixture: fixture);
    }))!;
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => {'phase': 'initialized',
      'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true});
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    var reads = 0;
    final bootstrapper = _SmartDnsAccountBootstrapper()
      ..subscription = ClientSubscriptionInfo.fromJson({'lane': 'trialPremium',
        'access_state': 'trial_premium', 'smart_access_eligible': true})
      ..providerLoader = () async {
        reads++;
        if (reads == 1) throw const RoutingCatalogFailure('smart_access_budget_exhausted');
        if (reads == 5) {
          throw const BootstrapFailure('Для SmartDNS нужен действующий Premium. Проверь статус во вкладке «Доступ».',
            statusCode: HttpStatus.forbidden, code: 'smart_access_access_denied',
            operation: 'GET /api/client/smart-access/providers?resolver_bootstrap_ip=1');
        }
        return reads < 4 ? policies.available : policies.withdrawn;
      };
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    await _openRules(tester);
    await tester.pumpAndSettle();
    final advanced = find.byKey(const ValueKey('rules-advanced-toggle'));
    await tester.scrollUntilVisible(advanced, 400, scrollable: find.descendant(
      of: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'),
      matching: find.byType(Scrollable)).first);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    void openProviders() {
      final dynamic picker = tester.widget(find.byKey(const ValueKey('rules-smart-dns-provider-picker')));
      picker.onTap();
    }
    openProviders();
    await tester.pumpAndSettle();
    expect(find.text('Не удалось загрузить SmartDNS-провайдеров. Попробуй ещё раз.'), findsOneWidget);
    final refresh = find.byKey(const ValueKey('rules-smart-dns-provider-refresh'));
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    final ownProvider = find.byKey(const ValueKey('rules-smart-dns-provider-old'));
    expect(ownProvider, findsOneWidget);
    await tester.tap(ownProvider);
    await tester.pumpAndSettle();
    final dynamic dns = tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_DnsAndLanCard'));
    expect((dns.preferences as PokrovRoutingPreferences).smartDnsProviderId, 'old');
    openProviders();
    await tester.pumpAndSettle();
    expect(ownProvider, findsOneWidget);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(ownProvider, findsNothing);
    expect(find.text('Сохранённый провайдер сейчас недоступен. До получения действующего разрешения используется VPN.'), findsOneWidget);
    expect(reads, 4);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text('Для SmartDNS нужен действующий Premium. Проверь статус во вкладке «Доступ».'), findsOneWidget);
    expect(find.text('smart_access_access_denied'), findsNothing);
    expect(ownProvider, findsNothing);
    final nextPolicy = Completer<VerifiedSmartAccessProviderPolicy>();
    bootstrapper.providerLoader = () => nextPolicy.future;
    await tester.tap(refresh);
    await tester.pump();
    expect(tester.widget<TextButton>(refresh).onPressed, isNull);
    final expiry = DateTime.parse(_smartDnsTime(DateTime.now().toUtc().add(const Duration(seconds: 3))));
    final expiring = (await tester.runAsync(() async {
      final fixture = policies.fixture;
      final payload = fixture.providers.payload;
      return fixture.verifier.verifyProvider(await _signedSmartDns({
        ...payload,
        'permissions': [for (final row in (payload['permissions']! as List).cast<Map<String, Object?>>())
          {...row, if (row['provider_id'] == 'old') 'expires_at': _smartDnsTime(expiry)}],
        'capabilities': [for (final row in (payload['capabilities']! as List).cast<Map<String, Object?>>())
          {...row, if (row['provider_id'] == 'old') 'expires_at': _smartDnsTime(expiry)}],
      }, 'pokrov-smart-access-providers-v1', fixture.key), now: DateTime.now().toUtc(),
        minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
    }))!;
    nextPolicy.complete(expiring);
    await tester.pumpAndSettle();
    expect(ownProvider, findsOneWidget);
    await tester.runAsync(() => Future<void>.delayed(
      expiry.difference(DateTime.now().toUtc()) + const Duration(milliseconds: 20)));
    await tester.pump(const Duration(seconds: 4));
    expect(ownProvider, findsNothing);
    expect(find.byKey(const ValueKey('rules-smart-dns-provider-complete')), findsOneWidget);
    expect(find.text('Сохранённый провайдер сейчас недоступен. До получения действующего разрешения используется VPN.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('rules-smart-dns-provider-automatic')));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('DNS-only connection status does not claim a VPN route', (tester) async {
    final fixture = (await tester.runAsync(() => _smartDnsFixture(
      completeIpv4Scope: true, audience: 'production')))!;
    final directory = (await tester.runAsync(() => Directory.systemTemp.createTemp('pokrov-dns-only-status-')))!;
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final phase = <String, Object?>{'phase': 'initialized', 'coreVersion': '1.2.15',
      'coreModuleSha256': 'ab' * 32, 'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
      'routingCatalogWindowVersion': 1, 'routingCatalogControlVersion': 4,
      'smartAccessLeaseVersion': 1, 'smartAccessRuntimeControlVersion': 1};
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map? ?? {};
      switch (call.method) {
        case 'runtimeEngine.readSmartAccessRestrictions':
          return {'schema': 1, 'journalJson': jsonEncode({'schema': 1,
            'snapshot_sha256': await smartAccessProfileSha256('[]'), 'entries': <Object>[]})};
        case 'runtimeEngine.acknowledgeSmartAccessRestrictions':
          return {'schema': 1, 'snapshotSha256': args['snapshotSha256'], 'acknowledged': true};
        case 'runtimeEngine.stageManagedProfile':
          phase.addAll({'phase': 'configStaged', 'stagedProfileDigest': args['expectedProfileDigest'],
            'stagedConfigPath': '/synthetic/dns-only.json'});
        case 'runtimeEngine.connect':
          phase.addAll({'phase': 'running', 'effectiveProfileDigest': phase['stagedProfileDigest'],
            'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
            'dnsReady': true, 'coreEgressValidated': true});
      }
      return {...phase};
    });
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    final controller = PokrovShellController();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      FlutterSecureStoragePlatform.instance = originalStorage;
      controller.dispose();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      await tester.runAsync(() => _deleteTestDirectory(directory));
    });
    final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, fixture.providers,
      (profile) => _smartDnsLease(catalog: fixture.catalog, providers: fixture.providers,
        verifier: fixture.verifier, key: fixture.key, profile: profile));
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(), shellController: controller,
      windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
      protectionProbe: (_) async => const PokrovHttpsProbeResult.healthy(),
      clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.selectiveServices,
        preferences: const PokrovRoutingPreferences.defaults().copyWith(
          selectedCatalogServiceIds: {'gemini'}, smartDnsProviderId: 'old')),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    final connect = controller.toggleConnection();
    await tester.pumpAndSettle();
    await connect;
    expect(controller.isConnected, isTrue);
    await tester.pump(const Duration(milliseconds: 400));
    expect(bootstrapper.cached.resolutions, isEmpty, reason: 'the actual profile uses only SmartDNS');
    tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen)).onOpenStatus!();
    await tester.pump(const Duration(milliseconds: 400));
    final status = tester.widget<ui.StatusSheet>(find.byType(ui.StatusSheet));
    expect(status.data.title, 'SmartDNS работает');
    expect(status.data.subtitle, 'Для выбранных сервисов. Остальной трафик идёт напрямую.');
    expect(status.data.rows.map((row) => row.title), isNot(contains('Выход через VPN')));
    status.onDetails();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    tester.widget<PokrovDiagnosticsScreen>(find.byType(PokrovDiagnosticsScreen)).onOpenProtection();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('SmartDNS работает'), findsOneWidget);
    expect(find.text('Защищённое соединение, адреса сайтов и выход через VPN проверены.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(bootstrapper.requestTimeout);
  });

  testWidgets('Rules applies Wi-Fi policy and routing edits together', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final nativeMutations = <String>[];
    var currentWifiName = 'Home';
    final experienceStore = _CatalogPickerExperience();
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.stageManagedProfile' || call.method == 'runtimeEngine.connect') {
        nativeMutations.add(call.method);
      }
      return {'phase': 'initialized', 'coreVersion': '1.2.10',
        'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true};
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _Bootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: experienceStore, themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
      currentWifiProbe: () async => PokrovWifiNetworkStatus(
        connected: true, name: currentWifiName, permissionRequired: false, reason: null),
    )));
    await tester.pumpAndSettle();
    await _openRules(tester);
    await tester.pumpAndSettle();
    final advanced = find.byKey(const ValueKey('rules-advanced-toggle'));
    dynamic rules() => tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'));
    final previousMode = rules().selectedRouteMode;
    await tester.tap(find.text('Всё через POKROV'));
    await tester.pumpAndSettle();
    expect(rules().selectedRouteMode, previousMode, reason: 'the UI draft must wait for Apply');
    await _saveSettings(tester);
    await tester.pumpAndSettle();
    expect(rules().selectedRouteMode, RouteMode.fullTunnel);
    expect(experienceStore.saved.firstRouteScopeMode, RouteMode.fullTunnel);
    expect(nativeMutations, isEmpty, reason: 'changing a stopped connection must not start it');
    await Scrollable.ensureVisible(tester.element(advanced), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final auto = find.byKey(const ValueKey('rules-untrusted-wifi-auto-connect'));
    bool autoValue() => (tester.widget(auto) as dynamic).value as bool;
    void externalAuto(bool value) => rules().onRoutingPreferencesChanged(
      (rules().routingPreferences as PokrovRoutingPreferences).copyWith(autoConnectOnUntrustedWifi: value));
    expect(autoValue(), isFalse);
    externalAuto(true);
    await tester.pumpAndSettle();
    expect(autoValue(), isTrue);
    externalAuto(false);
    await tester.pumpAndSettle();
    await tester.ensureVisible(auto);
    await tester.pumpAndSettle();
    await tester.tap(auto);
    await tester.pumpAndSettle();
    expect(autoValue(), isTrue);
    expect(experienceStore.saved.routingPreferences.autoConnectOnUntrustedWifi, isFalse);
    expect(find.byKey(const ValueKey('rules-change-summary')), findsOneWidget);
    expect(find.byKey(const ValueKey('rules-apply-changes')), findsOneWidget);
    final dynamic dns = tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_DnsAndLanCard'));
    dns.onChanged((dns.preferences as PokrovRoutingPreferences).copyWith(dnsPreset: PokrovDnsPreset.cloudflare));
    await tester.pumpAndSettle();
    externalAuto(false);
    await tester.pumpAndSettle();
    expect(autoValue(), isFalse);
    expect(experienceStore.saved.routingPreferences.autoConnectOnUntrustedWifi, isFalse);
    final dynamic pendingDns = tester.widget(find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_DnsAndLanCard'));
    expect((pendingDns.preferences as PokrovRoutingPreferences).dnsPreset, PokrovDnsPreset.cloudflare);
    final summary = find.byKey(const ValueKey('rules-change-summary'));
    expect(summary, findsOneWidget);
    expect(find.descendant(of: summary, matching: find.textContaining('Cloudflare', findRichText: true)), findsOneWidget);
    final detectWifi = find.byKey(const ValueKey('rules-trusted-wifi-detect'));
    for (final name in ['Home', 'home', ' Home']) {
      currentWifiName = name;
      await tester.ensureVisible(detectWifi);
      await tester.pumpAndSettle();
      await tester.tap(detectWifi);
      await tester.pumpAndSettle();
    }
    expect(experienceStore.saved.routingPreferences.trustedWifiNames, isEmpty);
    await _saveSettings(tester);
    expect(experienceStore.saved.routingPreferences.dnsPreset, PokrovDnsPreset.cloudflare);
    expect(experienceStore.saved.routingPreferences.trustedWifiNames, [' Home', 'home', 'Home']);
    expect(nativeMutations, isEmpty);
    rules().onRouteModeSelected(RouteMode.selectiveServices);
    await tester.pumpAndSettle();
    final displayedRules = tester.widget<ui.RulesScreen>(find.byType(ui.RulesScreen));
    expect(displayedRules.data.selectedId, RouteMode.selectiveServices.name);
    expect(displayedRules.data.appliedId, RouteMode.fullTunnel.name);
    await tester.scrollUntilVisible(find.text('Только выбранные сервисы'), -400, scrollable: find.descendant(
      of: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_RulesSection'),
      matching: find.byType(Scrollable)).first);
    await tester.pumpAndSettle();
    expect(find.text('Защищённый маршрут только для выбранных сервисов. Остальное — напрямую.'), findsOneWidget);
    expect(find.text('Российские сервисы работают напрямую, остальное через POKROV VPN.'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Selective first open uses trial access with Smart Access off and no prepared profile', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final result = (await tester.runAsync(_pickerCatalog))!;
    final known = _CatalogPickerBootstrapper(result);
    await _openPicker(tester, known);
    expect(find.text('Fixture service'), findsOneWidget,
      reason: tester.widgetList<Text>(find.textContaining('Не удалось обновить каталог'))
          .map((text) => text.data).join('; '));
    expect(known.subscriptionReads, 1, reason: 'known authenticated trial does not need another access read');
    expect(known.catalogReads, 1);
    expect(find.textContaining('Не удалось обновить каталог'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    final cold = _CatalogPickerBootstrapper(result, coldAccess: true);
    await _openPicker(tester, cold);
    expect(cold.subscriptionReads, 2, reason: 'unknown startup access is read normally by the picker');
    expect(cold.catalogReads, 1);
    expect(find.text('Fixture service'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('Selective picker labels a native Snapshot timeout separately from catalog delivery', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final result = (await tester.runAsync(_pickerCatalog))!;
    final bootstrapper = _CatalogPickerBootstrapper(result);
    await _openPicker(tester, bootstrapper, holdNativeSnapshot: true);
    await tester.pump(const Duration(seconds: 3));
    expect(bootstrapper.catalogReads, 1);
    expect(find.textContaining('Модуль подключения: timeout.'), findsOneWidget,
      reason: tester.widgetList<Text>(find.textContaining('Не удалось обновить каталог'))
          .map((text) => text.data).join('; '));
    expect(find.textContaining('Каталог: timeout.'), findsNothing);
    expect(find.text('Каталог недоступен'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  test('Android foreground network context changes use authorized cache before a hanging API', () async {
    final runtime = _Runtime()..supportsCandidates = true..captivePortal = false..pendingHandoffEgress = true;
    final bootstrapper = _CachedBootstrapper();
    final manager = _manager(runtime, bootstrapper,
        currentWifiProbe: () async => _foregroundWifi(runtime));
    addTearDown(manager.dispose);
    await manager.connect();
    final resolutionsBefore = bootstrapper.resolutions.length;
    bootstrapper.gate = Completer<void>();
    addTearDown(() => bootstrapper.gate!.complete());
    runtime.candidateContext = 'context-b'; // Same selection/cache key, new native epoch.
    await manager.refresh().timeout(const Duration(seconds: 1));
    expect(bootstrapper.resolutions, hasLength(resolutionsBefore),
        reason: 'an uplink change must not wait for the API before trying an authorized saved route');
    expect(runtime.handoffCalls, 1);
    expect(manager.presentation.isVerified, isTrue);
    expect(runtime.handoffProfiles.single, _candidates.first.candidateRef);
    expect(runtime.connectCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(runtime.probeContexts.last, 'context-b');
    await manager.refresh();
    expect(runtime.handoffCalls, 1, reason: 'one replacement per native context');
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(
        pauseOnTrustedWifi: true, trustedWifiNames: ['Cafe']));
    runtime.candidateContext = 'context-trusted';
    await manager.refresh();
    expect(runtime.handoffCalls, 1, reason: 'trusted Wi-Fi pauses before any network handoff');
    expect(runtime.calls, contains('disconnect'));
    expect(runtime.phase, RuntimePhase.configStaged);
  });

  test('Android foreground network stop supersedes an in-flight context observation', () async {
    final runtime = _Runtime()..supportsCandidates = true..captivePortal = false;
    final manager = _manager(runtime, _Bootstrapper(catalog: true),
        currentWifiProbe: () async => _foregroundWifi(runtime));
    addTearDown(manager.dispose);
    await manager.connect();
    final gate = Completer<RuntimeCandidateNetwork>();
    runtime.nextNetworkRead = gate;
    final observation = manager.refresh();
    await runtime.networkReadEntered.future;
    await manager.disconnect();
    gate.complete(const RuntimeCandidateNetwork(selectionKey: 'network-a', contextRef: 'context-b',
        networkAvailable: true, captivePortal: false));
    await observation;
    expect(runtime.handoffCalls, 0);
    expect(runtime.phase, RuntimePhase.configStaged);
  });

  test('Android foreground network untrusted Wi-Fi starts once through authorized owner flow', () async {
    final runtime = _Runtime()..captivePortal = false;
    final policies = <bool>[];
    var permissionExplanations = 0;
    final manager = _manager(runtime, _Bootstrapper(),
        currentWifiProbe: () async => _foregroundWifi(runtime),
        authorizeAndroid: () async { permissionExplanations++; return false; },
        foregroundConnectPolicy: (_, __, active) async { policies.add(active); return true; });
    addTearDown(manager.dispose);
    manager.markExperienceLoaded();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true));
    await manager.refresh();
    expect(runtime.connectCalls, 1);
    expect(policies, [true, false]);
    expect(permissionExplanations, 0);
    await manager.disconnect();
    runtime.candidateContext = 'context-b';
    await manager.refresh();
    expect(runtime.connectCalls, 1, reason: 'stop suppresses even a new context on the same physical key');
    runtime.candidateKey = 'network-b';
    runtime.candidateContext = 'context-c';
    await manager.refresh();
    expect(runtime.connectCalls, 2);
  });

  test('Trusted Wi-Fi keeps Home and home distinct during automatic connection and pause', () async {
    final runtime = _Runtime()..captivePortal = false;
    var name = 'home';
    final manager = _manager(runtime, _Bootstrapper(),
        currentWifiProbe: () async => _foregroundWifi(runtime, name: name),
        foregroundConnectPolicy: (_, __, ___) async => true);
    addTearDown(manager.dispose);
    manager.markExperienceLoaded();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(
        autoConnectOnUntrustedWifi: true, pauseOnTrustedWifi: true, trustedWifiNames: ['Home']));
    await manager.refresh();
    expect(runtime.connectCalls, 1, reason: 'home is not the trusted SSID Home');
    name = 'Home';
    await manager.refresh();
    expect(runtime.calls, contains('disconnect'), reason: 'the exact trusted SSID pauses the tunnel');
    expect(_foregroundWifi(runtime, name: ' Home').matches(['Home']), isFalse);
    expect(PokrovRoutingPreferences.fromJson(const PokrovRoutingPreferences.defaults()
        .copyWith(trustedWifiNames: ['Home', 'home', ' Home']).toJson()).trustedWifiNames,
        ['Home', 'home', ' Home']);
  });

  test('Trusted Wi-Fi observation follows a pause rule disabled while its SSID read is pending', () async {
    final runtime = _Runtime();
    final wifiEntered = Completer<void>();
    final wifi = Completer<PokrovWifiNetworkStatus>();
    final manager = _manager(runtime, _Bootstrapper(), currentWifiProbe: () {
      if (!wifiEntered.isCompleted) wifiEntered.complete();
      return wifi.future;
    });
    addTearDown(manager.dispose);
    await manager.connect();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(
        pauseOnTrustedWifi: true, trustedWifiNames: ['Home']));
    final resuming = manager.resume();
    await wifiEntered.future;
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults());
    wifi.complete(_foregroundWifi(runtime, name: 'Home'));
    await resuming;

    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.snapshot?.phase, RuntimePhase.running);
  });

  test('Trusted Wi-Fi does not confirm pause or applied rules while the native guard remains', () async {
    final runtime = _Runtime();
    final experience = _ExperienceStore();
    final manager = _manager(runtime, _Bootstrapper(), experienceStore: experience,
        currentWifiProbe: () async => _foregroundWifi(runtime, name: 'Home'));
    addTearDown(manager.dispose);
    await manager.connect();
    runtime.restoredHandoffGuard = true;
    final preferences = const PokrovRoutingPreferences.defaults().copyWith(
        pauseOnTrustedWifi: true, trustedWifiNames: ['Home']);
    manager.setRoutingPreferences(preferences);

    expect(await manager.applyRoutingPreferences(preferences), isFalse);
    expect(manager.snapshot?.protectionRetained, isTrue);
    expect(manager.headline, contains('не подтверждено'));
    expect(experience.saved.protectionEvents.where((event) => event.kind == 'trusted_wifi_pause'), isEmpty);
    expect(runtime.handoffCalls, 0, reason: 'a failed trusted-network stop cannot start a replacement');
    expect(runtime.connectCalls, 1);

    runtime.restoredHandoffGuard = false;
    await manager.disconnect();
    expect(manager.retainsProtection, isFalse);
  });

  test('Android foreground network policy skips disabled trusted unknown captive and unauthorized Wi-Fi', () async {
    final runtime = _Runtime()..captivePortal = false;
    var wifi = _foregroundWifi(runtime);
    var admissions = 0;
    final manager = _manager(runtime, _Bootstrapper(), currentWifiProbe: () async => wifi,
        foregroundConnectPolicy: (_, __, ___) async { admissions++; return true; });
    addTearDown(manager.dispose);
    manager.markExperienceLoaded();
    await manager.refresh(); // Default false.
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(
        autoConnectOnUntrustedWifi: true, trustedWifiNames: ['Cafe']));
    await manager.refresh();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true));
    wifi = _foregroundWifi(runtime, name: null);
    await manager.refresh();
    wifi = _foregroundWifi(runtime, eligible: false);
    await manager.refresh();
    wifi = _foregroundWifi(runtime, foreground: false);
    await manager.refresh();
    wifi = _foregroundWifi(runtime);
    runtime.captivePortal = true;
    await manager.refresh();
    expect(runtime.connectCalls, 0);
    expect(admissions, 0);
  });

  test('Android foreground network stale policy admission cannot start after explicit stop', () async {
    final runtime = _Runtime()..captivePortal = false;
    final admitted = Completer<void>();
    final release = Completer<bool>();
    final policies = <bool>[];
    final manager = _manager(runtime, _Bootstrapper(), currentWifiProbe: () async => _foregroundWifi(runtime),
        foregroundConnectPolicy: (_, __, active) async {
          policies.add(active);
          if (!active) return true;
          admitted.complete();
          return release.future;
        });
    addTearDown(manager.dispose);
    manager.markExperienceLoaded();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true));
    final observation = manager.refresh();
    await admitted.future;
    final stopped = manager.disconnect();
    release.complete(true);
    await Future.wait([observation, stopped]);
    expect(runtime.connectCalls, 0);
    expect(policies, [true, false], reason: 'superseded accepted policy is always cleared');
  });

  test('Android foreground network auth denial never admits a native connect', () async {
    final runtime = _Runtime()..captivePortal = false;
    final bootstrapper = _Bootstrapper()..failure = const BootstrapFailure('access denied', statusCode: 403);
    final policies = <bool>[];
    final manager = _manager(runtime, bootstrapper, currentWifiProbe: () async => _foregroundWifi(runtime),
        foregroundConnectPolicy: (_, __, active) async { policies.add(active); return true; });
    addTearDown(manager.dispose);
    manager.markExperienceLoaded();
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true));
    await manager.refresh();
    expect(runtime.connectCalls, 0);
    expect(policies, [true, false]);
  });

  TransportCandidate germanRoute(String node, int priority, {String? bridge, String country = 'DE',
      String profile = 'legacy_reality_fallback'}) => TransportCandidate(
    candidateRef: '$node:$profile${bridge == null ? '' : ':bridge_$bridge'}',
    profileRef: profile, nodeCode: node, countryCode: country, bridgeId: bridge,
    protocol: 'vless', transport: 'tcp', protection: 'reality', priority: priority, network: 'tcp',
    flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
    platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {});

  for (final scenario in ['prepare', 'switch', 'auto', 'restored', 'network', 'last-check', 'stop', 'changed']) {
    test('isolation handoff rechecks the live session and matching exit: $scenario', () async {
      final original = germanRoute('de', 0);
      final reserve = germanRoute('de2', 2);
      final foreign = germanRoute('nl', 1, country: 'NL');
      final cache = _ContinuityBootstrapper()..alreadyProven = true;
      final preparing = scenario == 'prepare';
      final country = scenario == 'auto' ? '' : 'DE';
      final runtime = _RecoveryRuntime(hostPlatform: preparing ? HostPlatform.windows : HostPlatform.android)
        ..supportsCandidates = true..profileDigest = 'a' * 64;
      final manager = _manager(runtime, cache, authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      cache.cachedCatalog = TransportCandidateCatalog(revision: 'cached', selectedCandidateRef: original.candidateRef,
          candidates: [original, foreign, reserve]);
      final inputs = ManagedProfileCacheInputs(hostPlatform: runtime.hostPlatform,
          routeMode: RouteMode.fullTunnel, preferredCountryCode: country);
      final materials = await cache.loadCachedManagedCandidateProfiles(inputs,
          candidateRefs: {reserve.candidateRef, foreign.candidateRef});
      final row = materials[reserve.candidateRef]!;
      cache.initial = (rebootCountry: '', switchAfter: preparing ? 180 : 0, profile: row.copyWith(candidateMaterials: materials));
      manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
          preferredCountryCode: country, firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
      await manager.connect();
      if (preparing) {
        await Future<void>.delayed(Duration.zero);
        expect(cache.cached, [reserve.candidateRef]);
        expect(cache.requested, [('de', 'DE')]);
        expect(runtime.handoffCalls, 0);
        expect(manager.materialCandidate?.nodeCode, 'de');
        return;
      }
      await cache.confirmed.future.timeout(const Duration(seconds: 2));
      expect(cache.requested, [('de', country), ('de', country)]);
      expect(runtime.handoffCalls, 0);
      expect(runtime.probedPayloads.last.materialCandidateRef, reserve.candidateRef);
      if (scenario == 'network') runtime.candidateContext = 'new-network';
      if (scenario == 'last-check') runtime.changeAfterReads = 1;
      if (scenario == 'stop') await manager.disconnect();
      cache.reply.complete(switch (scenario) {
        'restored' => null,
        'changed' => (rebootCountry: '', switchAfter: 0, profile: row.copyWith(candidateMaterials: {
          reserve.candidateRef: row.copyWith(configPayload: '{}'),
        })),
        _ => cache.initial,
      });
      await Future<void>.delayed(Duration.zero);
      if (scenario == 'switch' || scenario == 'auto') {
        expect(runtime.handoffProfiles, [reserve.candidateRef], reason: manager.headline);
        expect(cache.cached, [reserve.candidateRef]);
        expect(manager.materialCandidate?.nodeCode, 'de2');
      } else {
        expect(runtime.handoffCalls, 0);
        if (scenario != 'stop') {
          expect(manager.presentation.isVerified, isTrue);
          expect(manager.materialCandidate?.nodeCode, 'de');
        }
      }
      expect(runtime.connectCalls, 1);
    });
  }

  for (final stale in [false, true]) {
    testWidgets('UDP upgrade waits for a tap and rechecks the protected route stale=$stale', (tester) async {
      final bridge = germanRoute('de', 0, bridge: 'lampa');
      final direct = germanRoute('de', 1);
      final other = germanRoute('nl', 2, country: 'NL');
      final routes = [bridge, direct, other];
      final cache = _CachedBootstrapper(bundle: true)
        ..candidates = routes
        ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
            selectedCandidateRef: bridge.candidateRef, candidates: routes)
        ..failure = TimeoutException('offline');
      final runtime = _Runtime()..supportsCandidates = true
        ..profileDigest = 'a' * 64
        ..udpResults.addAll({bridge.candidateRef: false, direct.candidateRef: true, other.candidateRef: true});
      final preferences = _ExperienceStore()..saved =
          const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'DE');
      final manager = _manager(runtime, cache, experienceStore: preferences);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      await tester.runAsync(() async {
        await manager.connect();
        await Future<void>.delayed(Duration.zero);
      });
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.stagedProfile, bridge.candidateRef);
      expect(runtime.handoffCalls, 0);
      expect(runtime.probedPayloads.map((row) => row.profileName), [bridge.candidateRef, direct.candidateRef]);
      await tester.pumpWidget(MaterialApp(theme: ui.pokrovUiTheme(), home: Scaffold(body: manager.udpNotice)));
      expect(find.text('При переключении загрузка может прерваться.'), findsOneWidget);
      if (stale) runtime.udpResults[direct.candidateRef] = false;
      await tester.tap(find.text('Переключиться'));
      await tester.pump(const Duration(seconds: 1));
      expect(runtime.probedPayloads.last.profileName, direct.candidateRef);
      expect(runtime.probedPayloads, hasLength(3));
      expect(runtime.handoffCalls, stale ? 0 : 1);
      expect(runtime.calls, isNot(contains('disconnect')));
      expect(runtime.stagedProfile, stale ? bridge.candidateRef : direct.candidateRef);
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(preferences.saved.preferredCountryCode, 'DE');
      if (!stale) expect(manager.udpNotice, isNull);
      await tester.runAsync(manager.disconnect);
      expect(manager.udpNotice, isNull);
      manager.dispose();
    });
  }

  test('relay catalog upgrade and rollback preserve the saved exit after a 409', () async {
    const base = 'de2:dnstt_vless';
    const physical = '$base:relay_de2';
    for (final (pin, fresh) in [(base, physical), (physical, base)]) {
      final current = TransportCandidate(
        candidateRef: fresh, profileRef: 'dnstt_vless', nodeCode: 'de2',
        countryCode: 'DE', protocol: 'vless', transport: 'dnstt', protection: 'noise',
        priority: 1, network: 'tcp', flow: '', minimumClientRelease: '2.1.3',
        minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: {},
      );
      final api = _Bootstrapper(catalog: true, bundle: true)
        ..candidates = [current]
        ..exactProfileFailure = const BootstrapFailure('Transport candidate unavailable',
            statusCode: 409, operation: 'GET /api/client/profile/managed');
      final runtime = _Runtime()..supportsCandidates = true;
      final store = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: pin);
      final manager = _manager(runtime, api, experienceStore: store);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(store.saved, const {});
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
      expect(runtime.probedPayloads.map((row) => row.profileName), [fresh]);
      expect(store.saved.preferredCandidateRef, pin);
      await manager.disconnect();
    }
  });

  for (final cancelled in [false, true]) {
    test('sole exit reboot keeps the protocol and original country, cancelled=$cancelled', () async {
      final original = germanRoute('es', 0, country: 'ES');
      final other = germanRoute('nl', 2, country: 'NL');
      final incompatible = germanRoute('de', 1, profile: 'other');
      final cache = _ContinuityBootstrapper()..alreadyProven = true;
      final runtime = _RecoveryRuntime(hostPlatform: HostPlatform.android)
        ..supportsCandidates = true..profileDigest = 'a' * 64;
      final notices = <String>[];
      final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
          preferredCountryCode: 'ES', firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel);
      final manager = _manager(runtime, cache, notices: notices, experienceStore: preferences);
      addTearDown(manager.dispose);
      cache.cachedCatalog = TransportCandidateCatalog(revision: 'cached', selectedCandidateRef: original.candidateRef,
          candidates: [original, incompatible, other]);
      final materials = await cache.loadCachedManagedCandidateProfiles(
          ManagedProfileCacheInputs(hostPlatform: runtime.hostPlatform, routeMode: RouteMode.fullTunnel),
          candidateRefs: {incompatible.candidateRef, other.candidateRef});
      final profile = materials[other.candidateRef]!.copyWith(candidateMaterials: materials);
      cache.initial = (rebootCountry: 'ES', switchAfter: 0, profile: profile);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      await manager.connect();
      await cache.confirmed.future.timeout(const Duration(seconds: 2));
      expect(cache.requested, [('es', 'ES'), ('es', 'ES')]);
      expect(runtime.probedPayloads.last.materialCandidateRef, other.candidateRef);
      expect(cache.temporary, isNull);
      cache.reply.complete(cancelled ? (rebootCountry: '', switchAfter: 0, profile: profile) : cache.initial);
      await Future<void>.delayed(Duration.zero);
      expect(runtime.handoffCalls, cancelled ? 0 : 1);
      expect(manager.materialCandidate?.nodeCode, cancelled ? 'es' : 'nl');
      expect(cache.temporary?.preferredCountryCode, cancelled ? isNull : 'NL');
      expect(notices.any((text) => text.contains('через Нидерланды')), !cancelled);
      expect(preferences.saved.preferredCountryCode, 'ES');
      await manager.disconnect();
      await manager.connect();
      expect(manager.materialCandidate?.nodeCode, 'es');
      await manager.disconnect();
    });
  }

  for (final scenario in ['bridge', 'node', 'incompatible', 'unknown']) {
    test('cold reboot with a manual selection preserves the ingress and protocol: $scenario', () async {
      final direct = scenario == 'node';
      final original = germanRoute('es', 0, country: 'ES', bridge: direct ? null : 'lampa');
      final matching = germanRoute('nl', 3, country: 'NL', bridge: direct ? null : 'mini');
      final alternatives = [
        germanRoute('de', 1, bridge: direct ? 'lampa' : null),
        germanRoute('de2', 2, bridge: direct ? null : 'lampa', profile: 'other'),
        if (scenario != 'incompatible') matching,
      ];
      final cache = _CachedBootstrapper(bundle: true)
        ..cacheAvailable = scenario != 'unknown'
        ..cachedCatalog = TransportCandidateCatalog(revision: 'previous', selectedCandidateRef: original.candidateRef,
            candidates: [original])
        ..candidates = alternatives
        ..rebootingNode = 'es';
      final runtime = _Runtime(hostPlatform: direct ? HostPlatform.windows : HostPlatform.android)
        ..supportsCandidates = true;
      final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced, preferredNodeCode: direct ? 'es' : '',
          preferredCandidateRef: direct ? '' : original.candidateRef);
      final notices = <String>[];
      final manager = _manager(runtime, cache, experienceStore: preferences, notices: notices,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      await manager.connect();
      if (scenario == 'incompatible' || scenario == 'unknown') {
        expect(runtime.probedPayloads, isEmpty);
        expect(runtime.connectCalls, 0);
        expect(notices.any((text) => text.contains('вы подключены')), isFalse);
        expect(manager.headline, contains('Сервер перезагружается'));
        return;
      }
      expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
      expect(runtime.probedPayloads.map((row) => row.profileName), [matching.candidateRef]);
      expect(cache.resolutions.last.selected, matching.candidateRef);
      expect(runtime.stagedProfile, matching.candidateRef);
      expect(notices.where((text) => text.contains('через Нидерланды')), hasLength(1));
      expect(preferences.saved.preferredCandidateRef, direct ? '' : original.candidateRef);
      expect(preferences.saved.preferredNodeCode, direct ? 'es' : '');
      await manager.disconnect();
      cache.rebootingNode = null;
      cache.candidates = [original, ...alternatives];
      await manager.connect();
      expect(runtime.stagedProfile, original.candidateRef);
      await manager.disconnect();
    });
  }

  for (final reboot in [false, true]) {
    test('temporary country change needs a tap unless the sole exit is rebooting ($reboot)', () async {
      final original = germanRoute('es', 0, country: 'ES');
      final other = germanRoute('nl', 1, country: 'NL');
      final service = _Bootstrapper(catalog: true, bundle: true)
        ..candidates = [original, other]
        ..rebootingCountry = reboot ? 'ES' : null;
      final runtime = _Runtime()..supportsCandidates = true..failedProbeProfiles.add(original.candidateRef);
      final preferences = _ExperienceStore()..saved =
          const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'ES');
      final manager = _manager(runtime, service, experienceStore: preferences);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({
        'countries': [
          {'code': 'DE', 'cities': [{'code': 'de', 'latencyMs': 10}]},
          {'code': 'NL', 'cities': [{'code': 'nl', 'latencyMs': 40}]},
        ],
        'serverStatuses': [{'code': 'de', 'status': 'maintenance', 'selectable': false}],
      }));
      await manager.connect();
      if (!reboot) {
        expect(manager.status.phase, ConnectionPhase.actionRequired);
        expect(runtime.probedPayloads.map((row) => row.profileName), [original.candidateRef]);
        final offer = manager.routeAlternative!;
        expect(offer.label, 'Подключиться через Нидерланды');
        await offer.connect();
        await offer.connect(); // A second tap on the stale card does nothing.
      }
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.connectCalls, 1);
      expect(service.requestedCountries, ['ES', 'NL']);
      expect(runtime.stagedProfile, other.candidateRef);
      expect(manager.routeAlternative, isNull);
      service.rebootingCountry = null;
      runtime.failedProbeProfiles.clear();
      await manager.reconnect();
      expect(service.requestedCountries.last, 'NL');
      expect(runtime.stagedProfile, other.candidateRef);
      expect(preferences.saved.preferredCountryCode, 'ES');
      await manager.disconnect();
      await manager.connect();
      expect(service.requestedCountries.last, 'ES');
      expect(runtime.stagedProfile, original.candidateRef);
      await manager.disconnect();
    });
  }

  test('failed temporary switch before opening locations returns to the saved country', () async {
    final original = germanRoute('es', 0, country: 'ES');
    final other = germanRoute('de', 1);
    final service = _RecoveringAccount()
      ..candidates = [original, other]
      ..rebootingCountry = 'ES';
    service.initialCountries.complete(ClientLocationsCatalog.fromJson({'countries': [
      {'code': 'DE', 'cities': [{'code': 'de'}]},
    ]}));
    final runtime = _Runtime()..supportsCandidates = true..failedProbeProfiles.add(other.candidateRef);
    final preferences = _ExperienceStore()..saved =
        const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'ES');
    final manager = _manager(runtime, service, experienceStore: preferences);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(preferences.saved, const {});
    await manager.connect();
    expect(service.countryReads, 1);
    expect(service.requestedCountries.take(2), ['ES', 'DE']);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    service.rebootingCountry = null;
    await manager.connect();
    expect(service.requestedCountries.last, 'ES');
    expect(manager.status.phase, ConnectionPhase.connected);
    await manager.disconnect();
  });

  for (final protocol in [false, true]) {
    test('live exit failure waits for consent before changing ${protocol ? "protocol" : "country"}', () async {
      final platform = protocol ? HostPlatform.windows : HostPlatform.android;
      final original = germanRoute('de', 0);
      final other = protocol ? _CachedBootstrapper.alternatives.last : germanRoute('nl', 1, country: 'NL');
      final service = _Bootstrapper(catalog: true, bundle: true)..candidates = [original, other];
      final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true..guardPeriodicEgressFailure = true;
      final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced, preferredCountryCode: 'DE',
          preferredCandidateRef: protocol ? original.candidateRef : '');
      final manager = _manager(runtime, service, experienceStore: preferences,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({'countries': [
        {'code': 'NL', 'cities': [{'code': 'nl', 'latencyMs': 40}]},
      ]}));
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.stagedProfile, original.candidateRef);
      final watch = Stopwatch()..start();
      runtime.failedProbeProfiles.add(original.candidateRef);
      runtime.warpEgressFailure = true;
      while ((manager.routeAlternative == null || manager.busy) && watch.elapsed.inSeconds < 6) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(runtime.handoffProfiles, isEmpty);
      expect(runtime.calls, isNot(contains('disconnect')));
      final offer = manager.routeAlternative;
      expect(offer?.label, protocol ? 'Подключиться через Hysteria2' : 'Подключиться через Нидерланды');
      expect(manager.snapshot?.protectionRetained, isTrue);
      await offer!.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.handoffProfiles, [other.candidateRef]);
      expect(runtime.calls, isNot(contains('disconnect')));
      expect(preferences.saved.preferredCountryCode, 'DE');
      expect(preferences.saved.preferredCandidateRef, protocol ? original.candidateRef : '');
      await manager.disconnect();
    });
  }

  test('temporary protocol change stays in the same country and preserves the pin', () async {
    final original = germanRoute('de', 0);
    final alternative = _CachedBootstrapper.alternatives.last;
    final service = _Bootstrapper(catalog: true, bundle: true)
      ..candidates = [original, alternative];
    final runtime = _Runtime()..supportsCandidates = true..failedProbeProfiles.add(original.candidateRef);
    final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: original.candidateRef);
    final manager = _manager(runtime, service, experienceStore: preferences);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(preferences.saved, const {});
    await manager.connect();
    expect(runtime.probedPayloads.map((row) => row.profileName), [original.candidateRef]);
    final offer = manager.routeAlternative!;
    expect(offer.label, 'Подключиться через Hysteria2');
    await offer.connect();
    expect(runtime.stagedProfile, alternative.candidateRef);
    expect(service.requestedCountries.last, 'DE');
    expect(preferences.saved.preferredCandidateRef, original.candidateRef);
    await manager.disconnect();
    runtime.failedProbeProfiles.clear();
    await manager.connect();
    expect(runtime.stagedProfile, original.candidateRef);
    await manager.disconnect();

    // A retired pin is absent from the fresh catalog after the API returns 409.
    service.candidates = [alternative];
    service.exactProfileFailure = const BootstrapFailure('Transport candidate unavailable',
        statusCode: 409, operation: 'GET /api/client/profile/managed');
    await manager.connect();
    expect(manager.routeAlternative?.label, 'Подключиться через Hysteria2');
    service.exactProfileFailure = null;
    await manager.routeAlternative!.connect();
    expect(runtime.stagedProfile, alternative.candidateRef);
    await manager.disconnect();
  });

  for (final offline in [false, true]) {
    test('manual German bridge recovers through Boost and resets after stop offline=$offline', () async {
      final primary = germanRoute('de', 5, bridge: 'lampa');
      final second = germanRoute('de2', 3, bridge: 'rf2');
      final boost = germanRoute('xb', 4, bridge: 'mini');
      final routes = [
        germanRoute('nl', 0, country: 'NL', bridge: 'mini'), germanRoute('de2', 1),
        germanRoute('xb', 2, bridge: 'mini', profile: 'other'), second, boost, primary,
      ];
      final cache = _CachedBootstrapper(bundle: true)
        ..candidates = routes
        ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
            selectedCandidateRef: primary.candidateRef, candidates: routes)
        ..cacheAvailable = offline;
      if (offline) cache.failure = TimeoutException('offline');
      final runtime = _Runtime(hostPlatform: offline ? HostPlatform.windows : HostPlatform.android)
        ..supportsCandidates = true
        ..failedProbeProfiles.addAll([primary.candidateRef, second.candidateRef]);
      final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: primary.candidateRef);
      final manager = _manager(runtime, cache, experienceStore: preferences,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      manager.restoreConnectionPreferences(preferences.saved, const {});
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.probedPayloads.first.profileName, primary.candidateRef);
      expect(runtime.probedPayloads.map((row) => row.profileName),
          everyElement(isIn([primary.candidateRef, second.candidateRef, boost.candidateRef])));
      expect(runtime.stagedProfile, boost.candidateRef);
      expect(preferences.saved.preferredCandidateRef, primary.candidateRef);
      await manager.disconnect();
      runtime.failedProbeProfiles.clear();
      runtime.probedPayloads.clear();
      await manager.connect();
      expect(runtime.stagedProfile, primary.candidateRef);
      expect(runtime.probedPayloads.map((row) => row.profileName), [primary.candidateRef]);
      await manager.disconnect();

      if (!offline) {
        // The API now lists only the backup. The old catalog describes the
        // manual choice, but no retired material may be probed.
        cache.cacheAvailable = true;
        cache.candidates = [routes[1], routes[2], boost];
        cache.exactProfileFailure = const BootstrapFailure('Transport candidate unavailable',
            statusCode: 409, operation: 'GET /api/client/profile/managed');
        runtime.probedPayloads.clear();
        await manager.connect();
        expect(manager.status.phase, ConnectionPhase.connected);
        expect(runtime.probedPayloads.map((row) => row.profileName), [boost.candidateRef]);
        expect(cache.requestedCountries.last, 'DE');
        expect(preferences.saved.preferredCandidateRef, primary.candidateRef);
        await manager.disconnect();

        cache.cachedCatalog = TransportCandidateCatalog(revision: 'cached',
            selectedCandidateRef: boost.candidateRef, candidates: cache.candidates);
        cache.alreadyProven = true;
        cache.failure = TimeoutException('offline');
        runtime.probedPayloads.clear();
        await manager.connect();
        expect(manager.status.phase, ConnectionPhase.connected);
        expect(runtime.probedPayloads.map((row) => row.profileName), [boost.candidateRef]);
        expect(preferences.saved.preferredCandidateRef, primary.candidateRef);
        await manager.disconnect();
      }
    });
  }

  test('manual exit replaces only the server and never silently switches to a bridge', () async {
    final original = germanRoute('xb', 2);
    final replacement = germanRoute('de2', 1);
    final bootstrap = _Bootstrapper(catalog: true, bundle: true)
      ..candidates = [germanRoute('de', 0, bridge: 'mini'), replacement, original];
    final runtime = _Runtime()..supportsCandidates = true..failedProbeProfiles.add(original.candidateRef);
    final preferences = _ExperienceStore()..saved = const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: PokrovInterfaceMode.advanced, preferredNodeCode: original.nodeCode);
    final manager = _manager(runtime, bootstrap, experienceStore: preferences);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(preferences.saved, const {});
    await manager.connect();
    expect(runtime.probedPayloads.map((row) => row.profileName), [original.candidateRef, replacement.candidateRef]);
    expect(runtime.stagedProfile, replacement.candidateRef);
    expect(preferences.saved.preferredNodeCode, original.nodeCode);
    await manager.disconnect();
  });

  test('restore migrates legacy node pins while Advanced candidate pins survive restart', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bridge = TransportCandidate(candidateRef: 'de:bridge', profileRef: 'bridge', nodeCode: 'de',
      countryCode: 'DE', protocol: 'vless', transport: 'tcp', protection: 'reality',
      priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.5.0',
      minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: const {}, bridgeId: 'mini');
    final bootstrapper = _Bootstrapper(catalog: true, warpEnabled: true)
      ..candidates = [bridge, for (final candidate in _candidates) TransportCandidate(
        candidateRef: candidate.candidateRef, profileRef: candidate.profileRef,
        nodeCode: candidate.nodeCode, countryCode: candidate.countryCode,
        protocol: candidate.protocol, transport: candidate.transport, protection: candidate.protection,
        priority: candidate.priority + 1, network: candidate.network, flow: candidate.flow,
        minimumClientRelease: candidate.minimumClientRelease, minimumCoreRelease: candidate.minimumCoreRelease,
        platforms: candidate.platforms, requiredFeatures: candidate.requiredFeatures)];
    final experience = _ExperienceStore();
    final manager = _manager(runtime, bootstrapper, experienceStore: experience);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: PokrovInterfaceMode.advanced,
        preferredCountryCode: 'DE', preferredNodeCode: 'ch',
        preferredVariantId: 'ru-spb', preferredCandidateRef: 'ch:legacy',
        favoriteNodeCodes: ['us'], recentNodeCodes: ['ch'], selectedAppIds: ['fixture.app']),
      const {},
    );
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.stagedProfile, bridge.candidateRef);
    expect((experience.saved.preferredCountryCode, experience.saved.preferredNodeCode,
        experience.saved.preferredCandidateRef, experience.saved.preferredVariantId), ('DE', '', '', 'direct'));
    expect(experience.saved.favoriteNodeCodes, ['us']);
    expect(experience.saved.selectedAppIds, ['fixture.app']);
    expect(runtime.stagedPayloads.last.resolvedNodeCode, 'de');
    expect(bootstrapper.requestedCountries, everyElement('DE'));
    expect(manager.transportCatalog?.selected.countryCode, 'DE');
    await manager.disconnect();
    await manager.setInterfaceMode(PokrovInterfaceMode.advanced);
    await manager.setPreferredCandidate(_candidates[2].candidateRef);
    manager.restoreConnectionPreferences(experience.saved, const {});
    final before = bootstrapper.resolutions.length;
    await manager.connect();
    expect(runtime.stagedProfile, _candidates[2].candidateRef);
    expect(bootstrapper.resolutions.skip(before).map((request) => request.selected),
        everyElement(_candidates[2].candidateRef));
    expect(bootstrapper.requestedCountries.last, '');
    runtime.failedProbeProfiles.add(_candidates[2].candidateRef);
    final retryBefore = bootstrapper.resolutions.length;
    await manager.reconnect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(bootstrapper.resolutions.skip(retryBefore).map((request) => request.selected),
        everyElement(_candidates[2].candidateRef));
    await manager.disconnect();
    await manager.setAutomaticLocation();
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.stagedProfile, bridge.candidateRef);
    expect(bootstrapper.requestedCountries.last, '');
    const base = ManagedProfileCacheInputs(hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel);
    const country = ManagedProfileCacheInputs(hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
        preferredCountryCode: 'DE');
    const pinned = ManagedProfileCacheInputs(hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
        preferredCandidateRef: 'de:profile_2');
    expect({base.binding('a', 'i'), country.binding('a', 'i'), pinned.binding('a', 'i')}, hasLength(3));
  });

  for (final (platform, slots) in [(HostPlatform.android, 3), (HostPlatform.windows, 4)]) {
    for (final offline in [false, true]) {
      test('$platform Auto reserves a first-wave UDP probe with cached=$offline', () async {
        final udp = TransportCandidate(candidateRef: 'de:awg31_lab', profileRef: 'awg31_lab',
            nodeCode: 'de', countryCode: 'DE', protocol: 'awg', transport: 'udp',
            protection: 'awg31', priority: 4, network: 'udp', flow: '',
            minimumClientRelease: '1.2.0', minimumCoreRelease: null,
            platforms: _candidates.first.platforms, requiredFeatures: const {});
        final choices = [..._candidates, udp];
        final bootstrapper = _CachedBootstrapper(bundle: true)
          ..candidates = choices
          ..cacheAvailable = offline
          ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
              selectedCandidateRef: choices.first.candidateRef, candidates: choices);
        if (offline) bootstrapper.failure = TimeoutException('managed API unavailable');
        final runtime = _Runtime(hostPlatform: platform)
          ..supportsCandidates = true
          ..failedProbeProtocols.add('vless');
        final manager = _manager(runtime, bootstrapper,
            authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
        addTearDown(manager.dispose);

        await manager.connect();

        expect(runtime.probedProtocols.take(slots), [...List.filled(slots - 1, 'vless'), 'awg'],
            reason: manager.headline);
        expect(runtime.stagedProfile, udp.candidateRef, reason: manager.headline);
        expect(runtime.activeProbes, isEmpty);
      });
    }
  }

  test('Auto stages a bridge-first group only for an admitted direct copy of the same exit', () async {
    final bridge = TransportCandidate(candidateRef: 'de:profile_0:bridge_mini', profileRef: 'profile_0',
        nodeCode: 'de', countryCode: 'DE', protocol: 'vless', transport: 'tcp', protection: 'reality',
        priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.2.0', minimumCoreRelease: null,
        platforms: {HostPlatform.windows}, requiredFeatures: const {}, bridgeId: 'mini');
    final bootstrapper = _StatsBootstrapper(bundle: true)..candidates = [bridge, _candidates.first]
      ..materialConfigPayload = '''{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[
        {"type":"selector","tag":"proxy","outbounds":["via"],"default":"via"},
        {"type":"vless","tag":"via","server":"192.0.2.1","server_port":443,"uuid":"test","detour":"hop","tls":{"enabled":true}},
        {"type":"vless","tag":"exit","server":"192.0.2.1","server_port":443,"uuid":"test","tls":{"enabled":true}},
        {"type":"vless","tag":"hop","server":"192.0.2.2","server_port":443,"uuid":"hop","tls":{"enabled":true}},
        {"type":"direct","tag":"direct"}],"route":{"final":"proxy"}}''';
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true
      ..coreVersion = '1.2.10'
      ..profileDigest = 'a' * 64
      ..profileSource = const RuntimeProfileSource(revision: 'test',
          origin: RuntimeProfileSourceOrigin.managedManifest, protocol: 'vless')
      ..heldProbeProfiles.add(_candidates.first.candidateRef);
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
    final staged = runtime.stagedPayloads.single;
    final rows = jsonDecode(staged.configPayload)['outbounds'] as List;
    final selector = rows.singleWhere((o) => o['tag'] == 'proxy');
    final group = rows.singleWhere((o) => o['tag'] == selector['default']);
    expect(group['type'], 'urltest');
    expect(group['preferred_outbounds'], ['via']);
    expect(group['outbounds'], ['via', 'exit']);
    expect(group['interrupt_exist_connections'], false);
    expect(manager.confirmedConnectionForDiagnostics(manager.snapshot)!.throughBridge, isNull);
    final isolated = runtime.probedPayloads.firstWhere((p) => p.materialCandidate?.bridgeId == 'mini');
    expect(isolated.configPayload, isNot(contains('preferred_outbounds')));
    const manual = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
        preferredNodeCode: 'de', preferredVariantId: 'mini');
    expect(manual.withAutoBridgeReserve(isolated, '1.2.10'), same(isolated));
    const auto = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel);
    expect(auto.withAutoBridgeReserve(isolated, '1.2.3'), same(isolated));
  });

  test('Auto uses the winning material node when the bundle keeps the initial resolved hint', () async {
    final initial = TransportCandidate(candidateRef: 'pl:profile_0', profileRef: 'profile_0',
      nodeCode: 'pl', countryCode: 'PL', protocol: 'vless', transport: 'tcp',
      protection: 'reality', priority: 0, network: 'tcp', flow: '',
      minimumClientRelease: '1.2.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final winner = TransportCandidate(candidateRef: 'de2:profile_1', profileRef: 'profile_1',
      nodeCode: 'de2', countryCode: 'DE', protocol: 'vless', transport: 'tcp',
      protection: 'reality', priority: 1, network: 'tcp', flow: '',
      minimumClientRelease: '1.2.0', minimumCoreRelease: null, bridgeId: 'mini',
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final bootstrapper = _StatsBootstrapper(bundle: true)..candidates = [initial, winner];
    final runtime = _Runtime(hostPlatform: HostPlatform.windows, heldOperation: 'connect')
      ..supportsCandidates = true
      ..profileDigest = 'a' * 64
      ..profileSource = const RuntimeProfileSource(revision: 'test',
          origin: RuntimeProfileSourceOrigin.managedManifest, protocol: 'vless')
      ..heldProbeProfiles.add(initial.candidateRef);
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);

    final connecting = manager.connect();
    await Future.any([runtime.operationEntered.future, connecting]);
    expect(runtime.operationEntered.isCompleted, isTrue,
        reason: bootstrapper.actualReports.toString());
    expect(manager.confirmedConnectionForDiagnostics(manager.snapshot), isNull,
        reason: 'a selected and staged candidate has no active native proof yet');
    runtime.releaseOperation.complete();
    await connecting;

    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.transportCatalog?.selected.nodeCode, 'pl',
        reason: 'the server selection remains the initial catalog choice');
    expect(manager.materialCandidate?.nodeCode, 'de2');
    expect(manager.materialCandidate?.countryCode, 'DE');
    expect(runtime.stagedPayloads.single.resolvedNodeCode, 'de2',
        reason: 'staging and the promoted active location must name the winning material');
    expect(bootstrapper.actualReports.singleWhere((report) => report['runtime_phase'] == 'running')
        ['selected_node_code'], 'de2');
    PokrovDiagnosticsReport report() => PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, confirmedConnection: manager.confirmedConnectionForDiagnostics(manager.snapshot),
      statusLabel: 'connected', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false);
    List<String> labels() => report().evidence.map((item) => item.label).toList();
    expect(labels(), containsAll(['Протокол: VLESS REALITY', 'Подключение: Через мост']));
    for (final private in [winner.candidateRef, winner.bridgeId!, 'a' * 64]) {
      expect(labels().any((label) => label.contains(private)), isFalse);
    }

    final resolutionsBeforeResume = bootstrapper.resolutions.length;
    final runningReportsBeforeResume = bootstrapper.actualReports
        .where((report) => report['runtime_phase'] == 'running').length;
    await manager.resume();
    await manager.readSnapshot();
    expect(labels(), containsAll(['Протокол: VLESS REALITY', 'Подключение: Через мост']),
        reason: 'foreground observation preserves proof of the unchanged active binding');
    expect(runtime.connectCalls, 1);
    expect(bootstrapper.resolutions.length, resolutionsBeforeResume);
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'running'),
        hasLength(runningReportsBeforeResume));

    final previousProof = manager.snapshot;
    runtime.profileDigest = 'b' * 64;
    await manager.resume();
    await manager.readSnapshot();
    expect(manager.confirmedConnectionForDiagnostics(previousProof), isNull,
        reason: 'a healthy snapshot for a different current native profile cannot label the previous winner');
    expect(report().evidence.where((item) => item.key.startsWith('active-')), isEmpty);

    await manager.disconnect();
    final direct = TransportCandidate(candidateRef: 'de2:xhttp', profileRef: 'xhttp',
      nodeCode: 'de2', countryCode: 'DE', protocol: 'vless', transport: 'xhttp',
      protection: 'tls', priority: 0, network: 'tcp', flow: '',
      deliveryEndpointId: 'fixture', endpointGeneration: 1,
      minimumClientRelease: '1.2.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    bootstrapper.candidates = [direct];
    await manager.connect();
    expect(labels(), containsAll(['Протокол: XHTTP TLS', 'Подключение: Напрямую']));
    expect(labels(), isNot(contains('Подключение: Через мост')));
    await manager.disconnect();
    bootstrapper.candidates = [initial];
    runtime.heldProbeProfiles.clear();
    await manager.connect();
    expect(labels(), containsAll(['Протокол: VLESS REALITY', 'Подключение: Не подтверждено']));
    expect(labels(), isNot(contains('Подключение: Напрямую')),
        reason: 'untyped VLESS can select a bridged leaf inside the same native profile');
    expect(report().evidence.singleWhere((item) => item.key == 'active-path').state,
        PokrovDiagnosticEvidenceState.unknown);
    runtime.transportProofPending = true;
    await manager.readSnapshot();
    expect(manager.confirmedConnectionForDiagnostics(manager.snapshot), isNull,
        reason: 'the same digest without current native proof is not confirmed');
  });

  test('Missing network identity survives profile failure without blaming the API', () async {
    final directory = await Directory.systemTemp.createTemp('profile-network-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
        hostPlatform: HostPlatform.windows, directoryResolver: () async => directory);
    final bootstrapper = _StatsBootstrapper()..candidates = [_candidates.first];
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..candidateKey = ''..candidateContext = '';
    final manager = _manager(runtime, bootstrapper, observability: observability,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    await observability.flush();
    final failed = bootstrapper.actualReports.singleWhere((r) => r['runtime_phase'] == 'failed');
    expect((failed['error_code'], failed['failure_kind'], failed['failure_operation']),
        ('CONN-003', 'candidate_network_unavailable', 'managed_profile_refresh'));
    expect(failed['failure_http_status'], isNull);
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '2.3.8', buildNumber: '4327', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs,
    );
    expect(report.supportDiagnosticFields(), containsPair('failure_kind', 'candidate_network_unavailable'));
    expect(report.errorCode, 'CONN-003');
    expect(runtime.connectCalls, 0);
  });

  test('Connect explains a rejected profile and reports only closed failure details', () async {
    const requestId = '11111111-1111-4111-8111-111111111111';
    final directory = await Directory.systemTemp.createTemp('profile-contract-diagnostic-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
        hostPlatform: HostPlatform.android, directoryResolver: () async => directory);
    final bootstrapper = _StatsBootstrapper()
      ..failure = const BootstrapFailure('Не удалось прочитать ответ с настройками VPN. Попробуй подключиться ещё раз.',
        operationalCode: 'API-008', operation: 'GET /api/client/profile/managed?synthetic-private-query=1',
        apiFailureKind: 'response_json_syntax', observedHttpStatus: 200, requestId: requestId);
    final runtime = _Runtime();
    final manager = _manager(runtime, bootstrapper, observability: observability);
    addTearDown(manager.dispose);

    await manager.connect();
    await observability.flush();

    expect(manager.headline, allOf(contains('настройками VPN'), contains('Попробуй подключиться')));
    expect(manager.headline, isNot(contains(requestId)));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(runtime.connectCalls, 0);
    final report = bootstrapper.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
    expect((report['error_code'], report['failure_kind'], report['failure_operation'],
        report['failure_http_status'], report['failure_request_id']),
        ('API-008', 'response_json_syntax', 'managed_profile', 200, requestId));
    expect(jsonEncode(report), isNot(contains('synthetic-private-query')));
    final profile = observability.connectionTimelineBreadcrumbs.lastWhere(
        (event) => event.name == 'app.connection.profile.finished');
    expect((profile.errorCode, profile.prepareReason), ('API-008', 'response_json_syntax'));
    final summary = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '2.3.8', buildNumber: '4327', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs,
    ).supportDiagnosticFields();
    expect(summary, containsPair('failure_kind', 'response_json_syntax'));
    expect(summary, containsPair('error_code', 'API-008'));
    expect(jsonEncode(summary), isNot(contains('synthetic-private-query')));
  });

  test('unexpected connection diagnostics retain only operation type, closed platform codes and application frames', () async {
    final store = _ExperienceStore();
    final bootstrapper = _Bootstrapper()
      ..failure = StateError('synthetic-private-token https://private.example/profile')
      ..failureStack = StackTrace.fromString('''
#0 private (https://private.example/profile?token=synthetic-private-token:1:2)
#1 private (C:/private/customer-profile.dart:3:4)
#2 first (package:pokrov_app_shell/app_first_runtime_bootstrap.dart:123:9)
#3 second (package:pokrov_runtime_engine/runtime_engine.dart:456:2)
#4 third (package:pokrov_app_shell/src/connection/connection_manager.dart:789:2)
''');
    final runtime = _Runtime();
    final manager = _manager(runtime, bootstrapper, experienceStore: store);
    addTearDown(manager.dispose);
    await manager.connect();
    final event = store.saved.protectionEvents.single;
    expect(event.kind, 'connect_unexpected_managed_profile_refresh');
    expect(event.detail, 'managed_profile_refresh: StateError; app_first_runtime_bootstrap.dart:123, runtime_engine.dart:456');
    expect(event.detail.length, lessThanOrEqualTo(180));
    expect(jsonEncode(event.toJson()), isNot(contains('synthetic-private-token')));
    expect(jsonEncode(event.toJson()), isNot(contains('private.example')));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(runtime.connectCalls, 0);

    for (final operation in const [
      ('POST /api/client/smart-access/first-provider-qa/claim', 'qa_claim'),
      ('GET /api/client/profile/managed?selected_node_code=synthetic-private-query', 'managed_profile'),
      ('POST https://private.example/claim?token=synthetic-private-query', null),
    ]) {
      final business = _StatsBootstrapper()..failure = BootstrapFailure('synthetic-private-message',
        operation: operation.$1, operationalCode: 'API-002', apiFailureKind: 'request_socket', osErrorCode: 10013);
      final businessRuntime = _Runtime();
      final directory = operation.$2 == 'qa_claim'
          ? await Directory.systemTemp.createTemp('business-operation-') : null;
      if (directory != null) addTearDown(() => directory.delete(recursive: true));
      final observability = directory == null ? null : await PokrovClientObservability.start(
        hostPlatform: HostPlatform.android, directoryResolver: () async => directory);
      final businessManager = _manager(businessRuntime, business, observability: observability);
      addTearDown(businessManager.dispose);
      await businessManager.connect();
      final report = business.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
      expect(report['failure_operation'], operation.$2);
      expect(report['failure_kind'], 'request_socket');
      expect(report['failure_http_status'], isNull);
      if (observability != null) {
        await observability.flush();
        final terminal = observability.connectionTimelineBreadcrumbs.lastWhere(
          (entry) => entry.name == 'app.connection.attempt.finished');
        expect((terminal.failureKind, terminal.failureOperation), ('request_socket', 'qa_claim'));
        final diagnostics = PokrovDiagnosticsPresenter.fromRuntime(
          hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
          snapshot: businessManager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
          appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
          encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs);
        expect((diagnostics.timelineAttempts.last.failureKind, diagnostics.timelineAttempts.last.failureOperation),
          ('request_socket', 'qa_claim'));
      }
      final encoded = jsonEncode(report);
      for (final private in ['synthetic-private-query', 'synthetic-private-message', 'private.example', '/api/client/']) {
        expect(encoded, isNot(contains(private)));
      }
      expect(businessRuntime.connectCalls, 0);
    }

    final unavailable = _StatsBootstrapper()..failure = const BootstrapFailure(
      'synthetic-private-message', statusCode: 503,
      operation: 'GET /api/client/profile/managed?private=synthetic');
    final unavailableRuntime = _Runtime();
    final unavailableManager = _manager(unavailableRuntime, unavailable);
    addTearDown(unavailableManager.dispose);
    await unavailableManager.connect();
    final unavailableReport = unavailable.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
    expect(unavailableReport['error_code'], 'API-007');
    expect(unavailableReport['failure_operation'], 'managed_profile');
    expect(unavailableReport['failure_http_status'], 503);
    expect(jsonEncode(unavailableReport), isNot(contains('synthetic-private-message')));
    expect(jsonEncode(unavailableReport), isNot(contains('/api/client/')));
    expect(unavailableRuntime.connectCalls, 0);

    final local = _StatsBootstrapper()..failure = const BootstrapFailure(
      'local session unavailable', statusCode: 401);
    final localRuntime = _Runtime();
    final localManager = _manager(localRuntime, local);
    addTearDown(localManager.dispose);
    await localManager.connect();
    final localReport = local.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
    expect(localReport['failure_operation'], isNull);
    expect(localReport['failure_http_status'], isNull);
    expect(localRuntime.connectCalls, 0);

    final catalog = _CatalogFailureBootstrapper();
    final catalogRuntime = _Runtime();
    final catalogManager = _manager(catalogRuntime, catalog);
    addTearDown(catalogManager.dispose);
    catalogManager.selectRouteMode(RouteMode.fullTunnel);
    await catalogManager.connect();
    final catalogReport = catalog.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
    expect(catalogReport['error_code'], 'API-008');
    expect(catalogReport['failure_operation'], 'routing_catalog',
        reason: 'a local RoutingCatalogFailure keeps its owning operation after the BootstrapFailure wrapper');
    expect(catalogManager.status.phase, ConnectionPhase.actionRequired);
    expect(catalogRuntime.connectCalls, 0);

    for (final code in ['runtime_clock_unavailable', 'runtime_busy',
      'network_context_unavailable', 'core_identity_connect_unacknowledged',
      'core_identity_connect_unavailable', 'catalog_native_control_unsupported',
      'invalid_connect_identity', 'invalid_connect_deadline',
      'smart_access_qa_verification_failed', 'profile_payload_invalid', 'synthetic_private_code']) {
      final platformStore = _ExperienceStore();
      final platformBootstrapper = _StatsBootstrapper();
      final platformRuntime = _Runtime(hostPlatform: HostPlatform.windows)
        ..connectFailure = code == 'smart_access_qa_verification_failed'
            ? RoutingCatalogFailure(code) : PlatformException(code: code,
          message: 'synthetic-private-message https://private.example/profile',
          details: {'profile': 'synthetic-private-details'},
          stacktrace: 'synthetic-private-native-stack C:/private/customer-profile.dart:3:4');
      final directory = ['core_identity_connect_unacknowledged', 'profile_payload_invalid', 'synthetic_private_code'].contains(code)
          ? await Directory.systemTemp.createTemp('closed-connect-guard-') : null;
      if (directory != null) addTearDown(() => directory.delete(recursive: true));
      final observability = directory == null ? null : await PokrovClientObservability.start(
        hostPlatform: HostPlatform.windows, directoryResolver: () async => directory);
      final platformManager = _manager(platformRuntime, platformBootstrapper,
        experienceStore: platformStore,
        observability: observability,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(platformManager.dispose);
      await platformManager.connect();

      final platformEvent = platformStore.saved.protectionEvents.singleWhere(
        (event) => event.kind == 'connect_unexpected_core_connect');
      final failedReport = platformBootstrapper.actualReports.singleWhere(
        (report) => report['runtime_phase'] == 'failed');
      final permitted = code != 'synthetic_private_code';
      expect(platformEvent.detail, startsWith('core_connect: ${code == 'smart_access_qa_verification_failed' ? 'RoutingCatalogFailure' : 'PlatformException'}${permitted ? ' ($code)' : ''}'));
      expect(platformEvent.detail.length, lessThanOrEqualTo(180));
      expect(failedReport['failure_kind'], permitted ? code : 'connect_unexpected');
      expect(failedReport['failure_operation'], 'core_connect');
      expect(failedReport['error_code'], OperationalFailureMapper.connection(permitted ? code : null));
      if (observability != null) {
        await observability.flush();
        final terminal = observability.connectionTimelineBreadcrumbs.lastWhere(
          (entry) => entry.name == 'app.connection.attempt.finished');
        expect((terminal.failureKind, terminal.failureOperation), (permitted ? code : null, 'core_connect'));
        expect(terminal.errorCode, OperationalFailureMapper.connection(permitted ? code : null));
        final report = PokrovDiagnosticsPresenter.fromRuntime(
          hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
          snapshot: platformManager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
          appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
          encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs);
        expect((report.timelineAttempts.last.failureKind, report.timelineAttempts.last.failureOperation),
          (permitted ? code : null, 'core_connect'));
        if (code == 'profile_payload_invalid') {
          expect(OperationalFailureMapper.connection(code), 'CONN-005');
        }
      }
      final recorded = jsonEncode([platformEvent.toJson(), failedReport]);
      for (final private in ['synthetic_private_code', 'synthetic-private-message',
        'synthetic-private-details', 'synthetic-private-native-stack', 'private.example', 'customer-profile.dart']) {
        expect(recorded, isNot(contains(private)));
      }
      expect(platformManager.status.phase, ConnectionPhase.actionRequired);
      expect(platformRuntime.connectCalls, 1);
    }
  });

  test('offline invitation cold restart uses ordinary guards without HTTP before verified Connect', () async {
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(<String, String>{});
    final directory = await Directory.systemTemp.createTemp('pokrov-invitation-connect-');
    addTearDown(() async {
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
    });
    final vector = jsonDecode(await File('test/fixtures/offline-invitation.v1.vector.json').readAsString()) as Map<String, dynamic>;
    final body = vector['request']['payload'] as Map;
    List<int> hex(String value) => [for (var i = 0; i < value.length; i += 2)
      int.parse(value.substring(i, i + 2), radix: 16)];
    final seeds = vector['seeds'] as Map;
    final issuer = await Ed25519().newKeyPairFromSeed(hex(seeds['issuer_private_hex'] as String));
    final trust = OfflineInvitationTrust(audience: 'production', issuerPublicKeys: {
      vector['envelope']['key_id'] as String: base64Url.encode((await issuer.extractPublicKey()).bytes).replaceAll('=', ''),
    });
    var now = DateTime.fromMillisecondsSinceEpoch((vector['envelope']['issued_at'] as int) * 1000 + 1000, isUtc: true);
    OfflineInvitationReceiver receiver() => OfflineInvitationReceiver(trust: trust, clock: () => now);
    final preparedReceiver = receiver();
    await preparedReceiver.createRequest(installId: body['install_id'] as String, platform: 'android', consent: true,
      clientRelease: body['client_release'] as String, coreRelease: body['core_release'] as String,
      runtimeFeatures: (body['runtime_features'] as List).cast<String>(), routeMode: 'full_tunnel',
      operationIsCurrent: () => true,
      proofKeyPair: await Ed25519().newKeyPairFromSeed(hex(seeds['proof_private_hex'] as String)),
      deliveryKeyPair: await X25519().newKeyPairFromSeed(hex(seeds['delivery_private_hex'] as String)),
      nonce: base64Url.decode(base64Url.normalize(body['request_nonce'] as String)));
    final stateFile = File('${directory.path}/app-first-session-android.json');
    await stateFile.writeAsString(jsonEncode({'schema_version': 1, 'install_id': body['install_id'],
      'account_id': '', 'profile_revision': '', 'managed_manifest_path': '/api/client/profile/managed'}));
    final secrets = MemoryAppFirstSessionSecretStore();
    final runtime = _Runtime()..supportsCandidates = true..coreVersion = '1.2.9';
    var prematureClientConstructions = 0;
    AppFirstRuntimeBootstrapper bootstrapper(OfflineInvitationReceiver recipient) => AppFirstRuntimeBootstrapper(
      supportDirectoryResolver: () async => directory, sessionSecretStore: secrets,
      invitationReceiver: recipient, httpClientFactory: () {
        if (!runtime.value(runtime.phase).isCleanlyHealthy) prematureClientConstructions++;
        throw StateError('synthetic API unavailable');
      });
    final importer = bootstrapper(preparedReceiver);
    final features = RuntimeTransportFeature.values.toSet();
    final packet = canonicalInvitationJson(vector['envelope']);
    await importer.importOfflineInvitation(hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
      packet: packet, runtimeFeatures: features, coreRelease: '1.2.9', operationIsCurrent: () => true);
    final pendingMetadata = await stateFile.readAsString();
    final cold = bootstrapper(receiver());
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel);
    // First cold caller is the existing reporter, not a manual slot preload.
    await cold.reportRuntimeStats(hostPlatform: HostPlatform.android, runtimePhase: 'failed', connected: false);
    expect(prematureClientConstructions, 0);
    expect(cold.invitationNetworkDeferred, isTrue);
    expect(await cold.openOfflineInvitationProfile(inputs, runtimeFeatures: features, coreRelease: '1.2.9',
        operationIsCurrent: () => true), isNotNull);
    final manager = _manager(runtime, cold);
    addTearDown(manager.dispose);
    manager.selectRouteMode(RouteMode.fullTunnel);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(prematureClientConstructions, 0);
    expect(runtime.probedProtocols, ['vless']);
    expect(runtime.stagedPayloads.single.source?.origin, RuntimeProfileSourceOrigin.managedManifest);
    expect(runtime.stagedPayloads.single.routeMode, RouteMode.fullTunnel);
    expect(runtime.stagedPayloads.single.warpPolicy.canEnableRuntime, isFalse);
    expect(runtime.connectCalls, 1);
    final released = DateTime.now().add(const Duration(seconds: 2));
    while (cold.invitationNetworkDeferred && DateTime.now().isBefore(released)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(cold.invitationNetworkDeferred, isFalse);
    await manager.disconnect();
    // The normal credential-store API represents a later session replacement;
    // the old encrypted packet must not intercept that ordinary identity.
    await secrets.writeSessionPair(hostPlatform: HostPlatform.android, installId: body['install_id'] as String,
        pair: const AppFirstSessionCredentials(accessToken: 'normal-replacement-session', refreshToken: 'normal-replacement-refresh'));
    final replacement = bootstrapper(receiver());
    expect(await replacement.openOfflineInvitationProfile(inputs, runtimeFeatures: features, coreRelease: '1.2.9',
        operationIsCurrent: () => true), isNull);
    expect(replacement.invitationNetworkDeferred, isFalse);
    // Simulate a pending process exiting before native verification. Only the
    // synthetic public session metadata is replayed; authority stays separate.
    await stateFile.writeAsString(pendingMetadata);
    now = DateTime.fromMillisecondsSinceEpoch((vector['envelope']['expires_at'] as int) * 1000, isUtc: true);
    final expired = bootstrapper(receiver());
    expect(await expired.openOfflineInvitationProfile(inputs, runtimeFeatures: features, coreRelease: '1.2.9',
        operationIsCurrent: () => true), isNull);
    expect(expired.invitationNetworkDeferred, isFalse);
    expect((jsonDecode(await stateFile.readAsString()) as Map).containsKey('offline_invitation_id'), isFalse);
    expect(await expired.loadCachedManagedProfile(inputs, runtimeFeatures: features, coreRelease: '1.2.9'), isNull,
        reason: 'the invitation never forged an HTTP managed-cache record or gained 24-hour grace');
  });

  test('WFP socket denial of both API origins connects the exact cached ordinary AWG', () async {
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = originalHttpOverrides);
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(<String, String>{});
    final directory = await Directory.systemTemp.createTemp('pokrov-offline-awg-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
    });
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(request.uri.path == '/api/health/ready'
            ? {'status': 'ok', 'database': 'ok'}
            : request.uri.path == '/api/client/session/start-trial'
            ? {'session': {'session_token': 'awg-test-session', 'account_id': 'awg-test-account'},
                'provisioning': {'status': 'ready', 'sync_ok': true}}
            : request.uri.path == '/api/client/profile/managed' ? {
              'profile_revision': 'cached-awg', 'config_format': 'singbox-json',
              'transport_profile': 'awg31_lab', 'transport_kind': 'awg31',
              'provisioning': {'status': 'ready', 'sync_ok': true},
              'access': {'access_state': 'active',
                'expiry_at': DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String()},
              'transport_catalog': {
                'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'cached-awg',
                'selected_candidate_ref': 'de:awg31_lab', 'candidates': [{
                  'candidate_ref': 'de:awg31_lab', 'profile_ref': 'awg31_lab', 'node_code': 'de',
                  'country_code': 'DE', 'protocol': 'awg', 'transport': 'udp', 'protection': 'awg31',
                  'priority': 0, 'parameters': {'network': 'udp', 'flow': ''},
                  'requirements': {'minimum_client_release': pokrovClientVersion, 'minimum_core_release': null,
                    'platforms': ['windows'], 'required_features': ['pokrov_awg31_endpoint_v1']},
                }],
              },
              'config_payload': {
                '_meta': {'transport_contract': {
                  'id': 'pokrov.awg31.endpoint.v1',
                  'sha256': '1bb49b61549ba7c4a3c2d56df445e919ebb1ed12d42e04b0cb3c915d23240818',
                  'profile': 'awg31_lab', 'state': 'enabled', 'generation': 'ordinary-v1',
                }},
                'endpoints': [{'type': 'awg', 'tag': 'awg-node',
                  'contract_id': 'pokrov.awg31.endpoint.v1', 'useIntegratedTun': false}],
                'outbounds': [{'type': 'direct', 'tag': 'direct'}],
                'route': {'final': 'awg-node'},
              },
            } : {'ok': true}));
        await request.response.close();
      }
    }());
    var blocked = false;
    final blockedOrigins = <String>{};
    AppFirstRuntimeBootstrapper bootstrapper() => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      apiFallbackBaseUrls: ['http://localhost:${server.port}/'],
      supportDirectoryResolver: () async => directory,
      allExceptRuRuleSetUrlsResolver: (_) => const [], maxRequestAttempts: 1,
      httpClientFactory: () {
        final client = HttpClient();
        if (blocked) {
          client.connectionFactory = (uri, _, __) async {
            blockedOrigins.add(uri.authority);
            throw const SocketException('synthetic WFP denial', osError: OSError('network access denied', 10013));
          };
        }
        return client;
      },
    );
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.allExceptRu, preferredCandidateRef: 'de:awg31_lab');
    final seed = bootstrapper();
    await seed.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      preferredCandidateRef: inputs.preferredCandidateRef, selectCandidate: false,
      runtimeFeatures: RuntimeTransportFeature.values.toSet(), coreRelease: '1.2.9');
    final cached = await seed.loadCachedManagedProfile(inputs,
      runtimeFeatures: RuntimeTransportFeature.values.toSet(), coreRelease: '1.2.9');
    expect(cached?.materialCandidate?.candidateRef, 'de:awg31_lab');
    expect(cached?.source?.protocol, 'awg31');
    blocked = true;
    final offline = bootstrapper();
    await expectLater(offline.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, preferredCandidateRef: inputs.preferredCandidateRef,
      runtimeFeatures: RuntimeTransportFeature.values.toSet(), coreRelease: '1.2.9'),
      throwsA(isA<BootstrapFailure>().having((error) => error.operationalErrorCode, 'code', 'API-002')
          .having((error) => error.apiFailureKind, 'kind', 'origin_socket')
          .having((error) => error.osErrorCode, 'OS error', 10013)
          .having((error) => error.statusCode, 'HTTP status', isNull)));
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.9';
    final manager = _manager(runtime, offline,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: 'de:awg31_lab'), const {});
    manager.selectRouteMode(RouteMode.allExceptRu);
    await manager.connect();
    expect(blockedOrigins, containsAll(['127.0.0.1:${server.port}', 'localhost:${server.port}']));
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.offlineState, ManagedProfileOfflineState.apiUnavailable);
    expect(runtime.probedProtocols, ['awg31']);
    expect(runtime.probeTimeouts, [const Duration(seconds: 4)]);
    expect(runtime.stagedPayloads.single.materialCandidate?.candidateRef, 'de:awg31_lab');
    expect(runtime.stagedPayloads.single.warpPolicy.canEnableRuntime, isFalse);
    expect(runtime.connectCalls, 1);
    final restarted = bootstrapper();
    final retained = await restarted.loadCachedManagedProfile(inputs,
      runtimeFeatures: RuntimeTransportFeature.values.toSet(), coreRelease: '1.2.9');
    expect(retained?.cacheEntryId, cached?.cacheEntryId,
        reason: 'the explicit Advanced candidate pin survives another process restart without an API');
    expect(await restarted.loadCachedManagedProfile(
      ManagedProfileCacheInputs(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
        preferredCountryCode: 'DE'),
      runtimeFeatures: RuntimeTransportFeature.values.toSet(), coreRelease: '1.2.9'), isNull,
        reason: 'an explicit Advanced candidate pin is not migrated into country Auto');
  });

  test('retired manual and automatic choices are cleared on upgrade', () {
    for (final ref in ['de:vk_vless', 'auto:avito_vless', 'de:vk_teams_hy2']) {
      final restored = PokrovClientExperienceState.fromJson({'preferredCandidateRef': ref});
      expect(restored.preferredCandidateRef, ref.endsWith('vk_teams_hy2') ? ref : '');
    }
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
  test('${platform.name} selects cached whitelist routes on Connect and on network change with both API origins down', () async {
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(<String, String>{});
    final directory = await Directory.systemTemp.createTemp('pokrov-offline-whitelist-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
      HttpOverrides.global = originalHttpOverrides;
    });

    const ordinary = ('de', 'legacy_reality_fallback', 'reality', 'tcp', 'reality', 'singbox_reality_v1');
    const bitrix = ('de', 'bitrix_hy2', 'bitrix', 'bitrix', 'tls', 'singbox_hysteria2_v1');
    const bitrixSecond = ('es', 'bitrix_hy2', 'bitrix', 'bitrix', 'tls', 'singbox_hysteria2_v1');
    const mts = ('de', 'mts_vless', 'mts', 'mts', 'noise', 'mts_vless_v1');
    const dns = ('de', 'dnstt_vless', 'dnstt', 'dnstt', 'noise', 'dnstt_vless_v1');
    const teams = ('de', 'vk_teams_hy2', 'vk_teams', 'vk_teams', 'tls', 'pokrov_room_hy2_v1');
    const board = ('de', 'yandex_board_hy2', 'yandex_board', 'yandex_board', 'tls', 'pokrov_room_hy2_v1');
    const link = ('de', 'mtslink_vless', 'mtslink', 'mtslink', 'reality', 'pokrov_room_vless_v1');
    const talk = ('de', 'ktalk_vless', 'ktalk', 'ktalk', 'reality', 'pokrov_room_vless_v1');
    const catalog = [ordinary, bitrix, bitrixSecond, mts, dns, teams, board, link, talk];
    final roomExpiry = DateTime.now().toUtc().add(const Duration(hours: 1));
    const fixtureUuid = '11111111-1111-4111-8111-111111111111';
    var dual = false;
    const secondDns = ('de2', 'dnstt_vless', 'dnstt', 'dnstt', 'noise', 'dnstt_vless_v1');
    String ref((String, String, String, String, String, String) entry) {
      final suffix = !dual || entry.$2 != dns.$2 ? '' : entry == dns ? ':relay_lampa' : ':relay_de2';
      return '${entry.$1}:${entry.$2}$suffix';
    }
    Map<String, Object?> material(String kind) {
      final dns = kind == 'dnstt';
      final mts = kind == 'mts';
      final bitrix = kind == 'bitrix';
      if (kind == link.$3 || kind == talk.$3) {
        return {'outbounds': [
          {'type': 'vless', 'tag': 'pokrov-$kind', 'server': 'room.invalid', 'server_port': 443,
            'uuid': fixtureUuid, 'flow': 'xtls-rprx-vision', 'packet_encoding': 'xudp',
            'tls': {'enabled': true, 'server_name': 'fixture.invalid', 'utls': {'enabled': true, 'fingerprint': 'chrome'},
              'reality': {'enabled': true, 'public_key': 'A' * 43, 'short_id': 'aa'}},
            'pokrov_room': {'provider': kind, 'pairing': 'f' * 64, 'invitation': kind == link.$3
                ? 'https://my.mts-link.ru/j/100/12345' : 'https://example.ktalk.ru/testroom'}},
        ], 'route': {'final': 'pokrov-$kind'}};
      }
      if (kind == teams.$3 || kind == board.$3) {
        return {'outbounds': [
          {'type': 'hysteria2', 'tag': 'pokrov-$kind', 'server': 'room.invalid', 'server_port': 443,
            'disable_path_mtu_discovery': true, 'password': 'fixture',
            'tls': {'enabled': true, 'server_name': 'fixture.invalid'},
            'pokrov_room': {'provider': kind, 'pairing': 'f' * 64, 'invitation': kind == teams.$3
                ? 'https://calls.myteam.mail.ru/join/${'x' * 24}'
                : 'https://boards.yandex.ru/whiteboard/?hash=${'b' * 32}' }},
        ], 'route': {'final': 'pokrov-$kind'}};
      }
      return {'outbounds': [
        if (bitrix)
          {'type': 'hysteria2', 'tag': 'proxy', 'server': '192.0.2.4', 'server_port': 443,
            'password': 'fixture', 'tls': {'enabled': true, 'server_name': 'fixture.invalid'}}
        else
          {'type': 'vless', 'tag': 'proxy', 'uuid': fixtureUuid,
            'server': dns || mts ? '127.0.0.1' : 'fixture.invalid',
            'server_port': dns || mts ? 12543 : 443,
            if (dns || mts) ...{'network': 'tcp', 'flow': '', 'detour': dns ? 'dns-tunnel' : 'mts-tunnel'}
            else 'tls': {'enabled': true, 'server_name': 'fixture.invalid'}},
        if (mts) {'type': 'mts', 'tag': 'mts-tunnel', 'board_url': 'https://fixture.invalid/board',
          'public_key': 'a' * 64, 'network': 'tcp'},
        if (dns) {'type': 'dnstt', 'tag': 'dns-tunnel', 'domain': 't.fixture.invalid',
          'publicKey': 'a' * 64, 'resolvers': ['192.0.2.53:53'], 'network': 'tcp', 'tunnel_per_resolver': 1},
      ], 'route': {'final': 'proxy'}};
    }

    final downloads = <String>[];
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        var response = <String, Object?>{'ok': true};
        if (request.uri.path == '/api/health/ready') {
          response = {'status': 'ok', 'database': 'ok'};
        } else if (request.uri.path == '/api/client/session/start-trial') {
          response = {'session': {'session_token': 'fixture-session', 'account_id': 'fixture-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true}};
        } else if (request.uri.path == '/api/client/profile/managed') {
          final profile = request.uri.queryParameters['whitelist_profile']!;
          downloads.add(profile);
          if (profile == teams.$2 && downloads.where((p) => p == profile).length == 1) {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.headers.set('X-POKROV-Error', 'profile_no_compatible_route');
            await request.response.close();
            continue;
          }
          final available = [...catalog, if (dual && request.uri.queryParameters['relay_catalog'] == 'true') secondDns];
          final entries = available.where((entry) => entry.$2 ==
              (profile == 'none' ? ordinary.$2 : profile)).toList();
          final selected = entries.first;
          response = {
            'profile_revision': 'fixture-catalog', 'config_format': 'singbox-json',
            'transport_profile': selected.$2, 'transport_kind': selected.$3,
            'config_payload': material(selected.$3),
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': 'paid_unlimited',
              if ([teams, board, link, talk].contains(selected)) 'room_expires_at': roomExpiry.toIso8601String(),
              'expiry_at': DateTime.now().toUtc().add(const Duration(days: 10)).toIso8601String()},
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'fixture-catalog', 'selected_candidate_ref': ref(selected),
              'candidates': [for (final (index, entry) in [...available,
                ('de', 'avito_vless', 'avito', 'avito', 'openflux', 'avito_vless_v1')].indexed) {
                'candidate_ref': ref(entry), 'profile_ref': entry.$2, 'node_code': entry.$1,
                'country_code': entry == secondDns ? 'DE' : entry.$1.toUpperCase(), 'protocol': entry.$2.endsWith('_hy2') ? 'hysteria2' : 'vless',
                'transport': entry.$4, 'protection': entry.$5, 'priority': index,
                'parameters': {'network': entry.$2.endsWith('_hy2') ? 'udp' : 'tcp',
                  'flow': entry == link || entry == talk ? 'xtls-rprx-vision' : ''},
                'requirements': {'minimum_client_release': '2.1.7', 'minimum_core_release': null,
                  'platforms': [platform.name],
                  'required_features': [entry.$6, if (!entry.$2.endsWith('_hy2')) 'singbox_vless_v1',
                    if (entry == link || entry == talk) ...['singbox_reality_v1', 'singbox_utls_v1', 'singbox_tls_v1'],
                    if (entry == teams || entry == board) ...['singbox_hysteria2_v1', 'singbox_tls_v1']]},
              }]},
            'candidate_materials': [for (final entry in entries) {
              'candidate_ref': ref(entry), 'transport_kind': entry.$3,
              'config_format': 'singbox-json', 'config_payload': material(entry.$3),
            }],
          };
        }
        request.response.write(jsonEncode(response));
        await request.response.close();
      }
    }());

    AppFirstRuntimeBootstrapper bootstrapper({bool offline = false}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}', apiFallbackBaseUrls: ['http://localhost:${server.port}'],
      managedCatalogClientRelease: '2.1.8+4310',
      supportDirectoryResolver: () async => directory, maxRequestAttempts: offline ? 1 : 3,
      httpClientFactory: () => HttpClient()..connectionFactory = offline
          ? (uri, proxyHost, proxyPort) async => throw const SocketException('fixture API unavailable') : null,
    );
    const mode = RouteMode.fullTunnel;
    final online = bootstrapper();
    final features = RuntimeTransportFeature.values.toSet();
    await online.resolveManagedProfile(hostPlatform: platform, routeMode: mode,
        runtimeFeatures: features, selectCandidate: false);
    final onlineManager = _manager(_Runtime(hostPlatform: platform)..supportsCandidates = true, online);
    addTearDown(onlineManager.dispose);
    onlineManager.selectRouteMode(mode);
    await onlineManager.refresh();
    expect(await onlineManager.refreshTransportCatalog(force: true), isTrue);
    expect(downloads.where((profile) => profile != 'none'),
        unorderedEquals([bitrix.$2, mts.$2, dns.$2, teams.$2, board.$2, link.$2, talk.$2]));
    final firstRefresh = downloads.length;
    expect(await onlineManager.refreshTransportCatalog(force: true), isTrue);
    expect(downloads.skip(firstRefresh).where((profile) => profile != 'none'), [teams.$2]);

    ConnectionManager offlineManager(_Runtime runtime) {
      final manager = _manager(runtime, bootstrapper(offline: true),
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
          currentWifiProbe: () async => _foregroundWifi(runtime, foreground: false));
      addTearDown(manager.dispose);
      return manager;
    }

    // Exercise failed first selection before any DNS success is saved.
    if (platform == HostPlatform.android) {
      final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true
        ..failedProbeCandidates.addAll([ref(dns), ref(bitrix), ref(bitrixSecond)]);
      final manager = offlineManager(runtime);
      manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
          firstRouteScopeConfirmed: true, firstRouteScopeMode: mode,
          interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: 'auto:${dns.$2}'), const {});
      await manager.connect();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!manager.presentation.isVerified && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(manager.presentation.isVerified, isTrue, reason: manager.headline);
      expect(runtime.stagedPayloads.single.materialCandidate?.candidateRef, ref(mts));
      expect(runtime.probedPayloads.where((p) => p.materialCandidate?.candidateRef == ref(dns)), hasLength(1));
    }

    final coldRuntime = _Runtime(hostPlatform: platform)..supportsCandidates = true
      ..failedProbeCandidates.addAll(catalog.where((candidate) => candidate != dns).map(ref));
    final cold = offlineManager(coldRuntime);
    cold.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        preferredCountryCode: 'ES', firstRouteScopeConfirmed: true, firstRouteScopeMode: mode), const {});
    await cold.connect();
    expect(coldRuntime.connectCalls, 0);
    expect(coldRuntime.probedPayloads.map((profile) => profile.materialCandidate!.countryCode), everyElement('ES'));
    expect(cold.routeAlternative?.label, 'Подключиться через Германию', reason: cold.headline);
    await cold.routeAlternative!.connect();
    expect(coldRuntime.probedPayloads.map((profile) => profile.materialCandidate!.profileRef),
        containsAll([mts.$2, dns.$2]), reason: cold.headline);
    expect(coldRuntime.stagedPayloads.single.materialCandidate?.candidateRef, ref(dns));
    expect(coldRuntime.probedPayloads.map((row) => row.materialCandidate!.candidateRef), isNot(contains(ref(teams))));
    expect(coldRuntime.connectCalls, 1);
    expect(cold.presentation.isVerified, isTrue);
    expect(cold.usingWhitelistTransport, isTrue);

    final pairedRuntime = _Runtime(hostPlatform: platform)..supportsCandidates = true
      ..failedProbeCandidates.addAll(catalog.map(ref));
    final paired = offlineManager(pairedRuntime);
    paired.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeConfirmed: true, firstRouteScopeMode: mode), const {});
    await paired.connect();
    expect(pairedRuntime.probedPayloads.map((row) => row.materialCandidate!.candidateRef),
        isNot(contains(ref(teams))));
    expect(pairedRuntime.connectCalls, 1);
    expect(pairedRuntime.stagedPayloads.single.materialCandidate?.candidateRef, ref(teams));
    expect(pairedRuntime.stagedPayloads.single.coreEgressProbeRequired, isTrue);
    expect(paired.presentation.isVerified, isTrue);
    await paired.disconnect();

    final movingRuntime = _Runtime(hostPlatform: platform)..supportsCandidates = true..captivePortal = false;
    final moving = offlineManager(movingRuntime);
    moving.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeConfirmed: true, firstRouteScopeMode: mode), const {});
    await moving.connect();
    expect(movingRuntime.stagedPayloads.single.materialCandidate?.candidateRef, ref(ordinary));
    expect(movingRuntime.probedPayloads.map((profile) => profile.materialCandidate!.candidateRef), [ref(ordinary)]);
    if (platform == HostPlatform.windows) {
      movingRuntime.candidateContext = 'after-tunnel-route-notification';
      await moving.refresh();
      expect(movingRuntime.handoffCalls, 0);
      expect(moving.presentation.isVerified, isTrue);
    }
    movingRuntime
      ..candidateKey = 'network-mobile'
      ..candidateContext = 'context-mobile'
      ..candidateNetworkClass = 'cellular'
      ..failedProbeCandidates.addAll(catalog.where((candidate) => candidate != mts).map(ref));
    await moving.refresh().timeout(const Duration(seconds: 5));
    expect(movingRuntime.handoffCalls, 1);
    expect(moving.materialCandidate?.candidateRef, ref(mts));
    expect(movingRuntime.probeContexts.last, 'context-mobile');
    expect(movingRuntime.calls, isNot(contains('disconnect')));
    expect(moving.presentation.isVerified, isTrue);
    expect(moving.usingWhitelistTransport, isTrue);
    movingRuntime
      ..candidateKey = 'network-a'
      ..candidateContext = 'context-wifi-restored'
      ..candidateNetworkClass = 'wifi'
      ..failedProbeCandidates.clear();
    await moving.refresh().timeout(const Duration(seconds: 5));
    expect(movingRuntime.handoffCalls, 2);
    expect(moving.materialCandidate?.candidateRef, ref(ordinary));
    expect(moving.presentation.isVerified, isTrue);
    expect(moving.usingWhitelistTransport, isFalse);

    final disabledRuntime = _Runtime(hostPlatform: platform)..supportsCandidates = true;
    final disabled = offlineManager(disabledRuntime);
    disabled.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        preferredCountryCode: 'ES', firstRouteScopeConfirmed: true, firstRouteScopeMode: mode), const {});
    await disabled.setAutoWhitelistEnabled(false);
    await disabled.connect();
    expect(disabledRuntime.probedPayloads, isEmpty);
    expect(disabledRuntime.connectCalls, 0);

    await online.resolveManagedProfile(hostPlatform: platform, routeMode: mode,
        preferredCountryCode: 'DE', runtimeFeatures: features, selectCandidate: false);
    for (final (choice, expected) in [('auto:${bitrix.$2}', bitrix), (ref(bitrixSecond), bitrixSecond),
      ('auto:${mts.$2}', mts), (ref(dns), dns), (ref(teams), teams), ('auto:${board.$2}', board),
      (ref(link), link), ('auto:${talk.$2}', talk)]) {
      final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true;
      final manager = offlineManager(runtime);
      manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
          preferredCountryCode: 'ES', firstRouteScopeConfirmed: true, firstRouteScopeMode: mode), const {});
      await manager.prepareWhitelistConnections();
      expect(manager.whitelistCandidates.map((candidate) => candidate.candidateRef),
          unorderedEquals(catalog.skip(1).map(ref)));
      expect(runtime.connectCalls, 0);
      await manager.setPreferredCandidate(choice, enableManual: true);
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected, reason: choice);
      expect(runtime.stagedPayloads.single.materialCandidate?.candidateRef, ref(expected));
      if ([teams, board, link, talk].contains(expected)) {
        expect(runtime.stagedPayloads.single.accessExpiresAt, roomExpiry);
      }
      if (expected == teams || platform == HostPlatform.android && [link, talk].contains(expected)) {
        expect(runtime.probedPayloads, isEmpty, reason: 'Do not disconnect a disposable paired call before VPN startup');
        expect(runtime.stagedPayloads.single.coreEgressProbeRequired, isTrue);
      }
      final refreshDeadline = DateTime.now().add(const Duration(seconds: 2));
      while (manager.offlineState == null && DateTime.now().isBefore(refreshDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(manager.offlineState, ManagedProfileOfflineState.apiUnavailable, reason: choice);
    }

    // Persist the two physical relays for one method. A new process loses
    // both API origins and the chosen relay, but keeps the original country.
    dual = true;
    final refreshed = await online.resolveManagedProfile(hostPlatform: platform, routeMode: mode,
        runtimeFeatures: features, selectCandidate: false, cacheResult: false);
    await online.prefetchWhitelistProfiles(
        ManagedProfileCacheInputs(hostPlatform: platform, routeMode: mode), refreshed.transportCatalog!,
        runtimeFeatures: features, coreRelease: null, cancelled: Completer<void>().future);
    final (failed, healthy) = platform == HostPlatform.android ? (dns, secondDns) : (secondDns, dns);
    final failedService = _Runtime(hostPlatform: platform)..supportsCandidates = true
      ..failedProbeCandidates.addAll([ref(failed), ref(healthy)]);
    final manual = offlineManager(failedService);
    final savedChoice = const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeConfirmed: true, firstRouteScopeMode: mode, interfaceMode: PokrovInterfaceMode.advanced,
        preferredCandidateRef: ref(failed));
    manual.restoreConnectionPreferences(savedChoice, const {});
    await manual.connect();
    expect(manual.status.phase, ConnectionPhase.actionRequired);
    expect(failedService.connectCalls, 0);
    expect(manual.routeAlternative?.label, 'Подключиться через Тип 6');
    await manual.routeAlternative!.connect();
    expect(manual.status.phase, ConnectionPhase.connected, reason: manual.headline);
    expect(failedService.stagedPayloads.single.materialCandidate!.candidateRef, ref(bitrix));
    await manual.disconnect();

    final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true
      ..failedProbeCandidates.add(ref(failed));
    final dualManager = offlineManager(runtime);
    dualManager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeConfirmed: true, firstRouteScopeMode: mode, interfaceMode: PokrovInterfaceMode.advanced,
        preferredCandidateRef: ref(failed)), const {});
    await dualManager.connect();
    expect(dualManager.status.phase, ConnectionPhase.connected, reason: dualManager.headline);
    expect(runtime.probedPayloads.map((row) => row.materialCandidate!.candidateRef), [ref(failed), ref(healthy)]);
    expect(runtime.stagedPayloads.single.materialCandidate!.candidateRef, ref(healthy));
    expect(dualManager.usingWhitelistTransport, isTrue);
    runtime.failedProbeCandidates
      ..clear()
      ..add(ref(healthy));
    runtime
      ..candidateKey = 'network-mobile'
      ..candidateContext = 'context-mobile'
      ..candidateNetworkClass = 'cellular';
    await dualManager.refresh().timeout(const Duration(seconds: 5));
    expect(runtime.handoffCalls, 1);
    expect(dualManager.materialCandidate?.candidateRef, ref(failed));
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(dualManager.presentation.isVerified, isTrue);
    await dualManager.disconnect();
  });
  }

  test('API outage allows a cached alternate until expiry and then only a verified bound exit', () async {
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = originalHttpOverrides);
    final originalStorage = FlutterSecureStoragePlatform.instance;
    final protectedValues = <String, String>{};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(protectedValues);
    final directory = await Directory.systemTemp.createTemp('pokrov-offline-connect-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
    });
    var apiUnavailable = false;
    var unavailableStatus = HttpStatus.serviceUnavailable;
    var failedRequests = 0;
    var clientsCreated = 0;
    var delayedAlternateCompleted = false;
    final refreshArrived = Completer<void>();
    final allowRefresh = Completer<void>();
    late final _Runtime onlineRuntime;
    final managedQueries = <Map<String, String>>[];
    DateTime? cacheNow;
    final expiry = DateTime.now().toUtc().add(const Duration(days: 2));
    final inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: buildSeedAppContext(hostPlatform: HostPlatform.windows).runtimeProfile.defaultRouteMode);
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (apiUnavailable) {
          failedRequests++;
          request.response.statusCode = unavailableStatus;
          request.response.write('{"detail":"temporarily unavailable"}');
        } else if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'session_token': 'offline-test-session', 'account_id': 'offline-test-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          managedQueries.add(request.uri.queryParameters);
          if (managedQueries.length == 2) {
            expect(onlineRuntime.connectCalls, 1, reason: 'repeat start must precede the catalog request');
            refreshArrived.complete();
            await allowRefresh.future;
          }
          final hy2 = request.uri.queryParameters['selected_candidate_ref'] == 'ch:hy2_lab';
          if (hy2 && !delayedAlternateCompleted) {
            // Production managed issuance can take longer than the former
            // three-second background deadline, even while the API is healthy.
            await Future<void>.delayed(const Duration(milliseconds: 3200));
            delayedAlternateCompleted = true;
          }
          request.response.write(jsonEncode({
            'profile_revision': 'offline-test-profile', 'config_format': 'singbox-json',
            'transport_profile': hy2 ? 'hy2_lab' : 'legacy_reality_fallback',
            'transport_kind': hy2 ? 'hysteria2' : 'reality',
            if (request.uri.queryParameters['catalog_version'] == '1') 'transport_catalog': {
              'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'offline-test-profile',
              'selected_candidate_ref': hy2 ? 'ch:hy2_lab' : 'de:legacy_reality_fallback',
              'candidates': [{
                'candidate_ref': 'de:legacy_reality_fallback', 'profile_ref': 'legacy_reality_fallback',
                'node_code': 'de', 'country_code': 'DE', 'protocol': 'vless',
                'transport': 'tcp', 'protection': 'reality', 'priority': 0,
                'parameters': {'network': 'tcp', 'flow': ''},
                'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
                  'platforms': ['android', 'windows'],
                  'required_features': ['singbox_reality_v1', 'singbox_tls_v1', 'singbox_utls_v1', 'singbox_vless_v1']},
              }, if (onlineRuntime.connectCalls > 0) {
                'candidate_ref': 'ch:hy2_lab', 'profile_ref': 'hy2_lab',
                'node_code': 'ch', 'country_code': 'CH', 'protocol': 'hysteria2',
                'transport': 'udp', 'protection': 'tls', 'priority': 1,
                'parameters': {'network': 'udp', 'flow': ''},
                'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
                  'platforms': ['android', 'windows'], 'required_features': ['singbox_hysteria2_v1']},
              }],
            },
            'provisioning': {'status': 'ready', 'sync_ok': true, 'device_credential_version': 3},
            'access': {'access_state': 'paid_unlimited', 'expiry_at': expiry.toIso8601String(),
              if (!hy2) 'outage_probe': true},
            'config_payload': hy2 ? {
              '_meta': {'transport_contract': {
                'id': 'pokrov.hy2.outbound.v1',
                'sha256': 'c96b38e58ea33f838f23b80a65f3a9a264e932b7248f206798df9a0b8fa0fb98',
                'profile': 'hy2_lab', 'state': 'enabled', 'generation': 'ordinary-v1',
              }},
              'outbounds': [
                {'type': 'hysteria2', 'tag': 'test-node', 'server': 'hy2.example.invalid',
                  'server_port': 443, 'password': 'synthetic-password', 'up_mbps': 10, 'down_mbps': 50,
                  'tls': {'enabled': true, 'server_name': 'hy2.example.invalid', 'insecure': false, 'alpn': ['h3']}},
                {'type': 'direct', 'tag': 'direct'},
              ],
              'route': {'final': 'test-node'},
            } : {
              'outbounds': [
                {'type': 'selector', 'tag': 'proxy', 'outbounds': ['test-node'], 'default': 'test-node'},
                {'type': 'vless', 'tag': 'test-node', 'server': 'vpn.example.test', 'server_port': 443,
                  'uuid': '11111111-1111-4111-8111-111111111111'},
              ],
              'route': {'final': 'proxy'},
            },
          }));
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    AppFirstRuntimeBootstrapper bootstrapper() => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}',
      supportDirectoryResolver: () async => directory,
      managedProfileCache: ManagedProfileCache(now: () => cacheNow ?? DateTime.now().toUtc()),
      httpClientFactory: () { clientsCreated++; return HttpClient(); },
      allExceptRuRuleSetUrlsResolver: (_) => const [], maxRequestAttempts: 1,
    );
    onlineRuntime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..phase = RuntimePhase.configStaged;
    final onlineBootstrapper = bootstrapper();
    final previousProfile = await onlineBootstrapper.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
        routeMode: inputs.routeMode, runtimeFeatures: RuntimeTransportFeature.values.toSet(), selectCandidate: false);
    expect((await onlineBootstrapper.loadCachedManagedProfile(inputs, preferProven: true))?.resumeProven, isFalse);
    await onlineBootstrapper.markManagedProfileProven(inputs, previousProfile.cacheEntryId, networkSelectionKey: 'network-a');
    onlineRuntime..candidateKey = 'network-b'..candidateContext = 'context-b';
    final onlineManager = _manager(onlineRuntime, onlineBootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(onlineManager.dispose);
    expect(onlineRuntime.value(RuntimePhase.artifactReady).transportCapabilities, isNull);
    try {
      await onlineManager.connect().timeout(const Duration(seconds: 2));
      await refreshArrived.future.timeout(const Duration(seconds: 2));
      expect(onlineManager.status.phase, ConnectionPhase.connected);
      expect(onlineRuntime.probedProtocols, isEmpty);
    } finally {
      allowRefresh.complete();
    }
    expect(delayedAlternateCompleted, isFalse, reason: 'first connect does not wait for alternative profiles');
    expect(onlineRuntime.calls, isNot(contains('initialize')));
    expect(managedQueries.first['catalog_version'], '1');
    expect(managedQueries.first['client_platform'], inputs.hostPlatform.name);
    final supported = RuntimeTransportFeature.values.toSet()
      ..removeAll({RuntimeTransportFeature.vkVless, RuntimeTransportFeature.avitoVless});
    expect(managedQueries.first['runtime_features']!.split(','),
        ['pokrov_device_vless_v1', 'pokrov_youtube_boost_v1', ...supported.map((feature) => feature.wireName)]..sort());
    expect(managedQueries.first.containsKey('core_release'), isFalse);
    expect(onlineManager.transportCatalog?.selectedCandidateRef, 'de:legacy_reality_fallback');
    expect(onlineRuntime.probeStarted.isCompleted, isFalse);
    var proven = await onlineBootstrapper.loadCachedManagedProfile(inputs, preferProven: true,
        runtimeFeatures: onlineRuntime.value(onlineRuntime.phase).transportCapabilities!.features);
    expect(proven?.provenNetworkSelectionKey, 'network-b');
    expect(jsonDecode(protectedValues['pokrov-managed-profile-windows-v1']!)['device_credential_version'], 3);
    final provenEntryId = proven?.cacheEntryId;
    final readyDeadline = DateTime.now().add(const Duration(seconds: 6));
    ManagedProfilePayload? alternate;
    do {
      alternate = await onlineBootstrapper.loadCachedManagedProfile(inputs,
          selectedCandidateRef: 'ch:hy2_lab', runtimeFeatures: RuntimeTransportFeature.values.toSet());
      if (alternate == null) await Future<void>.delayed(const Duration(milliseconds: 10));
    } while (alternate == null && DateTime.now().isBefore(readyDeadline));
    expect(alternate, isNotNull);
    proven = await onlineBootstrapper.loadCachedManagedProfile(inputs, preferProven: true,
        runtimeFeatures: RuntimeTransportFeature.values.toSet());
    expect(proven?.cacheEntryId, provenEntryId, reason: 'catalog refresh does not prove new profile bytes');
    expect(proven?.transportCatalog?.candidates.length, 2,
        reason: 'the proven cold-device profile sees the newly acknowledged alternative');
    expect((await onlineBootstrapper.loadCachedManagedProfile(inputs))?.transportCatalog?.selectedCandidateRef,
        'de:legacy_reality_fallback', reason: 'alternate materialization cannot replace the selected record');
    apiUnavailable = true;
    onlineRuntime.failedProbeProtocols.add('vless');
    final probesBefore = onlineRuntime.probedProtocols.length;
    await onlineManager.reconnect();
    expect(onlineManager.status.phase, ConnectionPhase.connected);
    expect(onlineRuntime.probedProtocols.skip(probesBefore), ['vless', 'hysteria2']);
    expect(onlineManager.transportCatalog?.selectedCandidateRef, 'ch:hy2_lab');
    expect(onlineRuntime.calls, isNot(contains('disconnect')));
    proven = await onlineBootstrapper.loadCachedManagedProfile(inputs, preferProven: true,
        runtimeFeatures: RuntimeTransportFeature.values.toSet());
    expect(proven?.cacheEntryId, alternate?.cacheEntryId, reason: 'offline proof promotes the existing entry');
    final downloadedProfile = onlineRuntime.stagedProfile;
    onlineRuntime.failHandoff = true;
    onlineRuntime.restoredHandoffGuard = true;
    await onlineManager.reconnect();
    expect(onlineManager.status.phase, ConnectionPhase.actionRequired);
    expect(onlineManager.retainsProtection, isTrue);
    expect(onlineRuntime.phase, RuntimePhase.configStaged);
    expect(onlineRuntime.handoffCalls, 2);
    expect(protectedValues, isNotEmpty);
    apiUnavailable = true;
    cacheNow = expiry.subtract(const Duration(minutes: 1));
    onlineRuntime.failHandoff = false;
    await onlineManager.reconnect();
    expect(onlineManager.status.phase, ConnectionPhase.connected);
    expect(onlineManager.retainsProtection, isFalse);
    expect(onlineManager.offlineState, ManagedProfileOfflineState.apiUnavailable);
    expect(onlineRuntime.handoffCalls, 3);
    expect(onlineRuntime.calls, isNot(contains('disconnect')));
    expect(onlineRuntime.connectCalls, 1);
    final recovered = await onlineBootstrapper.loadCachedManagedProfile(inputs, preferProven: true,
        runtimeFeatures: onlineRuntime.value(onlineRuntime.phase).transportCapabilities!.features);
    expect(recovered?.cacheEntryId, proven?.cacheEntryId);
    await onlineManager.disconnect();
    unavailableStatus = HttpStatus.internalServerError;
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..networkAvailable = null..supportsCandidates = true;
    // A fresh bootstrap instance must restore the protected record after restart.
    final restartedBootstrapper = bootstrapper();
    final manager = _manager(runtime, restartedBootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(failedRequests, greaterThan(0));
    expect(clientsCreated, greaterThan(1));
    expect(runtime.stagedProfile, downloadedProfile);
    expect(runtime.connectCalls, 1);
    expect(manager.status.phase, ConnectionPhase.connected);
    // A proven pre-expiry start finishes before the background refresh.
    for (var i = 0; i < 100 && manager.offlineState == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(manager.offlineState, ManagedProfileOfflineState.apiUnavailable,
      reason: 'unknown native network status is not evidence of no network');

    await manager.disconnect();
    const candidateRefs = {'de:legacy_reality_fallback', 'ch:hy2_lab'};
    final sessionKey = protectedValues.keys.singleWhere(
        (key) => key.startsWith('pokrov.app_first.session.windows.'));
    final sessionPair = protectedValues.remove(sessionKey)!;
    expect(await restartedBootstrapper.loadCachedManagedCandidateProfiles(inputs,
        candidateRefs: candidateRefs, runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      isEmpty, reason: 'cache material cannot outlive a revoked session');
    protectedValues[sessionKey] = sessionPair;
    cacheNow = expiry.add(const Duration(hours: 23));
    runtime.networkAvailable = true;
    runtime.failedProbeProtocols.add('vless');
    final beforeExpiryCheck = runtime.probedProtocols.length;
    await manager.connect();
    expect(runtime.probedProtocols.skip(beforeExpiryCheck), ['vless']);
    expect(runtime.connectCalls, 1, reason: 'the API failure alone never authorizes expired material');
    runtime.failedProbeProtocols.clear();
    await manager.connect();
    expect(runtime.connectCalls, 2);
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.probedProtocols.last, 'vless');
    await manager.disconnect();
    cacheNow = expiry.add(const Duration(hours: 24));
    runtime.networkAvailable = true;
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.offlineState, ManagedProfileOfflineState.accessEnded);
    expect(runtime.connectCalls, 2, reason: 'an expired cache cannot reuse the already staged host profile');
    expect(await restartedBootstrapper.loadCachedManagedCandidateProfiles(inputs,
        candidateRefs: candidateRefs, runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      isEmpty, reason: 'candidate batching uses the original access expiry');
    runtime.networkAvailable = false;
    await manager.connect();
    expect(manager.offlineState, ManagedProfileOfflineState.noNetwork);
    runtime.networkAvailable = true;
    runtime.captivePortal = true;
    await manager.connect();
    expect(manager.offlineState, ManagedProfileOfflineState.captivePortal);
    expect(runtime.calls.where((call) => call == 'stage'), hasLength(2));
  });

  test('one bundled response settles every probe and stages its exact winner without refetch', () async {
    final runtime = _Runtime()..supportsCandidates = true..holdProbes = true..failProbeCancellation = true;
    final bootstrapper = _Bootstrapper(catalog: true, bundle: true);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    final connection = manager.connect();
    await runtime.probeStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(manager.status.phase, ConnectionPhase.probing);
    expect(runtime.activeProbes, hasLength(3));
    runtime.probeRelease.complete();
    await connection;
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.stagedProfile, 'de:profile_1');
    expect(bootstrapper.resolutions, hasLength(1));
    expect(bootstrapper.resolutions.every((call) => !call.select && !call.cache), isTrue);
    expect(manager.materialCandidate?.candidateRef, 'de:profile_1');
    expect(manager.transportCatalog?.selectedCandidateRef, 'de:profile_0',
        reason: 'the winning material does not rewrite authenticated catalog selection');
    expect(manager.status.phase, ConnectionPhase.connected);
  });

  test('ordinary Auto does not probe whitelist transports after ordinary candidates fail', () async {
    final ordinary = [_candidates.first, _CachedBootstrapper.alternatives[1]];
    final dns = TransportCandidate(candidateRef: 'de:dnstt_vless', profileRef: 'dnstt_vless',
      nodeCode: 'de', countryCode: 'DE', protocol: 'vless', transport: 'dnstt', protection: 'noise',
      priority: 100, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: {RuntimeTransportFeature.dnsttVless});
    final slipstream = TransportCandidate(candidateRef: 'de:slipstream_vless', profileRef: 'slipstream_vless',
      nodeCode: 'de', countryCode: 'DE', protocol: 'vless', transport: 'slipstream', protection: 'tls',
      priority: 101, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: {RuntimeTransportFeature.slipstreamVless});
    final otherNode = TransportCandidate(candidateRef: 'ch:reality', profileRef: 'reality',
      nodeCode: 'ch', countryCode: 'CH', protocol: 'vless', transport: 'tcp', protection: 'reality',
      priority: 3, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {});
    final pool = [...ordinary, otherNode, dns, slipstream];
    expect(SmartConnectCandidateSelector.cacheAlternatives(ordinary.first, pool, countryOnly: false,
      catalog: TransportCandidateCatalog(revision: 'test', selectedCandidateRef: ordinary.first.candidateRef,
        candidates: pool)), [otherNode, ordinary.last, dns, slipstream]);
    final bootstrapper = _Bootstrapper(catalog: true, bundle: true)..candidates = [...ordinary, dns, slipstream];
    final runtime = _Runtime()..supportsCandidates = true
      ..heldProbeCandidates.addAll(ordinary.map((row) => row.candidateRef))
      ..failedProbeCandidates.addAll([...ordinary.map((row) => row.candidateRef), dns.candidateRef]);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    final connection = manager.connect();
    await runtime.alternateProbeStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(runtime.probedPayloads.map((row) => row.materialCandidate?.candidateRef),
      ordinary.map((row) => row.candidateRef), reason: 'DNS must not compete with still-running ordinary probes');
    runtime.probeRelease.complete();
    await connection;
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.stagedProfile, isNull);
    expect(bootstrapper.lastAutoProbe, isTrue);
    expect(runtime.probedPayloads.map((row) => row.materialCandidate?.candidateRef),
      ordinary.map((row) => row.candidateRef));
    expect(bootstrapper.resolutions, hasLength(1));
    expect(manager.status.phase, isNot(ConnectionPhase.connected));
  });

  test('Auto omits Slipstream from profile discovery when the host CLI is unavailable', () async {
    final bootstrapper = _Bootstrapper(catalog: true);
    final runtime = _Runtime()..supportsCandidates = true..supportsSlipstreamClient = false;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(bootstrapper.lastRuntimeFeatures, contains(RuntimeTransportFeature.vless));
    expect(bootstrapper.lastRuntimeFeatures, isNot(contains(RuntimeTransportFeature.slipstreamVless)));
    expect(manager.status.phase, ConnectionPhase.connected);
  });

  testWidgets('Android DNS startup proof stays observed after the ordinary deadline', (tester) async {
    final dns = TransportCandidate(candidateRef: 'de:dnstt_vless', profileRef: 'dnstt_vless',
      nodeCode: 'de', countryCode: 'DE', protocol: 'vless', transport: 'dnstt', protection: 'noise',
      priority: 100, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.android}, requiredFeatures: {RuntimeTransportFeature.dnsttVless});
    final runtime = _Runtime()
      ..supportsCandidates = true
      ..pendingFirstEgress = true
      ..resolveFirstEgressOnSnapshot = false;
    final bootstrapper = _Bootstrapper(catalog: true, bundle: true)..candidates = [dns];
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: dns.candidateRef),
      const {},
    );

    await manager.connect();

    expect(runtime.stagedProfile, dns.candidateRef, reason: manager.headline);
    expect(runtime.probeTimeouts.single.inMilliseconds, inInclusiveRange(59000, 60000));
    await tester.pump(const Duration(seconds: 60));
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(manager.presentation.isVerified, isFalse);

    runtime.phase = RuntimePhase.configStaged;
    runtime.lastStopReason = 'core_egress_probe_unavailable';
    await tester.pump(const Duration(milliseconds: 750));
    await tester.pump();

    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(runtime.connectCalls, 1);
  });

  test('country Auto resolves an admitted AWG missing from a partial bundle', () async {
    final vless = _candidates.first;
    final awg = _CachedBootstrapper.alternatives[1];
    final bootstrapper = _Bootstrapper(catalog: true, bundle: true)
      ..candidates = [vless, awg]
      ..bundledCandidateRefs = {vless.candidateRef};
    final runtime = _Runtime()
      ..supportsCandidates = true
      ..failedProbeProfiles.add(vless.candidateRef);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'DE'),
      const {},
    );

    await manager.connect();

    expect(runtime.probedProtocols, ['vless', 'awg'],
        reason: 'the material bundle must not exclude another admitted candidate');
    expect(bootstrapper.resolutions, [
      (selected: '', select: false, cache: false),
      (selected: awg.candidateRef, select: false, cache: false),
    ]);
    expect(bootstrapper.requestedCountries, everyElement('DE'));
    expect(runtime.stagedProfile, awg.candidateRef);
    expect(manager.materialCandidate?.candidateRef, awg.candidateRef);
    expect(manager.transportCatalog?.candidates, [vless, awg]);
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.activeProbes, isEmpty);
  });

  Future<void> checkUsAuto({HostPlatform os = HostPlatform.windows, bool bridgeDown = false, bool overloaded = false}) async {
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = originalHttpOverrides);
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    addTearDown(() => FlutterSecureStoragePlatform.instance = originalStorage);
    final directory = await Directory.systemTemp.createTemp('pokrov-us-bridge-');
    addTearDown(() => _deleteTestDirectory(directory));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const profile = 'legacy_reality_fallback';
    const clientRelease = '1.5.0+4263';
    const coreRelease = '1.2.15';
    const directRef = 'us:$profile';
    const bridgeRef = 'us:$profile:bridge_mini';
    const baseTag = 'US fixture';
    const bridgeLabel = 'Mini fixture';
    const bridgeTag = '$baseTag · $bridgeLabel';
    const detourTag = 'mini-fixture-ingress';
    final queries = <Map<String, String>>[];
    Map<String, Object?> leaf(String tag, {String? detour}) => {
      'type': 'vless', 'tag': tag, 'server': 'us.example.invalid', 'server_port': 443,
      'packet_encoding': 'xudp',
      'uuid': '11111111-1111-4111-8111-111111111111',
      if (detour != null) 'detour': detour,
      'tls': {'enabled': true, 'server_name': 'fixture.invalid',
        'utls': {'enabled': true, 'fingerprint': 'chrome'},
        'reality': {'enabled': true, 'public_key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'}},
    };
    Map<String, Object?> graph(String selectedTag) => {
      'outbounds': [
        if (selectedTag == baseTag) ...[
          {'type': 'selector', 'tag': 'proxy', 'outbounds': ['auto'], 'default': 'auto'},
          {'type': 'urltest', 'tag': 'auto', 'outbounds': [baseTag, bridgeTag],
            'url': 'https://api.pokrov.space/api/public/authenticated-egress-probe', 'interval': '1m',
            'preferred_outbounds': [baseTag], 'interrupt_exist_connections': false},
        ] else
          {'type': 'selector', 'tag': 'proxy', 'outbounds': [selectedTag], 'default': selectedTag},
        leaf(baseTag), leaf(bridgeTag, detour: detourTag),
        {...leaf(detourTag), 'server': 'mini.example.invalid',
          'uuid': '22222222-2222-4222-8222-222222222222'},
      ],
      'route': {'final': 'proxy'},
      '_meta': {'ru_bridge': {'enabled': true, 'endpoints': [{'id': 'mini', 'label': bridgeLabel}]}},
    };
    Map<String, Object?> candidate(String ref, int priority, {String? bridge}) => {
      'candidate_ref': ref, 'profile_ref': profile, 'node_code': 'us', 'country_code': 'US',
      'protocol': 'vless', 'transport': 'tcp', 'protection': 'reality', 'priority': priority,
      'parameters': {'network': 'tcp', 'flow': '', if (bridge != null) 'bridge_id': bridge},
      'requirements': {'minimum_client_release': bridge == null ? '1.2.0' : '1.5.0+4116',
        'minimum_core_release': null, 'platforms': [os.name],
        'required_features': ['singbox_vless_v1', 'singbox_tls_v1', 'singbox_utls_v1', 'singbox_reality_v1']},
    };
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          queries.add(request.uri.queryParameters);
          request.response.write(jsonEncode({
            'profile_revision': 'us-bridge-fixture', 'config_format': 'singbox-json',
            'transport_profile': profile, 'transport_kind': 'reality', 'config_payload': graph(baseTag),
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'us-bridge-fixture', 'selected_candidate_ref': directRef,
              'candidates': [candidate(directRef, 1), candidate(bridgeRef, overloaded ? 2 : 0, bridge: 'mini')]},
            'candidate_materials': [for (final ref in [directRef, bridgeRef]) {
              'candidate_ref': ref, 'transport_kind': 'reality',
              'config_format': 'singbox-json', 'config_payload': graph(ref == directRef ? baseTag : bridgeTag),
            }],
            'smart_connect': {'eligible': true, 'shortlist': [{'code': 'us', 'country': 'US', 'outbound_tag': baseTag}]},
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': 'paid_unlimited',
              'expiry_at': DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String()},
          }));
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:${server.port}',
      managedCatalogClientRelease: clientRelease,
      supportDirectoryResolver: () async => directory, maxRequestAttempts: 1,
      allExceptRuRuleSetUrlsResolver: (_) => const []);
    final runtime = _Runtime(hostPlatform: os)
      ..supportsCandidates = true
      ..coreVersion = coreRelease
      ..candidateFeatures = const {RuntimeTransportFeature.vless, RuntimeTransportFeature.tls,
        RuntimeTransportFeature.utls, RuntimeTransportFeature.reality}
      ..heldProbeCandidates.add(overloaded ? directRef : bridgeRef);
    if (bridgeDown) runtime.failedProbeCandidates.add(bridgeRef);
    final experience = _ExperienceStore();
    final manager = _manager(runtime, bootstrapper, experienceStore: experience,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      interfaceMode: PokrovInterfaceMode.advanced, preferredCountryCode: 'US',
      firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
    final connecting = manager.connect();
    await Future.any([runtime.probeStarted.future, connecting]);
    expect(manager.status.phase, ConnectionPhase.probing,
      reason: experience.saved.protectionEvents.map((event) => event.detail).join('; '));
    expect(runtime.probedPayloads.map((payload) => payload.materialCandidate?.candidateRef),
        [overloaded ? directRef : bridgeRef]);
    runtime.probeRelease.complete();
    await connecting;
    expect(runtime.probedPayloads.map((payload) => payload.materialCandidate?.candidateRef),
        [if (!overloaded) bridgeRef, if (bridgeDown || overloaded) directRef]);
    expect(runtime.probeTimeouts.first, Duration(seconds: os == HostPlatform.android ? 12 : 8));
    expect(manager.status.phase, ConnectionPhase.connected);
    final staged = runtime.stagedPayloads.single;
    expect(staged.materialCandidate?.candidateRef, bridgeDown || overloaded ? directRef : bridgeRef);
    expect(staged.materialCandidate?.countryCode, 'US');
    expect(staged.resolvedNodeCode, 'us');
    final material = jsonDecode(staged.configPayload) as Map;
    final probe = jsonDecode(runtime.probedPayloads.first.configPayload) as Map;
    final isolated = (probe['outbounds'] as List).cast<Map>().singleWhere((row) => row['tag'] == 'proxy');
    expect(isolated['default'], overloaded ? 'auto' : bridgeTag);
    expect(isolated['outbounds'], [overloaded ? 'auto' : bridgeTag]);
    final rows = (material['outbounds'] as List).cast<Map>();
    final selected = rows.singleWhere((row) => row['tag'] == 'proxy');
    final group = rows.singleWhere((row) => row['tag'] == selected['default']);
    expect(group['outbounds'], unorderedEquals([bridgeTag, baseTag]));
    expect(group['preferred_outbounds'], [overloaded ? baseTag : bridgeTag]);
    final chosen = (material['outbounds'] as List).cast<Map>().singleWhere((row) => row['tag'] == bridgeTag);
    expect(chosen['detour'], detourTag);
    expect((experience.saved.preferredCountryCode, experience.saved.preferredNodeCode,
        experience.saved.preferredCandidateRef, experience.saved.preferredVariantId), ('US', '', '', 'direct'));
    expect(queries.first['selected_country_code'], 'US');
    expect(queries.first['client_release'], clientRelease);
    expect(queries.first['core_release'], coreRelease);
    expect(runtime.activeProbes, isEmpty);
    if (bridgeDown || overloaded) {
      final inputs = ManagedProfileCacheInputs(hostPlatform: os,
          preferredCountryCode: 'US', routeMode: RouteMode.fullTunnel);
      await bootstrapper.markManagedProfileProven(inputs, staged.cacheEntryId);
      final restarted = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:1',
          managedCatalogClientRelease: clientRelease, supportDirectoryResolver: () async => directory);
      final offline = _Runtime(hostPlatform: os)
        ..supportsCandidates = true
        ..coreVersion = coreRelease
        ..candidateFeatures = runtime.candidateFeatures;
      final next = _manager(offline, restarted,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(next.dispose);
      next.restoreConnectionPreferences(experience.saved, const {});
      await next.connect();
      expect(next.status.phase, ConnectionPhase.connected, reason: next.headline);
      expect(offline.probedPayloads, isEmpty);
      final resumed = offline.stagedPayloads.single;
      expect(resumed.resumeProven, isTrue);
      expect(resumed.materialCandidate?.candidateRef, directRef);
      expect(resumed.candidateMaterials, isEmpty);
      final paths = jsonDecode(resumed.configPayload)['outbounds'] as List;
      expect(paths.singleWhere((row) => row['tag'] == 'auto')['preferred_outbounds'],
          [overloaded ? baseTag : bridgeTag]);
    }
  }

  test('US country Auto proves the exact admitted bridge before trying direct', () => checkUsAuto());
  test('US country Auto proves direct on bridge failure and permits its return', () => checkUsAuto(bridgeDown: true));
  test('US country Auto proves direct and restores bridge priority from the Android cache',
      () => checkUsAuto(os: HostPlatform.android, bridgeDown: true));
  test('US country Auto proves direct and keeps priority over a loaded bridge', () => checkUsAuto(overloaded: true));

  test('first connection remembers the observed AS for a desktop uplink', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..supportsCandidates = true;
    final bootstrapper = _CachedBootstrapper()..accessNetworkAsn = 'AS12345';
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(bootstrapper.lastSuccessfulNetworkKey, 'asn:AS12345');
  });

  test('final stats preserve bridge identity and consume the verified attempt once', () async {
    final xhttp = TransportCandidate(candidateRef: 'de:xhttp', profileRef: 'xhttp',
      nodeCode: 'de', countryCode: 'DE', protocol: 'vless', transport: 'xhttp',
      protection: 'reality', priority: 1, network: 'tcp', flow: '',
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final bootstrapper = _StatsBootstrapper()
      ..candidates = [_candidates.first, xhttp]
      ..materialConfigPayload =
          '{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[{"type":"socks","tag":"node","server":"127.0.0.1","server_port":1080,"detour":"bridge"},{"type":"socks","tag":"bridge","server":"127.0.0.1","server_port":1081},{"type":"selector","tag":"proxy","outbounds":["node"]},{"type":"direct","tag":"direct"}],"route":{"final":"proxy"},"_meta":{"runtime_variant_probe":{"mappings":[{"id":"ru-spb","outbound_tag":"node"}]}}}'
      ..exactProfileDelay = const Duration(milliseconds: 30);
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true
      ..failedProbeProfiles.add(_candidates.first.candidateRef);
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({
      'countries': [{'code': 'DE', 'country': 'Germany', 'cities': [
        {'code': 'de', 'city': 'Berlin', 'variants': [
          {'id': 'direct', 'label': 'Direct'}, {'id': 'ru-spb', 'label': 'Bridge'},
        ]},
      ]}],
    }));
    await manager.setPreferredLocation('de', 'ru-spb');
    runtime.connectFailure = StateError('native activation failed');
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(bootstrapper.actualReports.singleWhere((report) => report['runtime_phase'] == 'failed')['candidate_variant'],
        'ru-spb');
    await manager.disconnect();
    await manager.setPreferredLocation('de', 'ru-spb');
    bootstrapper.actualReports.clear();
    bootstrapper.reports.clear();
    runtime.connectFailure = null;
    final reportGate = Completer<void>();
    bootstrapper.runningReportGate = reportGate;
    addTearDown(() { if (!reportGate.isCompleted) reportGate.complete(); });
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    await manager.refresh();
    final running = bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'running').toList();
    expect(running.length, greaterThan(1), reason: 'a healthy refresh overlaps the delayed success report');
    expect(running.where((report) => report['duration_ms'] != null), hasLength(1));
    reportGate.complete();
    bootstrapper.runningReportGate = null;
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.reports.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.reports, hasLength(1));
    expect(bootstrapper.reports.single['candidate_ref'], 'de:xhttp');
    expect(bootstrapper.reports.single['candidate_transport'], 'xhttp_reality');
    final probes = (bootstrapper.reports.single['candidate_probes'] as List).cast<Map<String, Object?>>();
    expect(probes.map((item) => item['candidate_ref']),
        containsAll(['de:profile_0', 'de:xhttp']));
    expect(probes.where((item) => item['connected'] == true).single['candidate_ref'], 'de:xhttp');
    expect(probes.map((item) => item['candidate_variant']), everyElement('ru-spb'));
    await manager.disconnect();
    bootstrapper.materialConfigPayload = null;
    final awg = TransportCandidate(candidateRef: 'ch:awg31_lab', profileRef: 'awg31_lab',
      nodeCode: 'ch', countryCode: 'CH', protocol: 'awg', transport: 'udp',
      protection: 'awg31', priority: 0, network: 'udp', flow: '',
      minimumClientRelease: '1.2.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    bootstrapper.candidates = [awg];
    manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({
      'countries': [{'code': 'CH', 'country': 'Switzerland', 'cities': [
        {'code': 'ch', 'city': 'Zurich', 'variants': [{'id': 'direct', 'label': 'Direct'}]},
      ]}],
    }));
    await manager.setPreferredLocation('ch', 'direct');
    bootstrapper.actualReports.clear();
    runtime.connectFailure = StateError('new direct activation failed');
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    final failed = bootstrapper.actualReports.singleWhere((report) => report['runtime_phase'] == 'failed');
    expect(failed['candidate_ref'], awg.candidateRef);
    expect(failed['selected_node_code'], 'ch', reason: 'the attempted candidate replaces the previous active DE node in telemetry');
    expect(failed['candidate_variant'],
        isEmpty, reason: 'the new direct material must not inherit the previous active bridge');
  });

  test('routing changes supersede candidate probes without reporting exhaustion', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-candidate-superseded-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory,
    );
    final bootstrapper = _StatsBootstrapper(bundle: true)
      ..candidates = [_candidates[1], _candidates[0]];
    final runtime = _Runtime()..supportsCandidates = true..holdProbes = true;
    final manager = _manager(runtime, bootstrapper, observability: observability);
    addTearDown(manager.dispose);
    final connecting = manager.connect();
    await runtime.probeStarted.future;
    await Future<void>.delayed(Duration.zero);
    expect(runtime.activeProbes, hasLength(2));
    final attempt = manager.attemptId;
    manager.setRoutingPreferences(const PokrovRoutingPreferences.defaults()
        .copyWith(autoConnectOnUntrustedWifi: true));
    expect(manager.attemptId, attempt);
    runtime.probeRelease.complete();
    await connecting;
    await observability.flush();
    expect(bootstrapper.actualReports.where((report) => report['error_code'] == 'CONN-008'),
        isEmpty, reason: 'a routing revision supersedes its probe instead of exhausting candidates');
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(manager.status.phase, ConnectionPhase.disconnected);
    final oldEvents = observability.connectionTimelineBreadcrumbs;
    expect(oldEvents.where((event) => event.name == 'app.connection.candidate_probe.finished'), isEmpty);
    expect(oldEvents.singleWhere((event) => event.name == 'app.connection.attempt.finished').outcome.wireValue,
        'cancelled');
    runtime.holdProbes = false;
    await manager.connect();
    await observability.flush();
    expect(manager.status.phase, ConnectionPhase.connected);
    final probes = observability.connectionTimelineBreadcrumbs
        .where((event) => event.name == 'app.connection.candidate_probe.finished');
    expect(probes, isNotEmpty);
    expect(probes.map((event) => event.generation), everyElement(2));
    expect(probes.map((event) => event.failureKind), everyElement('none'));
  });

  test('exhausted native candidates retain the early start and terminal Core error', () async {
    const probeError = {'operation': 'read_body', 'cause': 'unexpected_eof', 'cancel_state': 'active',
      'target': 'owned_reserve', 'request': 'egress_64k', 'elapsed_ms': 100,
      'stage_started_ms': 700, 'duration_ms': 800,
      'primary_error': {'operation': 'read_headers', 'cause': 'timeout', 'cancel_state': 'deadline',
        'target': 'owned_api', 'request': 'egress_204', 'elapsed_ms': 300,
        'stage_started_ms': 200, 'duration_ms': 500}};
    final directory = await Directory.systemTemp.createTemp('pokrov-candidate-failure-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory,
    );
    final profileGate = Completer<void>();
    final bootstrapper = _StatsBootstrapper()
      ..candidates = [_candidates.first, _CachedBootstrapper.alternatives[1]]
      ..gate = profileGate;
    final runtime = _Runtime()
      ..supportsCandidates = true
      ..failedProbeProfiles.addAll(bootstrapper.candidates.map((item) => item.candidateRef))
      ..probeStages[bootstrapper.candidates.first.candidateRef] = 'proxy_dial'
      ..probeStages[bootstrapper.candidates.last.candidateRef] = 'http_64k'
      ..probeFailureKinds[bootstrapper.candidates.last.candidateRef] = 'probe_failed'
      ..probeHTTP64KFailures[bootstrapper.candidates.last.candidateRef] = 'body_short'
      ..probeErrors[bootstrapper.candidates.last.candidateRef] = probeError
      ..probeHTTP64KObservations[bootstrapper.candidates.last.candidateRef] = const {
        'target': 'owned_reserve', 'status': 200, 'received_bytes': 32768, 'expected_bytes': 65536};
    var permissionRequests = 0;
    final experienceStore = _ExperienceStore();
    final manager = _manager(runtime, bootstrapper, observability: observability,
        experienceStore: experienceStore,
        authorizeAndroid: () async { permissionRequests++; return true; });
    addTearDown(manager.dispose);

    final connecting = manager.connect();
    await bootstrapper.entered.future;
    expect(bootstrapper.runtimeCalls.single['runtime_phase'], 'connect_requested',
        reason: 'the attempt starts before managed profile preparation completes');
    profileGate.complete();
    await connecting;
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(permissionRequests, 0);
    expect(runtime.connectCalls, 0);
    expect(runtime.stagedPayloads, isEmpty);
    expect(manager.snapshot?.effectiveProfileSource, isNull);
    expect(bootstrapper.actualReports.singleWhere((call) => call['runtime_phase'] == 'failed')['candidate_ref'],
        isEmpty, reason: 'public discovery does not adopt an active candidate');
    expect(manager.transportCatalog?.candidates.map((candidate) => candidate.candidateRef),
        bootstrapper.candidates.map((candidate) => candidate.candidateRef),
        reason: 'verified choices survive first-connection probe exhaustion');
    expect(bootstrapper.runtimeCalls.singleWhere((call) => call['runtime_phase'] == 'failed'),
        {'runtime_phase': 'failed', 'error_code': 'CONN-008'});
    expect(bootstrapper.reports.single['candidate_probes'], hasLength(2));
    await observability.flush();
    final reportedProbes = (bootstrapper.reports.single['candidate_probes'] as List)
        .cast<Map<String, Object?>>();
    expect(reportedProbes.map((probe) => probe['probe_stage']),
        unorderedEquals(['proxy_dial', 'http_64k']));
    expect(reportedProbes.every((probe) => !probe.containsKey('http_64k_failure')), isTrue,
        reason: 'the existing D8 candidate report contract is unchanged');
    expect(reportedProbes.every((probe) => !probe.containsKey('http_64k_observation')), isTrue);
    expect(reportedProbes.last['probe_error'], probeError);
    final events = await File(
      '${directory.path}/pokrov-observability/operational-events.v1.0.jsonl',
    ).readAsLines();
    final probes = events.map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((event) => event['name'] == 'app.connection.candidate_probe.finished');
    expect(probes.map((event) => (event['attributes'] as Map)['probe_stage']),
        unorderedEquals(['proxy_dial', 'http_64k']));
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs,
    );
    expect((report.timelineAttempts.last.probeFailureKind, report.timelineAttempts.last.probeStage,
        report.timelineAttempts.last.http64kFailure), ('probe_failed', 'http_64k', 'body_short'));
    expect(report.timelineAttempts.last.http64kObservation,
        {'target': 'owned_reserve', 'status': 200, 'received_bytes': 32768, 'expected_bytes': 65536});
    expect(report.timelineAttempts.last.probeError, probeError);
    expect(report.supportDiagnosticFields(), containsPair('attempt_number', report.timelineAttempts.last.generation));
    expect(report.supportDiagnosticFields(), containsPair('probe_operation', probeError['operation']));
    expect(report.supportDiagnosticFields(), containsPair('probe_cause', probeError['cause']));
    final terminal = events.map((line) => jsonDecode(line) as Map<String, dynamic>)
        .singleWhere((event) => event['name'] == 'app.connection.attempt.finished');
    expect(terminal['error'], {'code': 'CONN-008', 'origin': 'core'});
    expect(terminal['outcome'], 'failed');
    await manager.setInterfaceMode(PokrovInterfaceMode.advanced);
    await manager.setPreferredCandidate(_CachedBootstrapper.alternatives[1].candidateRef);
    expect(experienceStore.saved.preferredCandidateRef, _CachedBootstrapper.alternatives[1].candidateRef);
    expect(runtime.connectCalls, 0);
    expect(runtime.stagedPayloads, isEmpty,
        reason: 'pinning AWG after failure does not start or stage another attempt');
  });

  test('native Windows egress facts survive diagnostics and support summary', () {
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: const RuntimeSnapshot(hostPlatform: HostPlatform.windows, lane: RuntimeLane.windowsService,
        phase: RuntimePhase.configStaged, artifactDirectory: null, coreBinaryPath: null,
        helperBinaryPath: null, stagedConfigPath: null, supportsLiveConnect: true,
        canInitialize: true, canConnect: true, message: 'fixture',
        lastFailureKind: 'core_egress_response_timeout',
        egressProbeObservation: (stage: 'response', outcome: 'timeout', errorDomain: 'winhttp', errorCode: 12002, elapsedMs: 6000,
          target: 'owned_reserve', ownerRemainingMsAtEntry: 1425, dnsAAccepted: true, httpLocalIsTun: true)),
      statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: '4191', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false);
    expect(report.copyWith().supportDiagnosticFields(), containsPair('egress_stage', 'response'));
    expect(report.supportDiagnosticFields(), containsPair('egress_error_domain', 'winhttp'));
    expect(report.supportDiagnosticFields(), containsPair('egress_error_code', 12002));
    expect(report.supportDiagnosticFields(), containsPair('egress_target', 'owned_reserve'));
    expect(report.supportDiagnosticFields(), containsPair('egress_owner_remaining_ms_at_entry', 1425));
    expect(report.supportDiagnosticFields(), containsPair('egress_dns_a_accepted', true));
    expect(report.supportDiagnosticFields(), containsPair('egress_http_local_is_tun', true));
  });

  test('current diagnostic card separates rejected candidate material from native failure', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-candidate-prepare-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory,
    );
    final vless = _candidates.first;
    final awg = _CachedBootstrapper.alternatives[1];
    final bootstrapper = _StatsBootstrapper()
      ..candidates = [vless, awg]
      ..exactProfileDelay = const Duration(milliseconds: 30)
      ..exactProfileFailure = const TransportManifestFailure('transport_catalog_profile_mismatch');
    final runtime = _Runtime()
      ..supportsCandidates = true
      ..failedProbeProfiles.add(vless.candidateRef)
      ..probeFailureKinds[vless.candidateRef] = 'connect_failed'
      ..probeStages[vless.candidateRef] = 'proxy_dial';
    final manager = _manager(runtime, bootstrapper, observability: observability);
    addTearDown(manager.dispose);

    await manager.connect();
    await observability.flush();

    expect(runtime.probedProtocols, ['vless'], reason: 'rejected AWG material never reaches the native callback');
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    final breadcrumbs = observability.connectionTimelineBreadcrumbs;
    final native = breadcrumbs.singleWhere((event) => event.name == 'app.connection.candidate_probe.finished' &&
        event.failureKind == 'connect_failed');
    expect(native.probeStage, 'proxy_dial');
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'failed', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: '4115', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, timelineBreadcrumbs: breadcrumbs,
    );
    final current = report.timelineAttempts.last;
    expect(native.generation, current.generation);
    expect((current.probeFailureKind, current.probeStage), ('invalid_profile', 'parse_profile'),
        reason: 'closed material rejection must survive selector exhaustion in the current card');
    final ownProfile = current.entries.singleWhere((entry) => entry.phaseKey == 'profile');
    expect((ownProfile.prepareReason, ownProfile.errorOrigin?.name),
        ('candidate_selection_exhausted', 'core'));
    await observability.runConnectionAction(manager.disconnect, beginsWithDisconnect: true);
    await observability.flush();
    final stoppedReport = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'stopped', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: '4116', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, timelineBreadcrumbs: observability.connectionTimelineBreadcrumbs,
    );
    final ownFailedAttempt = stoppedReport.timelineAttempts
        .singleWhere((attempt) => attempt.generation == current.generation);
    expect((ownFailedAttempt.probeFailureKind, ownFailedAttempt.probeStage),
        ('invalid_profile', 'parse_profile'), reason: 'Stop must not erase the failed attempt receipt');
    expect(stoppedReport.timelineAttempts.last.generation, greaterThan(current.generation));
    expect((stoppedReport.timelineAttempts.last.probeFailureKind, stoppedReport.timelineAttempts.last.probeStage),
        (null, null), reason: 'the new Stop attempt must not inherit the old failure');
    final retainedProfile = ownFailedAttempt.entries.singleWhere((entry) => entry.phaseKey == 'profile');
    expect((retainedProfile.prepareReason, retainedProfile.errorOrigin?.name),
        ('candidate_selection_exhausted', 'core'));
    expect(stoppedReport.timelineAttempts.last.entries
        .every((entry) => entry.prepareReason == null && entry.errorOrigin == null), isTrue);
    final supportEvent = DiagnosticEventRecord(
      occurredAt: ownFailedAttempt.entries.last.occurredAtUtc, subsystem: 'candidate_probe',
      stage: ownFailedAttempt.probeStage!, outcome: 'failed',
      candidateFailureKind: ownFailedAttempt.probeFailureKind,
    ).toJson();
    expect(supportEvent['candidate_failure_kind'], 'invalid_profile');
    expect(supportEvent.containsKey('failure_kind'), isFalse);
    expect(() => DiagnosticEventRecord(
      occurredAt: DateTime.now().toUtc(), subsystem: 'candidate_probe', stage: 'probe', outcome: 'failed',
      candidateFailureKind: 'unknown_sensitive_reason',
    ), throwsArgumentError);
  });

  test('proven Windows connection retries a probe batch after stats delivery fails', () async {
    final direct = TransportCandidate(candidateRef: 'warp:warp_free:warp_direct',
      profileRef: 'warp_free', nodeCode: '', countryCode: 'ZZ', protocol: 'warp',
      transport: 'udp', protection: 'warp', priority: 0, network: 'udp', flow: '',
      minimumClientRelease: '1.5.0', minimumCoreRelease: '1.2.8',
      platforms: {HostPlatform.windows}, requiredFeatures: const {}, warpMode: 'warp_direct');
    final bootstrapper = _StatsBootstrapper(warpEnabled: true, bundle: true)
      ..candidates = [direct]..failFirstRunningReport = true;
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.9'
      ..probeDuration = const Duration(milliseconds: 321);
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);

    await manager.setWarpRuntimeConsent(true);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    final failureDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.failedRunningReports == 0 && DateTime.now().isBefore(failureDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.failedRunningReports, 1);
    await manager.refresh();
    final reportDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.reports.isEmpty && DateTime.now().isBefore(reportDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.reports, hasLength(1));
    expect(bootstrapper.reports.single['connected'], true);
    expect(bootstrapper.reports.single['candidate_ref'], direct.candidateRef);
    expect(bootstrapper.reports.single['candidate_transport'], 'warp');
    expect(bootstrapper.actualReports.where((report) => report['candidate_ref'] == direct.candidateRef)
        .map((report) => report['selected_node_code']), everyElement(isEmpty));
    final probes = (bootstrapper.reports.single['candidate_probes'] as List).cast<Map<String, Object?>>();
    expect(probes, [{'candidate_ref': direct.candidateRef, 'candidate_transport': 'warp',
      'stage': 'probe', 'connected': true, 'failure_kind': '', 'duration_ms': 321}]);
    await manager.refresh();
    expect(bootstrapper.reports, hasLength(1));

    await manager.disconnect();
    final hy2 = _CachedBootstrapper.alternatives[2];
    final awg = _CachedBootstrapper.alternatives[1];
    bootstrapper
      ..candidates = [hy2]..failFirstRunningReport = true
      ..failedProbeReportCandidates.add(hy2.candidateRef);
    runtime.probeDuration = const Duration(milliseconds: 1018);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    final nextFailureDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.failedRunningReports < 2 && DateTime.now().isBefore(nextFailureDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.failedRunningReports, 2);
    await manager.disconnect();
    bootstrapper.candidates = [awg];
    runtime.probeDuration = const Duration(milliseconds: 1852);
    await manager.connect();
    final nextReportDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.reports.length < 2 && DateTime.now().isBefore(nextReportDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.reports, hasLength(2));
    expect(bootstrapper.reports.last['attempt_number'], 3);
    expect(bootstrapper.reports.last['candidate_probes'], [
      {'candidate_ref': awg.candidateRef, 'candidate_transport': 'awg31',
        'stage': 'probe', 'connected': true, 'failure_kind': '', 'duration_ms': 1852},
    ], reason: 'a failed HY2 delivery cannot enter the next AWG attempt');
  });

  test('late probe acknowledgement preserves the next attempt batch', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-probe-ack-');
    addTearDown(() => directory.delete(recursive: true));
    final observability = await PokrovClientObservability.start(
        hostPlatform: HostPlatform.windows, directoryResolver: () async => directory);
    final hy2 = _CachedBootstrapper.alternatives[2];
    final awg = _CachedBootstrapper.alternatives[1];
    final reportGate = Completer<void>();
    addTearDown(() { if (!reportGate.isCompleted) reportGate.complete(); });
    final bootstrapper = _StatsBootstrapper()
      ..candidates = [hy2]..runningReportGate = reportGate;
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.9'
      ..probeDuration = const Duration(milliseconds: 1018);
    final firstSession = FirstSessionCoordinator(store: _FirstLaunchStore());
    await firstSession.loadPersistedCompletion();
    final manager = _manager(runtime, bootstrapper, observability: observability,
        firstSessionCoordinator: firstSession,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);

    await manager.connect();
    await manager.disconnect();
    bootstrapper
      ..candidates = [awg]..runningReportGate = null;
    runtime.probeDuration = const Duration(milliseconds: 1852);
    await manager.connect();
    expect(bootstrapper.reports, isEmpty);
    reportGate.complete();
    final oldReportDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.reports.isEmpty && DateTime.now().isBefore(oldReportDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.reports.single['attempt_number'], 1);
    expect(bootstrapper.reports.single['candidate_ref'], hy2.candidateRef);
    expect(manager.status.runtimeStatsDelivery?.attemptNumber, 2,
        reason: 'the late old ACK cannot replace the current attempt receipt');
    await manager.refresh();
    final newReportDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.reports.length < 2 && DateTime.now().isBefore(newReportDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(bootstrapper.reports, hasLength(2));
    expect(bootstrapper.reports.last['attempt_number'], 2);
    expect(manager.status.runtimeStatsDelivery?.acknowledged, isTrue);
    final diagnostics = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'connected', warpState: 'disabled',
      now: DateTime.now().toUtc(), appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber, releaseChannel: 'private',
      candidateLabel: 'fixture', encryptedDeliveryAvailable: false,
      runtimeStatsDelivery: manager.status.runtimeStatsDelivery,
    );
    expect(diagnostics.copyWith().runtimeStatsDelivery?.attemptNumber, 2);
    expect(bootstrapper.reports.last['candidate_probes'], [
      {'candidate_ref': awg.candidateRef, 'candidate_transport': 'awg31',
        'stage': 'probe', 'connected': true, 'failure_kind': '', 'duration_ms': 1852},
    ], reason: 'the old POST acknowledges only its own map objects');
    await observability.flush();
    final events = await File(
        '${directory.path}/pokrov-observability/operational-events.v1.0.jsonl').readAsLines();
    expect(events.map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((event) => event['name'] == 'app.runtime.stats_delivery.finished'), isEmpty,
        reason: 'a late acknowledgement cannot fail delivery with RangeError');

    final terminalGate = Completer<void>();
    addTearDown(() { if (!terminalGate.isCompleted) terminalGate.complete(); });
    bootstrapper
      ..failRunningDelivery = true
      ..runningReportGate = terminalGate;
    await manager.refresh();
    await manager.resume();
    final observedReceipt = manager.status.runtimeStatsDelivery!;
    expect(observedReceipt.runtimePhase, 'runtime_observed');
    expect(observedReceipt.acknowledged, isTrue);
    terminalGate.complete();
    final terminalDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (bootstrapper.failedRunningReports == 0 && DateTime.now().isBefore(terminalDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final terminalReceipt = manager.status.runtimeStatsDelivery!;
    expect(terminalReceipt.runtimePhase, 'running',
        reason: 'a late terminal receipt must not be hidden by a newer observation ACK');
    expect(terminalReceipt.reportSequence, lessThan(observedReceipt.reportSequence));
    expect((terminalReceipt.enqueued, terminalReceipt.acknowledged, terminalReceipt.httpStatus),
        (false, false, null), reason: 'failed enqueue is not an ACK');
    bootstrapper.runningReportGate = null;
    await manager.refresh();
    await manager.resume();
    final newerTerminal = manager.status.runtimeStatsDelivery!;
    expect(newerTerminal.runtimePhase, 'running');
    expect(newerTerminal.reportSequence, greaterThan(terminalReceipt.reportSequence));
    expect(newerTerminal.acknowledged, isFalse,
        reason: 'a later observation ACK cannot erase the current terminal delivery failure');
    bootstrapper.failRunningDelivery = false;
    await manager.refresh();
    expect(manager.status.runtimeStatsDelivery?.acknowledged, isTrue,
        reason: 'a newer terminal receipt can settle delivery');
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
  test('cold ${platform.name} readiness exposes cached transports before an unavailable API without Connect', () async {
    final refreshGate = Completer<void>();
    final bootstrapper = _CachedBootstrapper()..cacheRefreshGate = refreshGate.future;
    final runtime = _Runtime(hostPlatform: platform)
      ..supportsCandidates = true..coreVersion = '1.2.9'
      ..phase = platform == HostPlatform.android ? RuntimePhase.configStaged : RuntimePhase.artifactReady
      ..coreInitializationPending = platform == HostPlatform.android;
    var consentRequests = 0;
    final manager = _manager(runtime, bootstrapper,
      authorizeAndroid: () async { consentRequests++; return true; },
      authorizeWindows: () async { consentRequests++; return PokrovWindowsTunnelAuthorization.allowed; });
    addTearDown(manager.dispose);

    manager.markExperienceLoaded();
    await Future<void>.delayed(Duration.zero);
    expect(manager.transportCatalog, isNull);
    expect(bootstrapper.refreshedCoreReleases, isEmpty);
    expect(runtime.value(runtime.phase).coreVersion, isNull);
    expect(runtime.value(runtime.phase).transportCapabilities, isNull);
    if (platform == HostPlatform.android) {
      expect(runtime.value(runtime.phase).stagedConfigPath, isNotNull,
          reason: 'restoring a profile pointer does not initialize the loaded Core');
    }
    await manager.refresh();
    expect(manager.snapshot?.phase, RuntimePhase.initialized);
    expect(manager.snapshot?.coreVersion, '1.2.9');
    await bootstrapper.cacheRefreshEntered.future.timeout(const Duration(seconds: 3));
    expect(manager.transportCatalog?.candidates.map((candidate) => candidate.protocol),
        ['vless', 'awg', 'hysteria2']);
    refreshGate.completeError(const SocketException('offline'));
    await Future<void>.delayed(Duration.zero);
    await manager.refresh();
    expect(bootstrapper.refreshedCoreReleases, ['1.2.9'], reason: 'unchanged snapshots do not refetch');
    expect(manager.transportCatalog?.candidates, _CachedBootstrapper.alternatives);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(runtime.handoffCalls, 0);
    expect(runtime.calls.where((call) => call == 'initialize'), hasLength(1));
    expect(consentRequests, 0);
  });
  }

  test('catalog refresh releases a stalled cache read and ignores its late result', () async {
    final bootstrapper = _CachedBootstrapper();
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.12'..phase = RuntimePhase.initialized;
    final manager = _manager(runtime, bootstrapper,
      actionTimeout: const Duration(milliseconds: 50));
    addTearDown(manager.dispose);
    await manager.refresh();
    await manager.refreshTransportCatalog(force: true);
    final previous = await bootstrapper.loadCachedManagedProfile(
      const ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel));
    final stalled = Completer<ManagedProfilePayload?>();
    bootstrapper.cacheLoadGate = stalled.future;

    expect(await manager.refreshTransportCatalog(force: true)
        .timeout(const Duration(seconds: 1)), isFalse);
    expect(manager.transportCatalog?.revision, 'cached');
    bootstrapper
      ..cacheLoadGate = null
      ..refreshedCatalog = TransportCandidateCatalog(revision: 'new-node',
        selectedCandidateRef: _CachedBootstrapper.alternatives.first.candidateRef,
        candidates: _CachedBootstrapper.alternatives);
    expect(await manager.refreshTransportCatalog(force: true), isTrue,
      reason: 'a failed refresh must leave the next explicit action usable');
    stalled.complete(previous);
    await Future<void>.delayed(Duration.zero);
    expect(manager.transportCatalog?.revision, 'new-node',
      reason: 'an expired read cannot replace the newer catalog');
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
  });

  test('explicit Locations refresh follows the latest country after an in-flight refresh', () async {
    const directRef = 'us:legacy_reality_fallback';
    Map<String, Object?> candidate({bool bridge = false}) => {
      'candidate_ref': bridge ? '$directRef:bridge_mini' : directRef,
      'profile_ref': 'legacy_reality_fallback', 'node_code': 'us', 'country_code': 'US',
      'protocol': 'vless', 'transport': 'tcp', 'protection': 'reality', 'priority': bridge ? 1 : 0,
      'parameters': {'network': 'tcp', 'flow': '', if (bridge) 'bridge_id': 'mini'},
      'requirements': {'minimum_client_release': bridge ? '1.5.0+4116' : '1.2.0', 'minimum_core_release': null,
        'platforms': ['windows'], 'required_features': ['singbox_vless_v1', 'singbox_tls_v1', 'singbox_utls_v1', 'singbox_reality_v1']},
    };
    TransportCandidateCatalog catalog({required bool bridge}) => decodeManagedTransportCatalog({
      'schema_version': 'pokrov-transport-catalog-v1', 'revision': bridge ? 'ready-mini' : 'before-admission',
      'selected_candidate_ref': directRef, 'candidates': [candidate(), if (bridge) candidate(bridge: true)],
    }, platform: HostPlatform.windows, clientRelease: '1.5.0+4119', runtimeFeatures: RuntimeTransportFeature.values.toSet());
    final bootstrapper = _CachedBootstrapper()..cachedCatalog = catalog(bridge: false);
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.12'..phase = RuntimePhase.initialized;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      interfaceMode: PokrovInterfaceMode.advanced,
      preferredVariantId: 'direct', firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
    await manager.refresh();
    manager.markExperienceLoaded();
    await bootstrapper.cacheRefreshEntered.future;
    await Future<void>.delayed(Duration.zero);
    expect(manager.transportCatalog?.revision, 'before-admission');
    expect(bootstrapper.refreshedInputs, hasLength(1));
    bootstrapper.refreshedCatalog = catalog(bridge: true);
    await manager.refreshTransportCatalog();
    expect(manager.transportCatalog?.revision, 'before-admission', reason: 'navigation reuses the catalog');
    final gate = Completer<void>();
    bootstrapper.cacheRefreshGate = gate.future;
    final refresh = manager.refreshTransportCatalog(force: true);
    await Future<void>.delayed(Duration.zero);
    expect(bootstrapper.refreshedInputs, hasLength(2));
    await manager.setPreferredCountry('US');
    final repeatedRefresh = manager.refreshTransportCatalog(force: true);
    gate.complete();
    await Future.wait([refresh, repeatedRefresh]);
    expect(manager.transportCatalog?.revision, 'ready-mini');
    expect(manager.transportCatalog?.candidates.last.bridgeId, 'mini');
    expect(manager.transportCatalog?.candidates.last.countryCode, 'US');
    expect(bootstrapper.refreshedInputs, hasLength(3), reason: 'country change queues one latest refresh, not one per tap');
    expect(bootstrapper.refreshedInputs.last.preferredCountryCode, 'US');
    expect(bootstrapper.nodePreferences, isEmpty, reason: 'metadata refresh does not rewrite the preference pin');
    expect(manager.materialCandidate?.candidateRef, directRef);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(runtime.handoffCalls, 0);
  });

  test('stopped country changes refresh CH Naive and Auto without Connect', () async {
    final de = _candidates.first;
    final ch = TransportCandidate(candidateRef: 'ch:reality', profileRef: 'reality',
      nodeCode: 'ch', countryCode: 'CH', protocol: 'vless', transport: 'tcp', protection: 'reality',
      priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final naive = TransportCandidate(candidateRef: 'ch:naive_h2', profileRef: 'naive_h2',
      nodeCode: 'ch', countryCode: 'CH', protocol: 'naive', transport: 'h2', protection: 'tls',
      priority: 1, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: {RuntimeTransportFeature.naiveH2, RuntimeTransportFeature.tls});
    final chCatalog = TransportCandidateCatalog(revision: 'ch',
      selectedCandidateRef: ch.candidateRef, candidates: [ch, naive]);
    final autoCatalog = TransportCandidateCatalog(revision: 'auto',
      selectedCandidateRef: de.candidateRef, candidates: [de, ch, naive]);
    final bootstrapper = _CachedBootstrapper()..cachedCatalog = TransportCandidateCatalog(
      revision: 'de', selectedCandidateRef: de.candidateRef, candidates: [de]);
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.12'..phase = RuntimePhase.initialized;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      interfaceMode: PokrovInterfaceMode.advanced, preferredCountryCode: 'DE',
      firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
    await manager.refresh();
    await manager.refreshTransportCatalog(force: true);
    expect(manager.transportCatalog?.candidates, [de]);

    final countryGate = Completer<void>();
    final autoGate = Completer<void>();
    addTearDown(() {
      if (!countryGate.isCompleted) countryGate.complete();
      if (!autoGate.isCompleted) autoGate.complete();
    });
    bootstrapper
      ..cacheAvailable = false..cacheRefreshGate = countryGate.future..refreshedCatalog = chCatalog;
    await manager.setPreferredCountry('CH');
    await Future<void>.delayed(Duration.zero);
    expect(manager.transportCatalog, isNull, reason: 'the DE catalog is not presented as the CH selection');
    expect(bootstrapper.refreshedInputs, hasLength(2));
    expect(bootstrapper.refreshedInputs.last.preferredCountryCode, 'CH');
    final countryRefresh = manager.refreshTransportCatalog(force: true);
    bootstrapper.cacheAvailable = true;
    countryGate.complete();
    await countryRefresh;
    expect(manager.transportCatalog?.candidates, [ch, naive]);

    bootstrapper
      ..cacheAvailable = false..cacheRefreshGate = autoGate.future..refreshedCatalog = autoCatalog;
    await manager.setAutomaticLocation();
    await Future<void>.delayed(Duration.zero);
    expect(manager.transportCatalog, isNull, reason: 'the CH catalog is not presented as all countries');
    expect(bootstrapper.refreshedInputs, hasLength(3));
    expect(bootstrapper.refreshedInputs.last.preferredCountryCode, isEmpty);
    final autoRefresh = manager.refreshTransportCatalog(force: true);
    bootstrapper.cacheAvailable = true;
    autoGate.complete();
    await autoRefresh;
    expect(manager.transportCatalog?.candidates, [de, ch, naive]);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(runtime.handoffCalls, 0);
  });

  testWidgets('Home keeps the pending profile reason and retry action visible', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final bootstrapper = _StartupAccountBootstrapper()
      ..failure = const BootstrapFailure('pending', operationalCode: 'API-011');
    var nativeConnects = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.connect') nativeConnects++;
      return {'phase': 'initialized', 'supportsLiveConnect': true,
        'canInitialize': false, 'canConnect': true};
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _ExperienceStore(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
      windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('connect-action')));
    await tester.pumpAndSettle();
    expect(find.text('Сервер ещё не подготовил подключение. Попробуй ещё раз позже.'), findsOneWidget,
        reason: 'the persistent error card replaces the duplicate snackbar');
    await tester.pump(const Duration(seconds: 6));
    final card = find.byType(ui.WarnCard);
    expect(find.descendant(of: card,
      matching: find.text('Сервер ещё не подготовил подключение. Попробуй ещё раз позже.')), findsOneWidget);
    expect(find.textContaining('Похоже, сеть мешает'), findsNothing);
    expect(nativeConnects, 0);
    final previousAttempts = bootstrapper.resolutions.length;
    expect(find.text('Подключить'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('connect-action')));
    await tester.pumpAndSettle();
    expect(bootstrapper.resolutions.length, previousAttempts + 1);
    expect(nativeConnects, 0);
  });

  testWidgets('a working VPN and an unreachable POKROV service remain separate checks', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final methods = <String>[];
    final firstRead = Completer<void>();
    var readable = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      if (call.method == 'runtimeEngine.snapshot') await firstRead.future;
      if (call.method == 'runtimeEngine.snapshot' && !readable) throw PlatformException(code: 'unavailable');
      return {'phase': 'running', 'supportsLiveConnect': true, 'canConnect': true,
        'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy',
        'dnsReady': true, 'coreEgressValidated': true};
    });
    final response = Completer<PokrovHttpsProbeResult>();
    var calls = 0;
    tester.view.physicalSize = const Size(1280, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.reset();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: _StartupAccountBootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _ExperienceStore(), themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
      protectionProbe: (_) async => ++calls == 1
          ? const PokrovHttpsProbeResult.degraded(detail: 'Сервис не ответил.') : await response.future,
    )));
    await tester.pump(const Duration(milliseconds: 100));
    final checking = tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen));
    expect(checking.onToggle, isNull);
    expect(checking.data.statusLabel, 'Проверяем состояние VPN…');
    expect(checking.data.actionLabel, 'Проверяем…');
    firstRead.complete();
    await tester.pumpAndSettle();
    tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen)).onOpenStatus!();
    await tester.pumpAndSettle();
    ui.StatusSheet status() => tester.widget<ui.StatusSheet>(find.byType(ui.StatusSheet));
    ui.StatusRow row(String name) => status().data.rows.singleWhere((r) => r.title == name);
    expect(row('Связь с POKROV').ok, isFalse);
    expect(row('Выход через VPN').ok, isTrue);
    expect(row('Поиск адресов').detail, 'Настроен на устройстве');
    status().onPrimary!();
    await tester.pump();
    expect(status().onPrimary, isNull);
    response.complete(const PokrovHttpsProbeResult.healthy());
    await tester.pumpAndSettle();
    expect(row('Связь с POKROV').ok, isTrue);
    readable = false;
    status().onPrimary!();
    await tester.pumpAndSettle();
    expect(status().data.title, 'Не удалось проверить VPN');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    final home = tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen));
    expect(home.data.statusLabel, 'Статус VPN неизвестен');
    expect(home.data.actionLabel, 'Проверить снова');
    readable = true;
    home.onToggle!();
    await tester.pumpAndSettle();
    expect(row('Выход через VPN').ok, isTrue);
    expect(methods, isNot(contains('runtimeEngine.disconnect')));
    expect(methods, isNot(contains('runtimeEngine.connect')));
  });

  testWidgets('Home preserves disconnect while protection is retained', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var disconnects = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.disconnect') {
        disconnects++;
        return {'phase': 'initialized', 'canConnect': true};
      }
      return {'phase': 'running', 'supportsLiveConnect': true, 'canConnect': true,
        'protectionRetained': true, 'lastFailureKind': 'protected_handoff_failed'};
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: _StartupAccountBootstrapper(), firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _ExperienceStore(), themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    final home = tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen));
    expect(home.data.phase, ui.ConnectionPhase.error);
    expect(home.data.actionLabel, 'Отключить');
    expect(find.text('Соединение требует внимания'), findsOneWidget);
    expect(find.text('Отключить'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('connect-action')));
    await tester.pumpAndSettle();
    expect(disconnects, 1);
  });

  testWidgets('Home reconnects a stopped Windows service under its retained guard', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final bootstrapper = _StartupAccountBootstrapper()
      ..failure = const BootstrapFailure('pending', operationalCode: 'API-011');
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return {'phase': 'initialized', 'supportsLiveConnect': true, 'canConnect': false,
        'protectionRetained': true, 'lastFailureKind': 'transition_guard_active'};
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu),
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
      windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
      protectionProbe: (_) async => const PokrovHttpsProbeResult.unknown(),
    )));
    await tester.pumpAndSettle();
    expect(tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen)).data.actionLabel, 'Подключить');
    final previous = bootstrapper.resolutions.length;

    await tester.tap(find.byKey(const ValueKey('connect-action')));
    await tester.pumpAndSettle();

    expect(bootstrapper.resolutions, hasLength(previous + 1));
    expect(calls, isNot(contains('runtimeEngine.disconnect')));
    tester.widget<ui.HomeScreen>(find.byType(ui.HomeScreen)).onOpenStatus!();
    await tester.pumpAndSettle();
    final status = find.byType(ui.StatusSheet);
    expect(tester.widget<ui.StatusSheet>(status).data.title, 'VPN не подключён');
    await tester.tap(find.descendant(of: status, matching: find.text('Подключить')));
    await tester.pumpAndSettle();
    expect(bootstrapper.resolutions, hasLength(previous + 2));
    expect(calls, isNot(contains('runtimeEngine.disconnect')));
  });

  for (final failure in ['probe', 'catalog', 'egress']) {
    test('Android rolls back a failed whitelist pin only after alternate VPN proof ($failure)', () async {
      final dnstt = TransportCandidate(
        candidateRef: 'de:dnstt_vless', profileRef: 'dnstt_vless', nodeCode: 'de',
        countryCode: 'DE', protocol: 'vless', transport: 'dnstt', protection: 'noise',
        priority: 1, network: 'udp', flow: '', minimumClientRelease: '2.1.3',
        minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: {},
      );
      final ordinary = _candidates.first;
      final bootstrapper = _Bootstrapper(catalog: true, bundle: true)
        ..candidates = [ordinary, dnstt];
      if (failure == 'catalog') {
        bootstrapper.exactProfileFailure = const BootstrapFailure(
          'Transport candidate unavailable', statusCode: 409,
          operation: 'GET /api/client/profile/managed',
        );
      }
      final runtime = _Runtime(heldOperation: 'connect')
        ..supportsCandidates = true
        ..failFirstActivation = failure == 'egress';
      if (failure == 'probe') runtime.failedProbeProfiles.add(dnstt.candidateRef);
      final store = _ExperienceStore()
        ..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced,
          preferredCandidateRef: dnstt.candidateRef,
        );
      final manager = _manager(runtime, bootstrapper, experienceStore: store);
      addTearDown(() {
        if (!runtime.releaseOperation.isCompleted) runtime.releaseOperation.complete();
        manager.dispose();
      });
      manager.updateExperience(store.saved);
      final connecting = manager.connect();
      await runtime.operationEntered.future.timeout(const Duration(seconds: 3));
      expect(store.saved.preferredCandidateRef, dnstt.candidateRef);
      runtime.releaseOperation.complete();
      await connecting;
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while ((manager.busy || store.saved.preferredCandidateRef.isNotEmpty) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(manager.materialCandidate?.candidateRef, ordinary.candidateRef);
      expect(runtime.probedPayloads.map((payload) => payload.profileName), [
        if (failure != 'catalog') dnstt.candidateRef, ordinary.candidateRef,
      ]);
      expect(store.saved.preferredCandidateRef, isEmpty);
    });
  }

  for (final choice in ['auto:bitrix_hy2', 'de:bitrix_hy2']) {
    test('Android refreshes the relay for the selected Bitrix route ($choice)', () async {
      final bitrix = TransportCandidate(
        candidateRef: 'de:bitrix_hy2', profileRef: 'bitrix_hy2', nodeCode: 'de',
        countryCode: 'DE', protocol: 'hysteria2', transport: 'bitrix', protection: 'tls',
        priority: 1, network: 'udp', flow: '', minimumClientRelease: '2.1.7',
        minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: {},
      );
      final bootstrapper = _CachedBootstrapper(bundle: true)
        ..candidates = [_candidates.first, bitrix]
        ..cacheAvailable = false;
      final runtime = _Runtime()..supportsCandidates = true;
      final store = _ExperienceStore()
        ..saved = const PokrovClientExperienceState.empty().copyWith(
          interfaceMode: PokrovInterfaceMode.advanced, preferredCandidateRef: choice,
        );
      final manager = _manager(runtime, bootstrapper, experienceStore: store);
      addTearDown(manager.dispose);
      manager.updateExperience(store.saved);
      await manager.connect();
      expect(manager.materialCandidate?.candidateRef, bitrix.candidateRef);

      bootstrapper
        ..cacheAvailable = true
        ..cachedCatalog = TransportCandidateCatalog(revision: 'old-relay',
            selectedCandidateRef: bitrix.candidateRef, candidates: [bitrix]);
      bootstrapper.resolutions.clear();
      runtime.warpEgressFailure = true;
      await manager.readSnapshot();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while ((runtime.handoffCalls == 0 || manager.busy) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(bootstrapper.resolutions, isNotEmpty);
      expect(runtime.handoffProfiles, [bitrix.candidateRef]);
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(store.saved.preferredCandidateRef, choice);
    });
  }

  testWidgets('Android shows the auto bypass checkbox and keeps manual bypass in Settings', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final features = RuntimeTransportFeature.values.map((feature) => feature.wireName).toList()..sort();
    final mts = TransportCandidate(candidateRef: 'ch:mts_vless', profileRef: 'mts_vless', nodeCode: 'ch',
      countryCode: 'CH', protocol: 'vless', transport: 'mts', protection: 'noise',
      priority: 1, network: 'tcp', flow: '', minimumClientRelease: '1.5.0',
      minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: const {});
    final rooms = [for (final kind in ['vk_teams', 'yandex_board', 'bitrix_board'])
      TransportCandidate(candidateRef: 'ch:${kind}_hy2', profileRef: '${kind}_hy2', nodeCode: 'ch',
        countryCode: 'CH', protocol: 'hysteria2', transport: kind, protection: 'tls',
        priority: 2, network: 'udp', flow: '', minimumClientRelease: '2.1.7',
        minimumCoreRelease: null, platforms: {HostPlatform.android}, requiredFeatures: {
          RuntimeTransportFeature.roomHy2,
          if (kind == 'bitrix_board') RuntimeTransportFeature.bitrixBoardHy2,
        })];
    final bootstrapper = _CatalogPickerBootstrapper((await tester.runAsync(_pickerCatalog))!)
      ..candidates = [mts, ...rooms]
      ..materialConfigPayload = jsonEncode({'outbounds': [
        {'type': 'mts', 'tag': 'carrier', 'board_url': 'https://doski.mts-link.ru/boards/board/fixture',
          'public_key': 'fixture-key'},
        {'type': 'vless', 'detour': 'carrier', 'uuid': '00000000-0000-4000-8000-000000000001'},
      ]})
      ..cachedCatalog = TransportCandidateCatalog(revision: 'fresh-mts',
        selectedCandidateRef: mts.candidateRef, candidates: [mts, ...rooms])
      ..locationsCatalog = ClientLocationsCatalog.fromJson({'countries': [
        {'code': 'CH', 'country': 'Switzerland', 'cities': [
          {'code': 'ch', 'city': 'Switzerland', 'variants': [{'id': 'direct', 'label': 'Обычный'}]},
        ]},
      ]});
    var available = false;
    var initialized = false;
    var running = false;
    var disconnecting = false;
    var stopReads = 0;
    var bridgeStarted = false;
    final nativeMutations = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.mtsBridgeStatus') return bridgeStarted ? 'running' : 'stopped';
      if (call.method == 'runtimeEngine.disconnect') disconnecting = true;
      if (call.method == 'runtimeEngine.snapshot' && disconnecting && ++stopReads > 16) running = false;
      if (call.method == 'runtimeEngine.startMtsBridge') {
        expect(running, isFalse, reason: 'the bridge must wait for the existing VPN to stop');
        bridgeStarted = true;
        return true;
      }
      if (const {'runtimeEngine.initialize', 'runtimeEngine.stageManagedProfile', 'runtimeEngine.connect'}
          .contains(call.method)) nativeMutations.add(call.method);
      if (call.method == 'runtimeEngine.initialize') initialized = true;
      return {
        'phase': running ? 'running' : initialized ? 'initialized' : available ? 'artifactReady' : 'artifactMissing',
        'supportsLiveConnect': true, 'canInitialize': available && !initialized, 'canConnect': false,
        if (initialized) 'coreVersion': '1.2.16',
        if (initialized) 'slipstreamClientReady': true,
        if (initialized) 'transportCapabilitiesJson': jsonEncode({'schema': 1, 'features': features}),
      };
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      messenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final experience = _CatalogPickerExperience(interfaceMode: PokrovInterfaceMode.simple);
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: experience,
      themeMode: ThemeMode.light, onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(nativeMutations, isEmpty);
    final checkbox = find.byKey(const ValueKey('home-auto-whitelist'));
    await tester.scrollUntilVisible(checkbox, 150,
        scrollable: find.descendant(of: find.byType(ui.HomeScreen), matching: find.byType(Scrollable)).first);
    expect(tester.widget<CheckboxListTile>(checkbox).value, isTrue);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(checkbox).dy, lessThanOrEqualTo(tester.getTopLeft(find.byType(ui.PokrovTabBar)).dy));
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(checkbox, 150,
        scrollable: find.descendant(of: find.byType(ui.HomeScreen), matching: find.byType(Scrollable)).first);
    expect(tester.widget<CheckboxListTile>(checkbox).value, isFalse);
    expect(experience.saved.autoWhitelistEnabled, isTrue);
    await _saveSettings(tester);
    expect(PokrovClientExperienceState.fromJson(experience.saved.toJson()).autoWhitelistEnabled, isFalse);
    available = true;
    await tester.tap(find.text('Настройки').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'белых списков');
    await tester.pumpAndSettle();
    final whitelistAction = find.text('Обход белых списков');
    await tester.tap(whitelistAction);
    await tester.pumpAndSettle();
    expect(nativeMutations, ['runtimeEngine.initialize']);
    expect(bootstrapper.refreshedFeatures, isNotEmpty);
    expect(bootstrapper.refreshedFeatures.every((features) => features.contains(RuntimeTransportFeature.mtsVless)), isTrue);
    expect(find.text('Тип 1'), findsOneWidget);
    for (final (index, room) in rooms.indexed) {
      expect(find.text(room.transport == 'bitrix_board' ? 'Битрикс24 Доски' : 'Тип ${index + 7}'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey('whitelist-method-${room.profileRef}')));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('whitelist-candidate-${room.candidateRef}')), findsOneWidget);
    }
    final exit = find.byKey(ValueKey('whitelist-candidate-${mts.candidateRef}'));
    final automatic = find.byKey(const ValueKey('whitelist-auto-mts_vless'));
    expect(exit, findsNothing);
    await tester.tap(find.byKey(const ValueKey('whitelist-method-mts_vless')));
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCandidateRef, isEmpty);
    await tester.tap(automatic);
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCandidateRef, isEmpty);
    await _saveSettings(tester);
    expect(experience.saved.preferredCandidateRef, 'auto:mts_vless');
    expect(experience.saved.autoWhitelistEnabled, isTrue);
    await tester.tap(whitelistAction);
    await tester.pumpAndSettle();
    expect(tester.widget<ui.ConnectionChoiceTile>(automatic).selected, isTrue);
    await tester.tap(exit);
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCandidateRef, 'auto:mts_vless');
    await _saveSettings(tester);
    expect(experience.saved.preferredCandidateRef, mts.candidateRef);
    await tester.tap(find.text('Защита').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-country-picker')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('locations-mts-bridge')), findsOneWidget);
    expect(nativeMutations, ['runtimeEngine.initialize']);
    running = true;
    await tester.tap(find.byKey(const ValueKey('locations-mts-bridge')));
    for (var attempt = 0; attempt < 25 && !bridgeStarted; attempt++) {
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(bridgeStarted, isTrue);
    expect(find.text('Hiddify и Happ'), findsOneWidget);
  });

  testWidgets('Advanced Locations keeps country Auto and offers admitted manual connections', (tester) async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final nativeMutations = <String>[];
    Completer<void>? readStatus;
    var nativeSnapshots = 0;
    final features = RuntimeTransportFeature.values.map((feature) => feature.wireName).toList()..sort();
    final naive = TransportCandidate(candidateRef: 'ch:naive_h2', profileRef: 'naive_h2', nodeCode: 'ch',
      displayName: 'Швейцария · Naive HTTPS / H2 · порт 443',
      countryCode: 'CH', protocol: 'naive', transport: 'http2', protection: 'tls',
      priority: 3, network: 'tcp', flow: '', minimumClientRelease: '1.5.0',
      minimumCoreRelease: null, platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {});
    final bootstrapper = _CatalogPickerBootstrapper((await tester.runAsync(_pickerCatalog))!)
      ..cacheAvailable = false
      ..nextCacheRefreshFailure = const SocketException('offline')
      ..cachedCatalog = TransportCandidateCatalog(revision: 'manual-picker',
        selectedCandidateRef: _CachedBootstrapper.alternatives.first.candidateRef,
        candidates: [..._CachedBootstrapper.alternatives, naive])
      ..locationsCatalog = ClientLocationsCatalog.fromJson({
        'countries': [{'code': 'IS', 'country': 'Iceland', 'cities': [
          {'code': 'is', 'city': 'Reykjavik', 'variants': [
            {'id': 'direct', 'label': 'Обычный'},
          ]},
        ]}, {'code': 'CH', 'country': 'Switzerland', 'cities': [
          {'code': 'ch', 'city': 'Switzerland', 'variants': [{'id': 'direct', 'label': 'Обычный'}]},
        ]}],
      });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.snapshot') {
        nativeSnapshots++;
        if (readStatus != null) await readStatus.future;
      }
      if (const {'runtimeEngine.initialize', 'runtimeEngine.stageManagedProfile', 'runtimeEngine.connect'}
          .contains(call.method)) nativeMutations.add(call.method);
      return {'phase': 'initialized', 'coreVersion': '1.2.10',
        'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true,
        'transportCapabilitiesJson': jsonEncode({'schema': 1, 'features': features})};
    });
    final experience = _CatalogPickerExperience();
    await tester.pumpWidget(MaterialApp(home: PokrovSeedShell(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: bootstrapper, firstLaunchStore: _FirstLaunchStore(),
      clientExperienceStore: experience, themeMode: ThemeMode.light,
      onThemeModeChanged: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(bootstrapper.refreshedInputs, hasLength(1));
    expect(bootstrapper.refreshedInputs.single.preferredVariantId, 'direct');
    expect(bootstrapper.refreshedFeatures.single,
        containsAll({RuntimeTransportFeature.awg31, RuntimeTransportFeature.hysteria2}));
    expect(bootstrapper.refreshedCoreReleases, ['1.2.10']);
    expect(bootstrapper.nextCacheRefreshFailure, isNull);
    final snapshotsBefore = nativeSnapshots;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(nativeSnapshots, greaterThan(snapshotsBefore));
    expect(bootstrapper.refreshedInputs, hasLength(1), reason: 'unchanged capabilities do not retry metadata');

    bootstrapper.cacheAvailable = true;
    await _openLocations(tester);
    await tester.pumpAndSettle();
    final dynamic locations = tester.widget(find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_LocationsSection'));
    expect(locations.interfaceMode, PokrovInterfaceMode.advanced);
    expect(nativeMutations, isEmpty);
    expect(locations.hasOrdinaryTransportCatalog, isTrue,
        reason: 'normal Locations entry must adopt ready protocols without a warming Connect');
    expect((locations.transportCatalog as TransportCandidateCatalog).candidates.map((candidate) => candidate.protocol),
        ['vless', 'awg', 'hysteria2', 'naive']);
    expect(find.textContaining('VLESS'), findsNothing);
    expect(find.textContaining('AWG'), findsNothing);
    expect(find.textContaining('Hysteria'), findsNothing);
    expect(find.text('Исландия'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('locations-country-IS')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(experience.saved.preferredCountryCode, 'IS');
    expect(experience.saved.preferredNodeCode, isEmpty);
    expect(experience.saved.preferredCandidateRef, isEmpty);
    await tester.tap(find.byKey(const ValueKey('locations-country-CH')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('locations-select-connection')));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget);
    final automatic = find.byKey(const ValueKey('location-candidate-auto'));
    final manual = find.byKey(ValueKey('location-candidate-${naive.candidateRef}'));
    expect(tester.widget<ui.ConnectionChoiceTile>(automatic).selected, isTrue);
    expect(tester.widget<ui.ConnectionChoiceTile>(manual).title, 'Naive HTTPS / H2');
    expect(tester.widget<ui.ConnectionChoiceTile>(manual).subtitle, 'порт 443');
    expect(find.textContaining('AWG'), findsNothing, reason: 'manual choices follow the selected country');
    expect(find.text(naive.candidateRef), findsNothing, reason: 'connection references are not user-facing labels');
    await tester.tap(manual);
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCandidateRef, naive.candidateRef);
    expect(experience.saved.preferredCountryCode, isEmpty);
    expect(nativeMutations, isEmpty, reason: 'choosing a connection while stopped does not start a tunnel');
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Защита'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const ValueKey('home-country-picker')),
        matching: find.text('Швейцария')), findsOneWidget);
    await _openLocations(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('locations-select-connection')));
    await tester.pumpAndSettle();
    expect(tester.widget<ui.ConnectionPickerSheet>(find.byType(ui.ConnectionPickerSheet)).subtitle, 'Швейцария');
    expect(tester.widget<ui.ConnectionChoiceTile>(manual).selected, isTrue);
    expect(tester.widget<ui.ConnectionChoiceTile>(automatic).selected, isFalse);
    await tester.tap(automatic);
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCandidateRef, isEmpty);
    expect(experience.saved.preferredCountryCode, 'CH');
    await tester.tap(find.byKey(const ValueKey('locations-auto-section')));
    await tester.pumpAndSettle();
    expect(experience.saved.preferredCountryCode, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('locations-country-IS')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Защита'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const ValueKey('home-country-picker')),
        matching: find.text('Исландия')), findsOneWidget);
    expect(nativeMutations, isEmpty);

    readStatus = Completer<void>();
    await _openLocations(tester);
    final country = find.byKey(const ValueKey('locations-country-IS'));
    final whileChecking = tester.getCenter(country).dy;
    final reading = tester.widget<ui.LocationsScreen>(find.byType(ui.LocationsScreen));
    expect(reading.busy, isFalse, reason: 'observing a ready Core must not disable the existing choices');
    readStatus.complete();
    readStatus = null;
    await tester.pumpAndSettle();
    expect(tester.getCenter(country).dy, whileChecking,
        reason: 'reading device state must not move the country row under a finger');
    final stalled = Completer<ClientLocationsCatalog>();
    bootstrapper.locationsGate = stalled.future;
    final refresh = find.byKey(const ValueKey('locations-refresh-measurements'));
    await tester.tap(refresh);
    await tester.pump();
    expect(refresh, findsOneWidget, reason: 'the refresh action stays visible while loading');
    expect(tester.widget<IconButton>(refresh).onPressed, isNull);
    await tester.pump(const Duration(seconds: 19));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
    expect(find.textContaining('Не удалось обновить список стран'), findsOneWidget);
    expect(find.text('Исландия'), findsOneWidget, reason: 'the previous list remains usable after timeout');
    bootstrapper
      ..locationsGate = null
      ..nextCacheRefreshFailure = const SocketException('offline');
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text('Страны обновлены, но список соединений не обновился. Попробуй ещё раз.'), findsOneWidget);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.textContaining('не обновился'), findsNothing);
    stalled.complete(ClientLocationsCatalog.fromJson({'countries': []}));
    await tester.pumpAndSettle();
    expect(find.text('Исландия'), findsOneWidget, reason: 'late responses cannot replace a successful retry');
    final ordinary = bootstrapper.locationsCatalog;
    bootstrapper.locationsCatalog = ClientLocationsCatalog.fromJson({
      'countries': [{'code': 'IS', 'country': 'Iceland', 'cities': [
        {'code': 'is', 'city': 'Reykjavik', 'variants': [{'id': 'ru-spb', 'label': 'Через мост'}]},
      ]}],
      'serverStatuses': [
        {'code': 'is', 'countryCode': 'IS', 'number': 1, 'selectable': true, 'status': 'operational'},
        {'code': 'is-2', 'countryCode': 'IS', 'number': 2, 'selectable': false, 'status': 'unavailable'},
      ],
    });
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('expand-servers-IS')));
    await tester.pumpAndSettle();
    for (final key in ['star-IS', 'star-is-2', 'favorite-server-is-2']) {
      final item = find.byKey(ValueKey(key));
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }
    expect(experience.saved.favoriteCountryCodes, ['IS']);
    expect(experience.saved.favoriteNodeCodes, ['is-2']);
    expect(experience.saved.preferredNodeCode, isNot('is'));
    expect(nativeMutations, isEmpty);
    await tester.tap(find.text('Выбрать · Исландия 1'));
    await tester.pumpAndSettle();
    expect(experience.saved.preferredVariantId, 'ru-spb');
    expect(experience.saved.favoriteNodeCodes, ['is-2']);
    bootstrapper.locationsCatalog = ordinary;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(experience.saved.preferredVariantId, 'ru-spb', reason: 'refresh must never switch a bridge to direct');
    expect(find.textContaining('Выбери сервер заново'), findsOneWidget);
    expect(nativeMutations, isEmpty);
  });

  test('a late country-list read cannot replace a newer live VPN status', () async {
    final runtime = _Runtime(heldOperation: 'snapshot', hostPlatform: HostPlatform.windows);
    final manager = _manager(runtime, _Bootstrapper());
    addTearDown(manager.dispose);
    final opening = manager.prepareLocationsTransportCatalog();
    await runtime.operationEntered.future;
    runtime.phase = RuntimePhase.running;
    await manager.readSnapshot();
    final verified = manager.snapshot;
    expect(manager.presentation.isVerified, isTrue);
    runtime.phase = RuntimePhase.artifactReady;
    runtime.releaseOperation.complete();
    await opening;
    expect(manager.snapshot, same(verified));
    expect(runtime.calls, isNot(contains('initialize')));
  });

  test('locations refreshes cached choices after initializing cold Android Core', () async {
    final bootstrapper = _CachedBootstrapper();
    final runtime = _Runtime(hostPlatform: HostPlatform.android)
      ..supportsCandidates = true..coreVersion = '1.2.22'..phase = RuntimePhase.initialized;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.refresh();
    await manager.refreshTransportCatalog(force: true);
    expect(manager.transportCatalog?.revision, 'cached');

    runtime.phase = RuntimePhase.artifactReady;
    bootstrapper.refreshedCatalog = TransportCandidateCatalog(revision: 'loaded-core',
      selectedCandidateRef: _candidates.first.candidateRef, candidates: _candidates);
    expect(await manager.prepareLocationsTransportCatalog(), isTrue);

    expect(runtime.calls.where((call) => call == 'initialize'), hasLength(1));
    expect(manager.transportCatalog?.revision, 'loaded-core');
    expect(bootstrapper.refreshedCoreReleases, ['1.2.22', '1.2.22']);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
  });

  test('loaded Core refresh publishes the full catalog without replacing the running material', () async {
    final refreshGate = Completer<void>();
    final bootstrapper = _CachedBootstrapper()
      ..cacheAvailable = false..cacheRefreshGate = refreshGate.future;
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..coreVersion = '1.2.9';
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);

    manager.markExperienceLoaded();
    await Future<void>.delayed(Duration.zero);
    expect(bootstrapper.refreshedCoreReleases, isEmpty,
        reason: 'startup does not replace an authorized catalog before Core reports capabilities');
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.transportCatalog?.candidates, _candidates);
    await bootstrapper.cacheRefreshEntered.future.timeout(const Duration(seconds: 3));
    final catalogPublished = Completer<void>();
    manager.addListener(() {
      if (manager.transportCatalog?.revision == 'cached' && !catalogPublished.isCompleted) {
        catalogPublished.complete();
      }
    });
    bootstrapper.cacheAvailable = true;
    refreshGate.complete();
    await catalogPublished.future.timeout(const Duration(seconds: 3));

    expect(manager.transportCatalog?.candidates.map((candidate) => candidate.protocol),
        ['vless', 'awg', 'hysteria2']);
    expect(bootstrapper.refreshedCoreReleases, ['1.2.9']);
    expect(manager.materialCandidate?.candidateRef, _candidates.first.candidateRef);
    expect(runtime.stagedPayloads, hasLength(1));
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 0);
  });

  test('managed catalog receives the observed Core release', () async {
    final bootstrapper = _Bootstrapper(catalog: true);
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true
      ..coreVersion = '1.1.2';
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);

    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(bootstrapper.lastCoreRelease, '1.1.2');
  });

  test('connection helper follows the loaded Core and reaches the selected candidate', () async {
    final base = _candidates.first;
    final chain = TransportCandidate(candidateRef: '${base.candidateRef}:proxy_over_warp',
      profileRef: base.profileRef, nodeCode: base.nodeCode, countryCode: 'DE',
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: 1, network: base.network, flow: base.flow,
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures,
      warpMode: 'proxy_over_warp');
    final bootstrapper = _ControlledWarpBootstrapper()
      ..cacheAvailable = false..candidates = [base, chain];
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    expect(manager.availableConnectionHelpers, {WarpRuntimeTransport.wireguard});
    await manager.connect();
    await manager.disconnect();
    expect(manager.availableConnectionHelpers, containsAll(WarpRuntimeTransport.values));
    await manager.setConnectionHelper(WarpRuntimeTransport.psiphon);
    await manager.setWarpRuntimeConsent(true);
    runtime.probedPayloads.clear();
    runtime.probeTimeouts.clear();
    await manager.connect();
    expect(runtime.probedPayloads.single.warpPolicy.transport, WarpRuntimeTransport.psiphon);
    expect(runtime.probeTimeouts.single, const Duration(seconds: 60));
    expect(runtime.stagedPayloads.last.warpPolicy.transport, WarpRuntimeTransport.psiphon);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isTrue);
    await manager.setConnectionHelper(WarpRuntimeTransport.wireguard);
    expect(runtime.stagedPayloads.last.warpPolicy.transport, WarpRuntimeTransport.wireguard);
    expect(manager.snapshot?.phase, RuntimePhase.running);
  });

  test('WARP candidate probes its chain and ordinary fallback stays ordinary', () async {
    final base = _candidates.first;
    final chain = TransportCandidate(candidateRef: '${base.candidateRef}:proxy_over_warp',
      profileRef: base.profileRef, nodeCode: base.nodeCode, countryCode: 'DE',
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: 1, network: base.network, flow: base.flow,
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures,
      warpMode: 'proxy_over_warp');
    final bootstrapper = _ControlledWarpBootstrapper()
      ..cacheAvailable = false
      ..candidates = [base, chain];
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(bootstrapper.warpStatusReads, 1,
        reason: 'ordinary Auto reads the display status at staging only');
    expect(runtime.probedWarpModes, [''], reason: 'stored consent does not inject WARP into Auto');
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    expect((await manager.loadWarpPolicy())?.userConsented, isTrue,
        reason: 'saved consent remains intact while runtime requires a manual choice');
    await manager.disconnect();
    runtime.probedWarpModes.clear();
    await manager.setWarpRuntimeConsent(true);
    bootstrapper
      ..cacheAvailable = true
      ..exactProfileDelay = const Duration(milliseconds: 3100);
    final requestOffset = bootstrapper.profileTimeouts.length;
    await manager.connect();
    expect(manager.transportCatalog?.selectedCandidateRef, chain.candidateRef);
    expect(runtime.probedWarpModes, ['proxy_over_warp']);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isTrue);
    expect(bootstrapper.profileTimeouts.skip(requestOffset),
        [const Duration(seconds: 3), const Duration(seconds: 6)],
        reason: 'cached freshness stays short while missing exact chain material has its own bounded acquisition');
    bootstrapper
      ..cacheAvailable = false
      ..exactProfileDelay = Duration.zero;
    await manager.disconnect();
    final stagesBeforePolicyChange = runtime.stagedPayloads.length;
    final connectsBeforePolicyChange = runtime.connectCalls;
    bootstrapper.statusReplies.addAll([
      bootstrapper.warpStatus,
      bootstrapper.warpStatus.copyWith(state: 'fallback'),
    ]);
    await manager.connect();
    expect(runtime.probedWarpModes.last, 'proxy_over_warp', reason: 'the chain probe itself succeeded');
    expect(runtime.stagedPayloads, hasLength(stagesBeforePolicyChange),
        reason: 'a changed WARP policy must not stage ordinary config under the successful chain ref');
    expect(runtime.connectCalls, connectsBeforePolicyChange);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    runtime.failedProbeProfiles.add(chain.candidateRef);
    await manager.reconnect();
    expect(manager.transportCatalog?.selectedCandidateRef, base.candidateRef);
    expect(runtime.probedWarpModes.last, '');
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    final probesBeforeApiFailure = runtime.probedWarpModes.length;
    final networkRead = Completer<RuntimeCandidateNetwork>();
    runtime.nextNetworkRead = networkRead;
    final reconnect = manager.reconnect();
    await runtime.networkReadEntered.future;
    bootstrapper.failure = const BootstrapFailure('Synthetic API socket denial',
        operationalCode: 'API-002', apiFailureKind: 'request_socket', osErrorCode: 10013);
    networkRead.complete(RuntimeCandidateNetwork(selectionKey: runtime.candidateKey,
        contextRef: runtime.candidateContext, networkAvailable: true, networkClass: 'wifi'));
    await reconnect;
    expect(bootstrapper.resolutions.last.selected, chain.candidateRef,
        reason: 'the WARP group needs its exact material after the initial ordinary reply');
    expect(runtime.probedWarpModes.skip(probesBeforeApiFailure), [''],
        reason: 'a material API failure must leave the ready ordinary group available');
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.materialCandidate?.candidateRef, base.candidateRef);
    expect(runtime.activeProbes, isEmpty);

    await manager.disconnect();
    bootstrapper
      ..cacheAvailable = true
      ..cachedCatalog = TransportCandidateCatalog(revision: 'cached-warp',
          selectedCandidateRef: base.candidateRef, candidates: [base, chain]);
    runtime.failedProbeProfiles.clear();
    runtime.probedWarpModes.clear();
    await manager.setWarpRuntimeConsent(true);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.probedWarpModes, ['proxy_over_warp'],
        reason: 'an API outage must preserve the current manual WARP choice');
    expect(manager.materialCandidate?.candidateRef, chain.candidateRef);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isTrue);

    await manager.disconnect();
    runtime.probedWarpModes.clear();
    await manager.setWarpRuntimeConsent(false);
    await manager.connect();
    expect(runtime.probedWarpModes, ['']);
    expect(manager.materialCandidate?.candidateRef, base.candidateRef);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
  });

  test('hanging WARP candidates leave time for ordinary fallback', () async {
    final base = _candidates.first;
    final chains = List.generate(7, (index) => TransportCandidate(
      candidateRef: '${base.candidateRef}:proxy_over_warp:$index',
      profileRef: base.profileRef, nodeCode: base.nodeCode, countryCode: base.countryCode,
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: index + 1, network: base.network, flow: base.flow,
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures,
      warpMode: 'proxy_over_warp'));
    final bootstrapper = _StatsBootstrapper(warpEnabled: true)
      ..candidates = [base, ...chains];
    final runtime = _Runtime()..supportsCandidates = true..honorProbeDeadline = true
      ..probeFailureKinds[chains.first.candidateRef] = 'cancelled_before_dispatch'
      ..probeFailureKinds[chains[1].candidateRef] = 'probe_channel_rejected'
      ..probeFailureKinds[chains[2].candidateRef] = 'probe_reply_invalid'
      ..probeFailureKinds[chains[3].candidateRef] = 'probe_adapter_failed'
      ..heldProbeProfiles.addAll(chains.map((candidate) => candidate.candidateRef));
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.setWarpRuntimeConsent(true);
    final clock = Stopwatch()..start();

    await manager.connect();

    // Two 4s native waves + existing 1s backoff + settlement/scheduling.
    expect(clock.elapsed, lessThan(const Duration(seconds: 10)));
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.transportCatalog?.selectedCandidateRef, base.candidateRef);
    expect(runtime.probedWarpModes, contains('proxy_over_warp'));
    expect(runtime.probedWarpModes.last, '');
    expect(runtime.activeProbes, isEmpty);
    await Future<void>.delayed(Duration.zero);
    final probes = (bootstrapper.reports.single['candidate_probes'] as List)
        .cast<Map<String, Object?>>();
    final notDispatched = probes.singleWhere((probe) => probe['candidate_ref'] == chains.first.candidateRef);
    expect(notDispatched['failure_kind'], 'cancelled_before_dispatch');
    expect(notDispatched['duration_ms'], 0);
    expect(notDispatched.containsKey('probe_stage'), isFalse);
    for (final index in [1, 2, 3]) {
      final adapter = probes.singleWhere((probe) => probe['candidate_ref'] == chains[index].candidateRef);
      expect(adapter['failure_kind'], runtime.probeFailureKinds[chains[index].candidateRef]);
      expect(adapter['duration_ms'], 0);
      expect(adapter.containsKey('probe_stage'), isFalse);
    }
    final started = probes.singleWhere((probe) => probe['candidate_ref'] == chains[4].candidateRef);
    expect(started['failure_kind'], 'timeout');

    await manager.disconnect();
    runtime.heldProbeProfiles.clear();
    runtime.probedPayloads.clear();
    await manager.connect();
    expect(runtime.probedPayloads.first.profileName, chains.first.candidateRef,
        reason: 'pre-dispatch cancellation must not quarantine a candidate on this network');
    expect(manager.transportCatalog?.selectedCandidateRef, chains.first.candidateRef);
    expect(runtime.activeProbes, isEmpty);

    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'runtimeEngine.probeCandidate');
      return '{"success":false,"failure_kind":"cancelled_before_dispatch","duration_ms":0}';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final decoded = await MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.windows).probeCandidate(
      probeId: 'not-dispatched',
      payload: const ManagedProfilePayload(profileName: 'fixture', configPayload: '{}'),
      timeout: const Duration(seconds: 4), expectedNetworkContext: 'context-fixture',
    );
    expect((decoded.success, decoded.failureKind, decoded.duration, decoded.probeStage),
        (false, 'cancelled_before_dispatch', Duration.zero, null));
    OperationalAttributePolicy.validate({
      'failure_kind': decoded.failureKind, 'duration_ms': decoded.duration.inMilliseconds,
    }, ObservabilityPrivacyClass.localOperational);
    expect(DiagnosticEventRecord(
      occurredAt: DateTime.now().toUtc(), subsystem: 'candidate_probe', stage: 'probe', outcome: 'failed',
      durationMs: decoded.duration.inMilliseconds, candidateFailureKind: decoded.failureKind,
    ).toJson()['candidate_failure_kind'], 'cancelled_before_dispatch');
  });

  test('legacy catalog needs a manual WARP choice even with saved consent', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _ControlledWarpBootstrapper();
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    await manager.disconnect();
    final consentGate = Completer<void>();
    bootstrapper.consentGate = consentGate.future;
    final enabling = manager.setWarpRuntimeConsent(true);
    await bootstrapper.consentStarted.future;
    final enabledWhilePending = manager.presentation.primaryActionEnabled;
    final connectsBeforeConsent = runtime.connectCalls;
    final stagesBeforeConsent = runtime.stagedPayloads.length;
    try {
      await manager.connect();
      expect(runtime.connectCalls, connectsBeforeConsent, reason: 'pending ON must not start a stopped connection');
      expect(runtime.stagedPayloads, hasLength(stagesBeforeConsent));
      expect(enabledWhilePending, isFalse);
    } finally {
      consentGate.complete();
      await enabling;
    }
    await manager.connect();
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isTrue);
    expect(manager.presentation.primaryActionLabel, 'Отключить');
    expect(manager.presentation.primaryActionEnabled, isTrue);
    final handoffsBeforeRunningChange = runtime.handoffCalls;
    final revokeGate = Completer<void>();
    bootstrapper.consentGate = revokeGate.future;
    final disabling = manager.setWarpRuntimeConsent(false);
    expect(manager.presentation.primaryActionLabel, 'Отключить');
    expect(manager.presentation.primaryActionEnabled, isTrue);
    revokeGate.complete();
    await disabling;
    expect(runtime.handoffCalls, handoffsBeforeRunningChange + 1,
        reason: 'the completed running-policy change keeps its existing internal reconnect');
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    expect(manager.snapshot?.phase, RuntimePhase.running);
  });

  test('direct WARP is the consented last reserve and retries nodes next time', () async {
    final base = _candidates.first;
    final direct = TransportCandidate(candidateRef: 'warp:warp_free:warp_direct',
      profileRef: 'warp_free', nodeCode: '', countryCode: 'ZZ', protocol: 'warp',
      transport: 'udp', protection: 'warp', priority: 0, network: 'udp', flow: '',
      minimumClientRelease: '1.5.0+4099', minimumCoreRelease: '1.2.8',
      platforms: base.platforms, requiredFeatures: const {}, warpMode: 'warp_direct');
    final runtime = _Runtime()..supportsCandidates = true
      ..failedProbeProtocols.add('vless');
    final bootstrapper = _CachedBootstrapper(warpEnabled: true, bundle: true)
      ..cacheAvailable = false..candidates = [base, direct];
    final experienceStore = _ExperienceStore();
    final manager = _manager(runtime, bootstrapper, experienceStore: experienceStore);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'DE'), const {});

    await manager.setWarpRuntimeConsent(true);
    await manager.connect();
    expect(runtime.probedProtocols, ['vless', 'warp']);
    expect(runtime.stagedPayloads.last.warpPolicy.mode, 'warp_direct');
    expect(runtime.stagedPayloads.last.warpPolicy.id, 'warp-direct:test-install');
    expect(manager.headline, contains('WARP · бесплатный'));
    expect(manager.materialCandidate?.nodeCode, isEmpty);
    expect(runtime.activeProbes, isEmpty);
    expect(bootstrapper.provenNetworks.last, (null, null));
    expect(experienceStore.saved.preferredCountryCode, 'DE');

    await manager.disconnect();
    runtime.failedProbeProtocols.clear();
    runtime.probedProtocols.clear();
    await manager.connect();
    expect(runtime.probedProtocols, ['vless']);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    expect(bootstrapper.provenNetworks.last.$1, 'network-a');
    await manager.disconnect();
    await manager.setInterfaceMode(PokrovInterfaceMode.advanced);
    await manager.setPreferredCandidate(direct.candidateRef);
    await manager.setInterfaceMode(PokrovInterfaceMode.simple);
    await Future<void>.delayed(Duration.zero);
    expect(experienceStore.saved.preferredCountryCode, isEmpty);

    final noConsentRuntime = _Runtime()..supportsCandidates = true
      ..failedProbeProtocols.add('vless');
    final noConsentBootstrapper = _CachedBootstrapper(warpEnabled: true, bundle: true)
      ..cacheAvailable = false
      ..candidates = [base, direct]
      ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
          selectedCandidateRef: direct.candidateRef, candidates: [base, direct]);
    final noConsent = _manager(noConsentRuntime, noConsentBootstrapper);
    addTearDown(noConsent.dispose);
    noConsent.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(
        interfaceMode: PokrovInterfaceMode.simple, preferredCandidateRef: direct.candidateRef), const {});
    await noConsent.connect();
    expect(noConsentRuntime.probedProtocols, ['vless']);
    expect(noConsentRuntime.connectCalls, 0);
    noConsentBootstrapper
      ..cacheAvailable = true
      ..failure = TimeoutException('managed API unavailable');
    noConsentRuntime.probedProtocols.clear();
    await noConsent.connect();
    expect(noConsentRuntime.probedProtocols, ['vless'],
        reason: 'cached direct WARP is excluded without the current manual choice');
    expect(noConsentRuntime.connectCalls, 0);
  });

  test('WARP last does not claim the node country as its exit', () async {
    final base = _candidates.first;
    final otherCountry = TransportCandidate(candidateRef: 'pl:${base.profileRef}',
      profileRef: base.profileRef, nodeCode: 'pl', countryCode: 'PL',
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: 0, network: base.network, flow: base.flow,
      minimumClientRelease: base.minimumClientRelease, minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures);
    final otherWarp = TransportCandidate(candidateRef: '${otherCountry.candidateRef}:warp_over_proxy',
      profileRef: base.profileRef, nodeCode: 'pl', countryCode: 'ZZ',
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: 0, network: base.network, flow: base.flow,
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures,
      warpMode: 'warp_over_proxy');
    final warpLast = TransportCandidate(candidateRef: '${base.candidateRef}:warp_over_proxy',
      profileRef: base.profileRef, nodeCode: base.nodeCode, countryCode: 'ZZ',
      protocol: base.protocol, transport: base.transport, protection: base.protection,
      priority: 1, network: base.network, flow: base.flow,
      minimumClientRelease: '1.4.0', minimumCoreRelease: null,
      platforms: base.platforms, requiredFeatures: base.requiredFeatures,
      warpMode: 'warp_over_proxy');
    final bootstrapper = _Bootstrapper(catalog: true, warpEnabled: true)
      ..candidates = [base, otherCountry, otherWarp, warpLast];
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(
      const PokrovClientExperienceState.empty().copyWith(preferredCountryCode: 'DE'), const {});
    await manager.setWarpRuntimeConsent(true);
    await manager.connect();
    expect(manager.transportCatalog?.selected.nodeCode, 'de');
    expect(manager.transportCatalog?.selected.countryCode, 'ZZ');
    expect(runtime.stagedPayloads.last.warpPolicy.mode, 'warp_over_proxy');
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isTrue);
    expect(manager.headline, contains('Страна выхода неизвестна'));
    expect(bootstrapper.resolutions.where((request) => request.selected.isNotEmpty)
        .map((request) => request.selected), everyElement(warpLast.candidateRef));
    expect(SmartConnectCandidateSelector.cacheAlternatives(warpLast, bootstrapper.candidates,
        countryOnly: true, catalog: manager.transportCatalog!), isEmpty);

    await manager.disconnect();
    runtime.failedProbeProfiles.add(warpLast.candidateRef);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.transportCatalog?.selected.candidateRef, base.candidateRef);
    expect(runtime.stagedPayloads.last.warpPolicy.canEnableRuntime, isFalse);
    expect(runtime.probedWarpModes.last, '');
    expect(bootstrapper.resolutions.where((request) => request.selected.isNotEmpty)
        .map((request) => request.selected), isNot(contains(otherWarp.candidateRef)));
  });

  test('cold Android AWG connects after four seconds with fresh or cached material', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-cached-preparation-');
    addTearDown(() => _deleteTestDirectory(directory));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory,
    );
    final awg = _CachedBootstrapper.alternatives[1];
    final bootstrapper = _CachedBootstrapper()
      ..cacheAvailable = false
      ..candidates = [awg]
      ..cachedCatalog = TransportCandidateCatalog(revision: 'cached',
          selectedCandidateRef: awg.candidateRef, candidates: [awg]);
    final runtime = _Runtime()
      ..supportsCandidates = true
      ..profileDigest = 'e' * 64
      ..probeDelay = const Duration(seconds: 5);
    final manager = _manager(runtime, bootstrapper, observability: observability);
    addTearDown(manager.dispose);

    await manager.connect();
    expect(runtime.probeTimeouts, [const Duration(seconds: 12)]);
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.connectCalls, 1);

    await manager.disconnect();
    bootstrapper
      ..cacheAvailable = true
      ..failure = ManagedProfileTimeout('diagnostic-fixture-private-operation', preparation: const {
        'stage': 'http_body', 'elapsed_ms': 3000, 'http_status': 200,
      });
    runtime.probeTimeouts.clear();
    final networkRead = Completer<void>();
    final networkStatus = Completer<RuntimeNetworkStatusObservation>();
    runtime.networkAvailabilityProbe = () {
      networkRead.complete();
      return networkStatus.future;
    };
    final clock = Stopwatch()..start();
    final connecting = manager.connect();
    await networkRead.future.timeout(const Duration(seconds: 2));
    final beforeClassification = clock.elapsedMilliseconds;
    const networkReadDelay = Duration(milliseconds: 40);
    await Future<void>.delayed(networkReadDelay);
    networkStatus.complete(const RuntimeNetworkStatusObservation());
    await connecting;
    expect(bootstrapper.lastProfileTimeout, const Duration(seconds: 3));
    expect(runtime.probeTimeouts, [const Duration(seconds: 12)]);
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
    expect(manager.offlineState, ManagedProfileOfflineState.apiUnavailable);
    expect(runtime.probedProtocols, ['awg', 'awg']);
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.connectCalls, 2);
    await observability.flush();
    final events = await File(
      '${directory.path}/pokrov-observability/operational-events.v1.0.jsonl',
    ).readAsLines();
    final fallback = events.map((line) => jsonDecode(line) as Map<String, dynamic>)
        .singleWhere((event) => event['name'] == 'app.connection.managed_profile_fallback.finished');
    final profiles = events.map((line) => jsonDecode(line) as Map<String, dynamic>)
        .where((event) => event['name'] == 'app.connection.profile.finished' && event['outcome'] == 'succeeded' &&
            (event['attributes'] as Map)['material_origin'] != 'unknown')
        .toList();
    expect(profiles.map((event) => (event['attributes'] as Map)['material_origin']),
        ['managed_get', 'cached_fallback']);
    expect(profiles[0]['correlation']['attempt_id'], isNot(profiles[1]['correlation']['attempt_id']));
    expect(fallback['error'], {'code': 'API-002', 'origin': 'client'});
    final attributes = fallback['attributes'] as Map;
    expect(attributes, {
      'fallback_kind': 'timeout',
      'preparation': {'stage': 'http_body', 'elapsed_ms': 3000, 'http_status': 200},
      'refresh_elapsed_ms': inInclusiveRange(0, beforeClassification),
      'offline_classification_elapsed_ms': greaterThanOrEqualTo(networkReadDelay.inMilliseconds),
    });
  });

  test('failed native stage has no positive material receipt', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-stage-origin-failed-');
    addTearDown(() => _deleteTestDirectory(directory));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory);
    final runtime = _Runtime()..profileDigest = 'e' * 64
      ..stageFailure = const BootstrapFailure('stage rejected');
    final manager = _manager(runtime, _Bootstrapper(), observability: observability);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(runtime.stagedPayloads, hasLength(1));
    expect(runtime.connectCalls, 0);
    await observability.flush();
    final events = (await File('${directory.path}/pokrov-observability/operational-events.v1.0.jsonl')
        .readAsLines()).map((line) => jsonDecode(line) as Map<String, dynamic>);
    final profiles = events.where((event) => event['name'] == 'app.connection.profile.finished');
    expect(profiles, isNotEmpty);
    expect(profiles.every((event) => (event['attributes'] as Map)['material_origin'] == 'unknown'), isTrue);
  });

  test('late stage ACK cannot mark the replaced attempt material origin', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-stage-origin-replaced-');
    addTearDown(() => _deleteTestDirectory(directory));
    final observability = await PokrovClientObservability.start(
      hostPlatform: HostPlatform.android, directoryResolver: () async => directory);
    final runtime = _Runtime(heldOperation: 'stage')..profileDigest = 'e' * 64;
    final manager = _manager(runtime, _Bootstrapper(), observability: observability);
    addTearDown(manager.dispose);
    final first = manager.connect();
    await runtime.operationEntered.future;
    final cancellation = manager.cancel();
    final replacement = manager.connect();
    runtime.releaseOperation.complete();
    await Future.wait([first, cancellation, replacement]);
    expect(runtime.connectCalls, 1);
    expect(manager.presentation.isVerified, isTrue);
    await observability.flush();
    final events = (await File('${directory.path}/pokrov-observability/operational-events.v1.0.jsonl')
        .readAsLines()).map((line) => jsonDecode(line) as Map<String, dynamic>).toList();
    final positive = events.where((event) => event['name'] == 'app.connection.profile.finished' &&
        (event['attributes'] as Map)['material_origin'] == 'managed_get').toList();
    expect(positive, hasLength(1));
    final intent = events.lastWhere((event) => event['name'] == 'app.connection.intent.received');
    expect(positive.single['correlation']['attempt_id'], intent['correlation']['attempt_id']);
    expect(positive.single['correlation']['generation'], intent['correlation']['generation']);
    expect(events.where((event) => event['name'] == 'app.connection.profile.finished' &&
        event['correlation']['attempt_id'] != intent['correlation']['attempt_id'])
        .every((event) => (event['attributes'] as Map)['material_origin'] == 'unknown'), isTrue);
  });

  test('pending bundled ranker load blocks neither candidate probes nor cancellation', () async {
    final loading = Completer<ByteData?>();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler('flutter/assets', (message) {
      expect(utf8.decode(Uint8List.sublistView(message!)), CandidateRankerShadow.bundledAsset);
      return loading.future;
    });
    final runtime = _Runtime()..supportsCandidates = true..holdProbes = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true),
        candidateRankerShadow: CandidateRankerShadow.loadBundled());
    addTearDown(manager.dispose);
    addTearDown(() async {
      if (!loading.isCompleted) loading.complete(null);
      await manager.candidateRankerReady;
      messenger.setMockMessageHandler('flutter/assets', null);
    });
    final connecting = manager.connect();
    await runtime.probeStarted.future.timeout(const Duration(seconds: 1));
    await manager.disconnect().timeout(const Duration(seconds: 1));
    await connecting.timeout(const Duration(seconds: 1));
    expect(loading.isCompleted, isFalse);
    expect(manager.busy, isFalse);
    expect(runtime.activeProbes, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(manager.candidateRankerShadow, isNull);
  });

  test('Android first Connect can cancel while certificate preparation waits', () async {
    final gate = Completer<RuntimeCandidateNetwork>();
    final runtime = _Runtime()..supportsCandidates = true..nextNetworkRead = gate;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    final connecting = manager.connect();
    await runtime.networkReadEntered.future;
    await manager.disconnect().timeout(const Duration(seconds: 1));
    await connecting;
    expect(manager.busy, isFalse);
    expect(runtime.connectCalls, 0);
    expect(runtime.probeContexts, isEmpty);
    gate.complete(const RuntimeCandidateNetwork(selectionKey: 'network-a', contextRef: 'context-a',
        networkAvailable: true, captivePortal: false));
    await Future<void>.delayed(Duration.zero);
    expect(runtime.connectCalls, 0);
    expect(runtime.probeContexts, isEmpty);
  });

  test('cold candidate HTTP preparation does not consume the native probe budget', () async {
    final alternatives = _CachedBootstrapper.alternatives;
    final bootstrapper = _Bootstrapper(catalog: true)
      ..candidates = [alternatives[1], alternatives[0], alternatives[2]]
      ..exactProfileDelay = const Duration(milliseconds: 4300);
    final runtime = _Runtime()..supportsCandidates = true;
    runtime.heldProbeProtocols.addAll(['awg', 'vless']);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);

    await manager.connect();

    expect(runtime.probedProtocols, containsAll(['awg', 'vless', 'hysteria2']),
        reason: 'an initial AWG timeout must not discard pending exact TCP/HY2 profiles');
    expect(bootstrapper.cancelledExactProfiles, isEmpty,
        reason: 'the HTTP preparation is bounded by selection, not the native four-second probe');
    expect(runtime.stagedProfile, alternatives[2].candidateRef);
    expect(runtime.activeProbes, isEmpty);
    expect(manager.status.phase, ConnectionPhase.connected);
  });

  test('confirmed failure races cached alternatives before a hanging API or AWG probe', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _CachedBootstrapper();
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    final resolutionsBefore = bootstrapper.resolutions.length;
    final probesBefore = runtime.probedProtocols.length;
    bootstrapper.gate = Completer<void>();
    addTearDown(() => bootstrapper.gate!.complete());
    runtime.heldProbeProtocols.add('awg');
    runtime.warpEgressFailure = true;

    await runtime.handoffStarted.future.timeout(const Duration(seconds: 3), onTimeout: () {
      fail('${manager.status.phase}: ${manager.headline}; probes=${runtime.probedProtocols}; calls=${runtime.calls}');
    });
    while (manager.busy) { await Future<void>.delayed(Duration.zero); }
    expect(bootstrapper.resolutions, hasLength(resolutionsBefore), reason: 'ready cache never waits for the API');
    expect(runtime.probedProtocols.skip(probesBefore), ['awg', 'hysteria2'],
        reason: 'the confirmed failed current is not probed again');
    expect(runtime.probeTimeouts.skip(probesBefore), everyElement(const Duration(seconds: 4)));
    expect(runtime.handoffProfiles, ['de:cached_2']);
    expect(runtime.activeProbes, isEmpty, reason: 'the losing AWG probe settles before handoff');
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected);
  });

  for (final failures in [1, 2]) {
    test('Windows keeps the staged route after $failures network guard refusals', () async {
      final runtime = _Runtime(hostPlatform: HostPlatform.windows)
        ..supportsCandidates = true
        ..guardFailures = failures
        ..profileDigest = 'a' * 64;
      final manager = _manager(runtime, _Bootstrapper(catalog: true),
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
          experienceStore: _CatalogPickerExperience(routeMode: RouteMode.fullTunnel));
      addTearDown(manager.dispose);
      await manager.connect();
      await Future<void>.delayed(Duration.zero);
      expect(runtime.connectCalls, 2);
      expect(runtime.stagedPayloads, hasLength(1));
      expect(runtime.handoffCalls, 0);
      expect(runtime.calls, isNot(contains('disconnect')));
      expect(manager.status.phase, failures == 1 ? ConnectionPhase.connected : ConnectionPhase.actionRequired);
      if (failures == 2) {
        expect(manager.snapshot?.lastFailureKind, 'transition_guard_failed');
        expect(manager.retainsProtection, isTrue);
        await manager.connect();
        expect(runtime.handoffCalls, 0);
        expect(manager.status.phase, ConnectionPhase.connected);
      }
    });
  }

  test('Windows Russia Direct retries a rolled-back start under the same staged profile', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..failFirstActivation = true
      ..activationFailureKind = 'network_context_unavailable'
      ..profileDigest = List.filled(64, 'a').join();
    final manager = _manager(runtime, _Bootstrapper(),
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
        experienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu));
    addTearDown(manager.dispose);

    await manager.connect();

    expect(runtime.connectCalls, 2);
    expect(runtime.stagedPayloads.single.routeMode, RouteMode.allExceptRu);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
  });

  test('Windows reads profiles again after a transient failure during startup', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..supportsCandidates = true;
    final bootstrapper = _CachedBootstrapper()
      ..cacheAvailable = false
      ..gate = Completer<void>()
      ..failure = const BootstrapFailure('unavailable', operationalCode: 'API-002', apiFailureKind: 'origin_socket');
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
        experienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu));
    addTearDown(manager.dispose);

    final connecting = manager.connect();
    try {
      await bootstrapper.entered.future.timeout(const Duration(seconds: 2));
      bootstrapper.cacheAvailable = true;
    } finally {
      bootstrapper.gate!.complete();
      await connecting;
    }

    expect(runtime.connectCalls, 1, reason: manager.headline);
    expect(runtime.stagedPayloads.single.routeMode, RouteMode.allExceptRu);
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
  });

  test('candidate recovery keeps the selected route and DNS policy', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final store = _ExperienceStore();
    final bootstrapper = _CachedBootstrapper()
      ..materialConfigPayload = '{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[{"type":"socks","tag":"node","server":"127.0.0.1","server_port":1080},{"type":"selector","tag":"proxy","outbounds":["node"]},{"type":"direct","tag":"direct"}],"route":{"final":"proxy"},"dns":{"servers":[{"tag":"dns-bootstrap","address":"tls://1.1.1.1","detour":"proxy"}]}}';
    final manager = _manager(runtime, bootstrapper, experienceStore: store);
    addTearDown(manager.dispose);
    manager.selectRouteMode(RouteMode.allExceptRu);
    manager.setRoutingPreferences(
      const PokrovRoutingPreferences.defaults().copyWith(
        purposeRoutes: {PokrovPurposeRoute.ruDirect},
        dnsPreset: PokrovDnsPreset.adguard,
      ),
    );

    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected,
        reason: store.saved.protectionEvents.map((event) => event.detail).join('; '));
    final before = jsonDecode(runtime.stagedPayloads.last.configPayload) as Map;
    runtime.warpEgressFailure = true;
    await runtime.handoffStarted.future.timeout(const Duration(seconds: 3));
    while (manager.busy) {
      await Future<void>.delayed(Duration.zero);
    }
    final recovered = runtime.stagedPayloads.last;
    final after = jsonDecode(recovered.configPayload) as Map;

    expect(recovered.routeMode, RouteMode.allExceptRu);
    expect(after['route'], before['route']);
    expect(after['dns'], before['dns']);
    expect((after['route'] as Map)['final'], 'proxy');
    expect(((after['dns'] as Map)['servers'] as List).cast<Map>()
        .singleWhere((server) => server['tag'] == 'pokrov-user-dns'), {
      'tag': 'pokrov-user-dns',
      'type': 'https',
      'server': 'dns.adguard-dns.com',
      'detour': 'proxy',
      'domain_resolver': 'dns-bootstrap',
    });
  });

  testWidgets('repeated periodic failure retains its trigger in Diagnostics after recovery', (tester) async {
    late _Runtime runtime;
    late ConnectionManager manager;
    await tester.runAsync(() async {
      runtime = _Runtime()..supportsCandidates = true;
      manager = _manager(runtime, _CachedBootstrapper());
      await manager.connect();
      runtime.warpEgressFailure = true;
      await runtime.handoffStarted.future.timeout(const Duration(seconds: 3));
      while (manager.busy) { await Future<void>.delayed(Duration.zero); }
      expect(runtime.handoffProfiles, ['de:cached_1']);
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(manager.snapshot?.lastFailureKind, isNull);
      expect(manager.connectionFailureDiagnostic?.recoveryFailureKind, 'core_egress_probe_failed');

      runtime.periodicFailureKind = 'core_egress_dns_failed';
      runtime.warpEgressFailure = true;
      expect((await manager.readSnapshot()).hasCoreEgressProbeFailure, isTrue);
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while ((runtime.handoffCalls < 2 || manager.busy) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(runtime.handoffProfiles, ['de:cached_1', 'de:cached_2']);
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.calls, isNot(contains('disconnect')));
      expect(manager.snapshot?.lastFailureKind, isNull);
      expect(manager.connectionFailureDiagnostic?.recoveryFailureKind, 'core_egress_dns_failed');
    });
    addTearDown(manager.dispose);
    PokrovDiagnosticsReport report() => PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.android, routeMode: RouteMode.fullTunnel,
      snapshot: manager.snapshot, statusLabel: 'connected', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false, connectionFailure: manager.connectionFailureDiagnostic,
    );
    expect(report().copyWith(checkedAtUtc: DateTime.now().toUtc()).connectionFailure?.recoveryFailureKind,
      'core_egress_dns_failed');
    expect(PokrovConnectionFailureDiagnostic.fromRecovery(const RuntimeSnapshot(
      hostPlatform: HostPlatform.android, lane: RuntimeLane.mobileArtifact,
      phase: RuntimePhase.running, supportsLiveConnect: true,
      artifactDirectory: null, coreBinaryPath: null, helperBinaryPath: null, stagedConfigPath: null,
      canInitialize: false, canConnect: false, message: 'fixture',
      lastFailureKind: 'private-upstream-error')), isNull);
    await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: report(), onRefresh: () async => report(), onOpenProtection: () {}, onOpenSupport: () {},
    )));
    await tester.pump();
    await _openTechnicalDiagnostics(tester);
    final diagnosticsScroll = find.descendant(of: find.byKey(const ValueKey('diagnostics-scroll')),
      matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('diagnostics-connect-failure')), 200,
      scrollable: diagnosticsScroll);
    expect(find.text('Причина последнего восстановления: core_egress_dns_failed'), findsOneWidget);
    expect(find.textContaining('Причина последнего восстановления: core_egress_probe_failed'), findsNothing);
    await tester.runAsync(() async {
      await manager.disconnect();
      expect(manager.connectionFailureDiagnostic, isNull);
      await manager.connect();
      expect(manager.connectionFailureDiagnostic, isNull);
    });
  });

  testWidgets('Windows reports only the failed check when the service clears both readiness flags', (tester) async {
    PokrovDiagnosticsReport report(String? failure, {bool pending = false, bool degraded = false}) =>
        PokrovDiagnosticsPresenter.fromRuntime(
          hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
          statusLabel: 'fixture', warpState: 'disabled', now: DateTime.utc(2026, 12, 15),
          appVersion: '1.5.0', buildNumber: '4115', releaseChannel: 'stable',
          candidateLabel: 'fixture', encryptedDeliveryAvailable: false,
          snapshot: RuntimeSnapshot(
            hostPlatform: HostPlatform.windows, lane: RuntimeLane.windowsService,
            phase: RuntimePhase.configStaged, supportsLiveConnect: true,
            artifactDirectory: null, coreBinaryPath: null, helperBinaryPath: null, stagedConfigPath: null,
            canInitialize: false, canConnect: true, message: 'fixture',
            connectionPending: pending, lastFailureKind: failure,
            dnsState: degraded ? RuntimeDiagnosticState.degraded : RuntimeDiagnosticState.unknown,
            dnsReady: false, coreEgressValidated: false, coreEgressValidationRequired: true,
          ),
        );
    List<String> warnings(PokrovDiagnosticsReport value) => [
      for (final item in value.evidence)
        if (item.state == PokrovDiagnosticEvidenceState.attention) item.key,
    ];
    final unavailable = report('core_egress_probe_unavailable');
    expect(warnings(unavailable), ['egress']);
    expect(unavailable.errorCode, 'CONN-008');
    expect(warnings(report('core_egress_tls_timeout')), ['egress']);
    expect(warnings(report('core_egress_dns_failed')), ['dns']);
    expect(warnings(report('candidate_selection_exhausted', degraded: true)), ['tunnel']);
    expect(report('candidate_selection_exhausted', degraded: true).errorCode, 'CONN-008');
    expect(warnings(report(null, degraded: true)), isEmpty);
    expect(warnings(report('network_unavailable')), ['routes']);
    expect(warnings(report('core_start_failed')), ['tunnel']);
    expect(warnings(report(null)), isEmpty);
    expect(report(null).errorCode, isNull);
    expect(report(null, pending: true).summaryKey, PokrovDiagnosticMessageKey.checking);
    expect(warnings(report(null, pending: true)), isEmpty);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 720);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: unavailable, onRefresh: () async => unavailable,
      onOpenProtection: () {}, onOpenSupport: () {},
    )));
    expect(find.text('Нужно внимание'), findsOneWidget);
    expect(find.text('Не удалось проверить защиту'), findsOneWidget);
    expect(find.textContaining('Повтори проверку'), findsOneWidget);
  });

  testWidgets('Local DPI counts in Russia Direct appear only inside technical diagnostics', (tester) async {
    const aggregate = 'Локальный DPI: готово 1, ожидание 0, сбой 0, отключено 0; '
        'TCP напрямую 21, через VPN 0; отклонено соединений QUIC 3';
    const snapshot = RuntimeSnapshot(
      hostPlatform: HostPlatform.android, lane: RuntimeLane.mobileArtifact,
      phase: RuntimePhase.running, supportsLiveConnect: true,
      artifactDirectory: null, coreBinaryPath: null, helperBinaryPath: null, stagedConfigPath: null,
      canInitialize: false, canConnect: false, message: 'fixture',
      hostDiagnosticsSummary: 'Сеть готова | $aggregate',
    );
    PokrovDiagnosticsReport report(HostPlatform platform, {RouteMode mode = RouteMode.allExceptRu}) => PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: platform, routeMode: mode, snapshot: snapshot,
      statusLabel: 'connected', warpState: 'disabled', now: DateTime.now().toUtc(),
      appVersion: '1.5.0', buildNumber: 'fixture', releaseChannel: 'private', candidateLabel: 'fixture',
      encryptedDeliveryAvailable: false,
    );
    final android = report(HostPlatform.android);
    expect(android.copyWith().androidLocalDpiSummary, aggregate);
    final windows = report(HostPlatform.windows);
    expect(windows.showWindowsLocalDpiRuntime, isTrue);
    expect(windows.androidLocalDpiSummary, isNull);
    expect(report(HostPlatform.android, mode: RouteMode.selectiveServices).androidLocalDpiSummary, aggregate);
    expect(report(HostPlatform.windows, mode: RouteMode.selectiveServices).showWindowsLocalDpiRuntime, isTrue);
    await tester.pumpWidget(MaterialApp(home: PokrovDiagnosticsScreen(
      initialReport: android, onRefresh: () async => android, onOpenProtection: () {}, onOpenSupport: () {},
    )));
    expect(find.byKey(const ValueKey('diagnostics-android-local-dpi-runtime')), findsNothing);
    await _openTechnicalDiagnostics(tester);
    final scroll = find.descendant(of: find.byKey(const ValueKey('diagnostics-scroll')),
      matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(find.byKey(const ValueKey('diagnostics-android-local-dpi-runtime')),
      200, scrollable: scroll);
    expect(find.text(aggregate), findsOneWidget);
  });

  for (final interrupt in ['cancel', 'deny']) {
    test('$interrupt during cached recovery cannot activate a late winner', () async {
      final runtime = _Runtime()..supportsCandidates = true;
      final bootstrapper = _CachedBootstrapper();
      final manager = _manager(runtime, bootstrapper);
      addTearDown(manager.dispose);
      await manager.connect();
      final resolutionsBefore = bootstrapper.resolutions.length;
      bootstrapper.gate = Completer<void>();
      addTearDown(() => bootstrapper.gate!.complete());
      final gate = Completer<void>();
      runtime.alternateProbeGate = gate.future;
      runtime.warpEgressFailure = true;
      await runtime.alternateProbeStarted.future.timeout(const Duration(seconds: 3));
      if (interrupt == 'cancel') {
        await manager.cancel();
      } else {
        await manager.denyAccess();
        gate.complete();
      }
      while (manager.busy) { await Future<void>.delayed(Duration.zero); }
      expect(runtime.handoffCalls, 0);
      expect(runtime.activeProbes, isEmpty);
      expect(bootstrapper.resolutions, hasLength(resolutionsBefore));
      expect(runtime.calls, interrupt == 'deny' ? contains('disconnect') : isNot(contains('disconnect')));
      expect(manager.retainsProtection, interrupt == 'cancel');
    });
  }

  test('Windows records a safe reason when protection acknowledgement fails during handoff', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    addTearDown(() => FlutterSecureStoragePlatform.instance = originalStorage);
    final fixture = await _smartDnsFixture(audience: 'production');
    for (final (detail, expected) in <(Object, String)>[
      ('protocol_incompatible', 'Приложение не смогло распознать ответ службы POKROV.'),
      ({'private': 'synthetic-private-detail'}, 'Подтверждение от службы POKROV не получено.'),
    ]) {
      final runtime = _PersistentCatalogRuntime(hostPlatform: HostPlatform.windows)
        ..retainedWorker = false
        ..guardPeriodicEgressFailure = true;
      final store = _ExperienceStore();
      final manager = _manager(runtime, _PersistentCatalogBootstrapper(fixture.catalog), experienceStore: store,
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.acknowledgements, 1);
      runtime.acknowledgementFailure = PlatformException(code: 'smart_access_restriction_ack_unconfirmed',
          message: 'synthetic-private-message', details: detail);
      runtime.warpEgressFailure = true;
      await manager.readSnapshot();
      await runtime.failedAcknowledgement.future.timeout(const Duration(seconds: 4));
      while (manager.busy) { await Future<void>.delayed(Duration.zero); }
      expect(runtime.acknowledgements, 2);
      final event = store.saved.protectionEvents.singleWhere((event) => event.kind == 'restriction_ack_failed');
      expect(event.detail, expected);
      expect(manager.retainsProtection, isTrue);
      expect(runtime.calls, isNot(contains('disconnect')));
    }
  });

  for (final (cancel, read) in [(false, false), (true, false), (false, true)]) {
    test('Windows ${cancel ? 'cancels' : 'retries'} a busy ${read ? 'lease read' : 'acknowledgement'} during protected handoff', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final originalStorage = FlutterSecureStoragePlatform.instance;
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
      addTearDown(() => FlutterSecureStoragePlatform.instance = originalStorage);
      final fixture = await _smartDnsFixture(audience: 'production');
      final runtime = _PersistentCatalogRuntime(hostPlatform: HostPlatform.windows)
        ..retainedWorker = false
        ..guardPeriodicEgressFailure = true;
      final manager = _manager(runtime, _PersistentCatalogBootstrapper(fixture.catalog),
          authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      if (read) {
        runtime.leaseReadFailure = PlatformException(code: 'smart_access_lease_read_unconfirmed',
            details: 'runtime_busy');
      } else {
        runtime.acknowledgementFailure = PlatformException(code: 'smart_access_restriction_ack_unconfirmed',
            details: 'runtime_busy');
      }
      runtime.warpEgressFailure = true;
      await manager.readSnapshot();
      await runtime.failedAcknowledgement.future.timeout(const Duration(seconds: 4));
      if (cancel) await manager.cancel();
      while (manager.busy) { await Future<void>.delayed(Duration.zero); }
      if (cancel) {
        expect(runtime.acknowledgements, 2);
        expect(runtime.handoffCalls, 0);
      } else {
        expect(runtime.acknowledgements, read ? 2 : 3);
        if (!read) expect(runtime.acknowledgedDigests[2], runtime.acknowledgedDigests[1]);
        expect(runtime.handoffCalls, 1);
        expect(manager.status.phase, ConnectionPhase.connected);
      }
      expect(runtime.calls, isNot(contains('disconnect')));
    });
  }

  test('failed protected recovery never disconnects and explicit off releases it', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _StatsBootstrapper();
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    await manager.refresh();
    final successful = bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'running');
    expect(successful.where((report) => report['duration_ms'] != null), hasLength(1));
    expect(bootstrapper.actualReports.last['duration_ms'], isNull,
        reason: 'the healthy report already consumed the original attempt clock');
    runtime.warpEgressFailure = true;
    runtime.failHandoff = true;
    await runtime.handoffStarted.future;
    while (manager.busy) { await Future<void>.delayed(Duration.zero); }
    final failed = bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed').toList();
    expect(failed, hasLength(1), reason: 'exhausted recovery must report after a healthy connection');
    expect(failed.single['attempt_number'], 1);
    expect(failed.single['duration_ms'], isNull, reason: 'automatic recovery cannot renew the user attempt');
    expect(failed.single['error_code'], 'core_egress_probe_failed');
    expect(failed.single['native_kind'], 'core_egress_probe_failed');
    expect(failed.single['retryable'], isTrue);
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'connect_requested'), hasLength(1));
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 3);
    expect(runtime.handoffProfiles.toSet(), hasLength(3), reason: 'activation failures advance to different candidates');
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.retainsProtection, isTrue);
    await expectLater(manager.repair(), throwsA(isA<BootstrapFailure>()));
    expect(runtime.handoffCalls, inInclusiveRange(4, 6), reason: 'a retry also keeps the native guard');
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.presentation.primaryActionLabel, 'Отключить');
    expect(manager.presentation.primaryActionEnabled, isTrue);
    final shownStop = manager.presentation;
    var disconnectIntents = 0;
    var toggleIntents = 0;
    final intents = ProtectionIntents(
      toggleConnection: () async { toggleIntents++; },
      disconnectConnection: () async { disconnectIntents++; await manager.disconnect(); },
      openConnectionDetails: () {}, openLocations: () {}, openRules: () {},
    );
    final heldHandoff = Completer<void>();
    runtime.handoffRelease = heldHandoff;
    final handoffsBefore = runtime.handoffCalls;
    final retry = manager.repair();
    final superseded = expectLater(retry, throwsA(isA<ConnectionOperationSuperseded>()));
    while (runtime.handoffCalls == handoffsBefore) { await Future<void>.delayed(Duration.zero); }
    expect(manager.busy, isTrue);
    expect(manager.retainsProtection, isTrue);
    expect(manager.presentation.primaryActionLabel, 'Отменить');
    await intents.activatePrimaryAction(manager.presentation);
    expect((toggleIntents, disconnectIntents), (1, 0), reason: 'Cancel keeps the original toggle/cancel callback');
    final stop = intents.activatePrimaryAction(shownStop);
    heldHandoff.complete();
    await superseded;
    await stop;
    expect(disconnectIntents, 1, reason: 'the rendered Stop remains explicit while recovery becomes busy');
    expect(runtime.calls.where((call) => call == 'disconnect'), hasLength(1));
    expect(manager.retainsProtection, isFalse);
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
  test('${platform.name} keeps the verified active tunnel when an alternate is prepared', () async {
    final runtime = _Runtime(hostPlatform: platform)
      ..supportsCandidates = true
      ..guardPeriodicEgressFailure = platform == HostPlatform.windows
      ..omitUnverifiedEffectiveDigest = platform == HostPlatform.android
      ..profileDigest = 'a' * 64
      ..proofObservedAt = DateTime.utc(2026, 10, 8)
      ..profileSource = const RuntimeProfileSource(revision: 'current-owner',
          origin: RuntimeProfileSourceOrigin.managedManifest, protocol: 'vless');
    final bootstrapper = _CatalogFailureBootstrapper()..catalogFailure = null;
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    if (platform == HostPlatform.android) {
      manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
        routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true)));
    }
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);

    final preparation = Completer<void>();
    addTearDown(() {
      if (!preparation.isCompleted) preparation.complete();
    });
    bootstrapper.gate = preparation;
    final requests = bootstrapper.resolutions.length;
    runtime.warpEgressFailure = true;
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((!manager.busy || bootstrapper.resolutions.length == requests) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.status.phase, ConnectionPhase.recovering);
    // The failed observation and a fast fake probe can share one Windows
    // clock tick. Recovery requires strictly newer native evidence.
    final preparingAt = DateTime.now();
    while (!DateTime.now().isAfter(preparingAt)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    runtime.warpEgressFailure = false;
    runtime.proofObservedAt = DateTime.now().toUtc();
    preparation.complete();
    while (manager.busy && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.materialCandidate?.candidateRef, _candidates.first.candidateRef);
    expect(runtime.handoffCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));
  });
  }

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
  test('fresh ${platform.name} native proof retires a preparation-only session rejection', () async {
    final recoveryExperience = _ExperienceStore();
    final runtime = _Runtime(hostPlatform: platform)
      ..supportsCandidates = true
      ..guardPeriodicEgressFailure = platform == HostPlatform.windows
      ..omitUnverifiedEffectiveDigest = platform == HostPlatform.android
      ..profileDigest = 'a' * 64
      ..proofObservedAt = DateTime.utc(2026, 10, 8)
      ..profileSource = RuntimeProfileSource(revision: 'current-owner',
          origin: RuntimeProfileSourceOrigin.values.first, protocol: 'vless');
    final bootstrapper = _CatalogFailureBootstrapper()..catalogFailure = null;
    final manager = _manager(runtime, bootstrapper,
        experienceStore: recoveryExperience,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    if (platform == HostPlatform.android) {
      manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
        routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(autoConnectOnUntrustedWifi: true)));
    }
    addTearDown(manager.dispose);
    Future<void> waitForDesktopPoll() async {
      final reads = runtime.calls.where((call) => call == 'snapshot').length;
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (runtime.calls.where((call) => call == 'snapshot').length == reads &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(runtime.calls.where((call) => call == 'snapshot').length, greaterThan(reads));
    }
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    runtime.failedProbeProfiles.addAll(_candidates.map((candidate) => candidate.candidateRef));
    final preparationGate = Completer<void>();
    bootstrapper.gate = preparationGate;
    bootstrapper.failure = const BootstrapFailure('fixture login recovery required',
      code: 'refresh_expired', statusCode: 401, sessionRejected: true);
    final requestsBeforeRecovery = bootstrapper.resolutions.length;
    runtime.stagedReuseInvalidated = platform == HostPlatform.windows;
    runtime.warpEgressFailure = true;
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((!manager.busy || bootstrapper.resolutions.length == requestsBeforeRecovery) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.busy, isTrue);
    // Protection/Diagnostics may observe Core recovery before preparation ends.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    runtime.warpEgressFailure = false;
    runtime.proofObservedAt = DateTime.now().toUtc();
    await manager.readSnapshot();
    expect(manager.snapshot?.isCleanlyHealthy, isTrue);
    expect(manager.retainsProtection, isTrue, reason: 'an in-flight recovery cannot yet release its owner');
    preparationGate.complete();
    while ((manager.status.phase != ConnectionPhase.actionRequired || manager.busy) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed'), hasLength(1));
    expect(runtime.stagedPayloads, hasLength(1));
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 0, reason: 'recovery exhausted before native replacement');
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(manager.snapshot?.protectionRetained, isFalse);
    expect(manager.snapshot?.proofObservedAt, runtime.proofObservedAt);
    expect(manager.retainsProtection, isTrue, reason: 'App protects traffic while preparation fails');
    expect(manager.presentation.title, 'Соединение требует внимания');

    bootstrapper.gate = null;
    bootstrapper.failure = null;
    expect(manager.snapshot!.hasSameStateAs(runtime.value(runtime.phase)), isTrue,
        reason: 'the next desktop poll observes the same healthy state');
    final pollDeadline = DateTime.now().add(const Duration(seconds: 3));
    while (manager.retainsProtection && DateTime.now().isBefore(pollDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.snapshot?.isCleanlyHealthy, isTrue);
    expect(manager.snapshot?.lastFailureKind, isNull);
    expect(manager.snapshot?.proofObservedAt, runtime.proofObservedAt);
    expect(manager.snapshot?.stagedProfileSource,
        platform == HostPlatform.windows ? null : runtime.profileSource);
    expect(manager.status.phase, ConnectionPhase.connected,
        reason: recoveryExperience.saved.protectionEvents.where((event) => event.kind == 'native_recovery_blocked')
            .map((event) => event.detail).join(' '));
    expect(manager.retainsProtection, isFalse);
    expect(runtime.stagedPayloads, hasLength(1));
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));

    final rf2 = TransportCandidate(candidateRef: 'de:rf2', profileRef: 'rf2', nodeCode: 'de',
      countryCode: 'DE', protocol: 'vless', transport: 'tcp', protection: 'reality',
      priority: 1, network: 'tcp', flow: '', minimumClientRelease: '1.5.0',
      minimumCoreRelease: null, platforms: {HostPlatform.android, HostPlatform.windows}, requiredFeatures: const {}, bridgeId: 'rf2');
    bootstrapper.candidates = [_candidates.first, rf2];
    runtime.failedProbeProfiles..clear()..add(_candidates.first.candidateRef);
    bootstrapper.catalogFailure = const RoutingCatalogFailure('catalog_signature_invalid');
    final failuresBeforeSelection = bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed').length;
    runtime.warpEgressFailure = true;
    final selectionDeadline = DateTime.now().add(const Duration(seconds: 3));
    while ((manager.busy || bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed').length == failuresBeforeSelection) &&
        DateTime.now().isBefore(selectionDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(runtime.probedPayloads.last.materialCandidate?.candidateRef, rf2.candidateRef);
    expect(runtime.handoffCalls, 0, reason: 'the selected alternate failed preparation before native replacement');
    expect(manager.retainsProtection, isTrue);
    runtime.warpEgressFailure = false;
    runtime.proofObservedAt = DateTime.now().toUtc();
    await manager.refresh();
    expect(manager.status.phase, ConnectionPhase.connected,
        reason: recoveryExperience.saved.protectionEvents.where((event) => event.kind == 'native_recovery_blocked')
            .map((event) => event.detail).join(' '));
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.materialCandidate?.candidateRef, _candidates.first.candidateRef,
        reason: 'fresh native proof belongs to the unchanged active owner, not the prepared alternate');
    expect(manager.retainsProtection, isFalse);
    expect(runtime.handoffCalls, 0);
    bootstrapper.catalogFailure = null;

    runtime.failedHandoffKeepsRunning = true;
    runtime.failedHandoffProfile = rf2.candidateRef;
    runtime.stagedReuseInvalidated = false;
    if (platform == HostPlatform.android) runtime.nativeHandoffFailureKind = 'protected_handoff_failed';
    runtime.profileDigest = 'b' * 64;
    runtime.profileSource = const RuntimeProfileSource(revision: 'rf2-owner',
      origin: RuntimeProfileSourceOrigin.managedManifest, protocol: 'vless');
    runtime.warpEgressFailure = true;
    final handoffDeadline = DateTime.now().add(const Duration(seconds: 3));
    while ((runtime.handoffCalls == 0 || manager.busy || manager.status.phase != ConnectionPhase.actionRequired) &&
        DateTime.now().isBefore(handoffDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(runtime.handoffProfiles, [rf2.candidateRef]);
    expect(manager.retainsProtection, isTrue);
    runtime.warpEgressFailure = false;
    await manager.refresh();
    expect(manager.retainsProtection, isTrue, reason: 'the old proof cannot acknowledge the new handoff');
    runtime.proofObservedAt = null;
    await manager.readSnapshot();
    await waitForDesktopPoll();
    expect(manager.retainsProtection, isTrue, reason: 'an unchanged observation without proof cannot release protection');
    runtime.profileDigest = 'c' * 64;
    runtime.proofObservedAt = DateTime.now().toUtc();
    await manager.refresh();
    expect(manager.retainsProtection, isTrue, reason: 'a different native owner cannot release retained protection');
    await manager.readSnapshot();
    await waitForDesktopPoll();
    expect(manager.retainsProtection, isTrue, reason: 'an unchanged foreign owner cannot release protection');
    await Future<void>.delayed(Duration.zero);
    final decisions = recoveryExperience.saved.protectionEvents.where((event) => event.kind == 'native_recovery_blocked');
    final mismatch = decisions.where((event) => event.detail == 'Причина: digestMismatch.');
    expect(mismatch, hasLength(1), reason: 'the same command/reason is recorded once across repeated observations');
    expect(mismatch.single.title, 'Подтверждение восстановления ожидается');
    expect(decisions.map((event) => event.detail).join(), isNot(anyOf(
      contains(rf2.candidateRef), contains(runtime.profileDigest!), contains(runtime.profileSource!.revision))));
    runtime.profileDigest = 'b' * 64;
    runtime.proofObservedAt = DateTime.now().toUtc();
    await manager.refresh();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.status.routes.profileDirty, isFalse);
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.retainsProtection, isFalse);
    expect(manager.materialCandidate?.candidateRef, rf2.candidateRef);
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
  });
  }

  test('fresh Android proof clears a network handoff whose preparation failed before replacement', () async {
    final experience = _ExperienceStore();
    final runtime = _Runtime()
      ..supportsCandidates = true..captivePortal = false
      ..omitUnverifiedEffectiveDigest = true
      ..profileDigest = 'a' * 64
      ..proofObservedAt = DateTime.utc(2026, 10, 8)
      ..profileSource = const RuntimeProfileSource(revision: 'healthy-current-owner',
          origin: RuntimeProfileSourceOrigin.managedManifest, protocol: 'vless');
    final bootstrapper = _Bootstrapper(catalog: true);
    final manager = _manager(runtime, bootstrapper, experienceStore: experience,
        currentWifiProbe: () async => _foregroundWifi(runtime));
    addTearDown(manager.dispose);
    await manager.connect();
    bootstrapper.failure = const BootstrapFailure('profile API unavailable', code: 'managed_profile_unavailable');
    runtime..candidateKey = 'network-b'..candidateContext = 'context-b'..stagedReuseInvalidated = true;
    await manager.resume();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.retainsProtection, isTrue);
    expect(runtime.handoffCalls, 0);
    await manager.refresh();
    expect(manager.retainsProtection, isTrue, reason: 'the previous network proof cannot acknowledge this recovery');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    runtime..profileDigest = 'b' * 64..proofObservedAt = DateTime.now().toUtc();
    await manager.refresh();
    expect(manager.retainsProtection, isTrue, reason: 'fresh proof from a different profile cannot release protection');
    runtime.profileDigest = 'a' * 64;
    runtime.proofObservedAt = DateTime.now().toUtc();
    await manager.refresh();
    expect(manager.status.phase, ConnectionPhase.connected,
        reason: experience.saved.protectionEvents.where((event) => event.kind == 'native_recovery_blocked')
            .map((event) => event.detail).join(' '));
    expect(manager.retainsProtection, isFalse);
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));
  });

  test('Windows announces a verified detached country once without restaging the tunnel', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..phase = RuntimePhase.running..stagedProfile = 'owner'..profileDigest = 'b' * 64
      ..temporaryCountry = 'DE';
    final notices = <String>[];
    final manager = _manager(runtime, _StatsBootstrapper(), notices: notices);
    addTearDown(manager.dispose);
    await manager.refresh();
    await manager.refresh();
    expect(notices.where((text) => text.contains('через Германию')), hasLength(1));
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
  });

  test('cold healthy Android owner restores its display node without selecting a candidate', () async {
    final runtime = _Runtime()
      ..phase = RuntimePhase.running
      ..stagedProfile = 'existing-owner'
      ..profileDigest = 'b' * 64
      ..activeDisplayNodeCode = 'ch';
    final bootstrapper = _StatsBootstrapper();
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.refresh();
    expect(bootstrapper.actualReports.last['selected_node_code'], 'ch');
    expect(manager.status.routes.profileDirty, isTrue, reason: 'displaying the active owner cannot apply pending settings');
    expect(manager.materialCandidate, isNull);
    expect(manager.transportCatalog, isNull);
    expect(bootstrapper.resolutions, isEmpty);
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(runtime.handoffCalls, 0);

    runtime.transportProofPending = true;
    runtime.activeDisplayNodeCode = 'de';
    await manager.refresh();
    expect(bootstrapper.actualReports.last['selected_node_code'], 'ch',
        reason: 'a pending proof cannot replace the last active display node');
  });

  Future<void> checkWindowsUdpRecovery({required bool staleCache}) async {
    final udp = TransportCandidate(candidateRef: 'de:awg31_lab', profileRef: 'awg31_lab',
        nodeCode: 'de', countryCode: 'DE', protocol: 'awg', transport: 'udp', protection: 'awg31',
        priority: _candidates.length, network: 'udp', flow: '', minimumClientRelease: '1.2.0',
        minimumCoreRelease: null, platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final bootstrapper = staleCache
        ? (_CachedBootstrapper(bundle: true)..cachedCatalog = TransportCandidateCatalog(
            revision: 'vless-only', selectedCandidateRef: _candidates.first.candidateRef, candidates: _candidates))
        : _Bootstrapper(catalog: true, bundle: true);
    bootstrapper.candidates = staleCache ? _candidates : [..._candidates, udp];
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.stagedProfile, _candidates.first.candidateRef);
    bootstrapper.candidates = [..._candidates, udp];
    final beforeRecovery = bootstrapper.resolutions.length;
    runtime
      ..failedHandoffProtocol = 'vless'
      ..nativeHandoffFailureKind = 'core_egress_response_timeout'
      ..periodicFailureKind = 'core_egress_response_timeout'
      ..warpEgressFailure = true;
    await runtime.handoffStarted.future.timeout(const Duration(seconds: 5));
    while (manager.busy) { await Future<void>.delayed(Duration.zero); }
    if (staleCache) {
      final freshCatalogs = bootstrapper.resolutions.skip(beforeRecovery).where((call) => call.selected.isEmpty);
      expect(freshCatalogs, hasLength(1));
    }
    expect(runtime.handoffProfiles, contains(udp.candidateRef),
        reason: 'successful preflight on other VLESS profiles must not spend all three tunnel activations');
    expect(runtime.stagedProfile, udp.candidateRef);
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.connectCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
  }

  test('Windows Auto reaches a healthy UDP tunnel after VLESS system egress fails',
      () => checkWindowsUdpRecovery(staleCache: false));
  test('Windows Auto refreshes a VLESS-only cache to activate a newly available UDP route',
      () => checkWindowsUdpRecovery(staleCache: true));

  test('successful probe followed by activation failure advances without disconnect', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true),
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    runtime.failedHandoffProfile = 'de:profile_0';
    await manager.reconnect();
    expect(runtime.handoffProfiles, ['de:profile_0', 'de:profile_1']);
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(runtime.overlappingMutation, isFalse);
  });

  test('routing apply reports failed protected replacement and allows retry', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);

    final preferences = const PokrovRoutingPreferences.defaults()
        .copyWith(localDpiEnabled: true);
    manager.setRoutingPreferences(preferences);
    runtime.failHandoff = true;
    final failedApply = manager.applyRoutingPreferences(preferences);
    await runtime.handoffStarted.future;
    while (manager.busy) { await Future<void>.delayed(Duration.zero); }
    expect(await failedApply, isFalse);
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(manager.status.routes.profileDirty, isTrue);
    expect(runtime.calls, isNot(contains('disconnect')));

    runtime.failHandoff = false;
    runtime.warpEgressFailure = false;
    expect(await manager.applyRoutingPreferences(preferences), isTrue);
    expect(manager.status.routes.profileDirty, isFalse);
  });

  test('routing edits during a protected replacement stay pending until their own apply', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    runtime.handoffRelease = Completer<void>();
    final preferences = const PokrovRoutingPreferences.defaults().copyWith(localDpiEnabled: true);
    manager.setRoutingPreferences(preferences);
    final applying = manager.applyRoutingPreferences(preferences);
    await Future.any<void>([runtime.handoffStarted.future, applying.then<void>((_) {})]);
    expect(runtime.handoffCalls, 1, reason: manager.headline);

    final latest = preferences.copyWith(localDpiEnabled: false);
    manager.setRoutingPreferences(latest);
    expect(await manager.applyRoutingPreferences(latest), isFalse);
    runtime.handoffRelease!.complete();
    expect(await applying, isFalse, reason: 'the older replacement did not apply the later edit');
    expect(manager.snapshot?.phase, RuntimePhase.running);
    expect(manager.status.routes.profileDirty, isTrue);
    expect(runtime.calls, isNot(contains('disconnect')));

    expect(await manager.applyRoutingPreferences(latest), isTrue);
    expect(manager.status.routes.profileDirty, isFalse);
    expect(runtime.handoffCalls, 2);
  });

  test('routing apply stays pending during an in-flight connection', () async {
    final runtime = _Runtime(heldOperation: 'initialize');
    final manager = _manager(runtime, _Bootstrapper());
    addTearDown(manager.dispose);
    final connecting = manager.connect();
    await runtime.operationEntered.future;
    final preferences = const PokrovRoutingPreferences.defaults().copyWith(allowLan: false);
    manager.setRoutingPreferences(preferences);
    expect(await manager.applyRoutingPreferences(preferences), isFalse);
    runtime.releaseOperation.complete();
    await connecting;
    expect(manager.status.routes.profileDirty, isTrue);
  });

  test('routing apply saves while stopped or paused on trusted Wi-Fi', () async {
    final runtime = _Runtime();
    final manager = _manager(runtime, _Bootstrapper(),
      currentWifiProbe: () async => _foregroundWifi(runtime, name: 'Home'));
    addTearDown(manager.dispose);
    await manager.connect();
    final preferences = const PokrovRoutingPreferences.defaults()
        .copyWith(pauseOnTrustedWifi: true, trustedWifiNames: ['Home']);
    manager.setRoutingPreferences(preferences);
    expect(await manager.applyRoutingPreferences(preferences), isTrue);
    expect(runtime.phase, RuntimePhase.configStaged);
    expect(runtime.handoffCalls, 0);

    final stoppedPreferences = preferences.copyWith(allowLan: false);
    manager.setRoutingPreferences(stoppedPreferences);
    expect(await manager.applyRoutingPreferences(stoppedPreferences), isTrue);
    expect(runtime.handoffCalls, 0);
  });

  test('declined protected replacement retires retention after a fresh stopped snapshot', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _Bootstrapper(catalog: true);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.materialCandidate?.candidateRef, _candidates.first.candidateRef);

    bootstrapper.candidates = [_candidates[1]];
    runtime.declineNextHandoff = true;
    await manager.reconnect();
    final replacement = runtime.calls.lastIndexOf('replace');
    expect(runtime.calls.skip(replacement + 1), contains('snapshot'),
        reason: 'decline must read the current host, not reuse the running snapshot');
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
    expect(manager.retainsProtection, isFalse);
    expect(manager.materialCandidate?.candidateRef, _candidates[1].candidateRef,
        reason: 'retire the active candidate while preserving the attempted candidate');
    expect(manager.status.phase, ConnectionPhase.actionRequired);

    await manager.connect();
    expect(runtime.calls.where((call) => call == 'replace'), hasLength(1));
    expect(runtime.connectCalls, 2);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected);
  });

  test('Android VPN denial stops all automatic retries until an explicit second tap', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.android)
      ..supportsCandidates = true
      ..failFirstActivation = true
      ..activationFailureKind = 'vpn_permission_denied';
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.connectCalls, 1);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.presentation.primaryActionLabel, 'Разрешить VPN');
    expect(manager.presentation.isVerified, isFalse);
    await manager.connect();
    expect(runtime.connectCalls, 2);
    expect(manager.presentation.isVerified, isTrue);
  });

  test('first activation egress failure retries stage and connect without protected replacement', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..supportsCandidates = true..failFirstActivation = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true),
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    while (runtime.connectCalls < 2 || manager.busy) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(runtime.calls.where((call) => call == 'stage'), hasLength(2));
    expect(runtime.connectCalls, 2);
    expect(runtime.handoffCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.overlappingMutation, isFalse);
  });

  test('failed first activation and exhausted recovery report one terminal attempt', () async {
    final awg = _CachedBootstrapper.alternatives[1];
    final hy2 = _CachedBootstrapper.alternatives[2];
    final profileGate = Completer<void>();
    final reportGate = Completer<void>();
    final bootstrapper = _StatsBootstrapper()
      ..candidates = [awg, hy2]
      ..gate = profileGate
      ..failedReportGate = reportGate;
    final runtime = _Runtime()..supportsCandidates = true..failFirstActivation = true
      ..activationFailureKind = 'core_egress_dns_failed'
      ..profileSource = RuntimeProfileSource(revision: 'old-awg',
          origin: RuntimeProfileSourceOrigin.values.first, protocol: 'awg31')
      ..failedProbeProfiles.add(hy2.candidateRef);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(() {
      if (!profileGate.isCompleted) profileGate.complete();
      if (!reportGate.isCompleted) reportGate.complete();
      manager.dispose();
    });
    final connecting = manager.connect();
    await bootstrapper.entered.future;
    await Future<void>.delayed(const Duration(milliseconds: 25));
    profileGate.complete();
    await connecting;
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!bootstrapper.actualReports.any((report) => report['runtime_phase'] == 'failed') &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final failed = bootstrapper.actualReports.singleWhere((report) => report['runtime_phase'] == 'failed');
    expect(failed['error_code'], 'CONN-008');
    expect(failed['attempt_number'], 1);
    expect(failed['duration_ms'], greaterThanOrEqualTo(25));
    expect(failed['candidate_ref'], awg.candidateRef);
    expect(failed['native_kind'], 'core_egress_dns_failed',
        reason: 'recovery of the same attempt keeps its own native failure');
    expect((failed['connectivity'] as Map)['staged_protocol'], 'awg31');
    expect(failed['retryable'], isTrue);
    expect(runtime.connectCalls, 1);
    expect(manager.busy, isTrue, reason: 'recovery awaits terminal stats before finishing the attempt');
    reportGate.complete();
    while (manager.busy && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(manager.busy, isFalse);
    bootstrapper.failedReportGate = null;
    await manager.setInterfaceMode(PokrovInterfaceMode.advanced);
    await manager.setPreferredCandidate(hy2.candidateRef);
    await manager.connect();
    final freshFailure = bootstrapper.actualReports.singleWhere((report) =>
        report['runtime_phase'] == 'failed' && report['attempt_number'] == 2);
    expect(freshFailure['error_code'], 'CONN-008');
    expect(freshFailure['failure_kind'], 'candidate_selection_exhausted');
    expect(freshFailure['native_kind'], isNull);
    expect(freshFailure['connectivity'], {'proof_stage': 'unknown'},
        reason: 'a failed pre-stage HY2 probe cannot adopt the old AWG material');
    expect(freshFailure['selected_node_code'], isEmpty);
    expect(runtime.connectCalls, 1);
    expect(bootstrapper.actualReports.singleWhere((report) =>
        report['runtime_phase'] == 'connect_requested' && report['attempt_number'] == 2)
        ['connectivity'], {'proof_stage': 'unknown'});
    expect(manager.snapshot?.lastFailureKind, 'core_egress_dns_failed',
        reason: 'the native evidence is retained, only report attribution changes');
    runtime.failFirstActivation = false;
    runtime.failedProbeProfiles.clear();
    runtime.profileSource = RuntimeProfileSource(revision: 'new-hy2',
        origin: RuntimeProfileSourceOrigin.values.first, protocol: 'hysteria2');
    await manager.refresh();
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed'), hasLength(2));
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'failed'), hasLength(2));
    expect(bootstrapper.actualReports.where((report) => report['runtime_phase'] == 'connect_requested')
        .map((report) => report['attempt_number']), [1, 2, 3]);
    bootstrapper.actualReports.clear();
    await manager.disconnect();
    await manager.refresh();
    final stopped = bootstrapper.actualReports.lastWhere((report) =>
        report['runtime_phase'] == 'runtime_observed');
    expect((stopped['connectivity'] as Map)['proof_stage'], 'not_running',
        reason: 'the owned Stop response remains valid runtime evidence');
  });

  test('Windows tray verifies a retained guard before retrying and never restarts after Stop', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..phase = RuntimePhase.artifactReady
      ..restoredHandoffGuard = true
      ..restoredGuardFailureKind = 'transition_guard_active';
    final manager = _manager(runtime, _Bootstrapper(),
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
      experienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu));
    addTearDown(manager.dispose);
    await manager.refresh();
    expect(manager.needsWindowsRecovery, isTrue);
    runtime..restoredHandoffGuard = false..lastStopReason = 'user_requested';
    await manager.retryWindowsRecovery();
    expect(manager.needsWindowsRecovery, isFalse);
    expect(runtime.connectCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));
    runtime..restoredHandoffGuard = true..lastStopReason = null;
    await manager.refresh();
    await manager.retryWindowsRecovery();
    expect(runtime.connectCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
  });

  test('explicit Stop cancels a tray retry before late startup can take ownership', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows, heldOperation: 'connect')
      ..phase = RuntimePhase.artifactReady
      ..restoredHandoffGuard = true
      ..restoredGuardFailureKind = 'transition_guard_active'
      ..releaseConnectOnCancel = true;
    final manager = _manager(runtime, _Bootstrapper(),
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
      experienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu));
    addTearDown(manager.dispose);
    await manager.refresh();
    final retry = manager.retryWindowsRecovery();
    await runtime.operationEntered.future.timeout(const Duration(seconds: 2));
    final stop = manager.disconnectForExit();
    runtime.restoredHandoffGuard = false;
    await retry;
    expect(await stop, isTrue);
    expect(runtime.connectCalls, 1);
    expect(runtime.cancelled, contains('request-1'));
    expect(manager.needsWindowsRecovery, isFalse);
    expect(manager.snapshot?.phase, isNot(RuntimePhase.running));
  });

  test('first Windows click after service restart resumes the retained guard', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows, heldOperation: 'connect')
      ..phase = RuntimePhase.artifactReady
      ..restoredHandoffGuard = true
      ..restoredGuardFailureKind = 'transition_guard_active';
    final manager = _manager(runtime, _Bootstrapper(),
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed,
      experienceStore: _CatalogPickerExperience(routeMode: RouteMode.allExceptRu));
    addTearDown(manager.dispose);
    await manager.refresh();
    expect(manager.retainsProtection, isTrue);
    expect(manager.presentation.subtitle, contains('для всех приложений'));
    expect(manager.presentation.primaryActionLabel, 'Подключить');
    expect(manager.presentation.primaryActionIsDisconnect, isFalse);

    final connecting = manager.toggle();
    try {
      await runtime.operationEntered.future.timeout(const Duration(seconds: 2));
      expect(manager.retainsProtection, isTrue);
      runtime.restoredHandoffGuard = false;
    } finally {
      runtime.releaseOperation.complete();
      await connecting;
    }

    expect(runtime.connectCalls, 1);
    expect(runtime.stagedPayloads.single.routeMode, RouteMode.allExceptRu);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
  });

  test('retry after UI restart preserves a guard without in-memory candidate state', () async {
    final runtime = _Runtime()..supportsCandidates = true..phase = RuntimePhase.running
      ..restoredHandoffGuard = true..warpEgressFailure = true..failHandoff = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    expect(runtime.handoffCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
  });

  test('a server change includes traffic received while the dashboard was hidden', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final manager = _manager(runtime, _Bootstrapper(catalog: true));
    addTearDown(manager.dispose);
    await manager.connect();
    final session = manager.trafficSession;
    final started = session.started;
    expect(started, isNotNull);
    RuntimeLiveStats totals(int origin, int mb) => RuntimeLiveStats(
      available: true, counterOrigin: origin, uplinkTotalBytes: 0,
      downlinkTotalBytes: mb * 1024 * 1024, counterState: RuntimeTrafficCounterState.available);
    session.record(totals(1, 800), DateTime.now());
    runtime.traffic = totals(1, 920);
    await manager.reconnect();
    expect(runtime.handoffCalls, 1);
    session.record(totals(2, 30), DateTime.now());
    expect(session.bytes, 950 * 1024 * 1024);
    expect(session.started, started);
    expect(session.rates.last.down, isNull);
    await manager.disconnect();
    expect(session.bytes, isNull);
  });

  test('healthy catalog reconnect and repair cancellation retain protection until explicit off', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _Bootstrapper(catalog: true);
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    runtime.pendingFirstEgress = true;
    await manager.repair();
    expect(runtime.handoffCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.busy, isFalse);

    bootstrapper.gate = Completer<void>();
    final previousResolutions = bootstrapper.resolutions.length;
    final preparing = manager.reconnect();
    while (bootstrapper.resolutions.length == previousResolutions) {
      await Future<void>.delayed(Duration.zero);
    }
    final cancelledPreparation = manager.cancel();
    expect(runtime.calls, isNot(contains('disconnect')));
    bootstrapper.gate!.complete();
    await Future.wait([preparing, cancelledPreparation]);
    expect(runtime.phase, RuntimePhase.running);
    expect(runtime.handoffCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.busy, isFalse);

    bootstrapper.gate = null;
    runtime.handoffRelease = Completer<void>();
    Future<void> Function()? cancelRepair;
    final replacement = manager.repair(onCancelAvailable: (value) => cancelRepair = value);
    final interruptedRepair = expectLater(replacement, throwsA(isA<ConnectionOperationSuperseded>()));
    while (runtime.handoffCalls == 1) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(cancelRepair, isNotNull);
    final cancellation = cancelRepair!();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.calls, isNot(contains('disconnect')));
    runtime.handoffRelease!.complete();
    await Future.wait([interruptedRepair, cancellation]);
    expect(cancelRepair, isNull);
    expect(runtime.phase, RuntimePhase.running);
    expect(runtime.connectCalls, 1);
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.busy, isFalse);
    await manager.disconnect();
    expect(runtime.calls.where((call) => call == 'disconnect'), hasLength(1));
    expect(runtime.phase, RuntimePhase.configStaged);
  });

  test('failed country switch keeps the running catalog and offers the requested protocols', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..supportsCandidates = true;
    final de = _candidates.first;
    final us = TransportCandidate(candidateRef: 'us:reality', profileRef: 'reality',
      nodeCode: 'us', countryCode: 'US', protocol: 'vless', transport: 'tcp', protection: 'reality',
      priority: 0, network: 'tcp', flow: '', minimumClientRelease: '1.5.0', minimumCoreRelease: null,
      platforms: {HostPlatform.windows}, requiredFeatures: const {});
    final service = _Bootstrapper(catalog: true, bundle: true)..candidates = [de];
    final manager = _manager(runtime, service,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    service.candidates = [us];
    runtime.failedProbeCandidates.add(us.candidateRef);
    await manager.chooseCountry('US');
    expect(manager.transportCatalog?.candidates, [de]);
    expect(manager.locationTransportCatalog?.candidates, [us]);
    expect(runtime.handoffCalls, 0);
    runtime.failedProbeCandidates.clear();
    await manager.chooseProtocol(us.candidateRef);
    expect(runtime.handoffCalls, 1);
    expect(manager.materialCandidate?.nodeCode, 'us');
  });

  test('connection draft batches a route and country, guards double apply and survives cancellation', () async {
    final runtime = _Runtime();
    final store = _ExperienceStore();
    final bootstrapper = _Bootstrapper();
    final manager = _manager(runtime, bootstrapper, experienceStore: store);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.allExceptRu), const {});
    await manager.connect();
    expect(manager.presentation.isVerified, isTrue);
    await manager.chooseCountry('DE');
    expect(runtime.handoffCalls, 1);
    manager.stageRoute(RouteMode.fullTunnel);
    manager.stageWarp(true);
    await manager.chooseCountry('PL');
    expect(manager.hasPendingSettings, isTrue);
    expect(runtime.handoffCalls, 1);
    expect(store.saved.preferredCountryCode, 'DE');
    manager.discardSettings();
    expect(store.saved.firstRouteScopeMode, RouteMode.allExceptRu);
    expect(manager.hasPendingSettings, isFalse);
    manager.stageRoute(RouteMode.fullTunnel);
    manager.stageAutoWhitelist(false);
    await manager.chooseCountry('PL');
    expect(runtime.handoffCalls, 1);
    final first = manager.applyPendingSettings();
    expect(await manager.applyPendingSettings(), isFalse);
    expect(await first, isTrue);
    expect(runtime.handoffCalls, 2);
    expect(runtime.connectCalls, 1);
    expect(bootstrapper.requestedCountries.last, 'PL');
    expect(store.saved.firstRouteScopeMode, RouteMode.fullTunnel);
    expect(store.saved.autoWhitelistEnabled, isFalse);
    expect(manager.hasPendingSettings, isFalse);
    await manager.disconnect();
    manager.stageRoute(RouteMode.allExceptRu);
    expect(await manager.applyPendingSettings(), isTrue);
    expect(store.saved.firstRouteScopeMode, RouteMode.allExceptRu);
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 2);
  });

  test('a rejected settings change keeps only the freshly verified previous route on screen', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)..profileDigest = 'a' * 64;
    final account = _Bootstrapper();
    final manager = _manager(runtime, account,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.fullTunnel), const {});
    await manager.connect();
    expect(manager.presentation.isVerified, isTrue);
    manager.stageRoute(RouteMode.allExceptRu);
    account.failure = const BootstrapFailure('test offline');
    expect(await manager.applyPendingSettings(), isFalse);
    expect(runtime.handoffCalls, 0);
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.presentation.primaryActionLabel, 'Отключить');
    expect(manager.status.routes.profileDirty, isTrue);
    expect(manager.canRestoreWorkingSettings, isTrue);
    runtime.profileDigest = 'b' * 64;
    await manager.readSnapshot();
    expect(manager.presentation.isVerified, isFalse, reason: 'a different profile cannot inherit that proof');
    expect(runtime.calls, isNot(contains('disconnect')));
  });

  test('Windows can retry the saved country under protection without disconnecting', () async {
    final runtime = _Runtime(hostPlatform: HostPlatform.windows);
    final account = _Bootstrapper();
    final manager = _manager(runtime, account,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    await manager.connect();
    final started = manager.trafficSession.started;
    runtime
      ..failHandoff = true
      ..restoredHandoffGuard = true
      ..restoredGuardFailureKind = 'core_egress_dns_failed';
    await manager.chooseCountry('PL');
    expect(manager.canRestoreWorkingSettings, isTrue);
    expect(manager.snapshot?.phase, RuntimePhase.configStaged, reason: manager.headline);
    expect(manager.presentation.primaryActionIsDisconnect, isTrue);
    runtime.failHandoff = false;
    final beforeRetry = runtime.handoffCalls;
    final retry = manager.applyPendingSettings();
    expect(await manager.applyPendingSettings(), isFalse);
    expect(await retry, isTrue);
    expect(runtime.handoffCalls, beforeRetry + 1);
    expect(account.requestedCountries.last, 'PL');
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(manager.trafficSession.started, started);
    expect(manager.canRestoreWorkingSettings, isFalse);
  });

  test('connection draft restores only a verified selection for the current account', () async {
    final runtime = _Runtime();
    final store = _ExperienceStore();
    final bootstrapper = _Bootstrapper();
    final manager = _manager(runtime, bootstrapper, experienceStore: store);
    addTearDown(manager.dispose);
    manager.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
      firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.allExceptRu,
      favoriteNodeCodes: ['de']), const {});
    await manager.connect();
    expect(await manager.restoreWorkingSettings(), isFalse);
    manager.stageRoute(RouteMode.fullTunnel);
    await manager.chooseCountry('PL');
    bootstrapper.failure = const BootstrapFailure('test offline');
    expect(await manager.applyPendingSettings(), isFalse);
    expect(manager.canRestoreWorkingSettings, isTrue);
    expect(store.saved.preferredCountryCode, 'PL');
    bootstrapper.failure = null;
    final restore = manager.restoreWorkingSettings();
    expect(await manager.restoreWorkingSettings(), isFalse);
    expect(await restore, isTrue);
    expect(store.saved.firstRouteScopeMode, RouteMode.allExceptRu);
    expect(store.saved.preferredCountryCode, isEmpty);
    expect(store.saved.favoriteNodeCodes, ['de']);
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.canRestoreWorkingSettings, isFalse);
    manager.stageRoute(RouteMode.fullTunnel);
    bootstrapper.failure = const BootstrapFailure('test offline');
    expect(await manager.applyPendingSettings(), isFalse);
    expect(manager.canRestoreWorkingSettings, isTrue);
    await manager.invalidateAccountSession();
    expect(await manager.restoreWorkingSettings(), isFalse);
  });

  test('location callback retains the running tunnel without catalog capabilities', () async {
    final runtime = _Runtime();
    final manager = _manager(runtime, _Bootstrapper());
    addTearDown(manager.dispose);
    manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({
      'countries': [
        {'code': 'CH', 'country': 'Switzerland', 'cities': [
          {'code': 'ch', 'city': 'Zurich'},
        ]},
      ],
    }));
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.transportCatalog, isNull);
    expect(manager.snapshot?.transportCapabilities, isNull);

    await manager.setPreferredLocation('ch', 'direct');

    expect(runtime.calls, containsAllInOrder(['invalidate', 'replace']));
    expect(runtime.calls, isNot(contains('disconnect')));
    expect(runtime.calls.where((call) => call == 'stage'), hasLength(1));
    expect(runtime.connectCalls, 1);
    expect(runtime.handoffCalls, 1);
    expect(runtime.stagedProfile, 'ch:profile_0');
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.busy, isFalse);
  });

  for (final ordinaryCatalog in [true, false]) {
    test('location preference uses ${ordinaryCatalog ? 'catalog policy' : 'legacy lab'} transport metadata', () async {
      final current = SmartConnectProfile.tryParse({
        'transport_profile': 'awg31_lab', 'profile_revision': 'current-awg',
        'shortlist': [{'code': 'de'}, {'code': 'us'}],
      })!;
      final bootstrapper = _Bootstrapper(catalog: ordinaryCatalog)..smartConnect = current;
      final runtime = _Runtime()..supportsCandidates = ordinaryCatalog;
      final manager = _manager(runtime, bootstrapper);
      addTearDown(manager.dispose);
      manager.updateLocationsCatalog(ClientLocationsCatalog.fromJson({
        'transport_profile': 'legacy_reality_fallback', 'profile_revision': 'locations-policy',
        'countries': [{'code': 'US', 'country': 'USA', 'cities': [{'code': 'us', 'city': 'New York'}]}],
      }));
      await manager.connect();
      await manager.disconnect();

      await manager.setPreferredLocation('us', 'direct');

      final preference = bootstrapper.nodePreferences.single;
      expect(preference.transportProfile, ordinaryCatalog ? 'legacy_reality_fallback' : 'awg31_lab');
      expect(preference.profileRevision, ordinaryCatalog ? 'locations-policy' : 'current-awg');
      expect(preference.shortlist, same(current.shortlist));
    });
  }

  test('enabled signed transport mode cannot fall through to ordinary catalog profiles', () async {
    final runtime = _Runtime();
    final bootstrapper = _ManifestBootstrapper();
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(bootstrapper.entered.isCompleted, isFalse,
      reason: 'ordinary catalog cannot bypass the required bound ATS runtime');
    expect(runtime.calls, isNot(contains('stage')));
    expect(runtime.connectCalls, 0);
    expect(manager.presentation.isVerified, isFalse);
  });

  test('Windows restores selected-app routing after adding an app and restarting', () async {
    final store = _ExperienceStore();
    final original = _manager(_Runtime(hostPlatform: HostPlatform.windows),
        _Bootstrapper(), experienceStore: store);
    addTearDown(original.dispose);
    original.restoreConnectionPreferences(const PokrovClientExperienceState.empty().copyWith(
        firstRouteScopeConfirmed: true, firstRouteScopeMode: RouteMode.allExceptRu), const {});
    original.addSelectedAppId('msedge.exe');
    await Future<void>.delayed(Duration.zero);
    expect(store.saved.selectedAppIds, ['msedge.exe']);

    final runtime = _Runtime(hostPlatform: HostPlatform.windows);
    final bootstrapper = _Bootstrapper()..materialConfigPayload = '''{
      "inbounds": [{"type":"tun","tag":"tun-in"}],
      "outbounds": [{"type":"socks","tag":"proxy","server":"127.0.0.1","server_port":1080},
        {"type":"direct","tag":"direct"}],
      "dns": {"servers":[{"type":"https","tag":"dns-remote","server":"1.1.1.1","detour":"proxy"}],
        "final":"dns-remote"},
      "route": {"final":"proxy"}
    }''';
    final restarted = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(restarted.dispose);
    restarted.restoreConnectionPreferences(store.saved, const {});
    await restarted.connect();
    expect(runtime.stagedPayloads.single.routeMode, RouteMode.selectedApps);
  });

  test('manual app modes tolerate unavailable catalog but verified RU scope stays closed', () async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _CatalogFailureBootstrapper()
      ..catalogFailure = const BootstrapFailure('Rules unavailable',
          statusCode: HttpStatus.serviceUnavailable, code: 'routing_catalog_unavailable');
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    manager.addSelectedAppId('com.example.app');
    for (final mode in [RouteMode.selectedApps, RouteMode.excludedApps]) {
      manager.selectRouteMode(mode);
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(runtime.stagedPayloads.last.routeMode, mode);
      await manager.disconnect();
    }
    final connects = runtime.connectCalls;
    manager.applyRuAppPreset(RouteMode.excludedApps, ['com.example.app'], true);
    await manager.connect();
    expect(runtime.connectCalls, connects);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
  });

  Future<void> checkFirstVpnProfile(HostPlatform platform, {RouteMode mode = RouteMode.allExceptRu}) async {
    final isWindows = platform == HostPlatform.windows;
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = originalHttpOverrides);
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    final directory = await Directory.systemTemp.createTemp('pokrov-optional-catalog-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
    });
    var catalogRequests = 0;
    var managedProfileRequests = 0;
    final preparationWaits = <Duration>[];
    var managedApiUnavailable = false;
    var failedManagedRequests = 0;
    var catalogApiUnavailable = false;
    var invalidCatalogSignature = false;
    final catalogNow = DateTime.now().toUtc();
    // Alphabetical keys match the existing canonical catalog encoding.
    final signedPayload = {
      'audience': 'production', 'evidence': <Object>[],
      'expires_at': _smartDnsTime(catalogNow.add(const Duration(hours: 1))),
      'issued_at': _smartDnsTime(catalogNow.subtract(const Duration(minutes: 1))),
      'revision': 1, 'schema_version': 'pokrov-routing-catalog-v1', 'security_revision': 1,
      'services': [<String, Object>{}], 'sources': [<String, Object>{}],
    };
    final catalogDigest = (await Sha256().hash(utf8.encode(jsonEncode(signedPayload))))
        .bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
    final downloadedRuleSets = <String>{};
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path.startsWith('/rule-sets/')) {
          downloadedRuleSets.add(request.uri.pathSegments.last);
          request.response.add([1, 2, 3]);
        } else if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed' && managedApiUnavailable) {
          failedManagedRequests++;
          request.response.statusCode = HttpStatus.serviceUnavailable;
          request.response.write('{"detail":"temporarily unavailable"}');
        } else if (request.uri.path == '/api/client/profile/managed' && ++managedProfileRequests == 1) {
          expect(request.headers.value('X-POKROV-Require-Exit'), '1');
          const warpRef = 'warp:warp_free:warp_direct';
          request.response.write(jsonEncode({
            'profile_revision': 'synthetic-warp', 'config_format': 'singbox-json',
            'transport_profile': 'warp_free', 'transport_kind': 'warp_direct',
            'transport_catalog': {
              'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'synthetic-warp',
              'selected_candidate_ref': warpRef,
              'candidates': [{
                'candidate_ref': warpRef, 'profile_ref': 'warp_free', 'warp_mode': 'warp_direct',
                'node_code': '', 'country_code': 'ZZ', 'protocol': 'warp',
                'transport': 'udp', 'protection': 'warp', 'priority': 0,
                'parameters': {'network': 'udp', 'flow': ''},
                'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
                  'platforms': [platform.name], 'required_features': <String>[]},
              }],
            },
            'provisioning': {'status': 'ready', 'sync_ok': false, 'readiness_source': 'client_local_warp'},
            'access': {'access_state': 'trial_premium',
              'expiry_at': catalogNow.add(const Duration(days: 2)).toIso8601String()},
            'config_payload': {
              'outbounds': [
                {'type': 'selector', 'tag': 'proxy', 'outbounds': ['block'], 'default': 'block'},
                {'type': 'block', 'tag': 'block'},
              ],
              'route': {'final': 'proxy'},
            },
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          request.response.write(jsonEncode({
            'profile_revision': 'synthetic-profile', 'config_format': 'singbox-json',
            'transport_profile': 'legacy_reality_fallback', 'transport_kind': 'reality',
            'transport_catalog': {
              'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'synthetic-profile',
              'selected_candidate_ref': 'de:legacy_reality_fallback',
              'candidates': [{
                'candidate_ref': 'de:legacy_reality_fallback', 'profile_ref': 'legacy_reality_fallback',
                'node_code': 'de', 'country_code': 'DE', 'protocol': 'vless',
                'transport': 'tcp', 'protection': 'reality', 'priority': 0,
                'parameters': {'network': 'tcp', 'flow': ''},
                'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
                  'platforms': [platform.name],
                  'required_features': ['singbox_reality_v1', 'singbox_tls_v1', 'singbox_utls_v1', 'singbox_vless_v1']},
              }],
            },
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': 'paid_unlimited',
              'expiry_at': DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String()},
            'config_payload': {
              'outbounds': [
                {'type': 'selector', 'tag': 'proxy', 'outbounds': ['test-node'], 'default': 'test-node'},
                {'type': 'vless', 'tag': 'test-node', 'server': isWindows ? '192.0.2.10' : 'vpn.example.invalid', 'server_port': 443,
                  'uuid': '11111111-1111-4111-8111-111111111111'},
              ],
              'route': {'final': 'proxy'},
            },
          }));
        } else if (request.uri.path == '/api/client/routing-catalog') {
          catalogRequests++;
          if (invalidCatalogSignature) {
            request.response.write(jsonEncode({
              'schema': 'routing-catalog-response-v1',
              'envelope': {'algorithm': 'Ed25519', 'key_id': 'synthetic',
                'payload_sha256': catalogDigest, 'payload': signedPayload,
                'signature_b64': 'invalid'},
            }));
          } else if (catalogApiUnavailable) {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.write('{"detail":"temporarily unavailable"}');
          } else {
            request.response.write('{}');
          }
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}',
      supportDirectoryResolver: () async => directory,
      routingCatalogStore: RoutingCatalogStore(enabled: mode == RouteMode.allExceptRu,
        verifier: RoutingCatalogVerifier(publicKeysById: {'synthetic': base64Encode(List.filled(32, 1))},
          audience: 'production')),
      allExceptRuRuleSetUrlsResolver: (tag) => ['http://127.0.0.1:${server.port}/rule-sets/$tag.srs'],
      delayScheduler: (delay) async => preparationWaits.add(delay),
      maxRequestAttempts: 1,
    );
    final runtime = _Runtime(hostPlatform: platform)..supportsCandidates = true;
    final manager = _manager(runtime, bootstrapper,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.selectRouteMode(mode);
    final phases = <ConnectionPhase>[];
    manager.addListener(() => phases.add(manager.status.phase));
    await manager.connect();
    expect(
        phases,
        containsAllInOrder([
          ConnectionPhase.preparing,
          ConnectionPhase.activating,
          ConnectionPhase.connected
        ]));
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.status.routes.ipv4, isNull);
    expect(manager.status.routes.ipv6, isNull);
    expect(manager.status.dns.ready, isTrue);
    expect(manager.status.egress.validated, isTrue);
    expect(managedProfileRequests, 2);
    expect(preparationWaits, [const Duration(seconds: 1)]);
    expect(runtime.probedProtocols, ['vless']);
    final staged = runtime.stagedPayloads.single;
    expect(staged.routeMode, mode);
    if (mode == RouteMode.fullTunnel) return;
    expect(catalogRequests, greaterThan(0));
    final config = jsonDecode(staged.configPayload) as Map;
    final route = config['route'] as Map;
    final ruleSets = (route['rule_set'] as List).cast<Map>();
    final rules = (route['rules'] as List).cast<Map>();
    const ruTags = {'pokrov-ru-domain-whitelist', 'pokrov-ru-domain-category',
      'pokrov-ru-ip-country', 'pokrov-ru-ip-whitelist'};
    expect(ruleSets.map((rule) => rule['tag']).toSet(), containsAll(ruTags));
    expect(downloadedRuleSets, containsAll(ruTags.map((tag) => '$tag.srs')));
    for (final tag in ruTags) {
      expect(rules.any((rule) => rule['outbound'] == 'direct' &&
          ((rule['rule_set'] as List?)?.contains(tag) ?? false)), isTrue);
    }
    expect(route['final'], 'proxy');
    if (!isWindows) {
      expect(rules, contains(allOf(containsPair('domain_suffix', '.ru'),
          containsPair('outbound', 'direct'))));
    }
    await manager.disconnect();
    expect(manager.status.phase, ConnectionPhase.disconnected);
    expect(manager.busy, isFalse);
    catalogApiUnavailable = true;
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(jsonDecode(runtime.stagedPayloads.last.configPayload), config);
    await manager.disconnect();
    final catalogRequestsBeforeCache = catalogRequests;
    managedApiUnavailable = true;
    await manager.connect();
    final refreshDeadline = DateTime.now().add(const Duration(seconds: 2));
    while (failedManagedRequests == 0 && DateTime.now().isBefore(refreshDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(failedManagedRequests, greaterThan(0), reason: 'the background refresh still tried the API');
    expect(catalogRequests, catalogRequestsBeforeCache, reason: 'the quick path reads the absent catalog cache only');
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(manager.presentation.isVerified, isTrue);
    expect(runtime.connectCalls, 3);
    expect(jsonDecode(runtime.stagedPayloads.last.configPayload), config,
      reason: 'authorized cached VPN material and all four RU direct rules are retained');
    await manager.disconnect();
    managedApiUnavailable = false;
    invalidCatalogSignature = true;
    await expectLater(bootstrapper.fetchRoutingCatalog(hostPlatform: platform),
      throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'catalog_signature_invalid')));
    await manager.connect();
    expect(catalogRequests, greaterThan(catalogRequestsBeforeCache));
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.presentation.isVerified, isFalse);
    expect(runtime.connectCalls, 3, reason: 'signature failure cannot fall through to the VPN cache');
  }

  test('Windows Russia Direct tolerates a broken optional catalog and retains RU rules',
      () => checkFirstVpnProfile(HostPlatform.windows));
  test('Android Russia Direct tolerates a broken optional catalog and retains RU rules',
      () => checkFirstVpnProfile(HostPlatform.android));
  for (final platform in [HostPlatform.windows, HostPlatform.android]) {
    test('${platform.name} full tunnel waits for a VPN exit after a WARP-only response without consent',
        () => checkFirstVpnProfile(platform, mode: RouteMode.fullTunnel));
  }

  test('ordinary SmartDNS delivery reads signed resolver pins and scopes 403 denials', () async {
    final originalHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = originalHttpOverrides);
    final originalStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    final directory = await Directory.systemTemp.createTemp('pokrov-smart-dns-delivery-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await _deleteTestDirectory(directory);
      FlutterSecureStoragePlatform.instance = originalStorage;
    });
    final fixture = await _smartDnsFixture(resolverBootstrapIp: '31.58.216.201');
    final legacyEnvelope = await _signedSmartDns({...fixture.providers.payload,
      'providers': [for (final row in fixture.providers.payload['providers']! as List)
        {...(row as Map).cast<String, Object?>()}..remove('resolver_bootstrap_ip')],
    }, 'pokrov-smart-access-providers-v1', fixture.key);
    final pinnedEnvelope = await _signedSmartDns({...fixture.providers.payload, 'revision': 2},
      'pokrov-smart-access-providers-v1', fixture.key);
    final profile = await smartAccessProfileSha256('ordinary SmartDNS delivery');
    final template = await _smartDnsLease(catalog: fixture.catalog, providers: fixture.providers,
      verifier: fixture.verifier, key: fixture.key, profile: profile);
    await File('${directory.path}/app-first-session-windows.json').writeAsString(jsonEncode({
      'schema_version': 1, 'install_id': 'synthetic-install', 'account_id': 'synthetic-account',
      'session_token_storage': 'secure', 'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionToken(hostPlatform: HostPlatform.windows,
      installId: 'synthetic-install', sessionToken: 'synthetic-session');
    var published = false;
    String? providerDenial;
    var sendProviderDenialHeader = false;
    final requests = <String>[];
    unawaited(() async {
      await for (final request in server) {
        requests.add('${request.method} ${request.uri}');
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer synthetic-session');
        Object reply;
        if (request.uri.path == '/api/client/smart-access/providers') {
          expect(request.method, 'GET');
          expect(request.uri.queryParameters, {'resolver_bootstrap_ip': '1'});
          await request.drain<void>();
          if (providerDenial case final detail?) {
            request.response.statusCode = HttpStatus.forbidden;
            request.response.headers.set('X-POKROV-Auth-Error', 'forbidden');
            if (sendProviderDenialHeader) request.response.headers.set('X-POKROV-Error', detail);
            reply = {'detail': detail};
          } else {
            reply = {'schema': 'smart-access-providers-response-v1',
              'envelope': published ? pinnedEnvelope : legacyEnvelope};
          }
        } else if (request.uri.path == '/api/client/smart-access/control') {
          expect(request.method, 'POST');
          await request.drain<void>();
          request.response.statusCode = HttpStatus.forbidden;
          request.response.headers.set('X-POKROV-Auth-Error', 'forbidden');
          reply = {'detail': 'smart_access_device_unavailable'};
        } else {
          expect(request.method, 'POST');
          expect(request.uri.path, '/api/client/smart-access/lease');
          final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
          expect(body['provider_policy_sha256'], pinnedEnvelope['payload_sha256']);
          final nonce = body['request_nonce'];
          reply = {'schema': 'smart-access-lease-response-v1', 'envelope': await _signedSmartDns({
            ...template.grant, 'request_nonce': nonce,
            'device_binding': await smartAccessProfileSha256(
              'pokrov-smart-access-device-v1\u0000$nonce\u0000synthetic-account\u0000synthetic-install'),
            'lease': {...template.lease, 'provider_policy_revision': 2,
              'provider_policy_sha256': pinnedEnvelope['payload_sha256']},
          }, 'pokrov-smart-access-grant-v1', fixture.key)};
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(reply));
        await request.response.close();
      }
    }());
    final public = base64Encode((await fixture.key.extractPublicKey()).bytes);
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:${server.port}',
      apiFallbackBaseUrls: const [], supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets, maxRequestAttempts: 1,
      routingCatalogStore: RoutingCatalogStore(enabled: true,
        verifier: RoutingCatalogVerifier(publicKeysById: {'fixture': public}, audience: 'lab')),
      smartAccessPolicyStore: SmartAccessPolicyStore(enabled: true, verifier: fixture.verifier));
    final cancelled = Completer<void>();
    Future<VerifiedSmartAccessProviderPolicy> fetch() => bootstrapper.fetchSmartAccessProviders(
      hostPlatform: HostPlatform.windows, operationIsCurrent: () => true,
      remainingBudget: const Duration(seconds: 5), cancelled: cancelled.future);
    final legacy = await fetch();
    expect((legacy.payload['providers']! as List).cast<Map>().first.containsKey('resolver_bootstrap_ip'), isFalse);
    published = true;
    final pinned = await fetch();
    expect(availableSmartAccessProviders(policy: pinned, platform: 'windows', now: DateTime.now())
      .map((provider) => provider['provider_id']), contains('old'));
    final grant = await bootstrapper.requestSmartAccessLease(hostPlatform: HostPlatform.windows,
      catalog: fixture.catalog, providerPolicy: pinned, capabilityId: 'gemini-old',
      profileSha256: profile, origin: 'current-origin', family: 'ipv4', feature: 'web_request',
      operationIsCurrent: () => true, remainingBudget: const Duration(seconds: 5), cancelled: cancelled.future);
    expect(grant.lease['resolver_bootstrap_ip'], '31.58.216.201');
    expect(smartAccessNativeDns(grant, directOutbound: 'direct', bootstrapDnsServer: 'dns-direct')['tls'],
      {'enabled': true, 'server_name': 'dns.example.test'});
    expect(requests, hasLength(3));
    expect(requests.any((request) => request.contains('first-provider-qa')), isFalse);

    final managerDirectory = await Directory('${directory.path}/manager').create();
    final managerBootstrapper = _SmartDnsBootstrapper(managerDirectory, fixture.catalog, fixture.providers,
      (_) async => throw StateError('A denied provider policy must not request a lease'))
      ..cached.failure = null
      ..loadProviders = fetch;
    final account = AccountSessionCoordinator(accountActions: null)
      ..updateSubscriptionInfo(await managerBootstrapper.fetchClientSubscription(hostPlatform: HostPlatform.windows));
    final runtime = _SmartDnsRuntime();
    final manager = _manager(runtime, managerBootstrapper, accountSessionCoordinator: account,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.selectRouteMode(RouteMode.allExceptRu);

    Future<void> expectSignedFallback() async {
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected,
        reason: '${sendProviderDenialHeader ? 'service header' : 'string detail'} / ${manager.headline}');
      final fallback = jsonDecode(runtime.stagedPayloads.last.configPayload) as Map;
      expect((fallback['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isFalse);
      expect(((fallback['route'] as Map)['rules'] as List).cast<Map>().any((row) =>
        (row['domain'] as List?)?.contains('gemini.google.com') == true && row['outbound'] == 'proxy'), isTrue);
      await manager.disconnect();
    }

    providerDenial = 'smart_access_access_denied';
    sendProviderDenialHeader = true;
    await expectSignedFallback();
    sendProviderDenialHeader = false;
    await expectSignedFallback();
    await expectLater(fetch(), throwsA(isA<BootstrapFailure>()
      .having((failure) => failure.code, 'code', 'smart_access_access_denied')
      .having((failure) => failure.operationalErrorCode, 'technical code', 'API-005')
      .having((failure) => failure.message, 'message',
        'Для SmartDNS нужен действующий Premium. Проверь статус во вкладке «Доступ».')));

    providerDenial = 'unrelated_forbidden';
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.headline, 'Сервер не подтвердил доступ к SmartDNS. Проверь статус доступа в кабинете.');
    expect(runtime.connectCalls, 2);
    expect(runtime.stagedPayloads, hasLength(2));
    expect(managerBootstrapper.leaseRequests, 0);

    await expectLater(bootstrapper.fetchSmartAccessControl(hostPlatform: HostPlatform.windows,
      profileDigest: profile, operationIsCurrent: () => true,
      remainingBudget: const Duration(seconds: 5), cancelled: cancelled.future), throwsA(isA<BootstrapFailure>()
        .having((failure) => failure.code, 'code', 'smart_access_device_unavailable')
        .having((failure) => failure.message, 'message',
          'Не удалось подтвердить устройство для SmartDNS. Проверь, что оно активно в кабинете.')));
  });

  test('SmartDNS resolver bootstrap pins preserve TLS identity and bind renewal scope', () async {
    final legacy = await _smartDnsFixture();
    final pinned = await _smartDnsFixture(resolverBootstrapIp: '31.58.216.201');
    final profile = await smartAccessProfileSha256('resolver bootstrap profile');
    Future<VerifiedSmartAccessLease> leaseFor(({VerifiedRoutingCatalog catalog,
        VerifiedSmartAccessProviderPolicy providers, SmartAccessVerifier verifier, SimpleKeyPair key}) fixture,
        {String? override}) => _smartDnsLease(catalog: fixture.catalog, providers: fixture.providers,
          verifier: fixture.verifier, key: fixture.key, profile: profile, resolverBootstrapIpOverride: override);
    final oldGrant = await leaseFor(legacy);
    final grant = await leaseFor(pinned);
    expect(smartAccessNativeDns(oldGrant, directOutbound: 'direct', bootstrapDnsServer: 'dns-direct'), {
      'tag': smartAccessDnsTag(oldGrant), 'address': 'https://dns.example.test/dns-query',
      'address_resolver': 'dns-direct', 'detour': 'direct', 'address_strategy': 'ipv4_only',
    });
    expect(oldGrant.runtimeScopeSha256, '8f92044cb134bbf8c18c4146581b3985a4c7a263398e96f7e0226703f5270d9f');
    expect(smartAccessNativeDns(grant, directOutbound: 'direct', bootstrapDnsServer: 'dns-direct'), {
      'type': 'https', 'tag': smartAccessDnsTag(grant), 'server': '31.58.216.201',
      'server_port': 443, 'path': '/dns-query', 'detour': 'direct',
      'tls': {'enabled': true, 'server_name': 'dns.example.test'},
    });
    expect(grant.runtimeScopeSha256, isNot(oldGrant.runtimeScopeSha256));
    await expectLater(leaseFor(pinned, override: '1.0.0.1'),
      throwsA(isA<RoutingCatalogFailure>().having((failure) => failure.code, 'code', 'smart_access_capability_mismatch')));
    await expectLater(_smartDnsFixture(resolverBootstrapIp: '127.0.0.1'),
      throwsA(isA<RoutingCatalogFailure>().having((failure) => failure.code, 'code', 'smart_access_policy_invalid')));
    final identity = SmartAccessLeaseIdentity.fromGrant(grant);
    Future<VerifiedSmartAccessProviderPolicy> updatedPolicy(String pin) async => pinned.verifier.verifyProvider(
      await _signedSmartDns({
        ...pinned.providers.payload, 'revision': 2,
        'providers': [for (final row in pinned.providers.payload['providers']! as List)
          {...(row as Map).cast<String, Object?>(), 'resolver_bootstrap_ip': pin}],
      }, 'pokrov-smart-access-providers-v1', pinned.key), now: DateTime.now().toUtc(),
      minimumRevision: 1, minimumSecurityRevision: 1, currentPayloadSha256: pinned.providers.payloadSha256);
    final same = await updatedPolicy('31.58.216.201');
    expect(await smartAccessLeaseRevocation(grant: identity, policy: same, now: DateTime.now().toUtc(),
      verifiedGrant: grant), isNull);
    expect(await same.matchesRetainedRuntimeScope(identity.lease, DateTime.now().toUtc()), isTrue);
    final changed = await updatedPolicy('1.0.0.1');
    expect(await smartAccessLeaseRevocation(grant: identity, policy: changed, now: DateTime.now().toUtc(),
      verifiedGrant: grant), SmartAccessLeaseRevocation.drain);
    expect(await changed.matchesRetainedRuntimeScope(identity.lease, DateTime.now().toUtc()), isFalse);
  });

  test('SmartDNS lease 500 keeps the allExceptRu VPN fallback', () async {
    final fixture = await _smartDnsFixture();
    final directory = await Directory.systemTemp.createTemp('pokrov-smart-dns-vpn-500-');
    addTearDown(() => _deleteTestDirectory(directory));
    final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, fixture.providers,
      (_) async => throw const BootstrapFailure('lease failed', statusCode: 500,
        operation: 'POST /api/client/smart-access/lease'))
      ..cached.failure = null;
    final account = AccountSessionCoordinator(accountActions: null)
      ..updateSubscriptionInfo(await bootstrapper.fetchClientSubscription(hostPlatform: HostPlatform.windows));
    final runtime = _SmartDnsRuntime();
    final manager = _manager(runtime, bootstrapper, accountSessionCoordinator: account,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.selectRouteMode(RouteMode.allExceptRu);

    await manager.connect();

    expect(bootstrapper.leaseRequests, 1);
    expect(manager.status.phase, ConnectionPhase.connected, reason: manager.headline);
    expect(runtime.connectCalls, 1);
    final fallback = jsonDecode(runtime.stagedPayloads.single.configPayload) as Map;
    expect((fallback['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isFalse);
    expect(((fallback['route'] as Map)['rules'] as List).cast<Map>().any((row) =>
      (row['domain'] as List?)?.contains('gemini.google.com') == true && row['outbound'] == 'proxy'), isTrue);
  });

  test('SmartDNS lease 500 without VPN never stages a DNS-only or fallback profile', () async {
    final fixture = await _smartDnsFixture();
    final directory = await Directory.systemTemp.createTemp('pokrov-smart-dns-local-500-');
    addTearDown(() => _deleteTestDirectory(directory));
    final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, fixture.providers,
      (_) async => throw const BootstrapFailure('lease failed', statusCode: 500,
        operation: 'POST /api/client/smart-access/lease'))
      ..cached.failure = null;
    final runtime = _SmartDnsRuntime();
    final manager = _manager(runtime, bootstrapper,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
      routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(selectedCatalogServiceIds: {'gemini'})));
    manager.selectRouteMode(RouteMode.selectiveServices);

    await manager.connect();

    expect(bootstrapper.leaseRequests, 1);
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(bootstrapper.cached.resolutions, isEmpty, reason: 'a lease 500 cannot introduce a VPN into DNS-only preparation');
    expect(runtime.stagedPayloads, isEmpty);
    expect(runtime.connectCalls, 0);
    expect(runtime.calls, isNot(contains('disconnect')));
  });

  test('SmartDNS complete scope wins before affinity and partial local access uses VPN fallback', () async {
    final fixture = await _smartDnsFixture();
    final now = DateTime.now().toUtc();
    Future<List<Map<String, Object?>>> select(VerifiedSmartAccessProviderPolicy providers,
        {String provider = ''}) => selectSmartAccessWebCapabilities(
      catalog: fixture.catalog, providers: providers, serviceIds: {'gemini'}, platform: 'windows',
      now: now, selectionSeed: '01' * 32, isCurrent: () => true,
      preferredCapabilityIds: {'gemini': 'gemini-old'}, selectedProviderId: provider);
    expect((await select(fixture.providers)).map((row) => row['capability_id']), ['gemini-complete'],
      reason: 'complete IPv6/external scope must outrank old IPv4/owned affinity');
    expect((await select(fixture.providers, provider: 'old')).map((row) => row['capability_id']), ['gemini-old'],
      reason: 'manual provider identity must not be replaced by a complete provider');
    final old = (fixture.providers.payload['capabilities']! as List).first as Map<String, Object?>;
    final partial = await fixture.verifier.verifyProvider(await _signedSmartDns({
      ...fixture.providers.payload, 'capabilities': [old],
    }, 'pokrov-smart-access-providers-v1', fixture.key), now: now, minimumRevision: 0,
        minimumSecurityRevision: 1, currentPayloadSha256: null);
    expect((await select(partial)).map((row) => row['capability_id']), ['gemini-old'],
      reason: 'a partial capability remains available for a VPN-backed profile');

    final directory = await Directory.systemTemp.createTemp('pokrov-partial-smart-dns-');
    addTearDown(() => _deleteTestDirectory(directory));
    final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, partial,
      (profile) => _smartDnsLease(catalog: fixture.catalog, providers: partial,
        verifier: fixture.verifier, key: fixture.key, profile: profile));
    final runtime = _Runtime(hostPlatform: HostPlatform.windows)
      ..routingCatalogWindowVersion = 1..routingCatalogControlVersion = 4..smartAccessLeaseVersion = 1;
    final manager = _manager(runtime, bootstrapper,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
      routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(selectedCatalogServiceIds: {'gemini'})));
    manager.selectRouteMode(RouteMode.selectiveServices);
    await manager.connect();
    expect(bootstrapper.leaseRequests, 1, reason: 'local preparation obtained the old single-host lease');
    expect(bootstrapper.cached.resolutions, isNotEmpty,
      reason: 'the unleased RPC host must reject local success and enter the existing VPN resolver');
    expect(manager.status.phase, ConnectionPhase.actionRequired,
      reason: 'the synthetic VPN resolver is unavailable; partial local service is not connected');
    expect(manager.presentation.isVerified, isFalse);
    expect(runtime.stagedPayloads, isEmpty, reason: 'a partial local profile must never be staged as DNS-only');
    expect(runtime.connectCalls, 0);
  });

  for (final failure in ['core_egress_probe_failed', 'core_egress_timeout']) {
    test('local SmartDNS $failure recovers through protected VPN', () async {
      final fixture = await _smartDnsFixture(completeIpv4Scope: true);
      final directory = await Directory.systemTemp.createTemp('pokrov-smart-dns-recovery-');
      addTearDown(() => _deleteTestDirectory(directory));
      final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, fixture.providers,
        (profile) => _smartDnsLease(catalog: fixture.catalog, providers: fixture.providers,
          verifier: fixture.verifier, key: fixture.key, profile: profile))
        ..cached.failure = null;
      final runtime = _SmartDnsRuntime();
      final experience = _ExperienceStore();
      final manager = _manager(runtime, bootstrapper,
        experienceStore: experience,
        authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
      addTearDown(manager.dispose);
      manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
        routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(
          selectedCatalogServiceIds: {'gemini'}, smartDnsProviderId: 'old')));
      manager.selectRouteMode(RouteMode.selectiveServices);
      await manager.connect();
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(bootstrapper.cached.resolutions, isEmpty, reason: 'initial connection is local SmartDNS');
      final local = jsonDecode(runtime.stagedPayloads.single.configPayload) as Map;
      expect((local['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isTrue);
      runtime.periodicFailureKind = failure;
      runtime.warpEgressFailure = true;
      expect((await manager.readSnapshot()).lastFailureKind, failure);
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (runtime.handoffCalls == 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(runtime.handoffCalls, 1, reason: '${manager.headline}; ${experience.saved.protectionEvents.map((event) => event.detail).join('; ')}');
      while (manager.busy) { await Future<void>.delayed(Duration.zero); }
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(bootstrapper.cached.resolutions, hasLength(1));
      expect(bootstrapper.leaseRequests, 1, reason: 'VPN recovery does not retry the failed provider');
      expect(runtime.handoffCalls, 1);
      expect(runtime.calls, isNot(contains('disconnect')), reason: 'recovery retains the native owner');
      final fallback = jsonDecode(runtime.stagedPayloads.last.configPayload) as Map;
      expect((fallback['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isFalse);
      expect(((fallback['route'] as Map)['rules'] as List).cast<Map>().any((row) =>
        (row['domain'] as List?)?.contains('gemini.google.com') == true && row['outbound'] == 'proxy'), isTrue);
    });
  }

  test('SmartDNS policy publication race uses VPN and refetches on next Connect', () async {
    final fixture = await _smartDnsFixture(completeIpv4Scope: true);
    final directory = await Directory.systemTemp.createTemp('pokrov-smart-dns-policy-race-');
    addTearDown(() => _deleteTestDirectory(directory));
    var policyChanged = true;
    final bootstrapper = _SmartDnsBootstrapper(directory, fixture.catalog, fixture.providers, (profile) async {
      if (policyChanged) {
        throw const BootstrapFailure('provider policy changed', code: 'smart_access_policy_changed',
          statusCode: HttpStatus.conflict);
      }
      return _smartDnsLease(catalog: fixture.catalog, providers: fixture.providers,
        verifier: fixture.verifier, key: fixture.key, profile: profile);
    })..cached.failure = null;
    final runtime = _SmartDnsRuntime();
    final experience = _ExperienceStore();
    final manager = _manager(runtime, bootstrapper,
      experienceStore: experience,
      authorizeWindows: () async => PokrovWindowsTunnelAuthorization.allowed);
    addTearDown(manager.dispose);
    manager.updateExperience(const PokrovClientExperienceState.empty().copyWith(
      routingPreferences: const PokrovRoutingPreferences.defaults().copyWith(
        selectedCatalogServiceIds: {'gemini'}, smartDnsProviderId: 'old')));
    manager.selectRouteMode(RouteMode.selectiveServices);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected,
      reason: '${manager.headline}; ${experience.saved.protectionEvents.map((event) => event.detail).join('; ')}');
    expect(bootstrapper.providerReads, 1);
    expect(bootstrapper.leaseRequests, 1);
    expect(bootstrapper.cached.resolutions, hasLength(1));
    final fallback = jsonDecode(runtime.stagedPayloads.single.configPayload) as Map;
    expect((fallback['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isFalse);
    expect(((fallback['route'] as Map)['rules'] as List).cast<Map>().any((row) =>
      (row['domain'] as List?)?.contains('gemini.google.com') == true && row['outbound'] == 'proxy'), isTrue);
    await manager.disconnect();
    policyChanged = false;
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(bootstrapper.providerReads, 2);
    expect(bootstrapper.leaseRequests, 2);
    expect(bootstrapper.cached.resolutions, hasLength(1));
    final local = jsonDecode(runtime.stagedPayloads.last.configPayload) as Map;
    expect((local['outbounds'] as List).cast<Map>().any((row) => row['type'] == 'pokrov-smart-access'), isTrue);
  });

  test('catalog DNS lane failure asks to check DNS settings', () async {
    final runtime = _Runtime();
    final bootstrapper = _CatalogFailureBootstrapper()
      ..catalogFailure = const RoutingCatalogFailure('catalog_dns_lane_invalid');
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.headline,
      'Не удалось применить настройки DNS. Проверь выбранный DNS и повтори подключение.');
    expect(runtime.connectCalls, 0);
  });

  test('catalog clock rollback asks to check device time', () async {
    final runtime = _Runtime();
    final bootstrapper = _CatalogFailureBootstrapper()
      ..catalogFailure = const RoutingCatalogFailure('catalog_clock_rollback');
    final manager = _manager(runtime, bootstrapper);
    addTearDown(manager.dispose);
    await manager.connect();
    expect(manager.status.phase, ConnectionPhase.actionRequired);
    expect(manager.headline,
        'Не удалось подтвердить время устройства. Проверь дату и время, затем повтори подключение.');
    expect(runtime.connectCalls, 0);
    final report = bootstrapper.actualReports.singleWhere((value) => value['runtime_phase'] == 'failed');
    expect(report['error_code'], 'API-008');
    expect(report['failure_operation'], 'routing_catalog');
    expect(report['failure_kind'], 'catalog_clock_rollback');
  });

  testWidgets('pending first access keeps the command cancellable and ignores its late result', (tester) async {
    final runtime = _Runtime()..supportsCandidates = true;
    final bootstrapper = _CachedBootstrapper()
      ..cacheAvailable = false
      ..gate = Completer<void>();
    final manager = _manager(runtime, bootstrapper);
    final first = manager.connect();
    await bootstrapper.entered.future;
    expect(bootstrapper.lastProfileTimeout, const Duration(seconds: 40));
    bootstrapper.signalAccessWait!(true);
    await tester.pump(const Duration(minutes: 5));
    expect(manager.canCancel, isTrue);
    expect(runtime.connectCalls, 0);
    final disconnect = manager.disconnect();
    await tester.pump();
    expect(bootstrapper.cancelled, isTrue);
    bootstrapper.gate!.complete();
    await Future.wait([first, disconnect]);
    expect(runtime.calls, isNot(contains('stage')));
    expect(runtime.connectCalls, 0);
    expect(manager.attemptId, 2);
    expect(manager.busy, isFalse);
    const pendingMessage = 'Доступ ещё готовится. Нажми «Подключить», чтобы повторить попытку.';
    bootstrapper.failure = const BootstrapFailure(pendingMessage,
        code: 'access_preparing', operationalCode: 'API-011');
    await manager.connect();
    expect(manager.headline, 'Сервер ещё не подготовил подключение. Попробуй ещё раз позже.');
    expect(runtime.calls, isNot(contains('stage')));
    expect(runtime.connectCalls, 0);
    bootstrapper.failure = const BootstrapFailure('not yet ready', operationalCode: 'API-011');
    await manager.connect();
    expect(manager.headline, 'Сервер ещё не подготовил подключение. Попробуй ещё раз позже.');
    bootstrapper.cacheAvailable = true;
    await manager.connect();
    expect(bootstrapper.lastProfileTimeout, const Duration(seconds: 3));
    expect(manager.status.phase, ConnectionPhase.connected);
    expect(runtime.connectCalls, 1);
    manager.dispose();
  });

  testWidgets('replacement joins initialize and keeps one native owner', (tester) async {
    final coldRuntime = _Runtime(heldOperation: 'initialize');
    final coldExperience = _ExperienceStore();
    final coldManager = _manager(coldRuntime, _Bootstrapper(), experienceStore: coldExperience);
    final coldConnect = coldManager.connect();
    await tester.pump();
    expect(coldRuntime.operationEntered.isCompleted, isTrue);
    await tester.pump(const Duration(seconds: 20));
    expect(coldManager.busy, isTrue);
    expect(coldManager.status.phase, isNot(ConnectionPhase.actionRequired));
    expect(coldRuntime.calls, isNot(contains('stage')));
    coldRuntime.releaseOperation.complete();
    await tester.pump();
    await coldConnect;
    expect(coldManager.status.phase, ConnectionPhase.connected,
        reason: coldExperience.saved.protectionEvents
            .where((event) => event.kind.startsWith('connect_unexpected_'))
            .map((event) => event.detail).join('; '));
    expect(coldManager.presentation.isVerified, isTrue);
    expect(coldRuntime.connectCalls, 1);
    coldManager.dispose();

    final runtime = _Runtime(heldOperation: 'initialize');
    final manager = _manager(runtime, _Bootstrapper());
    final first = manager.connect();
    await tester.pump();
    expect(runtime.operationEntered.isCompleted, isTrue);
    await tester.pump(const Duration(seconds: 20));
    final cancellation = manager.cancel();
    final replacement = manager.connect();
    final replacementId = manager.attemptId;
    await tester.pump();
    expect(runtime.overlappingMutation, isFalse);
    expect(runtime.calls, isNot(contains('stage')));
    expect(runtime.connectCalls, 0);
    runtime.releaseOperation.complete();
    await tester.pump();
    await Future.wait([first, cancellation, replacement]);
    expect(runtime.overlappingMutation, isFalse);
    expect(manager.attemptId, replacementId);
    expect(manager.presentation.isVerified, isTrue);
    expect(manager.busy, isFalse);
    expect(runtime.calls.where((call) => call == 'stage'), hasLength(1));
    expect(runtime.connectCalls, 1);
    manager.dispose();
  });

  for (final operation in ['stage', 'connect']) {
    test('replacement joins $operation and keeps one native owner', () async {
      final runtime = _Runtime(heldOperation: operation);
      if (operation == 'connect') runtime.releaseStopRead = Completer<void>();
      final manager = _manager(runtime, _Bootstrapper());
      addTearDown(manager.dispose);
      final first = manager.connect();
      await runtime.operationEntered.future;
      final cancellation = manager.cancel();
      final replacement = manager.connect();
      final replacementId = manager.attemptId;
      await Future<void>.delayed(Duration.zero);
      expect(runtime.overlappingMutation, isFalse);
      runtime.releaseOperation.complete();
      if (operation == 'connect') {
        await runtime.stopReadEntered.future;
        expect(runtime.connectCalls, 1,
            reason: 'replacement must wait for stopped readback');
        expect(manager.busy, isTrue);
        runtime.releaseStopRead!.complete();
      }
      await Future.wait([first, cancellation, replacement]);
      expect(runtime.overlappingMutation, isFalse);
      expect(manager.attemptId, replacementId);
      expect(manager.presentation.isVerified, isTrue);
      expect(manager.busy, isFalse);
      if (operation == 'connect') {
        expect(runtime.cancelled, contains('request-1'));
        expect(runtime.connectCalls, 2);
      }
    });
  }

  test('disconnect supersedes a pending Windows authorization', () async {
    final entered = Completer<void>();
    final authorization = Completer<PokrovWindowsTunnelAuthorization>();
    final runtime = _Runtime(hostPlatform: HostPlatform.windows);
    final manager = _manager(runtime, _Bootstrapper(), authorizeWindows: () {
      entered.complete();
      return authorization.future;
    });
    addTearDown(manager.dispose);
    final first = manager.connect();
    await entered.future;
    final disconnect = manager.disconnect();
    authorization.complete(PokrovWindowsTunnelAuthorization.allowed);
    await Future.wait([first, disconnect]);
    expect(runtime.connectCalls, 0);
    expect(manager.busy, isFalse);
  });

  test(
      'cancel joins post-connect WARP fallback and confirms the tunnel stopped',
      () async {
    final runtime = _Runtime(heldOperation: 'warp')
      ..pendingFirstEgress = true
      ..warpEgressFailure = true;
    final manager = _manager(runtime, _Bootstrapper(warpEnabled: true));
    addTearDown(manager.dispose);
    await manager.setWarpRuntimeConsent(true);
    await manager.connect();
    await runtime.operationEntered.future;
    final cancellation = manager.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(runtime.calls, isNot(contains('disconnect')),
        reason: 'native WARP profile mutation must settle before stop');
    runtime.releaseOperation.complete();
    await cancellation;
    expect(runtime.calls, contains('disconnect'));
    expect(runtime.connectCalls, 1,
        reason: 'cancelled fallback must not reconnect');
    expect(runtime.overlappingMutation, isFalse);
    expect(manager.snapshot?.phase, isNot(RuntimePhase.running));
    expect(manager.status.phase, ConnectionPhase.disconnected);
    expect(manager.busy, isFalse);
  });
}

Future<void> _saveSettings(WidgetTester tester) async {
  final apply = find.text('Сохранить настройки');
  if (apply.evaluate().isEmpty && find.byType(ui.HomeScreen).evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(apply, -200,
        scrollable: find.descendant(of: find.byType(ui.HomeScreen), matching: find.byType(Scrollable)).first);
  }
  await Scrollable.ensureVisible(tester.element(apply), alignment: .5);
  await tester.pumpAndSettle();
  await tester.tap(apply);
  await tester.pumpAndSettle();
}

/// Settings → «Что идёт через POKROV» is where the route page opens now.
Future<void> _openRules(WidgetTester tester) async {
  await tester.tap(find.text('Настройки').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.tap(find.text('Что идёт через POKROV').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Settings → «Страна» opens the country page.
Future<void> _openLocations(WidgetTester tester) async {
  await tester.tap(find.text('Настройки').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.tap(find.text('Страна').last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}
