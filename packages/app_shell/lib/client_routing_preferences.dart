import 'dart:convert';
import 'dart:io';

import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

import 'routing_catalog_contract.dart';
import 'routing_catalog_materializer.dart';
import 'routing_catalog_policy.dart';

part 'src/connection/youtube_routing.dart';

// These existing trust-file keys now pin the same resolver on both platforms.
const _ownedDnsAddress = String.fromEnvironment('POKROV_WINDOWS_DNS_ADDRESS');
const _ownedDnsServerName =
    String.fromEnvironment('POKROV_WINDOWS_DNS_SERVER_NAME');
const ownedDnsConfigured = _ownedDnsAddress != '' && _ownedDnsServerName != '';

enum PokrovPurposeRoute { video, ai, social, games, ruDirect }

enum PokrovRouteAction { vpn, direct }

enum PokrovRouteMatchType { domain, ip, subnet }

enum PokrovDnsPreset {
  automatic,
  wlrus, dnsAi, malw, geoHide, magicDns, rockBlackUs, rockBlackDe, pereval, dagami,
  quad9, comss, adguard, cloudflare, google, custom,
}

enum PokrovDnsTransport { vpn, direct }

enum PokrovWindowsConnectionMode { vpn }

enum PokrovTunStack { system, mixed, gvisor }

extension PokrovPurposeRoutePresentation on PokrovPurposeRoute {
  String get title => switch (this) {
        PokrovPurposeRoute.video => 'Видео',
        PokrovPurposeRoute.ai => 'AI-сервисы',
        PokrovPurposeRoute.social => 'Соцсети',
        PokrovPurposeRoute.games => 'Игровые сервисы',
        PokrovPurposeRoute.ruDirect => 'RU напрямую',
      };

  String get summary => switch (this) {
        PokrovPurposeRoute.video => 'Стриминг и видеохостинги через VPN.',
        PokrovPurposeRoute.ai =>
          'ChatGPT, Gemini и другие AI-сервисы через VPN.',
        PokrovPurposeRoute.social => 'Соцсети и сообщества через VPN.',
        PokrovPurposeRoute.games =>
          'Xbox, магазины и игровые сообщества через VPN.',
        PokrovPurposeRoute.ruDirect => 'Российские домены и сервисы без VPN.',
      };

}

extension PokrovDnsPresetPresentation on PokrovDnsPreset {
  String get title => switch (this) {
        PokrovDnsPreset.automatic => 'Автоматически',
        PokrovDnsPreset.wlrus => 'WLrus',
        PokrovDnsPreset.dnsAi => 'DNS-AI',
        PokrovDnsPreset.malw => 'Malw',
        PokrovDnsPreset.geoHide => 'GeoHide EU',
        PokrovDnsPreset.magicDns => 'MagicDNS',
        PokrovDnsPreset.rockBlackUs => 'RockBlack · США',
        PokrovDnsPreset.rockBlackDe => 'RockBlack · Германия',
        PokrovDnsPreset.pereval => 'Перевал',
        PokrovDnsPreset.dagami => 'Dagami',
        PokrovDnsPreset.quad9 => 'Quad9 · 9.9.9.9',
        PokrovDnsPreset.comss => 'Comss DNS',
        PokrovDnsPreset.cloudflare => 'Cloudflare',
        PokrovDnsPreset.google => 'Google',
        PokrovDnsPreset.adguard => 'AdGuard',
        PokrovDnsPreset.custom => 'Свой DoH',
      };

  String? get address => switch (this) {
        PokrovDnsPreset.automatic => null,
        PokrovDnsPreset.wlrus => 'https://dns.wlrus.cfd/dns-query',
        PokrovDnsPreset.dnsAi => 'https://cf.dns-ai.ru/dns-query',
        PokrovDnsPreset.malw => 'https://dns.malw.link/dns-query',
        PokrovDnsPreset.geoHide => 'https://eu.geohide.ru/dns-query',
        PokrovDnsPreset.magicDns => 'https://dns.magicdns.ru/dns-query',
        PokrovDnsPreset.rockBlackUs => 'https://dns.xrock.cc/dns-query',
        PokrovDnsPreset.rockBlackDe => 'https://dns2.xrock.cc/dns-query',
        PokrovDnsPreset.pereval => 'https://free.pereval.top/dns-query',
        PokrovDnsPreset.dagami => 'https://dagami.best/dns-query',
        PokrovDnsPreset.quad9 => 'https://dns.quad9.net/dns-query',
        PokrovDnsPreset.comss => 'https://dns.comss.one/dns-query',
        PokrovDnsPreset.cloudflare => 'https://1.1.1.1/dns-query',
        PokrovDnsPreset.google => 'https://dns.google/dns-query',
        PokrovDnsPreset.adguard => 'https://dns.adguard-dns.com/dns-query',
        PokrovDnsPreset.custom => null,
      };
}

extension PokrovWindowsConnectionModePresentation
    on PokrovWindowsConnectionMode {
  String get title => 'VPN через службу POKROV';

  String get summary =>
      'Защищает TCP и UDP через TUN. Приложение остаётся без повышенных прав; системную часть выполняет установленная служба.';
}

extension PokrovTunStackPresentation on PokrovTunStack {
  String get title => switch (this) {
        PokrovTunStack.system => 'System · рекомендуется',
        PokrovTunStack.mixed => 'Mixed · system TCP + gVisor UDP',
        PokrovTunStack.gvisor => 'gVisor · виртуальный стек',
      };
}

class PokrovRouteOverride {
  const PokrovRouteOverride({
    required this.id,
    required this.value,
    required this.matchType,
    required this.action,
  });

  final String id;
  final String value;
  final PokrovRouteMatchType matchType;
  final PokrovRouteAction action;

  static PokrovRouteOverride? tryCreate({
    required String value,
    required PokrovRouteAction action,
  }) {
    final normalized = _normalizeRouteMatch(value);
    if (normalized == null) {
      return null;
    }
    final rawId = '${normalized.$2.name}:${normalized.$1}:${action.name}';
    final id = base64Url.encode(utf8.encode(rawId)).replaceAll('=', '');
    return PokrovRouteOverride(
      id: id.length > 96 ? id.substring(0, 96) : id,
      value: normalized.$1,
      matchType: normalized.$2,
      action: action,
    );
  }

  factory PokrovRouteOverride.fromJson(Map<String, dynamic> json) {
    final action = PokrovRouteAction.values.firstWhere(
      (item) => item.name == _routingText(json['action']),
      orElse: () => PokrovRouteAction.vpn,
    );
    return tryCreate(value: _routingText(json['value']), action: action) ??
        const PokrovRouteOverride(
          id: '',
          value: '',
          matchType: PokrovRouteMatchType.domain,
          action: PokrovRouteAction.vpn,
        );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'value': value,
        'matchType': matchType.name,
        'action': action.name,
      };
}

class PokrovRoutingPreferences {
  const PokrovRoutingPreferences({
    required this.purposeRoutes,
    required this.overrides,
    required this.dnsPreset,
    required this.dnsTransport,
    required this.customDnsUrl,
    this.smartDnsProviderId = '',
    this.selectedCatalogServiceIds = const <String>{},
    required this.allowLan,
    this.lanSubnets = const <String>[],
    required this.trustedWifiNames,
    required this.pauseOnTrustedWifi,
    this.autoConnectOnUntrustedWifi = false,
    this.killSwitch = true,
    this.localDpiEnabled = true,
    this.connectionHelper = WarpRuntimeTransport.wireguard,
    required this.windowsConnectionMode,
    required this.tunStack,
  });

  const PokrovRoutingPreferences.defaults()
      : purposeRoutes = const <PokrovPurposeRoute>{},
        overrides = const <PokrovRouteOverride>[],
        dnsPreset = PokrovDnsPreset.automatic,
        dnsTransport = PokrovDnsTransport.vpn,
        customDnsUrl = '',
        smartDnsProviderId = '',
        selectedCatalogServiceIds = const <String>{},
        allowLan = true,
        lanSubnets = const <String>[],
        trustedWifiNames = const <String>[],
        pauseOnTrustedWifi = false,
        autoConnectOnUntrustedWifi = false,
        killSwitch = true,
        localDpiEnabled = true,
        connectionHelper = WarpRuntimeTransport.wireguard,
        windowsConnectionMode = PokrovWindowsConnectionMode.vpn,
        tunStack = PokrovTunStack.system;

  final Set<PokrovPurposeRoute> purposeRoutes;
  final List<PokrovRouteOverride> overrides;
  final PokrovDnsPreset dnsPreset;
  final PokrovDnsTransport dnsTransport;
  final String customDnsUrl;
  final String smartDnsProviderId;
  final Set<String> selectedCatalogServiceIds;
  final bool allowLan;
  final List<String> lanSubnets;
  final List<String> trustedWifiNames;
  final bool pauseOnTrustedWifi;
  final bool autoConnectOnUntrustedWifi;
  final bool killSwitch;
  final bool localDpiEnabled;
  final WarpRuntimeTransport connectionHelper;
  final PokrovWindowsConnectionMode windowsConnectionMode;
  final PokrovTunStack tunStack;

  PokrovRoutingPreferences copyWith({
    Set<PokrovPurposeRoute>? purposeRoutes,
    List<PokrovRouteOverride>? overrides,
    PokrovDnsPreset? dnsPreset,
    PokrovDnsTransport? dnsTransport,
    String? customDnsUrl,
    String? smartDnsProviderId,
    Set<String>? selectedCatalogServiceIds,
    bool? allowLan,
    List<String>? lanSubnets,
    List<String>? trustedWifiNames,
    bool? pauseOnTrustedWifi,
    bool? autoConnectOnUntrustedWifi,
    bool? killSwitch,
    bool? localDpiEnabled,
    WarpRuntimeTransport? connectionHelper,
    PokrovWindowsConnectionMode? windowsConnectionMode,
    PokrovTunStack? tunStack,
  }) {
    return PokrovRoutingPreferences(
      purposeRoutes: purposeRoutes ?? this.purposeRoutes,
      overrides: overrides ?? this.overrides,
      dnsPreset: dnsPreset ?? this.dnsPreset,
      dnsTransport: dnsTransport ?? this.dnsTransport,
      customDnsUrl: customDnsUrl ?? this.customDnsUrl,
      smartDnsProviderId: smartDnsProviderId ?? this.smartDnsProviderId,
      selectedCatalogServiceIds: Set.unmodifiable(
          selectedCatalogServiceIds ?? this.selectedCatalogServiceIds),
      allowLan: allowLan ?? this.allowLan,
      lanSubnets: List.unmodifiable(lanSubnets ?? this.lanSubnets),
      trustedWifiNames: trustedWifiNames ?? this.trustedWifiNames,
      pauseOnTrustedWifi: pauseOnTrustedWifi ?? this.pauseOnTrustedWifi,
      autoConnectOnUntrustedWifi: autoConnectOnUntrustedWifi ?? this.autoConnectOnUntrustedWifi,
      killSwitch: killSwitch ?? this.killSwitch,
      localDpiEnabled: localDpiEnabled ?? this.localDpiEnabled,
      connectionHelper: connectionHelper ?? this.connectionHelper,
      windowsConnectionMode:
          windowsConnectionMode ?? this.windowsConnectionMode,
      tunStack: tunStack ?? this.tunStack,
    );
  }

  factory PokrovRoutingPreferences.fromJson(Map<String, dynamic> json) {
    final purposes = _routingList(json['purposeRoutes'])
        .map(_routingText)
        .map(
          (name) => PokrovPurposeRoute.values
              .where((item) => item.name == name)
              .firstOrNull,
        )
        .whereType<PokrovPurposeRoute>()
        .toSet();
    final overrides = _routingListOfMaps(json['overrides'])
        .map(PokrovRouteOverride.fromJson)
        .where((item) => item.id.isNotEmpty)
        .take(40)
        .toList(growable: false);
    final dnsPreset = PokrovDnsPreset.values.firstWhere(
      (item) => item.name == _routingText(json['dnsPreset']),
      orElse: () => PokrovDnsPreset.automatic,
    );
    final dnsTransport = PokrovDnsTransport.values.firstWhere(
      (item) => item.name == _routingText(json['dnsTransport']),
      orElse: () => PokrovDnsTransport.vpn,
    );
    // Keep a previously accepted query/fragment for correction in the DNS
    // sheet. Runtime validation rejects it and the UI explains profile DNS.
    final customDns =
        _parseDnsUrl(_routingText(json['customDnsUrl']))?.toString() ?? '';
    final trustedWifi = _routingList(json['trustedWifiNames'])
        .whereType<String>()
        .where((item) => item.isNotEmpty && item.length <= 64)
        .toSet()
        .take(20)
        .toList(growable: false);
    // `systemProxy` was a pre-service compatibility mode. A LocalSystem Core
    // cannot safely own a per-user WinINET proxy, so old persisted values are
    // deliberately migrated to the authenticated service/TUN lane.
    const windowsConnectionMode = PokrovWindowsConnectionMode.vpn;
    final tunStack = PokrovTunStack.values.firstWhere(
      (item) => item.name == _routingText(json['tunStack']),
      orElse: () => PokrovTunStack.system,
    );
    final normalizedDnsPreset =
        // Retired SmartDNS used this resolver only for AI/Games. Do not turn
        // that saved consent into ordinary custom DNS for every domain.
        dnsPreset == PokrovDnsPreset.custom &&
                (customDns.isEmpty || json['externalSmartDnsEnabled'] == true)
            ? PokrovDnsPreset.automatic
            : dnsPreset;
    final rawLan = json['lanSubnets'];
    final lanSubnets = _readLanSubnets(rawLan);
    // Previous releases serialized false for the untouched empty list.
    final unrestricted = rawLan == null || (rawLan is List && rawLan.isEmpty);
    final providerId = _routingText(json['smartDnsProviderId']);
    return PokrovRoutingPreferences(
      purposeRoutes: Set<PokrovPurposeRoute>.unmodifiable(purposes),
      overrides: List<PokrovRouteOverride>.unmodifiable(overrides),
      dnsPreset: normalizedDnsPreset,
      dnsTransport: dnsTransport,
      customDnsUrl: customDns,
      smartDnsProviderId: RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(providerId)
          ? providerId : '',
      selectedCatalogServiceIds: _readCatalogServiceSelection(json['selectedCatalogServiceIds']),
      allowLan: unrestricted
          ? !json.containsKey('lanEnabled') || json['lanEnabled'] == true
          : lanSubnets.isNotEmpty && json['lanScopeEnabled'] == true,
      lanSubnets: lanSubnets,
      trustedWifiNames: List<String>.unmodifiable(trustedWifi),
      pauseOnTrustedWifi:
          json['pauseOnTrustedWifi'] == true && trustedWifi.isNotEmpty,
      autoConnectOnUntrustedWifi: json['autoConnectOnUntrustedWifi'] == true,
      killSwitch: json['killSwitch'] != false,
      localDpiEnabled: !json.containsKey('localDpiEnabled') || json['localDpiEnabled'] == true,
      connectionHelper: WarpRuntimeTransport.values.firstWhere(
        (value) => value.name == json['connectionHelper'],
        orElse: () => WarpRuntimeTransport.wireguard),
      windowsConnectionMode: windowsConnectionMode,
      tunStack: tunStack,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'purposeRoutes': purposeRoutes.map((item) => item.name).toList(),
        'overrides': overrides.take(40).map((item) => item.toJson()).toList(),
        'dnsPreset': dnsPreset.name,
        'dnsTransport': dnsTransport.name,
        'customDnsUrl': customDnsUrl,
        if (smartDnsProviderId.isNotEmpty) 'smartDnsProviderId': smartDnsProviderId,
        'selectedCatalogServiceIds': selectedCatalogServiceIds.toList()..sort(),
        // Older clients interpret allowLan as a blanket private-IP bypass.
        // Do not grant that broader permission when they read this file.
        'allowLan': false,
        'lanEnabled': allowLan,
        'lanScopeEnabled': allowLan && lanSubnets.isNotEmpty,
        'lanSubnets': lanSubnets,
        'trustedWifiNames': trustedWifiNames.take(20).toList(),
        'pauseOnTrustedWifi': pauseOnTrustedWifi,
        'autoConnectOnUntrustedWifi': autoConnectOnUntrustedWifi,
        'killSwitch': killSwitch,
        'localDpiEnabled': localDpiEnabled,
        'connectionHelper': connectionHelper.name,
        'windowsConnectionMode': windowsConnectionMode.name,
        'tunStack': tunStack.name,
      };

  List<String> get effectiveLanSubnets {
    if (!allowLan) return const [];
    if (lanSubnets.isNotEmpty) {
      final selected = _readLanSubnets(lanSubnets);
      if (selected.isEmpty) throw const FormatException('Invalid LAN selection');
      return selected;
    }
    // Private peers, IPv6 link-local, mDNS, SSDP and limited broadcast.
    return const [
      '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', 'fc00::/7', 'fe80::/10',
      '224.0.0.251/32', 'ff02::fb/128', '239.255.255.250/32', 'ff02::c/128',
      '255.255.255.255/32',
    ];
  }

  String? get effectiveDnsAddress => switch (dnsPreset) {
        PokrovDnsPreset.custom => _normalizeDnsUrl(customDnsUrl),
        _ => dnsPreset.address,
      };

  PokrovDnsPreset get effectiveDnsPreset =>
      effectiveDnsAddress == null ? PokrovDnsPreset.automatic : dnsPreset;

  String? get customDnsError => dnsPreset == PokrovDnsPreset.custom
      ? pokrovDnsUrlValidationError(customDnsUrl) : null;

  PokrovDnsTransport get effectiveDnsTransport =>
      effectiveDnsAddress == null ? PokrovDnsTransport.vpn : dnsTransport;

}

class PokrovRouteDecision {
  const PokrovRouteDecision({
    required this.action,
    required this.reason,
    required this.matchedValue,
  });

  /// Null means a safety block: no Direct or VPN route is selected.
  final PokrovRouteAction? action;
  final String reason;
  final String matchedValue;
}

Set<String> _readCatalogServiceSelection(Object? value) {
  if (value == null) return const {};
  if (value is! List || value.length > 256 || value.any((id) =>
      id is! String || !RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$').hasMatch(id))) {
    // A corrupt protected selection must not be silently truncated. Selective
    // compilation rejects the empty result until the user selects again.
    return const {};
  }
  return Set<String>.unmodifiable(value.cast<String>());
}

/// User-defined scopes are limited to RFC1918 and IPv6 ULA.
/// Link-local IPv6 requires interface scope and is not admitted by this field.
String? normalizePokrovLanSubnet(String raw) {
  final value = raw.trim();
  if (value.length > 64 || value.contains(RegExp(r'\s|%'))) return null;
  final parts = value.split('/');
  if (parts.length != 2 || !RegExp(r'^[0-9]{1,3}$').hasMatch(parts.last)) return null;
  final address = InternetAddress.tryParse(parts.first);
  final prefix = int.tryParse(parts.last);
  if (address == null || prefix == null) return null;
  final bytes = address.rawAddress;
  final v4 = address.type == InternetAddressType.IPv4;
  final minimumPrefix = v4
      ? (bytes[0] == 10 ? 8
          : bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31 ? 12
          : bytes[0] == 192 && bytes[1] == 168 ? 16 : 33)
      : ((bytes[0] & 0xfe) == 0xfc ? 7 : 129);
  if (prefix < minimumPrefix || prefix > (v4 ? 32 : 128)) return null;
  for (var index = 0; index < bytes.length; index++) {
    final bits = (prefix - index * 8).clamp(0, 8).toInt();
    bytes[index] &= bits == 0 ? 0 : (0xff << (8 - bits)) & 0xff;
  }
  return '${InternetAddress.fromRawAddress(bytes).address}/$prefix';
}

List<String> _readLanSubnets(Object? value) {
  if (value is! List || value.length > 16) return const [];
  final subnets = <String>{};
  for (final item in value) {
    final subnet = item is String ? normalizePokrovLanSubnet(item) : null;
    if (subnet == null) return const [];
    subnets.add(subnet);
  }
  return List.unmodifiable(subnets.toList()..sort());
}

bool _isLocalDestination(String value) {
  var address = InternetAddress.tryParse(value);
  if (address == null) return false;
  final bytes = address.rawAddress;
  if (bytes.length == 16 && bytes.take(10).every((byte) => byte == 0) &&
      bytes[10] == 0xff && bytes[11] == 0xff) {
    address = InternetAddress.fromRawAddress(bytes.sublist(12));
  }
  // Matches the private/loopback/multicast/link-local/unspecified classes of
  // the pinned Core's network.IsPublicAddr, not every reserved Internet range.
  return const ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16',
    '255.255.255.255/32', '127.0.0.0/8', '169.254.0.0/16', '224.0.0.0/4', '0.0.0.0/32',
    'fc00::/7', 'fe80::/10', 'ff00::/8', '::1/128', '::/128']
      .any((subnet) => _ipInSubnet(address!.address, subnet));
}

PokrovRouteDecision explainPokrovRouteDecision({
  required String destination,
  required PokrovRoutingPreferences preferences,
  required RouteMode fallbackMode,
  HostPlatform? hostPlatform,
}) {
  final normalized = _normalizeRouteMatch(destination);
  if (normalized != null) {
    if (normalized.$2 == PokrovRouteMatchType.ip && _isLocalDestination(normalized.$1)) {
      final allowed = preferences.effectiveLanSubnets
          .where((subnet) => _ipInSubnet(normalized.$1, subnet)).firstOrNull;
      return PokrovRouteDecision(
        action: allowed == null ? null : PokrovRouteAction.direct,
        reason: allowed == null
            ? 'Локальный адрес не входит в разрешённые подсети LAN. Перехваченный трафик блокируется.'
            : 'Разрешённая подсеть LAN идёт напрямую; VPN для этого адреса не используется.',
        matchedValue: allowed ?? normalized.$1,
      );
    }
    for (final rule in preferences.overrides) {
      if (fallbackMode == RouteMode.fullTunnel && rule.action == PokrovRouteAction.direct) continue;
      if (_routeOverrideMatches(rule, normalized.$1, normalized.$2)) {
        return PokrovRouteDecision(
          action: rule.action,
          reason: rule.action == PokrovRouteAction.vpn
              ? 'Твоё правило отправляет адрес через POKROV VPN.'
              : 'Твоё правило оставляет адрес напрямую.',
          matchedValue: rule.value,
        );
      }
    }
    if (normalized.$2 == PokrovRouteMatchType.domain) {
      for (final purpose in preferences.purposeRoutes) {
        if (fallbackMode == RouteMode.fullTunnel && purpose == PokrovPurposeRoute.ruDirect) continue;
        if (_purposeDomains[purpose]!.any(
          (suffix) => _domainMatches(normalized.$1, suffix),
        )) {
          final direct = purpose == PokrovPurposeRoute.ruDirect;
          return PokrovRouteDecision(
            action: direct ? PokrovRouteAction.direct : PokrovRouteAction.vpn,
            reason: 'Сработал профиль «${purpose.title}».',
            matchedValue: purpose.name,
          );
        }
      }
      if (_windowsSteamDownloadsDirect(hostPlatform, fallbackMode) &&
          (_domainMatches(normalized.$1, _steamDownloadSuffix) ||
              _steamDownloadHosts.contains(normalized.$1))) {
        return PokrovRouteDecision(
          action: PokrovRouteAction.direct,
          reason: 'Загрузки Steam с этого адреса идут напрямую.',
          matchedValue: normalized.$1,
        );
      }
    }
  }
  return switch (fallbackMode) {
    RouteMode.selectiveServices => const PokrovRouteDecision(
        action: PokrovRouteAction.direct,
        reason: 'Базовый маршрут — напрямую. Правила выбранных сервисов нужно смотреть в каталоге; этот пример их не рассчитывает.',
        matchedValue: 'selectiveServices',
      ),
    RouteMode.fullTunnel => const PokrovRouteDecision(
        action: PokrovRouteAction.vpn,
        reason: 'Базовый режим отправляет всё устройство через POKROV VPN.',
        matchedValue: 'fullTunnel',
      ),
    RouteMode.allExceptRu => const PokrovRouteDecision(
        action: PokrovRouteAction.vpn,
        reason: 'Специальное правило не найдено; действует умный режим.',
        matchedValue: 'allExceptRu',
      ),
    RouteMode.selectedApps => const PokrovRouteDecision(
        action: PokrovRouteAction.vpn,
        reason: 'Решение зависит от выбранного приложения.',
        matchedValue: 'selectedApps',
      ),
    RouteMode.excludedApps => const PokrovRouteDecision(
        action: PokrovRouteAction.vpn,
        reason: 'Прямое подключение задаётся списком исключений.',
        matchedValue: 'excludedApps',
      ),
  };
}

bool _interceptsAllDns(Map<String, dynamic> rule) =>
    rule.length == 2 && rule['port'] == 53 && rule['action'] == 'hijack-dns';

ManagedProfilePayload applyPokrovRoutingPreferences(
  ManagedProfilePayload payload,
  PokrovRoutingPreferences preferences, {
  required HostPlatform hostPlatform,
  CatalogDomainPolicy? catalogPolicy,
  String? catalogAccessState,
  bool? physicalIpv6Available,
  int nativeCatalogWindowVersion = 0,
  int nativeSmartAccessLeaseVersion = 0,
  String? coreVersion,
  List<String> defaultRuAppPackageIds = const <String>[],
}) {
  // Recovery and foreground starts must use the same local choice. The
  // server does not control how the host handles a tunnel failure.
  payload = payload.copyWith(killSwitch: preferences.killSwitch);
  // The DNS resolver attached to the whitelist profile follows its VPN exit.
  final ownedDns = hostPlatform == HostPlatform.windows &&
      ownedDnsConfigured && payload.materialCandidate?.usesWhitelistTransport != true;
  final preset = preferences.effectiveDnsPreset;
  ManagedProfilePayload finish(ManagedProfilePayload value) {
    final normalized = _applyAllExceptRuDefaults(value, hostPlatform, defaultRuAppPackageIds);
    if (catalogPolicy?.vpnAvailable == false) return normalized;
    return applyManagedTunnelDns(normalized,
        hostPlatform: hostPlatform, preset: preset, coreVersion: coreVersion);
  }
  if (ownedDns || payload.materialCandidate?.usesWhitelistTransport == true) {
    preferences = preferences.copyWith(
      dnsPreset: PokrovDnsPreset.automatic,
      dnsTransport: PokrovDnsTransport.vpn,
    );
  }
  if (catalogPolicy != null) {
    final configured = _applyCatalogRoutingPreferences(payload, preferences,
      hostPlatform: hostPlatform, policy: catalogPolicy,
      catalogAccessState: catalogAccessState,
      physicalIpv6Available: physicalIpv6Available,
      nativeWindowVersion: nativeCatalogWindowVersion,
      nativeSmartAccessLeaseVersion: nativeSmartAccessLeaseVersion);
    return finish(configured);
  }
  if (payload.routeMode == RouteMode.selectiveServices) {
    throw const RoutingCatalogFailure('catalog_selective_policy_required');
  }
  Map<String, dynamic> config;
  try {
    final decoded = jsonDecode(payload.configPayload);
    if (decoded is! Map) {
      if (ownedDns) throw const RoutingCatalogFailure('windows_owned_dns_invalid');
      return payload;
    }
    config = decoded.map((key, value) => MapEntry(key.toString(), value));
  } on Object {
    if (ownedDns) throw const RoutingCatalogFailure('windows_owned_dns_invalid');
    return payload;
  }

  final outbounds = _routingListOfMaps(config['outbounds']);
  final endpoints = _routingListOfMaps(config['endpoints']);
  final route = _routingMap(config['route']);
  final directTag = _findOutboundByType(outbounds, 'direct');
  final proxyTag = _resolveProxyTag(outbounds, endpoints, route);
  final windowsAppScope = hostPlatform == HostPlatform.windows &&
      (payload.routeMode == RouteMode.selectedApps ||
          payload.routeMode == RouteMode.excludedApps);
  if (directTag.isEmpty) {
    throw const FormatException('Managed profile has no direct outbound');
  }
  if (proxyTag.isEmpty) {
    throw const FormatException('Managed profile has no VPN route target');
  }

  final rules = _routingListOfMaps(route['rules']);
  final lanSubnets = preferences.effectiveLanSubnets;
  rules.removeWhere(
    (rule) =>
        rule['ip_is_private'] == true &&
        _routingText(rule['outbound']) == directTag,
  );
  final protectedRules = <Map<String, dynamic>>[];
  if (hostPlatform == HostPlatform.windows) {
    rules.removeWhere((rule) {
      final action = _routingText(rule['action']).toLowerCase();
      final isDnsRule = rule['port'] == 53 ||
          _routingText(rule['protocol']).toLowerCase() == 'dns' ||
          action == 'hijack-dns';
      return isDnsRule || action == 'sniff';
    });
    protectedRules.addAll(const <Map<String, dynamic>>[
      <String, dynamic>{'port': 53, 'action': 'hijack-dns'},
      <String, dynamic>{'action': 'sniff'},
    ]);
    if (windowsAppScope) {
      protectedRules.add(_windowsNativeProbeRoute(proxyTag));
    }
  }
  final injected = <Map<String, dynamic>>[];
  final safetyTags = outbounds.where((outbound) =>
      outbound['type'] == 'block' || outbound['type'] == 'dns')
      .map((outbound) => outbound['tag']).toSet();
  rules.removeWhere((rule) {
    final action = _routingText(rule['action']);
    if (action == 'reject' || action == 'sniff' || action == 'hijack-dns' ||
        safetyTags.contains(rule['outbound'])) {
      protectedRules.add(rule);
      return true;
    }
    return false;
  });
  injected.addAll([
    if (lanSubnets.isNotEmpty && !protectedRules.any(_interceptsAllDns))
      {'port': 53, 'action': 'hijack-dns'},
    if (lanSubnets.isNotEmpty) {'ip_cidr': lanSubnets, 'outbound': directTag},
    {'ip_is_private': true, 'action': 'reject'},
  ]);
  for (final override in preferences.overrides) {
    if (payload.routeMode == RouteMode.fullTunnel && override.action == PokrovRouteAction.direct) continue;
    final target =
        override.action == PokrovRouteAction.direct ? directTag : proxyTag;
    final rule = <String, dynamic>{'outbound': target};
    switch (override.matchType) {
      case PokrovRouteMatchType.domain:
        rule['domain_suffix'] = <String>[override.value];
      case PokrovRouteMatchType.ip:
      case PokrovRouteMatchType.subnet:
        rule['ip_cidr'] = <String>[override.value];
    }
    _appendUniqueRule(injected, rule);
  }
  for (final purpose in PokrovPurposeRoute.values) {
    if (!preferences.purposeRoutes.contains(purpose) ||
        (payload.routeMode == RouteMode.fullTunnel && purpose == PokrovPurposeRoute.ruDirect)) {
      continue;
    }
    _appendUniqueRule(injected, <String, dynamic>{
      'domain_suffix': _purposeDomains[purpose],
      'outbound': purpose == PokrovPurposeRoute.ruDirect ? directTag : proxyTag,
    });
  }
  if (_windowsSteamDownloadRoute(hostPlatform, payload.routeMode, directTag)
      case final steamDownloadRoute?) {
    _appendUniqueRule(injected, steamDownloadRoute);
  }
  rules.insertAll(0, protectedRules);
  rules.insertAll(
    protectedRules.length,
    injected.where(
      (rule) => !rules.any((existing) => _sameRoutingRule(existing, rule)),
    ),
  );
  route['rules'] = rules;
  config['route'] = route;

  final existingDns = _routingMap(config['dns']);
  final previousDnsFinal = _routingText(existingDns['final']);
  existingDns['rules'] = [
    for (final rule in _routingListOfMaps(existingDns['rules']))
      if (rule['ip_is_private'] != true || _routingText(rule['server']) != 'dns-direct') rule,
  ];
  config['dns'] = existingDns;

  if (hostPlatform == HostPlatform.windows) {
    final inbounds = _routingListOfMaps(config['inbounds']);
    final mixedInbound = inbounds
        .where((inbound) => _routingText(inbound['type']) == 'mixed')
        .firstOrNull;
    mixedInbound?.remove('set_system_proxy');
    for (final inbound in inbounds) {
      if (_routingText(inbound['type']) == 'tun') {
        inbound['stack'] = preferences.tunStack.name;
      }
    }
    config['inbounds'] = inbounds;
  }

  final dnsAddress = preferences.effectiveDnsAddress;
  if (dnsAddress != null) {
    final directDns = payload.routeMode != RouteMode.fullTunnel &&
        preferences.dnsTransport == PokrovDnsTransport.direct;
    final dns = _routingMap(config['dns']);
    final servers = _routingListOfMaps(dns['servers'])
      ..removeWhere(
          (server) => _routingText(server['tag']) == 'pokrov-user-dns');
    servers.insert(0, _userDnsServer(servers, preferences.dnsPreset, dnsAddress,
        'pokrov-user-dns', directDns ? directTag : proxyTag, direct: directDns));
    dns['servers'] = servers;
    dns['final'] = 'pokrov-user-dns';
    dns['independent_cache'] = true;
    config['dns'] = dns;
  }

  if (windowsAppScope) {
    _protectWindowsAppDns(config, preferences,
        vpn: proxyTag, vpnDns: dnsAddress == null ? 'dns-remote' : 'pokrov-user-dns',
        directDns: 'dns-direct');
  }
  if (dnsAddress != null) {
    _retargetBoundAwgDnsResolver(config, previousDnsFinal);
  }

  return finish(payload.copyWith(configPayload: jsonEncode(config),
      lanScopeVersion: 1, lanSubnets: lanSubnets));
}

bool _coreSupportsRelease(String? version, int minor, int patch) {
  final match = RegExp(r'^v?(\d{1,5})\.(\d{1,5})\.(\d{1,5})(?:[+-].*)?$')
      .firstMatch(version ?? '');
  if (match == null) return false;
  final major = int.parse(match[1]!);
  final actualMinor = int.parse(match[2]!);
  return major > 1 || major == 1 &&
      (actualMinor > minor || actualMinor == minor && int.parse(match[3]!) >= patch);
}

Map<String, dynamic> _quad9Server(String tag, String detour) => {
  'tag': tag, 'type': 'https', 'server': '9.9.9.9', 'server_port': 443,
  'path': '/dns-query', 'detour': detour,
  'tls': {'enabled': true, 'server_name': 'dns.quad9.net'},
};

Map<String, dynamic> _userDnsServer(List<Map<String, dynamic>> servers,
    PokrovDnsPreset preset, String address, String tag, String detour, {required bool direct}) {
  if (preset == PokrovDnsPreset.quad9) return _quad9Server(tag, detour);
  return {
    'tag': tag, 'address': address, 'detour': detour,
    if (InternetAddress.tryParse(Uri.parse(address).host) == null)
      'address_resolver': _dnsBootstrapResolverTag(servers, protectedDetour: direct ? null : detour),
  };
}

ManagedProfilePayload applyManagedTunnelDns(ManagedProfilePayload payload, {
  required HostPlatform hostPlatform,
  required String? coreVersion,
  required PokrovDnsPreset preset,
}) {
  final windows = hostPlatform == HostPlatform.windows;
  if (!ownedDnsConfigured || (!windows && hostPlatform != HostPlatform.android) ||
      payload.materialCandidate?.usesWhitelistTransport == true) return payload;
  final quad9 = preset == PokrovDnsPreset.quad9;
  if (!windows && preset != PokrovDnsPreset.automatic) return payload;
  final config = _routingMap(jsonDecode(payload.configPayload));
  final dns = _routingMap(config['dns']);
  final outbounds = _routingListOfMaps(config['outbounds']);
  final endpoints = _routingListOfMaps(config['endpoints']);
  final route = _routingMap(config['route']);
  final vpn = _resolveProxyTag(outbounds, endpoints, route);
  if (!windows && (vpn.isEmpty || dns.isEmpty)) return payload;
  if (vpn.isEmpty || InternetAddress.tryParse(_ownedDnsAddress) == null) {
    throw const RoutingCatalogFailure('catalog_dns_lane_invalid');
  }

  const owned = 'pokrov-owned-dns';
  // The issuer supplies tunnel peer IPs. Older cached profiles with hostnames
  // must refresh rather than use the Windows resolver outside the tunnel.
  if (windows) {
    for (final dialer in [...outbounds, ...endpoints]) {
      final addresses = [
        _routingText(dialer['server']),
        for (final peer in _routingListOfMaps(dialer['peers']))
          _routingText(peer['address']),
      ];
      if (addresses.any((address) =>
          address.isNotEmpty && InternetAddress.tryParse(address) == null)) {
        throw const RoutingCatalogFailure('windows_peer_address_unavailable');
      }
    }
  }
  // Runtime replaces the VPN detour with WARP in these two modes.
  // The private DoT ingress accepts traffic only from POKROV exits.
  final warp = payload.warpPolicy;
  final warpExit = warp.canEnableRuntime && const {'warp_direct', 'warp_over_proxy'}.contains(warp.mode);
  final doh = preset.address == null ? null : Uri.parse(preset.address!);
  const bootstrap = 'pokrov-doh-bootstrap';
  final needsBootstrap = doh != null && !quad9 && InternetAddress.tryParse(doh.host) == null;
  final fallback = doh == null && _coreSupportsRelease(coreVersion, 2, 29);
  Map<String, dynamic> pokrov(String tag) => warpExit ? _quad9Server(tag, vpn) : {
    'tag': tag,
    'type': 'tls',
    'server': _ownedDnsAddress,
    'server_port': 853,
    'detour': vpn,
    'tls': {'enabled': true, 'server_name': _ownedDnsServerName},
    if (fallback) 'pokrov_quad9_fallback': true,
  };
  Map<String, dynamic> resolver(String tag) => doh == null ? pokrov(tag) : quad9 ? _quad9Server(tag, vpn) : {
    'tag': tag,
    'type': 'https',
    'server': doh.host,
    'server_port': 443,
    'path': doh.path,
    'detour': vpn,
    if (needsBootstrap) 'domain_resolver': bootstrap,
    'tls': {'enabled': true, 'server_name': doh.host},
  };
  final servers = _routingListOfMaps(dns['servers']);
  // Android retains the tunnel's own filtered AWG resolver. Windows has
  // always mapped the bound resolver tag to its protected system DNS. It
  // must remain TLS/HTTPS for LLMNR protection and recovery validation.
  if (!windows) {
    for (final endpoint in endpoints) {
      if (endpoint['type'] != 'awg' || endpoint['tag'] != vpn) continue;
      final bound = _routingText(_routingMap(endpoint['domain_resolver'])['server']);
      if (bound.isNotEmpty && servers.any((server) =>
          server['tag'] == bound && server['detour'] == vpn &&
          InternetAddress.tryParse(_routingText(server['server'] ?? server['address'])) != null &&
          const {null, 'legacy', 'udp', 'tcp'}.contains(server['type']))) return payload;
    }
  }
  Map<String, dynamic> rewrite(Map<String, dynamic> server) {
    final tag = _routingText(server['tag']);
    if (const {'hosts', 'fakeip'}.contains(server['type']) ||
        _routingText(server['address']).startsWith('rcode://') ||
        tag.startsWith('pokrov-smart-access-dns-')) return server;
    if (!windows) {
      // Android uses the physical network to bootstrap tunnel peers and
      // for explicit direct rules. Preserve those lanes and their tags.
      if (server['detour'] != vpn || server['type'] == 'local' ||
          server['address'] == 'local') return server;
    }
    return resolver(tag);
  }
  dns['servers'] = [
    if (windows && needsBootstrap) pokrov(bootstrap),
    for (final server in servers)
      if (!windows || server['tag'] != owned && server['tag'] != bootstrap)
        rewrite(server),
    if (windows) rewrite({'tag': owned}),
  ];
  if (windows) dns['final'] = owned;
  config['dns'] = dns;
  return payload.copyWith(configPayload: jsonEncode(config));
}

void _retargetBoundAwgDnsResolver(
    Map<String, dynamic> config, String previousDnsFinal) {
  final endpoints = _routingListOfMaps(config['endpoints']);
  var changed = false;
  for (final endpoint in endpoints) {
    final resolver = endpoint['domain_resolver'];
    if (endpoint['type'] == 'awg' && resolver is Map &&
        resolver['server'] == previousDnsFinal) {
      endpoint['domain_resolver'] = <String, dynamic>{
        ..._routingMap(resolver),
        'server': _routingText(_routingMap(config['dns'])['final']),
      };
      changed = true;
    }
  }
  if (changed) config['endpoints'] = endpoints;
}

ManagedProfilePayload _applyAllExceptRuDefaults(
    ManagedProfilePayload payload, HostPlatform hostPlatform,
    List<String> defaultRuAppPackageIds) {
  if (payload.routeMode != RouteMode.allExceptRu) {
    return _normalizeRuntimeDns(payload);
  }

  final config = _routingMap(jsonDecode(payload.configPayload));
  final route = _routingMap(config['route']);
  final rules = _routingListOfMaps(route['rules'])
    ..removeWhere((rule) =>
        rule['protocol'] == 'bittorrent' && rule['action'] == 'reject');
  var insertAt = 0;
  while (insertAt < rules.length &&
      (rules[insertAt]['action'] == 'hijack-dns' ||
          rules[insertAt]['action'] == 'sniff')) {
    insertAt++;
  }
  rules.insert(insertAt, <String, dynamic>{
    'protocol': 'bittorrent',
    'action': 'reject',
  });
  route['rules'] = rules;
  config['route'] = route;

  if (hostPlatform == HostPlatform.android &&
      defaultRuAppPackageIds.isNotEmpty) {
    final inbounds = _routingListOfMaps(config['inbounds']);
    final tun = inbounds.firstWhere((inbound) => inbound['type'] == 'tun');
    tun['exclude_package'] = <String>{
      ..._routingList(tun['exclude_package']).whereType<String>(),
      ...defaultRuAppPackageIds,
    }.toList();
    config['inbounds'] = inbounds;
  }
  return _normalizeRuntimeDns(payload.copyWith(configPayload: jsonEncode(config)));
}

ManagedProfilePayload _normalizeRuntimeDns(ManagedProfilePayload payload) {
  final config = _routingMap(jsonDecode(payload.configPayload));
  final dns = _routingMap(config['dns']);
  if (dns.isEmpty) return payload;
  final defaultOutbound = _routingText(_routingMap(config['route'])['final']);
  final plainDirectTags = _routingListOfMaps(config['outbounds'])
      .where((outbound) => outbound['type'] == 'direct' &&
          outbound.keys.every(const {'type', 'tag'}.contains))
      .map((outbound) => _routingText(outbound['tag'])).toSet();
  final rcodes = <String, String>{};
  final servers = <Map<String, dynamic>>[];
  for (final server in _routingListOfMaps(dns['servers'])) {
    final type = _routingText(server['type']);
    if (type.isEmpty || type == 'legacy') {
      final address = _routingText(server.remove('address'));
      if (address.startsWith('rcode://')) {
        const names = {'success': 'NOERROR', 'format_error': 'FORMERR',
          'server_failure': 'SERVFAIL', 'name_error': 'NXDOMAIN',
          'not_implemented': 'NOTIMP', 'refused': 'REFUSED'};
        final rcode = names[address.substring('rcode://'.length)];
        if (rcode == null) throw const FormatException('Unsupported DNS response code');
        rcodes[_routingText(server['tag'])] = rcode;
        continue;
      }
      if (server.containsKey('strategy') || server.containsKey('client_subnet')) {
        throw const FormatException('Unsupported per-server DNS query options');
      }
      if (address == 'local') {
        server['type'] = 'local';
      } else {
        final ip = InternetAddress.tryParse(address);
        final uri = ip == null
            ? Uri.tryParse(address.contains('://') ? address : 'udp://$address')
            : null;
        final transport = uri?.scheme ?? 'udp';
        if (ip == null && (uri == null || uri.host.isEmpty) ||
            !const {'udp', 'tcp', 'tls', 'quic', 'https', 'h3'}.contains(transport)) {
          throw const FormatException('Unsupported DNS server address');
        }
        server['type'] = transport;
        server['server'] = ip?.address ?? uri!.host;
        if (uri?.hasPort == true) server['server_port'] = uri!.port;
        if (const {'https', 'h3'}.contains(transport) &&
            uri!.path.isNotEmpty && uri.path != '/dns-query') {
          server['path'] = uri.path;
        }
      }
      final resolver = _routingText(server.remove('address_resolver'));
      final strategy = _routingText(server.remove('address_strategy'));
      if (resolver.isNotEmpty) {
        server['domain_resolver'] = strategy.isEmpty ? resolver
            : <String, dynamic>{'server': resolver, 'strategy': strategy};
      } else if (strategy.isNotEmpty) {
        throw const FormatException('DNS address strategy requires resolver');
      }
      final fallbackDelay = server.remove('address_fallback_delay');
      if (fallbackDelay != null) server['fallback_delay'] = fallbackDelay;
      if (_routingText(server['detour']).isEmpty && defaultOutbound.isNotEmpty) {
        server['detour'] = defaultOutbound;
      }
    }
    // Typed DNS uses its native dialer for an unconfigured direct outbound.
    // A detour to that outbound is rejected by sing-box 1.14.
    if (plainDirectTags.contains(server['detour'])) server.remove('detour');
    servers.add(server);
  }
  for (final server in servers) {
    if (_routingText(server['server']).isNotEmpty &&
        InternetAddress.tryParse(_routingText(server['server'])) == null &&
        _routingText(server['detour']).isEmpty && server['domain_resolver'] == null) {
      server['domain_resolver'] = _dnsBootstrapResolverTag(servers);
    }
  }
  Map<String, dynamic> migrateRule(Map<String, dynamic> rule) {
    if (rule['rules'] is List) {
      rule['rules'] = _routingListOfMaps(rule['rules']).map(migrateRule).toList();
    }
    final rcode = rcodes[_routingText(rule['server'])];
    if (rcode != null) {
      for (final key in ['server', 'strategy', 'client_subnet', 'disable_cache', 'rewrite_ttl']) {
        rule.remove(key);
      }
      rule['action'] = 'predefined';
      rule['rcode'] = rcode;
    }
    return rule;
  }
  final rules = _routingListOfMaps(dns['rules']).map(migrateRule).toList();
  final finalRcode = rcodes[_routingText(dns['final'])];
  if (finalRcode != null) {
    dns.remove('final');
    rules.add({'action': 'predefined', 'rcode': finalRcode});
  }
  dns['servers'] = servers;
  if (dns.containsKey('rules') || rules.isNotEmpty) dns['rules'] = rules;
  config['dns'] = dns;
  return payload.copyWith(configPayload: jsonEncode(config));
}

String _dnsBootstrapResolverTag(List<Map<String, dynamic>> servers,
    {String? protectedDetour}) {
  if (protectedDetour != null) {
    for (final server in servers) {
      final tag = _routingText(server['tag']);
      final address = _routingText(server['address']);
      final typedHost = _routingText(server['server']);
      final host = typedHost.isNotEmpty ? typedHost
          : address.contains('://') ? Uri.tryParse(address)?.host ?? '' : address;
      if (tag.isNotEmpty && server['detour'] == protectedDetour &&
          InternetAddress.tryParse(host) != null) return tag;
    }
  }
  final local = servers.where((server) =>
      server['type'] == 'local' || server['address'] == 'local')
      .map((server) => _routingText(server['tag']))
      .where((tag) => tag.isNotEmpty).firstOrNull;
  if (local == null) {
    throw const FormatException('Direct DNS bootstrap resolver unavailable');
  }
  return local;
}

ManagedProfilePayload _applyCatalogRoutingPreferences(
  ManagedProfilePayload payload,
  PokrovRoutingPreferences preferences, {
  required HostPlatform hostPlatform,
  required CatalogDomainPolicy policy,
  String? catalogAccessState,
  bool? physicalIpv6Available,
  required int nativeWindowVersion,
  required int nativeSmartAccessLeaseVersion,
}) {
  final expectedMode = switch (payload.routeMode) {
    RouteMode.selectiveServices => CatalogRoutingMode.selective,
    RouteMode.fullTunnel => CatalogRoutingMode.full,
    RouteMode.allExceptRu => CatalogRoutingMode.smartSafe,
    RouteMode.selectedApps => CatalogRoutingMode.includeApps,
    RouteMode.excludedApps => CatalogRoutingMode.excludeApps,
  };
  if (!payload.materializedForRuntime || policy.mode != expectedMode ||
       policy.platform != hostPlatform.name ||
       policy.accessState != (catalogAccessState ?? payload.freeProfileAccess?.accessState) ||
       (catalogAccessState != null && payload.freeProfileAccess != null &&
         payload.freeProfileAccess!.accessState != catalogAccessState) ||
      policy.defaultAction != (expectedMode == CatalogRoutingMode.selective
          ? CatalogRouteAction.direct : CatalogRouteAction.vpn)) {
    throw const RoutingCatalogFailure('catalog_profile_binding_invalid');
  }
  final selective = expectedMode == CatalogRoutingMode.selective;
  if (policy.smartAccessProfile != null && !policy.smartAccessProfile!.matchesProfile(payload.configPayload)) {
    throw const RoutingCatalogFailure('smart_access_profile_changed');
  }
  final lanSubnets = preferences.effectiveLanSubnets;
  if (selective && (policy.selectedServiceIds.isEmpty ||
      policy.selectedServiceIds.length != preferences.selectedCatalogServiceIds.length ||
      !policy.selectedServiceIds.containsAll(preferences.selectedCatalogServiceIds))) {
    throw const RoutingCatalogFailure('catalog_service_selection_changed');
  }
  if (hostPlatform != HostPlatform.android && hostPlatform != HostPlatform.windows) {
    throw const RoutingCatalogFailure('catalog_host_unsupported');
  }
  final windowsAppScope = hostPlatform == HostPlatform.windows &&
      (payload.routeMode == RouteMode.selectedApps || payload.routeMode == RouteMode.excludedApps);
  final decoded = jsonDecode(payload.configPayload);
  if (decoded is! Map) throw const RoutingCatalogFailure('catalog_profile_invalid');
  final config = _routingMap(decoded);
  final outbounds = _routingListOfMaps(config['outbounds']);
  final endpoints = _routingListOfMaps(config['endpoints']);
  if (outbounds.any((value) => value['type'] == 'pokrov-smart-access')) {
    throw const RoutingCatalogFailure('smart_access_profile_already_leased');
  }
  final route = _routingMap(config['route']);
  final dns = _routingMap(config['dns']);
  final previousDnsFinal = _routingText(dns['final']);
  final direct = _findOutboundByType(outbounds, 'direct');
  final vpn = _resolveProxyTag(outbounds, endpoints, route);
  if (direct.isEmpty ||
      (policy.vpnAvailable && (vpn.isEmpty || direct == vpn ||
          (selective && vpn != _routingText(route['final'])))) ||
      (!policy.vpnAvailable && (!selective || _routingText(route['final']) != direct))) {
    throw const RoutingCatalogFailure('catalog_native_targets_invalid');
  }
  final inbounds = _routingListOfMaps(config['inbounds']);
  final tun = inbounds.where((value) => value['type'] == 'tun').firstOrNull;
  if (tun == null) throw const RoutingCatalogFailure('catalog_tun_scope_missing');
  final appScopeRules = windowsAppScope
      ? _windowsCatalogAppScopeRules(route, tun, payload.routeMode, vpn, direct)
      : const <Map<String, dynamic>>[];
  if (hostPlatform == HostPlatform.android) {
    final include = tun['include_package'];
    final exclude = tun['exclude_package'];
    if (selective && include is List && include.isNotEmpty) {
      throw const RoutingCatalogFailure('catalog_tun_scope_missing');
    }
    if ((payload.routeMode == RouteMode.selectedApps &&
            (include is! List || include.isEmpty || (exclude is List && exclude.isNotEmpty))) ||
        (payload.routeMode == RouteMode.excludedApps &&
            (exclude is! List || exclude.isEmpty || (include is List && include.isNotEmpty)))) {
      throw const RoutingCatalogFailure('catalog_tun_scope_missing');
    }
  } else {
    tun['stack'] = preferences.tunStack.name;
    for (final inbound in inbounds) {
      if (inbound['type'] == 'mixed') inbound.remove('set_system_proxy');
    }
  }
  config['inbounds'] = inbounds;

  final servers = _routingListOfMaps(dns['servers']);
  final androidLocalResolver = hostPlatform == HostPlatform.android
      ? servers.where((server) =>
          server['detour'] == direct &&
          (server['type'] == 'local' || server['address'] == 'local')).firstOrNull
      : null;
  var vpnDns = 'dns-remote';
  var directDns = 'dns-direct';
  final dnsAddress = preferences.effectiveDnsAddress;
  if (dnsAddress != null) {
    vpnDns = 'pokrov-catalog-user-dns-vpn';
    directDns = 'pokrov-catalog-user-dns-direct';
    servers.removeWhere((server) => server['tag'] == vpnDns || server['tag'] == directDns);
    servers.addAll([
      if (policy.vpnAvailable)
        _userDnsServer(servers, preferences.dnsPreset, dnsAddress, vpnDns, vpn, direct: false),
      _userDnsServer(servers, preferences.dnsPreset, dnsAddress, directDns, direct, direct: true),
    ]);
  } else if (hostPlatform == HostPlatform.android) {
    // Android's supplied DNS keeps its own tags, including in older authorized
    // cache entries. Expose catalog lanes only from correctly bound resolvers.
    final protectedResolver = servers.where((server) => server['tag'] == previousDnsFinal &&
      server['detour'] == vpn && server['type'] != 'local' && server['address'] != 'local' &&
      !_routingText(server['address']).startsWith('rcode://')).firstOrNull;
    if (!servers.any((server) => server['tag'] == vpnDns) && protectedResolver != null) {
      servers.add({...protectedResolver, 'tag': vpnDns});
    }
    if (!servers.any((server) => server['tag'] == directDns) && androidLocalResolver != null) {
      servers.add({...androidLocalResolver, 'tag': directDns});
    }
  }
  for (final (tag, target) in [if (policy.vpnAvailable) (vpnDns, vpn), (directDns, direct)]) {
    final resolver = servers.where((server) => server['tag'] == tag).firstOrNull;
    if (resolver == null || resolver['detour'] != target) {
      throw const RoutingCatalogFailure('catalog_dns_lane_invalid');
    }
  }
  final layer = materializeCatalogRuleLayer(policy: policy,
    nativeWindowVersion: nativeWindowVersion, vpnOutbound: vpn, directOutbound: direct,
    vpnDnsServer: vpnDns, directDnsServer: directDns, now: DateTime.now(),
    nativeSmartAccessLeaseVersion: nativeSmartAccessLeaseVersion);
  final existingOutboundTags = [...outbounds, ...endpoints].map((value) => value['tag']).toSet();
  final existingDnsTags = servers.map((value) => value['tag']).toSet();
  if (layer.outbounds.any((value) => existingOutboundTags.contains(value['tag'])) ||
      layer.dnsServers.any((value) => existingDnsTags.contains(value['tag']))) {
    throw const RoutingCatalogFailure('smart_access_native_tag_collision');
  }
  outbounds.addAll(layer.outbounds.map((value) => Map<String, dynamic>.from(value)));
  servers.addAll(layer.dnsServers.map((value) => Map<String, dynamic>.from(value)));
  config['outbounds'] = outbounds;
  final blockTags = outbounds.where((value) => value['type'] == 'block')
      .map((value) => value['tag']).toSet();
  final safety = <Map<String, dynamic>>[];
  final remaining = <Map<String, dynamic>>[];
  for (final rule in _routingListOfMaps(route['rules'])) {
    final action = _routingText(rule['action']);
    if (windowsAppScope &&
        (action == 'sniff' || action == 'hijack-dns' || rule['port'] == 53 ||
            _routingText(rule['protocol']).toLowerCase() == 'dns' ||
            (_windowsProcessKeys.any(rule.containsKey) &&
                (rule['outbound'] == direct || rule['outbound'] == vpn)))) {
      continue;
    }
    if (action == 'reject' || blockTags.contains(rule['outbound']) ||
        action == 'sniff' || action == 'hijack-dns') {
      safety.add(rule);
    } else if (policy.mode == CatalogRoutingMode.smartSafe && _routingText(rule['outbound']) == direct) {
      remaining.add(rule);
    } else if (_routingText(rule['outbound']) != direct &&
        (!selective || _routingText(rule['outbound']).isEmpty)) {
      remaining.add(rule);
    }
  }
  // Smart Safe retains the current RU Direct classifiers after signed service
  // rules. Other catalog modes rebuild Direct scope from their selected policy.
  final manual = <Map<String, dynamic>>[];
  final manualDns = <Map<String, dynamic>>[];
  for (final override in preferences.overrides) {
    final isDirect = override.action == PokrovRouteAction.direct;
    if (expectedMode == CatalogRoutingMode.full && isDirect) continue;
    final match = override.matchType == PokrovRouteMatchType.domain ? 'domain_suffix' : 'ip_cidr';
    manual.add({match: [override.value],
      if (isDirect || policy.vpnAvailable) 'outbound': isDirect ? direct : vpn else 'action': 'reject'});
    if (override.matchType == PokrovRouteMatchType.domain) {
      manualDns.add({match: [override.value],
        if (isDirect || policy.vpnAvailable) 'server': isDirect ? directDns : vpnDns else 'action': 'reject'});
    }
  }
  for (final purpose in PokrovPurposeRoute.values) {
    if (!preferences.purposeRoutes.contains(purpose)) continue;
    final isDirect = purpose == PokrovPurposeRoute.ruDirect;
    if (expectedMode == CatalogRoutingMode.full && isDirect) continue;
    manual.add({'domain_suffix': _purposeDomains[purpose],
      if (isDirect || policy.vpnAvailable) 'outbound': isDirect ? direct : vpn else 'action': 'reject'});
    manualDns.add({'domain_suffix': _purposeDomains[purpose],
      if (isDirect || policy.vpnAvailable) 'server': isDirect ? directDns : vpnDns else 'action': 'reject'});
  }
  // Selective mode keeps both owned API origins reachable through the VPN.
  final protectedApiDomains = selective
      ? [
          'api.pokrov.space',
          'app.pokrov.space',
          if (hostPlatform == HostPlatform.windows) ...protectedProbeHosts.skip(1),
        ]
      : const ['api.pokrov.space'];
  final selectiveProbeRoute = <String, dynamic>{
    'domain': protectedApiDomains, 'network': 'tcp', 'port': [443],
    'action': 'route', 'outbound': vpn,
  };
  if (_windowsSteamDownloadRoute(hostPlatform, payload.routeMode, direct)
      case final steamDownloadRoute?) {
    _appendUniqueRule(remaining, steamDownloadRoute);
  }
  route['rules'] = [
    if (windowsAppScope) ...[
      {'port': 53, 'action': 'hijack-dns'},
      {'action': 'sniff'},
      _windowsNativeProbeRoute(vpn),
    ],
    ...safety, if (selective && policy.vpnAvailable) selectiveProbeRoute,
    if (lanSubnets.isNotEmpty && !windowsAppScope && !safety.any(_interceptsAllDns))
      {'port': 53, 'action': 'hijack-dns'},
    if (lanSubnets.isNotEmpty) {'ip_cidr': lanSubnets, 'outbound': direct},
    {'ip_is_private': true, 'action': 'reject'},
    // A process-wide Direct exception must not override a restricted or disabled LAN.
    ...appScopeRules, ...manual, ...layer.routeRules, ...remaining,
  ];
  route['final'] = selective ? direct : vpn;
  if (windowsAppScope) route['find_process'] = true;
  config['route'] = route;

  final blockedDns = servers.where((server) =>
      _routingText(server['address']).startsWith('rcode://')).map((server) => server['tag']).toSet();
  final dnsSafety = _routingListOfMaps(dns['rules']).where((rule) =>
      (_routingText(rule['server']).isEmpty && _routingText(rule['action']) != 'route') ||
      blockedDns.contains(rule['server'])).toList();
  final directDnsClassifications = policy.mode == CatalogRoutingMode.smartSafe
      ? _routingListOfMaps(dns['rules']).where((rule) =>
          rule['server'] == 'dns-direct' ||
          (androidLocalResolver != null &&
              rule['server'] == androidLocalResolver['tag'] &&
              (rule.containsKey('domain_suffix') || rule.containsKey('rule_set'))))
          .map((rule) => <String, dynamic>{...rule, 'server': directDns}).toList()
      : const <Map<String, dynamic>>[];
  final bootstrapDomains = <String>{
    for (final outbound in [...outbounds, ...endpoints])
      if (_routingText(outbound['server']).isNotEmpty &&
          InternetAddress.tryParse(_routingText(outbound['server'])) == null)
        _routingText(outbound['server']),
  }.toList()..sort();
  if ((selective || windowsAppScope) && bootstrapDomains.any((domain) =>
      protectedApiDomains.contains(domain.toLowerCase().replaceFirst(RegExp(r'\.$'), '')))) {
    // A tunnel cannot depend on its own protected API hostname to bootstrap.
    throw const RoutingCatalogFailure('catalog_probe_bootstrap_conflict');
  }
  dns['servers'] = servers;
  dns['rules'] = [
    ...dnsSafety,
    if (bootstrapDomains.isNotEmpty) {'domain': bootstrapDomains, 'server': directDns},
    if (selective && policy.vpnAvailable) {
      'domain': protectedApiDomains, 'action': 'route', 'server': vpnDns,
      'disable_cache': true, 'rewrite_ttl': 0,
    },
    ...manualDns,
    ...layer.dnsRules,
    ...directDnsClassifications,
    if (hostPlatform == HostPlatform.windows && !policy.vpnAvailable &&
        physicalIpv6Available == false)
      {'query_type': ['AAAA'], 'action': 'route', 'server': directDns,
        'strategy': 'ipv4_only'},
  ];
  dns['final'] = selective || (expectedMode != CatalogRoutingMode.full &&
      dnsAddress != null && preferences.dnsTransport == PokrovDnsTransport.direct)
      ? directDns : vpnDns;
  dns['independent_cache'] = true;
  dns['disable_expire'] = false;
  config['dns'] = dns;
  if (windowsAppScope) {
    _protectWindowsAppDns(config, preferences,
        vpn: vpn, vpnDns: vpnDns, directDns: directDns);
  }
  if (dnsAddress != null) {
    _retargetBoundAwgDnsResolver(config, previousDnsFinal);
  }
  // Removed automatic classifications must not leave unused remote rule sets
  // that Core would still load. Keep every set referenced by retained rules.
  final referencedSets = <String>{};
  void collectSets(Object? rules) {
    for (final rule in _routingListOfMaps(rules)) {
      final sets = rule['rule_set'];
      if (sets is String) referencedSets.add(sets);
      if (sets is List) referencedSets.addAll(sets.whereType<String>());
      collectSets(rule['rules']);
    }
  }
  collectSets(route['rules']);
  collectSets(dns['rules']);
  if (route['rule_set'] is List) {
    route['rule_set'] = _routingListOfMaps(route['rule_set'])
        .where((definition) => referencedSets.contains(definition['tag'])).toList();
  }
  final meta = _routingMap(config['_meta']);
  meta.remove('local_dpi');
  // The signed catalog permits a local attempt, but YouTube now stays on VPN.
  final localDpiHosts = Map.of(policy.localDpiControlHosts)..remove('youtube');
  if (preferences.localDpiEnabled &&
      const {HostPlatform.android, HostPlatform.windows}.contains(hostPlatform) &&
      const {CatalogRoutingMode.selective, CatalogRoutingMode.smartSafe, CatalogRoutingMode.full}.contains(expectedMode) &&
      localDpiHosts.isNotEmpty) {
    meta['local_dpi'] = {
      'mode': switch (expectedMode) {
        CatalogRoutingMode.full => 'full',
        CatalogRoutingMode.smartSafe => 'smart_safe',
        _ => 'selective',
      }, 'platform': hostPlatform.name,
      'catalog_envelope': policy.catalog.canonicalEnvelopeJson,
      'catalog_sha256': policy.payloadSha256,
      'revision': policy.revision, 'security_revision': policy.securityRevision,
      'access_state': policy.accessState,
      'services': localDpiHosts,
    };
  }
  if (meta.isNotEmpty) {
    config['_meta'] = meta;
  } else {
    config.remove('_meta');
  }
  return payload.copyWith(configPayload: jsonEncode(config), lanScopeVersion: 1, lanSubnets: lanSubnets);
}

Set<String> localDpiServiceIdsForPayload(ManagedProfilePayload payload) {
  final config = _routingMap(jsonDecode(payload.configPayload));
  return _routingMap(_routingMap(_routingMap(config['_meta'])['local_dpi'])['services']).keys.toSet();
}

const _windowsProcessKeys = ['process_name', 'process_path', 'process_path_regex'];

const _steamDownloadSuffix = 'steamcontent.com';
const _steamDownloadHosts = [
  'steampipe.akamaized.net',
  'steampipe-kr.akamaized.net',
  'steampipe-partner.akamaized.net',
  'steam.cdn.on.net',
  'steam.cdn.orcon.net.nz',
  'steam.cdn.slingshot.co.nz',
  'steam.cdn.webra.ru',
];

bool _windowsSteamDownloadsDirect(HostPlatform? platform, RouteMode mode) =>
    platform == HostPlatform.windows &&
    (mode == RouteMode.fullTunnel || mode == RouteMode.allExceptRu);

Map<String, dynamic>? _windowsSteamDownloadRoute(
  HostPlatform platform,
  RouteMode mode,
  String direct,
) {
  if (!_windowsSteamDownloadsDirect(platform, mode)) return null;
  return {
    'domain_suffix': const [_steamDownloadSuffix],
    'domain': _steamDownloadHosts,
    'network': 'tcp',
    'port': const [80, 443],
    'action': 'route',
    'outbound': direct,
  };
}

Map<String, dynamic> _windowsNativeProbeRoute(String vpn) => {
  'domain': protectedProbeHosts,
  'network': 'tcp',
  'port': const [443],
  'process_name': const ['pokrov_service.exe'],
  'action': 'route',
  'outbound': vpn,
};

List<Map<String, dynamic>> _windowsCatalogAppScopeRules(
    Map<String, dynamic> route, Map<String, dynamic> tun,
    RouteMode mode, String vpn, String direct) {
  if (tun['auto_route'] != true || tun['strict_route'] != true) {
    throw const RoutingCatalogFailure('catalog_tun_scope_missing');
  }
  final selected = mode == RouteMode.selectedApps;
  final matches = <Map<String, dynamic>>[];
  for (final rule in _routingListOfMaps(route['rules'])) {
    if (_routingText(rule['outbound']) != (selected ? vpn : direct) ||
        !_windowsProcessKeys.any(rule.containsKey)) continue;
    final keys = rule.keys.where(_windowsProcessKeys.contains).toList();
    final values = keys.length == 1 ? rule[keys.single] : null;
    if (keys.length != 1 || values is! List || values.isEmpty ||
        values.any((value) => value is! String || value.isEmpty) ||
        rule.keys.any((key) => !_windowsProcessKeys.contains(key) &&
            key != 'outbound' && key != 'action') ||
        (_routingText(rule['action']).isNotEmpty && rule['action'] != 'route')) {
      throw const RoutingCatalogFailure('catalog_process_scope_invalid');
    }
    matches.add({keys.single: values});
  }
  if (matches.isEmpty) {
    throw const RoutingCatalogFailure('catalog_process_scope_invalid');
  }
  if (!selected) {
    return [for (final match in matches) {...match, 'action': 'route', 'outbound': direct}];
  }
  // A failed owner lookup must never look like an unselected application.
  // Only a known owner outside the selected EXE/helper rules bypasses VPN.
  return [
    {
      'type': 'logical', 'mode': 'and',
      'rules': [
        {'process_path_regex': ['.+']},
        {'type': 'logical', 'mode': 'or', 'rules': matches, 'invert': true},
      ],
      'action': 'route', 'outbound': direct,
    },
    {'process_path_regex': ['.+'], 'invert': true, 'action': 'reject'},
  ];
}

void _protectWindowsAppDns(Map<String, dynamic> config,
    PokrovRoutingPreferences preferences, {required String vpn,
      required String vpnDns, required String directDns}) {
  if (preferences.effectiveDnsTransport == PokrovDnsTransport.direct) {
    throw const RoutingCatalogFailure('catalog_process_dns_transport_unsupported');
  }
  final dns = _routingMap(config['dns']);
  final servers = _routingListOfMaps(dns['servers']);
  final resolver = servers.where((server) => server['tag'] == vpnDns).firstOrNull;
  if (resolver == null || resolver['detour'] != vpn ||
      resolver['type'] == 'local' || resolver['address'] == 'local') {
    throw const RoutingCatalogFailure('catalog_dns_lane_invalid');
  }
  final bootstrapDomains = <String>{
    for (final outbound in [..._routingListOfMaps(config['outbounds']),
        ..._routingListOfMaps(config['endpoints'])])
      if (_routingText(outbound['server']).isNotEmpty &&
          InternetAddress.tryParse(_routingText(outbound['server'])) == null)
        _routingText(outbound['server']),
  }.toList()..sort();
  final blocked = servers.where((server) =>
      _routingText(server['address']).startsWith('rcode://'))
      .map((server) => server['tag']).toSet();
  // Windows DNS Client owns shared queries. Protect them independently of
  // process/domain Direct data rules; only tunnel bootstrap uses direct DNS.
  bool isBootstrapRule(Map<String, dynamic> rule) {
    final domains = rule['domain'];
    return rule['server'] == directDns && domains is List && domains.isNotEmpty &&
        domains.every(bootstrapDomains.contains) &&
        rule.keys.every(const ['domain', 'server', 'action'].contains);
  }
  dns['rules'] = [
    for (final rule in _routingListOfMaps(dns['rules']))
      if (!_windowsProcessKeys.any(rule.containsKey))
        if (_routingText(rule['server']).isEmpty || blocked.contains(rule['server']) ||
            isBootstrapRule(rule))
          rule
        else
          {...rule, 'server': vpnDns},
  ];
  dns['final'] = vpnDns;
  dns['independent_cache'] = true;
  dns['disable_expire'] = false;
  config['dns'] = dns;
}

const Map<PokrovPurposeRoute, List<String>> _purposeDomains = {
  PokrovPurposeRoute.video: <String>[
    'youtube.com',
    'youtu.be',
    'googlevideo.com',
    'netflix.com',
    'vimeo.com',
  ],
  PokrovPurposeRoute.ai: <String>[
    'openai.com',
    'chatgpt.com',
    'oaistatic.com',
    'oaiusercontent.com',
    'gemini.google.com',
    'notebooklm.google.com',
    'aistudio.google.com',
    'ai.google.dev',
    'generativelanguage.googleapis.com',
    'anthropic.com',
    'claude.ai',
    'perplexity.ai',
  ],
  PokrovPurposeRoute.social: <String>[
    'instagram.com',
    'facebook.com',
    'x.com',
    'twitter.com',
    'discord.com',
  ],
  PokrovPurposeRoute.games: <String>[
    'steampowered.com',
    'steamcommunity.com',
    'epicgames.com',
    'playstation.com',
    'xbox.com',
    'xboxlive.com',
    'xboxservices.com',
    'gamepass.com',
  ],
  PokrovPurposeRoute.ruDirect: <String>[
    'ru',
    'xn--p1ai',
    'su',
    'gosuslugi.ru',
    'sberbank.ru',
    'tinkoff.ru',
    'ozon.ru',
    'wildberries.ru',
  ],
};

List<String> pokrovPurposeDomains(PokrovPurposeRoute purpose) =>
    List<String>.unmodifiable(_purposeDomains[purpose]!);

(String, PokrovRouteMatchType)? _normalizeRouteMatch(String raw) {
  var value = raw.trim().toLowerCase();
  if (value.isEmpty || value.length > 253 || value.contains(RegExp(r'\s'))) {
    return null;
  }
  if (value.contains('/')) {
    final parts = value.split('/');
    if (parts.length == 2) {
      final address = InternetAddress.tryParse(parts.first);
      final prefix = int.tryParse(parts.last);
      final maxPrefix = address?.type == InternetAddressType.IPv4 ? 32 : 128;
      if (address != null &&
          prefix != null &&
          prefix >= 0 &&
          prefix <= maxPrefix) {
        return ('${address.address}/$prefix', PokrovRouteMatchType.subnet);
      }
    }
    return null;
  }
  final address = InternetAddress.tryParse(value);
  if (address != null) {
    return (address.address, PokrovRouteMatchType.ip);
  }
  if (value.startsWith('*.')) {
    value = value.substring(2);
  }
  if (value.endsWith('.')) {
    value = value.substring(0, value.length - 1);
  }
  final domainPattern = RegExp(
    r'^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  return domainPattern.hasMatch(value)
      ? (value, PokrovRouteMatchType.domain)
      : null;
}

Uri? _parseDnsUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.toString().length > 240) {
    return null;
  }
  return uri;
}

String? pokrovDnsUrlValidationError(String raw) {
  final uri = _parseDnsUrl(raw);
  if (uri == null) return 'Нужен полный безопасный адрес https://…';
  if (uri.hasQuery || uri.hasFragment) {
    return 'Параметры после ? и фрагменты после # в DoH-адресе пока не поддерживаются.';
  }
  return null;
}

String? _normalizeDnsUrl(String raw) =>
    pokrovDnsUrlValidationError(raw) == null ? Uri.parse(raw.trim()).toString() : null;

bool _routeOverrideMatches(
  PokrovRouteOverride rule,
  String destination,
  PokrovRouteMatchType destinationType,
) {
  if (rule.matchType == PokrovRouteMatchType.domain &&
      destinationType == PokrovRouteMatchType.domain) {
    return _domainMatches(destination, rule.value);
  }
  if (rule.matchType == PokrovRouteMatchType.ip &&
      destinationType == PokrovRouteMatchType.ip) {
    return destination == rule.value;
  }
  if (rule.matchType == PokrovRouteMatchType.subnet &&
      destinationType == PokrovRouteMatchType.ip) {
    return _ipInSubnet(destination, rule.value);
  }
  return destination == rule.value;
}

bool _domainMatches(String domain, String suffix) {
  return domain == suffix || domain.endsWith('.$suffix');
}

bool _ipInSubnet(String ipText, String subnetText) {
  final parts = subnetText.split('/');
  if (parts.length != 2) return false;
  final ip = InternetAddress.tryParse(ipText);
  final network = InternetAddress.tryParse(parts.first);
  final prefix = int.tryParse(parts.last);
  if (ip == null ||
      network == null ||
      prefix == null ||
      ip.type != network.type) {
    return false;
  }
  final fullBytes = prefix ~/ 8;
  final remainingBits = prefix.remainder(8);
  for (var index = 0; index < fullBytes; index += 1) {
    if (ip.rawAddress[index] != network.rawAddress[index]) return false;
  }
  if (remainingBits == 0) return true;
  final mask = (0xff << (8 - remainingBits)) & 0xff;
  return (ip.rawAddress[fullBytes] & mask) ==
      (network.rawAddress[fullBytes] & mask);
}

String _resolveProxyTag(
  List<Map<String, dynamic>> outbounds,
  List<Map<String, dynamic>> endpoints,
  Map<String, dynamic> route,
) {
  final finalTag = _routingText(route['final']);
  final finalOutbound = outbounds
      .where((item) => _routingText(item['tag']) == finalTag)
      .firstOrNull;
  if (finalOutbound != null &&
      !_nonProxyTypes
          .contains(_routingText(finalOutbound['type']).toLowerCase())) {
    return finalTag;
  }
  final finalEndpoint = endpoints
      .where((item) => _routingText(item['tag']) == finalTag)
      .firstOrNull;
  if (finalEndpoint != null && _routingText(finalEndpoint['type']).isNotEmpty) {
    return finalTag;
  }
  // Selected Windows processes can target a later selector or an endpoint
  // while other traffic has a direct final. Follow that existing target.
  final proxyTags = <String>{
    for (final outbound in outbounds)
      if (!_nonProxyTypes.contains(_routingText(outbound['type']).toLowerCase()))
        _routingText(outbound['tag']),
    for (final endpoint in endpoints)
      if (_routingText(endpoint['type']).isNotEmpty)
        _routingText(endpoint['tag']),
  }..remove('');
  for (final rule in _routingListOfMaps(route['rules'])) {
    final tag = _routingText(rule['outbound']);
    if (_windowsProcessKeys.any(rule.containsKey) && proxyTags.contains(tag)) {
      return tag;
    }
  }
  for (final preferredType in const <String>['selector', 'urltest']) {
    final tag = _findOutboundByType(outbounds, preferredType);
    if (tag.isNotEmpty) return tag;
  }
  for (final outbound in outbounds) {
    final type = _routingText(outbound['type']).toLowerCase();
    final tag = _routingText(outbound['tag']);
    if (tag.isNotEmpty && !_nonProxyTypes.contains(type)) return tag;
  }
  // Selected Windows processes can use an AWG endpoint while unselected
  // traffic has a direct final. Follow the existing route, not an unused peer.
  final endpointTags = endpoints
      .where((endpoint) => _routingText(endpoint['type']).isNotEmpty)
      .map((endpoint) => _routingText(endpoint['tag']))
      .where((tag) => tag.isNotEmpty)
      .toSet();
  for (final rule in _routingListOfMaps(route['rules'])) {
    final tag = _routingText(rule['outbound']);
    if (endpointTags.contains(tag)) return tag;
  }
  return '';
}

const Set<String> _nonProxyTypes = <String>{'direct', 'block', 'dns'};

String _findOutboundByType(
  List<Map<String, dynamic>> outbounds,
  String type,
) {
  return _routingText(
    outbounds
        .where(
          (item) => _routingText(item['type']).toLowerCase() == type,
        )
        .firstOrNull?['tag'],
  );
}

void _appendUniqueRule(
  List<Map<String, dynamic>> rules,
  Map<String, dynamic> rule,
) {
  if (!rules.any((existing) => _sameRoutingRule(existing, rule))) {
    rules.add(rule);
  }
}

bool _sameRoutingRule(Map<String, dynamic> left, Map<String, dynamic> right) {
  return jsonEncode(left) == jsonEncode(right);
}

String _routingText(Object? value) =>
    value == null ? '' : value.toString().trim();

List<Object?> _routingList(Object? value) =>
    value is List ? value.cast<Object?>() : const <Object?>[];

Map<String, dynamic> _routingMap(Object? value) {
  if (value is! Map) return <String, dynamic>{};
  return value.map((key, item) => MapEntry(key.toString(), item));
}

List<Map<String, dynamic>> _routingListOfMaps(Object? value) {
  if (value is! List) return <Map<String, dynamic>>[];
  return value
      .whereType<Map>()
      .map((item) => item.map((key, value) => MapEntry(key.toString(), value)))
      .toList(growable: true);
}

extension<T> on Iterable<T> {
  T? get firstOrNull {
    final iterator = this.iterator;
    return iterator.moveNext() ? iterator.current : null;
  }
}
