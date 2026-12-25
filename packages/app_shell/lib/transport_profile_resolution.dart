part of 'routing_catalog_contract.dart';

const transportProfileMaximumBytes = 1024 * 1024;
const transportProfileResponseMaximumBytes = 2 * transportProfileMaximumBytes + 16384;
const transportEndpointShortlistMaximumBytes = 65536;

/// The managed endpoint supplies the ordinary candidate catalog. Its entries
/// describe choices; only the separately returned managed profile has secrets.
TransportCandidateCatalog decodeManagedTransportCatalog(Object? input, {
  required HostPlatform platform,
  required String clientRelease,
  required Set<RuntimeTransportFeature> runtimeFeatures,
  String? coreRelease,
  String requestedNodeCode = '',
  String requestedCandidateRef = '',
}) {
  try {
    final value = _transportMap(_freeze(input, 0));
    _keys(value, const {'schema_version', 'revision', 'selected_candidate_ref', 'candidates'});
    if (value['schema_version'] != 'pokrov-transport-catalog-v1') throw const FormatException();
    String text(Object? raw, RegExp pattern, int max) {
      if (raw is! String || raw.isEmpty || raw.length > max || !pattern.hasMatch(raw)) {
        throw const FormatException();
      }
      return raw;
    }
    final refPattern = RegExp(r'^[a-z0-9][a-z0-9_.:-]*$');
    final revision = text(value['revision'], RegExp(r'^[A-Za-z0-9_.:-]+$'), 256);
    final selected = text(value['selected_candidate_ref'], refPattern, 128);
    final rows = value['candidates'];
    if (rows is! List || rows.isEmpty || rows.length > 1024) throw const FormatException();
    final refs = <String>{};
    final candidates = <TransportCandidate>[];
    int releaseCompare(String actual, String minimum) {
      final actualParts = actual.split('+');
      final minimumParts = minimum.split('+');
      if (actualParts.length > 2 || minimumParts.length > 2) {
        throw const TransportManifestFailure('transport_release_invalid');
      }
      final order = _transportReleaseCompare(actualParts.first, minimumParts.first);
      if (order != 0 || minimumParts.length == 1) return order;
      if (actualParts.length == 1) return -1;
      final actualBuild = int.tryParse(actualParts.last);
      final minimumBuild = int.tryParse(minimumParts.last);
      if (actualBuild == null || minimumBuild == null || actualBuild < 0 || minimumBuild < 0) {
        throw const TransportManifestFailure('transport_release_invalid');
      }
      return actualBuild.compareTo(minimumBuild);
    }
    for (final raw in rows) {
      final item = _transportMap(raw);
      final warpMode = item['warp_mode'];
      final warpDirect = warpMode == 'warp_direct';
      _keys(item, {'candidate_ref', 'profile_ref', 'node_code', 'country_code',
        'protocol', 'transport', 'protection', 'priority', 'parameters', 'requirements',
        if (warpMode != null) 'warp_mode', if (item.containsKey('display_name')) 'display_name'});
      final displayName = item.containsKey('display_name')
          ? text(item['display_name'], RegExp(r'^[^\x00-\x1f\x7f]+$'), 256) : null;
      final ref = text(item['candidate_ref'], refPattern, 128);
      final profile = text(item['profile_ref'], refPattern, 64);
      final node = warpDirect && item['node_code'] == ''
          ? '' : text(item['node_code'], refPattern, 64);
      final country = text(item['country_code'], RegExp(r'^[A-Z]{2}$'), 2);
      final parameters = _transportMap(item['parameters']);
      final deliveryId = parameters['delivery_endpoint_id'];
      final generation = parameters['endpoint_generation'];
      final bridgeId = parameters['bridge_id'];
      final family = parameters['family'] ?? 'ipv4';
      if (bridgeId != null) {
        _keys(parameters, const {'network', 'flow', 'bridge_id'});
        text(bridgeId, RegExp(r'^[a-z0-9][a-z0-9._-]*$'), 64);
        if (bridgeId == 'direct' || warpMode != null || deliveryId != null) throw const FormatException();
      } else if (deliveryId == null) {
        _keys(parameters, const {'network', 'flow'});
      } else {
        _keys(parameters, const {'network', 'flow', 'family',
          'delivery_endpoint_id', 'endpoint_generation'});
        text(deliveryId, RegExp(r'^[a-z0-9][a-z0-9._-]*$'), 64);
        if (!const {'ipv4', 'ipv6'}.contains(family) || generation is! int ||
            generation < 1 || generation > 9007199254740991) {
          throw const FormatException();
        }
      }
      if (warpMode != null && !const {'proxy_over_warp', 'warp_over_proxy', 'warp_direct'}.contains(warpMode)) {
        throw const FormatException();
      }
      final endpointSuffix = deliveryId == null ? '' : ':endpoint_$deliveryId:$family:g$generation';
      final expectedRef = warpDirect ? 'warp:warp_free:warp_direct'
          : '$node:$profile${bridgeId == null ? '' : ':bridge_$bridgeId'}$endpointSuffix${warpMode == null ? '' : ':$warpMode'}';
      final relay = relayHost(ref);
      if (relay.isNotEmpty && (bridgeId != null || deliveryId != null || warpMode != null ||
          profile != (item['transport'] == 'bitrix' ? 'bitrix_hy2' : "${item['transport']}_vless"))) {
        throw const FormatException();
      }
      if (!refs.add(ref) || ref != (relay.isEmpty ? expectedRef : '${expectedRef}:relay_$relay') ||
          (warpMode == 'warp_over_proxy' || warpDirect ? country != 'ZZ' : country == 'ZZ') ||
          (warpDirect && (node.isNotEmpty || profile != 'warp_free' || deliveryId != null)) ||
          item['priority'] is! int ||
          (item['priority'] as int) < 0) throw const FormatException();
      final protocol = text(item['protocol'], refPattern, 32);
      final transport = text(item['transport'], refPattern, 32);
      final protection = text(item['protection'], refPattern, 32);
      // A cached catalog can still contain the retired VK Calls and Avito rows.
      if (transport == 'vk' || transport == 'avito') {
        if (ref == selected) throw const TransportManifestFailure('transport_catalog_incompatible');
        continue;
      }
      final supported = switch (protocol) {
        'vless' => (transport == 'tcp' && protection == 'reality') ||
            (const {'grpc', 'xhttp'}.contains(transport) && protection == 'tls') ||
            (transport == 'xhttp' && protection == 'reality') ||
            (transport == 'dnstt' && protection == 'noise') ||
            (transport == 'mts' && protection == 'noise') ||
            (rtcRoomProviders.contains(transport) && protection == 'reality' &&
                profile == '${transport}_vless') ||
            (transport == 'slipstream' && protection == 'tls'),
        'awg' => transport == 'udp' && protection == 'awg31',
        'hysteria2' => protection == 'tls' && (transport == 'udp' ||
            ((transport == 'bitrix' || hy2RoomProviders.contains(transport)) &&
                profile == '${transport}_hy2' && parameters['network'] == 'udp' &&
                parameters['flow'] == '' && deliveryId == null)),
        'naive' => transport == 'h2' && protection == 'tls',
        'warp' => warpDirect && transport == 'udp' && protection == 'warp',
        _ => false,
      };
      if (!supported || (warpMode != null && !warpDirect && protocol != 'vless')) throw const FormatException();
      if (bridgeId != null && (protocol != 'vless' || transport != 'tcp' || protection != 'reality')) {
        throw const FormatException();
      }
      if (!const {'tcp', 'udp'}.contains(parameters['network']) ||
          !const {'', 'xtls-rprx-vision'}.contains(parameters['flow'])) throw const FormatException();
      if (transport == 'xhttp' && parameters['flow'] != '') throw const FormatException();
      if (const {'dnstt', 'slipstream', 'mts'}.contains(transport) && (parameters['network'] != 'tcp' ||
          parameters['flow'] != '' || warpMode != null || deliveryId != null)) {
        throw const FormatException();
      }
      if (rtcRoomProviders.contains(transport) && (parameters['network'] != 'tcp' ||
          parameters['flow'] != 'xtls-rprx-vision' || warpMode != null || deliveryId != null)) {
        throw const FormatException();
      }
      if (protocol == 'naive' && (parameters['network'] != 'tcp' ||
          parameters['flow'] != '' || deliveryId != null)) throw const FormatException();
      final requirements = _transportMap(item['requirements']);
      _keys(requirements, const {'minimum_client_release', 'minimum_core_release', 'platforms', 'required_features'});
      final minimumClient = requirements['minimum_client_release'];
      final minimumClientVersion = minimumClient is String ? minimumClient.split('+').first : '';
      final minimumCore = requirements['minimum_core_release'];
      final platformNames = requirements['platforms'];
      final featureNames = requirements['required_features'];
      if (minimumClient is! String || (minimumCore != null && minimumCore is! String) ||
          platformNames is! List || platformNames.isEmpty || featureNames is! List ||
          (featureNames.isEmpty && !warpDirect)) {
        throw const FormatException();
      }
      if (warpMode != null && _transportReleaseCompare(minimumClientVersion, '1.4.0') < 0) {
        throw const FormatException();
      }
      if (deliveryId != null && _transportReleaseCompare(minimumClientVersion, '1.5.0') < 0) {
        throw const FormatException();
      }
      if ((const {'dnstt', 'slipstream', 'mts'}.contains(transport) || protocol == 'naive') &&
          _transportReleaseCompare(minimumClientVersion, '1.5.0') < 0) {
        throw const FormatException();
      }
      if (bridgeId != null && releaseCompare(minimumClient, '1.5.0+4116') < 0) throw const FormatException();
      if (warpDirect && (_transportReleaseCompare(minimumClientVersion, '1.5.0') < 0 ||
          minimumCore == null || _transportReleaseCompare(minimumCore as String, '1.2.8') < 0 ||
          parameters['network'] != 'udp' || parameters['flow'] != '')) {
        throw const FormatException();
      }
      final platforms = <HostPlatform>{};
      for (final name in platformNames) {
        final known = HostPlatform.values.where((item) => item.name == name);
        if (known.isEmpty || !platforms.add(known.single)) throw const FormatException();
      }
      final features = <RuntimeTransportFeature>{};
      for (final name in featureNames) {
        final known = RuntimeTransportFeature.values.where((item) => item.wireName == name);
        if (known.isEmpty || !features.add(known.single)) throw const FormatException();
      }
      final candidateFeatures = switch (protocol) {
        'awg' => {RuntimeTransportFeature.awg31},
        'hysteria2' => {RuntimeTransportFeature.hysteria2,
          if (hy2RoomProviders.contains(transport)) ...{RuntimeTransportFeature.tls, RuntimeTransportFeature.roomHy2},
          if (transport == 'bitrix_board') RuntimeTransportFeature.bitrixBoardHy2},
        'naive' => {RuntimeTransportFeature.naiveH2, RuntimeTransportFeature.tls},
        'warp' => <RuntimeTransportFeature>{},
        _ => {RuntimeTransportFeature.vless, switch (transport) {
          'grpc' => RuntimeTransportFeature.grpc,
          'xhttp' => RuntimeTransportFeature.xhttp,
          'dnstt' => RuntimeTransportFeature.dnsttVless,
          'mts' => RuntimeTransportFeature.mtsVless,
          'mtslink' || 'ktalk' => RuntimeTransportFeature.roomVless,
          'slipstream' => RuntimeTransportFeature.slipstreamVless,
          _ => RuntimeTransportFeature.reality,
        }},
      };
      if (transport == 'xhttp' && protection == 'reality') {
        candidateFeatures.addAll({RuntimeTransportFeature.tls,
          RuntimeTransportFeature.utls, RuntimeTransportFeature.reality});
      }
      if (rtcRoomProviders.contains(transport)) {
        candidateFeatures.addAll({RuntimeTransportFeature.tls,
          RuntimeTransportFeature.utls, RuntimeTransportFeature.reality});
      }
      if (!features.containsAll(candidateFeatures)) throw const FormatException();
      if (!platforms.contains(platform) || !runtimeFeatures.containsAll(features) ||
          releaseCompare(clientRelease, minimumClient) < 0 ||
          (minimumCore != null && (coreRelease == null ||
            _transportReleaseCompare(coreRelease, minimumCore) < 0))) {
        throw const TransportManifestFailure('transport_catalog_incompatible');
      }
      candidates.add(TransportCandidate(candidateRef: ref, profileRef: profile,
        nodeCode: node, countryCode: country, protocol: protocol, transport: transport,
        protection: protection, priority: item['priority'] as int,
        network: parameters['network'] as String, flow: parameters['flow'] as String,
        minimumClientRelease: minimumClient, minimumCoreRelease: minimumCore as String?,
        platforms: platforms, requiredFeatures: features, warpMode: warpMode as String?,
        bridgeId: bridgeId as String?, displayName: displayName,
        family: family as String, deliveryEndpointId: deliveryId as String?,
        endpointGeneration: generation as int?));
    }
    final catalog = TransportCandidateCatalog(revision: revision,
      selectedCandidateRef: selected, candidates: candidates);
    if (!refs.contains(selected) ||
        (requestedCandidateRef.isNotEmpty && selected != requestedCandidateRef) ||
        (requestedNodeCode.isNotEmpty && catalog.selected.nodeCode != requestedNodeCode &&
          catalog.selected.warpMode != 'warp_direct')) {
      throw const TransportManifestFailure('transport_catalog_selection_mismatch');
    }
    return catalog;
  } on TransportManifestFailure {
    rethrow;
  } on Object {
    throw const TransportManifestFailure('transport_catalog_invalid');
  }
}

class TransportEndpointShortlistQuery {
  TransportEndpointShortlistQuery(Map<String, Object?> value)
      : fields = _transportMap(_freeze(value, 0)) {
    _keys(fields, const {'platform', 'capability_ref', 'profile_ref', 'bootstrap_set_ref',
      'probe_set_ref', 'artifact_sha256', 'core_capability_revision', 'family',
      'selection_role', 'max_endpoints'});
    for (final name in const ['capability_ref', 'profile_ref', 'bootstrap_set_ref',
        'probe_set_ref', 'core_capability_revision']) {
      _transportRefs([fields[name]], 1, 1);
    }
    _transportDigest(fields['artifact_sha256']);
    if (!const {'android', 'windows', 'linux', 'ios', 'macos'}.contains(fields['platform']) ||
        !const {'ipv4', 'ipv6'}.contains(fields['family']) ||
        !const {'primary', 'cold_reserve'}.contains(fields['selection_role']) ||
        fields['max_endpoints'] is! int || (fields['max_endpoints'] as int) < 1 ||
        (fields['max_endpoints'] as int) > 64) {
      throw const TransportManifestFailure('transport_endpoint_query_invalid');
    }
  }

  final Map<String, Object?> fields;

  void requirePolicy(TransportAdmission admission) {
    final binding = admission.capabilityBindings[fields['capability_ref']];
    final platform = HostPlatform.values.firstWhere((item) => item.name == fields['platform']);
    if (binding == null || !binding.requiredFeatures.contains(RuntimeTransportFeature.atsLease) ||
        !binding.profileRefs.contains(fields['profile_ref']) ||
        binding.coreCapabilityRevision != fields['core_capability_revision'] ||
        !binding.artifacts.contains((platform, fields['artifact_sha256'])) ||
        !(admission.payload['bootstrap_set_refs'] as List).contains(fields['bootstrap_set_ref']) ||
        !(admission.payload['probe_set_refs'] as List).contains(fields['probe_set_ref']) ||
        (admission.effectiveKills['profile_refs'] as List).contains(fields['profile_ref']) ||
        (admission.effectiveKills['capability_refs'] as List).contains(fields['capability_ref']) ||
        (fields['max_endpoints'] as int) > ((admission.payload['budget'] as Map)['max_endpoints'] as int)) {
      throw const TransportManifestFailure('transport_endpoint_query_not_authorized');
    }
  }

  Map<String, Object?> request(TransportAdmission admission, String nonce) {
    requirePolicy(admission);
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(nonce)) {
      throw const TransportManifestFailure('transport_endpoint_nonce_invalid');
    }
    return _transportMap(_freeze(<String, Object?>{
      'schema_version': 'pokrov-transport-endpoint-shortlist-request-v1',
      'request_nonce': nonce,
      'policy': <String, Object?>{
        for (final key in const ['audience', 'epoch', 'revision', 'document_kind', 'payload_sha256'])
          key: admission.nextFloor[key],
        'manifest_sha256': admission.manifest['payload_sha256'],
      },
      ...fields,
    }, 0));
  }
}

class TransportEndpointHint {
  const TransportEndpointHint(this.endpointRef, this.failureDomainRef, this.transportFeature);
  final String endpointRef, failureDomainRef, transportFeature;
}

Map<String, dynamic> decodeTransportEndpointShortlistResponse(String raw) {
  try {
    if (utf8.encode(raw).length > transportEndpointShortlistMaximumBytes) throw const FormatException();
    final value = _transportMap(_freeze(jsonDecode(raw), 0));
    _keys(value, const {'schema_version', 'request', 'items'});
    if (value['schema_version'] != 'pokrov-transport-endpoint-shortlist-response-v1' ||
        raw != '${_canonical(value)}\n') {
      throw const FormatException();
    }
    return Map<String, dynamic>.from(value);
  } on Object {
    throw const TransportManifestFailure('transport_endpoint_shortlist_invalid');
  }
}

List<TransportEndpointHint> admitTransportEndpointShortlist(Map<String, dynamic> value,
    {required Map<String, Object?> request, required TransportAdmission admission}) {
  try {
    if (_canonical(value['request']) != _canonical(request)) throw const FormatException();
    final query = TransportEndpointShortlistQuery({
      for (final key in const ['platform', 'capability_ref', 'profile_ref', 'bootstrap_set_ref',
          'probe_set_ref', 'artifact_sha256', 'core_capability_revision', 'family',
          'selection_role', 'max_endpoints']) key: request[key],
    });
    query.requirePolicy(admission);
    final rows = value['items'];
    if (rows is! List || rows.length > (query.fields['max_endpoints'] as int)) throw const FormatException();
    final binding = admission.capabilityBindings[query.fields['capability_ref']]!;
    final seen = <String>{};
    final hints = <TransportEndpointHint>[];
    for (final rawItem in rows) {
      final item = _transportMap(rawItem);
      _keys(item, const {'endpoint_ref', 'failure_domain_ref', 'transport_feature'});
      _transportRefs([item['endpoint_ref']], 1, 1);
      _transportRefs([item['failure_domain_ref']], 1, 1);
      if (!seen.add(item['endpoint_ref'] as String) ||
          (admission.effectiveKills['endpoint_refs'] as List).contains(item['endpoint_ref']) ||
          !const {'singbox_reality_v1', 'singbox_grpc_v1', 'singbox_xhttp_v1'}
            .contains(item['transport_feature']) ||
          !binding.requiredFeatures.any((feature) => feature.wireName == item['transport_feature'])) {
        throw const FormatException();
      }
      hints.add(TransportEndpointHint(item['endpoint_ref'] as String,
        item['failure_domain_ref'] as String, item['transport_feature'] as String));
    }
    return List.unmodifiable(hints);
  } on Object {
    throw const TransportManifestFailure('transport_endpoint_shortlist_invalid');
  }
}

/// Non-secret selection constraints. This value never grants endpoint access.
class TransportProfileQuery {
  TransportProfileQuery(Map<String, Object?> value)
      : fields = _transportMap(_freeze(value, 0)) {
    _keys(fields, const {'platform', 'profile_ref', 'endpoint_ref', 'capability_ref',
      'bootstrap_set_ref', 'probe_set_ref', 'artifact_sha256', 'core_capability_revision',
      'route_policy_ref', 'dns_policy_ref', 'mode', 'family'});
    for (final name in const ['profile_ref', 'endpoint_ref', 'capability_ref',
        'bootstrap_set_ref', 'probe_set_ref', 'core_capability_revision', 'route_policy_ref', 'dns_policy_ref']) {
      _transportRefs([fields[name]], 1, 1);
    }
    _transportDigest(fields['artifact_sha256']);
    if (!const {'android', 'windows', 'linux', 'ios', 'macos'}.contains(fields['platform']) ||
        !const {'fullTunnel', 'selectedApps', 'excludedApps', 'allExceptRu', 'selectiveServices'}.contains(fields['mode']) ||
        !const {'ipv4', 'ipv6'}.contains(fields['family'])) {
      throw const TransportManifestFailure('transport_profile_query_invalid');
    }
  }
  final Map<String, Object?> fields;

  void requirePolicy(TransportAdmission admission) {
    final binding = admission.capabilityBindings[fields['capability_ref']];
    final platform = HostPlatform.values.firstWhere((item) => item.name == fields['platform']);
    if (binding == null || !binding.requiredFeatures.contains(RuntimeTransportFeature.atsLease) ||
        !binding.profileRefs.contains(fields['profile_ref']) ||
        binding.coreCapabilityRevision != fields['core_capability_revision'] ||
        !binding.artifacts.contains((platform, fields['artifact_sha256'])) ||
        !(admission.payload['profile_refs'] as List).contains(fields['profile_ref']) ||
        !(admission.payload['bootstrap_set_refs'] as List).contains(fields['bootstrap_set_ref']) ||
        !(admission.payload['probe_set_refs'] as List).contains(fields['probe_set_ref']) ||
        (admission.effectiveKills['profile_refs'] as List).contains(fields['profile_ref']) ||
        (admission.effectiveKills['endpoint_refs'] as List).contains(fields['endpoint_ref']) ||
        (admission.effectiveKills['capability_refs'] as List).contains(fields['capability_ref'])) {
      throw const TransportManifestFailure('transport_profile_not_authorized');
    }
  }

  Map<String, Object?> request(TransportAdmission admission, String nonce) {
    requirePolicy(admission);
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(nonce)) {
      throw const TransportManifestFailure('transport_profile_nonce_invalid');
    }
    return _transportMap(_freeze(<String, Object?>{
      'schema_version': 'pokrov-transport-profile-request-v1', 'request_nonce': nonce,
      'policy': <String, Object?>{
        for (final key in const ['audience', 'epoch', 'revision', 'document_kind', 'payload_sha256'])
          key: admission.nextFloor[key],
        'manifest_sha256': admission.manifest['payload_sha256'],
      },
      'query': fields,
    }, 0));
  }
}

Map<String, dynamic> decodeTransportProfileResponse(String raw) {
  try {
    if (raw.length > transportProfileResponseMaximumBytes ||
        utf8.encode(raw).length > transportProfileResponseMaximumBytes) {
      throw const FormatException();
    }
    final value = _transportMap(_freeze(jsonDecode(raw), 0));
    _keys(value, const {'schema_version', 'request', 'candidate_ref', 'profile_revision',
      'profile_sha256', 'endpoint_lease_ref', 'failure_domain_ref', 'authorized_from',
      'authorized_until', 'active_flows_until', 'config_format', 'config_payload'});
    if (value['schema_version'] != 'pokrov-transport-profile-response-v1' ||
        value['config_format'] != 'singbox-json' || raw != '${_canonical(value)}\n') {
      throw const FormatException();
    }
    return Map<String, dynamic>.from(value);
  } on Object {
    // Never stringify a response containing profile credentials.
    throw const TransportManifestFailure('transport_profile_response_invalid');
  }
}

RuntimeTransportFeature _resolvedTransportFeature(Map<String, dynamic> config) {
  final outbounds = config['outbounds'];
  if (outbounds is! List) throw const FormatException();
  const expectedOutbounds = <String, String>{
    'pokrov-ats': 'vless', 'direct': 'direct', 'block': 'block', 'dns-out': 'dns',
  };
  final tags = <String>{};
  for (final item in outbounds) {
    if (item is! Map || item['tag'] is! String ||
        !tags.add(item['tag'] as String) || expectedOutbounds[item['tag']] != item['type']) {
      throw const FormatException();
    }
  }
  if (tags.length != expectedOutbounds.length) throw const FormatException();
  final route = config['route'];
  final rules = route is Map ? route['rules'] : null;
  if (route is! Map || route['final'] != 'pokrov-ats' || rules is! List ||
      rules.length != 1 || rules.single is! Map ||
      (rules.single as Map).length != 2 ||
      rules.single['protocol'] != 'dns' || rules.single['outbound'] != 'dns-out') {
    throw const FormatException();
  }
  final selected = outbounds.where((item) => item is Map && item['tag'] == 'pokrov-ats').toList();
  if (selected.length != 1 || selected.single is! Map || selected.single['type'] != 'vless') {
    throw const FormatException();
  }
  final outbound = selected.single as Map;
  final tls = outbound['tls'];
  if (tls is! Map || tls['enabled'] != true || tls['utls'] is! Map ||
      (tls['utls'] as Map)['enabled'] != true) throw const FormatException();
  final reality = tls['reality'];
  final transport = outbound['transport'];
  if (reality is Map && reality['enabled'] == true && transport == null) {
    return RuntimeTransportFeature.reality;
  }
  if (reality == null && transport is Map && transport['type'] == 'grpc') {
    return RuntimeTransportFeature.grpc;
  }
  if (reality == null && transport is Map && transport['type'] == 'xhttp') {
    return RuntimeTransportFeature.xhttp;
  }
  throw const FormatException();
}

/// Validated wire material; only the owned HTTPS loader adds session authority.
class TransportResolvedProfile {
  const TransportResolvedProfile._(this.query, this.candidateRef, this.profileRevision,
      this.profileSha256, this.endpointLeaseRef, this.failureDomainRef, this.authorizedFrom,
      this.authorizedUntil, this.activeFlowsUntil, this.configPayload, this.transportFeature);
  final TransportProfileQuery query;
  final String candidateRef, profileSha256, endpointLeaseRef, failureDomainRef, configPayload;
  final RuntimeTransportFeature transportFeature;
  final int profileRevision;
  final DateTime authorizedFrom, authorizedUntil, activeFlowsUntil;

  static Future<TransportResolvedProfile> admit(Map<String, dynamic> response,
      {required Map<String, Object?> request, required TransportAdmission admission}) async {
    try {
      if (_canonical(response['request']) != _canonical(request)) {
        throw const FormatException();
      }
      final query = TransportProfileQuery(_transportMap(request['query']));
      query.requirePolicy(admission);
      for (final name in const ['candidate_ref', 'endpoint_lease_ref', 'failure_domain_ref']) {
        _transportRefs([response[name]], 1, 1);
      }
      final revision = _revision(response['profile_revision']);
      _transportDigest(response['profile_sha256']);
      final from = _time(response['authorized_from']), until = _time(response['authorized_until']);
      final active = _time(response['active_flows_until']);
      if (!from.isBefore(until) || until.isAfter(active) || active.isAfter(admission.effectiveExpiresAt) ||
          until.difference(from) > const Duration(minutes: 10) ||
          active.difference(from) > const Duration(hours: 1)) {
        throw const FormatException();
      }
      final config = response['config_payload'];
      if (config is! String || config.length > transportProfileMaximumBytes) throw const FormatException();
      final bytes = utf8.encode(config);
      if (bytes.length > transportProfileMaximumBytes) {
        throw const FormatException();
      }
      final decoded = jsonDecode(config);
      if (decoded is! Map<String, dynamic> || config != _canonical(decoded)) {
        throw const FormatException();
      }
      final feature = _resolvedTransportFeature(decoded);
      final binding = admission.capabilityBindings[query.fields['capability_ref']];
      if (binding == null || !binding.requiredFeatures.containsAll({
          RuntimeTransportFeature.atsLease, RuntimeTransportFeature.vless,
          RuntimeTransportFeature.tls, RuntimeTransportFeature.utls, feature})) {
        throw const FormatException();
      }
      final digest = (await Sha256().hash(bytes)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      if (digest != response['profile_sha256']) throw const FormatException();
      return TransportResolvedProfile._(query, response['candidate_ref'] as String, revision, digest,
        response['endpoint_lease_ref'] as String, response['failure_domain_ref'] as String,
        from, until, active, config, feature);
    } on Object {
      throw const TransportManifestFailure('transport_profile_binding_invalid');
    }
  }

  @override
  String toString() => 'TransportResolvedProfile(redacted)';
}
