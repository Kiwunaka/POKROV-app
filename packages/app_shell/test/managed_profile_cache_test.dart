import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/src/shell/managed_profile_cache.dart';

class _CountingStorage extends TestFlutterSecureStoragePlatform {
  _CountingStorage(super.data);

  int reads = 0;
  int writes = 0;

  @override
  Future<void> write({required String key, required String value, required Map<String, String> options}) {
    writes++;
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<String?> read({required String key, required Map<String, String> options}) {
    reads++;
    return super.read(key: key, options: options);
  }
}

void main() {
  final originalPlatform = FlutterSecureStoragePlatform.instance;
  late Map<String, String> values;
  late DateTime now;
  late ManagedProfileCache cache;
  late _CountingStorage storage;
  setUp(() {
    values = <String, String>{};
    storage = _CountingStorage(values);
    FlutterSecureStoragePlatform.instance = storage;
    now = DateTime.utc(2026, 9, 7, 10);
    cache = ManagedProfileCache(now: () => now);
  });
  tearDown(() => FlutterSecureStoragePlatform.instance = originalPlatform);

  Future<void> save(String id, {String binding = 'account-A/install-A/route-A'}) =>
      cache.saveDownloaded(
        platform: 'android', binding: binding, revision: 'revision-$id',
        verifiedAt: now,
        payload: {'cache_entry_id': id, 'config_payload': 'private fixture $id'},
      );
  Future<Map<String, dynamic>?> read({bool preferProven = false}) => cache.read(
    platform: 'android', binding: 'account-A/install-A/route-A',
    preferProven: preferProven,
  );

  test('process restart restores protected cache without renewing its window', () async {
    await save('a');
    final saved = jsonDecode(values.values.single)['downloaded'];
    cache = ManagedProfileCache(now: () => now);
    now = now.add(const Duration(hours: 24));
    expect((await read())?['cache_entry_id'], 'a');
    expect(jsonDecode(values.values.single)['downloaded'], saved);
    now = now.add(const Duration(seconds: 1));
    expect(await read(), isNull);
    expect(jsonDecode(values.values.single)['downloaded'], saved);
  });

  test('room deadline stops only the paired route, even with lifetime access', () async {
    const binding = 'account-A/install-A/route-A';
    const slot = 'vk_teams_hy2';
    final deadline = now.add(const Duration(minutes: 10));
    await save('ordinary');
    await cache.saveDownloaded(platform: 'android', binding: binding, whitelist: slot,
      revision: 'room', verifiedAt: now, payload: {
        'cache_entry_id': 'paired', 'config_payload': 'fixture',
        'access': {'expiry_at': null, 'room_expires_at': deadline.toIso8601String(),
          'access_state': 'paid_unlimited', 'outage_probe': true},
      });
    final paired = await cache.read(platform: 'android', binding: binding, whitelist: slot);
    expect(paired?['effective_expiry_at'], deadline.toIso8601String());
    expect(paired?['recovery_until'], deadline.toIso8601String());
    now = deadline;
    final expired = await cache.readResult(platform: 'android', binding: binding, whitelist: slot);
    expect(expired.payload, isNull);
    expect(expired.accessEnded, isFalse);
    now = deadline.subtract(const Duration(seconds: 1));
    expect(await cache.read(platform: 'android', binding: binding, whitelist: slot), isNull);
    expect((await read())?['cache_entry_id'], 'ordinary');
  });

  test('bound paid profile permits only a live exit check before the outage deadline', () async {
    final expiry = now.add(const Duration(days: 10));
    await cache.saveDownloaded(platform: 'android', binding: 'account-A/install-A/route-A',
      revision: 'a', verifiedAt: now, payload: {
        'cache_entry_id': 'a', 'config_payload': 'first',
        'transport_catalog': {'revision': 'one', 'selected_candidate_ref': 'a', 'candidates': [{'candidate_ref': 'a'}]},
        'access': {'expiry_at': expiry.toIso8601String(), 'access_state': 'paid_unlimited', 'outage_probe': true},
      });
    expect((await read())?['recovery_until'], now.add(const Duration(hours: 24)).toUtc().toIso8601String());
    final verifiedAt = (await read())?['cache_verified_at'];
    await cache.rebindInputs(platform: 'android', previousBinding: 'account-A/install-A/route-A',
      currentBinding: 'account-A/install-A/country-DE', entryIds: {'a'},
      expectedGeneration: cache.generation('android'));
    now = expiry.add(const Duration(hours: 24)).subtract(const Duration(seconds: 1));
    cache = ManagedProfileCache(now: () => now);
    final migrated = await cache.read(platform: 'android', binding: 'account-A/install-A/country-DE');
    expect(migrated?['cache_entry_id'], 'a');
    expect(migrated?['cache_verified_at'], verifiedAt);
    expect(migrated?['outage_probe_only'], isTrue);
    expect(migrated?['resume_proven'], isFalse);
    expect(migrated?['recovery_until'], isNull, reason: 'Grace does not authorize an unattended switch');
    expect(await read(), isNull);
    now = now.add(const Duration(seconds: 1));
    final expired = await cache.readResult(platform: 'android', binding: 'account-A/install-A/country-DE');
    expect(expired.payload, isNull);
    expect(expired.accessEnded, isTrue);
  });

  test('a shared or trial credential cannot probe after expiry or regain access by clock rollback', () async {
    for (final paid in [true, false]) {
      final expiry = now.add(const Duration(hours: 1));
      await cache.saveDownloaded(platform: 'android', binding: 'account-A/install-A/route-A',
        revision: 'a', verifiedAt: now, payload: {
          'cache_entry_id': 'a', 'transport_catalog': {'revision': 'one',
            'selected_candidate_ref': 'a', 'candidates': [{'candidate_ref': 'a'}]},
          'access': {'expiry_at': expiry.toIso8601String(),
            'access_state': paid ? 'paid_unlimited' : 'trial_premium', if (!paid) 'outage_probe': true},
        });
      expect(await read(), isNotNull);
      now = expiry;
      expect(await read(), isNull);
      now = expiry.subtract(const Duration(minutes: 1));
      expect(await read(), isNull);
      now = expiry;
    }
  });

  test('explicit denial fences downloads already in flight', () async {
    final generation = cache.generation('android');
    await save('a');
    await cache.clear('android');
    await cache.rebindInputs(platform: 'android', previousBinding: 'account-A/install-A/route-A',
      currentBinding: 'account-A/install-A/country-DE', entryIds: {'a'}, expectedGeneration: generation);
    await cache.saveDownloaded(platform: 'android', binding: 'account-A/install-A/route-A',
      revision: 'late', verifiedAt: now, expectedGeneration: generation,
      payload: {'cache_entry_id': 'late', 'access': {'expiry_at': null}});
    expect(await read(), isNull);
  });

  test('a device profile replaces shared routes and fences late downloads across restart', () async {
    const binding = 'account-A/install-A/route-A';
    await save('shared');
    await cache.markProven(platform: 'android', binding: binding, entryId: 'shared');
    await cache.saveDownloaded(platform: 'android', binding: binding, revision: 'same', verifiedAt: now,
        whitelist: 'manual', payload: {'cache_entry_id': 'shared-reserve'});
    Future<void> update(int version) => cache.saveDownloaded(platform: 'android', binding: binding,
        deviceCredentialVersion: version, revision: 'same', verifiedAt: now,
        payload: {'cache_entry_id': 'device-$version'});
    await update(1);
    expect(values.values.single, isNot(contains('shared')));
    await cache.markProven(platform: 'android', binding: binding, entryId: 'device-1');
    cache = ManagedProfileCache(now: () => now);
    await save('late-shared');
    expect((await read())?['cache_entry_id'], 'device-1');
    await update(2);
    await update(1);
    expect((await read(preferProven: true))?['cache_entry_id'], 'device-2');
  });

  test('failed new profile keeps the earlier proven record and its original age', () async {
    await save('a');
    await cache.markProven(platform: 'android', binding: 'account-A/install-A/route-A', entryId: 'a',
      networkSelectionKey: 'network-fixture');
    now = now.add(const Duration(hours: 1));
    await save('b');
    // A delayed proof for A cannot promote B, even with identical server revision.
    await cache.markProven(platform: 'android', binding: 'account-A/install-A/route-A', entryId: 'a');
    expect((await read())?['cache_entry_id'], 'b');
    expect((await read(preferProven: true))?['cache_entry_id'], 'a');
    expect((await read())?['proven_network_selection_key'], isNull);
    expect((await read(preferProven: true))?['proven_network_selection_key'], 'network-fixture');
    now = now.add(const Duration(hours: 23, seconds: 1));
    expect((await read(preferProven: true))?['cache_entry_id'], 'b');
    await cache.clear('android');
    expect(await read(), isNull);
  });

  test('candidate material shares binding and denial fences without replacing the winner', () async {
    const binding = 'account-A/install-A/route-A';
    Map<String, Object?> payload(String selected, {String revision = 'catalog-1', bool allowAlternate = true, String? id}) => {
      'cache_entry_id': id ?? selected, 'config_payload': 'private fixture ${id ?? selected}',
      'access': {'expiry_at': null},
      'transport_catalog': {'revision': revision, 'selected_candidate_ref': selected,
        'candidates': [
          {'candidate_ref': 'de:vless', 'node_code': 'de'},
          if (allowAlternate) {'candidate_ref': 'de:hy2', 'node_code': 'de'},
        ]},
    };
    Future<void> store(String selected, {bool candidateOnly = false, String revision = 'catalog-1',
        bool allowAlternate = true, int? generation, String accountBinding = binding, String? id}) =>
      cache.saveDownloaded(platform: 'android', binding: accountBinding, revision: selected,
          verifiedAt: now, payload: payload(selected, revision: revision, allowAlternate: allowAlternate, id: id),
          candidateOnly: candidateOnly, expectedGeneration: generation);
    await store('de:vless', allowAlternate: false, id: 'proven-vless');
    await cache.markProven(platform: 'android', binding: binding, entryId: 'proven-vless',
        networkSelectionKey: 'network-fixture');
    final provenAt = now.toIso8601String();
    now = now.add(const Duration(minutes: 1));
    await store('de:vless');
    final freshCatalogProof = (await read(preferProven: true))!;
    expect((freshCatalogProof['transport_catalog']['candidates'] as List).length, 2,
        reason: 'a cold-device proof sees credentials acknowledged in the latest catalog');
    expect(freshCatalogProof['cache_entry_id'], 'proven-vless');
    expect(freshCatalogProof['config_payload'], 'private fixture proven-vless');
    expect(freshCatalogProof['cache_verified_at'], provenAt);
    expect(freshCatalogProof['proven_network_selection_key'], 'network-fixture');
    expect(freshCatalogProof['resume_proven'], isFalse,
        reason: 'changed material with the same reference must first be verified');
    await store('de:hy2', candidateOnly: true);
    final previousReads = storage.reads;
    final profiles = await cache.readProfiles(platform: 'android', binding: binding,
        selectedCandidateRefs: {'de:hy2', 'de:missing', 'de:vless'});
    expect(storage.reads - previousReads, 1);
    expect(profiles.keys, ['de:hy2', 'de:vless']);
    expect(profiles.values.map((profile) => profile['cache_entry_id']), ['de:hy2', 'de:vless']);
    expect((await read())?['cache_entry_id'], 'de:vless');
    expect((await cache.read(platform: 'android', binding: binding, selectedCandidateRef: 'de:hy2'))?['cache_entry_id'], 'de:hy2');
    await cache.markProven(platform: 'android', binding: binding, entryId: 'de:hy2');
    expect((await read(preferProven: true))?['cache_entry_id'], 'de:hy2');
    now = now.add(ManagedProfileCache.refreshInterval);
    await store('de:vless');
    await store('de:hy2', candidateOnly: true, id: 'fresh-hy2');
    expect((await cache.read(platform: 'android', binding: binding, selectedCandidateRef: 'de:hy2'))?['cache_entry_id'],
        'de:hy2', reason: 'offline selection retains the proven material');
    final readsBeforeFreshnessCheck = storage.reads;
    final fresh = await cache.readProfiles(platform: 'android', binding: binding,
        selectedCandidateRefs: {'de:vless', 'de:hy2', 'de:missing'}, requireFresh: true);
    expect(storage.reads - readsBeforeFreshnessCheck, 1);
    expect(fresh.map((ref, entry) => MapEntry(ref, entry['cache_entry_id'])),
        {'de:vless': 'de:vless', 'de:hy2': 'fresh-hy2'});
    await store('de:vless', allowAlternate: false);
    expect(await cache.readProfiles(platform: 'android', binding: binding,
        selectedCandidateRefs: {'de:hy2'}, requireFresh: true), isEmpty);
    expect((await read(preferProven: true))?['cache_entry_id'], 'de:vless',
        reason: 'a withdrawn proven candidate is rejected even without an explicit candidate ref');
    await store('de:vless', revision: 'catalog-2', allowAlternate: false);
    expect(await cache.read(platform: 'android', binding: binding, selectedCandidateRef: 'de:hy2'), isNull,
        reason: 'current catalog disable/revision invalidates an older candidate and its proof');
    await store('de:hy2', candidateOnly: true);
    expect(await cache.read(platform: 'android', binding: binding, selectedCandidateRef: 'de:hy2'), isNull);
    final oldGeneration = cache.generation('android');
    await cache.clear('android');
    await store('de:hy2', candidateOnly: true, generation: oldGeneration);
    expect(await cache.readProfiles(platform: 'android', binding: binding,
        selectedCandidateRefs: {'de:hy2', 'de:vless'}), isEmpty);
    expect(await read(), isNull);
    await store('de:vless', accountBinding: 'account-B/install-A/route-A');
    await store('de:hy2', candidateOnly: true);
    expect(await cache.read(platform: 'android', binding: 'account-B/install-A/route-A', selectedCandidateRef: 'de:hy2'), isNull);
  });

  test('bundled downloads use one protected write and retain the last valid prefix', () async {
    const binding = 'account/install/route';
    const refs = ['primary', 'reserve', 'second'];
    Map<String, Object?> payload(String ref, [String config = 'fixture']) => {
      'material_candidate_ref': ref, 'cache_entry_id': ref, 'config_payload': config,
      'transport_catalog': {'revision': 'one', 'candidates': [for (final item in refs) {'candidate_ref': item}]},
    };
    final primary = payload(refs[0]);
    final reserve = (revision: 'r1', verifiedAt: now, payload: payload(refs[1]));
    final second = (revision: 'r2', verifiedAt: now, payload: payload(refs[2]));
    await cache.saveDownloaded(platform: 'windows', binding: binding, revision: 'r0',
        verifiedAt: now, payload: primary, whitelist: 'fixture');
    for (final item in [reserve, second]) {
      await cache.saveDownloaded(platform: 'windows', binding: binding, revision: item.revision,
          verifiedAt: item.verifiedAt, payload: item.payload, candidateOnly: true, whitelist: 'fixture');
    }
    final sequential = values.values.single;
    values.clear();
    final beforeReads = storage.reads, beforeWrites = storage.writes;
    await cache.saveDownloaded(platform: 'windows', binding: binding, revision: 'r0',
        verifiedAt: now, payload: primary, bundledCandidates: [reserve, second], whitelist: 'fixture');
    expect(storage.reads - beforeReads, 1);
    expect(storage.writes - beforeWrites, 1);
    expect(values.values.single, sequential);

    values.clear();
    final oversized = (revision: 'r2', verifiedAt: now, payload: payload(refs[2], 'x' * (8 * 1024 * 1024)));
    await expectLater(cache.saveDownloaded(platform: 'windows', binding: binding, revision: 'r0',
        verifiedAt: now, payload: primary, bundledCandidates: [reserve, oversized, second], whitelist: 'fixture'),
        throwsFormatException);
    final remaining = await cache.readProfiles(platform: 'windows', binding: binding, selectedCandidateRefs: refs.toSet(),
        whitelist: 'fixture');
    expect(remaining.keys.toSet(), {'primary', 'reserve'});
  });

  test('last successful candidate survives restart for several networks', () async {
    const binding = 'account-A/install-A/route-A';
    Future<void> prove(String network, String candidate, {bool externalReserve = false}) async {
      await cache.saveDownloaded(platform: 'windows', binding: binding,
        revision: 'catalog-1', verifiedAt: now, payload: {
          'cache_entry_id': candidate,
          'transport_catalog': {
            'revision': 'catalog-1', 'selected_candidate_ref': candidate,
            'candidates': [
              {'candidate_ref': 'de:reality', 'node_code': 'de'},
              {'candidate_ref': 'de:hy2', 'node_code': 'de'},
              {'candidate_ref': 'warp:warp_free:warp_direct', 'node_code': ''},
            ],
          },
        });
      await cache.markProven(platform: 'windows', binding: binding,
        entryId: candidate, networkSelectionKey: externalReserve ? null : network);
    }
    await prove('selection_wifi', 'de:reality');
    await prove('selection_ethernet', 'de:hy2');
    await prove('selection_wifi', 'warp:warp_free:warp_direct', externalReserve: true);
    cache = ManagedProfileCache(now: () => now);
    Future<String?> remembered(String network, {String account = binding}) =>
      cache.successfulCandidateRef(platform: 'windows', binding: account,
        networkSelectionKey: network);
    expect(await remembered('selection_wifi'), 'de:reality');
    expect(await remembered('selection_ethernet'), 'de:hy2');
    expect(await remembered('selection_wifi', account: 'other/install/route'), isNull);
  });

  test('offline Android context restores its ASN candidate without crossing networks', () async {
    const binding = 'account-A/install-A/route-A';
    await cache.saveDownloaded(platform: 'android', binding: binding,
      revision: 'catalog-1', verifiedAt: now, payload: {
        'cache_entry_id': 'de:hy2',
        'transport_catalog': {
          'revision': 'catalog-1', 'selected_candidate_ref': 'de:hy2',
          'candidates': [
            {'candidate_ref': 'de:hy2', 'node_code': 'de'},
          ],
        },
      });
    await cache.markProven(platform: 'android', binding: binding,
      entryId: 'de:hy2', networkSelectionKey: 'asn:64500',
      offlineNetworkSelectionKey: 'android:123:network_a');
    Future<String?> remembered(String key) => cache.successfulCandidateRef(
      platform: 'android', binding: binding, networkSelectionKey: key);
    expect(await remembered('android:123:network_a'), 'de:hy2');
    expect(await remembered('android:123:network_b'), isNull,
      reason: 'a reused Android handle must not inherit another network ASN');
    expect(await remembered('android:124:network_a'), isNull);
  });

  test('different account, inputs, platform and clock rollback cannot reuse cache', () async {
    await save('a');
    expect(await cache.read(platform: 'windows', binding: 'account-A/install-A/route-A'), isNull);
    expect(await cache.read(platform: 'android', binding: 'account-B/install-A/route-A'), isNull);
    expect(await cache.read(platform: 'android', binding: 'account-A/install-A/route-B'), isNull);
    now = now.subtract(const Duration(seconds: 1));
    expect(await read(), isNull);
  });

  test('observed expiry cannot be undone by clock rollback after restart', () async {
    await save('a');
    final verifiedAt = now;
    now = now.add(const Duration(hours: 25));
    expect(await read(), isNull);

    cache = ManagedProfileCache(now: () => now);
    now = verifiedAt.add(const Duration(hours: 1));
    expect(await read(), isNull);
  });

  test('ordinary cache reads neither rewrite storage nor poison a corrected clock', () async {
    await cache.saveDownloaded(platform: 'android', binding: 'account-A/install-A/route-A',
      revision: 'a', verifiedAt: now, payload: {
        'cache_entry_id': 'a', 'access': {'expiry_at': now.add(const Duration(days: 30)).toIso8601String()},
      });
    final raw = values.values.single;
    final correctTime = now;
    now = now.add(const Duration(days: 2));
    expect((await read())?['cache_entry_id'], 'a');
    expect(values.values.single, raw);
    now = correctTime;
    cache = ManagedProfileCache(now: () => now);
    expect((await read())?['cache_entry_id'], 'a');
    expect(values.values.single, raw);
  });

  test('authorized download after clock correction replaces a future observation', () async {
    final correctTime = now;
    now = now.add(const Duration(days: 3));
    await save('future');
    now = now.add(const Duration(hours: 25));
    expect(await read(), isNull);
    now = correctTime;
    await save('corrected');
    cache = ManagedProfileCache(now: () => now);
    expect((await read())?['cache_entry_id'], 'corrected');
    expect((await read())?['cache_verified_at'], correctTime.toIso8601String());
  });

  test('future cache schema is preserved on both read and write', () async {
    const storage = FlutterSecureStorage();
    await storage.write(key: 'pokrov-managed-profile-android-v1', value: jsonEncode({'version': 2}));
    expect(await read(), isNull);
    await expectLater(save('a'), throwsFormatException);
    expect(await storage.read(key: 'pokrov-managed-profile-android-v1'), jsonEncode({'version': 2}));
  });
}
