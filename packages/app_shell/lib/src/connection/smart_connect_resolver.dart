part of '../../app_first_runtime_bootstrap.dart';

typedef SmartConnectCandidateProbe = Future<SmartConnectCandidateProbeResult> Function(
  TransportCandidate candidate, Future<void> cancelled, Duration timeout);

class SmartConnectCandidateProbeResult {
  const SmartConnectCandidateProbeResult.success(this.profile,
      {this.duration = Duration.zero, this.probeStage, this.udpAvailable}) : failureKind = '', http64kFailure = null, http64kObservation = null, probeError = null, preparation = null;
  const SmartConnectCandidateProbeResult.failure(this.failureKind,
      {this.duration = Duration.zero, this.probeStage, this.http64kFailure, this.http64kObservation, this.probeError, this.preparation}) : profile = null, udpAvailable = null;

  final ManagedProfilePayload? profile;
  final bool? udpAvailable;
  final String failureKind;
  final Duration duration;
  final String? probeStage;
  final String? http64kFailure;
  final Map<String, Object>? http64kObservation;
  final Map<String, Object>? probeError;
  final Map<String, Object>? preparation;
}

class SmartConnectSelectionExhausted implements Exception {
  const SmartConnectSelectionExhausted();
  @override
  String toString() => 'smart_connect_candidates_exhausted';
}

/// Ordinary catalog selection. A successful probe means an authenticated 204
/// was received through that exact candidate, never just an open TCP port.
class SmartConnectCandidateSelector {
  static String? _bridgeHost(TransportCandidate candidate) => switch (candidate.bridgeId) {
    'mini' || 'mini-xhttp' => 'cinema',
    'lampa' || 'rf2' || 'rf2-xhttp' || 'rf2-awg-de2' || 'ru_spb' || 'ru_spb-xhttp' => 'lampa',
    'runode' => 'runode',
    _ => null,
  };

  static bool _directVPN(TransportCandidate candidate) =>
      candidate.bridgeId == null && candidate.warpMode == null && !candidate.usesWhitelistTransport;

  static TransportCandidate? _independentIngress(
      TransportCandidate selected, Iterable<TransportCandidate> candidates) {
    final selectedHost = _bridgeHost(selected);
    if (selectedHost == null) return null;
    final bridges = candidates.where((candidate) {
      final host = _bridgeHost(candidate);
      return host != null && host != selectedHost &&
          candidate.bridgeId != 'rf2-awg-de2' && candidate.warpMode == null;
    });
    final direct = candidates.where(_directVPN);
    bool anotherExit(TransportCandidate candidate) => candidate.nodeCode != selected.nodeCode;
    return bridges.where(anotherExit).firstOrNull ?? bridges.firstOrNull ??
        direct.where(anotherExit).firstOrNull ?? direct.firstOrNull;
  }

  static bool _familySiblings(TransportCandidate a, TransportCandidate b) =>
      a.warpMode == null && b.warpMode == null &&
      (a.deliveryEndpointId != null || b.deliveryEndpointId != null) &&
      a.bridgeId == b.bridgeId &&
      a.nodeCode == b.nodeCode && a.profileRef == b.profileRef &&
      a.family != b.family;

  static List<TransportCandidate> cacheAlternatives(
      TransportCandidate selected, Iterable<TransportCandidate> candidates,
      {required bool countryOnly, required TransportCandidateCatalog catalog}) {
    final ordered = candidates.where((candidate) =>
        candidate.warpMode == null &&
        candidate.candidateRef != selected.candidateRef &&
        (!countryOnly || candidate.nodeCountryCode(catalog.candidates) ==
            selected.nodeCountryCode(catalog.candidates))).toList()
      ..sort((a, b) => a.priority.compareTo(b.priority));
    final alternatives = <TransportCandidate>[];
    final variants = {(selected.protocol, selected.transport, selected.protection, selected.bridgeId)};
    final ingressReserve = _independentIngress(selected, ordered);
    final first = ingressReserve ??
        ordered.where((candidate) => candidate.nodeCode != selected.nodeCode).firstOrNull;
    if (first != null) {
      alternatives.add(first);
      variants.add((first.protocol, first.transport, first.protection, first.bridgeId));
      if (selected.bridgeId != null && first.bridgeId != null) {
        // A second bridge alone cannot recover when every bridge is down.
        final protocol = ordered.where(_directVPN).firstOrNull ??
            ordered.where((candidate) => candidate != first &&
            (candidate.protocol, candidate.transport, candidate.protection) !=
                (selected.protocol, selected.transport, selected.protection)).firstOrNull;
        if (protocol != null) {
          alternatives.add(protocol);
          variants.add((protocol.protocol, protocol.transport, protocol.protection, protocol.bridgeId));
        }
      }
    }
    for (final candidate in ordered) {
      if (alternatives.length == 2) break;
      if (candidate.deliveryEndpointId != null && _familySiblings(selected, candidate)) {
        alternatives.add(candidate);
        variants.add((candidate.protocol, candidate.transport, candidate.protection, candidate.bridgeId));
        break;
      }
    }
    for (final candidate in ordered) {
      if (alternatives.length == 2) break;
      if (variants.add((candidate.protocol, candidate.transport, candidate.protection, candidate.bridgeId))) alternatives.add(candidate);
    }
    if (alternatives.length == 2 &&
        alternatives.every((candidate) => candidate.network == selected.network)) {
      final reserve = ordered.where((candidate) => candidate.network != selected.network).firstOrNull;
      if (reserve != null) alternatives.add(reserve);
    }
    // Keep the downloaded DNS escape path while ordinary API access still works.
    if (selected.transport != 'mts' && alternatives.every((candidate) => candidate.transport != 'mts')) {
      final reserve = ordered.where((candidate) => candidate.transport == 'mts').firstOrNull;
      if (reserve != null) alternatives.add(reserve);
    }
    if (selected.transport != 'dnstt' && alternatives.every((candidate) => candidate.transport != 'dnstt')) {
      final reserve = ordered.where((candidate) => candidate.transport == 'dnstt').firstOrNull;
      if (reserve != null) alternatives.add(reserve);
    }
    if (selected.transport != 'slipstream' && alternatives.every((candidate) => candidate.transport != 'slipstream')) {
      final reserve = ordered.where((candidate) => candidate.transport == 'slipstream').firstOrNull;
      if (reserve != null) alternatives.add(reserve);
    }
    if (selected.protocol != 'naive' && alternatives.every((candidate) => candidate.protocol != 'naive')) {
      final reserve = ordered.where((candidate) => candidate.protocol == 'naive').firstOrNull;
      if (reserve != null) alternatives.add(reserve);
    }
    return alternatives;
  }

  SmartConnectCandidateSelector({DateTime Function()? now, this.rankerShadow})
      : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  CandidateRankerShadow? rankerShadow;
  final _successful = <String, String>{};
  final _failedUntil = <(String, String), DateTime>{};
  static const failureMemory = Duration(minutes: 4);
  static const _networkFailureKinds = <String>{
    'connect_failed', 'tls_failed', 'timeout', 'data_stalled',
    'probe_failed', 'unexpected_status',
    'core_egress_connect_failed', 'core_egress_tls_failed',
    'core_egress_dns_failed', 'core_egress_probe_failed',
    'core_egress_tls_timeout', 'core_egress_response_timeout',
  };

  void recordSuccess(String network, String candidateRef) {
    _successful[network] = candidateRef;
    _failedUntil.remove((network, candidateRef));
  }

  void restoreSuccess(String network, String candidateRef) {
    _successful.putIfAbsent(network, () => candidateRef);
  }

  void recordFailure(String network, String candidateRef, String failureKind) {
    if (!_networkFailureKinds.contains(failureKind)) return;
    _failedUntil[(network, candidateRef)] = _now().add(failureMemory);
  }

  Future<ManagedProfilePayload> select({
    required TransportCandidateCatalog catalog,
    required String network,
    required HostPlatform platform,
    required SmartConnectCandidateProbe probe,
    required Future<void> cancelled,
    void Function(TransportCandidate candidate, SmartConnectCandidateProbeResult result)? onProbeResult,
    void Function(String ref, bool? udpAvailable)? onSelected,
    Future<void> Function(TransportCandidate candidate, Future<void> cancelled)? prepare,
    String preferredCountryCode = '',
    String recoveryCandidateRef = '',
    String manualCandidateRef = '',
    bool? ipv6Available,
    String? networkClass,
    String? contextGeneration,
    Set<String> excludedCandidateRefs = const {},
    bool diversifyFailedHandoffs = false,
    Duration probeTimeout = const Duration(seconds: 4),
    Duration selectionTimeout = const Duration(seconds: 12),
    Duration probeSettlementTimeout = Duration.zero,
    bool excludeProbeCleanupFromBudget = false,
    bool serialProbes = false,
    bool mixTcpUdpProbes = false,
    bool spreadProfiles = false,
    bool spreadNodes = false,
  }) async {
    if (network.isEmpty) throw StateError('smart_connect_network_unavailable');
    // Keep one observer owner throughout this selection, including an async
    // private-build model load that finishes during another selection.
    final ranker = rankerShadow;
    final rankerGeneration = ranker?._begin(contextGeneration, catalog.revision);
    final capturing = ranker?._capturePath != null;
    final now = _now();
    _failedUntil.removeWhere((_, expires) => !expires.isAfter(now));
    final preferred = recoveryCandidateRef.isNotEmpty
        ? recoveryCandidateRef : manualCandidateRef.isNotEmpty ? manualCandidateRef : _successful[network];
    final ordered = List<TransportCandidate>.of(catalog.candidates)
      ..sort((a, b) => a.priority.compareTo(b.priority));
    // Server priority separates healthy bridges, direct routes and loaded
    // bridges. Preserve these boundaries even when local failures remove a group.
    final priorityGroups = <String, int>{};
    var group = 0;
    bool? previousBridge;
    final failedHost = excludedCandidateRefs.contains(recoveryCandidateRef) ? relayHost(recoveryCandidateRef) : '';
    for (final candidate in ordered) {
      if (failedHost.isNotEmpty) {
        final host = relayHost(candidate.candidateRef);
        final peer = host.isNotEmpty && host != failedHost &&
            candidate.profileRef == whitelistProfile(recoveryCandidateRef);
        priorityGroups[candidate.candidateRef] = peer ? 0 : 1;
        continue;
      }
      if (manualCandidateRef.isNotEmpty) {
        priorityGroups[candidate.candidateRef] = candidate.candidateRef == preferred ? 0 : 1;
        continue;
      }
      final bridge = candidate.bridgeId != null;
      if (previousBridge != null && previousBridge != bridge) group++;
      priorityGroups[candidate.candidateRef] = group;
      previousBridge = bridge;
    }
    final eligible = ordered.where((candidate) =>
      (ipv6Available != false || candidate.family != 'ipv6') &&
      !excludedCandidateRefs.contains(candidate.candidateRef) &&
      (preferredCountryCode.isEmpty ||
          candidate.nodeCountryCode(catalog.candidates) == preferredCountryCode)).toList();
    final remembered = eligible.where((candidate) =>
      candidate.candidateRef == recoveryCandidateRef ||
      recoveryCandidateRef.isEmpty && candidate.candidateRef == manualCandidateRef ||
      !_failedUntil.containsKey((network, candidate.candidateRef))).toList();
    final candidates = remembered.isEmpty ? eligible : remembered;
    candidates.sort((a, b) {
      final groupOrder = priorityGroups[a.candidateRef]!.compareTo(priorityGroups[b.candidateRef]!);
      if (groupOrder != 0) return groupOrder;
      if (a.candidateRef == preferred && b.candidateRef != preferred) return -1;
      if (b.candidateRef == preferred && a.candidateRef != preferred) return 1;
      return a.priority.compareTo(b.priority);
    });
    if (spreadProfiles || spreadNodes) {
      // Give each exit or bypass method an early probe within its priority group.
      final groups = <int, List<TransportCandidate>>{};
      for (final candidate in candidates) {
        (groups[priorityGroups[candidate.candidateRef]!] ??= []).add(candidate);
      }
      candidates.clear();
      for (final rows in groups.values) {
        final seen = <String>{};
        final firstExits = rows.where((candidate) =>
            seen.add(spreadNodes ? candidate.nodeCode : candidate.profileRef)).toSet();
        candidates
          ..addAll(firstExits)
          ..addAll(rows.where((candidate) => !firstExits.contains(candidate)));
      }
    }
    final ipv6Siblings = <String, TransportCandidate>{};
    for (final candidate in candidates.where((item) => item.family == 'ipv4')) {
      for (final sibling in candidates.where((item) => item.family == 'ipv6')) {
        if (priorityGroups[candidate.candidateRef] == priorityGroups[sibling.candidateRef] &&
            _familySiblings(candidate, sibling)) {
          ipv6Siblings[candidate.candidateRef] = sibling;
          break;
        }
      }
    }
    // Keep each family's priority order, but give the direct IPv6 sibling the
    // first native attempt even when IPv4 was this network's last success.
    for (var index = 0; index < candidates.length; index++) {
      final sibling = ipv6Siblings[candidates[index].candidateRef];
      if (sibling == null) continue;
      final siblingIndex = candidates.indexOf(sibling);
      if (siblingIndex > index) {
        candidates.insert(index, candidates.removeAt(siblingIndex));
      }
    }
    // Try the distinct HTTPS transport before spending this direct group's
    // budget on repeated TCP variants. Retain its primary and family pair;
    // healthy/loaded bridge boundaries and recovery ordering stay unchanged.
    if (recoveryCandidateRef.isEmpty) {
      final naiveIndex = candidates.indexWhere((candidate) => candidate.protocol == 'naive');
      if (naiveIndex >= 0) {
        final naiveGroup = priorityGroups[candidates[naiveIndex].candidateRef];
        final primaryIndex = candidates.indexWhere((candidate) => candidate.network == 'tcp' &&
            priorityGroups[candidate.candidateRef] == naiveGroup);
        var insertAt = primaryIndex + 1;
        if (insertAt < naiveIndex && _familySiblings(candidates[primaryIndex], candidates[insertAt])) {
          insertAt++;
        }
        if (insertAt < naiveIndex) candidates.insert(insertAt, candidates.removeAt(naiveIndex));
      }
    }
    // Keep an independent ingress and a different network or protocol within
    // the recovery budget, then probe them in their existing priority groups.
    if (recoveryCandidateRef.isNotEmpty && candidates.length > 3) {
      final previous = ordered.where((candidate) => candidate.candidateRef == recoveryCandidateRef).firstOrNull;
      final ingress = previous == null ? null : _independentIngress(previous, candidates);
      final alternate = ingress != null && ingress != candidates.first ? ingress : candidates[1];
      final attempts = [candidates.first, alternate];
      var remaining = candidates.where((candidate) => !attempts.contains(candidate)).toList();
      // Spend the last slot on a direct VPN if both earlier choices depend on bridges.
      if (attempts.every((candidate) => candidate.bridgeId != null)) {
        final direct = remaining.where(_directVPN).toList();
        if (direct.isNotEmpty) remaining = direct;
      }
      attempts.add(remaining.first);
      final networks = attempts.map((candidate) => candidate.network).toSet();
      var reserve = networks.length == 1 ? remaining.skip(1).where((candidate) =>
          !networks.contains(candidate.network)).firstOrNull : null;
      if (reserve == null) {
        final transports = attempts.map((candidate) =>
            (candidate.protocol, candidate.transport, candidate.protection)).toSet();
        if (transports.length == 1) {
          reserve = remaining.skip(1).where((candidate) =>
              !transports.contains((candidate.protocol, candidate.transport, candidate.protection))).firstOrNull;
        }
      }
      if (reserve != null) attempts[2] = reserve;
      candidates.retainWhere(attempts.contains);
      final refs = candidates.map((candidate) => candidate.candidateRef).toSet();
      ipv6Siblings.removeWhere((ref, sibling) =>
          !refs.contains(ref) || !refs.contains(sibling.candidateRef));
    }
    // Two tunnels of the same kind can pass the isolated probes and still
    // fail after activation. Give another admitted kind the next activation.
    if (diversifyFailedHandoffs && recoveryCandidateRef.isNotEmpty && excludedCandidateRefs.length >= 2) {
      final failed = ordered.where((item) => excludedCandidateRefs.contains(item.candidateRef)).toList();
      if (failed.length >= 2 && failed.every((item) =>
          item.network == failed.first.network && item.protocol == failed.first.protocol)) {
        final reserve = candidates.where((item) => item.network != failed.first.network).firstOrNull ??
            candidates.where((item) => item.protocol != failed.first.protocol).firstOrNull;
        if (reserve != null) {
          candidates.remove(reserve);
          candidates.insert(0, reserve);
          priorityGroups[reserve.candidateRef] = -1;
          ipv6Siblings.remove(reserve.candidateRef);
        }
      }
    }
    final familyStarted = <String, Completer<void>>{
      for (final sibling in ipv6Siblings.values)
        sibling.candidateRef: Completer<void>(),
    };
    final familySettled = <String, Completer<void>>{
      for (final sibling in ipv6Siblings.values)
        sibling.candidateRef: Completer<void>(),
    };
    final familyClocks = <String, Stopwatch>{};
    final ended = Completer<void>();
    final probes = <Completer<void>>{};
    final settled = <Future<void>>[];
    final committed = <String, TransportCandidate>{};
    final parallelism = serialProbes ? 1 :
        const {HostPlatform.android, HostPlatform.ios}.contains(platform) ? 3 : 4;
    final mixNetworks = mixTcpUdpProbes && !serialProbes &&
        manualCandidateRef.isEmpty && recoveryCandidateRef.isEmpty;
    final mixedGroups = <int>{};
    final fixedPrefix = <TransportCandidate>[];
    for (final group in capturing ? priorityGroups.values.toSet() : <int>{}) {
      final rows = candidates.where((candidate) => priorityGroups[candidate.candidateRef] == group).toList();
      final naive = rows.indexWhere((candidate) => candidate.protocol == 'naive');
      if (naive >= 0 && rows.every((candidate) => CandidateRankerShadow._pathKind(candidate) == 'direct')) {
        fixedPrefix.addAll(rows.take(naive + 1));
      }
    }
    SmartConnectCandidateProbeResult? winner;
    String? winnerRef;
    int? limitedGroup;
    Timer? udpGrace;
    BootstrapFailure? apiFailure;
    var cancelledByOwner = false;
    var startedCount = 0;
    var failures = 0;
    final maxAttempts = recoveryCandidateRef.isEmpty ? candidates.length : 3;
    final groupRemaining = <int, int>{};
    for (final candidate in candidates) {
      final group = priorityGroups[candidate.candidateRef]!;
      groupRemaining[group] = (groupRemaining[group] ?? 0) + 1;
    }
    final groupsSettled = {for (final group in groupRemaining.keys) group: Completer<void>()};
    void stop() {
      udpGrace?.cancel();
      if (!ended.isCompleted) ended.complete();
      for (final cancellation in probes) {
        if (!cancellation.isCompleted) cancellation.complete();
      }
    }
    unawaited(cancelled.then((_) { cancelledByOwner = true; stop(); }));
    Future<void> run(TransportCandidate candidate, Duration remainingProbeBudget,
        void Function(Duration) countProbeTime) async {
      if (ended.isCompleted) return;
      startedCount++;
      final capture = !capturing ? null : ranker!._capture(generation: rankerGeneration!,
          choices: [candidate, ...candidates], catalog: catalog.candidates,
          committed: [...fixedPrefix, ...committed.values], groups: priorityGroups,
          failedUntil: {for (final entry in _failedUntil.entries)
            if (entry.key.$1 == network) entry.key.$2: entry.value},
          preferredRef: preferred, recoveryRef: recoveryCandidateRef,
          nativeSchedulePending: committed.isNotEmpty,
          policyFixedRefs: {for (final item in fixedPrefix) item.candidateRef,
            ...ipv6Siblings.keys, for (final item in ipv6Siblings.values) item.candidateRef},
          parallelism: parallelism, at: _now(),
          probeBudget: remainingProbeBudget < probeTimeout ? remainingProbeBudget : probeTimeout,
          selectionBudget: remainingProbeBudget, ipv6Available: ipv6Available, networkClass: networkClass);
      if (capturing || mixNetworks) committed[candidate.candidateRef] = candidate;
      final cancellation = Completer<void>();
      probes.add(cancellation);
      var timedOut = false;
      var nativeStarted = false;
      var capturedSuccess = false;
      SmartConnectCandidateProbeResult? outcome;
      Timer? timeout;
      final probeClock = Stopwatch();
      late Duration nativeTimeout;
      try {
        await prepare?.call(candidate, cancellation.future);
        if (ended.isCompleted) return;
        final sibling = ipv6Siblings[candidate.candidateRef];
        if (sibling != null) {
          final started = familyStarted[sibling.candidateRef]!;
          final finished = familySettled[sibling.candidateRef]!;
          await Future.any<void>([ended.future, started.future, finished.future]);
          final elapsed = familyClocks[sibling.candidateRef]?.elapsed ?? Duration.zero;
          final reserveDelay = const Duration(milliseconds: 250) - elapsed;
          if (!ended.isCompleted && !finished.isCompleted && reserveDelay > Duration.zero) {
            await Future.any<void>([ended.future, finished.future,
              Future<void>.delayed(reserveDelay)]);
          }
          if (ended.isCompleted) return;
        }
        nativeTimeout = remainingProbeBudget < probeTimeout
            ? remainingProbeBudget : probeTimeout;
        probeClock.start();
        nativeStarted = true;
        final familyStart = familyStarted[candidate.candidateRef];
        if (familyStart != null) {
          familyClocks[candidate.candidateRef] = probeClock;
          familyStart.complete();
        }
        // Core owns its network deadline. Allow the existing host work budget
        // to return that typed outcome before cancelling an unresponsive host.
        timeout = Timer(nativeTimeout + probeSettlementTimeout, () {
          timedOut = true;
          if (!cancellation.isCompleted) cancellation.complete();
        });
        // The adapter settles its profile/native IO before completing. Keep
        // this slot occupied until settlement, including timeout/cancellation.
        outcome = await probe(candidate, cancellation.future, nativeTimeout);
        if (ended.isCompleted) return;
        if (!timedOut && outcome.profile != null) {
          ranker?._observe(rankerGeneration!, candidate, outcome, _now(),
              nativeTimeout, remainingProbeBudget, ipv6Available, networkClass,
              nativeStarted: nativeStarted, capture: capture);
          capturedSuccess = true;
          onProbeResult?.call(candidate, outcome);
          // During the existing UDP grace period we may get several successful
          // TCP-only proofs. Keep the proven path, otherwise require a 20% gain
          // in native probe time (including the transfer) to change the pick.
          final fasterLimitedPeer = mixNetworks && winner?.udpAvailable == false &&
              winnerRef != preferred && outcome.udpAvailable == false &&
              outcome.duration > Duration.zero && outcome.duration <= winner!.duration * 0.8;
          if (winner == null || outcome.udpAvailable == true || fasterLimitedPeer) {
            winner = outcome;
            winnerRef = candidate.candidateRef;
          }
          // Do not skip a working bridge group just to get UDP on a direct path.
          // Give its peers a bounded chance to prove both TCP and UDP.
          if (winner!.udpAvailable == false && manualCandidateRef.isEmpty &&
              recoveryCandidateRef.isEmpty && !serialProbes) {
            limitedGroup = priorityGroups[candidate.candidateRef];
            udpGrace ??= Timer(const Duration(milliseconds: 650), stop);
          } else {
            stop();
          }
          return;
        }
      } on ConnectionOperationSuperseded {
        stop();
        rethrow;
      } on BootstrapFailure catch (error) {
        if (error.statusCode == HttpStatus.unauthorized || error.statusCode == HttpStatus.forbidden || error.code == 'managed_profile_superseded') {
          stop();
          rethrow;
        }
        if (ended.isCompleted) return;
        if (error.isUnavailableManagedCandidate || error.apiFailureKind != null) {
          apiFailure ??= error;
        }
        outcome = SmartConnectCandidateProbeResult.failure(probeClock.isRunning
            ? 'probe_adapter_failed' : switch (
                error.isUnavailableManagedCandidate ? 'request_http' : error.apiFailureKind) {
                'request_timeout' => 'prepare_timeout',
                'request_http' => 'prepare_http',
                'request_socket' => 'prepare_socket',
                'request_tls' => 'prepare_tls',
                _ => 'prepare_failed',
              }, preparation: probeClock.isRunning ? null : error.preparation);
      } on TransportManifestFailure {
        if (ended.isCompleted) return;
        outcome = const SmartConnectCandidateProbeResult.failure('invalid_profile',
            probeStage: 'parse_profile');
      } on Object catch (error) {
        if (ended.isCompleted) return;
        outcome = SmartConnectCandidateProbeResult.failure(probeClock.isRunning
            ? 'probe_adapter_failed'
            : error is ManagedProfileTimeout ? switch (error.operation) {
                'route_policy' => 'prepare_route_policy_timeout',
                'managed_fetch' => 'prepare_managed_timeout',
                'materialize' => 'prepare_materialize_timeout',
                'state_read' => 'prepare_state_timeout',
                _ => 'prepare_timeout',
              } : error is TimeoutException ? 'prepare_timeout' : 'prepare_failed',
            preparation: !probeClock.isRunning && error is ManagedProfileTimeout ? error.preparation : null);
      } finally {
        timeout?.cancel();
        if (probeClock.isRunning) {
          probeClock.stop();
          // Joining a cancelled native instance is mandatory, but this opt-in
          // IO quota must not charge its settlement beyond the granted deadline.
          countProbeTime(excludeProbeCleanupFromBudget && probeClock.elapsed > nativeTimeout
              ? nativeTimeout : probeClock.elapsed);
        }
        probes.remove(cancellation);
        committed.remove(candidate.candidateRef);
        if (ended.isCompleted && !capturedSuccess) {
          ranker?._captureCancelled(capture, _now(), nativeStarted: nativeStarted,
              elapsed: outcome?.duration ?? probeClock.elapsed, cancelledByOwner: cancelledByOwner);
        }
        final familyFinish = familySettled[candidate.candidateRef];
        if (familyFinish != null && !familyFinish.isCompleted) familyFinish.complete();
        final group = priorityGroups[candidate.candidateRef]!;
        groupRemaining[group] = groupRemaining[group]! - 1;
        if (groupRemaining[group] == 0) {
          if (limitedGroup == group) stop();
          groupsSettled[group]!.complete();
        }
      }
      if (ended.isCompleted) return;
      failures++;
      final failureKind = timedOut && !RuntimeCandidateProbeResult.localFailureKinds.contains(outcome.failureKind)
          ? 'probe_budget_expired' : outcome.failureKind;
      final failed = SmartConnectCandidateProbeResult.failure(failureKind,
          duration: outcome.duration,
          probeStage: outcome.probeStage,
          probeError: outcome.probeError,
          preparation: outcome.preparation,
          http64kFailure: failureKind == 'probe_failed' ? outcome.http64kFailure : null,
          http64kObservation: failureKind == 'probe_failed' ? outcome.http64kObservation : null);
      ranker?._observe(rankerGeneration!, candidate, failed, _now(),
          remainingProbeBudget < probeTimeout ? remainingProbeBudget : probeTimeout,
          remainingProbeBudget, ipv6Available, networkClass, nativeStarted: nativeStarted,
          capture: capture);
      onProbeResult?.call(candidate, failed);
      recordFailure(network, candidate.candidateRef, failureKind);
    }
    void mixNextProbe() {
      // Only replace the last slot of a homogeneous first wave. This preserves
      // the server's order when the initial probes already cover TCP and UDP.
      if (!mixNetworks || committed.length != parallelism - 1) return;
      final first = candidates.first;
      final group = priorityGroups[first.candidateRef]!;
      if (!mixedGroups.add(group) || first.candidateRef == preferred ||
          committed.values.any((candidate) => candidate.network != first.network)) return;
      if (first.network != 'tcp' && first.network != 'udp') return;
      final otherNetwork = first.network == 'tcp' ? 'udp' : 'tcp';
      final alternate = candidates.indexWhere((candidate) =>
          priorityGroups[candidate.candidateRef] == group &&
          candidate.network == otherNetwork &&
          !ipv6Siblings.containsKey(candidate.candidateRef));
      if (alternate < 0) return;
      candidates.insert(0, candidates.removeAt(alternate));
    }
    Duration preferredProbeTime = Duration.zero;
    Future<void> worker() async {
      var probeTime = preferredProbeTime;
      while (!ended.isCompleted && candidates.isNotEmpty && startedCount < maxAttempts &&
          probeTime < selectionTimeout) {
        if (failures > 0) {
          await Future.any<void>([ended.future,
            Future<void>.delayed(Duration(milliseconds: (250 << (failures - 1).clamp(0, 2))))]);
        }
        if (ended.isCompleted || candidates.isEmpty || startedCount >= maxAttempts) return;
        while (!ended.isCompleted && candidates.isNotEmpty) {
          final group = priorityGroups[candidates.first.candidateRef]!;
          final earlier = groupsSettled.entries.where((entry) =>
              entry.key < group && !entry.value.isCompleted).firstOrNull;
          if (earlier == null) break;
          await Future.any<void>([ended.future, earlier.value.future]);
        }
        if (ended.isCompleted || candidates.isEmpty || startedCount >= maxAttempts) return;
        mixNextProbe();
        // Shadow only reads the admitted, ordered queue. Its result has no
        // return path into scheduling, cancellation, hints or group admission.
        final remaining = selectionTimeout - probeTime;
        ranker?._compare(generation: rankerGeneration!, candidates: candidates,
            groups: priorityGroups, preferred: preferred, at: _now(),
            probeBudget: remaining < probeTimeout ? remaining : probeTimeout,
            selectionBudget: remaining, ipv6Available: ipv6Available,
            networkClass: networkClass);
        await run(candidates.removeAt(0), selectionTimeout - probeTime,
            (elapsed) => probeTime += elapsed);
      }
    }
    try {
      Future<void>? preferredRun;
      var preferredSettled = false;
      if (preferred != null && preferred.isNotEmpty && candidates.isNotEmpty &&
          candidates.first.candidateRef == preferred &&
          !familyStarted.containsKey(preferred)) {
        preferredRun = run(candidates.removeAt(0), selectionTimeout,
            (elapsed) => preferredProbeTime += elapsed).whenComplete(
            () => preferredSettled = true);
        settled.add(preferredRun);
        if (serialProbes) {
          await preferredRun;
        } else {
          await Future.any<void>([ended.future, preferredRun,
            Future<void>.delayed(const Duration(milliseconds: 350))]);
        }
      }
      final workerCount = preferredRun == null || preferredSettled
          ? parallelism : parallelism - 1;
      for (var index = 0; index < workerCount; index++) {
        settled.add(worker());
      }
      await Future.wait(settled);
      if (cancelledByOwner) throw const _ManagedProfileCancelled();
      if (winner == null) throw apiFailure ?? const SmartConnectSelectionExhausted();
      onSelected?.call(winnerRef!, winner!.udpAvailable);
      return winner!.profile!;
    } finally {
      stop();
      await Future.wait(settled);
    }
  }
}

class _SmartConnectResolver {
  _SmartConnectResolver(this.bootstrapper);

  final AppFirstRuntimeBootstrapper bootstrapper;
  static const _smartConnectTelemetryMaxNodes = 8;
  int _activeSmartConnectProbes = 0;

  Future<_SmartConnectResolution> _resolveSmartConnectNode({
    required SmartConnectProfile? smartConnect,
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required DateTime deadline,
    required Set<String> excludedNodeCodes,
    required _ManagedProfileRequests requests,
  }) async {
    requests.requireActive();
    final SmartConnectLatencyProbe probe =
        bootstrapper.smartConnectLatencyProbe ??
            ((node) => _probeSmartConnectNode(node, requests: requests));
    if (smartConnect == null ||
        !smartConnect.eligible ||
        smartConnect.shortlist.isEmpty ||
        !state.hasSession) {
      return const _SmartConnectResolution.empty();
    }

    final allowedNodes = smartConnect.shortlist
        .where(
          (node) => !excludedNodeCodes.contains(
            node.code.trim().toLowerCase(),
          ),
        )
        .toList(growable: false);
    if (allowedNodes.isEmpty) {
      return const _SmartConnectResolution.empty();
    }

    final samples = await _collectSmartConnectLatencySamples(
      smartConnect: smartConnect,
      probe: probe,
      deadline: deadline,
      excludedNodeCodes: excludedNodeCodes,
      requests: requests,
    );
    requests.requireActive();
    final selection = samples.isEmpty
        ? null
        : _selectSmartConnectNode(
            smartConnect: smartConnect,
            samples: samples,
          );
    final samplePayload = samples
        .map(
          (sample) => <String, Object?>{
            'node_code': sample.nodeCode,
            'rtt_ms': sample.rttMs,
          },
        )
        .toList(growable: false);
    var selectedNodeCode = '';
    final selectionRequestBudget = _smartConnectRemaining(deadline);
    if (selectionRequestBudget > Duration.zero) {
      final selectionClient =
          requests.attach(bootstrapper._createHttpClient(hostPlatform));
      try {
        final response = await bootstrapper._requestJson(
          method: 'POST',
          path: '/api/client/nodes/select',
          client: selectionClient,
          bearerToken: state.sessionToken,
          hostPlatform: hostPlatform,
          body: <String, Object?>{
            'mode': 'auto',
            'profile_revision': smartConnect.profileRevision,
            'transport_profile': smartConnect.transportProfile,
            'selected_node_code': selection?.selectedNodeCode,
            'previous_node_code': (selection?.previousNodeCode ?? '').isEmpty
                ? null
                : selection?.previousNodeCode,
            'samples': samplePayload,
            if (excludedNodeCodes.isNotEmpty)
              'excluded_node_codes': excludedNodeCodes.toList(growable: false),
          },
        ).timeout(selectionRequestBudget);
        requests.requireActive();
        final candidate = bootstrapper
            ._readText(response['selected_node_code'])
            .toLowerCase();
        final allowedCodes = <String>{
          for (final node in allowedNodes) node.code.trim().toLowerCase(),
        };
        if (allowedCodes.contains(candidate)) {
          selectedNodeCode = candidate;
        }
      } on Object {
        requests.requireActive();
        // The exact profile refresh below can still apply the bounded local
        // choice; a slow advisory selector must not discard that identity.
      } finally {
        requests.close(selectionClient);
      }
    }
    final locallySelectedCode =
        selection?.selectedNodeCode.trim().toLowerCase() ?? '';
    if (selectedNodeCode.isEmpty &&
        locallySelectedCode.isNotEmpty &&
        !excludedNodeCodes.contains(locallySelectedCode)) {
      selectedNodeCode = locallySelectedCode;
    }
    if (selectedNodeCode.isEmpty) {
      selectedNodeCode = allowedNodes.first.code.trim().toLowerCase();
    }
    if (_smartConnectDeadlineExpired(deadline) || samples.isEmpty) {
      return _SmartConnectResolution(
        selectedNodeCode: selectedNodeCode,
        selection: selection,
        samplePayload: samplePayload,
      );
    }
    return _SmartConnectResolution(
      selectedNodeCode: selectedNodeCode,
      selection: selection,
      samplePayload: samplePayload,
    );
  }

  Future<void> _uploadSmartConnectLatencySamples({
    required _StoredBootstrapState state,
    required HostPlatform hostPlatform,
    required SmartConnectProfile smartConnect,
    required String selectedNodeCode,
    required _SmartConnectSelection? selection,
    required List<Map<String, Object?>> samplePayload,
    required _ManagedProfileRequests requests,
  }) async {
    final client = bootstrapper._createHttpClient(hostPlatform);
    try {
      requests.attach(client);
      await bootstrapper._requestJson(
        method: 'POST',
        path: '/api/client/nodes/latency-samples',
        client: client,
        bearerToken: state.sessionToken,
        hostPlatform: hostPlatform,
        body: <String, Object?>{
          'profile_revision': smartConnect.profileRevision,
          'transport_profile': smartConnect.transportProfile,
          'selected_node_code': selectedNodeCode.isEmpty
              ? selection?.selectedNodeCode
              : selectedNodeCode,
          'previous_node_code': (selection?.previousNodeCode ?? '').isEmpty
              ? null
              : selection?.previousNodeCode,
          'stickiness_applied': selection?.stickinessApplied ?? false,
          'samples': samplePayload,
        },
      );
    } on Object {
      // RTT upload is telemetry only. The selected manifest is authoritative.
    } finally {
      requests.close(client);
    }
  }

  Future<List<_SmartConnectLatencySample>> _collectSmartConnectLatencySamples({
    required SmartConnectProfile smartConnect,
    required SmartConnectLatencyProbe probe,
    required DateTime deadline,
    Set<String> excludedNodeCodes = const <String>{},
    required _ManagedProfileRequests requests,
  }) async {
    final nodes = smartConnect.shortlist
        .take(_smartConnectTelemetryMaxNodes)
        .where((node) => node.code.trim().isNotEmpty)
        .where(
          (node) => !excludedNodeCodes.contains(
            node.code.trim().toLowerCase(),
          ),
        )
        .toList(growable: false);
    final samples = List<_SmartConnectLatencySample?>.filled(
      nodes.length,
      null,
    );
    var nextIndex = 0;
    final workerCount = min(
      max(1, bootstrapper.smartConnectProbeConcurrency),
      nodes.length,
    );

    Future<void> collectOne() async {
      while (
          nextIndex < nodes.length && !_smartConnectDeadlineExpired(deadline)) {
        requests.requireActive();
        final index = nextIndex++;
        final node = nodes[index];
        final remaining = _smartConnectRemaining(deadline);
        if (remaining <= Duration.zero) {
          return;
        }
        final probeBudget = _shorterDuration(
          bootstrapper.smartConnectProbeTimeout,
          remaining,
        );
        if (_activeSmartConnectProbes >=
            max(1, bootstrapper.smartConnectProbeConcurrency)) {
          return;
        }
        _activeSmartConnectProbes += 1;
        // Future.timeout only ends this wait. Keep its slot occupied until the
        // underlying probe settles, including across later profile resolutions.
        final pendingProbe = Future<int?>.sync(() => probe(node)).whenComplete(
          () => _activeSmartConnectProbes -= 1,
        );
        try {
          final rttMs = await pendingProbe.timeout(
            probeBudget,
          );
          requests.requireActive();
          if (rttMs == null || rttMs < 1 || rttMs > 60000) {
            continue;
          }
          samples[index] = _SmartConnectLatencySample(
            nodeCode: node.code.trim().toLowerCase(),
            rttMs: rttMs,
            cpuPenalty: node.rankHint.cpuPenalty,
            backendPenalty: node.rankHint.backendPenalty,
            rank: node.rank,
          );
        } on TimeoutException {
          requests.requireActive();
          if (probeBudget == remaining) {
            return;
          }
        } on Object {
          requests.requireActive();
          // One unavailable candidate must not hold up the profile.
        }
      }
    }

    await Future.wait<void>(
      List<Future<void>>.generate(workerCount, (_) => collectOne()),
    );
    return samples.whereType<_SmartConnectLatencySample>().toList(
          growable: false,
        );
  }

  bool _smartConnectDeadlineExpired(DateTime deadline) =>
      !DateTime.now().isBefore(deadline);

  Duration _smartConnectRemaining(DateTime deadline) {
    final remaining = deadline.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  Duration _shorterDuration(Duration left, Duration right) =>
      left <= right ? left : right;

  Future<int?> _probeSmartConnectNode(
    SmartConnectNode node, {
    required _ManagedProfileRequests requests,
  }) async {
    requests.requireActive();
    final host = node.probeHost.trim();
    final port = node.probePort;
    if (host.isEmpty || port <= 0 || port > 65535) {
      return null;
    }

    Socket? socket;
    ConnectionTask<Socket>? connection;
    var finished = false;
    final stopwatch = Stopwatch()..start();
    try {
      connection = await Socket.startConnect(host, port);
      // DNS resolution may finish after cancellation. Attach the socket
      // listener before cancelling the returned task so its error is consumed.
      final pendingSocket = connection.socket.then((connected) {
        if (finished || requests.isCancelled) {
          connected.destroy();
          throw const _ManagedProfileCancelled();
        }
        return connected;
      });
      requests.attachConnection(connection);
      socket =
          await pendingSocket.timeout(bootstrapper.smartConnectProbeTimeout);
      requests.requireActive();
      stopwatch.stop();
      return max(1, min(60000, stopwatch.elapsedMilliseconds));
    } on SocketException {
      return null;
    } on TimeoutException {
      return null;
    } finally {
      finished = true;
      stopwatch.stop();
      if (connection != null) requests.closeConnection(connection);
      socket?.destroy();
    }
  }

  _SmartConnectSelection _selectSmartConnectNode({
    required SmartConnectProfile smartConnect,
    required List<_SmartConnectLatencySample> samples,
  }) {
    final ordered = List<_SmartConnectLatencySample>.from(samples)
      ..sort((left, right) {
        final scoreDelta = left.effectiveScore.compareTo(right.effectiveScore);
        if (scoreDelta != 0) {
          return scoreDelta;
        }
        return left.rank.compareTo(right.rank);
      });
    final best = ordered.first;
    final previousNodeCode =
        smartConnect.stickiness.preferredNodeCode.trim().toLowerCase();
    final thresholdPercent = smartConnect.stickiness.thresholdPercent > 0
        ? smartConnect.stickiness.thresholdPercent
        : 15;
    _SmartConnectLatencySample? stickySample;
    for (final sample in ordered) {
      if (sample.nodeCode == previousNodeCode) {
        stickySample = sample;
        break;
      }
    }
    if (stickySample != null && stickySample.nodeCode != best.nodeCode) {
      final stickyScore = max(stickySample.effectiveScore, 1);
      final improvementPercent =
          ((stickyScore - best.effectiveScore) / stickyScore) * 100;
      if (improvementPercent < thresholdPercent) {
        return _SmartConnectSelection(
          selectedNodeCode: stickySample.nodeCode,
          previousNodeCode: previousNodeCode,
          stickinessApplied: true,
        );
      }
    }
    return _SmartConnectSelection(
      selectedNodeCode: best.nodeCode,
      previousNodeCode: previousNodeCode,
      stickinessApplied: false,
    );
  }
}

class _SmartConnectLatencySample {
  const _SmartConnectLatencySample({
    required this.nodeCode,
    required this.rttMs,
    required this.cpuPenalty,
    required this.backendPenalty,
    required this.rank,
  });

  final String nodeCode;
  final int rttMs;
  final int cpuPenalty;
  final int backendPenalty;
  final int rank;

  int get effectiveScore => rttMs + cpuPenalty + backendPenalty;
}

class _SmartConnectSelection {
  const _SmartConnectSelection({
    required this.selectedNodeCode,
    required this.previousNodeCode,
    required this.stickinessApplied,
  });

  final String selectedNodeCode;
  final String previousNodeCode;
  final bool stickinessApplied;
}

class _SmartConnectResolution {
  const _SmartConnectResolution({
    required this.selectedNodeCode,
    required this.selection,
    required this.samplePayload,
  });

  const _SmartConnectResolution.empty()
      : selectedNodeCode = '',
        selection = null,
        samplePayload = const <Map<String, Object?>>[];

  final String selectedNodeCode;
  final _SmartConnectSelection? selection;
  final List<Map<String, Object?>> samplePayload;
}
