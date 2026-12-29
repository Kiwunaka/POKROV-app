import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/client_routing_preferences.dart';
import 'package:pokrov_app_shell/routing_catalog_contract.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

const _unsupportedUrls = [
  'https://dns.example/dns-query?profile=test',
  'https://dns.example/dns-query?',
  'https://dns.example/dns-query#profile',
  'https://dns.example/dns-query#',
];

PokrovRoutingPreferences _storedDns(String url,
        {PokrovDnsTransport transport = PokrovDnsTransport.vpn}) =>
    PokrovRoutingPreferences.fromJson({
      'dnsPreset': 'custom',
      'dnsTransport': transport.name,
      'customDnsUrl': url,
    });

ManagedProfilePayload _profile({RouteMode mode = RouteMode.fullTunnel}) =>
    ManagedProfilePayload(
      profileName: 'fixture',
      routeMode: mode,
      configPayload: jsonEncode({
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'vless', 'tag': 'proxy'},
        ],
        'route': {'final': 'proxy', 'rules': []},
        'dns': {
          'servers': [
            {
              'tag': 'dns-remote',
              'address': 'https://1.1.1.1/dns-query',
              'detour': 'proxy',
            },
            {'tag': 'dns-direct', 'address': 'local', 'detour': 'direct'},
          ],
          'final': 'dns-remote',
        },
      }),
    );

Map _dnsConfig(PokrovRoutingPreferences preferences, HostPlatform platform,
        {RouteMode mode = RouteMode.fullTunnel}) =>
    (jsonDecode(applyPokrovRoutingPreferences(_profile(mode: mode), preferences,
            hostPlatform: platform)
        .configPayload) as Map)['dns'] as Map;

void main() {
  test('LAN migrates empty defaults, preserves opt-out and never widens a broken list', () {
    final migrated = PokrovRoutingPreferences.fromJson({
      'lanScopeEnabled': false, 'lanSubnets': [],
    });
    expect(migrated.allowLan, isTrue);
    final off = migrated.copyWith(allowLan: false);
    expect(PokrovRoutingPreferences.fromJson(off.toJson()).effectiveLanSubnets, isEmpty);
    for (final entry in ['192.168.1.0/24', '0.0.0.0/0']) {
      expect(PokrovRoutingPreferences.fromJson({
        'lanScopeEnabled': false, 'lanSubnets': [entry],
      }).effectiveLanSubnets, isEmpty);
    }
    expect(PokrovRoutingPreferences.fromJson({
      'lanScopeEnabled': true, 'lanSubnets': ['8.8.8.8/32'],
    }).effectiveLanSubnets, isEmpty);
  });

  test('default LAN permits private peers and discovery after DNS interception', () {
    for (final platform in [HostPlatform.windows, HostPlatform.android]) {
      for (final enabled in [true, false]) {
        const defaults = PokrovRoutingPreferences.defaults();
        final profile = applyPokrovRoutingPreferences(_profile(),
            enabled ? defaults : defaults.copyWith(allowLan: false), hostPlatform: platform);
        final config = jsonDecode(profile.configPayload);
        final rules = (config['route']['rules'] as List).cast<Map>();
        expect(config['route']['final'], 'proxy');
        final direct = rules.indexWhere((r) => r['outbound'] == 'direct' && r['ip_cidr'] != null);
        if (!enabled) {
          expect(profile.lanSubnets, isEmpty);
          expect(direct, -1);
          continue;
        }
        expect(profile.lanSubnets, unorderedEquals([
          '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7', 'fe80::/10',
          '224.0.0.251/32', 'ff02::fb/128', '239.255.255.250/32', 'ff02::c/128',
          '255.255.255.255/32',
        ]));
        expect(rules[direct]['ip_cidr'], profile.lanSubnets);
        expect(rules.take(direct).any((r) => r['port'] == 53 && r['action'] == 'hijack-dns'), isTrue);
        expect(rules[direct + 1]['action'], 'reject');
        expect((config['dns']['rules'] as List).any((r) => r['ip_cidr'] != null), isFalse);
      }
    }
  });

  test('Windows owned DNS replaces public and direct resolvers', () {
    final dns = _dnsConfig(
      _storedDns('https://1.1.1.1/dns-query', transport: PokrovDnsTransport.direct),
      HostPlatform.windows,
    );
    expect(dns['final'], 'pokrov-owned-dns');
    final servers = (dns['servers'] as List).cast<Map>();
    for (final server in servers) {
      expect(server['type'], 'tls');
      expect(server['server'],
          const String.fromEnvironment('POKROV_WINDOWS_DNS_ADDRESS'));
      expect(server['server_port'], 853);
      expect(server['detour'], 'proxy');
      expect(server['tls']['server_name'],
          const String.fromEnvironment('POKROV_WINDOWS_DNS_SERVER_NAME'));
      expect(server['tls']['insecure'], isNull);
    }
  }, skip: !ownedDnsConfigured);

  test('Windows uses the selected DoH inside the VPN and bootstraps it with POKROV', () {
    final dns = _dnsConfig(PokrovRoutingPreferences.fromJson({
      'dnsPreset': 'wlrus', 'dnsTransport': 'direct',
    }), HostPlatform.windows, mode: RouteMode.selectedApps);
    final servers = (dns['servers'] as List).cast<Map>();
    final selected = servers.singleWhere((s) => s['tag'] == dns['final']);
    expect(selected['type'], 'https');
    expect(selected['server'], 'dns.wlrus.cfd');
    expect(selected['path'], '/dns-query');
    expect(selected['tls']['server_name'], selected['server']);
    final bootstrap = servers.singleWhere((s) => s['tag'] == selected['domain_resolver']);
    expect(bootstrap['type'], 'tls');
    expect(servers.map((s) => s['detour']), everyElement('proxy'));
  }, skip: !ownedDnsConfigured);

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
    Map dnsFor(ManagedProfilePayload profile, {String? version = '1.2.29',
        PokrovDnsPreset preset = PokrovDnsPreset.automatic}) =>
        jsonDecode(applyPokrovRoutingPreferences(profile,
          const PokrovRoutingPreferences.defaults().copyWith(dnsPreset: preset),
          hostPlatform: platform, coreVersion: version,
        ).configPayload)['dns'] as Map;
    Map selected(Map dns) => (dns['servers'] as List).singleWhere(
        (server) => server['tag'] == dns['final']) as Map;

    test('${platform.name} protects legacy DNS without changing local rules or rejection', () {
      final p = _profile(mode: RouteMode.allExceptRu);
      final raw = jsonDecode(p.configPayload);
      raw['dns'] = {
        'servers': [
          {'tag': 'bootstrap', 'address': 'local', 'detour': 'direct'},
          {'tag': 'google', 'address': '8.8.8.8', 'detour': 'proxy'},
          {'tag': 'blocked', 'address': 'rcode://refused'},
          {'tag': 'pokrov-smart-access-dns-test', 'type': 'https',
            'server': '192.0.2.12', 'path': '/custom', 'tls': {'enabled': true, 'server_name': 'service.example'}},
        ],
        'rules': [
          {'domain': ['blocked.example'], 'server': 'blocked'},
          {'domain_suffix': ['ru'], 'server': 'bootstrap'},
        ],
        'final': 'google',
      };
      final profile = p.copyWith(configPayload: jsonEncode(raw));
      final dns = dnsFor(profile, version: 'v1.2.29');
      final server = selected(dns);
      expect(server['type'], 'tls');
      expect(server['server_port'], 853);
      expect(server['detour'], 'proxy');
      expect(server['tls']['enabled'], isTrue);
      expect(server['tls']['insecure'], isNull);
      expect(server['domain_resolver'], isNull);
      expect(server['pokrov_quad9_fallback'], isTrue);
      expect(dns['rules'][0]['rcode'], 'REFUSED');
      expect(dns['rules'][1]['server'], 'bootstrap');
      final bootstrap = (dns['servers'] as List).first;
      expect(bootstrap['type'], platform == HostPlatform.android ? 'local' : 'tls');
      expect((dns['servers'] as List).singleWhere((s) => s['tag'] == 'pokrov-smart-access-dns-test'),
          raw['dns']['servers'][3]);
      for (final version in ['1.2.28', null, 'broken']) {
        expect(selected(dnsFor(profile, version: version)).containsKey('pokrov_quad9_fallback'), isFalse);
      }
    }, skip: !ownedDnsConfigured);

    test('${platform.name} manual Quad9 and WARP exits have no DNS bootstrap dependency', () {
      final dns = dnsFor(_profile(), preset: PokrovDnsPreset.quad9);
      final direct = selected(dns);
      expect(direct['server'], '9.9.9.9');
      expect(direct['type'], 'https');
      expect(direct['tls'], {'enabled': true, 'server_name': 'dns.quad9.net'});
      expect(direct['detour'], 'proxy');
      expect(direct['domain_resolver'], isNull);
      expect(direct['pokrov_quad9_fallback'], isNull);
      for (final mode in ['warp_direct', 'warp_over_proxy', 'proxy_over_warp']) {
        final policy = WarpRuntimePolicy.clientLocalDefault.copyWith(mode: mode, userConsented: true);
        final server = selected(dnsFor(_profile().copyWith(warpPolicy: policy)));
        expect(server['type'], mode == 'proxy_over_warp' ? 'tls' : 'https');
        expect(server['domain_resolver'], isNull);
        if (mode != 'proxy_over_warp') expect(server['server'], '9.9.9.9');
      }
    }, skip: !ownedDnsConfigured);

    test('${platform.name} keeps AWG bound to the platform resolver', () {
      final p = _profile();
      final raw = jsonDecode(p.configPayload);
      raw['outbounds'].removeLast();
      raw['endpoints'] = [{'type': 'awg', 'tag': 'proxy',
        'domain_resolver': {'server': 'dns-remote', 'strategy': 'ipv4_only'}}];
      raw['dns']['servers'][0]['address'] = '10.70.0.1';
      final config = jsonDecode(applyPokrovRoutingPreferences(
          p.copyWith(configPayload: jsonEncode(raw)), const PokrovRoutingPreferences.defaults(),
          hostPlatform: platform, coreVersion: '1.2.29').configPayload);
      final dns = config['dns'] as Map;
      final bound = config['endpoints'][0]['domain_resolver']['server'];
      final peer = (dns['servers'] as List).singleWhere((s) => s['tag'] == bound);
      final answer = selected(dns);
      expect(answer['detour'], 'proxy');
      expect(peer, {...answer, 'tag': bound});
      if (platform == HostPlatform.windows) {
        expect(dns['final'], 'pokrov-owned-dns');
        expect(answer['type'], 'tls');
        expect(answer['server_port'], 853);
        expect(answer['pokrov_quad9_fallback'], isTrue);
      } else {
        expect(answer['server'], '10.70.0.1');
        expect(answer.containsKey('pokrov_quad9_fallback'), isFalse);
      }
    }, skip: !ownedDnsConfigured);
  }

  test('Candidate probing keeps the whitelist carrier resolver', () {
    final mts = TransportCandidate(
      candidateRef: 'nl:mts_vless', profileRef: 'mts_vless', nodeCode: 'nl',
      countryCode: 'NL', protocol: 'vless', transport: 'mts', protection: 'noise',
      priority: 0, network: 'tcp', flow: '', minimumClientRelease: '2.0.6',
      minimumCoreRelease: null, platforms: {HostPlatform.windows}, requiredFeatures: {},
    );
    final payload = ManagedProfilePayload(
      profileName: 'fixture', configPayload: _profile().configPayload,
      transportCatalog: TransportCandidateCatalog(revision: 'current',
        selectedCandidateRef: mts.candidateRef, candidates: [mts]),
      materialCandidateRef: mts.candidateRef,
    );
    for (final platform in [HostPlatform.windows, HostPlatform.android]) {
      expect(applyManagedTunnelDns(payload, hostPlatform: platform,
          coreVersion: '1.2.29', preset: PokrovDnsPreset.automatic), same(payload));
    }
  });

  test('Windows owned DNS keeps all three proof hosts on the app tunnel', () {
    final profile = applyPokrovRoutingPreferences(
      _profile(mode: RouteMode.selectedApps),
      const PokrovRoutingPreferences.defaults(),
      hostPlatform: HostPlatform.windows,
    );
    final config = jsonDecode(profile.configPayload) as Map;
    final rules = (config['route']['rules'] as List).cast<Map>();
    final probe = rules.singleWhere((rule) =>
        (rule['process_name'] as List?)?.contains('pokrov_service.exe') == true);
    expect(probe['domain'], ['api.pokrov.space', 'birch.portal-privacy.online', 'sequoia.portal-privacy.online']);
    expect(probe['outbound'], 'proxy');
  }, skip: !ownedDnsConfigured);

  test('Windows owned DNS rejects a cached profile with a named VPN peer', () {
    final profile = _profile();
    final config = jsonDecode(profile.configPayload) as Map;
    (config['outbounds'] as List).last['server'] = 'peer.example';
    expect(
      () => applyManagedTunnelDns(profile.copyWith(configPayload: jsonEncode(config)),
          hostPlatform: HostPlatform.windows, coreVersion: '1.2.29', preset: PokrovDnsPreset.automatic),
      throwsA(isA<RoutingCatalogFailure>().having(
        (failure) => failure.code, 'code', 'windows_peer_address_unavailable',
      )),
    );
  }, skip: !ownedDnsConfigured);

  test('YouTube prefers BOOST even with a manual US exit and never changes other traffic', () {
    TransportCandidate candidate(String node, {String protocol = 'vless'}) => TransportCandidate(
        candidateRef: node, profileRef: node, nodeCode: node, countryCode: node == 'xb' ? 'DE' : 'US',
        protocol: protocol, transport: 'tcp', protection: 'reality', priority: 0, network: 'tcp', flow: '',
        minimumClientRelease: '', minimumCoreRelease: null, platforms: {HostPlatform.android, HostPlatform.windows},
        requiredFeatures: {});
    final catalog = TransportCandidateCatalog(revision: 'current', selectedCandidateRef: 'us',
        candidates: [candidate('us'), candidate('hy', protocol: 'hysteria2'), candidate('xb'),
          candidate('awg', protocol: 'awg'), candidate('naive', protocol: 'naive')]);
    final firstRule = {'domain_suffix': ['ytimg.com'], 'outbound': 'direct'};
    const boost = {'type': 'vless', 'server': '192.0.2.90', 'server_port': 443, 'tls': {'enabled': true}};
    ManagedProfilePayload profile(String ref, {bool granted = true, bool bridge = false}) {
      final protocol = catalog.candidates.singleWhere((c) => c.candidateRef == ref).protocol;
      return ManagedProfilePayload(profileName: 'fixture',
        transportCatalog: catalog, materialCandidateRef: ref,
        youtubeBoostOutbounds: granted ? [
          if (bridge) {...boost, 'server': '192.0.2.91'}, boost,
        ] : const [],
        configPayload: jsonEncode({
          'outbounds': [
            if (ref != 'awg') {'tag': 'vpn', 'type': protocol,
              'tls': {'enabled': true}, 'server': '$ref.example', 'server_port': 443},
            {'tag': 'direct', 'type': 'direct'},
          ],
          if (ref == 'awg') 'endpoints': [{'tag': 'vpn', 'type': 'awg'}],
          'route': {'final': 'vpn', 'rules': [firstRule,
            {'process_name': ['chrome.exe'], 'outbound': 'vpn'},
            {'domain': ['www.youtube.com'], 'pokrov_catalog_window': {'service_id': 'youtube'},
              'action': 'route', 'outbound': 'vpn'},
            {'domain': ['discord.com'], 'pokrov_catalog_window': {'service_id': 'discord'},
              'action': 'route', 'outbound': 'vpn'}]},
        }));
    }
    for (final choice in ['us', 'hy', 'awg', 'naive']) {
      final base = profile(choice);
      final output = applyPokrovYouTubeFailover(base);
      final manual = jsonDecode(output.configPayload);
      final routes = manual['route']['rules'] as List;
      expect(manual['route']['final'], 'vpn');
      expect(routes.first, firstRule);
      expect(routes[1]['rules'][0], {'process_name': ['chrome.exe']});
      expect(routes.last['domain_suffix'], contains('googlevideo.com'));
      expect(routes.last['domain_suffix'], isNot(contains('google.com')));
      expect(routes.last['port'], 443);
      final signed = routes.singleWhere((r) =>
          r['pokrov_catalog_window']?['service_id'] == 'youtube' && r['action'] == 'route');
      expect(signed['outbound'], 'pokrov-youtube');
      expect(signed['domain'], ['www.youtube.com']);
      expect(routes.singleWhere((r) => r['pokrov_catalog_window']?['service_id'] == 'discord')['outbound'], 'vpn');
      expect(routes.any((r) => r['action'] == 'reject'), choice == 'naive');
      expect(manual['outbounds'].last['outbounds'], ['pokrov-youtube-boost', 'vpn']);
      expect(applyPokrovYouTubeFailover(output), same(output));
    }
    final via = jsonDecode(applyPokrovYouTubeFailover(profile('us', bridge: true)).configPayload);
    final byTag = {for (final row in via['outbounds']) row['tag']: row};
    expect(byTag['pokrov-youtube-boost']['detour'], 'pokrov-youtube-boost-bridge');
    expect(byTag['pokrov-youtube-boost-bridge']['server'], '192.0.2.91');
    expect(byTag['vpn']['detour'], isNull);
    final noGrant = profile('us', granted: false).copyWith(candidateMaterials: {'xb': profile('xb')});
    expect(applyPokrovYouTubeFailover(noGrant), same(noGrant));
    final selectedBoost = profile('xb');
    expect(applyPokrovYouTubeFailover(selectedBoost), same(selectedBoost));

    final warp = profile('us').copyWith(warpPolicy:
        WarpRuntimePolicy.clientLocalDefault.copyWith(mode: 'warp_over_proxy', userConsented: true));
    expect(applyPokrovYouTubeFailover(warp, coreVersion: '1.2.26'), same(warp));
    final viaWarp = jsonDecode(applyPokrovYouTubeFailover(warp, coreVersion: '1.2.27').configPayload);
    expect(viaWarp['outbounds'].last['outbounds'], ['pokrov-youtube-boost', 'pokrov-warp']);
  });
  test('connection helper selection survives saved preferences', () {
    final helper = const PokrovRoutingPreferences.defaults().copyWith(connectionHelper: WarpRuntimeTransport.masqueH2);
    expect(PokrovRoutingPreferences.fromJson(Map<String, dynamic>.from(helper.toJson())).connectionHelper, WarpRuntimeTransport.masqueH2);
  });

  test('local DPI defaults to auto but preserves a saved opt-out', () {
    expect(const PokrovRoutingPreferences.defaults().localDpiEnabled, isTrue);
    expect(PokrovRoutingPreferences.fromJson({}).localDpiEnabled, isTrue);
    final optedOut = PokrovRoutingPreferences.fromJson({'localDpiEnabled': false});
    expect(optedOut.localDpiEnabled, isFalse);
    expect(PokrovRoutingPreferences.fromJson(optedOut.toJson()).localDpiEnabled, isFalse);
  });

  test('Android permits only selected LAN before rejecting other private addresses', () {
    for (final enabled in [true, false]) {
      final profile = applyPokrovRoutingPreferences(_profile(mode: RouteMode.fullTunnel),
          const PokrovRoutingPreferences.defaults().copyWith(
            allowLan: enabled, lanSubnets: ['192.168.3.97/32']),
          hostPlatform: HostPlatform.android);
      final rules = (jsonDecode(profile.configPayload)['route']['rules'] as List).cast<Map>();
      final lan = rules.indexWhere((r) => r['ip_cidr']?.contains('192.168.3.97/32') == true &&
          r['outbound'] == 'direct');
      final block = rules.indexWhere((r) => r['ip_is_private'] == true && r['action'] == 'reject');
      expect(block, greaterThanOrEqualTo(0));
      expect(lan, enabled ? inInclusiveRange(0, block - 1) : equals(-1));
    }
  });

  test('Full ignores saved Internet Direct rules and keeps them for Smart Safe', () {
    final preferences = const PokrovRoutingPreferences.defaults().copyWith(
      overrides: [
        PokrovRouteOverride.tryCreate(value: 'youtube.com', action: PokrovRouteAction.direct)!,
        PokrovRouteOverride.tryCreate(value: 'example.org', action: PokrovRouteAction.vpn)!,
      ],
      purposeRoutes: {PokrovPurposeRoute.ruDirect},
      allowLan: true, lanSubnets: ['10.20.0.0/16'],
      dnsPreset: PokrovDnsPreset.cloudflare, dnsTransport: PokrovDnsTransport.direct,
    );
    Map config(RouteMode mode) => jsonDecode(applyPokrovRoutingPreferences(
      _profile(mode: mode), preferences, hostPlatform: HostPlatform.android).configPayload) as Map;
    List<Map> rules(Map value) => (value['route']['rules'] as List).cast<Map>();
    final full = config(RouteMode.fullTunnel);
    final smart = config(RouteMode.allExceptRu);
    expect(rules(full).any((rule) => rule['domain_suffix']?.contains('youtube.com') == true), isFalse);
    expect(rules(full).any((rule) => rule['domain_suffix']?.contains('ru') == true), isFalse);
    expect(rules(full).any((rule) => rule['domain_suffix']?.contains('example.org') == true &&
        rule['outbound'] == 'proxy'), isTrue);
    expect(rules(full).any((rule) => rule['ip_cidr']?.contains('10.20.0.0/16') == true &&
        rule['outbound'] == 'direct'), isTrue);
    expect(rules(smart).any((rule) => rule['domain_suffix']?.contains('youtube.com') == true &&
        rule['outbound'] == 'direct'), isTrue);
    expect(rules(smart).any((rule) => rule['domain_suffix']?.contains('ru') == true &&
        rule['outbound'] == 'direct'), isTrue);
    final fullDns = full['dns'] as Map;
    final fullResolver = (fullDns['servers'] as List).cast<Map>()
        .singleWhere((server) => server['tag'] == fullDns['final']);
    expect(fullResolver['detour'], 'proxy');
    final smartDns = smart['dns'] as Map;
    final smartResolver = (smartDns['servers'] as List).cast<Map>()
        .singleWhere((server) => server['tag'] == smartDns['final']);
    expect(smartResolver['detour'], isNull);
    expect(explainPokrovRouteDecision(destination: 'youtube.com', preferences: preferences,
        fallbackMode: RouteMode.fullTunnel).action, PokrovRouteAction.vpn);
    expect(explainPokrovRouteDecision(destination: 'youtube.com', preferences: preferences,
        fallbackMode: RouteMode.allExceptRu).action, PokrovRouteAction.direct);
    PokrovRouteAction? windowsRoute(String host) => explainPokrovRouteDecision(
      destination: host, preferences: preferences, fallbackMode: RouteMode.fullTunnel,
      hostPlatform: HostPlatform.windows,
    ).action;
    expect(windowsRoute('cache1.steamcontent.com'), PokrovRouteAction.direct);
    expect(windowsRoute('steamserver.net'), PokrovRouteAction.vpn);
    expect(preferences.dnsTransport, PokrovDnsTransport.direct);
    expect(preferences.overrides.first.action, PokrovRouteAction.direct);
  });

  test('saved custom DoH query and fragment remain editable but are not used',
      () {
    for (final url in _unsupportedUrls) {
      final preferences = _storedDns(url);
      expect(preferences.dnsPreset, PokrovDnsPreset.custom);
      expect(preferences.customDnsUrl, url);
      expect(preferences.effectiveDnsAddress, isNull, reason: url);
      expect(preferences.customDnsError, isNotNull);
      expect(preferences.effectiveDnsTransport, PokrovDnsTransport.vpn);
      final restored = PokrovRoutingPreferences.fromJson(preferences.toJson());
      expect(restored.customDnsUrl, url);
      expect(restored.effectiveDnsAddress, isNull);
    }
  });

  test('unsupported custom DoH keeps complete profile DNS for VPN and Direct',
      () {
    for (final platform in [HostPlatform.android, HostPlatform.windows]) {
      final expected =
          _dnsConfig(const PokrovRoutingPreferences.defaults(), platform);
      for (final transport in PokrovDnsTransport.values) {
        for (final url in _unsupportedUrls) {
          final actual =
              _dnsConfig(_storedDns(url, transport: transport), platform);
          expect(actual, expected,
              reason: '${platform.name}/${transport.name}: $url');
          expect(actual['final'], platform == HostPlatform.windows && ownedDnsConfigured
              ? 'pokrov-owned-dns' : 'dns-remote');
          expect(
              (actual['servers'] as List)
                  .cast<Map>()
                  .any((server) => server['tag'] == 'pokrov-user-dns'),
              isFalse);
        }
      }
    }
  });

  test('ordinary custom DoH retains host, port and resolver path', () {
    for (final url in [
      'https://dns.example/dns-query',
      'https://dns.example:8443/account/path',
      'https://1.1.1.1/dns-query',
      'https://[2606:4700:4700::1111]/dns-query',
    ]) {
      final preferences = _storedDns(url, transport: PokrovDnsTransport.direct);
      expect(preferences.effectiveDnsAddress, url);
      expect(preferences.customDnsError, isNull);
      final uri = Uri.parse(url);
      final dns = _dnsConfig(preferences, HostPlatform.windows);
      if (ownedDnsConfigured) {
        expect(dns['final'], 'pokrov-owned-dns');
        expect((dns['servers'] as List).map((s) => s['detour']), everyElement('proxy'));
        continue;
      }
      final custom = (dns['servers'] as List)
          .cast<Map>()
          .singleWhere((server) => server['tag'] == 'pokrov-user-dns');
      expect(custom['type'], 'https');
      expect(custom['server'], uri.host);
      expect(custom['server_port'], uri.hasPort ? uri.port : null);
      expect(custom['path'] ?? '/dns-query', uri.path);
      expect(dns['final'], 'pokrov-user-dns');
    }
  });

  test('unsupported direct custom DoH keeps Windows app-scoped DNS usable', () {
    for (final mode in [RouteMode.selectedApps, RouteMode.excludedApps]) {
      final preferences = _storedDns(_unsupportedUrls.first,
          transport: PokrovDnsTransport.direct);
      expect(
          _dnsConfig(preferences, HostPlatform.windows, mode: mode),
          _dnsConfig(
              const PokrovRoutingPreferences.defaults(), HostPlatform.windows,
              mode: mode));
      expect(preferences.effectiveDnsTransport, PokrovDnsTransport.vpn);
      expect(preferences.dnsTransport, PokrovDnsTransport.direct,
          reason:
              'retain the saved choice for correction, without applying it');
      final automatic = preferences.copyWith(
          dnsPreset: PokrovDnsPreset.automatic, customDnsUrl: '');
      expect(automatic.effectiveDnsTransport, PokrovDnsTransport.vpn);
      expect(_dnsConfig(automatic, HostPlatform.windows, mode: mode),
          _dnsConfig(const PokrovRoutingPreferences.defaults(),
              HostPlatform.windows, mode: mode));
      Map directDns() => _dnsConfig(_storedDns('https://dns.example/dns-query',
          transport: PokrovDnsTransport.direct), HostPlatform.windows, mode: mode);
      if (ownedDnsConfigured) {
        expect(directDns(), _dnsConfig(automatic, HostPlatform.windows, mode: mode));
      } else {
        expect(directDns, throwsA(isA<RoutingCatalogFailure>().having((failure) => failure.code,
            'code', 'catalog_process_dns_transport_unsupported')));
      }
    }
  });

  test('unsafe or malformed stored custom DNS keeps existing automatic default',
      () {
    for (final url in [
      'http://dns.example/dns-query',
      'https://user:password@dns.example/dns-query',
      'https://',
      'https://dns.example/${'x' * 240}',
    ]) {
      final preferences = _storedDns(url);
      expect(preferences.dnsPreset, PokrovDnsPreset.automatic);
      expect(preferences.customDnsUrl, isEmpty);
      expect(preferences.effectiveDnsAddress, isNull);
    }
  });
}
