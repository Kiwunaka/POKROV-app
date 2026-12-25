library pokrov_core_domain;

/// Compiled Core ingredients, not profile permission or connectivity proof.
enum RuntimeTransportFeature {
  dnsttVless('dnstt_vless_v1'),
  mtsVless('mts_vless_v1'),
  avitoVless('avito_vless_v1'),
  roomHy2('pokrov_room_hy2_v1'),
  bitrixBoardHy2('pokrov_bitrix_board_hy2_v1'),
  roomVless('pokrov_room_vless_v1'),
  vkVless('vk_vless_v1'),
  atsLease('pokrov_ats_lease_v1'),
  awg31('pokrov_awg31_endpoint_v1'),
  psiphonTcp('pokrov_psiphon_tcp_v1'),
  warpMasqueH2('pokrov_warp_masque_h2_v1'),
  telegramWs('pokrov_telegram_ws_v1'),
  grpc('singbox_grpc_v1'),
  hysteria2('singbox_hysteria2_v1'),
  naiveH2('singbox_naive_h2_v1'),
  reality('singbox_reality_v1'),
  tls('singbox_tls_v1'),
  utls('singbox_utls_v1'),
  vless('singbox_vless_v1'),
  xhttp('singbox_xhttp_v1'),
  slipstreamVless('slipstream_vless_v1'),
  youtubeFailover('pokrov_youtube_failover_v1');

  const RuntimeTransportFeature(this.wireName);
  final String wireName;
}

const rtcRoomProviders = {'mtslink', 'ktalk'};
const hy2RoomProviders = {'vk_teams', 'yandex_board', 'bitrix_board'};
const pairedRoomProviders = {...hy2RoomProviders, ...rtcRoomProviders};

bool validPairedRoom(Map<String, Object?> leaf) {
  final room = leaf['pokrov_room'];
  if (room is! Map || room.length != 3 ||
      leaf['server'] != 'room.invalid' || leaf['server_port'] != 443 ||
      leaf['tag'] != 'pokrov-${room['provider']}') return false;
  if (rtcRoomProviders.contains(room['provider'])) {
    final tls = leaf['tls'];
    if (leaf['type'] != 'vless' || leaf['flow'] != 'xtls-rprx-vision' ||
        leaf['packet_encoding'] != 'xudp' || leaf.containsKey('network') ||
        leaf.containsKey('detour') || leaf.containsKey('transport') ||
        tls is! Map || tls['enabled'] != true || tls['insecure'] == true ||
        tls['reality'] is! Map || tls['reality']['enabled'] != true ||
        tls['utls'] is! Map || tls['utls']['enabled'] != true) return false;
  } else if (leaf['type'] != 'hysteria2' || leaf['disable_path_mtu_discovery'] != true) {
    return false;
  }
  final pairing = room['pairing'];
  final invitation = room['invitation'];
  if (pairing is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(pairing) ||
      invitation is! String) return false;
  return switch (room['provider']) {
    'mtslink' => RegExp(r'^https://my\.mts-link\.ru/j/[0-9]{1,20}/[a-zA-Z0-9_-]{1,96}$').hasMatch(invitation),
    'ktalk' => RegExp(r'^https://[a-z0-9][a-z0-9-]{0,62}\.ktalk\.ru/[a-z0-9]{1,96}$').hasMatch(invitation),
    'vk_teams' => RegExp(r'^https://calls\.myteam\.mail\.ru/join/[A-Za-z0-9_-]{20,256}$').hasMatch(invitation),
    'yandex_board' => RegExp(r'^https://boards\.yandex\.ru/whiteboard/\?hash=[a-f0-9]{32}$').hasMatch(invitation),
    'bitrix_board' => RegExp(r'^https://bitrix24public\.com/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.bitrix24\.ru/docs/pub/s/[a-f0-9]{32}/?$').hasMatch(invitation),
    _ => false,
  };
}

enum HostPlatform {
  android,
  ios,
  linux,
  macos,
  windows,
}

/// Public server candidates. Connection material belongs to the managed profile.
class TransportCandidateCatalog {
  TransportCandidateCatalog({required this.revision,
    required this.selectedCandidateRef, required List<TransportCandidate> candidates})
      : candidates = List.unmodifiable(candidates);

  final String revision;
  final String selectedCandidateRef;
  final List<TransportCandidate> candidates;

  TransportCandidate get selected =>
      candidates.singleWhere((candidate) => candidate.candidateRef == selectedCandidateRef);
}

class TransportCandidate {
  TransportCandidate({required this.candidateRef, required this.profileRef,
    required this.nodeCode, required this.countryCode, required this.protocol,
    required this.transport, required this.protection, required this.priority,
    required this.network, required this.flow, required this.minimumClientRelease,
    required this.minimumCoreRelease, required Set<HostPlatform> platforms,
    required Set<RuntimeTransportFeature> requiredFeatures, this.warpMode,
    this.family = 'ipv4', this.deliveryEndpointId, this.endpointGeneration, this.bridgeId, this.displayName})
      : platforms = Set.unmodifiable(platforms), requiredFeatures = Set.unmodifiable(requiredFeatures);

  final String candidateRef, profileRef, nodeCode, countryCode;
  final String? displayName;
  final String protocol, transport, protection, network, flow;
  /// Address family of the first transport hop, independent of the TUN lane.
  final String family;
  final String? deliveryEndpointId;
  final int? endpointGeneration;
  /// Admitted bridge ingress; node and country still identify the exit.
  final String? bridgeId;
  /// Null for an ordinary route. WARP last has no known country of exit.
  final String? warpMode;
  final int priority;
  final String minimumClientRelease;
  final String? minimumCoreRelease;
  final Set<HostPlatform> platforms;
  final Set<RuntimeTransportFeature> requiredFeatures;

  bool get usesWhitelistTransport =>
      warpMode == null && const {'mts', 'vk', 'dnstt', 'slipstream', 'avito', 'bitrix', ...pairedRoomProviders}.contains(transport);

  /// Location selection follows the Node; WARP's final exit stays unknown.
  String nodeCountryCode(Iterable<TransportCandidate> catalogCandidates) {
    if (warpMode != 'warp_over_proxy') return countryCode;
    for (final candidate in catalogCandidates) {
      if (candidate.nodeCode == nodeCode && candidate.profileRef == profileRef &&
          candidate.warpMode == null) return candidate.countryCode;
    }
    return countryCode;
  }
}

enum ClientPlatform {
  android,
  ios,
  linux,
  macos,
  windows,
}

enum RuntimeCore {
  singBox,
  xray,
}

enum AccessLane {
  trialPremium,
  bonusPremium,
  paidUnlimited,
  freeMonthly,
  freeSoftMode,
  expiredOrBlocked,
}

enum RouteMode {
  fullTunnel,
  selectedApps,
  excludedApps,
  allExceptRu,
  selectiveServices,
}

enum TransportKind {
  vlessReality,
  vmess,
  trojan,
  xhttp,
}

enum VariantAvailability {
  live,
  gated,
}

extension HostPlatformPresentation on HostPlatform {
  String get label {
    switch (this) {
      case HostPlatform.android:
        return 'Android';
      case HostPlatform.ios:
        return 'iOS';
      case HostPlatform.linux:
        return 'Linux';
      case HostPlatform.macos:
        return 'macOS';
      case HostPlatform.windows:
        return 'Windows';
    }
  }

  bool get supportsSelectedAppsMode {
    switch (this) {
      case HostPlatform.android:
      case HostPlatform.windows:
        return true;
      case HostPlatform.ios:
      case HostPlatform.linux:
      case HostPlatform.macos:
        return false;
    }
  }
}

extension ClientPlatformPresentation on ClientPlatform {
  String get label {
    switch (this) {
      case ClientPlatform.android:
        return 'Android';
      case ClientPlatform.ios:
        return 'iOS';
      case ClientPlatform.linux:
        return 'Linux';
      case ClientPlatform.macos:
        return 'macOS';
      case ClientPlatform.windows:
        return 'Windows';
    }
  }
}

extension RuntimeCorePresentation on RuntimeCore {
  String get label {
    switch (this) {
      case RuntimeCore.singBox:
        return 'sing-box';
      case RuntimeCore.xray:
        return 'xray';
    }
  }
}

extension AccessLanePresentation on AccessLane {
  String get label {
    switch (this) {
      case AccessLane.trialPremium:
        return 'Пробный период';
      case AccessLane.bonusPremium:
        return 'Бонусный доступ';
      case AccessLane.paidUnlimited:
        return 'Премиум';
      case AccessLane.freeMonthly:
        return 'Базовый режим';
      case AccessLane.freeSoftMode:
        return 'Лимит закончился';
      case AccessLane.expiredOrBlocked:
        return 'Доступ не активен';
    }
  }

  String get summary {
    switch (this) {
      case AccessLane.trialPremium:
        return '5 дней полного доступа без карты на первом устройстве.';
      case AccessLane.bonusPremium:
        return 'Доступ продлён за счёт бонусных дней.';
      case AccessLane.paidUnlimited:
        return 'Месячного лимита трафика нет. Выбирай любой доступный сервер.';
      case AccessLane.freeMonthly:
        return 'В базовом режиме доступен бесплатный сервер. Лимит трафика обновляется каждый месяц.';
      case AccessLane.freeSoftMode:
        return 'Если месячный лимит закончился, приложение покажет продление и поддержку.';
      case AccessLane.expiredOrBlocked:
        return 'Продли или активируй доступ, чтобы снова подключиться.';
    }
  }
}

extension RouteModePresentation on RouteMode {
  String get label {
    switch (this) {
      case RouteMode.fullTunnel:
        return 'Всё устройство';
      case RouteMode.selectiveServices:
        return 'Выбранные сервисы';
      case RouteMode.selectedApps:
        return 'Выбранные приложения';
      case RouteMode.excludedApps:
        return 'Кроме выбранных';
      case RouteMode.allExceptRu:
        return 'Всё, кроме РФ';
    }
  }

  String get summary {
    switch (this) {
      case RouteMode.fullTunnel:
        return 'Весь трафик этого устройства идет через POKROV.';
      case RouteMode.selectiveServices:
        return 'Выбранные сервисы используют защищённый маршрут. Остальной трафик идёт напрямую; это не защита всего устройства.';
      case RouteMode.selectedApps:
        return 'POKROV используют только выбранные приложения. Остальное идет напрямую.';
      case RouteMode.excludedApps:
        return 'Выбранные приложения идут напрямую. Остальное — через POKROV.';
      case RouteMode.allExceptRu:
        return 'Российские и локальные сервисы идут напрямую, остальное — через POKROV.';
    }
  }
}

extension TransportKindPresentation on TransportKind {
  String get label {
    switch (this) {
      case TransportKind.vlessReality:
        return 'VLESS+REALITY';
      case TransportKind.vmess:
        return 'VMess';
      case TransportKind.trojan:
        return 'Trojan';
      case TransportKind.xhttp:
        return 'XHTTP';
    }
  }
}

extension VariantAvailabilityPresentation on VariantAvailability {
  String get label {
    switch (this) {
      case VariantAvailability.live:
        return 'Готово';
      case VariantAvailability.gated:
        return 'Закрыто до запуска';
    }
  }
}

class ProgramScope {
  const ProgramScope({
    required this.publicReleaseTargets,
    required this.readinessOnlyTargets,
  });

  final List<ClientPlatform> publicReleaseTargets;
  final List<ClientPlatform> readinessOnlyTargets;

  String get publicReleaseSummary =>
      publicReleaseTargets.map((platform) => platform.label).join(', ');

  String get readinessOnlySummary =>
      readinessOnlyTargets.map((platform) => platform.label).join(', ');
}

class FreeTierPolicy {
  const FreeTierPolicy({
    required this.enabled,
    required this.trafficGb,
    required this.periodDays,
    required this.speedMbps,
    required this.deviceLimit,
    required this.nodePool,
  });

  final bool enabled;
  final int trafficGb;
  final int periodDays;
  final int speedMbps;
  final int deviceLimit;
  final String nodePool;

  String get quotaSummary =>
      enabled ? '$trafficGb ГБ на $periodDays дней' : 'Отключено';
  String get speedSummary =>
      enabled ? 'до $speedMbps Мбит/с на IP' : 'Отключено';
  String get deviceSummary =>
      deviceLimit == 1 ? '1 устройство' : 'до $deviceLimit устройств';
  String get nodePoolLabel => enabled
      ? (nodePool.trim().toLowerCase() == 'nl-free'
          ? 'Бесплатный узел'
          : nodePool)
      : 'Отключено';
}

class RuntimeProfile {
  const RuntimeProfile({
    required this.defaultCore,
    required this.advancedFallbackCore,
    required this.defaultRouteMode,
    required this.supportedRouteModes,
    required this.trialDays,
    required this.telegramBonusDays,
    required this.freeTier,
    required this.allowsExternalCheckoutOnly,
    required this.firstPartyPromosOnly,
  });

  final RuntimeCore defaultCore;
  final RuntimeCore advancedFallbackCore;
  final RouteMode defaultRouteMode;
  final List<RouteMode> supportedRouteModes;
  final int trialDays;
  final int telegramBonusDays;
  final FreeTierPolicy freeTier;
  final bool allowsExternalCheckoutOnly;
  final bool firstPartyPromosOnly;

  String get supportedRouteSummary =>
      supportedRouteModes.map((mode) => mode.label).join(', ');
}

class SmartConnectProfile {
  const SmartConnectProfile({
    required this.eligible,
    required this.fallbackRequired,
    required this.shortlistReason,
    required this.shortlistLimit,
    required this.shortlistRevision,
    required this.transportProfile,
    required this.profileRevision,
    required this.fallbackOrder,
    required this.shortlist,
    required this.stickiness,
  });

  final bool eligible;
  final bool fallbackRequired;
  final String shortlistReason;
  final int shortlistLimit;
  final String shortlistRevision;
  final String transportProfile;
  final String profileRevision;
  final List<String> fallbackOrder;
  final List<SmartConnectNode> shortlist;
  final SmartConnectStickiness stickiness;

  static SmartConnectProfile? tryParse(Object? value) {
    if (value is! Map) {
      return null;
    }
    final json = value.map((key, value) => MapEntry(key.toString(), value));
    return SmartConnectProfile(
      eligible: _readBool(json['eligible']),
      fallbackRequired: _readBool(json['fallback_required']),
      shortlistReason: _readText(json['shortlist_reason']),
      shortlistLimit: _readInt(json['shortlist_limit']),
      shortlistRevision: _readText(json['shortlist_revision']),
      transportProfile: _readText(json['transport_profile']),
      profileRevision: _readText(json['profile_revision']),
      fallbackOrder: _readStringList(json['fallback_order']),
      shortlist: _readMapList(json['shortlist'])
          .map(SmartConnectNode.fromJson)
          .toList(growable: false),
      stickiness: SmartConnectStickiness.fromJson(
        _readMap(json['stickiness']),
      ),
    );
  }
}

class SmartConnectNode {
  const SmartConnectNode({
    required this.code,
    required this.country,
    required this.rank,
    required this.rankHint,
    this.probeHost = '',
    this.probePort = 0,
    this.outboundTag = '',
  });

  final String code;
  final String country;
  final int rank;
  final SmartConnectRankHint rankHint;
  final String probeHost;
  final int probePort;
  final String outboundTag;

  factory SmartConnectNode.fromJson(Map<String, dynamic> json) {
    final probe = _readMap(json['probe']);
    return SmartConnectNode(
      code: _readText(json['code']),
      country: _readText(json['country']),
      rank: _readInt(json['rank']),
      rankHint: SmartConnectRankHint.fromJson(_readMap(json['rank_hint'])),
      probeHost: _readText(probe['host'] ?? json['probe_host']),
      probePort: _readInt(probe['port'] ?? json['probe_port']),
      outboundTag: _readText(json['outbound_tag'] ?? json['outboundTag']),
    );
  }
}

class SmartConnectRankHint {
  const SmartConnectRankHint({
    required this.healthScore,
    required this.cpuPercent,
    required this.panelLatencyMs,
    required this.backendPenalty,
    required this.cpuPenalty,
    required this.stickyPreferred,
  });

  final double healthScore;
  final double cpuPercent;
  final int? panelLatencyMs;
  final int backendPenalty;
  final int cpuPenalty;
  final bool stickyPreferred;

  factory SmartConnectRankHint.fromJson(Map<String, dynamic> json) {
    return SmartConnectRankHint(
      healthScore: _readDouble(json['health_score']),
      cpuPercent: _readDouble(json['cpu_percent']),
      panelLatencyMs: _readNullableInt(json['panel_latency_ms']),
      backendPenalty: _readInt(json['backend_penalty']),
      cpuPenalty: _readInt(json['cpu_penalty']),
      stickyPreferred: _readBool(json['sticky_preferred']),
    );
  }
}

class SmartConnectStickiness {
  const SmartConnectStickiness({
    required this.preferredNodeCode,
    required this.thresholdPercent,
    required this.latestSampleAt,
    required this.stickinessApplied,
  });

  final String preferredNodeCode;
  final int thresholdPercent;
  final String latestSampleAt;
  final bool stickinessApplied;

  factory SmartConnectStickiness.fromJson(Map<String, dynamic> json) {
    return SmartConnectStickiness(
      preferredNodeCode: _readText(json['preferred_node_code']),
      thresholdPercent: _readInt(json['threshold_percent']),
      latestSampleAt: _readText(json['latest_sample_at']),
      stickinessApplied: _readBool(json['stickiness_applied']),
    );
  }
}

class LocationVariant {
  const LocationVariant({
    required this.kind,
    this.availability = VariantAvailability.live,
    this.note = '',
  });

  final TransportKind kind;
  final VariantAvailability availability;
  final String note;

  bool get isLive => availability == VariantAvailability.live;
}

class LocationCluster {
  const LocationCluster({
    required this.code,
    required this.label,
    required this.city,
    required this.countryCode,
    required this.variants,
    this.recommendedLane = '',
  });

  final String code;
  final String label;
  final String city;
  final String countryCode;
  final List<LocationVariant> variants;
  final String recommendedLane;

  String get heading => '$label · $city';
}

Map<String, dynamic> _readMap(Object? value) {
  if (value is! Map) {
    return const <String, dynamic>{};
  }
  return value.map((key, value) => MapEntry(key.toString(), value));
}

List<Map<String, dynamic>> _readMapList(Object? value) {
  if (value is! List) {
    return const <Map<String, dynamic>>[];
  }
  return value.whereType<Map>().map(_readMap).toList(growable: false);
}

List<String> _readStringList(Object? value) {
  if (value is! List) {
    return const <String>[];
  }
  return value
      .map((item) => item.toString().trim())
      .where((item) => item.isNotEmpty)
      .toList(growable: false);
}

String _readText(Object? value) => value?.toString().trim() ?? '';

bool _readBool(Object? value) {
  if (value is bool) {
    return value;
  }
  final text = _readText(value).toLowerCase();
  return text == 'true' || text == '1' || text == 'yes';
}

int _readInt(Object? value) => _readNullableInt(value) ?? 0;

int? _readNullableInt(Object? value) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.round();
  }
  return int.tryParse(_readText(value));
}

double _readDouble(Object? value) {
  if (value is num) {
    return value.toDouble();
  }
  return double.tryParse(_readText(value)) ?? 0;
}
