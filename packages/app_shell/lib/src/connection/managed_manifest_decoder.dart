part of '../../app_first_runtime_bootstrap.dart';

extension _ManagedManifestDecoder on AppFirstRuntimeBootstrapper {
  // The issuer may grant one extra exit for YouTube. Keep its credentials
  // out of the ordinary candidate catalog, selection, probes and recovery.
  List<Map<String, dynamic>> _youtubeBoostOutbounds(Object? raw, TransportCandidateCatalog? catalog,
      HostPlatform platform, Set<RuntimeTransportFeature> features, String? coreRelease) {
    if (raw is! Map || catalog == null || !features.contains(RuntimeTransportFeature.youtubeFailover) ||
        !const {HostPlatform.android, HostPlatform.windows}.contains(platform)) return const [];
    try {
      final boost = decodeManagedTransportCatalog(raw['transport_catalog'], platform: platform,
        clientRelease: _managedCatalogClientRelease, runtimeFeatures: features,
        coreRelease: coreRelease, requestedNodeCode: 'xb');
      final candidate = boost.candidates.single;
      if (boost.revision != catalog.revision || raw['candidate_ref'] != candidate.candidateRef ||
          raw['config_format'] != 'singbox-json' || raw['transport_kind'] != 'reality' ||
          candidate.nodeCode != 'xb' || !const {'DE', 'XB'}.contains(candidate.countryCode) ||
          candidate.profileRef != 'legacy_reality_fallback' || candidate.warpMode != null ||
          candidate.protocol != 'vless' || candidate.transport != 'tcp' ||
          candidate.protection != 'reality' || candidate.network != 'tcp') return const [];
      final config = _decodeManagedConfig(raw['config_payload'] as Object);
      final rows = (config['outbounds'] as List).map(_readMap).toList();
      final byTag = {for (final row in rows) row['tag']: row};
      if (byTag.length != rows.length) return const [];
      final selector = byTag[_readMap(config['route'])['final']]!;
      if (selector['type'] != 'selector' ||
          (selector['outbounds'] as List).single != selector['default']) return const [];
      final leaf = byTag[selector['default']]!;
      final detour = leaf['detour'];
      if ((detour != null) != (candidate.bridgeId != null) || leaf['transport'] != null) return const [];
      final bridge = detour == null ? null : byTag[detour]!;
      if (bridge != null && bridge['detour'] != null) return const [];
      // Import only the authenticated VLESS hops, never the second profile's
      // routing rules, DNS, selector or any of its unrelated outbounds.
      final hops = [if (bridge != null) bridge, leaf];
      for (final hop in hops) {
        final tls = _readMap(hop['tls']);
        final reality = _readMap(tls['reality']);
        final host = _readText(hop['server']);
        final port = hop['server_port'];
        if (hop['type'] != 'vless' || host.isEmpty || port is! int || port < 1 || port > 65535 ||
            (platform == HostPlatform.windows && InternetAddress.tryParse(host) == null) ||
            !RegExp(r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$').hasMatch(_readText(hop['uuid'])) ||
            tls['enabled'] != true || tls['insecure'] == true || _readText(tls['server_name']).isEmpty ||
            _readMap(tls['utls'])['enabled'] != true || reality['enabled'] != true ||
            !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(_readText(reality['public_key'])) ||
            !RegExp(r'^(?:[0-9a-fA-F]{2}){0,8}$').hasMatch(_readText(reality['short_id']))) return const [];
        if (hop['transport'] != null && (!features.contains(RuntimeTransportFeature.xhttp) ||
            _readMap(hop['transport'])['type'] != 'xhttp' ||
            _readMap(hop['transport'])['mode'] != 'stream-one')) return const [];
      }
      return List.unmodifiable(hops.map((hop) => <String, dynamic>{
        for (final key in const ['type', 'server', 'server_port', 'uuid', 'tls', 'flow', 'packet_encoding', 'transport'])
          if (hop.containsKey(key)) key: hop[key],
      }));
    } on Object {
      // Optional, incompatible or stale material cannot take down the chosen VPN.
      return const [];
    }
  }

  DateTime? _profileExpiry(Map<String, dynamic> access, TransportCandidate? candidate) {
    final subscription = managedAccessExpiry(access['expiry_at']);
    if (!pairedRoomProviders.contains(candidate?.transport)) return subscription;
    final room = managedAccessExpiry(access['room_expires_at']);
    return room != null && (subscription == null || room.isBefore(subscription)) ? room : subscription;
  }

  void _requirePremiumTransportAccess(Object? access) {
    final entitlement = _readMap(access);
    final rawExpiry = entitlement['expiry_at'];
    final expiry = managedAccessExpiry(rawExpiry);
    if (!const {'trial_premium', 'bonus_premium', 'paid_unlimited'}.contains(entitlement['access_state']) ||
        !entitlement.containsKey('expiry_at') ||
        (rawExpiry != null && (expiry == null || !expiry.isAfter(DateTime.now().toUtc())))) {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  bool _validWhitelistVlessLeaf(Map<String, dynamic> leaf, String detour,
      Set<RuntimeTransportFeature> features) {
    final tls = leaf['tls'];
    final keys = {'type', 'tag', 'server', 'server_port', 'uuid', 'flow', 'network', 'detour',
      if (tls != null) 'tls'};
    if (leaf.length != keys.length || !leaf.keys.every(keys.contains) ||
        leaf['tag'] != 'proxy' || leaf['server'] != '127.0.0.1' || leaf['server_port'] != 12543 ||
        leaf['network'] != 'tcp' || leaf['detour'] != detour ||
        !RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
            .hasMatch(_readText(leaf['uuid']))) {
      return false;
    }
    if (tls == null) return leaf['flow'] == '';
    final settings = _readMap(tls);
    final reality = _readMap(settings['reality']);
    final utls = _readMap(settings['utls']);
    return features.containsAll({RuntimeTransportFeature.tls, RuntimeTransportFeature.utls,
          RuntimeTransportFeature.reality}) &&
        leaf['flow'] == 'xtls-rprx-vision' && settings.length == 4 && settings['enabled'] == true &&
        RegExp(r'^[a-z0-9-]+\.portal-privacy\.online$').hasMatch(_readText(settings['server_name'])) &&
        utls.length == 2 && utls['enabled'] == true && utls['fingerprint'] == 'chrome' &&
        reality.length == 3 && reality['enabled'] == true &&
        RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(_readText(reality['public_key'])) &&
        RegExp(r'^(?:[0-9a-fA-F]{2}){0,8}$').hasMatch(_readText(reality['short_id']));
  }

  // Only the personal VLESS leaf may use the DNS carrier.
  void _validateDnsttMaterial(Map<String, dynamic> config, TransportCandidate? candidate,
      Object? access, Set<RuntimeTransportFeature> runtimeFeatures, {String kind = ''}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final carriers = outbounds.where((outbound) => outbound['type'] == 'dnstt').toList();
      if (carriers.isEmpty && candidate?.transport != 'dnstt' && kind != 'dnstt') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.transport != 'dnstt' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.vless, RuntimeTransportFeature.dnsttVless}) ||
          carriers.length != 1 ||
          (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) {
        throw const FormatException();
      }
      final leaf = outbounds.where((outbound) => outbound['type'] == 'vless').single;
      final carrier = carriers.single;
      bool exactKeys(Map<String, dynamic> value, Set<String> keys) =>
          value.length == keys.length && value.keys.every(keys.contains);
      if (!_validWhitelistVlessLeaf(leaf, 'dns-tunnel', runtimeFeatures) ||
          !exactKeys(carrier, const {'type', 'tag', 'domain', 'publicKey', 'resolvers', 'network', 'tunnel_per_resolver'}) ||
          carrier['tag'] != 'dns-tunnel' || carrier['network'] != 'tcp' || carrier['tunnel_per_resolver'] != 1 ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(_readText(carrier['publicKey']))) {
        throw const FormatException();
      }
      final domain = _readText(carrier['domain']);
      if (domain.length > 253 || !domain.contains('.') || domain.split('.').any((label) =>
          !RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch(label))) {
        throw const FormatException();
      }
      final resolver = (carrier['resolvers'] as List).single as String;
      if (!resolver.endsWith(':53') ||
          InternetAddress.tryParse(resolver.substring(0, resolver.length - 3))?.type != InternetAddressType.IPv4) {
        throw const FormatException();
      }
      final tags = <String>{};
      for (final outbound in outbounds) {
        if (!tags.add(_readText(outbound['tag'])) ||
            !const {'vless', 'dnstt', 'selector', 'urltest', 'direct', 'block', 'dns'}.contains(outbound['type']) ||
            (outbound['type'] != 'vless' && outbound.containsKey('detour')) ||
            outbound['default'] == 'dns-tunnel' ||
            ((outbound['outbounds'] as List? ?? const []).contains('dns-tunnel'))) {
          throw const FormatException();
        }
      }
      // Also cover route/DNS rules in already materialized cached profiles.
      void rejectCarrierRoute(Object? value) {
        if (value is Map) {
          for (final entry in value.entries) {
            if (const {'outbound', 'final', 'detour'}.contains(entry.key) && entry.value == 'dns-tunnel') {
              throw const FormatException();
            }
            rejectCarrierRoute(entry.value);
          }
        } else if (value is List) {
          value.forEach(rejectCarrierRoute);
        }
      }
      rejectCarrierRoute(config['route']);
      rejectCarrierRoute(config['dns']);
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateMtsMaterial(Map<String, dynamic> config, TransportCandidate? candidate,
      Object? access, Set<RuntimeTransportFeature> runtimeFeatures, {String kind = ''}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final carriers = outbounds.where((outbound) => outbound['type'] == 'mts').toList();
      if (carriers.isEmpty && candidate?.transport != 'mts' && kind != 'mts') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.transport != 'mts' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.vless, RuntimeTransportFeature.mtsVless}) ||
          carriers.length != 1 ||
          (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) {
        throw const FormatException();
      }
      final leaf = outbounds.where((outbound) => outbound['type'] == 'vless').single;
      final carrier = carriers.single;
      bool exactKeys(Map<String, dynamic> value, Set<String> keys) =>
          value.length == keys.length && value.keys.every(keys.contains);
      if (!_validWhitelistVlessLeaf(leaf, 'mts-tunnel', runtimeFeatures) ||
          !exactKeys(carrier, const {'type', 'tag', 'board_url', 'public_key', 'network'}) ||
          carrier['tag'] != 'mts-tunnel' || carrier['network'] != 'tcp' ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(_readText(carrier['public_key']))) {
        throw const FormatException();
      }
      final board = Uri.tryParse(_readText(carrier['board_url']));
      if (board == null || board.scheme != 'https' || board.host.isEmpty ||
          board.userInfo.isNotEmpty || board.hasFragment) {
        throw const FormatException();
      }
      _validateTcpCarrierGraph(config, outbounds, 'mts', 'mts-tunnel');
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateTcpCarrierGraph(Map<String, dynamic> config, List<Map<String, dynamic>> outbounds,
      String carrierType, String carrierTag) {
    final tags = <String>{};
    for (final outbound in outbounds) {
      if (!tags.add(_readText(outbound['tag'])) ||
          !{'vless', carrierType, 'selector', 'urltest', 'direct', 'block', 'dns'}.contains(outbound['type']) ||
          (outbound['type'] != 'vless' && outbound.containsKey('detour')) ||
          outbound['default'] == carrierTag ||
          ((outbound['outbounds'] as List? ?? const []).contains(carrierTag))) {
        throw const FormatException();
      }
    }
    // The carrier is reachable only as the VLESS outbound's detour.
    void rejectCarrierRoute(Object? value) {
      if (value is Map) {
        for (final entry in value.entries) {
          if (const {'outbound', 'final', 'detour'}.contains(entry.key) && entry.value == carrierTag) {
            throw const FormatException();
          }
          rejectCarrierRoute(entry.value);
        }
      } else if (value is List) {
        value.forEach(rejectCarrierRoute);
      }
    }
    rejectCarrierRoute(config['route']);
    rejectCarrierRoute(config['dns']);
  }

  void _validateRoomMaterial(Map<String, dynamic> config, TransportCandidate? candidate, Object? access,
      Set<RuntimeTransportFeature> features, {String kind = ''}) {
    final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
    final rooms = outbounds.where((row) => row.containsKey('pokrov_room')).toList();
    if (rooms.isEmpty && !pairedRoomProviders.contains(candidate?.transport) && !pairedRoomProviders.contains(kind)) return;
    _requirePremiumTransportAccess(access);
    final roomExpiry = managedAccessExpiry(_readMap(access)['room_expires_at']);
    if (roomExpiry == null || !roomExpiry.isAfter(DateTime.now().toUtc()) ||
        candidate == null || !pairedRoomProviders.contains(candidate.transport) ||
        !features.contains(rtcRoomProviders.contains(candidate.transport)
            ? RuntimeTransportFeature.roomVless : RuntimeTransportFeature.roomHy2) ||
        (candidate.transport == 'bitrix_board' && !features.contains(RuntimeTransportFeature.bitrixBoardHy2)) ||
        rooms.length != 1 || !validPairedRoom(rooms.single) ||
        rooms.single['pokrov_room']['provider'] != candidate.transport ||
        _readMap(config['route'])['final'] != rooms.single['tag'] ||
        outbounds.where((row) => row['type'] == candidate.protocol).length != 1) {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateAvitoMaterial(Map<String, dynamic> config, TransportCandidate? candidate, Object? access,
      Set<RuntimeTransportFeature> runtimeFeatures, {required String kind}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final carriers = outbounds.where((outbound) => outbound['type'] == 'avito').toList();
      if (carriers.isEmpty && candidate?.transport != 'avito' && kind != 'avito') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.transport != 'avito' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.vless, RuntimeTransportFeature.avitoVless}) ||
          carriers.length != 1 ||
          (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) {
        throw const FormatException();
      }
      final leaf = outbounds.where((outbound) => outbound['type'] == 'vless').single;
      final carrier = carriers.single;
      final roomId = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
      final rooms = carrier['rooms'];
      final key = _readText(carrier['session_key']);
      final address = InternetAddress.tryParse(_readText(carrier['server']));
      final resolver = _readMap(carrier['domain_resolver']);
      bool exactKeys(Map<String, dynamic> value, Set<String> keys) =>
          value.length == keys.length && value.keys.every(keys.contains);
      if (!exactKeys(leaf, const {'type', 'tag', 'server', 'server_port', 'uuid', 'flow', 'network', 'detour'}) ||
          !exactKeys(carrier, const {'type', 'tag', 'server', 'server_port', 'rooms', 'session_key', 'domain_resolver'}) ||
          leaf['tag'] != 'proxy' || leaf['flow'] != '' || leaf['network'] != 'tcp' ||
          leaf['detour'] != 'avito-tunnel' || carrier['tag'] != 'avito-tunnel' ||
          !roomId.hasMatch(_readText(leaf['uuid']).toLowerCase()) ||
          address?.type != InternetAddressType.IPv4 || leaf['server'] != carrier['server'] ||
          leaf['server_port'] != 12543 || carrier['server_port'] != 12543 ||
          rooms is! List || rooms.length != 2 || rooms[0] == rooms[1] ||
          rooms.any((room) => room is! String || !roomId.hasMatch(room)) ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(key) ||
          base64Url.decode(base64Url.normalize(key)).length != 32 ||
          !exactKeys(resolver, const {'server'}) || resolver['server'] != 'dns-direct') {
        throw const FormatException();
      }
      _validateTcpCarrierGraph(config, outbounds, 'avito', 'avito-tunnel');
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateVkMaterial(Map<String, dynamic> config, TransportCandidate? candidate,
      Object? access, Set<RuntimeTransportFeature> runtimeFeatures, {String kind = ''}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final carriers = outbounds.where((item) => item['type'] == 'vk').toList();
      if (carriers.isEmpty && candidate?.transport != 'vk' && kind != 'vk') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.transport != 'vk' || candidate?.protection != 'reality' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.vless, RuntimeTransportFeature.vkVless,
            RuntimeTransportFeature.reality, RuntimeTransportFeature.tls, RuntimeTransportFeature.utls}) ||
          carriers.length != 1 || (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) {
        throw const FormatException();
      }
      final leaf = outbounds.where((item) => item['type'] == 'vless').single;
      final carrier = carriers.single;
      bool exactKeys(Map<String, dynamic> value, Set<String> keys) =>
          value.length == keys.length && value.keys.every(keys.contains);
      final tls = _readMap(leaf['tls']);
      final utls = _readMap(tls['utls']);
      final reality = _readMap(tls['reality']);
      final ip = InternetAddress.tryParse(_readText(carrier['server']));
      final call = Uri.tryParse(_readText(carrier['call_url']));
      final peerPort = carrier['server_port'];
      if (!exactKeys(leaf, const {'type', 'tag', 'server', 'server_port', 'uuid', 'flow', 'network', 'detour', 'tls'}) ||
          leaf['tag'] != 'proxy' || leaf['server'] != carrier['server'] || leaf['server_port'] != 443 ||
          leaf['network'] != 'tcp' || leaf['flow'] != 'xtls-rprx-vision' || leaf['detour'] != 'vk-tunnel' ||
          !RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
              .hasMatch(_readText(leaf['uuid'])) ||
          !exactKeys(tls, const {'enabled', 'server_name', 'utls', 'reality'}) || tls['enabled'] != true ||
          !RegExp(r'^[A-Za-z0-9.-]{1,253}$').hasMatch(_readText(tls['server_name'])) ||
          !exactKeys(utls, const {'enabled', 'fingerprint'}) || utls['enabled'] != true || utls['fingerprint'] != 'chrome' ||
          !exactKeys(reality, const {'enabled', 'public_key', 'short_id'}) || reality['enabled'] != true ||
          base64Url.decode(base64Url.normalize(_readText(reality['public_key']))).length != 32 ||
          !RegExp(r'^(?:[0-9a-fA-F]{2}){0,8}$').hasMatch(_readText(reality['short_id'])) ||
          !carrier.keys.every(const {'type', 'tag', 'call_url', 'server', 'server_port', 'connect_timeout', 'domain_resolver'}.contains) ||
          carrier['tag'] != 'vk-tunnel' || carrier['connect_timeout'] != '90s' ||
          ip == null || ip.type != InternetAddressType.IPv4 || peerPort is! int || peerPort < 1 || peerPort > 65535 ||
          call == null || call.scheme != 'https' || !const {'vk.com', 'vk.ru'}.contains(call.host) ||
          call.hasPort || call.userInfo.isNotEmpty || call.hasQuery || call.hasFragment ||
          !RegExp(r'^/call/join/[A-Za-z0-9_-]+$').hasMatch(call.path)) {
        throw const FormatException();
      }
      final tags = <String>{};
      for (final outbound in outbounds) {
        if (!tags.add(_readText(outbound['tag'])) ||
            !const {'vless', 'vk', 'selector', 'urltest', 'direct', 'block', 'dns'}.contains(outbound['type']) ||
            (outbound['type'] != 'vless' && outbound.containsKey('detour')) ||
            outbound['default'] == 'vk-tunnel' ||
            ((outbound['outbounds'] as List? ?? const []).contains('vk-tunnel'))) {
          throw const FormatException();
        }
      }
      void rejectCarrierRoute(Object? value) {
        if (value is Map) {
          for (final entry in value.entries) {
            if (const {'outbound', 'final', 'detour'}.contains(entry.key) && entry.value == 'vk-tunnel') {
              throw const FormatException();
            }
            rejectCarrierRoute(entry.value);
          }
        } else if (value is List) {
          value.forEach(rejectCarrierRoute);
        }
      }
      rejectCarrierRoute(config['route']);
      rejectCarrierRoute(config['dns']);
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateSlipstreamMaterial(Map<String, dynamic> config, TransportCandidate? candidate,
      Object? access, Set<RuntimeTransportFeature> runtimeFeatures, {String kind = ''}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final carriers = outbounds.where((outbound) => outbound['type'] == 'slipstream').toList();
      if (carriers.isEmpty && candidate?.transport != 'slipstream' && kind != 'slipstream') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.transport != 'slipstream' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.vless, RuntimeTransportFeature.slipstreamVless}) ||
          carriers.length != 1 ||
          (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) {
        throw const FormatException();
      }
      final leaf = outbounds.where((outbound) => outbound['type'] == 'vless').single;
      final carrier = carriers.single;
      bool exactKeys(Map<String, dynamic> value, Set<String> keys) =>
          value.length == keys.length && value.keys.every(keys.contains);
      if (!_validWhitelistVlessLeaf(leaf, 'dns-tunnel', runtimeFeatures) ||
          !exactKeys(carrier, const {'type', 'tag', 'domain', 'resolvers', 'certificate', 'network'}) ||
          carrier['tag'] != 'dns-tunnel' || carrier['network'] != 'tcp') {
        throw const FormatException();
      }
      final domain = _readText(carrier['domain']);
      if (domain != carrier['domain'] || domain.length > 239 || !domain.contains('.') ||
          domain.split('.').any((label) =>
              !RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch(label))) {
        throw const FormatException();
      }
      final resolver = (carrier['resolvers'] as List).single as String;
      final address = resolver.endsWith(':53')
          ? InternetAddress.tryParse(resolver.substring(0, resolver.length - 3)) : null;
      if (address == null || address.type != InternetAddressType.IPv4 || '${address.address}:53' != resolver) {
        throw const FormatException();
      }
      final b = address.rawAddress;
      if (b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224 ||
          (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
          (b[0] == 169 && b[1] == 254) || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
          (b[0] == 192 && ((b[1] == 0 &&
              ((b[2] == 0 && b[3] != 9 && b[3] != 10) || b[2] == 2)) || b[1] == 168)) ||
          (b[0] == 198 && (b[1] == 18 || b[1] == 19 || (b[1] == 51 && b[2] == 100))) ||
          (b[0] == 203 && b[1] == 0 && b[2] == 113)) {
        throw const FormatException();
      }
      final certificate = carrier['certificate'];
      if (certificate is! String ||
          !RegExp(r'^-----BEGIN CERTIFICATE-----\r?\n[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----$')
              .hasMatch(certificate.trim())) {
        throw const FormatException();
      }
      SecurityContext(withTrustedRoots: false).setTrustedCertificatesBytes(utf8.encode(certificate));
      final tags = <String>{};
      for (final outbound in outbounds) {
        if (!tags.add(_readText(outbound['tag'])) ||
            !const {'vless', 'slipstream', 'selector', 'urltest', 'direct', 'block', 'dns'}.contains(outbound['type']) ||
            (outbound['type'] != 'vless' && outbound.containsKey('detour')) ||
            outbound['default'] == 'dns-tunnel' ||
            ((outbound['outbounds'] as List? ?? const []).contains('dns-tunnel'))) {
          throw const FormatException();
        }
      }
      void rejectCarrierRoute(Object? value) {
        if (value is Map) {
          for (final entry in value.entries) {
            if (const {'outbound', 'final', 'detour'}.contains(entry.key) && entry.value == 'dns-tunnel') {
              throw const FormatException();
            }
            rejectCarrierRoute(entry.value);
          }
        } else if (value is List) {
          value.forEach(rejectCarrierRoute);
        }
      }
      rejectCarrierRoute(config['route']);
      rejectCarrierRoute(config['dns']);
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  void _validateNaiveMaterial(Map<String, dynamic> config, TransportCandidate? candidate,
      Object? access, Set<RuntimeTransportFeature> runtimeFeatures, {String kind = ''}) {
    try {
      final outbounds = (config['outbounds'] as List? ?? const []).map(_readMap).toList();
      final proxies = outbounds.where((outbound) => outbound['type'] == 'naive').toList();
      if (proxies.isEmpty && candidate?.protocol != 'naive' && kind != 'naive') return;
      _requirePremiumTransportAccess(access);
      if (candidate?.protocol != 'naive' ||
          !runtimeFeatures.containsAll({RuntimeTransportFeature.naiveH2, RuntimeTransportFeature.tls}) ||
          proxies.length != 1 ||
          (config['endpoints'] is List && (config['endpoints'] as List).isNotEmpty)) throw const FormatException();
      final proxy = proxies.single;
      const leafKeys = {'type', 'tag', 'server', 'server_port', 'username', 'password',
        'quic', 'udp_over_tcp', 'tls', 'domain_resolver'};
      final tls = _readMap(proxy['tls']);
      final uot = _readMap(proxy['udp_over_tcp']);
      bool hostname(String value) => value.length <= 253 && value.contains('.') && value.split('.').every(
          (label) => RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch(label));
      final server = _readText(proxy['server']);
      final serverPort = proxy['server_port'];
      if (proxy.keys.any((key) => !leafKeys.contains(key)) ||
          proxy['tag'] != 'proxy' || serverPort is! int || serverPort < 1 || serverPort > 65535 ||
          (InternetAddress.tryParse(server) == null && !hostname(server)) ||
          proxy['username'] is! String || (proxy['username'] as String).isEmpty ||
          proxy['password'] is! String || (proxy['password'] as String).isEmpty ||
          proxy['quic'] != false || uot.length != 1 || uot['enabled'] != false ||
          tls.length != 2 || tls['enabled'] != true || !hostname(_readText(tls['server_name']))) {
        throw const FormatException();
      }
      final tags = <String>{};
      for (final outbound in outbounds) {
        if (!tags.add(_readText(outbound['tag'])) || outbound.containsKey('detour') ||
            !const {'naive', 'selector', 'urltest', 'direct', 'block', 'dns'}.contains(outbound['type'])) {
          throw const FormatException();
        }
      }
    } on Object {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }
  }

  Future<_ManagedManifestEnvelope> _decodeManagedManifestResponse(Map<String, dynamic> response, {
    required _StoredBootstrapState state, required HostPlatform hostPlatform, required RouteMode routeMode,
    required List<String> selectedApps, required String normalizedPreferredNode, required String preferredVariantId,
    required String path, required DateTime verifiedAt, HttpClient? client, bool offline = false,
    String tcpFallbackFromRevision = '', Set<RuntimeTransportFeature> runtimeFeatures = const {},
    String? coreRelease, String selectedCandidateRef = '', String preferredCountryCode = '',
  }) async {
    final transportCatalog = response.containsKey('transport_catalog')
        ? decodeManagedTransportCatalog(response['transport_catalog'], platform: hostPlatform,
            clientRelease: _managedCatalogClientRelease, runtimeFeatures: runtimeFeatures,
            coreRelease: coreRelease, requestedNodeCode: normalizedPreferredNode,
            requestedCandidateRef: selectedCandidateRef)
        : null;
    if (transportCatalog?.candidates.any((candidate) =>
        const {'dnstt', 'slipstream', 'mts', 'vk', 'avito'}.contains(candidate.transport) || candidate.protocol == 'naive') == true) {
      _requirePremiumTransportAccess(response['access']);
    }
    if (selectedCandidateRef.isNotEmpty && transportCatalog == null) {
      throw const TransportManifestFailure('transport_catalog_selection_mismatch');
    }
    if (preferredCountryCode.isNotEmpty &&
        (transportCatalog == null || (transportCatalog.selected.warpMode != 'warp_direct' &&
          transportCatalog.selected.nodeCountryCode(
            transportCatalog.candidates) != preferredCountryCode))) {
      throw const TransportManifestFailure('transport_catalog_selection_mismatch');
    }
    if (transportCatalog != null &&
        (transportCatalog.revision != _readText(response['profile_revision']) ||
         transportCatalog.selected.profileRef != _readText(response['transport_profile']))) {
      throw const TransportManifestFailure('transport_catalog_profile_mismatch');
    }

    if (tcpFallbackFromRevision.isNotEmpty &&
        (_readText(response['transport_profile']) !=
                'legacy_reality_fallback' ||
            _readText(response['profile_revision']) !=
                '$tcpFallbackFromRevision:fallback:legacy_reality_fallback')) {
      throw const BootstrapFailure(
        'Сервер не подтвердил резервное подключение. Попробуй ещё раз позже.',
        apiFailureKind: 'profile_fallback_mismatch',
      );
    }
    final configFormat = _readText(response['config_format']);
    if (configFormat != 'singbox-json') {
      throw const BootstrapFailure(
        'Не удалось прочитать формат настроек VPN. Проверь обновления приложения и попробуй снова.',
        apiFailureKind: 'config_format',
      );
    }

    final configPayload = response['config_payload'];
    if (configPayload == null) {
      throw const BootstrapFailure(
        'Сервис прислал неполные настройки VPN. Попробуй подключиться ещё раз.',
        apiFailureKind: 'config_payload_missing',
      );
    }
    void validateMaterial(TransportCandidate? candidate, String kind, String format, Object? raw) {
      if (format != 'singbox-json' || raw == null) {
        throw const TransportManifestFailure('transport_catalog_profile_mismatch');
      }
      if (candidate != null && (candidate.protocol, candidate.transport, candidate.protection) != switch (kind) {
        'reality' => ('vless', 'tcp', 'reality'),
        'grpc' => ('vless', 'grpc', 'tls'),
        'xhttp' => ('vless', 'xhttp', candidate.protection),
        'dnstt' => ('vless', 'dnstt', 'noise'),
        'mts' => ('vless', 'mts', 'noise'),
        'avito' => ('vless', 'avito', 'openflux'),
        'vk' || 'mtslink' || 'ktalk' => ('vless', kind, 'reality'),
        'slipstream' => ('vless', 'slipstream', 'tls'),
        'naive' => ('naive', 'h2', 'tls'),
        'awg31' => ('awg', 'udp', 'awg31'),
        'hysteria2' => ('hysteria2', 'udp', 'tls'),
        'bitrix' => ('hysteria2', 'bitrix', 'tls'),
        'vk_teams' || 'yandex_board' || 'bitrix_board' => ('hysteria2', kind, 'tls'),
        'warp_direct' => ('warp', 'udp', 'warp'),
        _ => ('', '', ''),
      }) {
        throw const TransportManifestFailure('transport_catalog_profile_mismatch');
      }
      final config = _decodeManagedConfig(raw);
      _validateDnsttMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateMtsMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateAvitoMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateRoomMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateVkMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateSlipstreamMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      _validateNaiveMaterial(config, candidate, response['access'], runtimeFeatures, kind: kind);
      if (candidate?.warpMode == 'warp_direct') {
        try {
          validatePokrovDirectWarpProfile(config);
        } on Object {
          throw const TransportManifestFailure('transport_catalog_profile_mismatch');
        }
      }
      if (candidate?.transport == 'xhttp') {
        try {
          final graph = (config['outbounds'] as List).map(_readMap).toList();
          final ingressTags = graph.map((outbound) => _readText(outbound['detour']))
              .where((tag) => tag.isNotEmpty).toSet();
          final outbounds = graph.where((outbound) => outbound['type'] == 'vless' &&
              !ingressTags.contains(_readText(outbound['tag']))).toList();
          if (outbounds.isEmpty) throw const FormatException();
          for (final outbound in outbounds) {
            final tls = _readMap(outbound['tls']);
            final transport = _readMap(outbound['transport']);
            final reality = _readMap(tls['reality'])['enabled'] == true;
            if (tls['enabled'] != true ||
                (reality ? 'reality' : 'tls') != candidate!.protection ||
                transport['type'] != 'xhttp' ||
                !const {'stream-one', 'stream-up', 'packet-up'}.contains(transport['mode']) ||
                _readText(outbound['flow']).isNotEmpty ||
                (reality && (_readMap(tls['utls'])['enabled'] != true ||
                    tls['alpn'] is! List || (tls['alpn'] as List).firstOrNull != 'h2'))) {
              throw const FormatException();
            }
          }
        } on Object {
          throw const TransportManifestFailure('transport_catalog_profile_mismatch');
        }
      }
    }
    validateMaterial(transportCatalog?.selected, _readText(response['transport_kind']), configFormat, configPayload);
    final provisioning = _readMap(response['provisioning']);
    final provisioningReady = _readBool(provisioning['sync_ok']) ||
        _readText(provisioning['status']) == 'ready';
    if (!provisioningReady) {
      throw const BootstrapFailure(
        'POKROV еще завершает первый запуск. Попробуй через минуту.',
        operationalCode: 'API-011',
      );
    }
    final supportContext = _readMap(response['support_context']);
    final warpPolicy = WarpRuntimePolicy.tryParse(
      response['warp_policy'] ??
          _readMap(response['client_policy'])['warp_policy'],
    );
    var smartConnect = SmartConnectProfile.tryParse(
      response['smart_connect'],
    );
    if (transportCatalog != null && smartConnect != null) {
      final nodes = transportCatalog.candidates.map((candidate) => candidate.nodeCode).toSet();
      final previous = smartConnect;
      smartConnect = SmartConnectProfile(eligible: previous.eligible,
        fallbackRequired: previous.fallbackRequired, shortlistReason: previous.shortlistReason,
        shortlistLimit: previous.shortlistLimit, shortlistRevision: previous.shortlistRevision,
        transportProfile: previous.transportProfile, profileRevision: previous.profileRevision,
        fallbackOrder: previous.fallbackOrder, stickiness: previous.stickiness,
        shortlist: previous.shortlist.where((node) => nodes.contains(node.code)).toList(growable: false));
    }
    final isOwnedTransportLab = _ownedTransportLabProfiles.contains(
      _readText(response['transport_profile']).trim().toLowerCase(),
    );
    final effectiveSmartConnect = isOwnedTransportLab && transportCatalog == null
        ? null : smartConnect;
    final effectivePreferredNode = isOwnedTransportLab || transportCatalog != null
        ? '' : normalizedPreferredNode;
    final clientRuleSetCatalog = offline ? _ClientRuleSetCatalog.empty
        : await _ensureAllExceptRuRuleSetCatalog(hostPlatform: hostPlatform, routeMode: routeMode, client: client!);

    final fallbackOrder = response['fallback_order'];
    final reportedAsn = _readText(_readMap(response['access_network'])['asn']);
    final accessNetworkAsn = RegExp(r'^AS[0-9]{1,10}$').hasMatch(reportedAsn)
        ? reportedAsn : '';
    final tcpFallbackRevision =
        isOwnedTransportLab &&
            fallbackOrder is List &&
            fallbackOrder.contains('legacy_reality_fallback')
        ? _readText(response['profile_revision'])
        : '';
    final youtubeBoost = offline ? const <Map<String, dynamic>>[] : _youtubeBoostOutbounds(
        response['youtube_boost_material'], transportCatalog, hostPlatform, runtimeFeatures, coreRelease);
    Future<ManagedProfilePayload> materialize(Object raw, String kind, TransportCandidate? candidate,
        {String materialRef = ''}) async => ManagedProfilePayload(
      cacheEntryId: ManagedProfileCache.newEntryId(),
      accessExpiresAt: _profileExpiry(_readMap(response['access']), candidate),
      accessNetworkAsn: accessNetworkAsn,
      disableMemoryLimit: hostPlatform == HostPlatform.windows,
      tcpFallbackFromRevision: candidate == null || candidate.candidateRef == transportCatalog?.selectedCandidateRef
          ? tcpFallbackRevision : '',
      source: RuntimeProfileSource(
        revision: _readText(response['profile_revision']),
        origin: RuntimeProfileSourceOrigin.managedManifest,
        protocol: switch (kind) {
          'awg2' => 'awg2', 'awg31' => 'awg31',
          'hysteria2' || 'bitrix' || 'vk_teams' || 'yandex_board' || 'bitrix_board' => 'hysteria2',
          'warp_direct' => 'warp',
          'naive' => 'naive',
          'reality' || 'grpc' || 'xhttp' || 'ru_bridge' || 'dnstt' || 'slipstream' || 'mts' || 'vk' || 'avito' || 'mtslink' || 'ktalk' => 'vless',
          _ => 'unknown',
        },
      ),
      profileName: _profileName(
        hostPlatform: hostPlatform,
        profileRevision: _readText(response['profile_revision']),
      ),
      configPayload: await _materializeRuntimeConfig(
        rawConfigPayload:
            raw is String ? raw : jsonEncode(raw),
        hostPlatform: hostPlatform,
        routeMode: routeMode,
        selectedApps: selectedApps,
        preferredNodeCode: candidate?.bridgeId != null ? candidate!.nodeCode : effectivePreferredNode,
        preferredVariantId:
            candidate?.bridgeId ?? (effectivePreferredNode.isEmpty ? 'direct' : preferredVariantId),
        smartConnect: effectiveSmartConnect,
        supportContext: supportContext,
        clientRuleSetCatalog: clientRuleSetCatalog,
        directWarp: candidate?.warpMode == 'warp_direct',
      ),
      materializedForRuntime: true,
      routeMode: routeMode,
      youtubeBoostOutbounds: youtubeBoost,
      smartConnect: effectiveSmartConnect,
      transportCatalog: transportCatalog,
      resolvedNodeCode: candidate?.nodeCode ?? effectivePreferredNode,
      materialCandidateRef: materialRef,
      warpPolicy: candidate?.warpMode == 'warp_direct'
          ? pokrovDirectWarpPolicy(state.installId).withUserConsent(warpPolicy.userConsented)
          : warpPolicy,
      freeProfileAccess: FreeProfileAccess.tryParse(
        access: response['access'],
        freeCaps: response['free_caps'],
      ),
    );

    final supplied = response['candidate_materials'];
    final bundled = <String, ManagedProfilePayload>{};
    final ManagedProfilePayload payload;
    if (response.containsKey('candidate_materials')) {
      final materialLimit = 6 + runtimeFeatures.intersection(_additionalCatalogFeatures).length;
      if (transportCatalog == null || supplied is! List || supplied.isEmpty || supplied.length > materialLimit) {
        throw const TransportManifestFailure('transport_catalog_materials_mismatch');
      }
      for (final value in supplied) {
        final row = _readMap(value);
        final ref = _readText(row['candidate_ref']);
        final admitted = transportCatalog.candidates.where((candidate) => candidate.candidateRef == ref).firstOrNull;
        if (admitted == null || bundled.containsKey(ref) ||
            (bundled.isEmpty && ref != transportCatalog.selectedCandidateRef) ||
            (preferredCountryCode.isNotEmpty && admitted.warpMode != 'warp_direct' && admitted.nodeCountryCode(
                transportCatalog.candidates) != preferredCountryCode)) {
          throw const TransportManifestFailure('transport_catalog_materials_mismatch');
        }
        final kind = _readText(row['transport_kind']);
        final raw = row['config_payload'];
        validateMaterial(admitted, kind, _readText(row['config_format']), raw);
        bundled[ref] = await materialize(raw!, kind, admitted, materialRef: ref);
      }
      payload = bundled[transportCatalog.selectedCandidateRef]!.copyWith(candidateMaterials: bundled);
    } else {
      payload = await materialize(configPayload, _readText(response['transport_kind']), transportCatalog?.selected);
    }

    return _ManagedManifestEnvelope(
      payload: payload,
      response: response,
      verifiedAt: verifiedAt,
      profileRevision: _readText(response['profile_revision']),
      managedManifestPath: path,
    );
  }
}
