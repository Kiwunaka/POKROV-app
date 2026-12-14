part of pokrov_app_shell;

const _clientExperienceStateVersion = 1;

enum PokrovInterfaceMode { simple, advanced }

enum PokrovProtectionEventTone { success, warning, error, neutral }

class PokrovProtectionEvent {
  const PokrovProtectionEvent({
    required this.id,
    required this.kind,
    required this.title,
    required this.detail,
    required this.occurredAt,
    required this.tone,
  });

  final String id;
  final String kind;
  final String title;
  final String detail;
  final String occurredAt;
  final PokrovProtectionEventTone tone;

  factory PokrovProtectionEvent.fromJson(Map<String, dynamic> json) {
    final toneName = _experienceText(json['tone']);
    return PokrovProtectionEvent(
      id: _boundedExperienceText(json['id'], maxLength: 80),
      kind: _boundedExperienceText(json['kind'], maxLength: 32),
      title: _boundedExperienceText(json['title'], maxLength: 80),
      detail: _boundedExperienceText(json['detail'], maxLength: 180),
      occurredAt: _validExperienceIso(json['occurredAt']),
      tone: PokrovProtectionEventTone.values.firstWhere(
        (item) => item.name == toneName,
        orElse: () => PokrovProtectionEventTone.neutral,
      ),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'kind': kind,
        'title': title,
        'detail': detail,
        'occurredAt': occurredAt,
        'tone': tone.name,
      };
}

class PokrovPostConnectShortcut {
  const PokrovPostConnectShortcut({
    required this.id,
    required this.label,
    required this.href,
  });

  final String id;
  final String label;
  final Uri href;

  static PokrovPostConnectShortcut? tryCreate({
    required String label,
    required String href,
  }) {
    final normalizedLabel = label.trim();
    final uri = Uri.tryParse(href.trim());
    if (normalizedLabel.isEmpty ||
        normalizedLabel.length > 40 ||
        uri == null ||
        uri.scheme.toLowerCase() != 'https' ||
        uri.host.trim().isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    final id = base64Url
        .encode(
            utf8.encode('${normalizedLabel.toLowerCase()}|${uri.toString()}'))
        .replaceAll('=', '');
    return PokrovPostConnectShortcut(
      id: id.length > 72 ? id.substring(0, 72) : id,
      label: normalizedLabel,
      href: uri,
    );
  }

  factory PokrovPostConnectShortcut.fromJson(Map<String, dynamic> json) {
    return tryCreate(
          label: _experienceText(json['label']),
          href: _experienceText(json['href']),
        ) ??
        PokrovPostConnectShortcut(
          id: '',
          label: '',
          href: Uri.https('invalid.local', '/'),
        );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'label': label,
        'href': href.toString(),
      };
}

class PokrovClientExperienceState {
  const PokrovClientExperienceState({
    required this.favoriteNodeCodes,
    this.favoriteCountryCodes = const [],
    required this.recentNodeCodes,
    required this.protectionEvents,
    required this.postConnectShortcuts,
    required this.cachedLocations,
    required this.locationsCachedAt,
    required this.cachedNotifications,
    required this.notificationsCachedAt,
    this.notificationCacheOwner = '',
    this.preferredNodeCode = '',
    this.preferredVariantId = 'direct',
    this.interfaceMode = PokrovInterfaceMode.simple,
    this.preferredCountryCode = '',
    this.preferredCandidateRef = '',
    this.autoWhitelistEnabled = true,
    this.automaticNodeQuarantineUntil = const <String, String>{},
    this.selectedAppIds = const <String>[],
    this.catalogVerifiedRuPreset = false,
    this.routingPreferences = const PokrovRoutingPreferences.defaults(),
    this.firstRouteScopeConfirmed = false,
    this.firstRouteScopeMode,
  });

  const PokrovClientExperienceState.empty()
      : favoriteNodeCodes = const <String>[],
        favoriteCountryCodes = const <String>[],
        recentNodeCodes = const <String>[],
        protectionEvents = const <PokrovProtectionEvent>[],
        postConnectShortcuts = const <PokrovPostConnectShortcut>[],
        cachedLocations = null,
        locationsCachedAt = '',
        cachedNotifications = null,
        notificationsCachedAt = '',
        notificationCacheOwner = '',
        preferredNodeCode = '',
        preferredVariantId = 'direct',
        interfaceMode = PokrovInterfaceMode.simple,
        preferredCountryCode = '',
        preferredCandidateRef = '',
        autoWhitelistEnabled = true,
        automaticNodeQuarantineUntil = const <String, String>{},
        selectedAppIds = const <String>[],
        catalogVerifiedRuPreset = false,
        routingPreferences = const PokrovRoutingPreferences.defaults(),
        firstRouteScopeConfirmed = false,
        firstRouteScopeMode = null;

  final List<String> favoriteNodeCodes;
  final List<String> favoriteCountryCodes;
  final List<String> recentNodeCodes;
  final List<PokrovProtectionEvent> protectionEvents;
  final List<PokrovPostConnectShortcut> postConnectShortcuts;
  final ClientLocationsCatalog? cachedLocations;
  final String locationsCachedAt;
  final ClientNotificationInbox? cachedNotifications;
  final String notificationsCachedAt;
  final String notificationCacheOwner;
  final String preferredNodeCode;
  final String preferredVariantId;
  final PokrovInterfaceMode interfaceMode;
  final String preferredCountryCode;
  final String preferredCandidateRef;
  final bool autoWhitelistEnabled;

  /// Short-lived device-local exclusions after a confirmed outbound failure.
  final Map<String, String> automaticNodeQuarantineUntil;

  /// Device-local identifiers for the selected-apps routing mode.
  final List<String> selectedAppIds;
  final bool catalogVerifiedRuPreset;
  final PokrovRoutingPreferences routingPreferences;
  final bool firstRouteScopeConfirmed;
  final RouteMode? firstRouteScopeMode;

  PokrovClientExperienceState copyWith({
    List<String>? favoriteNodeCodes,
    List<String>? favoriteCountryCodes,
    List<String>? recentNodeCodes,
    List<PokrovProtectionEvent>? protectionEvents,
    List<PokrovPostConnectShortcut>? postConnectShortcuts,
    Object? cachedLocations = _unchangedCache,
    String? locationsCachedAt,
    Object? cachedNotifications = _unchangedCache,
    String? notificationsCachedAt,
    String? notificationCacheOwner,
    String? preferredNodeCode,
    String? preferredVariantId,
    PokrovInterfaceMode? interfaceMode,
    String? preferredCountryCode,
    String? preferredCandidateRef,
    bool? autoWhitelistEnabled,
    Map<String, String>? automaticNodeQuarantineUntil,
    List<String>? selectedAppIds,
    bool? catalogVerifiedRuPreset,
    PokrovRoutingPreferences? routingPreferences,
    bool? firstRouteScopeConfirmed,
    RouteMode? firstRouteScopeMode,
  }) {
    return PokrovClientExperienceState(
      favoriteNodeCodes: favoriteNodeCodes ?? this.favoriteNodeCodes,
      favoriteCountryCodes: favoriteCountryCodes ?? this.favoriteCountryCodes,
      recentNodeCodes: recentNodeCodes ?? this.recentNodeCodes,
      protectionEvents: protectionEvents ?? this.protectionEvents,
      postConnectShortcuts: postConnectShortcuts ?? this.postConnectShortcuts,
      cachedLocations: identical(cachedLocations, _unchangedCache)
          ? this.cachedLocations
          : cachedLocations as ClientLocationsCatalog?,
      locationsCachedAt: locationsCachedAt ?? this.locationsCachedAt,
      cachedNotifications: identical(cachedNotifications, _unchangedCache)
          ? this.cachedNotifications
          : cachedNotifications as ClientNotificationInbox?,
      notificationsCachedAt:
          notificationsCachedAt ?? this.notificationsCachedAt,
      notificationCacheOwner: notificationCacheOwner ?? this.notificationCacheOwner,
      preferredNodeCode: preferredNodeCode ?? this.preferredNodeCode,
      preferredVariantId: preferredVariantId ?? this.preferredVariantId,
      interfaceMode: interfaceMode ?? this.interfaceMode,
      preferredCountryCode: preferredCountryCode ?? this.preferredCountryCode,
      preferredCandidateRef:
          preferredCandidateRef ?? this.preferredCandidateRef,
      autoWhitelistEnabled: autoWhitelistEnabled ?? this.autoWhitelistEnabled,
      automaticNodeQuarantineUntil:
          automaticNodeQuarantineUntil ?? this.automaticNodeQuarantineUntil,
      selectedAppIds: selectedAppIds ?? this.selectedAppIds,
      catalogVerifiedRuPreset:
          catalogVerifiedRuPreset ?? this.catalogVerifiedRuPreset,
      routingPreferences: routingPreferences ?? this.routingPreferences,
      firstRouteScopeConfirmed:
          firstRouteScopeConfirmed ?? this.firstRouteScopeConfirmed,
      firstRouteScopeMode: firstRouteScopeMode ?? this.firstRouteScopeMode,
    );
  }

  factory PokrovClientExperienceState.fromJson(Map<String, dynamic> json) {
    _clientExperienceVersion(json);
    final favorites =
        _experienceNodeCodes(json['favoriteNodeCodes'], limit: 50);
    final recents = _experienceNodeCodes(json['recentNodeCodes'], limit: 12);
    final events = _experienceListOfMaps(json['protectionEvents'])
        .map(PokrovProtectionEvent.fromJson)
        .where((item) => item.id.isNotEmpty && item.occurredAt.isNotEmpty)
        .take(20)
        .toList(growable: false);
    final shortcuts = _experienceListOfMaps(json['postConnectShortcuts'])
        .map(PokrovPostConnectShortcut.fromJson)
        .where((item) => item.id.isNotEmpty)
        .take(6)
        .toList(growable: false);
    final locationsJson = _experienceMap(json['cachedLocations']);
    final notificationsJson = _experienceMap(json['cachedNotifications']);
    final preferredCodes = _experienceNodeCodes(
      <Object?>[json['preferredNodeCode']],
      limit: 1,
    );
    final automaticNodeQuarantineUntil = _experienceNodeQuarantine(
      json['automaticNodeQuarantineUntil'],
    );
    final selectedAppIds = _experienceSelectedAppIds(json['selectedAppIds']);
    final preferredVariantId = normalizeClientLocationVariantId(
          _experienceText(json['preferredVariantId']),
        ) ??
        'direct';
    return PokrovClientExperienceState(
      favoriteNodeCodes: favorites,
      favoriteCountryCodes: _experienceNodeCodes(json['favoriteCountryCodes'], limit: 50)
          .where((code) => RegExp(r'^[a-z]{2}$').hasMatch(code))
          .map((code) => code.toUpperCase()).toList(growable: false),
      recentNodeCodes: recents,
      protectionEvents: events,
      postConnectShortcuts: shortcuts,
      cachedLocations: locationsJson.isEmpty
          ? null
          : ClientLocationsCatalog.fromJson(locationsJson),
      locationsCachedAt: _validExperienceIso(json['locationsCachedAt']),
      cachedNotifications: notificationsJson.isEmpty
          ? null
          : ClientNotificationInbox.fromJson(notificationsJson),
      notificationsCachedAt: _validExperienceIso(json['notificationsCachedAt']),
      notificationCacheOwner: _boundedExperienceText(json['notificationCacheOwner'], maxLength: 512),
      preferredNodeCode: preferredCodes.isEmpty ? '' : preferredCodes.first,
      preferredVariantId:
          preferredCodes.isEmpty ? 'direct' : preferredVariantId,
      interfaceMode: PokrovInterfaceMode.values.firstWhere(
        (mode) => mode.name == json['interfaceMode'],
        orElse: () => PokrovInterfaceMode.simple,
      ),
      preferredCountryCode:
          _experienceCountryCode(json['preferredCountryCode']),
      preferredCandidateRef:
          _experienceCandidateRef(json['preferredCandidateRef']),
      autoWhitelistEnabled: json['autoWhitelistEnabled'] != false,
      automaticNodeQuarantineUntil: automaticNodeQuarantineUntil,
      selectedAppIds: selectedAppIds,
      catalogVerifiedRuPreset: json['catalogVerifiedRuPreset'] == true,
      routingPreferences: PokrovRoutingPreferences.fromJson(
        _experienceMap(json['routingPreferences']),
      ),
      firstRouteScopeConfirmed: json['firstRouteScopeConfirmed'] == true,
      firstRouteScopeMode: _experienceRouteMode(json['firstRouteScopeMode']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'version': _clientExperienceStateVersion,
        'favoriteNodeCodes': favoriteNodeCodes.take(50).toList(growable: false),
        'favoriteCountryCodes': favoriteCountryCodes.take(50).toList(growable: false),
        'recentNodeCodes': recentNodeCodes.take(12).toList(growable: false),
        'protectionEvents': protectionEvents
            .take(20)
            .map((item) => item.toJson())
            .toList(growable: false),
        'postConnectShortcuts': postConnectShortcuts
            .take(6)
            .map((item) => item.toJson())
            .toList(growable: false),
        if (cachedLocations != null)
          'cachedLocations': cachedLocations!.toJson(),
        'locationsCachedAt': locationsCachedAt,
        if (cachedNotifications != null)
          'cachedNotifications': cachedNotifications!.toJson(),
        'notificationsCachedAt': notificationsCachedAt,
        if (notificationCacheOwner.isNotEmpty)
          'notificationCacheOwner': notificationCacheOwner,
        'interfaceMode': interfaceMode.name,
        if (preferredCountryCode.isNotEmpty)
          'preferredCountryCode': preferredCountryCode,
        if (preferredCandidateRef.isNotEmpty)
          'preferredCandidateRef': preferredCandidateRef,
        if (!autoWhitelistEnabled) 'autoWhitelistEnabled': false,
        if (preferredNodeCode.isNotEmpty)
          'preferredNodeCode': preferredNodeCode,
        if (preferredNodeCode.isNotEmpty)
          'preferredVariantId': preferredVariantId,
        if (automaticNodeQuarantineUntil.isNotEmpty)
          'automaticNodeQuarantineUntil': Map<String, String>.fromEntries(
            automaticNodeQuarantineUntil.entries.take(8),
          ),
        'selectedAppIds': selectedAppIds.take(128).toList(growable: false),
        'catalogVerifiedRuPreset': catalogVerifiedRuPreset,
        'routingPreferences': routingPreferences.toJson(),
        'firstRouteScopeConfirmed': firstRouteScopeConfirmed,
        if (firstRouteScopeMode != null)
          'firstRouteScopeMode': firstRouteScopeMode!.name,
      };
}

const _unchangedCache = Object();

String _experienceCountryCode(Object? value) {
  final code = _experienceText(value).toUpperCase();
  return RegExp(r'^[A-Z]{2}$').hasMatch(code) ? code : '';
}

String _experienceCandidateRef(Object? value) {
  final ref = _experienceText(value);
  if (ref.endsWith(':vk_vless') || ref.endsWith(':avito_vless')) return '';
  return RegExp(r'^[a-z0-9_.:-]{1,128}$').hasMatch(ref) ? ref : '';
}

/// Normalizes the bounded identifiers accepted by Rules and retained locally.
/// Android receives application IDs; Windows receives bare executable names.
/// A missing platform is used only for decoding old device-local state.
String? normalizePokrovSelectedAppIdentifier(
  String value, {
  HostPlatform? hostPlatform,
}) {
  final normalized = value.trim().toLowerCase();
  if (normalized.isEmpty || normalized.length > 96) {
    return null;
  }
  final androidPackage = RegExp(
    r'^[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+$',
  );
  final windowsExecutable = RegExp(r'^[a-z0-9][a-z0-9_.-]{0,91}\.exe$');
  final valid = switch (hostPlatform) {
    HostPlatform.android => androidPackage.hasMatch(normalized),
    HostPlatform.windows => windowsExecutable.hasMatch(normalized),
    HostPlatform.ios || HostPlatform.linux || HostPlatform.macos => false,
    null => androidPackage.hasMatch(normalized) ||
        windowsExecutable.hasMatch(normalized),
  };
  return valid ? normalized : null;
}

List<String> _experienceSelectedAppIds(Object? value) {
  if (value is! List) {
    return const <String>[];
  }
  final result = <String>[];
  for (final item in value) {
    final identifier = normalizePokrovSelectedAppIdentifier(
      _experienceText(item),
    );
    if (identifier == null || result.contains(identifier)) {
      continue;
    }
    result.add(identifier);
    if (result.length == 128) {
      break;
    }
  }
  return List<String>.unmodifiable(result);
}

abstract class PokrovClientExperienceStore {
  Future<PokrovClientExperienceState> read();
  Future<void> write(PokrovClientExperienceState state);
}

class PokrovFileClientExperienceStore implements PokrovClientExperienceStore {
  const PokrovFileClientExperienceStore({this.supportDirectoryResolver});

  static const _fileName = 'pokrov-client-experience-v1.json';
  final Future<Directory> Function()? supportDirectoryResolver;

  Future<File> _stateFile() async {
    final directory = await (supportDirectoryResolver?.call() ??
        getApplicationSupportDirectory());
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}$_fileName');
  }

  @override
  Future<PokrovClientExperienceState> read() async {
    try {
      final file = await _stateFile();
      if (!await file.exists()) {
        return const PokrovClientExperienceState.empty();
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) {
        return const PokrovClientExperienceState.empty();
      }
      final json = decoded.map(
        (key, value) => MapEntry(key.toString(), value),
      );
      final sourceVersion = _clientExperienceVersion(json);
      var state = PokrovClientExperienceState.fromJson(json);
      final hasCachedProbeAddresses = state.cachedLocations?.countries.any(
            (country) => country.cities.any(
              (city) => city.probeHost.isNotEmpty || city.probePort != 0,
            ),
          ) ??
          false;
      if (hasCachedProbeAddresses) {
        // Probe addresses belong to the live API response, not UI state.
        state = PokrovClientExperienceState.fromJson(state.toJson());
      }
      if (sourceVersion == 0 || hasCachedProbeAddresses) {
        // Rewrite legacy state and remove previously persisted probe addresses.
        // Storage remains best-effort and cannot block VPN control.
        await write(state);
      }
      return state;
    } on Object {
      return const PokrovClientExperienceState.empty();
    }
  }

  @override
  Future<void> write(PokrovClientExperienceState state) async {
    try {
      final file = await _stateFile();
      await file.writeAsString(jsonEncode(state.toJson()), flush: true);
    } on Object {
      // Local convenience state is best-effort and never blocks VPN control.
    }
  }
}

int _clientExperienceVersion(Map<String, dynamic> json) {
  if (!json.containsKey('version')) {
    return 0;
  }
  final version = json['version'];
  if (version is int && version == _clientExperienceStateVersion) {
    return version;
  }
  throw const FormatException(
    'Unsupported POKROV client experience state version.',
  );
}

String _boundedExperienceText(Object? value, {required int maxLength}) {
  final text = _experienceText(value);
  return text.length <= maxLength ? text : text.substring(0, maxLength);
}

String _validExperienceIso(Object? value) {
  final text = _experienceText(value);
  return DateTime.tryParse(text) == null ? '' : text;
}

List<String> _experienceNodeCodes(Object? value, {required int limit}) {
  if (value is! List) {
    return const <String>[];
  }
  final pattern = RegExp(r'^[a-z0-9._-]{1,64}$');
  final result = <String>[];
  for (final item in value) {
    final code = _experienceText(item).toLowerCase();
    if (!pattern.hasMatch(code) || result.contains(code)) {
      continue;
    }
    result.add(code);
    if (result.length >= limit) {
      break;
    }
  }
  return List<String>.unmodifiable(result);
}

Map<String, String> _experienceNodeQuarantine(Object? value) {
  final input = _experienceMap(value);
  if (input.isEmpty) {
    return const <String, String>{};
  }
  final result = <String, String>{};
  for (final entry in input.entries) {
    final codes = _experienceNodeCodes(<Object?>[entry.key], limit: 1);
    final expiresAt = _validExperienceIso(entry.value);
    if (codes.isEmpty || expiresAt.isEmpty) {
      continue;
    }
    result[codes.first] = expiresAt;
    if (result.length == 8) {
      break;
    }
  }
  return Map<String, String>.unmodifiable(result);
}

String _experienceText(Object? value) {
  return value == null ? '' : value.toString().trim();
}

Map<String, dynamic> _experienceMap(Object? value) {
  if (value is! Map) {
    return const <String, dynamic>{};
  }
  return value.map((key, item) => MapEntry(key.toString(), item));
}

List<Map<String, dynamic>> _experienceListOfMaps(Object? value) {
  if (value is! List) {
    return const <Map<String, dynamic>>[];
  }
  return value
      .whereType<Map>()
      .map((item) => item.map((key, value) => MapEntry(key.toString(), value)))
      .toList(growable: false);
}

RouteMode? _experienceRouteMode(Object? value) {
  final name = _experienceText(value);
  for (final mode in RouteMode.values) {
    if (mode.name == name) {
      return mode;
    }
  }
  return null;
}
