part of '../../client_routing_preferences.dart';

const _youtubeDomains = ['youtube.com', 'youtu.be', 'googlevideo.com', 'ytimg.com',
  'youtube-nocookie.com', 'youtubei.googleapis.com', 'youtube.googleapis.com', 'yt3.ggpht.com'];
const _youtubeGroup = 'pokrov-youtube';
const _boostTag = 'pokrov-youtube-boost';
const _youtubeProxyTypes = {'vless', 'hysteria2', 'naive', 'awg', 'wireguard'};

/// Split only traffic already admitted to the chosen VPN, preserving account
/// restrictions, app exclusions, signed windows, DNS and the ordinary default.
ManagedProfilePayload applyPokrovYouTubeFailover(ManagedProfilePayload payload, {String? coreVersion}) {
  final selected = payload.materialCandidate;
  final boost = payload.youtubeBoostOutbounds;
  final warp = payload.warpPolicy;
  final warpExit = warp.canEnableRuntime && const {'warp_direct', 'warp_over_proxy'}.contains(warp.mode);
  if (selected == null || boost.isEmpty || boost.length > 2 || payload.outageProbeOnly ||
      (!warpExit && selected.nodeCode == 'xb')) return payload;
  if (warpExit) {
    // Core 1.2.27 accepts a protected WARP endpoint as the YouTube reserve.
    final version = RegExp(r'^v?(\d{1,5})\.(\d{1,5})\.(\d{1,5})(?:[+-].*)?$').firstMatch(coreVersion ?? '');
    if (version == null) return payload;
    final release = (int.parse(version[1]!), int.parse(version[2]!), int.parse(version[3]!));
    if (release case (0, _, _) || (1, < 2, _) || (1, 2, < 27)) return payload;
  }

  final config = _routingMap(jsonDecode(payload.configPayload));
  final outbounds = _routingListOfMaps(config['outbounds']);
  final endpoints = _routingListOfMaps(config['endpoints']);
  final route = _routingMap(config['route']);
  final byTag = {for (final row in [...outbounds, ...endpoints]) _routingText(row['tag']): row};
  const bridgeTag = '$_boostTag-bridge';
  if ([_youtubeGroup, _boostTag, bridgeTag].any(byTag.containsKey)) return payload;
  final vpn = _resolveProxyTag(outbounds, endpoints, route);
  if (vpn.isEmpty) return payload;
  final primary = _youtubeLeaf(byTag, vpn);
  if (!warpExit && primary == null) return payload;
  final fallback = warpExit ? 'pokrov-warp' : _routingText(primary!['tag']);
  final ordinaryTags = {vpn, if (primary != null) _routingText(primary['tag'])};
  final rules = _routingListOfMaps(route['rules']);
  final service = {'domain_suffix': _youtubeDomains, 'port': 443};
  final splitRules = <Map<String, dynamic>>[];
  void branch(Map<String, dynamic> match) {
    // A TCP-only reserve cannot replay HTTP/3. Keep the player on TLS for
    // both paths in this case, without changing UDP for other services.
    if (!warpExit && (primary?['type'] == 'naive' || primary?['network'] == 'tcp')) {
      const quic = {'network': 'udp', 'port': 443};
      splitRules.add(match['type'] == 'logical' ? {
        ...match, 'rules': [...match['rules'] as List, quic], 'action': 'reject',
      } : {...match, ...quic, 'action': 'reject'});
    }
    splitRules.add({...match, 'outbound': _youtubeGroup});
  }
  for (final rule in rules) {
    final window = rule['pokrov_catalog_window'];
    if (window is Map) {
      if (window['service_id'] == 'youtube' && !window.containsKey('lease_id') &&
          !window.containsKey('lease_group') && rule['action'] == 'route' && ordinaryTags.contains(rule['outbound'])) {
        branch(Map.of(rule)..remove('outbound'));
      } else {
        splitRules.add(rule);
      }
      continue;
    }
    if (ordinaryTags.contains(rule['outbound']) && (rule['action'] == null || rule['action'] == 'route')) {
      final predicate = Map.of(rule)..remove('outbound')..remove('action');
      branch(predicate.isEmpty ? service : {
        'type': 'logical', 'mode': 'and', 'rules': [predicate, service],
      });
    }
    splitRules.add(rule);
  }
  if (ordinaryTags.contains(route['final'])) branch(service);
  if (!splitRules.any((rule) => rule['outbound'] == _youtubeGroup)) return payload;

  // Resolver tags belong to the base profile. The inner hop remains an FQDN
  // through its bridge. Windows has already required numeric peer addresses.
  final first = Map.of(boost.first);
  if (InternetAddress.tryParse(_routingText(first['server'])) == null && (!warp.canEnableRuntime || warpExit)) {
    final resolver = _routingListOfMaps(_routingMap(config['dns'])['servers']).where((server) =>
      server['type'] == 'local' || server['address'] == 'local').firstOrNull;
    if (resolver == null || _routingText(resolver['tag']).isEmpty) return payload;
    first['domain_resolver'] = resolver['tag'];
  }
  config['route'] = {...route, 'rules': splitRules};
  config['outbounds'] = [
    ...outbounds,
    if (boost.length == 2) {...first, 'tag': bridgeTag},
    if (boost.length == 2) {...boost.last, 'tag': _boostTag, 'detour': bridgeTag}
    else {...first, 'tag': _boostTag},
    {'type': _youtubeGroup, 'tag': _youtubeGroup, 'outbounds': [_boostTag, fallback]},
  ];
  return payload.copyWith(configPayload: jsonEncode(config));
}

Map<String, dynamic>? _youtubeLeaf(Map<String, Map<String, dynamic>> byTag, String tag) {
  final seen = <String>{};
  while (seen.add(tag)) {
    final leaf = byTag[tag];
    if (leaf == null) return null;
    if (_youtubeProxyTypes.contains(leaf['type'])) return leaf;
    if (leaf['type'] != 'selector' && leaf['type'] != 'urltest') return null;
    final members = leaf['outbounds'];
    if (members is! List || members.isEmpty) return null;
    tag = _routingText(leaf['default']);
    if (tag.isEmpty) tag = _routingText(members.first);
    if (!members.contains(tag)) return null;
  }
  return null;
}
