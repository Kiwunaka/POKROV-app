import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../shared/secure_storage.dart';

// The platform also emits UTC timestamps without an explicit offset.
DateTime? managedAccessExpiry(Object? rawExpiry) => rawExpiry is String
    ? DateTime.tryParse(RegExp(r'(Z|[+-]\d\d:\d\d)$').hasMatch(rawExpiry) ? rawExpiry : '${rawExpiry}Z')
    : null;

class ManagedProfileCacheRead {
  const ManagedProfileCacheRead({this.payload, this.accessEnded = false});

  final Map<String, dynamic>? payload;
  final bool accessEnded;
}

/// Account-bound downloaded and last-proven profiles. Connection failures and
/// offline restaging never renew the original server-observation timestamp.
class ManagedProfileCache {
  ManagedProfileCache({
    FlutterSecureStorage? storage,
    DateTime Function()? now,
  })  : _storage = PokrovSecureStorage(storage),
        _now = now ?? DateTime.now;

  static const offlineWindow = Duration(hours: 24);
  static const refreshInterval = Duration(hours: 6);
  static String newEntryId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(16, (_) => random.nextInt(256)));
  }
  static const _maxBytes = 8 * 1024 * 1024;
  final PokrovSecureStorage _storage;
  final DateTime Function() _now;
  Future<void> _writes = Future<void>.value();
  final Map<String, int> _invalidations = {};

  int generation(String platform) => _invalidations[platform] ?? 0;

  String _key(String platform) => 'pokrov-managed-profile-$platform-v1';

  String? _candidateRef(Map payload) {
    final ref = payload['material_candidate_ref'];
    if (ref is String && ref.isNotEmpty) return ref;
    final catalog = payload['transport_catalog'];
    return catalog is Map ? catalog['selected_candidate_ref'] as String? : null;
  }

  Future<Map<String, dynamic>> _load(String platform) async {
    final raw = await _storage.read(key: _key(platform));
    if (raw == null) return <String, dynamic>{};
    if (raw.length > _maxBytes) throw const FormatException('Profile cache size');
    final value = jsonDecode(raw);
    if (value is! Map<String, dynamic> || value['version'] != 1) {
      throw const FormatException('Profile cache version');
    }
    return value;
  }

  String _encode(Map<String, dynamic> value) {
    final raw = jsonEncode(value);
    if (utf8.encode(raw).length > _maxBytes) {
      throw const FormatException('Profile cache size');
    }
    return raw;
  }

  Future<void> _write(String platform, Map<String, dynamic> value) async {
    await _storage.write(key: _key(platform), value: _encode(value));
  }

  Map<String, dynamic> _profileSlot(Map<String, dynamic> value, String profile) {
    if (profile.isEmpty) return value;
    final slots = value['whitelist_profiles'] as Map<String, dynamic>?;
    return slots?[profile] as Map<String, dynamic>? ?? {};
  }

  String _encodeProfileSlot(Map<String, dynamic> value, String profile, Map<String, dynamic> slot) {
    if (profile.isNotEmpty) {
      final slots = value.putIfAbsent('whitelist_profiles', () => <String, dynamic>{}) as Map<String, dynamic>;
      slots[profile] = slot;
      value['version'] = 1;
    }
    return _encode(value);
  }

  Future<void> _writeProfileSlot(String platform, Map<String, dynamic> value,
      String profile, Map<String, dynamic> slot) async {
    await _storage.write(key: _key(platform), value: _encodeProfileSlot(value, profile, slot));
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final next = _writes.then((_) => operation());
    _writes = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<void> saveDownloaded({
    required String platform,
    int deviceCredentialVersion = 0,
    required String binding,
    required String revision,
    required DateTime verifiedAt,
    required Map<String, Object?> payload,
    List<({String revision, DateTime verifiedAt, Map<String, Object?> payload})> bundledCandidates = const [],
    int? expectedGeneration,
    bool Function()? isCurrent,
    bool candidateOnly = false,
    String whitelist = '',
  }) =>
      _serialize(() async {
        bool current() => (expectedGeneration == null ||
            expectedGeneration == generation(platform)) && (isCurrent?.call() ?? true);
        if (!current()) return;
        final root = await _load(platform);
        final previousVersion = root['device_credential_version'] as int? ?? 0;
        if (deviceCredentialVersion < previousVersion) return;
        if (deviceCredentialVersion > previousVersion) {
          // Replace the entire old credential set in the same protected write,
          // including proven routes, other networks and manual transport slots.
          if (candidateOnly) return;
          root.clear();
          root['device_credential_version'] = deviceCredentialVersion;
        }
        final value = _profileSlot(root, whitelist);
        String? pending;
        void stage(String revision, DateTime verifiedAt, Map<String, Object?> payload, {required bool candidateOnly}) {
          final catalog = payload['transport_catalog'];
          final candidateRef = _candidateRef(payload);
          final candidates = Map<String, dynamic>.from(value['candidates'] is Map
              ? value['candidates'] as Map : const {});
          final previous = candidateOnly ? candidates[candidateRef] : value['downloaded'];
          final previousAt = previous is Map
              ? DateTime.tryParse(previous['verified_at']?.toString() ?? '')
              : null;
          if (previousAt != null && previousAt.isAfter(verifiedAt) &&
              !previousAt.isAfter(_now().toUtc())) return;
          value['version'] = 1;
          final entry = <String, Object?>{
            'binding': binding,
            'revision': revision,
            'verified_at': verifiedAt.toUtc().toIso8601String(),
            'payload': payload,
          };
          if (candidateOnly) {
            final selected = value['downloaded'];
            final selectedPayload = selected is Map && selected['binding'] == binding
                ? selected['payload'] : null;
            final selectedCatalog = selectedPayload is Map ? selectedPayload['transport_catalog'] : null;
            if (candidateRef is! String || selectedCatalog is! Map || catalog is! Map ||
                selectedCatalog['revision'] != catalog['revision'] ||
                !(selectedCatalog['candidates'] as List).any((item) =>
                    item is Map && item['candidate_ref'] == candidateRef)) return;
          } else {
            value['downloaded'] = entry;
            // A completed authorized fetch replaces the clock observation of an
            // older download, including one recorded before the clock was fixed.
            value['last_observed_at'] = verifiedAt.toUtc().toIso8601String();
            final allowed = catalog is Map && catalog['candidates'] is List
                ? (catalog['candidates'] as List).whereType<Map>()
                    .map((item) => item['candidate_ref']).toSet() : null;
            candidates.removeWhere((ref, item) {
              if (item is! Map || item['binding'] != binding) return true;
              if (allowed == null) return false;
              final oldPayload = item['payload'];
              final oldCatalog = oldPayload is Map ? oldPayload['transport_catalog'] : null;
              return !allowed.contains(ref) || oldCatalog is! Map ||
                  oldCatalog['revision'] != (catalog as Map)['revision'];
            });
          }
          if (candidateRef is String && candidateRef.isNotEmpty) candidates[candidateRef] = entry;
          if (candidates.isNotEmpty) value['candidates'] = candidates;
          else value.remove('candidates');
          final proven = value['proven'];
          if (proven is Map && proven['binding'] != binding) {
            value.remove('proven');
            value.remove('successful_candidates');
            value.remove('offline_network_keys');
          }
          pending = _encodeProfileSlot(root, whitelist, value);
        }

        try {
          stage(revision, verifiedAt, payload, candidateOnly: candidateOnly);
          for (final item in bundledCandidates) {
            stage(item.revision, item.verifiedAt, item.payload, candidateOnly: true);
          }
        } finally {
          // A later reserve may exceed the size limit. Commit only the last valid prefix.
          final raw = pending;
          if (raw != null && current()) await _storage.write(key: _key(platform), value: raw);
        }
      });

  Future<Map<String, dynamic>?> read({
    required String platform,
    required String binding,
    bool preferProven = false,
    String selectedCandidateRef = '',
    String whitelist = '',
  }) async => (await readResult(platform: platform, binding: binding,
      preferProven: preferProven, selectedCandidateRef: selectedCandidateRef, whitelist: whitelist)).payload;

  Future<ManagedProfileCacheRead> readResult({
    required String platform,
    required String binding,
    bool preferProven = false,
    String selectedCandidateRef = '',
    String whitelist = '',
  }) => _serialize(() async {
    try {
      final root = await _load(platform);
      final value = _profileSlot(root, whitelist);
      return await _readLoadedResult(value, binding: binding, preferProven: preferProven,
          selectedCandidateRef: selectedCandidateRef,
          saveObservation: () => _writeProfileSlot(platform, root, whitelist, value));
    } on Object {
      return const ManagedProfileCacheRead();
    }
  });

  Future<Map<String, Map<String, dynamic>>> readProfiles({
    required String platform,
    required String binding,
    required Set<String> selectedCandidateRefs,
    bool preferProven = false,
    bool includeResumeBridges = false,
    bool requireFresh = false,
    String whitelist = '',
    String? legacyBinding,
  }) => _serialize(() async {
    try {
      final root = await _load(platform);
      final slot = _profileSlot(root, whitelist);
      final legacy = slot.isEmpty && legacyBinding != null;
      final value = legacy ? root : slot;
      final profiles = <String, Map<String, dynamic>>{};
      Future<void> readEntry(String ref) async {
        final result = await _readLoadedResult(value, binding: legacy ? legacyBinding : binding,
            preferProven: preferProven, requireFresh: requireFresh, selectedCandidateRef: ref,
            saveObservation: () => _writeProfileSlot(platform, root, legacy ? '' : whitelist, value));
        if (result.payload case final payload?) profiles[ref] = payload;
      }
      for (final ref in selectedCandidateRefs) {
        await readEntry(ref);
      }
      // Reuse the same decrypted snapshot. Each bridge still needs its own
      // binding, catalog and access checks before a proven direct start.
      final primary = profiles[''];
      if (primary case {'resume_proven': true, 'transport_catalog': {'candidates': List candidates}}
          when includeResumeBridges) {
        final rows = candidates.whereType<Map>();
        final selected = rows.where((row) => row['candidate_ref'] == _candidateRef(primary)).firstOrNull;
        if (selected case {'protocol': 'vless', 'priority': int priority, 'parameters': Map params}
            when params['bridge_id'] == null && selected['warp_mode'] == null) {
          for (final row in rows) {
            if (row case {'candidate_ref': String ref, 'parameters': {'bridge_id': String _}, 'priority': int rank}
                when rank < priority && row['node_code'] == selected['node_code'] &&
                    row['profile_ref'] == selected['profile_ref']) {
              await readEntry(ref);
            }
          }
        }
      }
      return profiles;
    } on Object {
      return const {};
    }
  });

  Future<ManagedProfileCacheRead> _readLoadedResult(
    Map<String, dynamic> value, {
    required String binding,
    required bool preferProven,
    bool requireFresh = false,
    required String selectedCandidateRef,
    required Future<void> Function() saveObservation,
  }) async {
    try {
      if (value.isEmpty) return const ManagedProfileCacheRead();
      final now = _now().toUtc();
      final observedValue = value['last_observed_at'];
      final observedAt = observedValue == null
          ? null
          : DateTime.tryParse(observedValue.toString());
      if ((observedValue != null && observedAt == null) ||
          (observedAt != null && now.isBefore(observedAt))) {
        return const ManagedProfileCacheRead();
      }
      var accessEnded = false;
      var expired = false;
      Future<void> rememberExpiry() async {
        if (!expired) return;
        // Only an observed expiry needs a durable rollback fence. A normal
        // offline read must not encrypt and rewrite the entire profile block.
        value['last_observed_at'] = now.toIso8601String();
        await saveObservation();
      }
      final latest = value['downloaded'];
      final latestPayload = latest is Map && latest['binding'] == binding ? latest['payload'] : null;
      final latestAccess = latestPayload is Map ? latestPayload['access'] : null;
      final slots = preferProven
          ? const ['proven', 'downloaded']
          : const ['downloaded', 'proven'];
      final entries = <MapEntry<String, dynamic>>[
        for (final slot in slots) MapEntry(slot, value[slot]),
        if (selectedCandidateRef.isNotEmpty && value['candidates'] is Map)
          MapEntry('candidate', value['candidates'][selectedCandidateRef]),
      ];
      for (final row in entries) {
        final slot = row.key;
        final entry = row.value;
        if (entry is! Map || entry['binding'] != binding) continue;
        final verified = DateTime.tryParse(entry['verified_at']?.toString() ?? '');
        if (verified == null) continue;
        final age = now.difference(verified);
        if (age.isNegative) continue;
        final payload = entry['payload'];
        if (payload is! Map<String, dynamic>) continue;
        var catalog = payload['transport_catalog'];
        if (catalog is Map) {
          final latestCatalog = latestPayload is Map ? latestPayload['transport_catalog'] : null;
          final entryCandidateRef = _candidateRef(payload);
          if (latestCatalog is! Map || latestCatalog['revision'] != catalog['revision'] ||
              !(latestCatalog['candidates'] as List).any((item) =>
                  item is Map && item['candidate_ref'] == entryCandidateRef)) continue;
          // New device credentials may become ready after this profile was
          // proven. Refresh selection metadata, retaining its original proof.
          catalog = <String, dynamic>{...Map<String, dynamic>.from(latestCatalog),
            if (payload['material_candidate_ref'] == null || payload['material_candidate_ref'] == '')
              'selected_candidate_ref': entryCandidateRef};
        }
        if (selectedCandidateRef.isNotEmpty &&
            (catalog is! Map || _candidateRef(payload) != selectedCandidateRef)) continue;
        // The latest authorized access window also bounds an older proven profile.
        final access = latestAccess is Map && latestAccess.containsKey('expiry_at')
            ? latestAccess : payload['access'];
        final sameAccess = latestAccess is Map && latestAccess.containsKey('expiry_at') &&
            latestAccess['access_state'] is String && payload['access'] is Map &&
            latestAccess['access_state'] == payload['access']['access_state'];
        var resume = slot == 'proven' && sameAccess;
        var probeOnly = false;
        var recoveryUntil = verified.add(offlineWindow);
        // A renewed subscription cannot extend or restore a previous pairing.
        final originalAccess = payload['access'];
        DateTime? effectiveExpiry;
        if (originalAccess is Map && originalAccess.containsKey('room_expires_at')) {
          final roomExpiry = managedAccessExpiry(originalAccess['room_expires_at']);
          if (roomExpiry == null) continue;
          if (!now.isBefore(roomExpiry)) {
            if (observedAt == null || observedAt.isBefore(roomExpiry)) expired = true;
            continue;
          }
          effectiveExpiry = roomExpiry;
          if (roomExpiry.isBefore(recoveryUntil)) recoveryUntil = roomExpiry;
        }
        if (access is Map && access.containsKey('expiry_at')) {
          final rawExpiry = access['expiry_at'];
          if (rawExpiry != null) {
            final expiry = managedAccessExpiry(rawExpiry);
            if (expiry == null) continue;
            if (effectiveExpiry == null || expiry.isBefore(effectiveExpiry)) effectiveExpiry = expiry;
            if (expiry.isBefore(recoveryUntil)) recoveryUntil = expiry;
            if (!now.isBefore(expiry)) {
              // Only this paid device's current material may test the exit.
              // The exit independently checks the outage and both deadlines.
              final candidates = value['candidates'];
              final current = candidates is Map ? candidates[_candidateRef(payload)] : null;
              final material = current is Map ? current['payload'] : null;
              probeOnly = sameAccess && catalog is Map && access['access_state'] == 'paid_unlimited' &&
                  access['outage_probe'] == true && payload['access']['outage_probe'] == true &&
                  material is Map && material['access'] is Map && material['access']['outage_probe'] == true &&
                  material['config_payload'] == payload['config_payload'] &&
                  now.isBefore(expiry.add(offlineWindow));
              if (!probeOnly) {
                accessEnded = true;
                expired = true;
                continue;
              }
              resume = false;
              if (observedAt == null || observedAt.isBefore(expiry)) expired = true;
            }
          }
        } else if (age > offlineWindow) {
          // Actual older records did not carry an access expiry.
          expired = true;
          continue;
        }
        if (requireFresh && age >= refreshInterval) continue;
        // A newly issued credential can keep the same transport reference.
        // Leave the previous entry available for an explicit offline probe.
        if (resume && value['candidates'] is Map) {
          final current = value['candidates'][_candidateRef(payload)];
          if (current is Map && current['payload'] is Map &&
              current['payload']['config_payload'] != payload['config_payload']) {
            resume = false;
          }
        }
        await rememberExpiry();
        return ManagedProfileCacheRead(payload: {
          ...payload,
          if (catalog is Map) 'transport_catalog': catalog,
          // A proven ordinary route cannot restore withdrawn service-specific access.
          'youtube_boost_material': latestPayload is Map ? latestPayload['youtube_boost_material'] : null,
          'cache_verified_at': entry['verified_at'],
          'resume_proven': resume,
          'outage_probe_only': probeOnly,
          'effective_expiry_at': effectiveExpiry?.toUtc().toIso8601String(),
          'recovery_until': sameAccess && now.isBefore(recoveryUntil) ? recoveryUntil.toUtc().toIso8601String() : null,
          if (slot == 'proven' && entry['network_selection_key'] is String)
            'proven_network_selection_key': entry['network_selection_key'],
        });
      }
      await rememberExpiry();
      return ManagedProfileCacheRead(accessEnded: accessEnded);
    } on Object {
      // Unreadable/future state is unavailable and preserved, never guessed.
    }
    return const ManagedProfileCacheRead();
  }

  /// Rebind only entries admitted by the normal account/expiry/catalog reader.
  /// Keep their original proof time and the latest authoritative access window.
  Future<void> rebindInputs({
    required String platform,
    required String previousBinding,
    required String currentBinding,
    required Set<String> entryIds,
    required int expectedGeneration,
  }) => _serialize(() async {
    if (generation(platform) != expectedGeneration || previousBinding == currentBinding) return;
    final value = await _load(platform);
    final downloaded = value['downloaded'];
    if (downloaded is! Map || downloaded['binding'] != previousBinding) return;
    final downloadedPayload = downloaded['payload'];
    final latestAccess = downloadedPayload is Map ? downloadedPayload['access'] : null;
    final latestCatalog = downloadedPayload is Map ? downloadedPayload['transport_catalog'] : null;
    Map<String, dynamic>? migrate(Object? entry) {
      if (entry is! Map || entry['binding'] != previousBinding || entry['payload'] is! Map) return null;
      final payload = Map<String, dynamic>.from(entry['payload'] as Map);
      if (!entryIds.contains(payload['cache_entry_id'])) return null;
      if (latestAccess is Map && latestAccess.containsKey('expiry_at')) {
        final previous = payload['access'];
        payload['access'] = {...latestAccess,
          if (previous is Map && previous.containsKey('room_expires_at'))
            'room_expires_at': previous['room_expires_at'],
          if (previous is! Map || previous['outage_probe'] != true) 'outage_probe': false};
      }
      if (latestCatalog is Map) {
        // A catalog refresh may have withdrawn a candidate after its checked read.
        final catalog = payload['transport_catalog'];
        if (catalog is! Map || catalog['revision'] != latestCatalog['revision'] ||
            !(latestCatalog['candidates'] as List).any((candidate) =>
                candidate is Map && candidate['candidate_ref'] == _candidateRef(payload))) return null;
        payload['transport_catalog'] = {...latestCatalog,
          if (payload['material_candidate_ref'] == null || payload['material_candidate_ref'] == '')
            'selected_candidate_ref': _candidateRef(payload)};
      }
      return {...Map<String, dynamic>.from(entry), 'binding': currentBinding, 'payload': payload};
    }
    final candidates = value['candidates'] is Map ? Map<String, dynamic>.from(value['candidates']) : <String, dynamic>{};
    Map<String, dynamic>? selected = migrate(downloaded);
    for (final key in candidates.keys.toList()) {
      final entry = migrate(candidates[key]);
      if (entry == null) continue;
      candidates[key] = entry;
      selected ??= entry;
    }
    final proven = migrate(value['proven']);
    selected ??= proven;
    if (selected == null || generation(platform) != expectedGeneration) return;
    value['downloaded'] = selected;
    if (proven != null) value['proven'] = proven;
    if (candidates.isNotEmpty) value['candidates'] = candidates;
    await _write(platform, value);
  });

  Future<void> markProven({
    required String platform,
    required String binding,
    required String entryId,
    String? networkSelectionKey,
    String? offlineNetworkSelectionKey,
    String whitelist = '',
  }) =>
      _serialize(() async {
        final root = await _load(platform);
        final value = _profileSlot(root, whitelist);
        var downloaded = value['downloaded'];
        if (downloaded is Map && downloaded['binding'] == binding &&
            downloaded['payload'] is Map && downloaded['payload']['cache_entry_id'] != entryId &&
            value['candidates'] is Map) {
          for (final entry in (value['candidates'] as Map).values) {
            if (entry is Map && entry['binding'] == binding && entry['payload'] is Map &&
                entry['payload']['cache_entry_id'] == entryId) {
              downloaded = entry;
              break;
            }
          }
        }
        if (downloaded is! Map ||
            downloaded['binding'] != binding ||
            downloaded['payload'] is! Map ||
            downloaded['payload']['cache_entry_id'] != entryId ||
            entryId.isEmpty) return;
        value['proven'] = {
          ...downloaded,
          if (networkSelectionKey != null && networkSelectionKey.isNotEmpty)
            'network_selection_key': networkSelectionKey,
        };
        final candidateRef = _candidateRef(downloaded['payload']);
        if (networkSelectionKey != null &&
            RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(networkSelectionKey) &&
            candidateRef is String &&
            RegExp(r'^[a-z0-9][a-z0-9_.:-]{0,127}$').hasMatch(candidateRef)) {
          final recent = Map<String, String>.from(value['successful_candidates'] is Map
              ? value['successful_candidates'] as Map : const {});
          recent.remove(networkSelectionKey);
          recent[networkSelectionKey] = candidateRef;
          while (recent.length > 6) recent.remove(recent.keys.first);
          value['successful_candidates'] = recent;
          if (offlineNetworkSelectionKey != null &&
              offlineNetworkSelectionKey != networkSelectionKey &&
              RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(offlineNetworkSelectionKey)) {
            final aliases = Map<String, String>.from(value['offline_network_keys'] is Map
                ? value['offline_network_keys'] as Map : const {});
            aliases.remove(offlineNetworkSelectionKey);
            aliases[offlineNetworkSelectionKey] = networkSelectionKey;
            aliases.removeWhere((_, effectiveKey) => !recent.containsKey(effectiveKey));
            while (aliases.length > 6) aliases.remove(aliases.keys.first);
            value['offline_network_keys'] = aliases;
          }
        }
        await _writeProfileSlot(platform, root, whitelist, value);
      });

  Future<String?> successfulCandidateRef({
    required String platform,
    required String binding,
    required String networkSelectionKey,
    String whitelist = '',
  }) => _serialize(() async {
    try {
      final value = _profileSlot(await _load(platform), whitelist);
      final downloaded = value['downloaded'];
      if (downloaded is! Map || downloaded['binding'] != binding) return null;
      final recent = value['successful_candidates'];
      final aliases = value['offline_network_keys'];
      final effectiveKey = aliases is Map && aliases[networkSelectionKey] is String
          ? aliases[networkSelectionKey] as String : networkSelectionKey;
      final ref = recent is Map ? recent[effectiveKey] : null;
      if (ref is String && RegExp(r'^[a-z0-9][a-z0-9_.:-]{0,127}$').hasMatch(ref)) return ref;
      final proven = value['proven'];
      if (proven is Map && proven['binding'] == binding &&
          proven['network_selection_key'] == networkSelectionKey) {
        final oldRef = proven['payload'] is Map ? _candidateRef(proven['payload']) : null;
        if (oldRef is String && RegExp(r'^[a-z0-9][a-z0-9_.:-]{0,127}$').hasMatch(oldRef)) return oldRef;
      }
    } on Object {
      // An unreadable cache cannot supply a network preference.
    }
    return null;
  });

  Future<void> clear(String platform) {
    _invalidations[platform] = generation(platform) + 1;
    return _serialize(() => _storage.delete(key: _key(platform)));
  }
}
