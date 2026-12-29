part of pokrov_app_shell;

extension _SmartAccessRuntimeOperations on ConnectionManager {
  void _validateFirstProviderQaRuleOrder(String payload, VerifiedFirstProviderQaPermit permit) {
    final leaseId = permit.grant.lease['lease_id'];
    final admittedDomains = permit.domainNames.toSet();
    final config = jsonDecode(payload) as Map;
    final blockedOutbounds = (config['outbounds'] as List).cast<Map>()
        .where((row) => row['type'] == 'block').map((row) => row['tag']).toSet();
    final blockedDns = ((config['dns'] as Map)['servers'] as List).cast<Map>()
        .where((row) => row['address'] is String && (row['address'] as String).startsWith('rcode://'))
        .map((row) => row['tag']).toSet();
    for (final section in const ['route', 'dns']) {
      final rules = ((config[section] as Map)['rules'] as List).cast<Map>();
      for (final admittedDomain in admittedDomains) {
        final first = rules.indexWhere((rule) => (rule['pokrov_catalog_window'] as Map?)?['lease_id'] == leaseId &&
            (rule['domain'] as List?)?.contains(admittedDomain) == true);
        if (first < 0) throw const RoutingCatalogFailure('smart_access_qa_rule_missing');
        for (final rule in rules.take(first)) {
          // Safety rules may stop the request. They cannot silently route it by
          // an earlier user/app rule or resolve an admitted host through bootstrap Direct.
          if (const {'sniff', 'hijack-dns', 'reject'}.contains(rule['action'])) continue;
          if (blockedOutbounds.contains(rule['outbound']) || blockedDns.contains(rule['server'])) continue;
          if (rule['ip_cidr'] != null && _clientExperience.routingPreferences.allowLan &&
              jsonEncode(rule['ip_cidr']) == jsonEncode(_clientExperience.routingPreferences.effectiveLanSubnets)) continue;
          final domains = rule['domain'];
          if (domains is List && domains.isNotEmpty && domains.every((domain) => domain is String &&
              domain.toLowerCase().replaceFirst(RegExp(r'\.$'), '') != admittedDomain) &&
              !rule.containsKey('domain_suffix') && !rule.containsKey('domain_regex') && !rule.containsKey('rule_set')) continue;
          throw const RoutingCatalogFailure('smart_access_qa_earlier_rule');
        }
      }
    }
  }

  Future<Map<String, Object?>?> _readFirstProviderQaContext() async {
    final qa = _activeFirstProviderQa;
    final engine = _runtimeEngine;
    final binding = _connectionCoordinator.activeSmartAccessLeases;
    if (qa == null || qa.profileDigest == null || engine is! RuntimeSmartAccessBackgroundControl || binding == null) {
      final diagnostic = _firstProviderQaControlDiagnostic;
      return diagnostic == null ? null : Map.unmodifiable(diagnostic);
    }
    final leaseId = qa.permit.grant.lease['lease_id']! as String;
    bool current() => !_disposed && !_runtimeBusy && identical(_activeFirstProviderQa?.permit, qa.permit) &&
      _firstProviderQaControlConfirmed && qa.requestId != null && engine is RuntimeConnectCancellation &&
      (engine as RuntimeConnectCancellation).activeConnectRequestId == qa.requestId &&
      _connectionCoordinator.ownsOperation(qa.generation) && qa.profileRevision == _managedProfileRevision &&
      !_accessDenialPending && !_cachedProfileFallbackGate.authorizationDenied &&
      (_activeCandidateRef ?? _candidateRef) == qa.transportCandidateRef &&
      _runtimeSnapshot?.isCleanlyHealthy == true && _runtimeSnapshot?.protectionRetained == false &&
      // qa.profileDigest captures the acknowledged final stage. Runtime control
      // withdraws reusable staged bytes while retaining this effective owner.
      _runtimeSnapshot?.effectiveProfileDigest == qa.profileDigest && binding.profileDigest == qa.profileDigest &&
      _runtimeSnapshot?.coreModuleSha256 == qa.permit.payload['core_module_sha256'] &&
      identical(_connectionCoordinator.activeSmartAccessLeases, binding) && binding.leases.length == 1 &&
      binding.leases.single.leaseId == leaseId && DateTime.now().toUtc().isBefore(qa.permit.expiresAt) &&
      !_connectionCoordinator.receivedCatalogRevocation(binding) &&
      _connectionCoordinator.receivedCatalogServiceRevocations(binding).isEmpty &&
      _connectionCoordinator.receivedSmartAccessRevocations(binding).isEmpty;
    if (!current()) _firstProviderQaProofClosed = true;
    if (!_firstProviderQaProofClosed) {
      try {
        final native = await (engine as RuntimeSmartAccessBackgroundControl)
            .readSmartAccessLeases(qa.profileDigest!).timeout(_actionTimeout);
        if (!identical(_activeFirstProviderQa?.permit, qa.permit)) return null;
        final selection = native.selections[qa.permit.serviceId];
        if (!current() || native.leaseIds.length != 1 || !native.leaseIds.contains(leaseId) || selection?.leaseId != leaseId) {
          _firstProviderQaProofClosed = true;
        } else {
          final proof = selection!.readiness;
          _firstProviderQaNativeGuardClosed = proof?.fallbackGuardClosed;
          if (proof?.fallbackGuardClosed == true || proof?.status == 'failure' ||
              (proof != null && proof.leaseId.isNotEmpty && proof.leaseId != leaseId)) {
            final issuedAt = DateTime.parse(qa.permit.payload['issued_at']! as String).millisecondsSinceEpoch;
            if (proof != null && proof.status == 'failure' && proof.leaseId == leaseId &&
                proof.startedAtMs >= issuedAt &&
                proof.completedAtMs! <= DateTime.now().toUtc().millisecondsSinceEpoch) {
              // Keep live evidence with this Connect, alongside the readiness pass.
              _firstProviderQaReadiness = proof;
            }
            _firstProviderQaProofClosed = true;
          } else if (proof?.hasCompletedStagePasses == true && selection.available && proof!.leaseId == leaseId) {
            final issuedAt = DateTime.parse(qa.permit.payload['issued_at']! as String).millisecondsSinceEpoch;
            if (proof.startedAtMs < issuedAt || proof.completedAtMs! >= qa.permit.expiresAt.millisecondsSinceEpoch) {
              _firstProviderQaProofClosed = true;
            } else {
              _firstProviderQaReadiness ??= proof;
            }
          }
        }
      } on Object {
        if (identical(_activeFirstProviderQa?.permit, qa.permit)) _firstProviderQaProofClosed = true;
      }
    }
    if (!identical(_activeFirstProviderQa?.permit, qa.permit)) return null;
    final readiness = _firstProviderQaReadiness;
    final proof = _firstProviderQaProofClosed ? null : readiness;
    return Map.unmodifiable({
      ...?_firstProviderQaControlDiagnostic,
      if (_firstProviderQaProofClosed && readiness?.status == 'failure' && current())
        ..._firstProviderQaProbeFailure(readiness!),
      'permit_id': qa.permit.permitId, 'service_id': qa.permit.serviceId, 'candidate_ref': qa.permit.payload['candidate_ref'],
      'lease_id': leaseId, 'runtime_scope_sha256': qa.permit.grant.runtimeScopeSha256,
      'profile_digest': qa.profileDigest, 'generation': qa.generation, 'profile_revision': qa.profileRevision,
      'request_id': qa.requestId,
      for (final field in const ['catalog_sha256', 'provider_policy_sha256', 'client_release', 'core_version',
        'core_module_sha256', 'route_mode']) field: qa.permit.payload[field],
      'expires_at': qa.permit.payload['expires_at'], 'native_stages': proof == null ? 'NOT_VERIFIED' : 'PASS',
      'feature_request': 'NOT_VERIFIED', 'proof_current': proof != null,
      'fallback_guard_closed': _firstProviderQaNativeGuardClosed,
      if (proof != null) ...{'probe_id': proof.probeId, 'started_at_ms': proof.startedAtMs,
        'completed_at_ms': proof.completedAtMs,
        'stages': [for (final stage in proof.stages) {'stage': stage.stage, 'result': stage.result,
          'observed_at_ms': stage.observedAtMs, 'duration_ms': stage.durationMs}]},
    });
  }

  Map<String, Object> _firstProviderQaProbeFailure(RuntimeSmartAccessReadiness proof) => {
    'qa_probe_status': proof.status,
    'qa_probe_stages': proof.stages.isEmpty ? 'none' : proof.stages.map((stage) =>
        '${stage.stage}:${stage.result}${stage.reason == null ? '' : ':${stage.reason}'}'
        '${_appContext.hostPlatform == HostPlatform.windows ? ':${stage.durationMs}ms' : ''}').join(','),
  };

  void _applyNativeSmartAccessRestrictions(Iterable<NativeSmartAccessRestriction> restrictions) {
    final binding = _connectionCoordinator.activeSmartAccessLeases;
    if (binding == null) return;
    for (final restriction in restrictions) {
      if (restriction.catalogWithdrawn && (restriction.profileDigest == binding.profileDigest ||
          restriction.affectsCatalog(binding.catalogSha256))) {
        _connectionCoordinator.receiveCatalogRevocation(binding, withdrawCatalog: true);
      }
      if (restriction.profileDigest == binding.profileDigest && restriction.policyAction != 'none') {
        _connectionCoordinator.receiveSmartAccessPolicyRevocation(binding, restriction.policyAction == 'terminate'
            ? SmartAccessLeaseRevocation.terminate : SmartAccessLeaseRevocation.drain);
      }
      if (restriction.profileDigest == binding.profileDigest && restriction.scopeActions.isNotEmpty) {
        _connectionCoordinator.receiveSmartAccessRevocations(binding, {
          for (final lease in binding.leases)
            if (restriction.scopeActions.containsKey(lease.lease['runtime_scope_sha256']))
              lease.leaseId: restriction.scopeActions[lease.lease['runtime_scope_sha256']] == 'terminate'
                ? SmartAccessLeaseRevocation.terminate : SmartAccessLeaseRevocation.drain,
        });
      }
      // Unknown crash state blocks reuse/renewal in the store; it is not a
      // signed kill and does not terminate a currently healthy connection.
    }
  }

  Future<List<NativeSmartAccessRestriction>> _recoverNativeSmartAccessRestrictions(RuntimeSnapshot native,
      {required bool forStage, required bool Function() current,
      bool replaceProtected = false,
      TransportRuntimeControl? transportControl,
      required Future<T> Function<T>(Future<T> operation) waitFor}) async {
    final engine = _runtimeEngine;
    final generation = _connectionCoordinator.operationGeneration;
    if (engine is! RuntimeSmartAccessBackgroundControl || native.smartAccessRuntimeControlVersion != 1) {
      throw const RoutingCatalogFailure('smart_access_native_recovery_unsupported');
    }
    final backgroundEngine = engine as RuntimeSmartAccessBackgroundControl;
    // One reread covers a concurrent final receipt. Stop is asynchronous on
    // Android, so its worker must settle within this same action budget.
    var attempt = 0;
    var stopRequested = false;
    var retriedBusy = false;
    Future<T> readOrAcknowledge<T>(Future<T> Function() operation, String failure) async {
      try {
        return await waitFor(operation());
      } on PlatformException catch (error) {
        if (!replaceProtected || _appContext.hostPlatform != HostPlatform.windows || retriedBusy ||
            error.code != failure || error.details != 'runtime_busy') rethrow;
        // The dispatcher rejected the command before Core received it.
        // Share one retry within this action. Never replay the replacement.
        retriedBusy = true;
        await waitFor(Future<void>.delayed(const Duration(milliseconds: 100)));
        if (!current()) throw const ConnectionOperationSuperseded();
        return waitFor(operation());
      }
    }
    while (attempt < 2) {
      if (!current()) throw const ConnectionOperationSuperseded();
      final encoded = await readOrAcknowledge(backgroundEngine.readSmartAccessRestrictions,
          'smart_access_restriction_read_unconfirmed');
      if (!current()) throw const ConnectionOperationSuperseded();
      final activeDigest = native.phase == RuntimePhase.running ? native.effectiveProfileDigest : null;
      final currentLeaseIds = activeDigest == null ? <String>{} :
        (await readOrAcknowledge(() => backgroundEngine.readSmartAccessLeases(activeDigest),
            'smart_access_lease_read_unconfirmed')).leaseIds;
      if (!current()) throw const ConnectionOperationSuperseded();
      final retained = await waitFor(_smartAccessRuntimeStore.retainNativeJournal(encoded, isCurrent: current,
        activeProfileDigest: activeDigest, currentLeaseIds: currentLeaseIds));
      if (!current()) throw const ConnectionOperationSuperseded();
      if (!forStage) {
        for (final stored in retained.bindings) {
          if (stored.binding.profileDigest == activeDigest && !_connectionCoordinator.retainNativeSmartAccessLeases(stored,
              generation: generation, currentLeaseIds: currentLeaseIds,
              transportControl: transportControl)) throw const ConnectionOperationSuperseded();
        }
      }
      _applyNativeSmartAccessRestrictions(retained.restrictions);
      // Protected replacement owns the running tunnel until native reload.
      // Core keeps its live journal entry on ACK. A second or stale worker
      // must still settle before staging, as must any worker after Stop.
      final replacingOwner = replaceProtected && !native.connectionPending &&
          activeDigest != null && activeDigest == _runtimeSnapshot?.effectiveProfileDigest &&
          retained.liveProfiles.length == 1 && retained.liveProfiles.contains(activeDigest);
      if (forStage && retained.liveProfiles.isNotEmpty && !replacingOwner) {
        if (_appContext.hostPlatform != HostPlatform.android ||
            native.phase == RuntimePhase.running || native.connectionPending || native.protectionRetained == true) {
          throw const RoutingCatalogFailure('smart_access_recovery_requires_stopped_runtime');
        }
        if (!stopRequested) {
          native = await waitFor(engine.disconnect());
          stopRequested = true;
          if (!current()) throw const ConnectionOperationSuperseded();
          if (native.phase == RuntimePhase.running || native.connectionPending || native.protectionRetained == true) {
            throw const RoutingCatalogFailure('smart_access_recovery_requires_stopped_runtime');
          }
        }
        await waitFor(Future<void>.delayed(const Duration(milliseconds: 100)));
        continue;
      }
      final acknowledged = await readOrAcknowledge(
          () => backgroundEngine.acknowledgeSmartAccessRestrictions(retained.snapshotSha256),
          'smart_access_restriction_ack_unconfirmed');
      if (!current()) throw const ConnectionOperationSuperseded();
      if (acknowledged) return retained.restrictions;
      attempt++;
    }
    throw const RoutingCatalogFailure('smart_access_recovery_changed');
  }

  Future<AndroidVpnCatalogCheck?> _checkInterruptedAndroidCatalog(CatalogDomainPolicy policy, String digest,
      int generation, bool Function() current, Duration budget) async {
    final service = _bootstrapper;
    if (service is! AppFirstRoutingCatalogService || service is! AppFirstSmartAccessService ||
        !current() || budget <= Duration.zero) return null;
    final elapsed = Stopwatch()..start();
    final finished = Completer<void>();
    final cancelled = Future.any([finished.future, _connectionCoordinator.whenOperationChanges(generation)]);
    try {
      final fresh = await (service as AppFirstRoutingCatalogService).fetchRoutingCatalog(
        hostPlatform: HostPlatform.android, cancelled: cancelled).timeout(budget);
      if (!current() || fresh == null || fresh.usingCache || fresh.catalog.payloadSha256 != policy.payloadSha256 ||
          elapsed.elapsed >= budget) return null;
      final remaining = budget - elapsed.elapsed;
      final control = await (service as AppFirstSmartAccessService).fetchSmartAccessControl(
        hostPlatform: HostPlatform.android, profileDigest: digest, operationIsCurrent: current,
        remainingBudget: remaining, cancelled: cancelled).timeout(remaining);
      if (!current() || control.profileDigest != digest || !DateTime.now().toUtc().isBefore(control.expiresAt)) return null;
      if (control.reason == 'catalog_disabled') {
        await (service as AppFirstRoutingCatalogService).discardRoutingCatalog().timeout(budget - elapsed.elapsed);
      }
      if (control.action != 'none' || control.reason != 'current') return null;
      return (fresh: fresh, control: control);
    } on BootstrapFailure catch (error) {
      if (error.sessionRejected || error.statusCode == HttpStatus.unauthorized || error.statusCode == HttpStatus.forbidden) rethrow;
      return null;
    } on RoutingCatalogFailure catch (error) {
      if (const {'catalog_session_changed', 'catalog_fetch_superseded', 'smart_access_fetch_superseded'}.contains(error.code)) {
        throw const ConnectionOperationSuperseded();
      }
      return null;
    } on ConnectionOperationSuperseded {
      rethrow;
    } on Object {
      return null;
    } finally {
      finished.complete();
    }
  }

  Future<RuntimeSnapshot> _stageManagedProfileWithLeaseBinding(ManagedProfilePayload payload, {bool replaceProtected = false}) async {
    final generation = _connectionCoordinator.operationGeneration;
    final profileRevision = _managedProfileRevision;
    final elapsed = Stopwatch()..start();
    bool current() => !_disposed && _connectionCoordinator.ownsOperation(generation) &&
        elapsed.elapsed < _actionTimeout;
    final grants = _preparedSmartAccessGrants[payload] ?? const <VerifiedSmartAccessLease>[];
    final qa = _activeFirstProviderQa;
    if (qa != null && (qa.generation != generation || qa.profileRevision != _managedProfileRevision ||
        payload.materialCandidate?.candidateRef != qa.transportCandidateRef || grants.length != 1 ||
        !identical(grants.single, qa.permit.grant) || !DateTime.now().toUtc().isBefore(qa.permit.expiresAt))) {
      throw const RoutingCatalogFailure('smart_access_qa_scope_changed');
    }
    var catalog = _preparedCatalogPolicies[payload];
    if (catalog != null && _connectionCoordinator.isCatalogRevoked(catalog.payloadSha256, DateTime.now().toUtc())) {
      throw const RoutingCatalogFailure('catalog_stage_revoked');
    }
    var identity = catalog == null ? null : await catalogRuntimeIdentity(catalog,
      localDpiServiceIds: localDpiServiceIdsForPayload(payload));
    if (!current()) throw const ConnectionOperationSuperseded();
    if (catalog != null && identity != null && _connectionCoordinator.isCatalogServiceRevoked(
        catalog.payloadSha256, identity.services.keys, DateTime.now().toUtc())) {
      throw const RoutingCatalogFailure('catalog_service_stage_revoked');
    }
    final engine = _runtimeEngine;
    Future<RuntimeSnapshot> stage(ManagedProfilePayload profile, {
      Future<String> Function(String, RuntimeSnapshot)? persistRestrictions,
    }) {
      if (replaceProtected) {
        return (engine as RuntimeProtectedHandoff).replaceManagedProfile(profile,
          operationIsCurrent: current, persistRestrictions: persistRestrictions);
      }
      return persistRestrictions == null ? engine.stageManagedProfile(profile)
          : (engine as RuntimeSmartAccessControl).stageSmartAccessProfile(profile,
              operationIsCurrent: current, persistRestrictions: persistRestrictions);
    }
    RuntimeSnapshot staged;
    if (grants.isNotEmpty || catalog != null) {
      if (engine is! RuntimeSmartAccessControl) throw const RoutingCatalogFailure('smart_access_stage_unsupported');
      var reconciledNativeRestrictions = false;
      var retained = const <NativeSmartAccessRestriction>[];
      var retryVpnOnly = false;
      bool recoveryCurrent() => current() && profileRevision == _managedProfileRevision &&
          !_accessDenialPending && !_cachedProfileFallbackGate.authorizationDenied;
      Future<String> persistRestrictions(String identityInput, RuntimeSnapshot native) async {
          if (qa != null && (native.coreModuleSha256 != qa.permit.payload['core_module_sha256'] ||
              native.coreVersion != qa.permit.payload['core_version'])) {
            throw const RoutingCatalogFailure('smart_access_qa_core_changed');
          }
          if (!retryVpnOnly) {
            retained = await _recoverNativeSmartAccessRestrictions(native, forStage: true, current: current,
              replaceProtected: replaceProtected,
              waitFor: <T>(Future<T> operation) => operation.timeout(_actionTimeout - elapsed.elapsed));
          }
          if (!current()) throw const ConnectionOperationSuperseded();
          reconciledNativeRestrictions = true;
          final digest = await smartAccessProfileSha256(identityInput);
          AndroidVpnCatalogCheck? check;
          if (retryVpnOnly) {
            final ownsRuntime = replaceProtected
                ? native.phase == RuntimePhase.running && native.effectiveProfileDigest != null &&
                    native.effectiveProfileDigest == _runtimeSnapshot?.effectiveProfileDigest
                : native.phase != RuntimePhase.running && native.protectionRetained != true;
            if (!recoveryCurrent() || !ownsRuntime || native.connectionPending) throw const ConnectionOperationSuperseded();
            final policy = catalog!;
            check = await _checkInterruptedAndroidCatalog(policy, digest, generation, recoveryCurrent,
              (_actionTimeout - elapsed.elapsed) ~/ 2);
            // During a protected handoff the old worker can receive a new
            // restriction while the signed recheck is in flight.
            if (replaceProtected && check != null) {
              await _recoverNativeSmartAccessRestrictions(native, forStage: true, current: recoveryCurrent,
                replaceProtected: true,
                waitFor: <T>(Future<T> operation) => operation.timeout(_actionTimeout - elapsed.elapsed));
            }
            if (!recoveryCurrent()) throw const ConnectionOperationSuperseded();
            final now = DateTime.now().toUtc();
            if (check == null || _connectionCoordinator.isCatalogRevoked(policy.payloadSha256, now) ||
                _connectionCoordinator.isCatalogServiceRevoked(policy.payloadSha256, identity!.services.keys, now)) {
              throw const RoutingCatalogFailure('smart_access_native_recovery_required');
            }
          }
          await _smartAccessRuntimeStore.prepareStage(
            SmartAccessRuntimeLeases(digest, grants.map(SmartAccessLeaseIdentity.fromGrant),
              catalogIssuedAt: catalog?.issuedAt, catalogExpiresAt: catalog?.expiresAt,
              catalogSha256: catalog?.payloadSha256, catalogIdentity: identity),
            activeDigest: native.effectiveProfileDigest, stagedDigest: native.stagedProfileDigest,
            androidVpnCheck: check, isCurrent: retryVpnOnly ? recoveryCurrent : current);
          if (check != null && (!recoveryCurrent() || !DateTime.now().toUtc().isBefore(check.control.expiresAt))) {
            throw const ConnectionOperationSuperseded();
          }
          return digest;
      }
      try {
        staged = await stage(payload, persistRestrictions: persistRestrictions);
      } on RoutingCatalogFailure catch (error) {
        final canRecover = payload.routeMode == RouteMode.fullTunnel ||
            (payload.routeMode == RouteMode.allExceptRu && reconciledNativeRestrictions);
        if (error.code != 'smart_access_native_recovery_required' ||
            _appContext.hostPlatform != HostPlatform.android || !canRecover ||
            grants.isNotEmpty || qa != null || _accessDenialPending ||
            _cachedProfileFallbackGate.authorizationDenied || !current()) rethrow;
        // A killed worker can leave an acknowledged pending receipt through an
        // APK update. Only revalidate ordinary VPN windows, never Direct, local
        // DPI or a gateway. Every deny rule stays in its original position.
        final config = jsonDecode(payload.configPayload) as Map<String, dynamic>;
        (config['_meta'] as Map?)?.remove('local_dpi');
        ManagedProfilePayload restrictTo(Set<String> vpnServices) {
          for (final key in ['route', 'dns']) {
            final section = config[key] as Map<String, dynamic>;
            final rules = (section['rules'] as List).cast<Map>();
            section['rules'] = rules.where((rule) {
              if (!rule.containsKey('pokrov_catalog_window')) return true;
              final window = rule['pokrov_catalog_window'] as Map;
              return !window.containsKey('lease_id') && vpnServices.contains(window['service_id']);
            }).toList();
          }
          return payload.copyWith(configPayload: jsonEncode(config));
        }
        final policy = catalog;
        final affected = retained.where((record) => record.affectsCatalog(policy?.payloadSha256));
        final pending = affected.where((record) => record.recoveryRequired).length;
        RuntimeSnapshot? recovered;
        if (policy != null && policy.vpnAvailable && policy.smartAccessProfile == null &&
            reconciledNativeRestrictions && recoveryCurrent() && pending > 0 &&
            affected.every((record) => record.interruptedCatalog(policy.payloadSha256))) {
          final vpnServices = {for (final rule in policy.rules)
            if (rule.action == CatalogRouteAction.vpn && rule.gatewayLeases.isEmpty) rule.serviceId};
          if (vpnServices.isNotEmpty) {
            identity = await catalogRuntimeIdentity(policy, retainedServices: vpnServices);
            retryVpnOnly = true;
            try {
              recovered = await stage(restrictTo(vpnServices), persistRestrictions: persistRestrictions);
            } on RoutingCatalogFailure catch (failure) {
              if (failure.code != 'smart_access_native_recovery_required') rethrow;
            }
          }
        }
        if (!recoveryCurrent()) throw const ConnectionOperationSuperseded();
        if (pending > 0) {
          final title = recovered == null ? 'Часть сервисов недоступна' : 'Правила VPN подтверждены';
          final detail = 'Прерванных проверок при перезапуске — $pending.'
              '${recovered == null ? ' Подключись ещё раз.' : ''}';
          final previous = _clientExperience.protectionEvents.take(6).where((event) => event.kind == 'catalog_recovery').firstOrNull;
          if (previous?.title != title || previous?.detail != detail) {
            _recordProtectionEvent(kind: 'catalog_recovery', title: title, detail: detail,
              tone: recovered == null ? PokrovProtectionEventTone.warning : PokrovProtectionEventTone.neutral);
          }
        }
        if (recovered != null) {
          staged = recovered;
        } else {
          if (replaceProtected && payload.routeMode == RouteMode.allExceptRu) rethrow;
          staged = await stage(restrictTo(const {}));
          catalog = null;
          identity = null;
          _preparedCatalogPolicies[payload] = null;
        }
      }
    } else {
      staged = await stage(payload);
    }
    if (current()) {
      if (qa != null) {
        if (staged.stagedProfileDigest == null || staged.coreModuleSha256 != qa.permit.payload['core_module_sha256'] ||
            qa.profileRevision != _managedProfileRevision || !DateTime.now().toUtc().isBefore(qa.permit.expiresAt)) {
          throw const RoutingCatalogFailure('smart_access_qa_stage_changed');
        }
        _activeFirstProviderQa = (permit: qa.permit, generation: qa.generation, profileRevision: qa.profileRevision,
          transportCandidateRef: qa.transportCandidateRef, profileDigest: staged.stagedProfileDigest, requestId: qa.requestId);
      }
      _connectionCoordinator.acknowledgeSmartAccessStage(staged,
        grants, generation: generation, catalogIssuedAt: catalog?.issuedAt, catalogExpiresAt: catalog?.expiresAt,
        catalogSha256: catalog?.payloadSha256, catalogIdentity: identity);
    }
    return staged;
  }

  /// Runs on existing foreground/account refresh paths. No remote reachability
  /// or revocation is inferred from a failed request; Core retains lease bounds.
  Future<void> _refreshSmartAccessLeases() async {
    final service = _bootstrapper;
    final engine = _runtimeEngine;
    final snapshot = _runtimeSnapshot;
    final digest = snapshot?.effectiveProfileDigest;
    final qa = _activeFirstProviderQa;
    // A foreground/account refresh can finish while this exact QA Start still
    // owns a staged profile. Its missing effective digest is not a scope change.
    if (qa != null && digest == null && _runtimeBusy &&
        _pendingFirstProviderQaAdmissionId == qa.permit.permitId &&
        _connectionCoordinator.ownsOperation(qa.generation) &&
        !_accessDenialPending && !_cachedProfileFallbackGate.authorizationDenied) return;
    if (qa != null && digest != null && digest == qa.profileDigest && snapshot?.phase == RuntimePhase.running &&
        _connectionCoordinator.ownsOperation(qa.generation)) {
      await _refreshFirstProviderQa(qa, digest);
      return;
    }
    if (qa != null && (digest != qa.profileDigest || !_connectionCoordinator.ownsOperation(qa.generation))) {
      if (_firstProviderQaControlDiagnostic != null && _startedFirstProviderQaAdmissionId == qa.permit.permitId &&
          !const {'failed', 'terminated', 'confirmed', 'skipped'}.contains(_firstProviderQaControlDiagnostic?['control_delivery'])) {
        _firstProviderQaControlDiagnostic = const {'control_delivery': 'skipped', 'control_reason': 'scope_changed'};
      }
      _activeFirstProviderQa = null;
    }
    if (_disposed || _runtimeBusy || _smartAccessRefreshInFlight ||
        engine is! RuntimeSmartAccessControl || snapshot?.phase != RuntimePhase.running ||
        (snapshot?.smartAccessLeaseVersion != 1 && !const {1, 2, 3, 4}.contains(snapshot?.routingCatalogControlVersion)) || digest == null ||
        !const {HostPlatform.android, HostPlatform.windows}.contains(_appContext.hostPlatform)) return;
    final controlEngine = engine as RuntimeSmartAccessControl;
    _smartAccessRefreshInFlight = true;
    final generation = _connectionCoordinator.operationGeneration;
    final elapsed = Stopwatch()..start();
    bool current() => !_disposed && !_runtimeBusy &&
        _connectionCoordinator.ownsOperation(generation) &&
        _runtimeSnapshot?.phase == RuntimePhase.running && _runtimeSnapshot?.effectiveProfileDigest == digest &&
        elapsed.elapsed < _actionTimeout;
    Duration remaining() {
      if (!current()) throw const ConnectionOperationSuperseded();
      return _actionTimeout - elapsed.elapsed;
    }
    try {
      if (!(_connectionCoordinator.activeSmartAccessLeases?.hasRestrictionMetadata ?? false)) {
        StoredSmartAccessRuntime? stored;
        try {
          final halfBudget = Duration(microseconds: remaining().inMicroseconds ~/ 2);
          final storageWait = halfBudget < const Duration(seconds: 2) ? halfBudget : const Duration(seconds: 2);
          stored = await _smartAccessRuntimeStore.read(digest).timeout(storageWait);
        } on Object {
          // Preserve corrupt/unavailable storage. It cannot prevent checking a
          // fresh signed whole-profile restriction against the native digest.
        }
        if (!current()) return;
        _connectionCoordinator.restoreSmartAccessLeases(
          stored?.binding ?? SmartAccessRuntimeLeases(digest, const []), stored?.decisions ?? const {},
          generation: generation, catalogRevoked: stored?.catalogRevoked ?? false,
          catalogWithdrawn: stored?.catalogWithdrawn ?? false,
          catalogServiceRevocations: stored?.catalogServiceRevocations ?? const {});
      }
      var nativeRecoveryReady = false;
      var nativeAuthorityAllowed = false;
      try {
        final halfBudget = Duration(microseconds: remaining().inMicroseconds ~/ 2);
        final recoveryBudget = halfBudget < const Duration(seconds: 2) ? halfBudget : const Duration(seconds: 2);
        final recoveryElapsed = Stopwatch()..start();
        bool recoveryCurrent() => current() && recoveryElapsed.elapsed < recoveryBudget;
        Duration recoveryRemaining() {
          if (!recoveryCurrent()) throw const ConnectionOperationSuperseded();
          return recoveryBudget - recoveryElapsed.elapsed;
        }
        final retained = await _smartAccessRuntimeStore.readNativeRestrictions().timeout(recoveryRemaining());
        if (!recoveryCurrent()) throw const ConnectionOperationSuperseded();
        _applyNativeSmartAccessRestrictions(retained);
        final recovered = await _recoverNativeSmartAccessRestrictions(snapshot!, forStage: false,
          current: recoveryCurrent, waitFor: <T>(Future<T> operation) => operation.timeout(recoveryRemaining()));
        nativeRecoveryReady = true;
        final recoveredBinding = _connectionCoordinator.activeSmartAccessLeases;
        nativeAuthorityAllowed = recoveredBinding != null && !recovered.any((record) =>
          (record.blocksProfile && record.profileDigest == recoveredBinding.profileDigest) ||
          record.affectsCatalog(recoveredBinding.catalogSha256));
      } on Object {
        // No native ACK or new authority after failed recovery. Independently
        // signed foreground restrictions can still tighten the live runtime.
      }
      final binding = _connectionCoordinator.activeSmartAccessLeases;
      if (binding == null || (binding.hasRestrictionMetadata && !binding.hasLiveAuthority(DateTime.now().toUtc()))) return;
      // Retry persistence too: Core acknowledgement does not prove that a
      // previous secure-store write succeeded. Keep delivery independent of it.
      try {
        await _retainAndDeliverSmartAccessRevocations(controlEngine, binding,
          _connectionCoordinator.receivedSmartAccessRevocations(binding), current, remaining);
      } on Object {
        // A storage failure does not prevent fetching stricter signed control.
      }
      if (!current() || service is! AppFirstSmartAccessService) return;
      final smartService = service as AppFirstSmartAccessService;
      DateTime? renewalControlExpiresAt;
      VerifiedRoutingCatalog? renewalCatalog;
      var runtimeWorkerReady = false;
      try {
        final control = await smartService.fetchSmartAccessControl(
          hostPlatform: _appContext.hostPlatform, profileDigest: digest, operationIsCurrent: current,
          remainingBudget: remaining(), cancelled: _connectionCoordinator.whenOperationChanges(generation));
        if (!current() || control.profileDigest != digest ||
            !DateTime.now().toUtc().isBefore(control.expiresAt)) return;
        if (control.action == 'none') renewalControlExpiresAt = control.expiresAt;
        if (control.action != 'none') {
          if (const {'catalog_disabled', 'access_denied'}.contains(control.reason)) {
            _connectionCoordinator.receiveCatalogRevocation(binding,
              withdrawCatalog: control.reason == 'catalog_disabled');
          }
          if (control.reason == 'catalog_disabled' && service is AppFirstRoutingCatalogService) {
            try {
              final halfBudget = Duration(microseconds: remaining().inMicroseconds ~/ 2);
              final storageWait = halfBudget < const Duration(seconds: 2) ? halfBudget : const Duration(seconds: 2);
              await (service as AppFirstRoutingCatalogService).discardRoutingCatalog().timeout(storageWait);
            } on Object {
              // The store suspends reuse synchronously and preserves its floors.
              // Disk failure cannot prevent delivery to the current runtime.
            }
          }
          final decision = control.action == 'terminate'
              ? SmartAccessLeaseRevocation.terminate : SmartAccessLeaseRevocation.drain;
          _connectionCoordinator.receiveSmartAccessPolicyRevocation(binding, decision);
          await _retainAndDeliverSmartAccessRevocations(controlEngine, binding,
            {for (final lease in binding.leases)
              if (DateTime.now().toUtc().isBefore(lease.activeFlowsUntil)) lease.leaseId: decision},
            current, remaining);
          if (decision == SmartAccessLeaseRevocation.terminate) return;
        }
      } on Object {
        // Control failure is not a kill or an extension. Independently signed
        // provider replacements may still tighten authority within this budget.
      }
      if (current() && nativeRecoveryReady && renewalControlExpiresAt != null &&
          snapshot?.smartAccessRuntimeControlVersion == 1 && engine is RuntimeSmartAccessBackgroundControl &&
          service is AppFirstSmartAccessRuntimeControlService) {
        try {
          final config = await (service as AppFirstSmartAccessRuntimeControlService).requestSmartAccessRuntimeControl(
            catalogSha256: binding.catalogSha256,
            hostPlatform: _appContext.hostPlatform, profileDigest: digest, operationIsCurrent: current,
            remainingBudget: remaining(), cancelled: _connectionCoordinator.whenOperationChanges(generation));
          if (!current()) return;
          _connectionCoordinator.invalidateSmartAccessStagedReuse(digest);
          runtimeWorkerReady = await (engine as RuntimeSmartAccessBackgroundControl).configureSmartAccessRuntimeControl(
            profileDigest: digest, configJson: config).timeout(remaining());
        } on Object {
          // Uncertain delivery is never positive authority. Native expiry and
          // foreground signed restrictions remain effective without a worker.
        }
      }
      if (current() && binding.catalogIdentity != null && binding.catalogSha256 != null &&
          service is AppFirstRoutingCatalogService &&
          (service as AppFirstRoutingCatalogService).routingCatalogEnabled) {
        try {
          final replacement = await (service as AppFirstRoutingCatalogService).fetchRoutingCatalog(
            hostPlatform: _appContext.hostPlatform).timeout(remaining());
          if (!current()) return;
          if (replacement != null) {
            final replacementPolicy = RoutingCatalogPolicy.fromVerified(replacement.catalog);
            final revoked = await catalogRuntimeRevocations(binding.catalogIdentity!, binding.catalogSha256!,
              replacementPolicy, DateTime.now().toUtc()).timeout(remaining());
            if (!current() || !DateTime.now().toUtc().isBefore(replacement.catalog.expiresAt)) return;
            renewalCatalog = replacement.catalog;
            _connectionCoordinator.receiveCatalogServiceRevocations(binding, revoked);
            final services = {for (final service in replacementPolicy.services) service.id: service};
            final withdrawnCapabilities = <String, SmartAccessLeaseRevocation>{};
            for (final lease in binding.leases) {
              final service = services[lease.lease['service_id']];
              if (service != null && !service.providerCapabilityRefs.contains(lease.lease['capability_id'])) {
                withdrawnCapabilities[lease.leaseId] = SmartAccessLeaseRevocation.terminate;
              }
            }
            _connectionCoordinator.receiveSmartAccessRevocations(binding, withdrawnCapabilities);
            await _retainAndDeliverSmartAccessRevocations(controlEngine, binding,
              _connectionCoordinator.receivedSmartAccessRevocations(binding), current, remaining);
          }
        } on Object {
          // A failed or invalid replacement does not withdraw the current scope.
          // Retained original catalog/lease deadlines remain effective in Core.
        }
      }
      if (!current() || !smartService.smartAccessEnabled || binding.leases.isEmpty) return;
      final policy = await smartService.fetchSmartAccessProviders(
          hostPlatform: _appContext.hostPlatform, operationIsCurrent: current,
          remainingBudget: remaining(), cancelled: _connectionCoordinator.whenOperationChanges(generation));
      if (!current()) return;
      // Evaluate the whole response before retaining or issuing a mutation.
      final decisions = <String, SmartAccessLeaseRevocation>{};
      for (final grant in binding.leases) {
        if (!DateTime.now().toUtc().isBefore(grant.activeFlowsUntil)) continue;
        final verified = binding.verifiedGrants.where((value) => value.lease['lease_id'] == grant.leaseId).toList();
        final decision = await smartAccessLeaseRevocation(grant: grant, policy: policy, now: DateTime.now(),
          verifiedGrant: verified.length == 1 ? verified.single : null).timeout(remaining());
        if (!current()) return;
        if (decision != null) decisions[grant.lease['lease_id']! as String] = decision;
      }
      await _retainAndDeliverSmartAccessRevocations(controlEngine, binding, decisions, current, remaining);
      if (current() && nativeAuthorityAllowed && renewalCatalog != null && renewalControlExpiresAt != null &&
          engine is RuntimeSmartAccessRenewalControl && _runtimeSnapshot?.routingCatalogControlVersion == 4) {
        await _renewSmartAccessLeases(engine as RuntimeSmartAccessRenewalControl, smartService, renewalCatalog, policy,
          renewalControlExpiresAt, generation, current, remaining);
        if (current() && runtimeWorkerReady && engine is RuntimeSmartAccessBackgroundControl &&
            service is AppFirstSmartAccessRuntimeControlService) {
          await _enrollSmartAccessRenewal(engine as RuntimeSmartAccessBackgroundControl,
            service as AppFirstSmartAccessRuntimeControlService, renewalCatalog, policy,
            renewalControlExpiresAt, generation, current, remaining);
        }
      }
    } on Object {
      // No acknowledgement on timeout, missing lease, invalid policy or host
      // rejection. A later foreground refresh may retry the idempotent revoke.
    } finally {
      _smartAccessRefreshInFlight = false;
    }
  }

  Future<void> _refreshFirstProviderQa(
    ({VerifiedFirstProviderQaPermit permit, int generation, int profileRevision,
      String transportCandidateRef, String? profileDigest, String? requestId}) qa, String digest,
  ) async {
    final engine = _runtimeEngine;
    final service = _bootstrapper;
    final binding = _connectionCoordinator.activeSmartAccessLeases;
    void setDiagnostic(Map<String, Object?> value) {
      // Late delivery from an ended owner cannot repopulate a successor's summary.
      if (!_disposed && _firstProviderQaControlDiagnostic != null &&
          _startedFirstProviderQaAdmissionId == qa.permit.permitId &&
          _connectionCoordinator.ownsOperation(qa.generation)) {
        _firstProviderQaControlDiagnostic = Map.unmodifiable(value);
      }
    }
    if (_smartAccessRefreshInFlight) return;
    if (_disposed || _runtimeBusy || engine is! RuntimeSmartAccessControl ||
        service is! AppFirstRuntimeBootstrapper || binding == null || binding.profileDigest != digest ||
        qa.profileDigest != digest || binding.leases.length != 1 ||
        binding.leases.single.leaseId != qa.permit.grant.lease['lease_id']) {
      final blocked = _disposed ? 'disposed' : _runtimeBusy ? 'runtime_busy'
          : engine is! RuntimeSmartAccessControl || service is! AppFirstRuntimeBootstrapper ? 'control_unsupported'
          : binding == null ? 'binding_absent'
          : binding.profileDigest != digest || qa.profileDigest != digest ? 'profile_mismatch' : 'lease_mismatch';
      setDiagnostic({'control_delivery': 'skipped', 'control_reason': blocked});
      return;
    }
    _smartAccessRefreshInFlight = true;
    final elapsed = Stopwatch()..start();
    bool current() => !_disposed && identical(_activeFirstProviderQa?.permit, qa.permit) &&
        qa.requestId != null && engine is RuntimeConnectCancellation &&
        (engine as RuntimeConnectCancellation).activeConnectRequestId == qa.requestId &&
        _connectionCoordinator.ownsOperation(qa.generation) && _runtimeSnapshot?.phase == RuntimePhase.running &&
        _runtimeSnapshot?.effectiveProfileDigest == digest && elapsed.elapsed < _actionTimeout;
    Duration remaining() => _actionTimeout - elapsed.elapsed;
    int? nativeProbeRequestedAtMs;
    Future<void> closeMember() async {
      _firstProviderQaProofClosed = true;
      await _retainAndDeliverSmartAccessRevocations(engine as RuntimeSmartAccessControl, binding,
        {qa.permit.grant.lease['lease_id']! as String: SmartAccessLeaseRevocation.terminate}, current, remaining);
    }
    const controlCodes = {'smart_access_qa_control_invalid', 'smart_access_qa_runtime_invalid',
      'smart_access_control_binding_mismatch', 'smart_access_control_not_current',
      'smart_access_control_request_invalid', 'smart_access_verification_failed',
      'smart_access_trust_unconfigured', 'smart_access_envelope_invalid', 'smart_access_signature_invalid',
      'catalog_shape_invalid', 'catalog_time_invalid', 'catalog_nesting_invalid',
      'catalog_field_invalid', 'catalog_value_invalid',
      'invalid_runtime_control', 'invalid_smart_access_runtime_control',
      'bound_runtime_control_capability_required', 'smart_access_runtime_control_unsupported',
      'smart_access_profile_changed', 'smart_access_runtime_control_unconfirmed', 'service_unavailable', 'deadline_exceeded',
      'core_egress_probe_unavailable', 'core_egress_dns_failed', 'core_egress_connect_failed',
      'core_egress_tls_failed', 'core_egress_timeout', 'core_egress_probe_failed', 'core_smart_access_lease_expired'};
    try {
      if (!current()) {
        setDiagnostic(const {'control_delivery': 'skipped', 'control_reason': 'scope_changed'});
        return;
      }
      if (qa.profileRevision != _managedProfileRevision ||
          (_activeCandidateRef ?? _candidateRef) != qa.transportCandidateRef ||
          _runtimeSnapshot?.coreModuleSha256 != qa.permit.payload['core_module_sha256'] ||
          !DateTime.now().toUtc().isBefore(qa.permit.expiresAt)) {
        setDiagnostic(const {'control_delivery': 'terminated', 'control_reason': 'scope_changed'});
        await closeMember();
        return;
      }
      setDiagnostic(const {'control_delivery': 'fetching'});
      final control = await service.fetchFirstProviderQaControl(permit: qa.permit, profileDigest: digest,
        operationIsCurrent: current, remainingBudget: remaining(),
        cancelled: _connectionCoordinator.whenOperationChanges(qa.generation));
      if (!current()) {
        setDiagnostic(const {'control_delivery': 'failed', 'control_reason': 'scope_changed'});
        return;
      }
      if (control.control.action == 'terminate') {
        setDiagnostic(const {'control_delivery': 'terminated'});
        await closeMember();
      } else if (engine is RuntimeBoundSmartAccessControl) {
        final config = service.firstProviderQaRuntimeConfig(qa.permit, digest, control.runtimeCapability!);
        if (!current()) {
          setDiagnostic(const {'control_delivery': 'failed', 'control_reason': 'scope_changed'});
          return;
        }
        setDiagnostic(const {'control_delivery': 'configuring'});
        nativeProbeRequestedAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
        final configured = await (engine as RuntimeBoundSmartAccessControl).configureBoundSmartAccessRuntimeControl(
          requestId: qa.requestId!, profileDigest: digest, configJson: config).timeout(remaining());
        if (current() && configured) {
          _firstProviderQaControlConfirmed = true;
          setDiagnostic(const {'control_delivery': 'confirmed', 'control_native_accepted': true});
        } else {
          setDiagnostic({'control_delivery': 'failed', 'control_native_accepted': configured,
            'control_reason': current() ? 'native_unconfirmed' : 'scope_changed'});
        }
      } else {
        setDiagnostic(const {'control_delivery': 'skipped', 'control_reason': 'bound_control_unsupported'});
      }
    } on RoutingCatalogFailure catch (error) {
      setDiagnostic({'control_delivery': 'failed',
        'control_reason': controlCodes.contains(error.code) ? error.code : _connectionPlatformFailureCode(error) ?? 'unclassified'});
      if (current() && error.code == 'smart_access_qa_superseded') await closeMember();
      // Unknown delivery cannot extend a grant. Its native deadline remains active.
    } on BootstrapFailure catch (error) {
      setDiagnostic({'control_delivery': 'failed',
        'failure_operation': 'qa_control',
        if (KnownOperationalErrorCodes.contains(error.operationalErrorCode)) 'error_code': error.operationalErrorCode,
        ...OperationalAttributePolicy.prepareFailureAttributes(apiFailureKind: error.apiFailureKind,
          httpStatus: error.observedHttpStatus ?? error.statusCode, osErrorCode: error.osErrorCode)});
      if (current() && (error.statusCode == 401 || error.statusCode == 403)) await closeMember();
    } on Object catch (error) {
      final code = error is PlatformException ? error.code : null;
      final clientState = error is PlatformException && _appContext.hostPlatform == HostPlatform.windows &&
          code == 'smart_access_runtime_control_unconfirmed' ? error.details : null;
      final probeDiagnostic = <String, Object>{};
      if (nativeProbeRequestedAtMs != null && engine is RuntimeSmartAccessBackgroundControl &&
          const {'core_egress_probe_unavailable', 'core_egress_dns_failed', 'core_egress_connect_failed',
            'core_egress_tls_failed', 'core_egress_timeout', 'core_egress_probe_failed',
            'core_smart_access_lease_expired'}.contains(code)) {
        bool readbackCurrent() => current() && !_runtimeBusy &&
            _pendingFirstProviderQaAdmissionId == qa.permit.permitId &&
            identical(_connectionCoordinator.activeSmartAccessLeases, binding) &&
            qa.profileRevision == _managedProfileRevision &&
            (_activeCandidateRef ?? _candidateRef) == qa.transportCandidateRef &&
            _runtimeSnapshot?.coreModuleSha256 == qa.permit.payload['core_module_sha256'] &&
            _runtimeSnapshot?.isCleanlyHealthy == true && !_accessDenialPending &&
            !_cachedProfileFallbackGate.authorizationDenied && DateTime.now().toUtc().isBefore(qa.permit.expiresAt) &&
            !_connectionCoordinator.receivedCatalogRevocation(binding) &&
            _connectionCoordinator.receivedCatalogServiceRevocations(binding).isEmpty &&
            _connectionCoordinator.receivedSmartAccessRevocations(binding).isEmpty;
        if (readbackCurrent()) {
          try {
            final native = await (engine as RuntimeSmartAccessBackgroundControl)
                .readSmartAccessLeases(digest).timeout(remaining());
            final leaseId = binding.leases.single.leaseId;
            final selection = native.selections[qa.permit.serviceId];
            final proof = selection?.readiness;
            if (readbackCurrent() && native.profileDigest == digest && native.leaseIds.length == 1 &&
                native.leaseIds.contains(leaseId) && selection != null &&
                (selection.leaseId.isEmpty || selection.leaseId == leaseId) &&
                proof != null && proof.status == 'failure' && proof.leaseId == leaseId &&
                proof.startedAtMs >= nativeProbeRequestedAtMs &&
                proof.completedAtMs! <= DateTime.now().toUtc().millisecondsSinceEpoch) {
              probeDiagnostic.addAll(_firstProviderQaProbeFailure(proof));
            }
          } on Object {
            // Keep the original control failure if its local readback cannot settle.
          }
        }
      }
      setDiagnostic({'control_delivery': 'failed',
        'control_reason': controlCodes.contains(code) ? code
          : _connectionPlatformFailureCode(error) ?? (error is TimeoutException ? 'timeout' : 'unclassified'),
        if (const {'unavailable', 'server_untrusted', 'protocol_incompatible', 'service_bootstrap', 'service_ready'}.contains(clientState))
          'control_client_state': clientState,
        ...probeDiagnostic,
      });
      rethrow;
    } finally {
      _smartAccessRefreshInFlight = false;
    }
  }

  Future<void> _enrollSmartAccessRenewal(RuntimeSmartAccessBackgroundControl engine,
      AppFirstSmartAccessRuntimeControlService service, VerifiedRoutingCatalog catalog,
      VerifiedSmartAccessProviderPolicy providers, DateTime controlExpiresAt, int generation,
      bool Function() current, Duration Function() remaining) async {
    final binding = _connectionCoordinator.activeSmartAccessLeases;
    if (binding == null) return;
    if (_smartAccessRenewalEnrollmentGeneration != generation ||
        _smartAccessRenewalEnrollmentProfile != binding.profileDigest) {
      _smartAccessRenewalEnrollments.clear();
      _smartAccessRenewalEnrollmentGeneration = generation;
      _smartAccessRenewalEnrollmentProfile = binding.profileDigest;
    }
    final now = DateTime.now().toUtc();
    _smartAccessRenewalEnrollments.removeWhere((_, receipt) => !now.isBefore(receipt.expiresAt));
    bool authorityCurrent() {
      final now = DateTime.now().toUtc();
      final active = _connectionCoordinator.activeSmartAccessLeases;
      return current() && active != null && active.profileDigest == binding.profileDigest &&
          now.isBefore(controlExpiresAt) && !now.isBefore(catalog.issuedAt) && now.isBefore(catalog.expiresAt) &&
          !now.isBefore(providers.issuedAt) && now.isBefore(providers.expiresAt) &&
          !_connectionCoordinator.receivedCatalogRevocation(active);
    }
    if (!authorityCurrent()) return;
    final currentIds = (await engine.readSmartAccessLeases(binding.profileDigest).timeout(remaining())).leaseIds;
    if (!authorityCurrent()) return;
    for (final grant in binding.verifiedGrants) {
      final leaseId = grant.lease['lease_id']! as String;
      final scope = grant.runtimeScopeSha256;
      final receipt = _smartAccessRenewalEnrollments[scope];
      if (!currentIds.contains(leaseId) || !grant.admitsNewFlows(DateTime.now().toUtc()) ||
          grant.lease['catalog_sha256'] != catalog.payloadSha256 ||
          (receipt?.leaseId == leaseId && DateTime.now().toUtc().isBefore(receipt!.expiresAt))) continue;
      bool enrollmentCurrent() {
        final active = _connectionCoordinator.activeSmartAccessLeases;
        return authorityCurrent() && active != null && grant.admitsNewFlows(DateTime.now().toUtc()) &&
            active.verifiedGrants.contains(grant) &&
            !_connectionCoordinator.receivedCatalogServiceRevocations(active).contains(grant.lease['service_id']) &&
            !_connectionCoordinator.receivedSmartAccessRevocations(active).containsKey(leaseId);
      }
      if (!enrollmentCurrent()) continue;
      // One mint per foreground refresh. Only public receipt metadata is kept;
      // the capability remains local to this call and the live native worker.
      final config = await service.requestSmartAccessRuntimeRenewal(hostPlatform: _appContext.hostPlatform,
        profileDigest: binding.profileDigest, grant: grant, catalog: catalog, operationIsCurrent: enrollmentCurrent,
        remainingBudget: remaining(), cancelled: _connectionCoordinator.whenOperationChanges(generation));
      if (!enrollmentCurrent()) return;
      final expires = DateTime.parse((jsonDecode(config) as Map<String, dynamic>)['expires_at'] as String);
      _connectionCoordinator.invalidateSmartAccessStagedReuse(binding.profileDigest);
      final configured = await engine.configureSmartAccessRenewal(
        profileDigest: binding.profileDigest, configJson: config).timeout(remaining());
      if (configured && enrollmentCurrent() && DateTime.now().toUtc().isBefore(expires)) {
        _smartAccessRenewalEnrollments[scope] = (leaseId: leaseId, expiresAt: expires);
      }
      return;
    }
  }

  Future<void> _renewSmartAccessLeases(RuntimeSmartAccessRenewalControl engine,
      AppFirstSmartAccessService service, VerifiedRoutingCatalog catalog,
      VerifiedSmartAccessProviderPolicy providers, DateTime controlExpiresAt, int generation,
      bool Function() current, Duration Function() remaining) async {
    final initial = _connectionCoordinator.activeSmartAccessLeases;
    if (initial == null || engine is! RuntimeSmartAccessBackgroundControl) return;
    bool authorityCurrent() {
      final now = DateTime.now().toUtc();
      return current() && service.smartAccessEnabled && now.isBefore(controlExpiresAt) &&
          !now.isBefore(catalog.issuedAt) && now.isBefore(catalog.expiresAt) &&
          !now.isBefore(providers.issuedAt) && now.isBefore(providers.expiresAt);
    }
    final currentLeaseIds = (await (engine as RuntimeSmartAccessBackgroundControl)
        .readSmartAccessLeases(initial.profileDigest).timeout(remaining())).leaseIds;
    if (!authorityCurrent()) return;
    final attemptedServices = <Object?>{};
    for (final previous in initial.leases) {
      if (!authorityCurrent()) return;
      var pending = _connectionCoordinator.pendingSmartAccessRenewal(previous.leaseId);
      if (pending != null && (!pending.next.admitsNewFlows(DateTime.now().toUtc()) ||
          (!currentLeaseIds.contains(pending.previousLeaseId) && !currentLeaseIds.contains(pending.nextLeaseId)))) {
        _connectionCoordinator.discardSmartAccessRenewal(pending, generation: generation);
        pending = null;
      }
      if (!previous.hasRenewalScope || (!currentLeaseIds.contains(previous.leaseId) && pending == null)) continue;
      final binding = _connectionCoordinator.activeSmartAccessLeases;
      if (binding == null || binding.profileDigest != initial.profileDigest ||
          !binding.leases.any((grant) => grant.matches(previous)) ||
          _connectionCoordinator.receivedCatalogRevocation(binding) ||
          _connectionCoordinator.receivedCatalogServiceRevocations(binding).contains(previous.lease['service_id']) ||
          _connectionCoordinator.receivedSmartAccessRevocations(binding).containsKey(previous.lease['lease_id'])) continue;
      final previousId = previous.lease['lease_id']! as String;
      var renewal = pending;
      if (renewal == null && (binding.catalogExpiresAt == null ||
          !previous.newFlowsUntil.isBefore(binding.catalogExpiresAt!))) continue;
      // Use the grant's own admission lifetime, without inventing another TTL.
      // Pending native results retry the exact identity even before this point.
      final midpoint = previous.issuedAt.add(Duration(microseconds:
        previous.newFlowsUntil.difference(previous.issuedAt).inMicroseconds ~/ 2));
      if (renewal == null && DateTime.now().toUtc().isBefore(midpoint)) continue;
      if (!attemptedServices.add(previous.lease['service_id'])) continue;
      try {
        if (renewal == null) {
          final next = await service.requestSmartAccessLease(hostPlatform: _appContext.hostPlatform,
            catalog: catalog, providerPolicy: providers, capabilityId: previous.lease['capability_id']! as String,
            profileSha256: previous.lease['profile_sha256']! as String,
            origin: previous.lease['origin']! as String, family: previous.lease['family']! as String,
            feature: previous.lease['feature']! as String, operationIsCurrent: authorityCurrent,
            remainingBudget: remaining(), cancelled: _connectionCoordinator.whenOperationChanges(generation));
          if (!authorityCurrent()) return;
          renewal = _connectionCoordinator.prepareSmartAccessRenewal(binding, previousId, next,
            generation: generation, currentLeaseIds: currentLeaseIds);
        }
        final candidate = renewal;
        bool renewalCurrent() => authorityCurrent() &&
            _connectionCoordinator.smartAccessRenewalIsCurrent(candidate, generation: generation);
        if (!renewalCurrent()) continue;
        final stored = await _smartAccessRuntimeStore.retainRenewal(candidate, isCurrent: renewalCurrent).timeout(remaining());
        if (!renewalCurrent() ||
            !_connectionCoordinator.retainSmartAccessRenewal(candidate, stored, generation: generation)) continue;
        // Both identities are now visible to current-profile revocation delivery.
        // A lost reply leaves the candidate pending; no new grant is substituted.
        final lease = candidate.next.lease;
        final renewed = await engine.renewSmartAccessLease(profileDigest: initial.profileDigest,
          expectedLeaseId: candidate.previousLeaseId, nextLeaseId: candidate.nextLeaseId,
          issuedAt: lease['issued_at']! as String, newFlowsUntil: lease['new_flows_until']! as String,
          activeFlowsUntil: lease['active_flows_until']! as String).timeout(remaining());
        if (renewed && renewalCurrent()) {
          _connectionCoordinator.acknowledgeSmartAccessRenewal(candidate, generation: generation);
        }
      } on Object {
        // No immediate network retry on outage, rate limit, storage failure or
        // uncertain native result. Original native bounds/fallback remain active.
        return;
      }
    }
  }

  Future<void> _retainAndDeliverSmartAccessRevocations(RuntimeSmartAccessControl engine,
      SmartAccessRuntimeLeases binding, Map<String, SmartAccessLeaseRevocation> decisions,
      bool Function() current, Duration Function() remaining) async {
    if (!current()) return;
    _connectionCoordinator.receiveSmartAccessRevocations(binding, decisions);
    try {
      if (binding.hasRestrictionMetadata &&
          (decisions.isNotEmpty || _connectionCoordinator.receivedCatalogRevocation(binding) ||
           _connectionCoordinator.receivedCatalogServiceRevocations(binding).isNotEmpty)) {
        // Keep time for native delivery if secure storage stalls. The queued
        // write may still finish, but a timeout is not a durability claim.
        final persistenceBudget = Duration(microseconds: remaining().inMicroseconds ~/ 2);
        final storageWait = persistenceBudget < const Duration(seconds: 2)
            ? persistenceBudget : const Duration(seconds: 2);
        await _smartAccessRuntimeStore.retainDecisions(binding,
          _connectionCoordinator.receivedSmartAccessRevocations(binding),
          catalogRevoked: _connectionCoordinator.receivedCatalogRevocation(binding),
          catalogWithdrawn: _connectionCoordinator.receivedCatalogWithdrawal(binding),
          catalogServiceRevocations: _connectionCoordinator.receivedCatalogServiceRevocations(binding)).timeout(storageWait);
      }
    } finally {
      // Storage failure cannot prevent tightening the currently running Core.
      await _deliverSmartAccessRevocations(engine, binding, current, remaining);
    }
  }

  Future<void> _deliverSmartAccessRevocations(RuntimeSmartAccessControl engine,
      SmartAccessRuntimeLeases binding, bool Function() current, Duration Function() remaining) async {
    if (_connectionCoordinator.receivedCatalogRevocation(binding)) {
      if (!current()) return;
      if (!_connectionCoordinator.needsCatalogRevocation(binding)) return;
      if (engine is RuntimeCatalogControl && const {1, 2, 3, 4}.contains(_runtimeSnapshot?.routingCatalogControlVersion)) {
        try {
           final revoked = await (engine as RuntimeCatalogControl)
               .revokeRoutingCatalog(profileDigest: binding.profileDigest).timeout(remaining());
          if (!current()) return;
          if (revoked) {
            _connectionCoordinator.acknowledgeCatalogRevocation(binding);
            return;
          }
        } on Object {
          // Keep the whole-catalog decision pending; individual leases may still
          // accept their restrictions while this refresh has time remaining.
        }
      }
    }
    final policyDecision = _connectionCoordinator.pendingSmartAccessPolicyRevocation(binding);
    if (policyDecision != null && engine is RuntimeCatalogControl &&
        const {2, 3, 4}.contains(_runtimeSnapshot?.routingCatalogControlVersion)) {
      if (!current()) return;
      try {
         final revoked = await (engine as RuntimeCatalogControl).revokeSmartAccessPolicy(profileDigest: binding.profileDigest,
          terminateActive: policyDecision == SmartAccessLeaseRevocation.terminate).timeout(remaining());
        if (!current()) return;
        if (revoked) _connectionCoordinator.acknowledgeSmartAccessPolicyRevocation(binding, policyDecision);
      } on Object {
        // Keep the profile restriction pending. Known exact leases may still
        // receive it through the older command within this same action budget.
      }
    }
    if (engine is RuntimeCatalogControl && const {3, 4}.contains(_runtimeSnapshot?.routingCatalogControlVersion)) {
      for (final serviceId in _connectionCoordinator.pendingCatalogServiceRevocations(binding)) {
        if (!current()) return;
        try {
           final revoked = await (engine as RuntimeCatalogControl).revokeRoutingCatalogService(
            profileDigest: binding.profileDigest, serviceId: serviceId).timeout(remaining());
          if (!current()) return;
          if (revoked) _connectionCoordinator.acknowledgeCatalogServiceRevocation(binding, serviceId);
        } on Object {
          // Keep this service pending; independent services can still be withdrawn.
        }
      }
    }
    for (final entry in _connectionCoordinator.pendingSmartAccessRevocations(binding).entries) {
      if (!current()) return;
      if (!binding.leases.any((lease) => lease.leaseId == entry.key &&
          DateTime.now().toUtc().isBefore(lease.activeFlowsUntil))) continue;
      try {
        final revoked = await engine.revokeSmartAccessLease(
          profileDigest: binding.profileDigest, leaseId: entry.key,
          terminateActive: entry.value == SmartAccessLeaseRevocation.terminate).timeout(remaining());
        if (!current()) return;
        if (revoked) {
          _connectionCoordinator.acknowledgeSmartAccessRevocation(binding, entry.key, entry.value);
        }
      } on Object {
        // A rejected lease must not prevent another independent lease from
        // receiving its kill while this refresh still has budget.
      }
    }
  }
}
