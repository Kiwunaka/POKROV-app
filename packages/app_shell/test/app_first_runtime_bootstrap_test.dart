import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart' hide TransportCandidate;
import 'package:pokrov_app_ui/pokrov_app_ui.dart' as ui;
import 'package:pokrov_app_shell/routing_catalog_contract.dart';
import 'package:pokrov_app_shell/routing_catalog_policy.dart';
import 'package:pokrov_app_shell/smart_access_profile.dart';
import 'package:pokrov_app_shell/src/features/rules/routing_catalog_store.dart';
import 'package:pokrov_app_shell/src/features/rules/smart_access_policy_store.dart';
import 'package:pokrov_app_shell/src/shell/managed_profile_cache.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

const _validClientUpdateSha256 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Future<void> _deleteQaDirectory(Directory directory) async {
  for (var attempt = 0;; attempt++) {
    try {
      await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      // Disposed background observations may still be closing their files.
      if (!Platform.isWindows ||
          !const {32, 145}.contains(error.osError?.errorCode) || attempt == 24) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

Future<String> _readBootstrapFixture(String name) async {
  for (final path in <String>[
    'packages/app_shell/test/fixtures/$name',
    'test/fixtures/$name',
  ]) {
    final file = File(path);
    if (await file.exists()) {
      return file.readAsString();
    }
  }
  throw FileSystemException('Fixture not found', name);
}

Map<String, Object?> _readyManagedProfile(String revision,
    {bool pending = false}) {
  return <String, Object?>{
    'provisioning': <String, Object?>{
      'status': pending ? 'pending_sync' : 'ready',
      'sync_ok': !pending,
    },
    'profile_revision': revision,
    'config_format': 'singbox-json',
    'config_payload': <String, Object?>{
      'outbounds': <Object?>[
        <String, Object?>{'type': 'selector', 'tag': 'proxy'},
      ],
      'route': <String, Object?>{'final': 'proxy'},
    },
  };
}

class _PausedSecureStoragePlatform extends TestFlutterSecureStoragePlatform {
  _PausedSecureStoragePlatform(super.data);
  final readStarted = Completer<void>();
  final releaseRead = Completer<void>();
  var reads = 0;

  @override
  Future<String?> read({required String key, required Map<String, String> options}) async {
    reads += 1;
    if (!readStarted.isCompleted) readStarted.complete();
    await releaseRead.future;
    return super.read(key: key, options: options);
  }
}

Object? _qaSorted(Object? value) {
  if (value is Map) return {for (final key in value.keys.cast<String>().toList()..sort()) key: _qaSorted(value[key])};
  if (value is List) return value.map(_qaSorted).toList();
  return value;
}

Future<String> _qaDigest(String value) async => (await Sha256().hash(utf8.encode(value))).bytes
    .map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Future<Map<String, Object?>> _qaSigned(Map<String, Object?> payload, String purpose, SimpleKeyPair key) async {
  final body = jsonEncode(_qaSorted(payload));
  final signature = await Ed25519().sign(utf8.encode('$purpose\n$body'), keyPair: key);
  return {'algorithm': 'Ed25519', 'key_id': 'qa-test', 'payload': payload,
    'payload_sha256': await _qaDigest(body), 'signature_b64': base64UrlEncode(signature.bytes).replaceAll('=', '')};
}

// Keep normal HTTPS configuration validation while the synthetic API stays local.
class _QaLocalHttpClient implements HttpClient {
  _QaLocalHttpClient(this.port, {this.controlTlsPort, this.controlError, this.controlRouteAvailable});
  final int port;
  final int? controlTlsPort;
  final Completer<Object>? controlError;
  final bool Function(Uri)? controlRouteAvailable;
  final HttpClient _client = HttpClient();
  @override
  set connectionTimeout(Duration? value) => _client.connectionTimeout = value;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (method == 'POST' && url.path == '/api/client/smart-access/first-provider-qa/control' &&
        controlRouteAvailable != null && !controlRouteAvailable!(url)) {
      throw const SocketException('Synthetic Direct API path is blocked');
    }
    final stallControl = controlTlsPort != null && method == 'POST' &&
        url.path == '/api/client/smart-access/first-provider-qa/control';
    try {
      return await _client.openUrl(method, url.replace(scheme: stallControl ? 'https' : 'http',
          host: '127.0.0.1', port: stallControl ? controlTlsPort : port));
    } on Object catch (error) {
      if (stallControl) controlError!.complete(error);
      rethrow;
    }
  }
  @override
  void close({bool force = false}) => _client.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ClientAppUpdateInfo _clientUpdateInfo({
  String url =
      'https://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov-android-arm64-v8a.apk',
  String sha256 = _validClientUpdateSha256,
  int size = 123456,
  String latestVersion = '1.0.1-beta',
  String updatePolicy = 'recommended',
}) {
  return ClientAppUpdateInfo(
    platform: 'android',
    channel: 'beta',
    latestVersion: latestVersion,
    minSupportedVersion: '1.0.0-beta',
    updatePolicy: updatePolicy,
    url: url,
    sha256: sha256,
    size: size,
    releaseNotes: 'Small beta fixes.',
    releaseNotesUrl: '',
    publishedAt: '2026-06-07T00:00:00Z',
  );
}

class _FailingFlutterSecureStorage extends FlutterSecureStorage {
  const _FailingFlutterSecureStorage({
    this.failRead = false,
    this.failWrite = false,
    this.failDelete = false,
  });

  final bool failRead;
  final bool failWrite;
  final bool failDelete;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failRead) {
      throw PlatformException(code: 'secure-store-read-unavailable');
    }
    return super.read(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failWrite) {
      throw PlatformException(code: 'secure-store-write-unavailable');
    }
    await super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (failDelete) {
      throw PlatformException(code: 'secure-store-delete-unavailable');
    }
    await super.delete(
      key: key,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
  }
}

class _RestoredFirstLaunch implements PokrovFirstLaunchStore {
  final completion = Completer<bool>();
  @override
  Future<bool> isCompleted() => completion.future;
  @override
  Future<void> markCompleted() async {}
}

class _HomeExperience implements PokrovClientExperienceStore {
  var saved = const PokrovClientExperienceState.empty().copyWith(interfaceMode: PokrovInterfaceMode.advanced);
  @override
  Future<PokrovClientExperienceState> read() async => saved;
  @override
  Future<void> write(PokrovClientExperienceState state) async { saved = state; }
}

class _HomeThemeStore extends PokrovFileThemeModeStore {
  ThemeMode saved = ThemeMode.light;
  @override
  Future<ThemeMode> read() async => saved;
  @override
  Future<void> write(ThemeMode mode) async { saved = mode; }
}

class _HomeSeasonalStore extends PokrovFileSeasonalThemeStore {
  bool saved = true;
  @override
  Future<bool> read() async => saved;
  @override
  Future<void> write(bool enabled) async { saved = enabled; }
}

class _NoConnectBootstrapper implements ManagedProfileBootstrapper {
  @override
  Never noSuchMethod(Invocation invocation) =>
      throw StateError('Home visibility must not request a managed profile');
}

Map<String, Object?> _fixtureAwgProfile() => {
  '_meta': {'transport_contract': {'id': 'pokrov.awg31.endpoint.v1',
    'sha256': '1bb49b61549ba7c4a3c2d56df445e919ebb1ed12d42e04b0cb3c915d23240818',
    'profile': 'awg31_lab', 'state': 'enabled', 'generation': 'fixture'}},
  'endpoints': [{'type': 'awg', 'tag': 'pokrov-awg31-lab',
    'useIntegratedTun': false, 'contract_id': 'pokrov.awg31.endpoint.v1',
    'private_key': base64Encode(List.filled(32, 1)), 'address': ['10.204.0.2/32'],
    'mtu': 1280, 'jc': 6, 'jmin': 48, 'jmax': 96,
    for (final name in ['s1', 's2', 's3', 's4']) name: 16,
    for (var index = 1; index <= 4; index++) 'h$index': '${index}100001-${index}100099',
    for (var index = 1; index <= 5; index++) 'i$index': '',
    'header_protection_key': base64Encode(List.filled(32, 3)),
    'content_padding_addition': '0', 'rekey_after_time': '120', 'rekey_timeout': '5',
    'reject_after_time': '180', 'keepalive_timeout': '10', 'max_handshake_attempts': '18',
    'random_trailers': true, 'peers': [{'address': '203.0.113.10', 'port': 51820,
      'public_key': base64Encode(List.filled(32, 2)), 'allowed_ips': ['0.0.0.0/0'],
      'persistent_keepalive_interval_range': '25'}]}],
  'outbounds': [{'type': 'direct', 'tag': 'direct'}, {'type': 'block', 'tag': 'block'},
    {'type': 'dns', 'tag': 'dns-out'}],
  'dns': {'servers': [{'tag': 'cloudflare', 'address': 'https://1.1.1.1/dns-query',
    'detour': 'pokrov-awg31-lab'}], 'final': 'cloudflare'},
  'route': {'final': 'pokrov-awg31-lab'},
};

void main() {
  test('refreshing device latencies retains server availability', () {
    final catalog = ClientLocationsCatalog.fromJson({
      'serverStatuses': [
        {'code': 'de2', 'countryCode': 'de', 'number': 2, 'status': 'maintenance'},
      ],
    });

    final refreshed = applyPokrovDeviceLatencies(catalog, const {});

    expect(refreshed.serverStatuses.single.status, 'maintenance');
  });

  test('acquisition waits for the chosen account without starting a trial',
      () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-acquisition-');
    addTearDown(() => directory.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final paths = <String>[];
    final handoffBearers = <String?>[];
    const handle = 'synthetic-handoff-for-installation-test';
    server.listen((request) async {
      final path = request.uri.path;
      paths.add(path);
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      request.response.headers.contentType = ContentType.json;
      if (path == '/api/client/device-pairing/claim') {
        request.response.write(jsonEncode({
          'ok': true,
          'access_token': 'paired-access', 'refresh_token': 'paired-refresh',
          'canonical_account_id': 'paired-account',
          'session': {'session_id': 'paired-session', 'account_id': 'paired-account'},
        }));
      } else if (path == '/api/acquisition/handoffs/consume') {
        handoffBearers.add(request.headers.value(HttpHeaders.authorizationHeader));
        expect(body, {'handle': handle, 'purpose': 'windows_install'});
        if (handoffBearers.length == 1) {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write('{"detail":"expired"}');
        } else {
          request.response.write('{"ok":true}');
        }
      } else if (path == '/api/client/session/refresh') {
        expect(body['refresh_token'], 'paired-refresh');
        request.response.write(jsonEncode({
          'ok': true, 'canonical_account_id': 'paired-account',
          'access_token': 'renewed-access', 'refresh_token': 'renewed-refresh',
        }));
      } else {
        request.response.statusCode = HttpStatus.badRequest;
        request.response.write('{"detail":"unexpected request"}');
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
    );
    Future<void> consume() => bootstrapper.consumeAcquisitionHandoff(
      hostPlatform: HostPlatform.windows, handle: handle, purpose: 'windows_install',
    );
    await expectLater(consume(), throwsA(isA<BootstrapFailure>()));
    expect(paths, isEmpty);
    await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'ABCD-9XYZ',
    );
    await consume();
    expect(paths, [
      '/api/client/device-pairing/claim', '/api/acquisition/handoffs/consume',
      '/api/client/session/refresh', '/api/acquisition/handoffs/consume',
    ]);
    expect(handoffBearers, ['Bearer paired-access', 'Bearer renewed-access']);
  });

  test('provisioned session uses secure storage and preserves a rotated session on restart', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-private-session-');
    addTearDown(() => directory.delete(recursive: true));
    final secrets = MemoryAppFirstSessionSecretStore();
    final bootstrapper = AppFirstRuntimeBootstrapper(
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets,
    );
    Future<void> seed() => bootstrapper.seedProvisionedSession(
      hostPlatform: HostPlatform.android,
      installId: 'private-fixture-install',
      accountId: 'private-fixture-account',
      credentials: const AppFirstSessionCredentials(
        accessToken: 'private-fixture-access', refreshToken: 'private-fixture-refresh'),
    );
    await seed();
    final state = await File('${directory.path}/app-first-session-android.json').readAsString();
    expect(jsonDecode(state)['install_id'], 'private-fixture-install');
    expect(jsonDecode(state)['account_id'], 'private-fixture-account');
    expect(state, isNot(contains('private-fixture-access')));
    expect(state, isNot(contains('private-fixture-refresh')));
    var pair = await secrets.readSessionPair(
      hostPlatform: HostPlatform.android, installId: 'private-fixture-install');
    expect(pair?.accessToken, 'private-fixture-access');
    expect(pair?.refreshToken, 'private-fixture-refresh');
    await secrets.writeSessionPair(
      hostPlatform: HostPlatform.android, installId: 'private-fixture-install',
      pair: const AppFirstSessionCredentials(accessToken: 'rotated-access', refreshToken: 'rotated-refresh'));
    await seed();
    pair = await secrets.readSessionPair(
      hostPlatform: HostPlatform.android, installId: 'private-fixture-install');
    expect(pair?.accessToken, 'rotated-access');
    expect(pair?.refreshToken, 'rotated-refresh');
  });

  test('catalog service failure retains verified policy until its signed expiry or explicit disable', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-catalog-service-failure-');
    addTearDown(() => directory.delete(recursive: true));
    const platform = HostPlatform.windows;
    const installId = 'catalog-outage-install';
    await File('${directory.path}/app-first-session-windows.json').writeAsString(jsonEncode({
      'schema_version': 1, 'install_id': installId, 'account_id': 'catalog-account',
      'session_token_storage': 'secure', 'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionToken(hostPlatform: platform, installId: installId, sessionToken: 'catalog-access');
    var now = DateTime.now().toUtc();
    String wire(DateTime value) => '${value.toIso8601String().substring(0, 19)}Z';
    final key = await Ed25519().newKeyPair();
    final envelope = await _qaSigned({
      'schema_version': 'pokrov-routing-catalog-v1', 'revision': 1, 'security_revision': 1,
      'audience': 'production', 'issued_at': wire(now.subtract(const Duration(seconds: 1))),
      'expires_at': wire(now.add(const Duration(hours: 1))),
      'sources': <Object>[], 'evidence': <Object>[], 'services': <Object>[],
    }, 'pokrov-routing-catalog-v1', key);
    final store = RoutingCatalogStore(enabled: true, now: () => now,
      verifier: RoutingCatalogVerifier(publicKeysById: {
        'qa-test': base64Encode((await key.extractPublicKey()).bytes),
      }, audience: 'production'));
    var failureCode = '';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      expect(request.uri.path, '/api/client/routing-catalog');
      expect(request.uri.queryParameters['smart_safe_local_dpi'], '1');
      expect(request.uri.queryParameters['social_local_dpi'], '1');
      request.response.headers.contentType = ContentType.json;
      if (failureCode.isEmpty) {
        request.response.write(jsonEncode({'schema': 'routing-catalog-response-v1', 'envelope': envelope}));
      } else {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.headers.set('X-POKROV-Error', failureCode);
        request.response.write(jsonEncode({'detail': failureCode}));
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/', supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets, routingCatalogStore: store, maxRequestAttempts: 1);
    final accepted = (await bootstrapper.fetchRoutingCatalog(hostPlatform: platform))!;
    expect(accepted.usingCache, isFalse);
    failureCode = 'routing_catalog_unavailable';
    final cached = (await bootstrapper.fetchRoutingCatalog(hostPlatform: platform))!;
    expect(cached.usingCache, isTrue);
    expect(cached.catalog.payloadSha256, accepted.catalog.payloadSha256);
    failureCode = 'routing_catalog_disabled';
    await expectLater(bootstrapper.fetchRoutingCatalog(hostPlatform: platform),
      throwsA(isA<BootstrapFailure>().having((error) => error.code, 'disable', failureCode)));
    expect(await store.read(), isNull, reason: 'explicit disable still withdraws cached authority');
    failureCode = '';
    await bootstrapper.fetchRoutingCatalog(hostPlatform: platform);
    now = now.add(const Duration(hours: 2));
    failureCode = 'routing_catalog_unavailable';
    await expectLater(bootstrapper.fetchRoutingCatalog(hostPlatform: platform),
      throwsA(isA<BootstrapFailure>().having((error) => error.statusCode, 'status', 503)));
    expect(await store.read(), isNull, reason: 'a service outage cannot extend the signed expiry');
  });

  test('neutral signed catalog keeps VPN defaults and rejects Selective without services', () async {
    final now = DateTime.now().toUtc();
    String wire(DateTime time) => '${time.toIso8601String().substring(0, 19)}Z';
    final key = await Ed25519().newKeyPairFromSeed(List.generate(32, (i) => i + 1));
    final envelope = await _qaSigned({
      'schema_version': 'pokrov-routing-catalog-v1', 'revision': 26,
      'security_revision': 2, 'audience': 'production',
      'issued_at': wire(now.subtract(const Duration(seconds: 1))),
      'expires_at': wire(now.add(const Duration(hours: 1))),
      'sources': <Object>[], 'evidence': <Object>[], 'services': <Object>[],
    }, 'pokrov-routing-catalog-v1', key);
    final verifier = RoutingCatalogVerifier(publicKeysById: {
      'qa-test': base64Encode((await key.extractPublicKey()).bytes),
    }, audience: 'production');
    final catalog = await verifier.verify(envelope, now: now,
      minimumRevision: 25, minimumSecurityRevision: 2, currentPayloadSha256: null);
    final policy = RoutingCatalogPolicy.fromVerified(catalog);
    expect(policy.services, isEmpty);
    for (final mode in [CatalogRoutingMode.full, CatalogRoutingMode.smartSafe]) {
      final compiled = compileCatalogDomainPolicy(policy: policy, mode: mode,
        platform: 'windows', accessState: 'paid_unlimited', vpnAvailable: true, now: now);
      expect(compiled.defaultAction, CatalogRouteAction.vpn);
      expect(compiled.rules, isEmpty);
      expect(compiled.localDpiControlHosts, isEmpty);
      final full = mode == CatalogRoutingMode.full;
      final preferences = const PokrovRoutingPreferences.defaults().copyWith(
        overrides: [PokrovRouteOverride.tryCreate(
          value: 'youtube.com', action: PokrovRouteAction.direct)!],
        purposeRoutes: {PokrovPurposeRoute.ruDirect},
        allowLan: true, lanSubnets: ['10.20.0.0/16'],
        dnsPreset: PokrovDnsPreset.cloudflare, dnsTransport: PokrovDnsTransport.direct,
      );
      final profile = ManagedProfilePayload(profileName: 'routing-fixture',
        routeMode: full ? RouteMode.fullTunnel : RouteMode.allExceptRu,
        materializedForRuntime: true, configPayload: jsonEncode({
          'inbounds': [{'type': 'tun'}],
          'outbounds': [{'type': 'direct', 'tag': 'direct'}, {'type': 'vless', 'tag': 'proxy'}],
          'route': {'final': 'proxy', 'rules': []},
          'dns': {'servers': [
            {'tag': 'dns-remote', 'address': 'https://1.1.1.1/dns-query', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'address': 'local', 'detour': 'direct'},
          ], 'final': 'dns-remote'},
        }));
      for (final policy in [compiled, null]) {
        final configured = jsonDecode(applyPokrovRoutingPreferences(profile, preferences,
          hostPlatform: HostPlatform.windows, catalogPolicy: policy,
          catalogAccessState: 'paid_unlimited', nativeCatalogWindowVersion: 1).configPayload) as Map;
        final rules = (configured['route']['rules'] as List).cast<Map>();
        expect(rules.any((rule) => rule['domain_suffix']?.contains('youtube.com') == true &&
          rule['outbound'] == 'direct'), !full);
        expect(rules.any((rule) => rule['domain_suffix']?.contains('ru') == true &&
          rule['outbound'] == 'direct'), !full);
        expect(rules.any((rule) => rule['ip_cidr']?.contains('10.20.0.0/16') == true &&
          rule['outbound'] == 'direct'), isTrue);
        final steamRoute = rules.singleWhere((rule) =>
          rule['domain_suffix']?.contains('steamcontent.com') == true);
        expect(steamRoute['domain'], contains('steampipe.akamaized.net'));
        expect(steamRoute['network'], 'tcp');
        expect(steamRoute['port'], [80, 443]);
        expect(steamRoute['outbound'], 'direct');
        expect(configured['route']['final'], 'proxy');
        final dns = configured['dns'] as Map;
        final resolver = (dns['servers'] as List).cast<Map>()
          .singleWhere((server) => server['tag'] == dns['final']);
        expect(resolver['detour'], full ? 'proxy' : isNull);
      }
    }
    final appScopeProfile = ManagedProfilePayload(
      profileName: 'routing-fixture',
      routeMode: RouteMode.selectedApps,
      materializedForRuntime: true,
      configPayload: jsonEncode({
        'inbounds': [{'type': 'tun', 'auto_route': true, 'strict_route': true}],
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'vless', 'tag': 'proxy'},
        ],
        'route': {
          'final': 'direct',
          'rules': [
            {'process_name': ['selected.exe'], 'outbound': 'proxy'},
          ],
        },
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'address': 'tcp://1.1.1.1', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'address': 'local', 'detour': 'direct'},
          ],
          'final': 'dns-remote',
        },
      }),
    );
    final appScopePolicy = compileCatalogDomainPolicy(
      policy: policy, mode: CatalogRoutingMode.includeApps, platform: 'windows',
      accessState: 'paid_unlimited', vpnAvailable: true, now: now,
    );
    for (final catalogPolicy in [null, appScopePolicy]) {
      final configured = jsonDecode(applyPokrovRoutingPreferences(
        appScopeProfile, const PokrovRoutingPreferences.defaults(),
        hostPlatform: HostPlatform.windows, catalogPolicy: catalogPolicy,
        catalogAccessState: 'paid_unlimited', nativeCatalogWindowVersion: 1,
      ).configPayload) as Map;
      final rules = (configured['route']['rules'] as List).cast<Map>();
      expect(rules.any((rule) =>
        rule['domain_suffix']?.contains('steamcontent.com') == true), isFalse);
      if (catalogPolicy != null) {
        final block = rules.indexWhere((r) => r['ip_is_private'] == true && r['action'] == 'reject');
        expect(block, greaterThan(0));
        expect(rules[block - 1]['ip_cidr'], contains('192.168.0.0/16'));
        expect(rules.indexWhere((r) => r['type'] == 'logical' && r['outbound'] == 'direct'),
            greaterThan(block));
      }
      expect(rules.take(3), [
        {'port': 53, 'action': 'hijack-dns'},
        {'action': 'sniff'},
        {
          'domain': ['api.pokrov.space', 'birch.portal-privacy.online', 'sequoia.portal-privacy.online'],
          'network': 'tcp', 'port': [443], 'process_name': ['pokrov_service.exe'],
          'action': 'route', 'outbound': 'proxy',
        },
      ]);
    }
    expect(() => compileCatalogDomainPolicy(policy: policy, mode: CatalogRoutingMode.selective,
      platform: 'windows', accessState: 'paid_unlimited', vpnAvailable: true, now: now),
      throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'catalog_service_selection_empty')));
    expect(() => compileCatalogDomainPolicy(policy: policy, mode: CatalogRoutingMode.selective,
      platform: 'windows', accessState: 'paid_unlimited', vpnAvailable: true, now: now,
      selectedServiceIds: {'removed-service'}),
      throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'catalog_selected_service_unsupported')));
  });

  test('slow RU rule feeds keep a bounded startup and the last usable files', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-rule-deadline-');
    addTearDown(() => directory.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final base = 'http://127.0.0.1:${server.port}';
    var cold = true;
    final mirrors = <String>{};
    server.listen((request) async {
      await request.drain<void>();
      final path = request.uri.path;
      if (path.endsWith('.srs')) {
        // The primary accepts the request but never sends headers.
        if (!path.startsWith('/mirror/')) return;
        mirrors.add(path);
        if (cold && path.endsWith('ip-country.srs')) {
          request.response.add([1, 2, 3]);
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
      } else {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(switch (path) {
          '/api/client/session/start-trial' => {'session': {'session_token': 'synthetic-session',
            'account_id': 'synthetic-account'}, 'provisioning': {'status': 'ready', 'sync_ok': true}},
          '/api/client/profile/managed' => _readyManagedProfile('slow-rules'),
          _ => {'ok': true},
        }));
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: base,
      allExceptRuRuleSetUrlsResolver: (tag) => ['$base/$tag.srs', '$base/mirror/$tag.srs'],
      allExceptRuRuleSetCacheMaxAge: Duration.zero, maxRequestAttempts: 1,
      supportDirectoryResolver: () async => directory, sessionSecretStore: MemoryAppFirstSessionSecretStore());
    for (final first in [true, false]) {
      cold = first;
      mirrors.clear();
      final watch = Stopwatch()..start();
      final profile = await bootstrapper.resolveManagedProfile(hostPlatform: HostPlatform.android,
          routeMode: RouteMode.allExceptRu);
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(mirrors, hasLength(4));
      final route = jsonDecode(profile.configPayload)['route'];
      expect((route['rule_set'] as List).map((rule) => rule['tag']), contains('pokrov-ru-ip-country'));
    }
  });

  test('Android supplied DNS compiles from fresh profiles and authorized cache', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-android-catalog-dns-');
    addTearDown(() => directory.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final profileDns = {'tag': 'google', 'address': '8.8.8.8', 'detour': 'proxy'};
    unawaited(() async {
      await for (final request in server) {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(switch (request.uri.path) {
          '/api/client/session/start-trial' => {'session': {'session_token': 'synthetic-session',
            'account_id': 'synthetic-account'}, 'provisioning': {'status': 'ready', 'sync_ok': true}},
          '/api/client/profile/managed' => {..._readyManagedProfile('profile-dns'),
            'config_payload': {
              'outbounds': [{'type': 'selector', 'tag': 'proxy', 'outbounds': ['vpn'], 'default': 'vpn'},
                {'type': 'vless', 'tag': 'vpn', 'server': 'vpn.example.invalid', 'server_port': 443,
                  'uuid': '11111111-1111-4111-8111-111111111111'}],
              'route': {'final': 'proxy'},
              'dns': {'servers': [
                {'tag': 'bootstrap', 'address': 'local', 'detour': 'direct'}, profileDns,
              ], 'final': 'google'},
            }},
          _ => {'ok': true},
        }));
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      allExceptRuRuleSetUrlsResolver: (_) => const [],
      supportDirectoryResolver: () async => directory, sessionSecretStore: MemoryAppFirstSessionSecretStore());
    final payload = await bootstrapper.resolveManagedProfile(hostPlatform: HostPlatform.android,
      routeMode: RouteMode.allExceptRu);
    final cached = await bootstrapper.loadCachedManagedProfile(const ManagedProfileCacheInputs(
      hostPlatform: HostPlatform.android, routeMode: RouteMode.allExceptRu));
    expect(cached, isNotNull);
    expect(cached!.configPayload, payload.configPayload);
    expect((jsonDecode(cached.configPayload)['dns']['servers'] as List).cast<Map>()
      .map((resolver) => resolver['tag']), isNot(contains('dns-remote')));
    final now = DateTime.now().toUtc();
    String wire(DateTime time) => '${time.toIso8601String().substring(0, 19)}Z';
    final key = await Ed25519().newKeyPairFromSeed(List.generate(32, (i) => i + 1));
    final verifier = RoutingCatalogVerifier(publicKeysById: {
      'qa-test': base64Encode((await key.extractPublicKey()).bytes),
    }, audience: 'lab');
    final catalog = await verifier.verify(await _qaSigned({
      'schema_version': 'pokrov-routing-catalog-v1', 'revision': 1, 'security_revision': 1,
      'audience': 'lab', 'issued_at': wire(now.subtract(const Duration(seconds: 1))),
      'expires_at': wire(now.add(const Duration(hours: 1))),
      'sources': [], 'evidence': [], 'services': [],
    }, 'pokrov-routing-catalog-v1', key), now: now,
      minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
    final policy = compileCatalogDomainPolicy(policy: RoutingCatalogPolicy.fromVerified(catalog),
      mode: CatalogRoutingMode.smartSafe, platform: 'android', accessState: 'paid_unlimited', vpnAvailable: true, now: now);
    for (final material in [payload, cached]) {
      final configuredPayload = applyPokrovRoutingPreferences(material, const PokrovRoutingPreferences.defaults(),
        hostPlatform: HostPlatform.android, catalogPolicy: policy, catalogAccessState: 'paid_unlimited',
        nativeCatalogWindowVersion: 1);
      final configured = jsonDecode(configuredPayload.configPayload) as Map;
      final dns = configured['dns'] as Map;
      final servers = (dns['servers'] as List).cast<Map>();
      expect(servers.singleWhere((resolver) => resolver['tag'] == 'google'),
        {'tag': 'google', 'type': 'udp', 'server': '8.8.8.8', 'detour': 'proxy'});
      expect(servers.singleWhere((resolver) => resolver['tag'] == dns['final'])['detour'], configured['route']['final']);
      expect(servers.singleWhere((resolver) => resolver['tag'] == 'dns-direct')['type'], 'local');
      final tun = (configured['inbounds'] as List).cast<Map>()
          .singleWhere((inbound) => inbound['type'] == 'tun');
      expect(tun['exclude_package'], containsAll([
        'ru.rt.key',
        'ru.nspk.mirpay',
        'com.idamob.tinkoff.android',
        'com.punicapp.whoosh',
        'ru.dodopizza.app',
        'www.metro.com',
        'com.vtosters.lite',
      ]));
      final route = configured['route'] as Map;
      final routes = (route['rules'] as List).cast<Map>();
      final dnsRules = (dns['rules'] as List).cast<Map>();
      for (final suffix in [
        '.ru', 'wildberries.com', 'vk.com', 'whoosh.bike', 'dodois.io', 'wbstatic.net',
      ]) {
        expect(routes.any((rule) =>
            rule['domain_suffix'] == suffix && rule['outbound'] == 'direct'), isTrue);
        expect(dnsRules.any((rule) =>
            rule['domain_suffix'] == suffix && rule['server'] == 'dns-direct'), isTrue);
      }
      expect(route['final'], 'proxy');
      final invalid = jsonDecode(material.configPayload) as Map;
      (invalid['dns']['servers'] as List).add({...profileDns, 'tag': 'dns-remote', 'detour': 'direct'});
      expect(() => applyPokrovRoutingPreferences(material.copyWith(configPayload: jsonEncode(invalid)),
        const PokrovRoutingPreferences.defaults(), hostPlatform: HostPlatform.android, catalogPolicy: policy,
        catalogAccessState: 'paid_unlimited', nativeCatalogWindowVersion: 1),
        throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'catalog_dns_lane_invalid')));
    }
  });

  test('signed service DPI is mode-bound and withdraws with its authority', () async {
    final now = DateTime.now().toUtc();
    String wire(DateTime time) => '${time.toIso8601String().substring(0, 19)}Z';
    final start = wire(now.subtract(const Duration(seconds: 2)));
    final end = wire(now.add(const Duration(hours: 1)));
    final key = await Ed25519().newKeyPairFromSeed(List.generate(32, (i) => i + 1));
    final payload = <String, Object?>{
      'schema_version': 'pokrov-routing-catalog-v1', 'revision': 1, 'security_revision': 1,
      'audience': 'lab', 'issued_at': start, 'expires_at': end,
      'sources': [{'source_id': 'youtube-source', 'url': 'https://source.example.test/',
        'revision': '1', 'sha256': await _qaDigest('youtube-source'), 'license': 'test', 'retrieved_at': start, 'expires_at': end}],
      'evidence': [{'evidence_id': 'youtube-review', 'service_id': 'youtube',
        'source_ids': ['youtube-source'], 'sha256': await _qaDigest('youtube-review'), 'origin': 'synthetic',
        'observed_at': start, 'expires_at': end}],
      'services': [{
        'service_id': 'youtube', 'display_name': 'YouTube', 'categories': ['video'],
        'enabled': true, 'classification': 'ordinary', 'reason': 'test', 'evidence_status': 'verified',
        'source_ids': ['youtube-source'], 'evidence_ids': ['youtube-review'],
        'platforms': ['android', 'windows'], 'access_states': ['paid_unlimited'],
        'route_intents': [
          {'mode': 'selective', 'action': 'vpn', 'local_dpi_control_host': 'www.youtube.com'},
          {'mode': 'smart_safe', 'action': 'vpn', 'local_dpi_control_host': 'www.youtube.com'},
        ],
        'android': [], 'windows': [], 'domains': [
          {'name': 'www.youtube.com', 'match': 'exact', 'role': 'web', 'shared': false, 'source_ids': ['youtube-source']},
          {'name': 'googlevideo.com', 'match': 'suffix', 'role': 'media', 'shared': false, 'source_ids': ['youtube-source']},
        ], 'networks': [], 'provider_capability_refs': [], 'external_gateway_policy': 'forbidden',
      }],
    };
    final verifier = RoutingCatalogVerifier(publicKeysById: {
      'qa-test': base64Encode((await key.extractPublicKey()).bytes),
    }, audience: 'lab');
    Future<RoutingCatalogPolicy> signed(Map<String, Object?> body) async => RoutingCatalogPolicy.fromVerified(
      await verifier.verify(await _qaSigned(body, 'pokrov-routing-catalog-v1', key), now: now,
        minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null));
    final policy = await signed(payload);
    CatalogDomainPolicy compile(CatalogRoutingMode mode) => compileCatalogDomainPolicy(policy: policy,
      mode: mode, platform: 'android', accessState: 'paid_unlimited', vpnAvailable: true, now: now,
      selectedServiceIds: mode == CatalogRoutingMode.selective ? {'youtube'} : const {});
    Map configured(RouteMode mode, CatalogDomainPolicy domainPolicy, bool enabled) {
      final profile = ManagedProfilePayload(profileName: 'youtube-fixture', routeMode: mode,
        materializedForRuntime: true, configPayload: jsonEncode({
          'inbounds': [{'type': 'tun'}],
          'outbounds': [{'type': 'direct', 'tag': 'direct'}, {'type': 'vless', 'tag': 'proxy'}],
          'route': {'final': 'proxy', 'rules': []},
          'dns': {'servers': [
            {'tag': 'dns-remote', 'address': 'https://1.1.1.1/dns-query', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'address': 'local', 'detour': 'direct'},
          ], 'final': 'dns-remote'},
        }));
      final preferences = const PokrovRoutingPreferences.defaults().copyWith(
        localDpiEnabled: enabled, selectedCatalogServiceIds: mode == RouteMode.selectiveServices ? {'youtube'} : {});
      return jsonDecode(applyPokrovRoutingPreferences(profile, preferences, hostPlatform: HostPlatform.android,
        catalogPolicy: domainPolicy, catalogAccessState: 'paid_unlimited', nativeCatalogWindowVersion: 1).configPayload) as Map;
    }
    final smartPolicy = compile(CatalogRoutingMode.smartSafe);
    final smart = configured(RouteMode.allExceptRu, smartPolicy, true);
    expect(smart['route']['final'], 'proxy');
    expect(smart['_meta'], isNull, reason: 'Signed permission never sends YouTube outside the VPN');
    final youtubeRules = (smart['route']['rules'] as List).cast<Map>().where((rule) =>
      rule['pokrov_catalog_window'] is Map && rule['pokrov_catalog_window']['service_id'] == 'youtube');
    expect(youtubeRules, hasLength(2));
    expect(youtubeRules.every((rule) => rule['outbound'] == smart['route']['final']), isTrue);
    final selective = configured(RouteMode.selectiveServices, compile(CatalogRoutingMode.selective), true);
    expect(selective['_meta'], isNull);
    expect(configured(RouteMode.allExceptRu, smartPolicy, false)['_meta'], isNull);
    expect(configured(RouteMode.fullTunnel, compile(CatalogRoutingMode.full), true)['_meta'], isNull);

    final identity = await catalogRuntimeIdentity(smartPolicy, localDpiServiceIds: {'youtube'});
    final replacement = jsonDecode(jsonEncode(payload)) as Map<String, Object?>;
    replacement['revision'] = 2;
    final service = (replacement['services'] as List).single as Map;
    final intent = (service['route_intents'] as List).cast<Map>()
      .singleWhere((item) => item['mode'] == 'smart_safe');
    intent.remove('local_dpi_control_host');
    expect(await catalogRuntimeRevocations(identity, policy.catalog.payloadSha256, await signed(replacement), now), {'youtube'});
    expect((await signed(replacement)).services.single.localDpiControlHostsByMode.keys.toSet(),
      {CatalogRoutingMode.selective});
    for (final (id, host) in const [
      ('discord', 'discord.com'), ('instagram', 'www.instagram.com'), ('threads', 'www.threads.com'),
    ]) {
      final candidate = jsonDecode(jsonEncode(payload)) as Map<String, Object?>;
      final service = (candidate['services'] as List).single as Map;
      service['service_id'] = id;
      (candidate['evidence'] as List).single['service_id'] = id;
      for (final intent in (service['route_intents'] as List).cast<Map>()) {
        intent['local_dpi_control_host'] = host;
      }
      service['domains'] = [
        <String, Object?>{...(service['domains'] as List).cast<Map<String, dynamic>>().first, 'name': host},
      ];
      final policy = await signed(candidate);
      final compiled = compileCatalogDomainPolicy(policy: policy, mode: CatalogRoutingMode.smartSafe,
        platform: 'windows', accessState: 'paid_unlimited', vpnAvailable: true, now: now);
      expect(compiled.localDpiControlHosts, {id: host});
      expect(compiled.matchDomain(host, now: now)?.action, CatalogRouteAction.vpn);
      final local = compileCatalogDomainPolicy(policy: policy, mode: CatalogRoutingMode.smartSafe,
        platform: 'android', accessState: 'paid_unlimited', vpnAvailable: true, now: now);
      expect(configured(RouteMode.allExceptRu, local, true)['_meta']['local_dpi']['services'], {id: host});
    }
    final otherService = jsonDecode(jsonEncode(payload)) as Map<String, Object?>;
    (otherService['services'] as List).single['service_id'] = 'other';
    (otherService['evidence'] as List).single['service_id'] = 'other';
    await expectLater(signed(otherService), throwsA(isA<RoutingCatalogFailure>().having(
      (error) => error.code, 'code', 'catalog_local_dpi_authority')));
  });

  for (final (serviceId, controlFailure, hostPlatform, comssDns, resolverBootstrapIp, staleReadback) in <(String, String?, HostPlatform, bool, String?, bool)>[
    for (final failure in const <String?>[null, 'core_egress_timeout', 'service_unavailable', 'smart_access_runtime_control_unconfirmed',
      'unknown_private_control_code', 'smart_access_signature_invalid', 'control_deadline'])
      ('gemini', failure, HostPlatform.windows, false, null, false),
    ('gemini', 'core_egress_timeout', HostPlatform.windows, false, null, true),
    ('gemini', null, HostPlatform.windows, false, '31.58.216.201', false),
    ('chatgpt', null, HostPlatform.windows, false, null, false),
    ('gemini', null, HostPlatform.android, false, null, false),
    ('gemini', null, HostPlatform.android, true, null, false),
    ('gemini', 'smart_access_signature_invalid', HostPlatform.android, false, null, false),
    ('gemini', 'smart_access_runtime_control_unconfirmed', HostPlatform.android, false, null, false),
    ('gemini', 'unknown_private_control_code', HostPlatform.android, false, null, false),
  ]) {
  test('${hostPlatform.name} explicit first-provider QA uses the signed disabled $serviceId projection through ordinary managed stage${resolverBootstrapIp != null ? ' with resolver bootstrap IP' : comssDns ? ' with Comss DNS' : controlFailure == null ? '' : ' with $controlFailure'}${staleReadback ? ' with stale owner readback' : ''}', () async {
    final refreshDuringStart = hostPlatform == HostPlatform.windows && serviceId == 'gemini' && controlFailure == null;
    final youtubeFailover = hostPlatform == HostPlatform.android && !comssDns && controlFailure == null;
    final providerId = youtubeFailover ? 'pokrov-de2' : 'owned-provider';
    final controlClientState = hostPlatform == HostPlatform.windows && controlFailure == 'smart_access_runtime_control_unconfirmed'
        ? 'protocol_incompatible' : null;
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final directory = await Directory.systemTemp.createTemp('pokrov-first-provider-qa-');
    addTearDown(() => _deleteQaDirectory(directory));
    final now = DateTime.now().toUtc();
    String wire(DateTime time) => '${time.toIso8601String().substring(0, 19)}Z';
    final start = wire(now.subtract(const Duration(seconds: 1)));
    final end = wire(now.add(const Duration(hours: 1)));
    final qaEnd = wire(now.add(const Duration(minutes: 5)));
    const qaAudience = String.fromEnvironment('POKROV_SMART_ACCESS_AUDIENCE', defaultValue: 'production');
    final key = await Ed25519().newKeyPairFromSeed(List.generate(32, (i) => i + 1));
    final public = base64Encode((await key.extractPublicKey()).bytes);
    final coreHash = await _qaDigest('actual fixture core');
    const admission = '1234567890abcdef1234567890abcdef';
    const leaseId = 'abcdef0123456789abcdef0123456789';
    final domainNames = serviceId == 'gemini'
        ? ['gemini.google.com', 'geminiweb-pa.clients6.google.com'] : ['chatgpt.com', 'ws.chatgpt.com'];
    final service = <String, Object?>{'service_id': serviceId, 'display_name': serviceId, 'categories': ['ai'],
      'enabled': hostPlatform == HostPlatform.android, 'classification': 'geo_restricted', 'reason': 'test domain metadata', 'evidence_status': 'source_only',
      'source_ids': ['qa-source'], 'evidence_ids': ['domain-review'], 'platforms': ['windows'],
      'access_states': ['paid_unlimited'], 'route_intents': <Object>[], 'android': <Object>[], 'windows': <Object>[],
      'domains': [for (final name in domainNames) {'name': name, 'match': 'exact', 'shared': false, 'role': 'web', 'source_ids': ['qa-source']}],
      'networks': <Object>[], 'provider_capability_refs': <Object>[], 'external_gateway_policy': 'forbidden'};
    final catalogEnvelope = await _qaSigned({'schema_version': 'pokrov-routing-catalog-v1', 'revision': 1,
      'security_revision': 1, 'audience': qaAudience, 'issued_at': start, 'expires_at': end,
      'sources': [{'source_id': 'qa-source', 'url': 'https://source.example.test/', 'revision': '1',
        'sha256': await _qaDigest('source'), 'license': 'test', 'retrieved_at': start, 'expires_at': end}],
      'evidence': [{'evidence_id': 'domain-review', 'service_id': serviceId, 'source_ids': ['qa-source'],
        'sha256': await _qaDigest('domain metadata'), 'origin': 'current-origin', 'observed_at': start, 'expires_at': end}],
      'services': [service]}, 'pokrov-routing-catalog-v1', key);
    final catalogVerifier = RoutingCatalogVerifier(publicKeysById: {'qa-test': public}, audience: qaAudience);
    final catalog = await catalogVerifier.verify(catalogEnvelope, now: now, minimumRevision: 0,
      minimumSecurityRevision: 1, currentPayloadSha256: null);
    final policy = RoutingCatalogPolicy.fromVerified(catalog);
    expect(() => compileCatalogDomainPolicy(policy: policy, mode: CatalogRoutingMode.selective,
      platform: 'windows', accessState: 'paid_unlimited', vpnAvailable: true,
      now: now, selectedServiceIds: {serviceId}), throwsA(isA<RoutingCatalogFailure>()),
      reason: 'the public compiler must keep the original disabled service unavailable');
    final permission = <String, Object?>{'permission_id': 'owned-permission', 'provider_id': providerId, 'revision': 1,
      'status': 'approved', 'embedded_use_allowed': true, 'review_ref': 'permission-review',
      'review_sha256': await _qaDigest('permission'), 'issued_at': start, 'expires_at': end,
      'max_new_connections_per_minute': 1, 'max_concurrent_connections_per_lease': 1, 'relay_connect_policy': null};
    final provider = <String, Object?>{'provider_id': providerId, 'revision': 1, 'kind': hostPlatform == HostPlatform.android && !youtubeFailover ? 'external' : 'owned', 'enabled': true,
      'permission_id': 'owned-permission', 'resolver_url': 'https://dns.example.test/dns-query',
      if (resolverBootstrapIp != null) 'resolver_bootstrap_ip': resolverBootstrapIp,
      'relay_addresses': ['1.1.1.1'], 'privacy_review_ref': 'privacy-review', 'privacy_review_sha256': await _qaDigest('privacy')};
    final capability = <String, Object?>{'capability_id': '$serviceId-qa', 'provider_id': providerId, 'provider_revision': 1,
      'service_id': serviceId, 'enabled': false, 'verification': 'source_only',
      'checks': {for (final name in const ['resolver_transport', 'dns_answer', 'tls_certificate', 'feature_request']) name: 'NOT_VERIFIED'},
      'platform': hostPlatform.name, 'origin': 'current-origin', 'family': 'ipv4', 'feature': 'web_request',
      'transport': 'tls_tcp_443_visible_sni', 'domains': [for (final name in domainNames) {'name': name, 'match': 'exact'}],
      'proof_ref': 'unverified-proof', 'proof_sha256': await _qaDigest('unverified proof'), 'observed_at': start, 'expires_at': end};
    final providerHash = await _qaDigest(jsonEncode(_qaSorted({'schema_version': 'pokrov-smart-access-providers-v1',
      'revision': 1, 'security_revision': 1, 'audience': qaAudience, 'issued_at': start, 'expires_at': end,
      'permissions': [permission], 'providers': [provider], 'capabilities': [capability]})));
    String? installId;
    Map<String, Object?>? permitEnvelope;
    Map<String, dynamic>? claimRequest;
    var claimPosts = 0;
    var controlPosts = 0;
    var terminateQa = false;
    late ConnectionManager manager;
    final controlResumeCompleted = Completer<void>();
    final requests = <String>[];
    final controlDeadline = controlFailure == 'control_deadline';
    final actionTimeout = Duration(seconds: controlDeadline ? 2 : 18);
    final controlError = Completer<Object>();
    final controlAccepted = Completer<void>();
    ServerSocket? controlServer;
    if (controlDeadline) {
      controlServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>[];
      controlServer.listen((socket) {
        sockets.add(socket);
        socket.listen((_) {});
        if (!controlAccepted.isCompleted) controlAccepted.complete();
      });
      addTearDown(() async {
        for (final socket in sockets) { socket.destroy(); }
        await controlServer!.close();
      });
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const transportFeatures = ['singbox_reality_v1', 'singbox_tls_v1', 'singbox_utls_v1', 'singbox_vless_v1'];
    Map<String, Object?> candidate(String node) => {
      'candidate_ref': '$node:qa_vless', 'profile_ref': 'qa_vless',
      'node_code': node, 'country_code': 'DE', 'protocol': 'vless', 'transport': 'tcp',
      'protection': 'reality', 'priority': node == 'de' ? 0 : 1,
      'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
        'platforms': [hostPlatform.name], 'required_features': transportFeatures},
    };
    Map<String, Object?> candidateConfig(String endpoint) => {
      'outbounds': [
        {'type': 'selector', 'tag': 'proxy', 'outbounds': ['qa-vpn'], 'default': 'qa-vpn'},
        {'type': 'vless', 'tag': 'qa-vpn', 'server': endpoint, 'server_port': 443,
          'uuid': '11111111-1111-4111-8111-111111111111', 'tls': {'enabled': true, 'server_name': endpoint,
            'utls': {'enabled': true, 'fingerprint': 'chrome'},
            'reality': {'enabled': true, 'public_key': base64UrlEncode(List.filled(32, 1)).replaceAll('=', ''),
              'short_id': '0123456789abcdef'}}},
      ],
      if (comssDns) 'dns': {'servers': [{'tag': 'profile-dns', 'address': '8.8.8.8', 'detour': 'proxy'}],
        'final': 'profile-dns'},
      'route': {'final': 'proxy'},
    };
    unawaited(() async {
      await for (final request in server) {
        requests.add(request.uri.path);
        final raw = await utf8.decoder.bind(request).join();
        final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        Object reply = {'ok': true};
        switch (request.uri.path) {
          case '/api/client/session/start-trial':
            installId = body['install_id'] as String;
            reply = {'session': {'session_token': 'synthetic-qa-session', 'account_id': 'synthetic-qa-account'},
              'provisioning': {'status': 'ready', 'sync_ok': true}};
          case '/api/client/subscription':
            reply = {'access_state': 'paid_unlimited', 'lane': 'paid', 'first_provider_qa': {'admission_id': admission, 'state': 'pending'}};
          case '/api/client/profile/managed':
            reply = {..._readyManagedProfile('qa-real-material'),
              'transport_profile': 'qa_vless', 'transport_kind': 'reality',
              'access': {'access_state': 'paid_unlimited', 'expiry_at': end},
              'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'qa-real-material',
                'selected_candidate_ref': 'de:qa_vless',
                'candidates': [candidate('de'), if (youtubeFailover) candidate('de2')]},
              'config_payload': candidateConfig('vpn.example.invalid'),
              if (youtubeFailover) 'candidate_materials': [
                for (final node in ['de', 'de2']) {
                  'candidate_ref': '$node:qa_vless', 'transport_kind': 'reality',
                  'config_format': 'singbox-json',
                  'config_payload': candidateConfig(node == 'de' ? 'vpn.example.invalid' : 'reserve.example.invalid'),
                },
              ]};
          case '/api/client/routing-catalog':
            reply = {'schema': 'routing-catalog-response-v1', 'envelope': catalogEnvelope};
          case '/api/client/smart-access/first-provider-qa/claim':
            claimPosts++;
            claimRequest = body;
            final binding = await _qaDigest('pokrov-smart-access-device-v1\u0000${body['request_nonce']}\u0000synthetic-qa-account\u0000$installId');
            final issued = wire(DateTime.now().toUtc().add(hostPlatform == HostPlatform.android
                ? const Duration(seconds: 2) : Duration.zero));
            final lease = <String, Object?>{'schema_version': 'pokrov-smart-access-lease-v1', 'lease_id': leaseId,
              'audience': qaAudience, 'provider_id': providerId, 'provider_revision': 1, 'permission_id': 'owned-permission',
              'permission_revision': 1, 'capability_id': '$serviceId-qa', 'provider_policy_revision': 1, 'provider_security_revision': 1,
              'provider_policy_sha256': providerHash, 'catalog_revision': 1, 'catalog_security_revision': 1,
              'catalog_sha256': catalog.payloadSha256, 'service_id': serviceId, 'platform': hostPlatform.name, 'origin': 'current-origin',
              'family': 'ipv4', 'feature': 'web_request', 'transport': 'tls_tcp_443_visible_sni', 'issued_at': issued,
              'new_flows_until': qaEnd, 'active_flows_until': qaEnd, 'resolver_url': provider['resolver_url'],
              if (resolverBootstrapIp != null) 'resolver_bootstrap_ip': resolverBootstrapIp,
              'relay_addresses': provider['relay_addresses'], 'domains': capability['domains'],
              'max_new_connections_per_minute': 1, 'max_concurrent_connections': 1, 'relay_connect_policy': null};
            final grant = await _qaSigned({'schema_version': 'pokrov-smart-access-grant-v1', 'request_nonce': body['request_nonce'],
              'device_binding': binding, 'profile_sha256': body['profile_sha256'], 'route_mode': body['route_mode'], 'lease': lease},
              'pokrov-smart-access-grant-v1', key);
            permitEnvelope = await _qaSigned({'schema_version': 'pokrov-smart-access-first-provider-qa-v1', 'permit_id': admission,
              'request_nonce': body['request_nonce'], 'device_binding': binding, 'candidate_ref': '$serviceId-qa',
              'profile_sha256': body['profile_sha256'], 'catalog_sha256': catalog.payloadSha256, 'provider_policy_sha256': providerHash,
              'client_release': body['client_release'], 'core_version': body['core_version'], 'core_module_sha256': body['core_module_sha256'],
              'route_mode': body['route_mode'], 'issued_at': issued, 'expires_at': qaEnd, 'max_attempts': 1, 'renewable': false,
              'qa_projection': {'service': service, 'provider': provider, 'permission': permission, 'capability': capability,
                'action': 'approved_gateway', 'route_mode': body['route_mode']}, 'grant_envelope': grant},
              'pokrov-smart-access-first-provider-qa-v1', key);
            reply = {'schema': 'smart-access-first-provider-qa-response-v1', 'envelope': permitEnvelope};
          case '/api/client/smart-access/first-provider-qa/control':
            controlPosts++;
            if (refreshDuringStart && controlPosts == 1) {
              expect(manager.busy, isFalse);
              await manager.resume();
              controlResumeCompleted.complete();
            }
            final issued = DateTime.now().toUtc().add(hostPlatform == HostPlatform.android
                ? const Duration(seconds: 2) : Duration.zero);
            reply = {'schema': 'smart-access-first-provider-qa-control-response-v1',
              if (!terminateQa) 'runtime_capability': 'saqa1.c3ludGhldGlj.${await _qaDigest('synthetic hmac')}',
              'envelope': await _qaSigned({'schema_version': 'pokrov-smart-access-control-v1',
                'request_nonce': body['request_nonce'],
                'device_binding': await _qaDigest('pokrov-smart-access-device-v1\u0000${body['request_nonce']}\u0000synthetic-qa-account\u0000$installId'),
                'profile_digest': body['profile_digest'], 'platform': hostPlatform.name, 'audience': qaAudience,
                'action': terminateQa ? 'terminate' : 'none', 'reason': terminateQa ? 'access_denied' : 'current',
                'issued_at': wire(issued), 'expires_at': wire(issued.add(const Duration(seconds: 60)))},
                'pokrov-smart-access-control-v1', key)};
            if (controlFailure == 'smart_access_signature_invalid') {
              ((reply as Map)['envelope'] as Map)['signature_b64'] = base64UrlEncode(List.filled(64, 0)).replaceAll('=', '');
            }
        }
        if (hostPlatform == HostPlatform.android &&
            request.uri.path.startsWith('/api/client/smart-access/first-provider-qa/')) {
          final issued = DateTime.parse(((reply as Map)['envelope'] as Map)['payload']['issued_at'] as String);
          final untilReply = issued.subtract(const Duration(milliseconds: 350)).difference(DateTime.now().toUtc());
          if (untilReply > Duration.zero) await Future<void>.delayed(untilReply);
        }
        request.response.write(jsonEncode(reply));
        await request.response.close();
      }
    }());
    Map? staged;
    ({String outbound, Map dnsServer}) webRoute(Uri url) {
      final route = staged!['route'] as Map;
      final dns = staged!['dns'] as Map;
      bool matchesDomain(Map rule) => (rule['domain'] as List?)?.contains(url.host) == true ||
          ((rule['domain_suffix'] as List?)?.cast<String>().any((suffix) =>
            url.host == suffix || url.host.endsWith('.$suffix')) ?? false);
      final routeRule = (route['rules'] as List).cast<Map>().where((rule) =>
        matchesDomain(rule) && (rule['network'] == null || rule['network'] == 'tcp') &&
        (rule['port'] == null || (rule['port'] as List).contains(url.port))).firstOrNull;
      final dnsRule = (dns['rules'] as List).cast<Map>().where((rule) =>
        matchesDomain(rule)).firstOrNull;
      final dnsServer = (dns['servers'] as List).cast<Map>().firstWhere((server) =>
        server['tag'] == (dnsRule?['server'] ?? dns['final']));
      return (outbound: (routeRule?['outbound'] ?? routeRule?['action'] ?? route['final']) as String,
        dnsServer: dnsServer);
    }
    bool controlRouteAvailable(Uri url) {
      final selected = webRoute(url);
      return selected.outbound == 'proxy' && selected.dnsServer['detour'] == 'proxy';
    }
    final issuedTimeWaits = <Duration>[];
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'https://app.pokrov.space', apiFallbackBaseUrls: const [],
      delayScheduler: (delay) async { issuedTimeWaits.add(delay); await Future<void>.delayed(delay); },
      httpClientFactory: () => _QaLocalHttpClient(server.port, controlTlsPort: controlServer?.port, controlError: controlError,
        controlRouteAvailable: controlRouteAvailable),
      supportDirectoryResolver: () async => directory, sessionSecretStore: MemoryAppFirstSessionSecretStore(), maxRequestAttempts: 1,
      allExceptRuRuleSetUrlsResolver: (_) => const [],
      routingCatalogStore: RoutingCatalogStore(enabled: true, verifier: catalogVerifier),
      smartAccessPolicyStore: SmartAccessPolicyStore(enabled: false,
        verifier: SmartAccessVerifier(providerKeysById: {}, leaseKeysById: {'qa-test': public}, audience: qaAudience)));
    final localWindows = bootstrapper.buildLocalSmartAccessBase(hostPlatform: hostPlatform);
    expect(localWindows.disableMemoryLimit, hostPlatform == HostPlatform.windows);
    expect(localWindows.copyWith(configPayload: localWindows.configPayload).disableMemoryLimit, hostPlatform == HostPlatform.windows,
      reason: 'routing preparation must retain the Windows memory policy');
    expect(bootstrapper.buildLocalSmartAccessBase(hostPlatform: HostPlatform.android).disableMemoryLimit, isFalse);
    await bootstrapper.resolveManagedProfile(hostPlatform: hostPlatform, routeMode: RouteMode.fullTunnel,
      runtimeFeatures: {RuntimeTransportFeature.reality, RuntimeTransportFeature.tls, RuntimeTransportFeature.utls, RuntimeTransportFeature.vless}, coreRelease: '1.2.10');
    final account = AccountSessionCoordinator(accountActions: bootstrapper)
      ..updateSubscriptionInfo(await bootstrapper.fetchClientSubscription(hostPlatform: hostPlatform));
    final phase = <String, Object?>{'phase': 'initialized', 'supportsLiveConnect': true, 'canConnect': true,
      'canInitialize': false, 'coreVersion': '1.2.10', 'coreModuleSha256': coreHash,
      'routingCatalogWindowVersion': 1, 'routingCatalogControlVersion': 4, 'smartAccessLeaseVersion': 1,
      'smartAccessRuntimeControlVersion': 1, 'coreEgressValidationRequired': true,
      'transportCapabilitiesJson': jsonEncode({'schema': 1, 'features': [
        if (youtubeFailover) RuntimeTransportFeature.youtubeFailover.wireName, ...transportFeatures,
      ]})};
    final nativeCalls = <String>[];
    final bootRef = hostPlatform == HostPlatform.android ? 'android:1' : 'windows:0123456789abcdef0123456789abcdef';
    const networkRef = 'network_0123456789abcdef0123456789abcdef';
    String? nativeBoundRequestId;
    int? failedProbeStartedAtMs;
    final failureReadbackEntered = Completer<void>();
    final failureReadbackResume = Completer<void>();
    var probeId = 1;
    var guardClosed = false;
    var failBoundConnect = false;
    var stopConfirmed = true;
    var postStartProofPending = false;
    var postStartProofObserved = false;
    var boundProgressReads = 0;
    final resumeWifiEntered = Completer<void>();
    final resumeWifi = Completer<PokrovWifiNetworkStatus>();
    Future<void>? pendingResume;
    var wifiReads = 0;
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call.method);
      final args = call.arguments as Map? ?? {};
      switch (call.method) {
        case 'runtimeEngine.clockSnapshot':
          return {'schema': 1, 'boot_ref': bootRef, 'elapsed_ms': 1000, 'quantum_ms': 1};
        case 'runtimeEngine.snapshot':
          if (postStartProofPending) {
            fail('Android QA must observe its exact pending Start, not an unbound snapshot');
          }
        case 'runtimeEngine.snapshotForConnectRequest':
          expect(args['requestId'], nativeBoundRequestId);
          boundProgressReads++;
          phase.addAll({'phase': 'running', 'connection_pending': boundProgressReads == 1,
            'transportProofPending': false,
            'hostHealth': boundProgressReads == 2 ? 'needsAttention' : 'healthy',
            'coreEgressValidated': boundProgressReads == 2 ? null : true,
            'effectiveProfileDigest': boundProgressReads == 1 ? null : phase['stagedProfileDigest']});
          if (boundProgressReads == 3) {
            postStartProofPending = false;
            postStartProofObserved = true;
          }
          return {'schema': 1, 'requestId': nativeBoundRequestId, 'snapshot': {...phase}};
        case 'runtimeEngine.transportNetworkContext':
          return {'schema': 1, 'network_context_ref': networkRef};
        case 'runtimeEngine.candidateNetwork':
          return {'selection_key': 'qa-network', 'context_ref': 'qa-context', 'network_available': true, 'ipv6_available': false};
        case 'runtimeEngine.probeCandidate':
          return {'success': true, 'failure_kind': '', 'duration_ms': 1, 'stage': 'http_64k'};
        case 'runtimeEngine.readSmartAccessRestrictions':
          return {'schema': 1, 'journalJson': jsonEncode({'schema': 1, 'snapshot_sha256': await _qaDigest('[]'), 'entries': <Object>[]})};
        case 'runtimeEngine.acknowledgeSmartAccessRestrictions':
          return {'schema': 1, 'snapshotSha256': args['snapshotSha256'], 'acknowledged': true};
        case 'runtimeEngine.stageManagedProfile':
          staged = jsonDecode(args['configPayload'] as String) as Map;
          phase.addAll({'phase': 'configStaged', 'stagedProfileDigest': args['expectedProfileDigest'],
            'stagedConfigPath': '/synthetic/managed.json', 'profileIdentityOrigin': hostPlatform == HostPlatform.android ? 'android_service_stage_request_sha256' : 'windows_service_stage_request_sha256'});
        case 'runtimeEngine.connect':
        case 'runtimeEngine.connectWithCoreIdentity':
          nativeBoundRequestId = null;
          if (call.method == 'runtimeEngine.connectWithCoreIdentity') {
            expect(args, hasLength(7));
            expect(args['expectedCoreModuleSha256'], coreHash);
            expect(args['expectedProfileDigest'], phase['stagedProfileDigest']);
            expect(args['expectedNetworkContextRef'], networkRef);
            expect(args['bootRef'], bootRef);
            expect(args['startedElapsedMs'], 1000);
            expect(args['deadlineElapsedMs'], 1000 + actionTimeout.inMilliseconds);
            expect(args['requestId'], matches(r'^[a-f0-9]{32}$'));
            nativeBoundRequestId = args['requestId'] as String;
            if (refreshDuringStart && pendingResume != null) {
              final resume = pendingResume;
              pendingResume = null;
              expect(manager.busy, isTrue);
              expect(manager.snapshot?.effectiveProfileDigest, isNull);
              resumeWifi.complete(const PokrovWifiNetworkStatus.unavailable());
              await resume;
            }
            if (failBoundConnect) {
              throw PlatformException(code: 'core_identity_connect_failed', details: {
                'schema': 1, 'requestId': nativeBoundRequestId, 'operation': 'core_connect',
                'nativePhase': 'config_staged', 'failureKind': 'core_start_failed',
                'moduleMatches': true, 'profileMatches': true,
              });
            }
          }
          phase.addAll({'phase': 'running', 'effectiveProfileDigest': phase['stagedProfileDigest'],
            'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy', 'dnsReady': true,
            'coreEgressValidated': true, 'tunInterfacePresent': true, 'vpnRoutesPresent': true});
          if (hostPlatform == HostPlatform.android && nativeBoundRequestId != null) {
            postStartProofPending = true;
            phase.addAll({'phase': 'initialized', 'connection_pending': true,
              'effectiveProfileDigest': null, 'transportProofPending': false,
              'hostHealth': 'needsAttention', 'coreEgressValidated': null});
          }
          if (nativeBoundRequestId != null) {
            return {'schema': 1, 'requestId': nativeBoundRequestId, 'snapshot': {...phase}};
          }
        case 'runtimeEngine.readSmartAccessLeases':
          if (staleReadback) {
            failureReadbackEntered.complete();
            await failureReadbackResume.future;
          }
          final failedProbe = failedProbeStartedAtMs != null;
          final startedAt = failedProbeStartedAtMs ??
              DateTime.parse((permitEnvelope!['payload'] as Map)['issued_at'] as String).millisecondsSinceEpoch + 1;
          final completedAt = failedProbe ? DateTime.now().toUtc().millisecondsSinceEpoch : startedAt + 3;
          return {'schema': 1, 'profileDigest': args['profileDigest'], 'leaseIdsJson': jsonEncode({'schema': 1,
            'lease_ids': [leaseId], 'selections': [{'service_id': serviceId, 'lease_id': leaseId, 'selection_index': 0,
              'state': 'gateway', 'available': true, 'readiness': {'probe_id': probeId, 'lease_id': leaseId,
                'started_at_ms': startedAt, 'completed_at_ms': completedAt,
                'status': guardClosed || failedProbe ? 'failure' : 'pass', 'fallback_guard_closed': guardClosed || failedProbe,
                'stages': [for (var i = 0; i < 3; i++) {'stage': ['resolver', 'dns', 'tls'][i],
                  'result': failedProbe && i == 2 ? 'failure' : 'pass',
                  'observed_at_ms': failedProbe ? completedAt : startedAt + i + 1, 'duration_ms': 1,
                  if (failedProbe && i == 2) 'reason': 'tls_timeout'}]}}]})};
        case 'runtimeEngine.configureBoundSmartAccessRuntimeControl':
          if (hostPlatform == HostPlatform.android) {
            expect(postStartProofObserved, isTrue);
            expect(boundProgressReads, 3);
          }
          if (nativeBoundRequestId == null || args['requestId'] != nativeBoundRequestId) {
            throw PlatformException(code: 'connect_owner_changed');
          }
          if (controlFailure != null) {
            if (controlFailure == 'core_egress_timeout') {
              failedProbeStartedAtMs = DateTime.now().toUtc().millisecondsSinceEpoch;
            }
            throw PlatformException(code: controlFailure, message: 'private control message',
              details: controlClientState ?? const {'capability': 'private control capability'});
          }
          final config = jsonDecode(args['configJson'] as String) as Map;
          expect(config['capability'], startsWith('saqa1.'));
          expect(config['profile_digest'], phase['stagedProfileDigest'] ?? phase['effectiveProfileDigest']);
          final lease = (staged!['outbounds'] as List).cast<Map>()
              .singleWhere((outbound) => outbound['type'] == 'pokrov-smart-access');
          expect(config['issued_at'], lease['issued_at']);
          expect(config['expires_at'], lease['new_flows_until']);
          expect(config['expires_at'], lease['active_flows_until']);
          phase.remove('stagedProfileDigest');
          return {'schema': 1, 'requestId': args['requestId'], 'profileDigest': args['profileDigest'], 'configured': true};
        case 'runtimeEngine.revokeSmartAccessLease':
          expect(args['leaseId'], leaseId);
          return {'schema': 1, 'profileDigest': args['profileDigest'], 'leaseId': args['leaseId'], 'revoked': true};
        case 'runtimeEngine.disconnect':
        case 'runtimeEngine.cancelAndConfirmConnectStopped':
          if (call.method == 'runtimeEngine.cancelAndConfirmConnectStopped') {
            expect(args['requestId'], nativeBoundRequestId);
            if (!stopConfirmed) return {'schema': 1, 'requestId': args['requestId'], 'settled': false};
          }
          phase.addAll({'phase': 'initialized', 'coreEgressValidated': false, 'dnsReady': false,
            'effectiveProfileDigest': '', 'tunInterfacePresent': false, 'vpnRoutesPresent': false,
            'protectionRetained': false});
          if (call.method == 'runtimeEngine.cancelAndConfirmConnectStopped') {
            nativeBoundRequestId = null;
            return {'schema': 1, 'requestId': args['requestId'], 'settled': true};
          }
      }
      return {...phase};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final firstLaunch = _RestoredFirstLaunch()..completion.complete(true);
    final first = FirstSessionCoordinator(store: firstLaunch)..complete(animated: false);
    final runtime = createRuntimeEngine(hostPlatform: hostPlatform);
    final experience = _HomeExperience();
    if (comssDns) {
      experience.saved = experience.saved.copyWith(routingPreferences:
        const PokrovRoutingPreferences.defaults().copyWith(dnsPreset: PokrovDnsPreset.comss));
    }
    if (refreshDuringStart) {
      experience.saved = experience.saved.copyWith(routingPreferences:
        const PokrovRoutingPreferences.defaults().copyWith(pauseOnTrustedWifi: true, trustedWifiNames: ['Home']));
    }
    manager = ConnectionManager(appContext: buildSeedAppContext(hostPlatform: hostPlatform),
      runtimeEngine: runtime, bootstrapper: bootstrapper, actionTimeout: actionTimeout,
      accountSessionCoordinator: account, firstSessionCoordinator: first, clientExperienceStore: experience,
      connectHintStore: const PokrovFileConnectHintStore(), windowsTunnelAuthorizer: () async => PokrovWindowsTunnelAuthorization.allowed,
      currentWifiProbe: () async {
        if (refreshDuringStart && wifiReads++ == 0) {
          resumeWifiEntered.complete();
          return resumeWifi.future;
        }
        return const PokrovWifiNetworkStatus.unavailable();
      },
      authorizeAndroidConnect: () async => true, refreshSubscription: () async => true, onNotice: (_, __) {});
    if (comssDns || refreshDuringStart) manager.updateExperience(experience.saved);
    addTearDown(() async {
      manager.dispose();
      // Join background lifecycle delivery before removing its temporary outbox.
      await bootstrapper.reportRuntimeStats(hostPlatform: hostPlatform,
        runtimePhase: 'disconnected', connected: false);
    });
    expect(requests.where((path) => path.endsWith('/claim')), isEmpty, reason: 'availability cannot issue a permit');
    if (refreshDuringStart) {
      phase['phase'] = 'running';
      pendingResume = manager.resume();
      await resumeWifiEntered.future.timeout(const Duration(seconds: 5));
      phase['phase'] = 'initialized';
      await manager.readSnapshot();
      expect(manager.firstProviderQaAdmissionId, admission);
    }
    if (controlDeadline) {
      final elapsed = Stopwatch()..start();
      final pending = manager.startFirstProviderQa(admission);
      await controlAccepted.future.timeout(const Duration(seconds: 5));
      expect(manager.status.phase, ConnectionPhase.connected);
      await pending;
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 4)), reason: 'the control deadline bounds an unfinished TLS handshake');
      expect(await controlError.future.timeout(const Duration(seconds: 10)),
        isA<SocketException>().having((error) => error.osError, 'OS error', isNull));
      final context = await manager.readFirstProviderQaContext();
      expect(context?['control_delivery'], 'failed');
      expect(context?['api_failure_kind'], 'request_timeout');
      expect(context?['failure_operation'], 'qa_control');
      expect(context?['error_code'], 'API-002');
      expect(context?['os_error_code'], isNull);
      expect(context?['proof_current'], isNot(true));
      expect(manager.status.phase, ConnectionPhase.connected);
      expect(nativeCalls, isNot(contains('runtimeEngine.configureBoundSmartAccessRuntimeControl')));
      await manager.disconnect();
      expect(await manager.readFirstProviderQaContext(), {
        'control_delivery': 'failed', 'failure_operation': 'qa_control', 'error_code': 'API-002',
        'api_failure_kind': 'request_timeout',
      });
      return;
    }
    if (staleReadback) {
      final failedStart = expectLater(manager.startFirstProviderQa(admission),
        throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'core_egress_timeout')));
      try {
        await failureReadbackEntered.future.timeout(const Duration(seconds: 5));
        // The native owner ends without changing the manager's operation generation.
        await runtime.disconnect();
        expect((runtime as RuntimeConnectCancellation).activeConnectRequestId, isNull);
      } finally {
        failureReadbackResume.complete();
      }
      await failedStart;
      final context = await manager.readFirstProviderQaContext();
      expect(context?['qa_probe_status'], isNull);
      expect(context?['qa_probe_stages'], isNull);
      expect(context?['proof_current'], isNot(true));
      final event = experience.saved.protectionEvents.singleWhere((event) => event.kind == 'qa_start_failed');
      expect(event.detail, isNot(contains('qa_probe_')));
      expect(nativeCalls.where((method) => method == 'runtimeEngine.readSmartAccessLeases'), hasLength(1));
      await manager.readSnapshot();
      await manager.disconnect();
      return;
    }
    if (controlFailure != null) {
      if (controlFailure == 'smart_access_signature_invalid') {
        await manager.startFirstProviderQa(admission);
        expect(nativeCalls, isNot(contains('runtimeEngine.configureBoundSmartAccessRuntimeControl')));
      } else {
        await expectLater(manager.startFirstProviderQa(admission), throwsA(isA<PlatformException>()));
      }
      final context = await manager.readFirstProviderQaContext();
      final connected = manager.status.phase;
      await manager.disconnect();
      expect(context?['control_delivery'], 'failed');
      final reason = controlFailure == 'unknown_private_control_code' ? 'unclassified' : controlFailure;
      expect(context?['control_reason'], reason);
      expect(context?['control_client_state'], controlClientState);
      if (controlFailure != 'smart_access_signature_invalid') {
        expect(context?['start_error'], contains('qa_start: PlatformException'));
        final event = experience.saved.protectionEvents.singleWhere((event) => event.kind == 'qa_start_failed');
        final detail = PokrovProtectionEvent.fromJson(event.toJson()).detail;
        expect(detail, contains('control_reason=$reason'));
        if (controlFailure == 'core_egress_timeout') {
          expect(context?['qa_probe_status'], 'failure');
          final stage = hostPlatform == HostPlatform.windows
              ? 'tls:failure:tls_timeout:1ms' : 'tls:failure:tls_timeout';
          expect(context?['qa_probe_stages'], contains(stage));
          expect(detail, contains(stage));
          expect(nativeCalls.where((method) => method == 'runtimeEngine.readSmartAccessLeases'), hasLength(1));
        }
        if (controlClientState != null) expect(detail, contains('control_client_state=$controlClientState'));
        expect(detail, isNot(contains('private')));
      }
      expect(jsonEncode(context), isNot(contains('private')));
      expect(context?['proof_current'], isNot(true));
      expect(connected, ConnectionPhase.connected,
        reason: 'failed QA control must retain the ordinary VPN health');
      return;
    }
    await manager.startFirstProviderQa(admission);
    final qaFailure = manager.status.phase == ConnectionPhase.connected
        ? null : (await manager.readFirstProviderQaContext())?['control_reason'];
    expect(manager.status.phase, ConnectionPhase.connected,
      reason: '${manager.headline} $qaFailure');
    if (refreshDuringStart) {
      await controlResumeCompleted.future.timeout(const Duration(seconds: 5));
      expect((await manager.readFirstProviderQaContext())?['control_delivery'], 'confirmed',
        reason: 'foreground observation must retain the QA owner during Start and its first control response');
      expect(controlPosts, 1);
    }
    expect(nativeCalls.where((method) => method == 'runtimeEngine.probeCandidate'),
      hasLength(youtubeFailover ? 2 : 1));
    expect(nativeCalls.where((method) => method == 'runtimeEngine.stageManagedProfile'), hasLength(1));
    expect(nativeCalls, isNot(contains('runtimeEngine.connect')));
    expect(nativeCalls.where((method) => method == 'runtimeEngine.connectWithCoreIdentity'), hasLength(1));
    expect(nativeCalls.where((method) => method == 'runtimeEngine.configureBoundSmartAccessRuntimeControl'), hasLength(1));
    if (hostPlatform == HostPlatform.android) {
      expect(issuedTimeWaits, hasLength(2));
      expect(issuedTimeWaits.every((delay) => delay > Duration.zero && delay <= const Duration(seconds: 1)), isTrue);
      expect(claimPosts, 1);
      expect(controlPosts, 1);
    }
    expect(claimRequest!.containsKey('candidate_ref'), isFalse);
    expect(claimRequest!['core_module_sha256'], coreHash);
    expect(experience.saved.routingPreferences.localDpiEnabled, isTrue,
      reason: 'QA must preserve the saved automatic local DPI choice');
    expect((staged!['_meta'] as Map?)?['local_dpi'], isNull,
      reason: 'QA compiles its scoped projection with local DPI disabled');
    final routeRules = ((staged!['route'] as Map)['rules'] as List).cast<Map>();
    final quicRejections = routeRules.where((rule) =>
        rule['action'] == 'reject' && rule['network'] == 'udp' &&
        (rule['port'] as List?)?.contains(443) == true).toList();
    if (providerId == 'pokrov-de2') {
      expect(quicRejections.map((rule) => (rule['domain'] as List).single), unorderedEquals(domainNames));
      for (final rejection in quicRejections) {
        final domain = (rejection['domain'] as List).single;
        final gateway = routeRules.firstWhere((rule) =>
            rule['outbound'] == 'pokrov-smart-access-$leaseId' &&
            (rule['domain'] as List?)?.singleOrNull == domain);
        expect(routeRules.indexOf(rejection), lessThan(routeRules.indexOf(gateway)));
      }
    } else {
      expect(quicRejections, isEmpty);
    }
    final providerDns = ((staged!['dns'] as Map)['servers'] as List).cast<Map>()
        .singleWhere((server) => server['tag'] == 'pokrov-smart-access-dns-$leaseId');
    if (resolverBootstrapIp == null) {
      expect(providerDns['domain_resolver'], {'server': comssDns ? 'pokrov-catalog-user-dns-direct' : 'dns-direct', 'strategy': 'ipv4_only'},
        reason: 'an IPv4 lease must not wait for AAAA when bootstrapping its DoH hostname');
    } else {
      expect(providerDns['type'], 'https');
      expect(providerDns['server'], resolverBootstrapIp);
      expect(providerDns['tls'], {'enabled': true, 'server_name': 'dns.example.test'});
      expect(providerDns['domain_resolver'], isNull);
    }
    if (comssDns) {
      final serverTags = ((staged!['dns'] as Map)['servers'] as List).cast<Map>().map((row) => row['tag']).toSet();
      expect(serverTags, contains('pokrov-catalog-user-dns-direct'));
      expect(serverTags, isNot(contains('dns-direct')));
    }
    expect((staged!['outbounds'] as List).cast<Map>()
        .singleWhere((outbound) => outbound['type'] == 'pokrov-smart-access')
        .containsKey('external_ech_outer_sni'), provider['kind'] == 'external',
      reason: 'owned first-provider QA retains its ECH guard');
    final route = staged!['route'] as Map;
    for (final domainName in domainNames) {
    final selected = webRoute(Uri.https(domainName, '/'));
    expect(selected.outbound, 'pokrov-smart-access-$leaseId');
    expect(selected.dnsServer['tag'], 'pokrov-smart-access-dns-$leaseId');
    final domainRules = routeRules.where((row) =>
        row['network'] != 'udp' && (row['domain'] as List?)?.contains(domainName) == true).toList();
    expect(domainRules[0]['pokrov_catalog_window']['lease_id'], leaseId);
    expect(domainRules[0]['network'], 'tcp');
    expect(domainRules[0]['port'], [443]);
    expect(domainRules[0]['ip_version'], 4);
    expect(domainRules[1]['outbound'], 'proxy', reason: 'closed QA member retains protected VPN fallback');
    final domainDnsRules = ((staged!['dns'] as Map)['rules'] as List).cast<Map>()
        .where((row) => (row['domain'] as List?)?.contains(domainName) == true).toList();
    expect(domainDnsRules[0]['query_type'], ['A', 'AAAA', 'HTTPS', 'SVCB'],
      reason: 'browser address and service-binding queries must reach the owned IPv4 resolver');
    expect(domainDnsRules[0]['strategy'], 'ipv4_only',
      reason: 'a leased IPv4 service must return AAAA NODATA instead of advertising an unusable IPv6 route');
    expect(domainDnsRules[0]['server'], 'pokrov-smart-access-dns-$leaseId');
    expect(domainDnsRules[0]['pokrov_catalog_window'], domainRules[0]['pokrov_catalog_window']);
    expect(domainDnsRules[0]['disable_cache'], isTrue);
    expect(domainDnsRules[0]['rewrite_ttl'], 0);
    expect(domainDnsRules.last['domain'], contains(domainName));
    expect(domainDnsRules.last['action'], 'reject',
      reason: 'the untimed exact-domain rejection survives catalog expiry');
    }
    expect(route['final'], 'direct', reason: 'other traffic retains Direct');
    final unknownRoute = webRoute(Uri.https('other.clients6.google.com', '/'));
    expect(unknownRoute.outbound, 'direct');
    expect(unknownRoute.dnsServer['detour'] ?? 'direct', 'direct',
      reason: 'the exact RPC scope cannot route sibling hosts through SmartDNS');
    for (final host in const ['app.pokrov.space', 'api.pokrov.space']) {
      expect(controlRouteAvailable(Uri.https(host, '/api/client/smart-access/first-provider-qa/control')), isTrue,
        reason: 'both owned API origins must deliver control when the Direct API path is blocked');
    }
    expect(controlRouteAvailable(Uri.https('unrelated.example.test', '/')), isFalse);
    await manager.readSnapshot();
    final context = await manager.readFirstProviderQaContext();
    expect(context!['service_id'], serviceId);
    expect(context['runtime_scope_sha256'], isA<String>().having((value) => value.length, 'length', 64));
    expect(context['request_id'], nativeBoundRequestId);
    expect(context['profile_digest'], phase['effectiveProfileDigest']);
    expect(context['native_stages'], 'PASS');
    expect(context['proof_current'], isTrue);
    expect(context['fallback_guard_closed'], isFalse);
    expect(context['feature_request'], 'NOT_VERIFIED');
    if (refreshDuringStart) {
      await manager.resume();
      final resumed = await manager.readFirstProviderQaContext();
      expect(resumed?['proof_current'], isTrue,
        reason: 'foreground observation must retain the same native QA Connect owner');
      expect(resumed?['request_id'], context['request_id']);
      expect(resumed?['profile_digest'], context['profile_digest']);
      expect(resumed?['generation'], context['generation']);
    }
    probeId = 2;
    expect((await manager.readFirstProviderQaContext())!['probe_id'], 1, reason: 'same live scope keeps the atomic first completion');
    guardClosed = true;
    final closedContext = await manager.readFirstProviderQaContext();
    expect(closedContext!['native_stages'], 'NOT_VERIFIED');
    expect(closedContext['proof_current'], isFalse);
    expect(closedContext['fallback_guard_closed'], isTrue);
    expect(closedContext['qa_probe_status'], 'failure');
    expect(closedContext['qa_probe_stages'], startsWith('resolver:pass'));
    final verifier = SmartAccessVerifier(providerKeysById: {}, leaseKeysById: {'qa-test': public}, audience: qaAudience);
    if (hostPlatform == HostPlatform.android) {
      final payload = permitEnvelope!['payload'] as Map;
      for (final checkedAt in [
        DateTime.parse(payload['issued_at'] as String).subtract(const Duration(milliseconds: 350)),
        DateTime.parse(payload['expires_at'] as String),
      ]) {
        await expectLater(verifier.verifyFirstProviderQa(permitEnvelope, request: claimRequest!,
          accountId: 'synthetic-qa-account', installId: installId!, catalog: catalog,
          platform: hostPlatform.name, now: checkedAt), throwsA(isA<RoutingCatalogFailure>().having(
            (error) => error.code, 'code', 'smart_access_qa_not_current')));
      }
    }
    if (serviceId == 'gemini' && hostPlatform == HostPlatform.windows) {
      final publicVerifier = SmartAccessVerifier(providerKeysById: {'qa-test': public},
          leaseKeysById: {'qa-test': public}, audience: qaAudience);
      final localProfileDigest = await smartAccessProfileSha256(localWindows.configPayload);
      Future<({VerifiedSmartAccessLease grant, VerifiedRoutingCatalog catalog})> publicLease(String kind,
          {bool approved = true, String match = 'exact'}) async {
        final publicDomains = [{'name': domainNames.first, 'match': match}];
        final publicCatalogEnvelope = await _qaSigned({
          ...(catalogEnvelope['payload'] as Map).cast<String, Object?>(),
          'services': [{...service, 'enabled': true, 'evidence_status': 'verified',
            'external_gateway_policy': approved ? 'approved' : 'forbidden',
            'provider_capability_refs': ['$serviceId-qa'],
            'route_intents': [{'mode': 'selective', 'action': 'approved_gateway'}],
            'domains': [for (final name in domainNames)
              {'name': name, 'match': match, 'shared': false, 'role': 'web', 'source_ids': ['qa-source']}]}],
        }, 'pokrov-routing-catalog-v1', key);
        final publicCatalog = await catalogVerifier.verify(publicCatalogEnvelope, now: now,
            minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
        final publicPolicyEnvelope = await _qaSigned({
          'schema_version': 'pokrov-smart-access-providers-v1', 'revision': 1,
          'security_revision': 1, 'audience': qaAudience, 'issued_at': start, 'expires_at': end,
          'permissions': [permission], 'providers': [{...provider, 'kind': kind}],
          'capabilities': [{...capability, 'enabled': true, 'verification': 'verified',
            'checks': {for (final name in (capability['checks'] as Map).keys.cast<String>()) name: 'PASS'},
            'domains': publicDomains}],
        }, 'pokrov-smart-access-providers-v1', key);
        final publicPolicy = await publicVerifier.verifyProvider(publicPolicyEnvelope, now: now,
            minimumRevision: 0, minimumSecurityRevision: 1, currentPayloadSha256: null);
        final originalGrant = ((permitEnvelope!['payload'] as Map)['grant_envelope'] as Map)['payload'] as Map;
        final publicGrant = await _qaSigned({...originalGrant.cast<String, Object?>(),
          'profile_sha256': localProfileDigest,
          'lease': {...(originalGrant['lease'] as Map).cast<String, Object?>(),
            'provider_policy_sha256': publicPolicy.payloadSha256,
            'catalog_sha256': publicCatalog.payloadSha256, 'domains': publicDomains},
        }, 'pokrov-smart-access-grant-v1', key);
        final grant = await publicVerifier.verifyLease(publicGrant, request: {...claimRequest!,
          'profile_sha256': localProfileDigest,
          'catalog_sha256': publicCatalog.payloadSha256, 'provider_policy_sha256': publicPolicy.payloadSha256,
          'capability_id': '$serviceId-qa', 'platform': hostPlatform.name, 'origin': 'current-origin',
          'family': 'ipv4', 'feature': 'web_request'}, accountId: 'synthetic-qa-account', installId: installId!,
          catalog: publicCatalog, providerPolicy: publicPolicy, now: DateTime.now().toUtc());
        return (grant: grant, catalog: publicCatalog);
      }
      final externalScope = await publicLease('external');
      final external = externalScope.grant;
      expect(external.lease['domains'], [{'name': 'gemini.google.com', 'match': 'exact'}],
        reason: 'ordinary provider leases retain their single-host capability in the expanded catalog');
      final owned = (await publicLease('owned')).grant;
      expect(smartAccessNativeOutbound(external)['external_ech_outer_sni'], isTrue);
      expect(smartAccessNativeOutbound(owned).containsKey('external_ech_outer_sni'), isFalse);
      expect(external.runtimeScopeSha256, owned.runtimeScopeSha256,
        reason: 'the existing server/client wire hash remains unchanged');
      expect(external.hasSameRuntimeScope(owned), isFalse,
        reason: 'foreground renewal cannot change the verified outer-SNI mode');
      expect(smartAccessNativeOutbound((await publicLease('external', match: 'suffix')).grant)
          .containsKey('external_ech_outer_sni'), isFalse);
      await expectLater(publicLease('external', approved: false),
        throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'smart_access_service_not_eligible')));
      final bound = await SmartAccessProfileLeases.bind(
          baseProfile: localWindows.configPayload, leases: [external]);
      final localPolicy = compileCatalogDomainPolicy(
          policy: RoutingCatalogPolicy.fromVerified(externalScope.catalog),
          mode: CatalogRoutingMode.selective, platform: 'windows',
          accessState: 'paid_unlimited', vpnAvailable: false,
          now: DateTime.now().toUtc(), selectedServiceIds: {serviceId},
          smartAccessProfile: bound);
      expect(localPolicy.rules.singleWhere((rule) => rule.domain.name == 'geminiweb-pa.clients6.google.com').action,
        CatalogRouteAction.block, reason: 'ordinary grants cannot inherit unleased catalog domains');
      Map localConfig(bool ipv6Available, {String? customDnsUrl}) => jsonDecode(applyPokrovRoutingPreferences(
          localWindows, const PokrovRoutingPreferences.defaults().copyWith(
            selectedCatalogServiceIds: {serviceId}, customDnsUrl: customDnsUrl,
            dnsPreset: customDnsUrl == null ? PokrovDnsPreset.automatic : PokrovDnsPreset.custom),
          hostPlatform: hostPlatform, catalogPolicy: localPolicy,
          catalogAccessState: 'paid_unlimited', physicalIpv6Available: ipv6Available,
          nativeCatalogWindowVersion: 1, nativeSmartAccessLeaseVersion: 1).configPayload) as Map;
      final withIpv6 = localConfig(true);
      final withoutIpv6 = localConfig(false);
      for (final url in ['https://dns.example/dns-query?profile=test',
                        'https://dns.example/dns-query#profile']) {
        final fallback = localConfig(true, customDnsUrl: url);
        expect(fallback['dns'], withIpv6['dns'],
          reason: 'unsupported custom DNS must retain the signed SmartDNS resolver scope');
        expect(fallback['route'], withIpv6['route']);
      }
      final scopedDns = (withIpv6['dns'] as Map)['rules'] as List;
      final physicalIpv4Dns = (withoutIpv6['dns'] as Map)['rules'] as List;
      expect(scopedDns.last, {'domain': [domainNames.first], 'action': 'reject'});
      expect(physicalIpv4Dns, [...scopedDns,
        {'query_type': ['AAAA'], 'action': 'route', 'server': 'dns-direct', 'strategy': 'ipv4_only'}],
        reason: 'only unmatched Direct AAAA receives NODATA when physical IPv6 is absent');
      expect(withoutIpv6['route'], withIpv6['route'],
        reason: 'physical IPv4 DNS adaptation cannot weaken the signed gateway or its rejection');
    }
    final invalidScopes = serviceId == 'gemini' ? <Map<String, Object?>>[
      {'domains': [{'name': 'gemini.google.com', 'match': 'exact'}]},
      {'domains': [for (var i = 0; i < 2; i++) {'name': 'gemini.google.com', 'match': 'exact'}]},
      {'domains': [for (final name in domainNames) {'name': name, 'match': 'suffix'}]},
      {'domains': [{'name': '*.google.com', 'match': 'exact'}, {'name': domainNames.last, 'match': 'exact'}]},
      {'domains': [for (final name in [...domainNames, 'generativelanguage.googleapis.com']) {'name': name, 'match': 'exact'}]},
      {'domains': [{'name': 'unrelated.example.test', 'match': 'exact'}, {'name': domainNames.last, 'match': 'exact'}]},
    ] : <Map<String, Object?>>[
      {'domains': [{'name': 'chatgpt.com', 'match': 'suffix'}]},
      {'service_id': 'gemini'},
    ];
    for (final changes in invalidScopes) {
      final rejected = jsonDecode(jsonEncode(permitEnvelope!['payload'])) as Map<String, dynamic>;
      ((rejected['qa_projection'] as Map)['capability'] as Map).addAll(changes);
      final signed = await _qaSigned(rejected, 'pokrov-smart-access-first-provider-qa-v1', key);
      await expectLater(verifier.verifyFirstProviderQa(signed, request: claimRequest!,
        accountId: 'synthetic-qa-account', installId: installId!, catalog: catalog, platform: hostPlatform.name, now: DateTime.now().toUtc()),
        throwsA(isA<RoutingCatalogFailure>().having((failure) => failure.code, 'code', 'smart_access_qa_projection_invalid')));
    }
    await expectLater(verifier.verifyFirstProviderQa(permitEnvelope, request: {...claimRequest!, 'core_module_sha256': await _qaDigest('other core')},
      accountId: 'synthetic-qa-account', installId: installId!, catalog: catalog, platform: hostPlatform.name, now: DateTime.now().toUtc()),
      throwsA(isA<RoutingCatalogFailure>()));
    await expectLater(verifier.verifyFirstProviderQa(permitEnvelope, request: claimRequest!,
      accountId: 'synthetic-qa-account', installId: installId!, catalog: catalog,
      platform: hostPlatform == HostPlatform.android ? 'windows' : 'android', now: DateTime.now().toUtc()),
      throwsA(isA<RoutingCatalogFailure>().having((error) => error.code, 'code', 'smart_access_qa_projection_invalid')));
    expect(manager.firstProviderQaAdmissionId, isNull, reason: 'one explicit attempt cannot be renewed');
    if (serviceId == 'chatgpt') {
      final oldRequest = nativeBoundRequestId!;
      final digest = context['profile_digest']! as String;
      expect(await (runtime as RuntimeConnectSettlement).cancelAndConfirmConnectStopped(oldRequest), isTrue);
      phase.addAll({'phase': 'configStaged', 'stagedProfileDigest': digest});
      await (runtime as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
        expectedCoreModuleSha256: coreHash, expectedProfileDigest: digest,
        expectedNetworkContextRef: networkRef,
        budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
          {'schema': 1, 'boot_ref': bootRef, 'elapsed_ms': 1000, 'quantum_ms': 1}, hostPlatform),
        budget: actionTimeout, onRequestCreated: (_) {});
      expect(nativeBoundRequestId, isNot(oldRequest));
      final postsBeforeResume = controlPosts;
      await manager.resume();
      expect(await manager.readFirstProviderQaContext(),
        {'control_delivery': 'confirmed', 'control_native_accepted': true},
        reason: 'the same digest under another native Connect cannot inherit the QA owner');
      expect(controlPosts, postsBeforeResume);
    } else {
      terminateQa = true;
      await manager.refresh();
      expect(nativeCalls.where((method) => method == 'runtimeEngine.revokeSmartAccessLease'), hasLength(1));
      expect(nativeCalls, isNot(contains('runtimeEngine.revokeRoutingCatalog')));
      expect(manager.status.phase, ConnectionPhase.connected, reason: 'QA termination closes the member, not ordinary VPN access');
    }
    await manager.disconnect();
    expect(await manager.readFirstProviderQaContext(),
      serviceId == 'chatgpt' ? {'control_delivery': 'confirmed', 'control_native_accepted': true}
        : {'control_delivery': 'terminated'},
      reason: 'disconnect retains only the closed control diagnostic, without live lease or proof bindings');

    // Recreate an unconfirmed native Connect with the UI's last staged snapshot.
    final failedProfile = await _qaDigest('failed-bound-profile');
    phase.addAll({'phase': 'configStaged', 'stagedProfileDigest': failedProfile});
    await manager.readSnapshot();
    failBoundConnect = true;
    stopConfirmed = false;
    await expectLater((runtime as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
      expectedCoreModuleSha256: coreHash, expectedProfileDigest: failedProfile,
      expectedNetworkContextRef: networkRef,
      budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
        {'schema': 1, 'boot_ref': bootRef, 'elapsed_ms': 1000, 'quantum_ms': 1}, hostPlatform),
      budget: const Duration(seconds: 18), onRequestCreated: (_) {}),
      throwsA(isA<RuntimeBoundConnectFailure>().having((error) => error.cleanupConfirmed, 'cleanup', isFalse)));
    expect(manager.snapshot?.phase, RuntimePhase.configStaged);
    expect(manager.busy, isFalse);
    expect((runtime as RuntimeConnectCancellation).activeConnectRequestId, isNotNull);
    final stopsBeforeRetry = nativeCalls.where((method) => method == 'runtimeEngine.cancelAndConfirmConnectStopped').length;
    stopConfirmed = true;
    await manager.disconnect();
    expect(nativeCalls.where((method) => method == 'runtimeEngine.cancelAndConfirmConnectStopped'),
      hasLength(stopsBeforeRetry + 1), reason: 'explicit Stop retries the retained owner even with a staged snapshot');
    expect((runtime as RuntimeConnectCancellation).activeConnectRequestId, isNull);
    expect(nativeCalls, isNot(contains('runtimeEngine.disconnect')), reason: 'bound Stop remains exact-owner settlement');

    // An ordinary failed replacement can retain its guard with a staged snapshot.
    await runtime.connect();
    expect((runtime as RuntimeConnectCancellation).activeConnectRequestId, isNotNull);
    phase.addAll({'phase': 'configStaged', 'coreEgressValidated': false, 'dnsReady': false,
      'effectiveProfileDigest': '', 'tunInterfacePresent': false, 'vpnRoutesPresent': false,
      'protectionRetained': true});
    await manager.readSnapshot();
    expect(manager.retainsProtection, isTrue);
    await manager.disconnect();
    expect(nativeCalls.where((method) => method == 'runtimeEngine.disconnect'), hasLength(1),
      reason: 'ordinary retained protection needs the ordinary native Stop');
    expect(manager.retainsProtection, isFalse);
    await manager.disconnect();
    expect(manager.status.phase, ConnectionPhase.disconnected, reason: 'repeated Stop remains settled for an ordinary owner');
    expect(nativeCalls.where((method) => method == 'runtimeEngine.disconnect'), hasLength(1));
    expect(nativeCalls.where((method) => method == 'runtimeEngine.cancelAndConfirmConnectStopped'),
      hasLength(stopsBeforeRetry + 1), reason: 'ordinary Stop must not use bound settlement');
  });
  }
  testWidgets('restored Windows Home remains painted while inactive and after returning', (tester) async {
    final firstLaunch = _RestoredFirstLaunch();
    final experience = _HomeExperience();
    final themeStore = _HomeThemeStore();
    final seasonalStore = _HomeSeasonalStore();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('space.pokrov/runtime_engine');
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    var samples = 0;
    Completer<void>? resumeRead;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.snapshot' && resumeRead != null) await resumeRead.future;
      expect(call.method, isNot(anyOf('runtimeEngine.stageManagedProfile', 'runtimeEngine.connect')));
      if (call.method == 'runtimeEngine.liveStats') {
        return {'available': true, 'counterOrigin': 1, 'uplinkTotalBytes': 80, 'downlinkTotalBytes': ++samples * 1024};
      }
      return {'phase': 'running', 'coreVersion': '1.2.10', 'stagedProfileDigest': 'a' * 64,
        'effectiveProfileDigest': 'a' * 64, 'profileIdentityOrigin': 'windows_service_stage_request_sha256',
        'supportsLiveConnect': true, 'canInitialize': false, 'canConnect': true, 'coreEgressValidated': true,
        'hostHealth': 'healthy', 'dnsState': 'healthy', 'uplinkState': 'healthy', 'dnsReady': true};
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      messenger.setMockMethodCallHandler(channel, null);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: _NoConnectBootstrapper(), firstLaunchStore: firstLaunch,
      clientExperienceStore: experience, themeModeStore: themeStore,
      seasonalThemeStore: seasonalStore, seasonClock: () => DateTime(2026, 12, 20),
    ));
    firstLaunch.completion.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    double homeOpacity() {
      final label = find.byKey(const ValueKey('connect-action'));
      expect(label, findsOneWidget);
      var opacity = 1.0;
      tester.element(label).visitAncestorElements((element) {
        final widget = element.widget;
        if (widget is Opacity) opacity *= widget.opacity;
        if (widget is FadeTransition) opacity *= widget.opacity.value;
        return true;
      });
      return opacity;
    }
    final initialOpacity = homeOpacity();
    final visibleSamples = samples;
    await tester.pump(const Duration(seconds: 1));
    expect(samples, greaterThan(visibleSamples), reason: 'a visible graph stays live while another window has focus');
    final beforeResume = samples;
    resumeRead = Completer<void>();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    resumeRead.complete();
    expect(samples, greaterThan(beforeResume), reason: 'a pending status read must not interrupt traffic polling');
    expect(find.text('Отключить'), findsWidgets);
    await tester.pump(const Duration(milliseconds: 1200));
    await tester.tap(find.text('Настройки'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    final offstageSamples = samples;
    await tester.pump(const Duration(seconds: 2));
    expect(samples, offstageSamples, reason: 'a hidden dashboard stops polling');
    await tester.tap(find.text('Защита'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1200));
    expect(homeOpacity(), greaterThan(0.9), reason: 'returning Home must stay painted');
    expect(initialOpacity, greaterThan(0.9), reason: 'an inactive first frame must not hide ready Home');
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(find.text('Просто'), findsNothing, reason: 'the simple/advanced switch is gone');
    for (final tab in ['nav-protection', 'nav-access', 'nav-help', 'nav-settings']) {
      expect(find.byKey(ValueKey(tab)), findsOneWidget);
    }
    await tester.tap(find.text('Приложение'));
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(tester.element(find.text('Тема')), alignment: 0.3);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Тема'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('profile-theme-dark')));
    await tester.pumpAndSettle();
    expect(themeStore.saved, ThemeMode.dark);
    expect(tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode, ThemeMode.dark);
    ui.PokrovSeason? season() => tester.widget<MaterialApp>(find.byType(MaterialApp)).darkTheme!.extension<ui.PokrovSeasonTheme>()!.season;
    expect(season(), ui.PokrovSeason.newYear, reason: 'the device date decides the holiday');
    await tester.tap(find.text('Тема'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('profile-seasonal-theme')));
    await tester.pumpAndSettle();
    expect(seasonalStore.saved, isFalse);
    expect(season(), isNull);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    tester.state<ScrollableState>(find.descendant(of: find.byType(ui.SettingsScreen), matching: find.byType(Scrollable)).first).position.jumpTo(0);
    await tester.pumpAndSettle();
    final profileTitle = find.descendant(of: find.byType(ui.SettingsScreen), matching: find.text('Настройки'));
    expect(Theme.of(tester.element(profileTitle)).brightness, Brightness.dark);
    expect((tester.widget(profileTitle) as Text).style!.color!.computeLuminance(), greaterThan(0.5));
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  test('safe Home crash signature retains its owned frame without private messages or paths', () {
    final signature = pokrovSafeCrashSignature(StateError('private-message'),
      StackTrace.fromString('#0 foreign (file:///private-location:8:9)\n'
        '#1 _HomeStageState.build (package:pokrov_app_shell/src/features/home/home_surface.dart:321:9)'));
    expect(signature, 'c101090000014100');
    expect(pokrovSafeCrashSignature(StateError('different-message'),
      StackTrace.fromString('#0 different (file:///another-location:99:9)\n'
        '#1 _HomeStageState.build (package:pokrov_app_shell/src/features/home/home_surface.dart:321:9)')),
      signature, reason: 'only the closed kind and owned source location classify this failure');
  });
  final defaultSecureStoragePlatform = FlutterSecureStoragePlatform.instance;
  setUp(() {
    // Widget binding's HTTP 400 stub must not intercept the local API fixtures.
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
  });
  tearDown(() {
    FlutterSecureStoragePlatform.instance = defaultSecureStoragePlatform;
  });

  for (final hostPlatform in const [HostPlatform.android, HostPlatform.windows]) {
  test('${hostPlatform.name} network context keeps the report run and does not retry through VPN egress', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-network-context-');
    addTearDown(() => directory.delete(recursive: true));
    await File('${directory.path}/app-first-session-${hostPlatform.name}.json').writeAsString(jsonEncode({
      'schema_version': 1, 'install_id': 'network-fixture-install', 'account_id': '42',
      'session_token_storage': 'secure', 'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    String sessionToken(int expires) => '${base64Url.encode(utf8.encode(jsonEncode({'exp': expires})))}.fixture-signature';
    await secrets.writeSessionToken(hostPlatform: hostPlatform,
      installId: 'network-fixture-install', sessionToken: sessionToken(1));
    var calls = 0;
    var status = 'skipped';
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'runtimeEngine.observeNetworkContext');
      final fields = call.arguments as Map;
      expect(fields['reportRunId'], matches(RegExp(r'^[0-9a-f-]{36}$')));
      calls++;
      return {'status': status, 'network_class': 'cellular'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'https://api.pokrov.space/',
      apiFallbackBaseUrls: const [], supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets, httpClientFactory: () => throw StateError('ordinary transport must not run'));
    await bootstrapper.refreshNetworkContext(hostPlatform: hostPlatform);
    expect(calls, 0, reason: 'an expired session waits for the normal session refresh');
    await secrets.writeSessionToken(hostPlatform: hostPlatform,
      installId: 'network-fixture-install', sessionToken: sessionToken(DateTime.now().millisecondsSinceEpoch ~/ 1000 + 900));
    await bootstrapper.refreshNetworkContext(hostPlatform: hostPlatform);
    expect(calls, 0, reason: 'a live session alone does not permit network observation');
    await bootstrapper.connectionDiagnostics.setEnabled(hostPlatform, true);
    await bootstrapper.refreshNetworkContext(hostPlatform: hostPlatform);
    expect(await File('${directory.path}/runtime-stats-outbox-${hostPlatform.name}.json').exists(), isFalse,
      reason: 'resource suppression is not a failed availability observation');
    status = 'unavailable';
    await bootstrapper.refreshNetworkContext(hostPlatform: hostPlatform);
    await bootstrapper.refreshNetworkContext(hostPlatform: hostPlatform);
    expect(calls, 2, reason: 'resume and connect share the hourly due check after an attempted request');
    final queued = jsonDecode(await File('${directory.path}/runtime-stats-outbox-${hostPlatform.name}.json').readAsString()) as Map;
    final body = (queued['records'] as List).single['body'] as Map;
    expect(body['network_observation'], {'source_network': 'unknown', 'outcome': 'unavailable', 'network_class': 'cellular'});
    expect(body['runtime_phase'], 'network_observed');
    expect(body.containsKey('connected'), isFalse);
    expect(body.containsKey('connectivity'), isFalse);
  });
  }

  test('runtime stats freezes reports offline and cleans only same-account accepted receipts after restart', () async {
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final directory = await Directory.systemTemp.createTemp('pokrov-runtime-stats-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    await File('${directory.path}/app-first-session-windows.json').writeAsString(jsonEncode({
      'schema_version': 1,
      'install_id': 'stats-fixture-install',
      'account_id': '42',
      'session_token_storage': 'secure',
      'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionToken(hostPlatform: HostPlatform.windows,
        installId: 'stats-fixture-install', sessionToken: 'stats-fixture-token');
    var sessionReadStarted = Completer<void>();
    var releaseSessionRead = Completer<void>();
    var gateNextSessionRead = false;
    var offline = false;
    var stallNextRequest = false;
    Completer<void>? stalledRequestStarted;
    var runtimeStatsStatus = HttpStatus.ok;
    const canonicalAccountId = '22222222-2222-4222-8222-222222222222';
    var statsToken = 'stats-fixture-token';
    var managedRequests = 0;
    var expireNextManagedRequest = false;
    final received = <Map<String, dynamic>>[];
    final receipts = <RuntimeStatsDeliveryReceipt>[];
    unawaited(() async {
      await for (final request in server) {
        if (request.uri.path == '/api/client/session/refresh' ||
            request.uri.path == '/api/client/route-policy' ||
            request.uri.path == '/api/client/profile/managed') {
          await utf8.decoder.bind(request).join();
          request.response.headers.contentType = ContentType.json;
          if (request.uri.path == '/api/client/session/refresh') {
            statsToken = 'renewed-stats-fixture-token';
            request.response.write(jsonEncode({'ok': true, 'session': {
              'account_id': '42', 'canonical_account_id': canonicalAccountId,
              'access_token': statsToken, 'refresh_token': 'renewed-stats-fixture-refresh',
            }}));
          } else if (request.uri.path == '/api/client/profile/managed') {
            managedRequests++;
            final expired = expireNextManagedRequest;
            expireNextManagedRequest = false;
            request.response.statusCode = expired ? HttpStatus.unauthorized : HttpStatus.ok;
            request.response.write(expired
                ? '{"detail":"expired"}' : jsonEncode(_readyManagedProfile('stats')));
          } else {
            request.response.write('{"ok":true}');
          }
          await request.response.close();
          continue;
        }
        expect(request.uri.path, '/api/client/runtime/stats');
        expect(request.headers.value(HttpHeaders.authorizationHeader), 'Bearer $statsToken');
        received.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
        if (stallNextRequest) {
          stallNextRequest = false;
          stalledRequestStarted?.complete();
          continue;
        }
        request.response.headers.contentType = ContentType.json;
        request.response.statusCode = received.length == 1 ? 503 : runtimeStatsStatus;
        request.response.write(received.length == 1 ? '{"detail":"unavailable"}' : '{"ok":true}');
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'https://api.pokrov.space/', apiFallbackBaseUrls: const [],
      supportDirectoryResolver: () async {
        if (gateNextSessionRead && !sessionReadStarted.isCompleted) {
          sessionReadStarted.complete();
          await releaseSessionRead.future;
        }
        return directory;
      },
      sessionSecretStore: secrets, httpClientFactory: () {
        if (offline) throw StateError('synthetic transport unavailable');
        return _QaLocalHttpClient(server.port);
      },
      maxRequestAttempts: 1, delayScheduler: (_) async {},
    );
    await bootstrapper.connectionDiagnostics.setEnabled(HostPlatform.windows, true);
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: RuntimePhase.initialized.name, connected: false,
        onDeliveryReceipt: (receipt) => receipts.add(receipt)), isFalse,
        reason: 'a cold unbound event cannot be assigned after its first await');
    expect(received, isEmpty);
    expect((receipts.last.enqueued, receipts.last.acknowledged, receipts.last.httpStatus),
        (null, null, null));
    expect(receipts.last.runtimePhase, RuntimePhase.initialized.name);
    gateNextSessionRead = true;
    const probeError = {'operation': 'read_headers', 'cause': 'closed', 'cancel_state': 'cancelled',
      'target': 'owned_reserve', 'request': 'egress_204', 'elapsed_ms': 100,
      'stage_started_ms': 800, 'duration_ms': 900,
      'primary_error': {'operation': 'read_headers', 'cause': 'timeout', 'cancel_state': 'deadline',
        'target': 'owned_api', 'request': 'egress_204', 'elapsed_ms': 300,
        'stage_started_ms': 200, 'duration_ms': 500}};
    const preparation = {'stage': 'http_body', 'elapsed_ms': 6001, 'http_status': 200};
    const awg = {'handshake_initiations': 4, 'handshake_errors': 0,
      'handshake_responses': 0, 'handshake_retries': 2, 'destination_dns': 'resolved'};
    final probe = <String, Object?>{
      'candidate_ref': 'de:awg31_lab', 'candidate_transport': 'awg31',
      'stage': 'probe', 'connected': false, 'failure_kind': 'timeout',
      'duration_ms': 900, 'unrecognized_content': 'must-not-be-delivered',
      'probe_error': {...probeError, 'awg': awg},
      'preparation': preparation,
    };
    const profileRequestId = '11111111-1111-4111-8111-111111111111';
    final report = bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, attemptNumber: 1, candidateProbes: [probe, {
          'candidate_ref': 'de:bitrix_hy2', 'candidate_transport': 'bitrix_hy2',
          'stage': 'probe', 'connected': false, 'duration_ms': 900,
          'failure_kind': 'timeout', 'probe_error': probeError,
        }],
        errorCode: 'CORE-009', failureKind: 'transport_catalog_selection_mismatch',
        failureOperation: 'managed_profile', failureHttpStatus: 200, failureRequestId: profileRequestId,
        onDeliveryReceipt: (receipt) => receipts.add(receipt));
    await sessionReadStarted.future;
    probe['duration_ms'] = 1234;
    releaseSessionRead.complete();
    expect(await report, isTrue);
    expect((receipts.last.enqueued, receipts.last.acknowledged, receipts.last.httpStatus),
        (true, true, 200));
    expect(receipts.last.attemptNumber, 1);
    expect((receipts.last.appVersion, receipts.last.buildNumber),
        (pokrovClientVersion, pokrovClientBuildNumber));
    final closedReceipt = jsonEncode(receipts.last.toJson());
    for (final privateField in ['stats-fixture-install', 'stats-fixture-token',
      'candidate_ref', 'candidate_probes', 'report_run_id', 'account_id']) {
      expect(closedReceipt, isNot(contains(privateField)));
    }
    expect(RuntimeStatsDeliveryReceipt(appVersion: pokrovClientVersion,
      buildNumber: pokrovClientBuildNumber, runtimePhase: 'failed', reportSequence: 1,
      attemptNumber: 1, enqueued: true, acknowledged: false,
      capturedAt: DateTime.now(), failureKind: 'raw_sensitive_exception').failureKind, isNull);
    expect(received, hasLength(2));
    expect(received[1], received[0], reason: 'delayed retry keeps the original report and dedupe identity');
    expect(received[0]['client_application'], 'pokrov');
    expect(received[0]['platform'], 'windows');
    expect(received[0]['app_version'], pokrovClientVersion);
    expect(received[0]['build_number'], pokrovClientBuildNumber);
    expect(receipts.last.reportRunId, received[0]['report_run_id']);
    expect(received[0]['error_code'], 'CORE-009');
    expect(received[0]['failure_kind'], 'transport_catalog_selection_mismatch');
    expect(received[0]['failure_operation'], 'managed_profile');
    expect(received[0]['failure_http_status'], 200);
    expect(received[0]['failure_request_id'], profileRequestId);
    expect(received[0]['candidate_probes'], [{
      'candidate_ref': 'de:awg31_lab', 'candidate_transport': 'awg31',
      'stage': 'probe', 'connected': false, 'duration_ms': 900, 'failure_kind': 'timeout',
      'awg': awg,
      'preparation': preparation,
    }, {
      'candidate_ref': 'de:bitrix_hy2', 'candidate_transport': 'bitrix_hy2',
      'stage': 'probe', 'connected': false, 'duration_ms': 900, 'failure_kind': 'timeout',
      'probe_error': probeError,
    }]);
    expect(jsonEncode(received), isNot(contains('must-not-be-delivered')));
    final outbox = File('${directory.path}/runtime-stats-outbox-windows.json');
    List<dynamic> pending() => (jsonDecode(outbox.readAsStringSync()) as Map)['records'] as List;
    expect(pending(), isEmpty);

    offline = true;
    const egressSnapshot = RuntimeSnapshot(hostPlatform: HostPlatform.windows, lane: RuntimeLane.windowsService,
      phase: RuntimePhase.running, artifactDirectory: null, coreBinaryPath: null, helperBinaryPath: null,
      stagedConfigPath: null, supportsLiveConnect: true, canInitialize: true, canConnect: true,
      message: 'fixture', lastFailureKind: 'core_egress_timeout',
      egressProbeObservation: (stage: 'tls', outcome: 'deadline', errorDomain: 'none', errorCode: 0,
        elapsedMs: 1438, target: 'owned_reserve', ownerRemainingMsAtEntry: 1425, dnsAAccepted: true, httpLocalIsTun: false));
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, attemptNumber: 2, candidateProbes: [probe],
        failureKind: 'core_egress_timeout', failureOperation: 'core_connect',
        egressProbeObservation: egressSnapshot.egressProbeObservation), isFalse);
    expect(pending(), hasLength(1));
    final frozenBody = Map<String, dynamic>.from(pending().single['body'] as Map);
    expect(frozenBody['failure_operation'], 'core_connect');
    expect((frozenBody['candidate_probes'] as List).single['awg'], awg);
    expect(frozenBody['egress_probe'], {'stage': 'tls', 'outcome': 'deadline', 'error_domain': 'none',
      'error_code': 0, 'elapsed_ms': 1438, 'target': 'owned_reserve',
      'owner_remaining_ms_at_entry': 1425, 'dns_a_accepted': true, 'http_local_is_tun': false});
    expect(utf8.encode(jsonEncode(pending().single)).length, lessThanOrEqualTo(8 * 1024));
    expect(jsonEncode(pending()), isNot(contains('stats-fixture-token')));
    AppFirstRuntimeBootstrapper restart({AppFirstStateFileWriter? stateFileWriter}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'https://api.pokrov.space/', apiFallbackBaseUrls: const [],
      supportDirectoryResolver: () async => directory, sessionSecretStore: secrets,
      httpClientFactory: () => _QaLocalHttpClient(server.port), maxRequestAttempts: 1,
      delayScheduler: (_) async {}, stateFileWriter: stateFileWriter,
    );
    runtimeStatsStatus = HttpStatus.accepted;
    final recovered = restart();
    expect(await recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false,
        onDeliveryReceipt: (receipt) => receipts.add(receipt)), isFalse,
        reason: 'ACK of an older bound report is not ACK of this unbound current event');
    expect((receipts.last.enqueued, receipts.last.acknowledged, receipts.last.httpStatus),
        (null, null, null), reason: 'the older POST supplies no current-key HTTP receipt');
    expect(received, hasLength(3));
    expect(received.last, frozenBody, reason: 'restart retains original IDs, time, version, build and probes');
    expect(pending(), hasLength(1), reason: 'HTTP 202 with ok: true is not a committed ACK');
    runtimeStatsStatus = HttpStatus.ok;
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(received, hasLength(4));
    expect(received.last, frozenBody, reason: 'HTTP 200 acknowledges the same retained report');
    expect(pending(), isEmpty);
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(received, hasLength(4), reason: 'the acknowledged record is never replayed');

    runtimeStatsStatus = HttpStatus.accepted;
    expect(await recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
      runtimePhase: RuntimePhase.configStaged.name, connected: false, attemptNumber: 2,
      onDeliveryReceipt: (receipt) => receipts.add(receipt)), isFalse);
    expect((receipts.last.enqueued, receipts.last.acknowledged, receipts.last.httpStatus),
        (true, false, 202), reason: 'HTTP 202 is observed but does not ACK the current key');
    expect(receipts.last.runtimePhase, RuntimePhase.configStaged.name.toLowerCase());
    runtimeStatsStatus = HttpStatus.ok;
    expect(await recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
      runtimePhase: 'failed', connected: false, attemptNumber: 2), isTrue);
    expect(pending(), isEmpty);

    for (var index = 0; index < 16; index++) {
      expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
          runtimePhase: 'failed', connected: false, durationMs: index), isFalse);
    }
    expect(pending(), hasLength(16));
    final beforeBatch = received.length;
    expect(await recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, durationMs: 999), isTrue);
    expect(received.length - beforeBatch, 16);
    expect(received[beforeBatch]['duration_ms'], 999, reason: 'the current terminal packet goes before the backlog');
    expect(pending(), hasLength(1));
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(pending(), isEmpty);

    stallNextRequest = true;
    stalledRequestStarted = Completer<void>();
    final deadlineWatch = Stopwatch()..start();
    final stalled = recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false);
    await stalledRequestStarted.future;
    expect(await recovered.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false,
        onDeliveryReceipt: (receipt) => receipts.add(receipt)), isFalse);
    expect(await stalled, isFalse);
    expect((receipts.last.enqueued, receipts.last.acknowledged,
        receipts.last.httpStatus, receipts.last.failureKind), (true, null, null, null),
        reason: 'a coalesced caller has no evidence of its own POST or acknowledgement');
    expect(deadlineWatch.elapsed, lessThan(recovered.smartConnectTelemetryDeadline * 2));
    expect(pending(), hasLength(2), reason: 'a delivery deadline is not an ACK');
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(pending(), isEmpty);
    sessionReadStarted = Completer<void>();
    releaseSessionRead = Completer<void>();
    final overlappingReport = bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, attemptNumber: 3, candidateProbes: [probe]);
    await sessionReadStarted.future;
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: null, errorCode: 'subscription_refresh_failed',
        failureOperation: 'subscription_refresh', failureHttpStatus: 503), isFalse);
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, attemptNumber: 3, candidateProbes: [probe]), isFalse);
    releaseSessionRead.complete();
    expect(await overlappingReport, isFalse);
    expect(pending(), hasLength(3));
    final subscriptionFailure = pending().map((item) => item['body'] as Map).singleWhere(
        (body) => body['error_code'] == 'subscription_refresh_failed');
    expect(subscriptionFailure['failure_operation'], 'subscription_refresh');
    expect(subscriptionFailure['failure_http_status'], 503);
    expect(subscriptionFailure.keys.where(const {
      'connected', 'connectivity', 'attempt_number', 'candidate_probes',
    }.contains), isEmpty);
    expect(pending().where((item) => (item['body'] as Map).containsKey('candidate_probes')),
        hasLength(1), reason: 'a subscription failure must preserve the earlier probe reservation');
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(pending(), isEmpty);
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'failed', connected: false, attemptNumber: 4, candidateProbes: [probe]), isFalse);
    final beforeRefresh = jsonDecode(outbox.readAsStringSync()) as Map<String, dynamic>;
    final legacyRecord = (beforeRefresh['records'] as List).single as Map<String, dynamic>;
    final foreignRecord = <String, dynamic>{
      ...legacyRecord, 'account_id': '99',
      'body': {...legacyRecord['body'] as Map, 'report_sequence': 1000},
    };
    (beforeRefresh['records'] as List).add(foreignRecord);
    await outbox.writeAsString(jsonEncode(beforeRefresh));
    await secrets.writeSessionPair(hostPlatform: HostPlatform.windows,
        installId: 'stats-fixture-install', pair: AppFirstSessionCredentials(
          accessToken: statsToken, refreshToken: 'stats-fixture-refresh'));
    final beforeFailedRebind = await outbox.readAsString();
    var rebindWriteFailed = false;
    expireNextManagedRequest = true;
    await restart(stateFileWriter: (file, contents) async {
      if (file.uri == outbox.uri) {
        rebindWriteFailed = true;
        throw const FileSystemException('synthetic outbox write failure');
      }
      await file.writeAsString(contents);
    }).resolveManagedProfile(hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel);
    expect(rebindWriteFailed, isTrue);
    expect(await outbox.readAsString(), beforeFailedRebind,
        reason: 'failed telemetry rebind preserves pending data while session refresh succeeds');
    expect((jsonDecode(await File('${directory.path}/app-first-session-windows.json')
        .readAsString()) as Map)['account_id'], canonicalAccountId);
    expireNextManagedRequest = true;
    await restart().resolveManagedProfile(hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel);
    expect(managedRequests, 4, reason: 'the next ordinary refresh retries the proven account rebind');
    expect(pending().first['account_id'], canonicalAccountId);
    expect(pending().first['body'], legacyRecord['body'], reason: 'canonical binding keeps the original event identity');
    expect(pending().last, foreignRecord);
    final beforeCanonicalDelivery = received.length;
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(received, hasLength(beforeCanonicalDelivery + 1));
    expect(received.last, legacyRecord['body']);
    expect(pending(), [foreignRecord], reason: 'a proven account alias never rebinds another account on the same install');
    final deliveredBeforeAccountChange = received.length;

    // A fresh account must not receive the previous account's queued event.
    final held = jsonDecode(outbox.readAsStringSync()) as Map<String, dynamic>;
    final stateFile = File('${directory.path}/app-first-session-windows.json');
    final nextState = jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    nextState['account_id'] = 'changed-fixture-account';
    await stateFile.writeAsString(jsonEncode(nextState));
    await secrets.writeSessionToken(hostPlatform: HostPlatform.windows,
        installId: 'stats-fixture-install', sessionToken: 'changed-fixture-token');
    expect(await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false), isFalse);
    expect(jsonDecode(await outbox.readAsString()), held);
    expect(received, hasLength(deliveredBeforeAccountChange));
    (held['records'] as List).single['body']['occurred_at'] = DateTime.now().toUtc()
        .subtract(const Duration(days: 7, seconds: 1)).toIso8601String();
    await outbox.writeAsString(jsonEncode(held));
    await restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false);
    expect(pending(), isEmpty, reason: 'TTL cleanup does not pretend a server ACK');
    expect(received, hasLength(deliveredBeforeAccountChange));
    await outbox.writeAsBytes(List.filled(4 * 1024 * 1024 + 1, 32));
    await expectLater(restart().reportRuntimeStats(hostPlatform: HostPlatform.windows,
        runtimePhase: 'app_opened', connected: false), throwsFormatException);
    expect(received, hasLength(deliveredBeforeAccountChange), reason: 'an oversized pending file is never transmitted');
  });

  test('country Auto caches XHTTP beside REALITY and restores its exact material offline', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-transport-reserve-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    const realityRef = 'de:legacy_reality_fallback';
    const xhttpRef = 'de:xhttp_stream_one';
    const otherNodeRef = 'de2:legacy_reality_fallback';
    const awgRef = 'de:awg31_lab';
    const boostRef = 'xb:legacy_reality_fallback';
    var boostRevision = 'transport-reserve';
    var awgAcknowledged = false;
    final autoProbes = <String?>[];
    var firstPulls = 0;
    const pendingCount = 19;
    var pendingPulls = 0;
    var failReserve = false;
    var repeatSingle = false;
    Map<String, dynamic>? trialRequest;
    final queries = <Map<String, String>>[];
    Map<String, Object?> config(bool xhttp) => {
      'outbounds': [
        {'type': 'selector', 'tag': 'proxy', 'outbounds': ['fixture-node'], 'default': 'fixture-node'},
        {'type': 'vless', 'tag': 'fixture-node', 'server': 'fixture.invalid', 'server_port': 443,
          'uuid': '11111111-1111-4111-8111-111111111111',
          'tls': {'enabled': true, 'server_name': 'fixture.invalid'},
          if (xhttp) 'transport': {'type': 'xhttp', 'mode': 'stream-one', 'path': '/fixture'}},
      ],
      'route': {'final': 'proxy'},
    };
    Map<String, Object?> candidate(bool xhttp) => {
      'candidate_ref': xhttp ? xhttpRef : realityRef,
      'profile_ref': xhttp ? 'xhttp_stream_one' : 'legacy_reality_fallback',
      'node_code': 'de', 'country_code': 'DE', 'protocol': 'vless',
      'transport': xhttp ? 'xhttp' : 'tcp', 'protection': xhttp ? 'tls' : 'reality',
      'priority': xhttp ? 1 : 0, 'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
        'platforms': ['windows', 'android'], 'required_features': [
          'singbox_vless_v1', xhttp ? 'singbox_xhttp_v1' : 'singbox_reality_v1']},
    };
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          trialRequest = jsonDecode(body) as Map<String, dynamic>;
          request.response.write(jsonEncode({
            'session': {'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          queries.add(request.uri.queryParameters);
          autoProbes.add(request.headers.value('X-POKROV-Auto-Probe'));
          final initial = request.headers.value('X-POKROV-First-Connect') == '1';
          if (initial && pendingPulls > 0) {
            if (pendingPulls-- == pendingCount) {
              request.response.write(jsonEncode({
                'provisioning': {'first_connect': {'ready_exits': 0, 'ready_bridges': 0, 'server_ms': 2100}},
                'transport_catalog': {'candidates': [{'candidate_ref': 'warp:warp_free:warp_direct'}]},
              }));
              await request.response.close();
              continue;
            }
            request.response.statusCode = HttpStatus.accepted;
            request.response.write('{"status":"access_preparing","retry_after_seconds":2}');
            await request.response.close();
            continue;
          }
          if (initial) firstPulls++;
          final hasSecond = !initial || (!repeatSingle && firstPulls > 1);
          if (initial && hasSecond && failReserve) {
            request.response.statusCode = 503;
            request.response.write('{}');
            await request.response.close();
            continue;
          }
          final exact = request.uri.queryParameters['selected_candidate_ref'] == realityRef;
          request.response.write(jsonEncode({
            'profile_revision': 'transport-reserve', 'config_format': 'singbox-json',
            'transport_profile': 'legacy_reality_fallback', 'transport_kind': 'reality',
            'config_payload': config(false),
            if (request.uri.queryParameters['runtime_features']!.contains('pokrov_youtube_boost_v1'))
              'youtube_boost_material': {
                'candidate_ref': boostRef, 'transport_kind': 'reality', 'config_format': 'singbox-json',
                'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
                  'revision': boostRevision, 'selected_candidate_ref': boostRef,
                  'candidates': [{...candidate(false), 'candidate_ref': boostRef, 'node_code': 'xb'}]},
                'config_payload': {
                  'route': {'final': 'service'},
                  'outbounds': [
                    {'type': 'selector', 'tag': 'service', 'outbounds': ['test-xb'], 'default': 'test-xb'},
                    {'type': 'vless', 'tag': 'test-xb', 'server': '192.0.2.90', 'server_port': 443,
                      'uuid': '22222222-2222-4222-8222-222222222222',
                      'tls': {'enabled': true, 'server_name': 'test-xb.invalid', 'utls': {'enabled': true},
                        'reality': {'enabled': true, 'public_key': 'a' * 43, 'short_id': 'aa'}}},
                  ],
                },
              },
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'transport-reserve', 'selected_candidate_ref': realityRef,
              'candidates': [candidate(false), candidate(true),
                if (hasSecond) {...candidate(false), 'candidate_ref': otherNodeRef, 'node_code': 'de2', 'priority': 2},
                if (awgAcknowledged) {
                  ...candidate(false), 'candidate_ref': awgRef, 'profile_ref': 'awg31_lab',
                  'protocol': 'awg', 'transport': 'udp', 'protection': 'awg31', 'priority': 3,
                  'parameters': {'network': 'udp', 'flow': ''},
                  'requirements': {...candidate(false)['requirements'] as Map,
                    'required_features': ['pokrov_awg31_endpoint_v1']},
                }]},
            if (!exact || request.uri.queryParameters['candidate_material_limit'] != '1')
              'candidate_materials': [for (final xhttp in [false, true]) {
              'candidate_ref': xhttp ? xhttpRef : realityRef,
              'transport_kind': xhttp ? 'xhttp' : 'reality',
              'config_format': 'singbox-json', 'config_payload': config(xhttp),
            }, if (hasSecond) {
              'candidate_ref': otherNodeRef, 'transport_kind': 'reality',
              'config_format': 'singbox-json', 'config_payload': config(false),
            }, if (awgAcknowledged) {
              'candidate_ref': awgRef, 'transport_kind': 'awg31',
              'config_format': 'singbox-json', 'config_payload': _fixtureAwgProfile(),
            }],
            'provisioning': {'status': 'ready', 'sync_ok': true,
              if (initial) 'first_connect': {
                'ready_exits': hasSecond ? 2 : 1, 'ready_bridges': 0, 'rights_ms': 702,
                'reserve_remaining_ms': hasSecond ? 0 : 4000, if (hasSecond) 'reserve_ready_ms': 390,
              }},
            'access': {'access_state': 'paid_unlimited',
              'expiry_at': DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String()},
          }));
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    AppFirstRuntimeBootstrapper create({bool offline = false, Future<void> Function(Duration)? delay}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}', supportDirectoryResolver: () async => directory,
      delayScheduler: delay, maxRequestAttempts: 1,
      httpClientFactory: offline ? () => throw StateError('offline restore used HTTP') : null);
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel, preferredCountryCode: 'DE');
    final features = RuntimeTransportFeature.values.toSet()
      ..removeAll({RuntimeTransportFeature.slipstreamVless, RuntimeTransportFeature.mtsVless, RuntimeTransportFeature.vkVless});
    final online = create();
    final selected = await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, preferredCountryCode: inputs.preferredCountryCode,
      runtimeFeatures: features, selectCandidate: false);
    expect(trialRequest?['prepare_awg31'], true);
    expect(trialRequest?['prepare_device_vless'], true);
    expect(trialRequest?['prepare_hy2'], true);
    expect(queries.single['selected_country_code'], 'DE');
    expect(int.parse(queries.single['candidate_material_limit']!), inInclusiveRange(2, 10));
    expect(selected.materialCandidate?.candidateRef, realityRef);
    expect(queries.single['runtime_features'], contains('pokrov_youtube_boost_v1'));
    expect(selected.candidateMaterials, isNot(contains(boostRef)));
    final playerProfile = jsonDecode(applyPokrovYouTubeFailover(selected).configPayload);
    expect((playerProfile['outbounds'] as List).singleWhere((row) => row['type'] == 'pokrov-youtube')['outbounds'],
        ['pokrov-youtube-boost', 'fixture-node']);
    final manual = await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      preferredCountryCode: 'DE', preferredCandidateRef: realityRef, selectedCandidateRef: realityRef,
      runtimeFeatures: features, selectCandidate: false, cacheResult: false);
    expect(manual.materialCandidate?.candidateRef, realityRef);
    expect(manual.candidateMaterials.keys, contains(xhttpRef));
    await online.markManagedProfileProven(inputs, selected.cacheEntryId);
    final restarted = create(offline: true);
    final reserve = await restarted.loadCachedManagedProfile(inputs,
      selectedCandidateRef: xhttpRef, runtimeFeatures: features);
    expect(reserve, isNotNull, reason: 'XHTTP is a distinct admitted transport despite sharing VLESS with REALITY');
    expect(reserve?.materialCandidate?.candidateRef, xhttpRef);
    expect(reserve?.materialCandidate?.countryCode, 'DE');
    expect(reserve?.youtubeBoostOutbounds.single['server'], '192.0.2.90');
    expect(reserve?.configPayload, selected.candidateMaterials[xhttpRef]?.configPayload);
    expect((await restarted.loadCachedManagedProfile(inputs, preferProven: true,
      runtimeFeatures: features))?.materialCandidate?.candidateRef, realityRef);
    final exact = await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, preferredCountryCode: inputs.preferredCountryCode,
      runtimeFeatures: features, selectCandidate: false, cacheResult: false,
      selectedCandidateRef: realityRef);
    expect(queries.last['candidate_material_limit'], '1');
    expect(queries.last['selected_candidate_ref'], realityRef);
    expect(exact.materialCandidate?.candidateRef, realityRef);
    expect(exact.candidateMaterials, isEmpty);
    expect(exact.youtubeBoostOutbounds.single['server'], '192.0.2.90');
    boostRevision = 'stale-revision';
    final staleBoost = await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, preferredCountryCode: inputs.preferredCountryCode,
      runtimeFeatures: features, selectCandidate: false, cacheResult: false,
      selectedCandidateRef: realityRef);
    expect(staleBoost.youtubeBoostOutbounds, isEmpty);
    expect(staleBoost.materialCandidate?.candidateRef, realityRef);
    boostRevision = 'transport-reserve';
    expect(await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: awgRef,
      runtimeFeatures: features), isNull);
    awgAcknowledged = true;
    queries.clear();
    await online.refreshCachedManagedProfile(inputs, runtimeFeatures: features,
      selectedCandidateRef: realityRef, alternativesOnly: true);
    expect((await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: awgRef,
      runtimeFeatures: features))?.materialCandidate?.candidateRef, awgRef,
      reason: 'post-connect refresh must retain the newly acknowledged UDP reserve');
    expect(queries.single['selected_candidate_ref'], realityRef);

    awgAcknowledged = false;
    const androidInputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.android,
      routeMode: RouteMode.fullTunnel, preferredCountryCode: 'DE');
    final android = await online.resolveManagedProfile(hostPlatform: androidInputs.hostPlatform,
      routeMode: androidInputs.routeMode, preferredCountryCode: androidInputs.preferredCountryCode,
      runtimeFeatures: features, selectCandidate: false);
    final androidReserve = await restarted.loadCachedManagedProfile(androidInputs,
      selectedCandidateRef: xhttpRef, runtimeFeatures: features);
    expect(androidReserve?.configPayload, android.candidateMaterials[xhttpRef]!.configPayload);
    expect(autoProbes, everyElement(isNull));
    await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      runtimeFeatures: features, selectCandidate: false, cacheResult: false, autoProbe: true);
    expect(autoProbes.last, '1');
    expect(firstPulls, 0);
    late Map<String, int> timing;
    Future<ManagedProfilePayload> initialProfile() => online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode, runtimeFeatures: features,
      selectCandidate: false, cacheResult: false, onFirstConnect: (value) => timing = value);
    final pair = await initialProfile();
    expect(firstPulls, 2);
    expect(pair.candidateMaterials, contains(otherNodeRef));
    expect(timing['rights_ms'], 702);
    expect(timing['reserve_ready_ms'], 390);
    expect(timing['reserve_wait_ms'], inInclusiveRange(450, 3999));
    firstPulls = 0;
    failReserve = true;
    final single = await initialProfile();
    expect(firstPulls, 2);
    expect(single.candidateMaterials, isNot(contains(otherNodeRef)));
    expect(timing['ready_exits'], 1);
    expect(timing['reserve_ready_ms'], isNull);

    // A second API returning the original budget cannot renew the deadline.
    failReserve = false;
    repeatSingle = true;
    final retained = await initialProfile().timeout(const Duration(seconds: 6));
    expect(retained.candidateMaterials, isNot(contains(otherNodeRef)));
    expect(timing['reserve_wait_ms'], inInclusiveRange(3800, 4200));
    repeatSingle = false;

    // Repeated pending responses keep one activation alive past the old 16-pull cap.
    pendingPulls = pendingCount;
    final waits = <bool>[];
    final delays = <Duration>[];
    final retrying = create(delay: (duration) async => delays.add(duration));
    final ready = await retrying.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, runtimeFeatures: features, timeout: const Duration(seconds: 40),
      selectCandidate: false, cacheResult: false, onFirstConnect: (value) => timing = value,
      waitForVpnNode: true, onAccessWaiting: waits.add);
    expect(delays.first, const Duration(milliseconds: 250));
    expect(delays.skip(1), everyElement(const Duration(seconds: 2)));
    expect(waits.where((waiting) => waiting), hasLength(pendingCount));
    expect(waits.last, isFalse);
    expect(ready.candidateMaterials, contains(otherNodeRef));

    const pinnedInputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel, preferredCandidateRef: realityRef);
    await online.resolveManagedProfile(hostPlatform: pinnedInputs.hostPlatform, routeMode: pinnedInputs.routeMode,
        preferredCandidateRef: realityRef, selectedCandidateRef: realityRef, selectCandidate: false,
        runtimeFeatures: {...features}..remove(RuntimeTransportFeature.youtubeFailover));
    const temporary = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel, preferredCountryCode: 'DE', temporary: true);
    final alternate = await online.resolveManagedProfile(hostPlatform: temporary.hostPlatform,
        routeMode: temporary.routeMode, preferredCountryCode: 'DE', runtimeFeatures: features,
        selectCandidate: false, cacheResult: false);
    await online.cacheResolvedManagedProfile(temporary, alternate);
    expect(await restarted.loadCachedManagedProfile(temporary, runtimeFeatures: features), isNotNull);
    expect(await restarted.loadCachedManagedProfile(inputs, runtimeFeatures: features), isNull,
        reason: 'a temporary choice must not become the next default');
    final backups = await create(offline: true).loadCachedManagedCandidateProfiles(pinnedInputs,
        candidateRefs: {otherNodeRef, xhttpRef}, runtimeFeatures: features);
    expect(backups.keys, [otherNodeRef], reason: 'restore the other German exit but keep the pinned protocol');
    await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
        preferredNodeCode: 'de', selectCandidate: false, cacheResult: false, runtimeFeatures: features);
    expect(queries.last['selected_ingress'], 'direct');
  });

  test('Manually enabled Premium DNSTT retains its VLESS boundary online and in the protected cache', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-dnstt-reserve-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    const ordinaryRef = 'ch:legacy_reality_fallback';
    const reserveRef = 'ch:dnstt_vless';
    var accessState = 'trial_premium';
    String? expiry = DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String();
    var bypassCarrier = false;
    Map<String, Object?> config(bool reserve) => {
      'outbounds': [
        {'type': 'vless', 'tag': 'proxy', 'server': reserve ? '127.0.0.1' : 'fixture.invalid',
          'server_port': reserve ? 12543 : 443, 'uuid': '11111111-1111-4111-8111-111111111111',
          if (reserve) ...{'network': 'tcp', 'flow': '', 'detour': 'dns-tunnel'}
          else 'tls': {'enabled': true, 'server_name': 'fixture.invalid'}},
        if (reserve) {'type': 'dnstt', 'tag': 'dns-tunnel', 'domain': 't.fixture.invalid',
          'publicKey': 'a' * 64, 'resolvers': ['192.0.2.53:53'], 'network': 'tcp', 'tunnel_per_resolver': 1},
      ],
      'route': {'final': reserve && bypassCarrier ? 'dns-tunnel' : 'proxy'},
    };
    Map<String, Object?> candidate(bool reserve) => {
      'candidate_ref': reserve ? reserveRef : ordinaryRef,
      'profile_ref': reserve ? 'dnstt_vless' : 'legacy_reality_fallback',
      'node_code': 'ch', 'country_code': 'CH', 'protocol': 'vless',
      'transport': reserve ? 'dnstt' : 'tcp', 'protection': reserve ? 'noise' : 'reality',
      'priority': reserve ? 100 : 0, 'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.5.0', 'minimum_core_release': null,
        'platforms': ['windows', 'android'], 'required_features': [
          'singbox_vless_v1', reserve ? 'dnstt_vless_v1' : 'singbox_reality_v1']},
    };
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          final manual = request.uri.queryParameters['whitelist_profile'] == 'dnstt_vless';
          request.response.write(jsonEncode({
            'profile_revision': 'dnstt-reserve', 'config_format': 'singbox-json',
            'transport_profile': manual ? 'dnstt_vless' : 'legacy_reality_fallback',
            'transport_kind': manual ? 'dnstt' : 'reality',
            'config_payload': config(manual),
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'dnstt-reserve', 'selected_candidate_ref': manual ? reserveRef : ordinaryRef,
              'candidates': [candidate(false), candidate(true)]},
            'candidate_materials': [for (final reserve in [manual]) {
              'candidate_ref': reserve ? reserveRef : ordinaryRef,
              'transport_kind': reserve ? 'dnstt' : 'reality',
              'config_format': 'singbox-json', 'config_payload': config(reserve),
            }],
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': accessState, 'expiry_at': expiry},
          }));
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    AppFirstRuntimeBootstrapper create({bool offline = false}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}', supportDirectoryResolver: () async => directory,
      maxRequestAttempts: 1,
      httpClientFactory: offline ? () => throw StateError('offline restore used HTTP') : null);
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel, preferredCountryCode: 'CH', preferredCandidateRef: 'auto:dnstt_vless');
    final features = RuntimeTransportFeature.values.toSet();
    final online = create();
    Future<ManagedProfilePayload> resolve({HostPlatform platform = HostPlatform.windows}) =>
        online.resolveManagedProfile(hostPlatform: platform, routeMode: inputs.routeMode,
          preferredCountryCode: 'CH', preferredCandidateRef: inputs.preferredCandidateRef,
          runtimeFeatures: features, selectCandidate: false);
    final selected = await resolve();
    final reserve = selected;
    expect(selected.candidateMaterials.keys, [reserveRef]);
    expect(reserve.source?.protocol, 'vless');
    expect(reserve.materialCandidate?.transport, 'dnstt');
    final decoded = jsonDecode(reserve.configPayload) as Map;
    final outbounds = (decoded['outbounds'] as List).cast<Map>();
    expect(outbounds.singleWhere((row) => row['type'] == 'vless')['detour'], 'dns-tunnel');
    expect(outbounds.singleWhere((row) => row['type'] == 'dnstt'),
      (config(true)['outbounds'] as List).last);
    expect(outbounds.where((row) => row['outbounds'] is List)
      .expand((row) => row['outbounds'] as List), isNot(contains('dns-tunnel')));
    final restarted = create(offline: true);
    expect((await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features))?.configPayload, reserve.configPayload);
    expect(await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features.difference({RuntimeTransportFeature.dnsttVless})), isNull);
    const storage = FlutterSecureStorage();
    const cacheKey = 'pokrov-managed-profile-windows-v1';
    final stored = jsonDecode((await storage.read(key: cacheKey))!) as Map<String, dynamic>;
    final cachedMaterial = stored['whitelist_profiles']['dnstt_vless']['downloaded']['payload'] as Map;
    final altered = jsonDecode(cachedMaterial['config_payload'] as String) as Map;
    (altered['outbounds'] as List).cast<Map>().singleWhere((row) => row['type'] == 'vless').remove('detour');
    cachedMaterial['config_payload'] = jsonEncode(altered);
    await storage.write(key: cacheKey, value: jsonEncode(stored));
    expect(await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features), isNull, reason: 'cached plaintext VLESS cannot bypass the Noise carrier');
    accessState = 'paid_unlimited';
    expiry = null; // Existing manual/admin lifetime Premium.
    final android = await resolve(platform: HostPlatform.android);
    expect(android.materialCandidate?.transport, 'dnstt');
    accessState = 'free_monthly';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    accessState = 'bonus_premium';
    expiry = '2000-01-01T00:00:00Z';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    expiry = null;
    bypassCarrier = true;
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
  });

  test('Premium Slipstream keeps its certificate-pinned VLESS graph online and offline', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-slipstream-reserve-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    const ordinaryRef = 'ch:legacy_reality_fallback';
    const reserveRef = 'ch:slipstream_vless';
    final queries = <Map<String, String>>[];
    final certificate = await File('test/fixtures/slipstream-leaf.pem').readAsString();
    final carrier = <String, Object?>{'type': 'slipstream', 'tag': 'dns-tunnel',
      'domain': 's.t.fixture.invalid', 'resolvers': ['8.8.8.8:53'],
      'certificate': certificate, 'network': 'tcp'};
    var responseBytes = 0;
    var accessState = 'trial_premium';
    var bypassCarrier = false;
    Map<String, Object?> config(bool reserve) => {
      'outbounds': [
        {'type': 'vless', 'tag': 'proxy', 'server': reserve ? '127.0.0.1' : 'fixture.invalid',
          'server_port': reserve ? 12543 : 443, 'uuid': '11111111-1111-4111-8111-111111111111',
          if (reserve) ...{'network': 'tcp', 'flow': '', 'detour': 'dns-tunnel'}
          else 'tls': {'enabled': true, 'server_name': 'fixture.invalid'}},
        if (reserve) carrier,
      ],
      'dns': {'servers': [{'tag': 'dns-remote', 'address': 'tcp://8.8.8.8', 'detour': 'proxy'}]},
      'route': {'final': reserve && bypassCarrier ? 'dns-tunnel' : 'proxy'},
    };
    Map<String, Object?> candidate(bool reserve) => {
      'candidate_ref': reserve ? reserveRef : ordinaryRef,
      'profile_ref': reserve ? 'slipstream_vless' : 'legacy_reality_fallback',
      'node_code': 'ch', 'country_code': 'CH', 'protocol': 'vless',
      'transport': reserve ? 'slipstream' : 'tcp', 'protection': reserve ? 'tls' : 'reality',
      'priority': reserve ? 101 : 0, 'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.5.0', 'minimum_core_release': null,
        'platforms': ['windows', 'android'], 'required_features': [
          'singbox_vless_v1', reserve ? 'slipstream_vless_v1' : 'singbox_reality_v1']},
    };
    Map<String, Object?> extraCandidate(String profile, {required String protocol,
        required String transport, required String protection, required List<String> features}) => {
      ...candidate(false), 'candidate_ref': 'ch:$profile', 'profile_ref': profile,
      'protocol': protocol, 'transport': transport, 'protection': protection, 'priority': 50,
      'parameters': {'network': transport == 'udp' ? 'udp' : 'tcp', 'flow': ''},
      'requirements': {...candidate(false)['requirements'] as Map, 'required_features': features},
    };
    final extraCandidates = [
      {...candidate(false), 'candidate_ref': 'ch2:legacy_reality_fallback', 'node_code': 'ch2'},
      extraCandidate('awg31_lab', protocol: 'awg', transport: 'udp', protection: 'awg31',
        features: ['pokrov_awg31_endpoint_v1']),
      extraCandidate('hy2_lab', protocol: 'hysteria2', transport: 'udp', protection: 'tls',
        features: ['singbox_hysteria2_v1']),
      extraCandidate('dnstt_vless', protocol: 'vless', transport: 'dnstt', protection: 'noise',
        features: ['singbox_vless_v1', 'dnstt_vless_v1']),
      extraCandidate('naive_h2', protocol: 'naive', transport: 'h2', protection: 'tls',
        features: ['singbox_naive_h2_v1', 'singbox_tls_v1']),
    ];
    final extraMaterials = <String, (String, Map<String, Object?>)>{
      'ch2:legacy_reality_fallback': ('reality', config(false)),
      'ch:awg31_lab': ('awg31', _fixtureAwgProfile()),
      'ch:hy2_lab': ('hysteria2', {'outbounds': [{'type': 'hysteria2', 'tag': 'proxy',
        'server': 'hy2.fixture.invalid', 'server_port': 443, 'password': 'synthetic',
        'tls': {'enabled': true, 'server_name': 'hy2.fixture.invalid'}}], 'route': {'final': 'proxy'}}),
      'ch:dnstt_vless': ('dnstt', {'outbounds': [
        (config(true)['outbounds'] as List).first,
        {'type': 'dnstt', 'tag': 'dns-tunnel', 'domain': 't.fixture.invalid',
          'publicKey': 'a' * 64, 'resolvers': ['8.8.8.8:53'], 'network': 'tcp', 'tunnel_per_resolver': 1}],
        'route': {'final': 'proxy'}}),
      'ch:naive_h2': ('naive', {'outbounds': [{'type': 'naive', 'tag': 'proxy',
        'server': 'naive.fixture.invalid', 'server_port': 443, 'username': 'synthetic',
        'password': 'synthetic', 'quic': false, 'udp_over_tcp': {'enabled': false},
        'tls': {'enabled': true, 'server_name': 'naive.fixture.invalid'}}], 'route': {'final': 'proxy'}}),
    };
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (request.uri.path == '/api/client/profile/managed') {
          queries.add(request.uri.queryParameters);
          final selectedReserve = request.uri.queryParameters['selected_candidate_ref'] == reserveRef;
          final body = jsonEncode({
            'profile_revision': 'slipstream-reserve', 'config_format': 'singbox-json',
            'transport_profile': selectedReserve ? 'slipstream_vless' : 'legacy_reality_fallback',
            'transport_kind': selectedReserve ? 'slipstream' : 'reality',
            'config_payload': config(selectedReserve),
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'slipstream-reserve', 'selected_candidate_ref': selectedReserve ? reserveRef : ordinaryRef,
              'candidates': [candidate(false), ...extraCandidates, candidate(true)]},
            if (!selectedReserve) 'candidate_materials': [
              for (final reserve in [false, true]) {
                'candidate_ref': reserve ? reserveRef : ordinaryRef,
                'transport_kind': reserve ? 'slipstream' : 'reality',
                'config_format': 'singbox-json', 'config_payload': config(reserve),
              },
              for (final entry in extraMaterials.entries) {
                'candidate_ref': entry.key, 'transport_kind': entry.value.$1,
                'config_format': 'singbox-json', 'config_payload': entry.value.$2,
              },
            ],
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': accessState, 'expiry_at': null},
          });
          responseBytes = utf8.encode(body).length;
          request.response.write(body);
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    AppFirstRuntimeBootstrapper create({bool offline = false}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}', supportDirectoryResolver: () async => directory,
      maxRequestAttempts: 1,
      httpClientFactory: offline ? () => throw StateError('offline restore used HTTP') : null);
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel, preferredCountryCode: 'CH');
    final features = RuntimeTransportFeature.values.toSet();
    final online = create();
    Future<ManagedProfilePayload> resolve({HostPlatform platform = HostPlatform.windows}) =>
        online.resolveManagedProfile(hostPlatform: platform, routeMode: inputs.routeMode,
          preferredCountryCode: 'CH', runtimeFeatures: features, selectCandidate: false);
    final selected = await resolve();
    expect(queries.single['candidate_material_limit'], '10');
    expect(selected.candidateMaterials, hasLength(7));
    expect(responseBytes, inInclusiveRange(1, 8 * 1024 * 1024));
    final reserve = selected.candidateMaterials[reserveRef]!;
    final outbounds = (jsonDecode(reserve.configPayload)['outbounds'] as List).cast<Map>();
    expect(reserve.materialCandidate?.transport, 'slipstream');
    expect(outbounds.singleWhere((row) => row['type'] == 'slipstream'), carrier);
    expect(outbounds.singleWhere((row) => row['type'] == 'vless')['detour'], 'dns-tunnel');
    expect(outbounds.where((row) => row['outbounds'] is List)
      .expand((row) => row['outbounds'] as List), isNot(contains('dns-tunnel')));
    final restarted = create(offline: true);
    expect(await restarted.loadCachedManagedProfile(inputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features), isNull, reason: 'ordinary Auto cannot select a whitelist profile');
    const manualInputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel, preferredCandidateRef: reserveRef);
    await online.refreshCachedManagedProfile(manualInputs, runtimeFeatures: features);
    expect((await restarted.loadCachedManagedProfile(manualInputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features))?.configPayload, reserve.configPayload);
    expect(await restarted.loadCachedManagedProfile(manualInputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features.difference({RuntimeTransportFeature.slipstreamVless})), isNull);
    const storage = FlutterSecureStorage();
    const cacheKey = 'pokrov-managed-profile-windows-v1';
    final stored = jsonDecode((await storage.read(key: cacheKey))!) as Map<String, dynamic>;
    final cachedMaterial = stored['whitelist_profiles']['slipstream_vless']['downloaded']['payload'] as Map;
    final altered = jsonDecode(cachedMaterial['config_payload'] as String) as Map;
    (altered['outbounds'] as List).cast<Map>().singleWhere((row) => row['type'] == 'vless').remove('detour');
    cachedMaterial['config_payload'] = jsonEncode(altered);
    await storage.write(key: cacheKey, value: jsonEncode(stored));
    expect(await restarted.loadCachedManagedProfile(manualInputs, selectedCandidateRef: reserveRef,
      runtimeFeatures: features), isNull);
    expect((await resolve(platform: HostPlatform.android)).candidateMaterials[reserveRef]
      ?.materialCandidate?.transport, 'slipstream');
    accessState = 'free_monthly';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    accessState = 'paid_unlimited';
    carrier['certificate'] = '$certificate$certificate';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    carrier['certificate'] = '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    carrier['certificate'] = certificate;
    carrier['executable_path'] = 'remote-client';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    carrier.remove('executable_path');
    carrier['resolvers'] = ['127.0.0.1:53'];
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    carrier['resolvers'] = ['8.8.8.8:53'];
    bypassCarrier = true;
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    bypassCarrier = false;
    await online.refreshCachedManagedProfile(manualInputs, runtimeFeatures: features);
    expect((await restarted.loadCachedManagedProfile(manualInputs,
      selectedCandidateRef: reserveRef, runtimeFeatures: features))?.materialCandidate?.candidateRef,
      reserveRef, reason: 'a manual refresh must cache the chosen transport for offline fallback');
  });

  test('managed Naive H2 preserves authenticated TLS material and rejects incompatible cache or delivery', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-naive-managed-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    const ordinaryRef = 'ch:legacy_reality_fallback';
    const naiveRef = 'ch:naive_h2';
    var accessState = 'trial_premium';
    var bundleMaterials = true;
    final requestedCandidates = <String>[];
    final naive = <String, Object?>{'type': 'naive', 'tag': 'proxy',
      'server': 'naive.fixture.invalid', 'server_port': 18444,
      'username': 'synthetic@example.invalid', 'password': 'synthetic-node-key',
      'quic': false, 'udp_over_tcp': {'enabled': false},
      'tls': <String, Object?>{'enabled': true, 'server_name': 'naive.fixture.invalid'}};
    Map<String, Object?> config(bool useNaive, {String transport = ''}) => {
      'outbounds': [useNaive ? naive : {'type': 'vless', 'tag': 'proxy',
        'server': 'fixture.invalid', 'server_port': 443, 'uuid': '11111111-1111-4111-8111-111111111111',
        'tls': {'enabled': true, 'server_name': 'fixture.invalid'},
        if (transport.isNotEmpty) 'transport': {'type': transport,
          if (transport == 'grpc') 'service_name': 'fixture',
          if (transport == 'xhttp') ...{'mode': 'stream-one', 'path': '/fixture'}}}],
      'route': {'final': 'proxy'},
    };
    Map<String, Object?> candidate(bool useNaive) => {
      'candidate_ref': useNaive ? naiveRef : ordinaryRef,
      'profile_ref': useNaive ? 'naive_h2' : 'legacy_reality_fallback',
      'node_code': 'ch', 'country_code': 'CH', 'protocol': useNaive ? 'naive' : 'vless',
      'transport': useNaive ? 'h2' : 'tcp', 'protection': useNaive ? 'tls' : 'reality',
      'priority': useNaive ? 3 : 0, 'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.5.0', 'minimum_core_release': null,
        'platforms': ['windows', 'android'], 'required_features': useNaive
          ? ['singbox_naive_h2_v1', 'singbox_tls_v1'] : ['singbox_vless_v1', 'singbox_reality_v1']},
    };
    Map<String, Object?> alternative(String transport, int priority) => {
      ...candidate(false), 'candidate_ref': 'ch:$transport', 'profile_ref': transport,
      'transport': transport, 'protection': 'tls', 'priority': priority,
      'requirements': {'minimum_client_release': '1.5.0', 'minimum_core_release': null,
        'platforms': ['windows', 'android'],
        'required_features': ['singbox_vless_v1', 'singbox_${transport}_v1', 'singbox_tls_v1']},
    };
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({'session': {
            'session_token': 'synthetic-session', 'account_id': 'synthetic-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true}}));
        } else if (request.uri.path == '/api/client/profile/managed') {
          final requested = request.uri.queryParameters['selected_candidate_ref'] ?? ordinaryRef;
          requestedCandidates.add(requested);
          final exact = requested == naiveRef;
          request.response.write(jsonEncode({
            'profile_revision': 'naive-managed', 'config_format': 'singbox-json',
            'transport_profile': exact ? 'naive_h2' : 'legacy_reality_fallback',
            'transport_kind': exact ? 'naive' : 'reality', 'config_payload': config(exact),
            'transport_catalog': {'schema_version': 'pokrov-transport-catalog-v1',
              'revision': 'naive-managed', 'selected_candidate_ref': exact ? naiveRef : ordinaryRef,
              'candidates': [candidate(false), alternative('grpc', 1), alternative('xhttp', 2), candidate(true)]},
            if (bundleMaterials) 'candidate_materials': [for (final useNaive in exact ? [true] : [false, true]) {
              'candidate_ref': useNaive ? naiveRef : ordinaryRef,
              'transport_kind': useNaive ? 'naive' : 'reality',
              'config_format': 'singbox-json', 'config_payload': config(useNaive)},
              if (!exact) for (final transport in ['grpc', 'xhttp']) {
                'candidate_ref': 'ch:$transport', 'transport_kind': transport,
                'config_format': 'singbox-json', 'config_payload': config(false, transport: transport)}],
            'provisioning': {'status': 'ready', 'sync_ok': true},
            'access': {'access_state': accessState,
              'expiry_at': DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String()},
          }));
        } else {
          request.response.write('{"ok":true}');
        }
        await request.response.close();
      }
    }());
    final inventory = RuntimeTransportCapabilities.fromWire(jsonEncode({'schema': 1,
      'features': RuntimeTransportFeature.values.map((feature) => feature.wireName).toList()..sort()}));
    expect(inventory?.features, contains(RuntimeTransportFeature.naiveH2));
    final features = inventory!.features;
    final online = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:${server.port}',
      supportDirectoryResolver: () async => directory, maxRequestAttempts: 1);
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel, preferredCountryCode: 'CH');
    Future<ManagedProfilePayload> resolve({HostPlatform platform = HostPlatform.windows, String selected = ''}) =>
      online.resolveManagedProfile(hostPlatform: platform, routeMode: inputs.routeMode,
        preferredCountryCode: 'CH', selectedCandidateRef: selected, runtimeFeatures: features, selectCandidate: false);
    final selected = await resolve();
    final reserve = selected.candidateMaterials[naiveRef]!;
    expect(reserve.source?.protocol, 'naive');
    expect(reserve.materialCandidate?.transport, 'h2');
    final offline = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:1',
      supportDirectoryResolver: () async => directory, maxRequestAttempts: 1);
    await expectLater(offline.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
      routeMode: inputs.routeMode, preferredCountryCode: 'CH', runtimeFeatures: features),
      throwsA(isA<BootstrapFailure>()));
    final restored = await offline.loadCachedManagedProfile(inputs,
      selectedCandidateRef: naiveRef, runtimeFeatures: features);
    expect(restored?.configPayload, reserve.configPayload);
    expect(restored?.materializedForRuntime, isTrue);
    expect((jsonDecode(restored!.configPayload)['inbounds'] as List)
        .where((row) => row['type'] == 'tun'), hasLength(1));
    expect(await online.loadCachedManagedProfile(inputs, selectedCandidateRef: naiveRef,
      runtimeFeatures: features.difference({RuntimeTransportFeature.naiveH2})), isNull);
    const storage = FlutterSecureStorage();
    const cacheKey = 'pokrov-managed-profile-windows-v1';
    final stored = jsonDecode((await storage.read(key: cacheKey))!) as Map<String, dynamic>;
    expect((stored['candidates'] as Map).keys, containsAll(['ch:grpc', 'ch:xhttp', naiveRef]));
    final cachedMaterial = stored['candidates'][naiveRef]['payload'] as Map;
    final altered = jsonDecode(cachedMaterial['config_payload'] as String) as Map;
    (altered['outbounds'] as List).cast<Map>().singleWhere((row) => row['type'] == 'naive')['tls']['insecure'] = true;
    cachedMaterial['config_payload'] = jsonEncode(altered);
    await storage.write(key: cacheKey, value: jsonEncode(stored));
    expect(await online.loadCachedManagedProfile(inputs, selectedCandidateRef: naiveRef,
      runtimeFeatures: features), isNull);
    (stored['candidates'] as Map).remove(naiveRef);
    await storage.write(key: cacheKey, value: jsonEncode(stored));
    bundleMaterials = false;
    requestedCandidates.clear();
    await online.refreshCachedManagedProfile(inputs, runtimeFeatures: features,
      selectedCandidateRef: ordinaryRef);
    expect(requestedCandidates, [ordinaryRef, naiveRef],
      reason: 'the third TCP alternative is Naive, not the extra opposite-network reserve');
    expect((await offline.loadCachedManagedProfile(inputs, selectedCandidateRef: naiveRef,
      runtimeFeatures: features))?.configPayload, reserve.configPayload);
    bundleMaterials = true;
    final android = await resolve(platform: HostPlatform.android, selected: naiveRef);
    final androidLeaf = (jsonDecode(android.configPayload)['outbounds'] as List)
        .cast<Map>().singleWhere((row) => row['type'] == 'naive');
      expect(androidLeaf['server_port'], 18444);
    expect(androidLeaf['tls'], naive['tls']);
    expect(androidLeaf['udp_over_tcp'], {'enabled': false});
    expect(androidLeaf['quic'], false);
    expect(android.materialCandidate?.candidateRef, naiveRef);
    naive['quic'] = true;
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    naive['quic'] = false;
    naive['udp_over_tcp'] = {'enabled': true};
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    naive['udp_over_tcp'] = {'enabled': false};
    final tls = naive['tls'] as Map<String, Object?>;
    tls.remove('server_name');
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
    tls['server_name'] = 'naive.fixture.invalid';
    accessState = 'free_monthly';
    await expectLater(resolve(), throwsA(isA<TransportManifestFailure>()));
  });

  test('protected managed cache restores exact profile after restart and respects server denial', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-managed-cache-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    var revision = 'a';
    var denied = false;
    var subscriptionDenied = false;
    var stall = false;
    var stallRoutePolicy = false;
    var accessTokenExpired = false;
    var refreshUnavailable = false;
    var delayRenewedProfile = false;
    var sessionRefreshes = 0;
    DateTime? now;
    final expiry = DateTime.now().toUtc().add(const Duration(days: 2));
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {'access_token': 'cache-fixture-token', 'refresh_token': 'cache-fixture-refresh', 'account_id': 'cache-account'},
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (denied) {
          request.response.statusCode = 403;
          request.response.write('{"detail":"access denied"}');
        } else if (request.uri.path == '/api/client/session/refresh') {
          sessionRefreshes++;
          if (refreshUnavailable) {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.write('{"detail":"unavailable"}');
          } else {
            accessTokenExpired = false;
            request.response.write(jsonEncode({'session': {
              'access_token': 'renewed-fixture-token', 'refresh_token': 'renewed-fixture-refresh', 'account_id': 'cache-account',
            }}));
          }
        } else if (request.uri.path == '/api/client/subscription') {
          request.response.write(jsonEncode({
            'lane': subscriptionDenied ? 'expiredOrBlocked' : 'paidUnlimited',
          }));
        } else if (request.uri.path == '/api/client/route-policy') {
          if (stallRoutePolicy) continue;
          request.response.statusCode = accessTokenExpired ? 401 : 200;
          request.response.write(accessTokenExpired ? '{"detail":"session expired"}' : '{"ok":true}');
        } else if (request.uri.path == '/api/client/profile/managed') {
          if (stall) {
            // Headers arrived; the body never completed before the common deadline.
            request.response.write('{');
            await request.response.flush();
            continue;
          }
          if (delayRenewedProfile) {
            delayRenewedProfile = false;
            await Future<void>.delayed(const Duration(milliseconds: 3200));
          }
          request.response.write(jsonEncode({..._readyManagedProfile(revision),
            'access': {'expiry_at': expiry.toIso8601String(), 'access_state': 'paid_unlimited'},
          }));
        } else {
          request.response.statusCode = 404;
          request.response.write('{}');
        }
        await request.response.close();
      }
    }());
    AppFirstRuntimeBootstrapper create({bool offline = false}) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      maxRequestAttempts: 2, delayScheduler: (_) async {},
      httpClientFactory: offline ? () => throw StateError('offline cache used HTTP') : null,
      managedProfileCache: ManagedProfileCache(now: () => now ?? DateTime.now().toUtc()),
    );
    const inputs = ManagedProfileCacheInputs(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel);
    final online = create();
    final a = await online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      runtimeFeatures: RuntimeTransportFeature.values.toSet());
    expect(a.transportCatalog, isNull, reason: 'older managed API can omit the optional catalog');
    await online.markManagedProfileProven(inputs, a.cacheEntryId);
    revision = 'b';
    final b = await online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode);
    // Simulate a process restart with no available HTTP transport.
    final restarted = create(offline: true);
    final restored = await restarted.loadCachedManagedProfile(inputs);
    expect(restored?.configPayload, b.configPayload);
    expect(restored?.source?.revision, 'b');
    expect(restored?.cacheEntryId, b.cacheEntryId);
    final proven = await restarted.loadCachedManagedProfile(inputs, preferProven: true);
    expect(proven?.configPayload, a.configPayload);
    expect(proven?.source?.revision, 'a');
    expect(await restarted.loadCachedManagedProfile(const ManagedProfileCacheInputs(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.allExceptRu)), isNull);
    accessTokenExpired = true;
    refreshUnavailable = true;
    await expectLater(online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode),
      throwsA(isA<BootstrapFailure>().having((error) => error.statusCode, 'status', 503)));
    expect((await restarted.loadCachedManagedProfile(inputs))?.cacheEntryId, b.cacheEntryId,
        reason: 'access expiry followed by a refresh outage preserves the authorized offline profile');
    refreshUnavailable = false;
    delayRenewedProfile = true;
    revision = 'renewed';
    final renewed = await online.resolveManagedProfile(hostPlatform: inputs.hostPlatform,
        routeMode: inputs.routeMode, timeout: const Duration(seconds: 3));
    expect(renewed.source?.revision, 'renewed');
    expect(sessionRefreshes, 3);
    expect((await restarted.loadCachedManagedProfile(inputs))?.cacheEntryId, renewed.cacheEntryId,
        reason: 'authorized renewal replaces the older cached profile');
    const profileTimeout = Duration(milliseconds: 100);
    Matcher deadlineAt(String operation) => allOf(
      isA<TimeoutException>(),
      isA<ManagedProfileTimeout>()
        .having((error) => error.operation, 'deadline operation', operation)
        .having((error) => error.preparation?['stage'], 'preparation stage',
            operation == 'managed_fetch' ? 'http_body' : 'route_policy')
        .having((error) => error.preparation?['http_status'], 'observed HTTP status',
            operation == 'managed_fetch' ? 200 : null)
        .having((error) => error.preparation?['elapsed_ms'], 'monotonic elapsed',
            // Timer truncates the remaining Duration to whole milliseconds.
            greaterThanOrEqualTo(profileTimeout.inMilliseconds - 1)),
      isNot(isA<BootstrapFailure>()),
    );
    stall = true;
    await expectLater(online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      timeout: profileTimeout,
    ).timeout(const Duration(seconds: 2)), throwsA(deadlineAt('managed_fetch')));
    expect((await restarted.loadCachedManagedProfile(inputs))?.cacheEntryId, renewed.cacheEntryId);
    stall = false;
    stallRoutePolicy = true;
    await expectLater(online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      timeout: profileTimeout,
    ).timeout(const Duration(seconds: 2)), throwsA(deadlineAt('route_policy')));
    expect((await restarted.loadCachedManagedProfile(inputs))?.cacheEntryId, renewed.cacheEntryId);
    stallRoutePolicy = false;
    await online.fetchClientSubscription(hostPlatform: inputs.hostPlatform);
    expect(await restarted.loadCachedManagedProfile(inputs), isNotNull);
    subscriptionDenied = true;
    await online.fetchClientSubscription(hostPlatform: inputs.hostPlatform);
    expect(await restarted.loadCachedManagedProfile(inputs), isNull);
    subscriptionDenied = false;
    await online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode);
    denied = true;
    await expectLater(online.resolveManagedProfile(
      hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode),
      throwsA(isA<BootstrapFailure>().having((error) => error.statusCode, 'status', 403)));
    expect(sessionRefreshes, 3, reason: 'revoked access cannot start another auth retry');
    expect(await restarted.loadCachedManagedProfile(inputs), isNull);
    denied = false;
    await online.refreshCachedManagedProfile(inputs);
    now = expiry.subtract(const Duration(seconds: 1));
    expect((await restarted.loadCachedManagedProfile(inputs))?.accessExpiresAt, expiry);
    expect(await restarted.classifyManagedProfileFailure(inputs), ManagedProfileOfflineState.apiUnavailable);
    now = expiry;
    expect(await restarted.loadCachedManagedProfile(inputs), isNull,
      reason: 'a legacy profile has no bound exit capable of checking an outage');
    expect(await restarted.classifyManagedProfileFailure(inputs), ManagedProfileOfflineState.accessEnded);
    expect(await restarted.classifyManagedProfileFailure(inputs, networkAvailable: false),
      ManagedProfileOfflineState.noNetwork);
    expect(await restarted.classifyManagedProfileFailure(inputs, networkAvailable: true, captivePortal: true),
      ManagedProfileOfflineState.captivePortal);
  });

  test('first activation resumes on a recovered API host but stops on denial', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-origin-');
    final primary = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final reserve = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await primary.close(force: true);
      await reserve.close(force: true);
      await directory.delete(recursive: true);
    });
    var denied = true;
    var waits = 0;
    var starts = 0;
    final proofs = <String?>[];
    for (final host in [primary, reserve]) {
      host.listen((request) async {
        await request.drain<void>();
        final response = request.response;
        if (request.uri.path == '/api/health/ready') {
          if (host == primary && denied) {
            response.statusCode = HttpStatus.forbidden;
          } else if (waits == 0 && denied) {
            response.statusCode = HttpStatus.serviceUnavailable;
            response.headers.set('X-POKROV-Error', 'api_pool_unavailable');
          } else if (waits == 0) {
            response.statusCode = HttpStatus.serviceUnavailable;
            response.headers.contentType = ContentType.json;
            response.write('{"status":"unavailable","database":"unavailable"}');
          } else if (waits == 1) {
            (await response.detachSocket(writeHeaders: false)).destroy();
            return;
          } else {
            response.headers.contentType = ContentType.json;
            response.write('{"status":"ok","database":"ok"}');
          }
        } else {
          expect(request.uri.path, '/api/client/session/start-trial');
          proofs.add(request.headers.value('X-POKROV-Bootstrap-Proof'));
          // The cached primary still answers health checks after losing its writer.
          if (host == primary && proofs.length == 1) {
            response.statusCode = HttpStatus.serviceUnavailable;
            response.headers.set('X-POKROV-Error', 'database_writer_unavailable');
            await response.close();
            return;
          }
          if (host == reserve) starts++;
          response.statusCode = HttpStatus.conflict;
          response.headers.set('X-POKROV-Auth-Error', 'device_recovery_required');
        }
        await response.close();
      });
    }
    final runtime = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${primary.port}/',
      apiFallbackBaseUrls: ['http://127.0.0.1:${reserve.port}/'],
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
      delayScheduler: (_) async { waits++; },
    );
    Future<void> connect() async {
      await runtime.resolveManagedProfile(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
        onAccessWaiting: (_) {});
    }
    await expectLater(connect(), throwsA(isA<BootstrapFailure>().having((e) => e.observedHttpStatus, 'denial', 403)));
    expect(waits, 0);
    denied = false;
    await expectLater(connect(), throwsA(isA<BootstrapFailure>().having((e) => e.code, 'recovery', 'device_recovery_required')));
    expect(waits, 3);
    expect(proofs, hasLength(2));
    expect(proofs.first, isNotEmpty);
    expect(proofs.last == proofs.first, isTrue);
    expect(starts, 1);
  });

  test('managed profile deadline and cancellation stop retry backoff', () async {
    final activationProofs = <String?>[];
    final directory = await Directory.systemTemp.createTemp('pokrov-profile-retry-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    Completer<void>? retryStarted;
    Completer<void>? releaseRetry;
    var profileReply = 'ready';
    var profileRequests = 0;
    var retryWaits = 0;
    addTearDown(() async {
      if (releaseRetry?.isCompleted == false) releaseRetry!.complete();
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    unawaited(() async {
      await for (final request in server) {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/client/session/start-trial') {
          activationProofs.add(request.headers.value('X-POKROV-Bootstrap-Proof'));
          if (activationProofs.length <= 4) {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.headers.set('X-POKROV-Error',
              activationProofs.length <= 2 ? 'database_writer_unavailable' : 'api_pool_unavailable');
            request.response.write('{}');
            await request.response.close();
            continue;
          }
          request.response.write(jsonEncode({
            'session': {'access_token': 'retry-fixture-token', 'account_id': 'retry-fixture-account'},
          }));
        } else if (request.uri.path == '/api/client/route-policy') {
          request.response.write('{"ok":true}');
        } else if (request.uri.path == '/api/client/profile/managed') {
          profileRequests++;
          if (profileReply == 'stall') continue;
          if (profileReply == 'unavailable') {
            request.response.statusCode = HttpStatus.serviceUnavailable;
            request.response.write('{}');
          } else {
            request.response.write(jsonEncode({..._readyManagedProfile('retry-ready'),
              'access': {'expiry_at': DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String(),
                'access_state': 'paid_unlimited'},
            }));
          }
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
      delayScheduler: (_) {
        retryWaits++;
        if (retryStarted?.isCompleted == false) retryStarted!.complete();
        return releaseRetry?.future ?? Future<void>.value();
      },
    );
    const inputs = ManagedProfileCacheInputs(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel);
    final cancelTrial = Completer<void>();
    await expectLater(bootstrapper.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      cancelled: cancelTrial.future, onAccessWaiting: (waiting) {
        if (waiting && !cancelTrial.isCompleted) cancelTrial.complete();
      }), throwsA(isA<Exception>().having((e) => e.toString(), 'cancellation', 'managed_profile_cancelled')));
    await pumpEventQueue();
    expect(activationProofs, hasLength(2));
    final activationWaits = <bool>[];
    final original = await bootstrapper.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
      onAccessWaiting: activationWaits.add);
    expect(activationWaits, containsAllInOrder([true, false]));
    expect(activationProofs, hasLength(5));
    expect(activationProofs.toSet().single, isNotNull);
    retryWaits = 0;
    Future<ManagedProfilePayload> resolve({Duration? timeout, Future<void>? cancelled}) =>
        bootstrapper.resolveManagedProfile(hostPlatform: inputs.hostPlatform, routeMode: inputs.routeMode,
            timeout: timeout, cancelled: cancelled);
    Matcher deadlineAt(String stage) => isA<ManagedProfileTimeout>()
        .having((error) => error.operation, 'deadline operation', 'managed_fetch')
        .having((error) => error.preparation?['stage'], 'frozen stage', stage);

    profileReply = 'stall';
    releaseRetry = Completer<void>();
    try {
      await expectLater(resolve(timeout: const Duration(milliseconds: 200)).timeout(const Duration(seconds: 1)),
          throwsA(deadlineAt('http_headers')));
      expect(retryWaits, 0, reason: 'closing HTTP at the owner deadline must not schedule another retry');
    } finally {
      releaseRetry.complete();
    }

    profileReply = 'unavailable';
    retryStarted = Completer<void>();
    releaseRetry = Completer<void>();
    final timedOut = expectLater(resolve(timeout: const Duration(milliseconds: 200)), throwsA(deadlineAt('http_retry')));
    await retryStarted.future.timeout(const Duration(seconds: 1));
    await timedOut.timeout(const Duration(seconds: 1));
    expect(profileRequests, 3, reason: 'expiry during backoff cannot start another GET');
    releaseRetry.complete();

    retryStarted = Completer<void>();
    releaseRetry = Completer<void>();
    final cancelled = Completer<void>();
    final stopped = expectLater(resolve(timeout: const Duration(seconds: 5), cancelled: cancelled.future),
        throwsA(isA<Exception>().having((error) => error.toString(), 'cancellation', 'managed_profile_cancelled')));
    await retryStarted.future.timeout(const Duration(seconds: 1));
    cancelled.complete();
    await stopped.timeout(const Duration(seconds: 1));
    releaseRetry.complete();
    await pumpEventQueue();
    expect(profileRequests, 4, reason: 'cancellation during backoff cannot start another GET');
    expect((await bootstrapper.loadCachedManagedProfile(inputs))?.cacheEntryId, original.cacheEntryId);
  });

  test('default API origin is owned and arbitrary fallbacks are rejected', () {
    expect(
      AppFirstRuntimeBootstrapper().apiBaseUrl,
      'https://app.pokrov.space/',
    );
    expect(
      () => AppFirstRuntimeBootstrapper(
        apiBaseUrl: 'https://app.pokrov.space/',
        apiFallbackBaseUrls: const <String>['https://example.invalid/'],
      ),
      throwsArgumentError,
    );
  });

  group('ClientAppUpdateInfo download trust', () {
    test('prompts for the canonical release URL with complete metadata', () {
      expect(_clientUpdateInfo().shouldPrompt, isTrue);
    });

    test('rejects non-canonical or ambiguous download URLs', () {
      const untrustedUrls = <String>[
        'http://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://user@github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://github.com:444/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://github.com/attacker/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://github.com/Kiwunaka/POKROV-app/releases/download/v1.0.1-beta/pokrov.apk',
        'https://evil.example/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/nested/pokrov.apk',
        'https://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk?source=api',
        'intent://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.apk',
        'https://github.com/Kiwunaka/pokrov/releases/download/v1.0.1-beta/pokrov.exe',
      ];

      for (final url in untrustedUrls) {
        expect(_clientUpdateInfo(url: url).shouldPrompt, isFalse, reason: url);
      }
    });

    test('requires a SHA-256 digest and positive expected size', () {
      expect(_clientUpdateInfo(sha256: '').shouldPrompt, isFalse);
      expect(_clientUpdateInfo(sha256: 'not-a-sha256').shouldPrompt, isFalse);
      expect(_clientUpdateInfo(size: 0).shouldPrompt, isFalse);
      expect(_clientUpdateInfo(size: -1).shouldPrompt, isFalse);
      expect(
        _clientUpdateInfo(size: 256 * 1024 * 1024 + 1).shouldPrompt,
        isFalse,
      );
      expect(
        _clientUpdateInfo(
          latestVersion: '1.${List.filled(65, '2').join()}.0',
        ).shouldPrompt,
        isFalse,
      );
    });
  });

  test(
      'secure session store fails closed when the platform store is unavailable',
      () async {
    final store = FlutterSecureAppFirstSessionSecretStore(
      storage: const _FailingFlutterSecureStorage(failWrite: true),
    );

    await expectLater(
      store.writeSessionToken(
        hostPlatform: HostPlatform.android,
        installId: 'install-fail-closed',
        sessionToken: 'must-not-fall-back-to-memory',
      ),
      throwsA(isA<PlatformException>()),
    );
  });

  test('secure session store fails closed when token reads fail', () async {
    final store = FlutterSecureAppFirstSessionSecretStore(
      storage: const _FailingFlutterSecureStorage(failRead: true),
    );

    await expectLater(
      store.readSessionToken(
        hostPlatform: HostPlatform.windows,
        installId: 'install-read-failure',
      ),
      throwsA(isA<PlatformException>()),
    );
  });

  test('secure session store fails closed when token deletion fails', () async {
    final store = FlutterSecureAppFirstSessionSecretStore(
      storage: const _FailingFlutterSecureStorage(failDelete: true),
    );

    await expectLater(
      store.deleteSessionToken(
        hostPlatform: HostPlatform.android,
        installId: 'install-delete-failure',
      ),
      throwsA(isA<PlatformException>()),
    );
  });

  test('secure session store migrates a legacy raw credential idempotently',
      () async {
    const installId = 'legacy-secure-fixture';
    const key = 'pokrov.app_first.session.windows.$installId';
    final legacyCredential =
        (await _readBootstrapFixture('secure-session-v0.txt')).trim();
    final values = <String, String>{key: legacyCredential};
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(values);
    final store = FlutterSecureAppFirstSessionSecretStore();

    expect(
      await store.readSessionToken(
        hostPlatform: HostPlatform.windows,
        installId: installId,
      ),
      legacyCredential,
    );
    final migrated = values[key];
    expect(migrated, isNotNull);
    expect((jsonDecode(migrated!) as Map<String, dynamic>)['version'], 1);

    expect(
      (await store.readSessionPair(
        hostPlatform: HostPlatform.windows,
        installId: installId,
      ))
          ?.accessToken,
      legacyCredential,
    );
    expect(values[key], migrated);
  });

  test('secure session store preserves and rejects a future credential schema',
      () async {
    const installId = 'future-secure-fixture';
    const key = 'pokrov.app_first.session.android.$installId';
    const future = '{"version":2,"access_token":"synthetic-future-access"}';
    final values = <String, String>{key: future};
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(values);
    final store = FlutterSecureAppFirstSessionSecretStore();

    expect(
      await store.readSessionPair(
        hostPlatform: HostPlatform.android,
        installId: installId,
      ),
      isNull,
    );
    expect(values[key], future);
  });

  test('migrates a legacy JSON session token into secure storage', () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-migration-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}'
      'app-first-session-windows.json',
    );
    await stateFile.writeAsString(
      jsonEncode(<String, Object?>{
        'install_id': 'legacy-install',
        'session_token': 'legacy-session-token',
        'account_id': '42',
        'managed_manifest_path': '/api/client/profile/managed',
        'profile_revision': 'legacy-revision',
      }),
    );

    final requests = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        requests.add('${request.method} ${request.uri.path}');
        expect(
          request.headers.value(HttpHeaders.authorizationHeader),
          'Bearer legacy-session-token',
        );
        if (request.uri.path == '/api/client/route-policy') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{'ok': true}));
          await request.response.close();
          continue;
        }
        if (request.uri.path == '/api/client/profile/managed') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(<String, Object?>{
                'provisioning': <String, Object?>{
                  'status': 'ready',
                  'sync_ok': true,
                },
                'profile_revision': 'migrated-revision',
                'config_format': 'singbox-json',
                'config_payload': <String, Object?>{
                  'outbounds': <Object?>[
                    <String, Object?>{'type': 'selector', 'tag': 'proxy'},
                  ],
                  'route': <String, Object?>{'final': 'proxy'},
                },
              }),
            );
          await request.response.close();
          continue;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final sessionSecretStore = MemoryAppFirstSessionSecretStore();
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: sessionSecretStore,
    );

    await bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );

    final restartedBootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: sessionSecretStore,
    );
    await restartedBootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );

    final interruptedWriteBackup = File('${stateFile.path}.bak');
    await stateFile.rename(interruptedWriteBackup.path);
    final recoveredBootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: sessionSecretStore,
    );
    await recoveredBootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    expect(await stateFile.exists(), isTrue);
    expect(await interruptedWriteBackup.exists(), isFalse);

    final migrated =
        jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    expect(migrated.containsKey('session_token'), isFalse);
    expect(migrated['session_token_storage'], 'secure');
    expect(
      await sessionSecretStore.readSessionToken(
        hostPlatform: HostPlatform.windows,
        installId: 'legacy-install',
      ),
      'legacy-session-token',
    );
    expect(
      requests,
      containsAllInOrder(const <String>[
        'POST /api/client/route-policy',
        'GET /api/client/profile/managed',
      ]),
    );
    expect(requests, isNot(contains('POST /api/client/session/start-trial')));
  });

  test('keeps a legacy JSON token when secure migration cannot persist it',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-migration-failure-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}'
      'app-first-session-windows.json',
    );
    await stateFile.writeAsString(
      jsonEncode(<String, Object?>{
        'install_id': 'legacy-install-write-failure',
        'session_token': 'legacy-token-must-survive',
        'account_id': '42',
        'managed_manifest_path': '/api/client/profile/managed',
        'profile_revision': 'legacy-revision',
      }),
    );
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:1/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: FlutterSecureAppFirstSessionSecretStore(
        storage: const _FailingFlutterSecureStorage(failWrite: true),
      ),
    );

    await expectLater(
      bootstrapper.resolveManagedProfile(
        hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel,
      ),
      throwsA(isA<PlatformException>()),
    );

    final preserved =
        jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    expect(preserved['session_token'], 'legacy-token-must-survive');
    expect(preserved.containsKey('session_token_storage'), isFalse);
  });

  test('distinguishes an unavailable secure store from a missing session',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-missing-secret-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}'
      'app-first-session-windows.json',
    );
    await stateFile.writeAsString(
      jsonEncode(<String, Object?>{
        'install_id': 'secure-session-without-secret',
        'session_token_storage': 'secure',
        'account_id': '42',
        'managed_manifest_path': '/api/client/profile/managed',
        'profile_revision': 'stored-revision',
      }),
    );
    AppFirstRuntimeBootstrapper open(AppFirstSessionSecretStore store) =>
        AppFirstRuntimeBootstrapper(
          supportDirectoryResolver: () async => tempDirectory,
          sessionSecretStore: store,
          httpClientFactory: () => fail('A storage failure cannot start a trial'),
        );
    final unavailable = open(FlutterSecureAppFirstSessionSecretStore(
      storage: const _FailingFlutterSecureStorage(failRead: true),
    ));
    expect(await unavailable.hasPreviousAccount(HostPlatform.windows), isTrue);
    await expectLater(
      unavailable.resolveManagedProfile(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel),
      throwsA(isA<BootstrapFailure>()
          .having((error) => error.code, 'code', 'local_state_unavailable')
          .having((error) => error.sessionRejected, 'rejected', isFalse)),
    );
    final bootstrapper = open(MemoryAppFirstSessionSecretStore());
    await expectLater(
      bootstrapper.resolveManagedProfile(hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel),
      throwsA(isA<BootstrapFailure>()
          .having((error) => error.code, 'code', 'device_recovery_required')
          .having((error) => error.message, 'message', contains('восстановить доступ'))),
    );

    final preserved =
        jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    expect(preserved['install_id'], 'secure-session-without-secret');
    expect(preserved['session_token_storage'], 'secure');
  });

  test('local state deadlines keep a paused secure read serialized through account recovery', () async {
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final directory = await Directory.systemTemp.createTemp('pokrov-state-read-deadline-');
    addTearDown(() => directory.delete(recursive: true));
    const platform = HostPlatform.android;
    const installId = 'state-deadline-install';
    const secretKey = 'pokrov.app_first.session.android.$installId';
    final values = <String, String>{secretKey: jsonEncode({
      'version': 1, 'access_token': 'old-access', 'refresh_token': 'old-refresh',
    })};
    final storage = _PausedSecureStoragePlatform(values);
    final previousStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = storage;
    addTearDown(() {
      if (!storage.releaseRead.isCompleted) storage.releaseRead.complete();
      FlutterSecureStoragePlatform.instance = previousStorage;
    });
    final file = File('${directory.path}${Platform.pathSeparator}app-first-session-android.json');
    final originalState = {
      'schema_version': 1, 'install_id': installId, 'account_id': 'old-account',
      'session_token_storage': 'secure', 'managed_manifest_path': '/api/client/profile/managed',
      'profile_revision': 'old-revision',
    };
    await file.writeAsString(jsonEncode(originalState));
    final requests = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'ok': true, 'session': {
        'scope': 'client', 'account_id': 'old-account',
        'access_token': 'new-access', 'refresh_token': 'new-refresh',
      }}));
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      requestTimeout: const Duration(milliseconds: 400),
      maxRequestAttempts: 1,
    );
    final localFailure = isA<BootstrapFailure>()
        .having((error) => error.code, 'code', 'local_state_timeout')
        .having((error) => error.operation, 'operation', 'local_state')
        .having((error) => error.operationalErrorCode, 'operational code', 'APP-BOOT-004')
        .having((error) => error.statusCode, 'HTTP status', isNull)
        .having((error) => error.apiFailureKind, 'network failure', isNull);
    var profileFinished = false;
    final profile = expectLater(bootstrapper.resolveManagedProfile(
      hostPlatform: platform, routeMode: RouteMode.fullTunnel,
      timeout: const Duration(milliseconds: 80),
    ).timeout(const Duration(seconds: 2)), throwsA(localFailure)).then((_) => profileFinished = true);
    await storage.readStarted.future;
    final queued = Future.wait([
      expectLater(bootstrapper.fetchClientSubscription(hostPlatform: platform)
          .timeout(const Duration(seconds: 2)), throwsA(localFailure)),
      expectLater(bootstrapper.fetchLocationsCatalog(hostPlatform: platform)
          .timeout(const Duration(seconds: 2)), throwsA(localFailure)),
      expectLater(bootstrapper.refreshCachedManagedProfile(const ManagedProfileCacheInputs(
        hostPlatform: platform, routeMode: RouteMode.fullTunnel,
      )).timeout(const Duration(seconds: 2)), throwsA(localFailure)),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(profileFinished, isTrue, reason: 'the explicit profile budget starts before secure storage');
    await profile;
    await queued;
    expect(storage.reads, 1, reason: 'caller timeouts must not release the underlying state lock');
    expect(requests, isEmpty);
    expect(jsonDecode(await file.readAsString()), originalState);
    final recovery = bootstrapper.recoverEmailSession(
      hostPlatform: platform, email: 'synthetic@example.test', code: '123456');
    await pumpEventQueue();
    expect(storage.reads, 1);
    expect(requests, isEmpty, reason: 'the later account operation must wait for the original read');
    storage.releaseRead.complete();
    expect((await recovery.timeout(const Duration(seconds: 2))).ok, isTrue);
    expect(requests, ['POST /api/auth/email/otp/finish']);
    final saved = jsonDecode(await file.readAsString()) as Map;
    expect(saved['account_id'], 'old-account');
    expect(saved['install_id'], installId);
    expect(saved['profile_revision'], isEmpty);
    expect(saved.containsKey('session_token'), isFalse);
    expect(saved.containsKey('refresh_token'), isFalse);
    expect(jsonDecode(values[secretKey]!), {
      'version': 1, 'access_token': 'new-access', 'refresh_token': 'new-refresh',
    });
  });

  test('email login isolates a different account from its previous bearer and late refresh rejection', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-email-account-switch-');
    final file = File('${directory.path}/app-first-session-windows.json');
    const platform = HostPlatform.windows;
    const previousInstall = 'email-previous-install';
    await file.writeAsString(jsonEncode({
      'schema_version': 1, 'install_id': previousInstall,
      'account_id': 'previous-account', 'session_token_storage': 'secure',
      'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionPair(hostPlatform: platform, installId: previousInstall,
      pair: const AppFirstSessionCredentials(accessToken: 'previous-access', refreshToken: 'previous-refresh'));
    final installs = <String>[];
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      if (!releaseRefresh.isCompleted) releaseRefresh.complete();
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    server.listen((request) async {
      if (request.uri.path == '/api/client/subscription' ||
          request.uri.path == '/api/client/session/refresh') {
        await utf8.decoder.bind(request).join();
        if (request.uri.path.endsWith('/refresh')) {
          refreshStarted.complete();
          await releaseRefresh.future;
        }
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"detail":{"code":"session_revoked"}}');
        await request.response.close();
        return;
      }
      expect(request.uri.path, '/api/auth/email/otp/finish');
      expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      installs.add(body['install_id'] as String);
      request.response.headers.contentType = ContentType.json;
      if (installs.length == 1) {
        request.response.statusCode = HttpStatus.conflict;
        request.response.write('{"detail":{"code":"device_identity_conflict"}}');
      } else {
        expect(installs.last, isNot(previousInstall));
        request.response.write(jsonEncode({'ok': true, 'session': {
          'scope': 'client', 'account_id': 'email-account',
          'access_token': 'email-access', 'refresh_token': 'email-refresh',
        }}));
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory, sessionSecretStore: secrets);
    final staleRefresh = expectLater(bootstrapper.fetchClientSubscription(hostPlatform: platform),
      throwsA(isA<BootstrapFailure>().having((error) => error.code, 'stale rejection', 'session_changed')));
    await refreshStarted.future;
    final result = await bootstrapper.recoverEmailSession(
      hostPlatform: platform, email: 'synthetic@example.test', code: '123456');
    releaseRefresh.complete();
    await staleRefresh;
    expect(installs, hasLength(2));
    expect(installs.first, previousInstall);
    expect(result.installId, installs.last);
    expect(result.existingDevice, isFalse);
    final saved = jsonDecode(await file.readAsString()) as Map;
    expect(saved['install_id'], result.installId);
    expect(saved['account_id'], 'email-account');
    expect(await secrets.readSessionPair(hostPlatform: platform, installId: previousInstall), isNull);
    expect((await secrets.readSessionPair(hostPlatform: platform,
      installId: result.installId))?.refreshToken, 'email-refresh');
  });

  test('serializes overlapping app-first state writes without leaking secrets',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-state-write-queue-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    final firstWriterEntered = Completer<void>();
    final releaseFirstWriter = Completer<void>();
    var activeWriters = 0;
    var peakActiveWriters = 0;
    var writerCalls = 0;
    Future<void> writer(File file, String contents) async {
      activeWriters += 1;
      if (activeWriters > peakActiveWriters) {
        peakActiveWriters = activeWriters;
      }
      try {
        writerCalls += 1;
        if (writerCalls == 1) {
          firstWriterEntered.complete();
          await releaseFirstWriter.future;
        }
        final nextFile = File('${file.path}.next');
        final backupFile = File('${file.path}.bak');
        if (await nextFile.exists()) {
          await nextFile.delete();
        }
        await nextFile.writeAsString(contents, flush: true);
        expect(jsonDecode(await nextFile.readAsString()), isA<Map>());
        if (await backupFile.exists()) {
          await backupFile.delete();
        }
        if (await file.exists()) {
          await file.rename(backupFile.path);
        }
        try {
          await nextFile.rename(file.path);
        } catch (_) {
          if (!await file.exists() && await backupFile.exists()) {
            await backupFile.rename(file.path);
          }
          rethrow;
        }
        if (await backupFile.exists()) {
          await backupFile.delete();
        }
      } finally {
        activeWriters -= 1;
      }
    }

    var starts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        switch (request.uri.path) {
          case '/api/client/session/start-trial':
            starts += 1;
            request.response
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(<String, Object?>{
                'access_token': 'overlap-access-$starts',
                'refresh_token': 'overlap-refresh-$starts',
                'account_id': '64',
                'provisioning': <String, Object?>{
                  'status': 'ready',
                  'sync_ok': true,
                },
              }));
          case '/api/client/route-policy':
            request.response
              ..headers.contentType = ContentType.json
              ..write('{"ok":true}');
          case '/api/client/profile/managed':
            request.response
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(_readyManagedProfile('overlap')));
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      }
    }());

    final secretStore = MemoryAppFirstSessionSecretStore();
    AppFirstRuntimeBootstrapper createBootstrapper() =>
        AppFirstRuntimeBootstrapper(
          apiBaseUrl: 'http://127.0.0.1:${server.port}/',
          supportDirectoryResolver: () async => tempDirectory,
          sessionSecretStore: secretStore,
          stateFileWriter: writer,
          maxRequestAttempts: 1,
        );

    final firstResolve = createBootstrapper().resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    await firstWriterEntered.future;
    final secondResolve = createBootstrapper().resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    await Future<void>.delayed(Duration.zero);
    expect(peakActiveWriters, 1);

    releaseFirstWriter.complete();
    await Future.wait(<Future<dynamic>>[firstResolve, secondResolve]);

    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}'
      'app-first-session-windows.json',
    );
    final state =
        jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    expect(state['session_token_storage'], 'secure');
    expect(state.containsKey('session_token'), isFalse);
    expect(state.containsKey('refresh_token'), isFalse);
    expect(
      await secretStore.readSessionPair(
        hostPlatform: HostPlatform.windows,
        installId: state['install_id'] as String,
      ),
      isNotNull,
    );
    expect(await File('${stateFile.path}.next').exists(), isFalse);
    expect(await File('${stateFile.path}.bak').exists(), isFalse);
  });

  test('bootstraps and persists a managed profile from the app-first API',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });

    final requests = <String>[];
    String? profileDenialCode;
    String? managedResponseOverride;
    const requestId = '11111111-1111-4111-8111-111111111111';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        requests.add('${request.method} ${request.uri.path}');
        final body = await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/start-trial') {
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          expect(decoded['install_id'], isNotEmpty);
          expect(decoded['device_name'], 'POKROV Windows Surface Laptop');
          expect(decoded['app_version'], pokrovClientVersion);
          expect(decoded.containsKey('trial_days'), isFalse);
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'session': <String, Object?>{
                    'session_token': 'session-token-1',
                    'account_id': '42',
                  },
                  'provisioning': <String, Object?>{
                    'status': 'ready',
                    'sync_ok': true,
                    'managed_manifest': <String, Object?>{
                      'url': '/api/client/profile/managed',
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        if (request.uri.path == '/api/client/route-policy') {
          expect(
            request.headers.value(HttpHeaders.authorizationHeader),
            'Bearer session-token-1',
          );
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          expect(decoded['route_mode'], 'selected_apps');
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{'ok': true}));
          await request.response.close();
          continue;
        }

        if (request.uri.path == '/api/client/profile/managed') {
          expect(
            request.headers.value(HttpHeaders.authorizationHeader),
            'Bearer session-token-1',
          );
          if (managedResponseOverride case final response?) {
            request.response
              ..headers.contentType = ContentType.json
              ..headers.set('X-Request-ID', requestId)
              ..write(response);
            await request.response.close();
            continue;
          }
          if (profileDenialCode case final code?) {
            request.response
              ..statusCode = HttpStatus.forbidden
              ..headers.contentType = ContentType.json
              ..headers.set('X-Request-ID', requestId)
              ..headers.set('X-POKROV-Auth-Error', 'forbidden');
            if (code != 'forbidden') request.response.headers.set('X-POKROV-Error', code);
            request.response.write(jsonEncode({'detail': code == 'forbidden'
              ? 'Authenticated device is unavailable' : 'Transport access unavailable'}));
            await request.response.close();
            continue;
          }
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'provisioning': <String, Object?>{
                    'status': 'ready',
                    'sync_ok': true,
                  },
                  'profile_revision': 'rev-007',
                  'access': <String, Object?>{
                    'access_state': 'free_monthly',
                    'soft_mode_active': false,
                    'free_profile_state': 'soft_transition_pending',
                    'free_profile_active_role': 'free_standard',
                    'free_profile_job_id': 81,
                  },
                  'free_caps': <String, Object?>{
                    'transition_state': 'soft_transition_pending',
                    'active_role': 'free_standard',
                    'provisioning_job_id': 81,
                    'error_code': null,
                  },
                  'smart_connect': <String, Object?>{
                    'eligible': true,
                    'fallback_required': false,
                    'shortlist_reason': 'eligible',
                    'shortlist_limit': 5,
                    'shortlist_revision': 'short-007',
                    'transport_profile': 'reality',
                    'profile_revision': 'rev-007',
                    'fallback_order': <String>['pl', 'de'],
                    'shortlist': <Object?>[
                      <String, Object?>{
                        'code': 'pl',
                        'country': 'Poland',
                        'rank': 1,
                        'rank_hint': <String, Object?>{
                          'health_score': 97.5,
                          'cpu_percent': 21.0,
                          'panel_latency_ms': 42,
                          'backend_penalty': 0,
                          'cpu_penalty': 0,
                          'sticky_preferred': true,
                        },
                      },
                    ],
                    'stickiness': <String, Object?>{
                      'preferred_node_code': 'pl',
                      'threshold_percent': 15,
                      'latest_sample_at': '2026-06-03T10:00:00Z',
                      'stickiness_applied': true,
                    },
                  },
                  'config_format': 'singbox-json',
                  'config_payload': <String, Object?>{
                    'outbounds': <Object?>[
                      <String, Object?>{
                        'type': 'selector',
                        'tag': 'proxy',
                      },
                    ],
                    'route': <String, Object?>{
                      'final': 'proxy',
                    },
                  },
                  'warp_policy': <String, Object?>{
                    'enabled': true,
                    'runtime_ready': true,
                    'state': 'ready',
                    'mode': 'proxy_over_warp',
                    'source': 'backend_managed',
                    'wireguard_config': <String, Object?>{
                      'private-key': 'test-private-key',
                      'local-address-ipv4': '172.16.0.2',
                      'peer-public-key': 'test-peer-public-key',
                      'client-id': 'test-client-id',
                    },
                    'account': <String, Object?>{
                      'account-id': 'test-account-id',
                      'access-token': 'test-access-token',
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final sessionSecretStore = MemoryAppFirstSessionSecretStore();
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: sessionSecretStore,
      deviceNameResolver: (_) async => 'Surface Laptop',
    );

    Future<ManagedProfilePayload> fetchProfile() => bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.selectedApps,
      selectedApps: const ['pokrov-test.exe'],
    );
    final payload = await fetchProfile();

    expect(payload.profileName, 'pokrov-windows-rev-007');
    expect(payload.source?.revision, 'rev-007');
    expect(payload.source?.origin, RuntimeProfileSourceOrigin.managedManifest);
    expect(payload.smartConnect, isNotNull);
    expect(payload.smartConnect?.shortlistRevision, 'short-007');
    expect(payload.smartConnect?.shortlist.single.code, 'pl');
    expect(payload.smartConnect?.shortlist.single.rankHint.panelLatencyMs, 42);
    expect(payload.smartConnect?.stickiness.preferredNodeCode, 'pl');
    expect(payload.freeProfileAccess?.isPending, isTrue);
    expect(payload.freeProfileAccess?.activeRole, 'free_standard');
    expect(payload.freeProfileAccess?.provisioningJobId, 81);
    expect(payload.warpPolicy.enabled, isTrue);
    expect(payload.warpPolicy.runtimeReady, isTrue);
    expect(payload.warpPolicy.state, 'ready');
    expect(payload.warpPolicy.mode, 'proxy_over_warp');
    expect(payload.warpPolicy.userConsented, isFalse);
    expect(payload.warpPolicy.canOfferRuntime, isTrue);
    expect(payload.warpPolicy.canEnableRuntime, isFalse);
    expect(
        payload.warpPolicy.wireguardConfigJson, contains('test-private-key'));
    expect(payload.warpPolicy.accountId, 'test-account-id');
    expect(payload.configPayload, contains('"type": "tun"'));
    expect(payload.configPayload, contains('"final": "direct"'));
    expect(payload.configPayload, contains('"auto_detect_interface": true'));
    expect(payload.configPayload, isNot(contains('"override_android_vpn"')));
    expect(
      requests,
      containsAllInOrder(const [
        'POST /api/client/session/start-trial',
        'POST /api/client/route-policy',
        'GET /api/client/profile/managed',
      ]),
    );

    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}app-first-session-windows.json',
    );
    expect(await stateFile.exists(), isTrue);
    final state =
        jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>;
    expect(state.containsKey('session_token'), isFalse);
    expect(state['session_token_storage'], 'secure');
    expect(
      await sessionSecretStore.readSessionToken(
        hostPlatform: HostPlatform.windows,
        installId: state['install_id'] as String,
      ),
      'session-token-1',
    );
    expect(state['managed_manifest_path'], '/api/client/profile/managed');
    profileDenialCode = 'forbidden';
    await expectLater(fetchProfile(), throwsA(isA<BootstrapFailure>()
      .having((failure) => failure.operationalErrorCode, 'technical code', 'API-005')
      .having((failure) => failure.httpStatusForDiagnostics, 'observed HTTP', 403)
      .having((failure) => failure.requestId, 'support request ID', requestId)
      .having((failure) => failure.message, 'user copy',
        'Сервер отклонил запрос настроек VPN. Проверь доступ во вкладке «Доступ». Если доступ активен, отправь отчёт из «Диагностики».')));
    profileDenialCode = 'active_access_required';
    await expectLater(fetchProfile(), throwsA(isA<BootstrapFailure>()
      .having((failure) => failure.reason?.wireValue, 'known reason', 'active_access_required')
      .having((failure) => failure.message, 'specific action', contains('нужен действующий доступ'))));
    for (final (body, kind) in [
      ('{"synthetic-private-data":', 'response_json_syntax'),
      (jsonEncode({..._readyManagedProfile('malformed'), 'config_payload': null}), 'config_payload_missing'),
      (jsonEncode({..._readyManagedProfile('malformed'), 'config_payload': '{'}), 'config_json_syntax'),
      (jsonEncode({..._readyManagedProfile('malformed'), 'config_payload': '[]'}), 'config_not_object'),
    ]) {
      managedResponseOverride = body;
      await expectLater(fetchProfile(), throwsA(isA<BootstrapFailure>()
        .having((failure) => failure.operationalErrorCode, 'technical code', 'API-008')
        .having((failure) => failure.apiFailureKind, 'specific reason', kind)
        .having((failure) => failure.httpStatusForDiagnostics, 'observed HTTP', 200)
        .having((failure) => failure.requestId, 'support request ID', requestId)
        .having((failure) => failure.message, 'user copy', isNot(contains('synthetic-private-data')))));
    }
    managedResponseOverride = jsonEncode({..._readyManagedProfile('malformed'), 'transport_catalog': []});
    await expectLater(fetchProfile(), throwsA(isA<TransportManifestFailure>()
      .having((failure) => failure.code, 'original decoder code', 'transport_shape_invalid')
      .having((failure) => failure.managedProfileFailureKind, 'safe reason', 'transport_catalog_invalid')
      .having((failure) => failure.observedHttpStatus, 'observed HTTP', 200)
      .having((failure) => failure.requestId, 'support request ID', requestId)));
    expect(requests.where((request) => request == 'POST /api/client/session/start-trial'), hasLength(1));
  });

  test(
      'uses local Smart Connect when advisory stalls and keeps the profile on candidate conflict',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-smart-connect-background-telemetry-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });

    final selectStarted = Completer<void>();
    const retiredRef = 'pl:reality';
    var retireCandidate = false;
    var conflicts = 0;
    Map<String, Object?> catalogCandidate(String node, int priority) => {
      'candidate_ref': '$node:reality', 'profile_ref': 'reality',
      'node_code': node, 'country_code': node.toUpperCase(),
      'protocol': 'vless', 'transport': 'tcp', 'protection': 'reality', 'priority': priority,
      'parameters': {'network': 'tcp', 'flow': ''},
      'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
        'platforms': ['windows'], 'required_features': ['singbox_vless_v1', 'singbox_reality_v1']},
    };
    var latencyUploads = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'session': <String, Object?>{
                'session_token': 'background-session',
                'account_id': 'background-account',
              },
              'provisioning': <String, Object?>{
                'status': 'ready',
                'sync_ok': true,
              },
            }));
          await request.response.close();
          continue;
        }
        if (request.uri.path == '/api/client/route-policy') {
          request.response
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
          await request.response.close();
          continue;
        }
        if (request.uri.path == '/api/client/profile/managed') {
          if (request.uri.queryParameters['selected_candidate_ref'] == retiredRef) {
            conflicts++;
            request.response
              ..statusCode = HttpStatus.conflict
              ..headers.contentType = ContentType.json
              ..write('{"detail":"Transport candidate unavailable"}');
            await request.response.close();
            continue;
          }
          final profile = _readyManagedProfile('background')
            ..['smart_connect'] = <String, Object?>{
              'eligible': true,
              'shortlist': <Object?>[
                <String, Object?>{
                  'code': 'pl',
                  'rank': 1,
                  'probe': <String, Object?>{'host': '127.0.0.1', 'port': 1},
                  'rank_hint': <String, Object?>{},
                },
              ],
            };
          if (retireCandidate) {
            profile['transport_profile'] = 'reality';
            profile['transport_kind'] = 'reality';
            profile['transport_catalog'] = {
              'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'background',
              'selected_candidate_ref': 'de:reality',
              'candidates': [catalogCandidate('de', 0), catalogCandidate('pl', 1)],
            };
          }
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(profile));
          await request.response.close();
          continue;
        }
        if (request.uri.path == '/api/client/nodes/select') {
          if (retireCandidate) {
            request.response
              ..headers.contentType = ContentType.json
              ..write('{"selected_node_code":"pl"}');
            await request.response.close();
            continue;
          }
          if (!selectStarted.isCompleted) {
            selectStarted.complete();
          }
          await Future<void>.delayed(const Duration(seconds: 1));
          try {
            request.response
              ..headers.contentType = ContentType.json
              ..write('{"ok":true}');
            await request.response.close();
          } on Object {
            // The client closes this best-effort request at its deadline.
          }
          continue;
        }
        if (request.uri.path == '/api/client/nodes/latency-samples') {
          latencyUploads += 1;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      smartConnectTelemetryDeadline: const Duration(milliseconds: 80),
      smartConnectLatencyProbe: (_) async => 42,
    );
    final stopwatch = Stopwatch()..start();
    final payload = await bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    stopwatch.stop();

    expect(payload.profileName, 'pokrov-windows-background');
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    await selectStarted.future.timeout(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(latencyUploads, 1);

    retireCandidate = true;
    final current = await bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
      runtimeFeatures: const {RuntimeTransportFeature.vless, RuntimeTransportFeature.reality},
    );
    expect(conflicts, 1);
    expect(current.transportCatalog?.selectedCandidateRef, 'de:reality');
  });

  test('redeems an activation code through the app-first unified endpoint',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-redeem-adapter-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });

    final requests = <String>[];
    Map<String, dynamic>? redeemBody;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        requests.add('${request.method} ${request.uri.path}');
        final body = await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/start-trial') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'session': <String, Object?>{
                    'session_token': 'redeem-session-token',
                    'account_id': 'redeem-account',
                  },
                  'provisioning': <String, Object?>{
                    'status': 'ready',
                    'sync_ok': true,
                    'managed_manifest': <String, Object?>{
                      'url': '/api/client/profile/managed',
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        if (request.uri.path == '/api/redeem') {
          expect(
            request.headers.value(HttpHeaders.authorizationHeader),
            'Bearer redeem-session-token',
          );
          redeemBody = jsonDecode(body) as Map<String, dynamic>;
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'ok': true,
                  'kind': 'access_key',
                  'code_preview': '...2026',
                  'result': <String, Object?>{
                    'access': <String, Object?>{
                      'access_state': 'paid_active',
                    },
                    'provisioning': <String, Object?>{
                      'status': 'ready',
                      'sync_ok': true,
                      'managed_profile_path': '/api/client/profile/managed',
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
    );

    final result = await bootstrapper.redeemCode(
      hostPlatform: HostPlatform.windows,
      code: 'POKROV-ACCESS-2026',
    );

    expect(result.ok, isTrue);
    expect(result.kind, 'access_key');
    expect(result.codePreview, '...2026');
    expect(result.result['access'], isA<Map<String, dynamic>>());
    expect(redeemBody?['code'], 'POKROV-ACCESS-2026');
    expect(requests, <String>[
      'POST /api/client/session/start-trial',
      'POST /api/redeem',
    ]);
  });

  test('Android transfer encrypts the one-time settings and confirms with the saved session', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = await Directory.systemTemp.createTemp('pokrov-transfer-');
    addTearDown(server.close);
    addTearDown(() => root.delete(recursive: true));
    const id = 'abcdefghijklmnopqrstuvwxyz123456';
    const settings = {'theme': 'dark', 'apps': ['com.example.maps']};
    String? targetKey, envelope;
    var transferNotices = false;
    var acknowledged = false;
    var disconnectBeforeAck = false;
    const pair = {
      'ok': true, 'canonical_account_id': 'qa-account',
      'access_token': 'qa-access', 'refresh_token': 'qa-refresh',
      'session': {'session_id': 'qa-session', 'account_id': 'qa-account'},
    };
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
      Map<String, Object?> response;
      switch (request.uri.path.split('/').last) {
        case 'claim':
          response = pair;
        case 'start':
          targetKey = body['target_key'];
          response = {'purpose': 'transfer', 'request_id': id, 'receiver': 'test-only',
            'url': 'https://app.pokrov.space/device-link/#$id',
            'phone_code': 'ABCD-2345', 'check_code': '1234', 'expires_in': 300};
        case 'decide':
          envelope = body['settings_box'];
          transferNotices = body['transfer_notices'] == true;
          response = {'status': 'approved'};
        case 'poll':
          response = body['operation'] == 'cancel' ? {'status': 'cancelled'}
              : {...pair, 'status': 'delivered', 'install_id': 'android-receiver', 'settings_box': envelope};
        case 'accept':
          if (disconnectBeforeAck) request.response.statusCode = HttpStatus.serviceUnavailable;
          acknowledged = request.headers.value(HttpHeaders.authorizationHeader) == 'Bearer qa-access';
          response = {'status': 'completed', 'transfer_notices': transferNotices};
        default:
          request.response.statusCode = 404;
          response = {};
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
    AppFirstRuntimeBootstrapper app(String name) => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'https://api.pokrov.test/', maxRequestAttempts: 1,
      httpClientFactory: () => _QaLocalHttpClient(server.port),
      supportDirectoryResolver: () => Directory('${root.path}/$name').create(),
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
    );
    final old = app('old');
    await old.claimDevicePairingCode(hostPlatform: HostPlatform.android, code: 'ABCD-2345');
    final sender = DeviceLinkClient(old, HostPlatform.android);
    final receiver = DeviceLinkClient(app('new'), HostPlatform.android);
    final ticket = await receiver.start(platform: 'android', purpose: 'transfer');
    final view = DeviceLinkReview.fromJson({
      'purpose': 'transfer', 'review': 'fixture', 'target_key': targetKey,
      'devices': [{'replace': 'selection', 'is_current': true}],
    });
    await sender.replaceDevice(id, view, view.replacements.single, settings: settings, transferNotices: true);
    expect(utf8.decode(base64Url.decode(envelope!), allowMalformed: true), isNot(contains('com.example.maps')));
    expect(acknowledged, isFalse);
    expect((await receiver.receive(ticket))?.ok, isTrue);
    expect(acknowledged, isTrue);
    expect(ticket.settings, settings);
    expect(ticket.remindersTransferred, isTrue);

    disconnectBeforeAck = true;
    final otherPhone = DeviceLinkClient(app('abort'), HostPlatform.android);
    final cancelled = await otherPhone.start(platform: 'android', purpose: 'transfer');
    final metadata = File('${root.path}/abort/app-first-session-android.json');
    final before = jsonDecode(await metadata.readAsString());
    await expectLater(otherPhone.receive(cancelled), throwsA(isA<BootstrapFailure>()));
    await otherPhone.cancel(cancelled);
    expect(jsonDecode(await metadata.readAsString()), before);
  });

  test('claims a one-time device code and reuses its current session on repeat login',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-device-pairing-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });

    final requests = <String>[];
    Map<String, dynamic>? claimBody;
    final claimBearers = <String?>[];
    String? currentInstallId;
    var requireRefresh = false;
    var refreshStarted = Completer<void>();
    var releaseRefresh = Completer<void>();
    Map<String, Object?> receiptOverride = {};
    Future<void> Function()? beforeClaimResponse;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        requests.add('${request.method} ${request.uri.path}');
        final body = await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/refresh') {
          refreshStarted.complete();
          await releaseRefresh.future;
          requireRefresh = false;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({
            'access_token': 'renewed-paired-access', 'refresh_token': 'renewed-paired-refresh',
            'canonical_account_id': 'paired-account-id',
          }));
          await request.response.close();
          continue;
        }
        if (request.uri.path == '/api/client/device-pairing/claim') {
          claimBody = jsonDecode(body) as Map<String, dynamic>;
          claimBearers.add(request.headers.value(HttpHeaders.authorizationHeader));
          if (requireRefresh) {
            request.response.statusCode = HttpStatus.unauthorized;
            request.response.write('{"detail":"expired"}');
            await request.response.close();
            continue;
          }
          await beforeClaimResponse?.call();
          if (currentInstallId != null) {
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({
              'ok': true, 'existing_device': true,
              'canonical_account_id': 'paired-account-id',
              'install_id': currentInstallId,
              ...receiptOverride,
            }));
            await request.response.close();
            continue;
          }
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'ok': true,
                  'access_token': 'paired-access-token',
                  'refresh_token': 'paired-refresh-token',
                  'canonical_account_id': 'paired-account-id',
                  'session': <String, Object?>{
                    'session_id': 'paired-session-id',
                    'account_id': 'paired-account-id',
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final sessionSecretStore = MemoryAppFirstSessionSecretStore();
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: sessionSecretStore,
    );

    final result = await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows,
      code: 'ABCD-9XYZ',
    );

    expect(result.ok, isTrue);
    expect(result.accountId, 'paired-account-id');
    expect(result.installId, startsWith('windows-'));
    expect(claimBody?['code'], 'ABCD9XYZ');
    expect(claimBody?['install_id'], result.installId);
    expect(requests, <String>['POST /api/client/device-pairing/claim']);

    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}app-first-session-windows.json',
    );
    final stateText = await stateFile.readAsString();
    expect(stateText, isNot(contains('ABCD9XYZ')));
    expect(stateText, isNot(contains('paired-access-token')));
    expect(stateText, isNot(contains('paired-refresh-token')));
    expect(
      await sessionSecretStore.readSessionToken(
        hostPlatform: HostPlatform.windows,
        installId: result.installId,
      ),
      'paired-access-token',
    );
    currentInstallId = result.installId;
    final establishedState = jsonDecode(stateText) as Map<String, dynamic>;
    establishedState['profile_revision'] = 'already-working-profile';
    await stateFile.writeAsString(jsonEncode(establishedState));
    final repeated = await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'EFGH-2345',
    );
    expect(repeated.ok, isTrue);
    expect(repeated.existingDevice, isTrue);
    expect(repeated.installId, result.installId);
    expect(claimBearers, [null, 'Bearer paired-access-token']);
    expect(jsonDecode(await stateFile.readAsString()), establishedState);
    final retained = await sessionSecretStore.readSessionPair(
      hostPlatform: HostPlatform.windows, installId: result.installId,
    );
    expect(retained?.accessToken, 'paired-access-token');
    expect(retained?.refreshToken, 'paired-refresh-token');

    // A profile update during ordinary refresh survives the credential write.
    requireRefresh = true;
    final renewing = bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'JKLM-6789',
    );
    await refreshStarted.future;
    establishedState['profile_revision'] = 'concurrent-profile-update';
    await stateFile.writeAsString(jsonEncode(establishedState));
    releaseRefresh.complete();
    expect((await renewing).installId, result.installId);
    expect(jsonDecode(await stateFile.readAsString()), establishedState);

    // A replacement login during refresh must not restore its old credentials.
    requireRefresh = true;
    refreshStarted = Completer<void>();
    releaseRefresh = Completer<void>();
    final stale = bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'NPQR-2345',
    );
    await refreshStarted.future;
    await sessionSecretStore.writeSessionPair(
      hostPlatform: HostPlatform.windows, installId: result.installId,
      pair: const AppFirstSessionCredentials(
        accessToken: 'replacement-login-access', refreshToken: 'replacement-login-refresh'),
    );
    final rejected = expectLater(stale, throwsA(isA<BootstrapFailure>()));
    releaseRefresh.complete();
    await rejected;
    final replacement = await sessionSecretStore.readSessionPair(
      hostPlatform: HostPlatform.windows, installId: result.installId,
    );
    expect(replacement?.accessToken, 'replacement-login-access');
    expect(replacement?.refreshToken, 'replacement-login-refresh');
    expect(jsonDecode(await stateFile.readAsString()), establishedState);
    expect(requests.where((request) => request.endsWith('/refresh')), hasLength(2));
    expect(claimBearers, [null, 'Bearer paired-access-token',
      'Bearer paired-access-token', 'Bearer renewed-paired-access', 'Bearer renewed-paired-access']);

    // The two receipt bindings must match this request, never another device.
    for (final field in ['canonical_account_id', 'install_id']) {
      receiptOverride = {field: 'another-binding'};
      await expectLater(bootstrapper.claimDevicePairingCode(
        hostPlatform: HostPlatform.windows, code: 'STUV-2345',
      ), throwsA(isA<BootstrapFailure>()));
      expect(jsonDecode(await stateFile.readAsString()), establishedState);
    }
    receiptOverride = {};

    // Older persisted account IDs may be numeric; the bound request token
    // already carries the canonical account which the server verifies.
    String fixtureEnvelope(Map<String, Object?> claims) =>
        '${base64Url.encode(utf8.encode(jsonEncode(claims)))}.fixture-signature';
    establishedState['account_id'] = '42';
    await stateFile.writeAsString(jsonEncode(establishedState));
    await sessionSecretStore.writeSessionPair(hostPlatform: HostPlatform.windows, installId: result.installId,
      pair: AppFirstSessionCredentials(accessToken: fixtureEnvelope({
        'id': 42, 'account_id': 'paired-account-id', 'session_id': 'fixture-session', 'device_id': 'fixture-device',
      }), refreshToken: 'canonical-fixture-refresh'));
    final canonical = await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'WXYZ-2345',
    );
    expect(canonical.accountId, 'paired-account-id');
    expect(canonical.existingDevice, isTrue);
    expect(jsonDecode(await stateFile.readAsString()), establishedState);

    // A known stateless envelope follows the original fresh pairing path;
    // an unparseable no-refresh credential is still sent and rejected.
    await sessionSecretStore.writeSessionToken(hostPlatform: HostPlatform.windows,
        installId: result.installId, sessionToken: 'malformed-device-proof');
    requireRefresh = true;
    final requestsBeforeInvalid = requests.length;
    await expectLater(bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'ABCD-6789',
    ), throwsA(isA<BootstrapFailure>()));
    expect(requests.length, requestsBeforeInvalid + 1);
    expect(claimBearers.last, 'Bearer malformed-device-proof');
    requireRefresh = false;
    await sessionSecretStore.writeSessionToken(hostPlatform: HostPlatform.windows, installId: result.installId,
        sessionToken: fixtureEnvelope({'id': 42, 'exp': 2000000000, 'session_id': null, 'device_id': null}));
    currentInstallId = null;
    final migrated = await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'EFGH-6789',
    );
    expect(migrated.existingDevice, isFalse);
    expect(migrated.installId, isNot(result.installId));
    expect(claimBearers.last, isNull);

    // A successful new-device reply also cannot overwrite a different login
    // which completed while that claim was in flight.
    establishedState['install_id'] = 'concurrent-login-install';
    establishedState['account_id'] = 'concurrent-login-account';
    beforeClaimResponse = () async {
      await stateFile.writeAsString(jsonEncode(establishedState));
      await sessionSecretStore.writeSessionPair(hostPlatform: HostPlatform.windows,
        installId: 'concurrent-login-install', pair: const AppFirstSessionCredentials(
          accessToken: 'concurrent-login-access', refreshToken: 'concurrent-login-refresh'));
    };
    await expectLater(bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'JKLM-2345',
    ), throwsA(isA<BootstrapFailure>()));
    expect(jsonDecode(await stateFile.readAsString()), establishedState);
    expect((await sessionSecretStore.readSessionPair(hostPlatform: HostPlatform.windows,
        installId: 'concurrent-login-install'))?.refreshToken, 'concurrent-login-refresh');

    // A fresh pairing code also recovers metadata whose secure pair is gone.
    beforeClaimResponse = null;
    await sessionSecretStore.deleteSessionToken(
      hostPlatform: HostPlatform.windows, installId: 'concurrent-login-install');
    final recovered = await bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'NPQR-6789');
    expect(recovered.ok, isTrue);
    expect(recovered.accountId, 'paired-account-id');
    expect(recovered.installId, isNot('concurrent-login-install'));
    expect(claimBearers.last, isNull);
    expect((await sessionSecretStore.readSessionPair(hostPlatform: HostPlatform.windows,
        installId: recovered.installId))?.refreshToken, 'paired-refresh-token');
  });

  test('refreshes an expired access session without starting a second trial',
      () async {
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-refresh-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists())
        await tempDirectory.delete(recursive: true);
    });
    var starts = 0;
    var refreshes = 0;
    var profiles = 0;
    const canonicalAccountId = '11111111-1111-4111-8111-111111111111';
    String? trialInstallId;
    final savedBindings = <Map<String, dynamic>>[];
    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}app-first-session-windows.json',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        final path = request.uri.path;
        if (path == '/api/client/session/start-trial') {
          starts += 1;
          trialInstallId = (jsonDecode(body) as Map)['install_id'] as String;
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'access_token': 'expired-access',
              'refresh_token': 'refresh-one',
              'account_id': '42',
              'canonical_account_id': canonicalAccountId,
              'session': <String, Object?>{
                'access_token': 'expired-access',
                'session_token': 'expired-access',
                'refresh_token': 'refresh-one',
                'account_id': '42',
                'canonical_account_id': canonicalAccountId,
              },
              'provisioning': <String, Object?>{
                'status': 'ready',
                'sync_ok': true
              },
            }));
        } else if (path == '/api/client/session/refresh') {
          refreshes += 1;
          final session = <String, Object?>{
            'access_token': 'fresh-access',
            'session_token': 'fresh-access',
            'refresh_token': 'refresh-two',
            'account_id': '42',
            'canonical_account_id': canonicalAccountId,
          };
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'ok': true,
              ...session,
              'session': session,
            }));
        } else if (path == '/api/client/route-policy') {
          request.response
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
        } else if (path == '/api/client/profile/managed') {
          profiles += 1;
          savedBindings.add(
            jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>,
          );
          if (profiles == 1)
            request.response.statusCode = HttpStatus.unauthorized;
          request.response
            ..headers.contentType = ContentType.json
            ..write(profiles == 1
                ? '{"detail":"expired"}'
                : jsonEncode(_readyManagedProfile('refresh')));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      delayScheduler: (_) async {},
    );
    final payload = await bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    expect(payload.profileName, 'pokrov-windows-refresh');
    expect(starts, 1);
    expect(refreshes, 1);
    expect(savedBindings.map((state) => state['account_id']),
        [canonicalAccountId, canonicalAccountId]);
    expect(trialInstallId, isNotEmpty);
    expect(savedBindings.map((state) => state['install_id']),
        [trialInstallId, trialInstallId]);
  });

  test('cancelled profile leaves shared refresh durable after a lost response', () async {
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final directory = await Directory.systemTemp.createTemp(
      'pokrov-support-account-refresh-',
    );
    addTearDown(() => directory.delete(recursive: true));
    const platform = HostPlatform.windows;
    const installId = 'shared-refresh-install';
    final stateFile = File(
      '${directory.path}${Platform.pathSeparator}app-first-session-windows.json',
    );
    await stateFile.writeAsString(jsonEncode({
      'schema_version': 1,
      'install_id': installId,
      'account_id': 'shared-refresh-account',
      'session_token_storage': 'secure',
      'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionPair(
      hostPlatform: platform,
      installId: installId,
      pair: const AppFirstSessionCredentials(
        accessToken: 'expired-access', refreshToken: 'refresh-one'),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final bothDenied = Completer<void>();
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final profileDenied = Completer<void>();
    final retryScheduled = Completer<Duration>();
    final releaseRetry = Completer<void>();
    var denied = 0;
    var refreshes = 0;
    final authorizedPaths = <String>[];
    addTearDown(() async {
      if (!releaseRefresh.isCompleted) releaseRefresh.complete();
      if (!releaseRetry.isCompleted) releaseRetry.complete();
      await server.close(force: true);
    });
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final path = request.uri.path;
      request.response.headers.contentType = ContentType.json;
      if (path == '/api/client/session/refresh') {
        refreshes += 1;
        expect(jsonDecode(body), {'refresh_token': 'refresh-one'});
        if (!refreshStarted.isCompleted) refreshStarted.complete();
        await releaseRefresh.future;
        if (refreshes == 1) {
          final socket = await request.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        request.response.write(jsonEncode({
          'session': {
            'access_token': 'fresh-access',
            'refresh_token': 'refresh-two',
            'account_id': 'shared-refresh-account',
          },
        }));
      } else if (request.headers.value(HttpHeaders.authorizationHeader) ==
          'Bearer expired-access') {
        denied += 1;
        if (path == '/api/client/route-policy') profileDenied.complete();
        if (denied == 2) bothDenied.complete();
        await bothDenied.future;
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..write('{"detail":"expired"}');
      } else {
        expect(request.headers.value(HttpHeaders.authorizationHeader),
            'Bearer fresh-access');
        authorizedPaths.add(path);
        request.response.write(switch (path) {
          '/api/client/subscription' => '{"lane":"paid"}',
          '/api/client/runtime/stats' => '{"ok":true}',
          _ => '{"tickets":[{"id":88,"status":"open"}]}',
        });
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets,
      maxRequestAttempts: 1,
      delayScheduler: (delay) {
        retryScheduled.complete(delay);
        return releaseRetry.future;
      },
    );
    final support = AppFirstSupportTicketService(bootstrapper: bootstrapper);
    final subscription = bootstrapper.fetchClientSubscription(
      hostPlatform: platform,
    );
    final tickets = support.listTickets(hostPlatform: platform);
    await refreshStarted.future;
    await pumpEventQueue();
    expect(refreshes, 1);
    await bootstrapper.connectionDiagnostics.setEnabled(platform, true);
    final stats = bootstrapper.reportRuntimeStats(hostPlatform: platform,
        runtimePhase: 'failed', connected: false);
    final cancelProfile = Completer<void>();
    final cancelledProfile = expectLater(bootstrapper.resolveManagedProfile(
      hostPlatform: platform, routeMode: RouteMode.fullTunnel,
      cancelled: cancelProfile.future), throwsA(isA<Exception>().having(
        (error) => error.toString(), 'cancellation', 'managed_profile_cancelled')));
    await profileDenied.future;
    await pumpEventQueue();
    cancelProfile.complete();
    await cancelledProfile.timeout(const Duration(seconds: 1));
    expect(refreshes, 1, reason: 'caller cancellation does not abort the pending session rotation');
    releaseRefresh.complete();
    expect(await retryScheduled.future, const Duration(milliseconds: 500));
    await pumpEventQueue();
    expect(refreshes, 1, reason: 'a lost response cannot start an immediate refresh loop');
    releaseRetry.complete();
    expect((await subscription).lane, 'paid');
    expect((await tickets).single.id, 88);
    expect(await stats, isTrue);
    expect(authorizedPaths,
        unorderedEquals(['/api/client/subscription', '/api/tickets', '/api/client/runtime/stats']));
    expect(refreshes, 2, reason: 'the same credential retries the lost response once');
    expect((await secrets.readSessionPair(
      hostPlatform: platform, installId: installId,
    ))?.refreshToken, 'refresh-two');
  });

  test('preserves account when concurrent refresh completes during profile denial',
      () async {
    final httpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = httpOverrides);
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-concurrent-refresh-test-',
    );
    addTearDown(() async => tempDirectory.delete(recursive: true));
    const canonicalAccountId = '11111111-1111-4111-8111-111111111111';
    const installId = 'concurrent-refresh-install';
    final stateFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}app-first-session-windows.json',
    );
    await stateFile.writeAsString(jsonEncode(<String, Object?>{
      'schema_version': 1,
      'install_id': installId,
      'account_id': canonicalAccountId,
      'session_token_storage': 'secure',
      'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionPair(
      hostPlatform: HostPlatform.windows,
      installId: installId,
      pair: const AppFirstSessionCredentials(
        accessToken: 'expired-access', refreshToken: 'refresh-one'),
    );
    var starts = 0;
    var refreshes = 0;
    final profileBearers = <String?>[];
    final savedBindings = <Map<String, dynamic>>[];
    final profileDenied = Completer<void>();
    final releaseProfileDenial = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      if (!releaseProfileDenial.isCompleted) releaseProfileDenial.complete();
      await server.close(force: true);
    });
    server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final path = request.uri.path;
        request.response.headers.contentType = ContentType.json;
        if (path == '/api/client/session/start-trial') {
          starts += 1;
          request.response.statusCode = HttpStatus.badRequest;
        } else if (path == '/api/client/session/refresh') {
          refreshes += 1;
          expect(jsonDecode(body), {'refresh_token': 'refresh-one'});
          request.response.write(jsonEncode(<String, Object?>{
            'session': <String, Object?>{
              'access_token': 'fresh-access',
              'refresh_token': 'refresh-two',
              'account_id': '42',
              'canonical_account_id': canonicalAccountId,
            },
          }));
        } else if (path == '/api/client/route-policy') {
          request.response.write('{"ok":true}');
        } else if (path == '/api/client/profile/managed') {
          profileBearers.add(request.headers.value(HttpHeaders.authorizationHeader));
          savedBindings.add(
            jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>,
          );
          if (profileBearers.length == 1) {
            profileDenied.complete();
            await releaseProfileDenial.future;
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..write('{"detail":"expired"}');
          } else {
            request.response.write(jsonEncode(_readyManagedProfile('refresh')));
          }
        } else if (path == '/api/client/subscription') {
          if (request.headers.value(HttpHeaders.authorizationHeader) ==
              'Bearer expired-access') {
            request.response
              ..statusCode = HttpStatus.unauthorized
              ..write('{"detail":"expired"}');
          } else {
            expect(request.headers.value(HttpHeaders.authorizationHeader),
                'Bearer fresh-access');
            request.response.write('{"lane":"trial"}');
          }
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: secrets,
      delayScheduler: (_) async {},
    );
    final resolving = bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    // Finish a concurrent rotation before the old access denial arrives.
    await profileDenied.future;
    try {
      final subscription = await bootstrapper.fetchClientSubscription(
        hostPlatform: HostPlatform.windows,
      );
      expect(subscription.lane, 'trial');
      expect(refreshes, 1);
    } finally {
      releaseProfileDenial.complete();
    }
    final payload = await resolving;
    expect(payload.profileName, 'pokrov-windows-refresh');
    expect(starts, 0);
    expect(refreshes, 1);
    expect(profileBearers, ['Bearer expired-access', 'Bearer fresh-access']);
    expect(savedBindings.map((state) => state['account_id']),
        [canonicalAccountId, canonicalAccountId]);
    expect(savedBindings.map((state) => state['install_id']),
        [installId, installId]);
    final cached = await bootstrapper.loadCachedManagedProfile(
      const ManagedProfileCacheInputs(
        hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel),
    );
    expect(cached?.profileName, payload.profileName);
  });

  test('HTML refresh denial preserves credentials and allows a later successful refresh', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-refresh-waf-denial-');
    addTearDown(() => directory.delete(recursive: true));
    const platform = HostPlatform.windows;
    const installId = 'refresh-waf-install';
    await File('${directory.path}/app-first-session-windows.json').writeAsString(jsonEncode({
      'schema_version': 1, 'install_id': installId, 'account_id': 'refresh-waf-account',
      'session_token_storage': 'secure', 'managed_manifest_path': '/api/client/profile/managed',
    }));
    final secrets = MemoryAppFirstSessionSecretStore();
    await secrets.writeSessionPair(hostPlatform: platform, installId: installId,
      pair: const AppFirstSessionCredentials(accessToken: 'expired-access', refreshToken: 'saved-refresh'));
    var refreshStatus = HttpStatus.forbidden;
    var refreshes = 0;
    var subscriptionDenied = false;
    const requestId = '11111111-1111-4111-8111-111111111111';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/api/client/session/refresh') {
        refreshes++;
        request.response.statusCode = refreshStatus;
        if (refreshStatus == HttpStatus.ok) {
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'session': {
            'access_token': 'fresh-access', 'refresh_token': 'rotated-refresh', 'account_id': 'refresh-waf-account',
          }}));
        } else {
          request.response.headers.contentType = ContentType.html;
          request.response.headers.set('X-Request-ID', requestId);
          request.response.write('<html>Request blocked</html>');
        }
      } else {
        expect(request.uri.path, '/api/client/subscription');
        request.response.headers.contentType = ContentType.json;
        if (request.headers.value(HttpHeaders.authorizationHeader) == 'Bearer expired-access') {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write('{"detail":"expired"}');
        } else if (subscriptionDenied) {
          request.response.statusCode = HttpStatus.forbidden;
          request.response.headers.set('X-POKROV-Auth-Error', 'forbidden');
          request.response.headers.set('X-Request-ID', requestId);
          request.response.write('{"detail":"Access denied"}');
        } else {
          request.response.write('{"lane":"paidUnlimited","access_state":"paid_unlimited"}');
        }
      }
      await request.response.close();
    });
    final bootstrapper = AppFirstRuntimeBootstrapper(apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory, sessionSecretStore: secrets, maxRequestAttempts: 1);
    for (final status in [HttpStatus.forbidden, HttpStatus.notFound]) {
      refreshStatus = status;
      var failure = isA<BootstrapFailure>()
        .having((error) => error.statusCode, 'observed status', status)
        .having((error) => error.sessionRejected, 'definite session rejection', isFalse);
      if (status == HttpStatus.forbidden) {
        failure = failure
          .having((error) => error.operationalErrorCode, 'technical code', 'API-005')
          .having((error) => error.requestId, 'support request ID', requestId)
          .having((error) => error.message, 'user copy',
            'Сервер отклонил обновление входа. Обнови доступ в приложении. Если ошибка повторится, отправь отчёт из «Диагностики».');
      }
      await expectLater(bootstrapper.fetchClientSubscription(hostPlatform: platform), throwsA(failure));
      expect((await secrets.readSessionPair(hostPlatform: platform, installId: installId))?.refreshToken,
        'saved-refresh');
    }
    refreshStatus = HttpStatus.ok;
    expect((await bootstrapper.fetchClientSubscription(hostPlatform: platform)).lane, 'paidUnlimited');
    subscriptionDenied = true;
    await expectLater(bootstrapper.fetchClientSubscription(hostPlatform: platform), throwsA(isA<BootstrapFailure>()
      .having((error) => error.operationalErrorCode, 'technical code', 'API-005')
      .having((error) => error.requestId, 'support request ID', requestId)
      .having((error) => error.message, 'user copy',
        'Сервер отклонил проверку доступа. Проверь, что выбран нужный аккаунт POKROV. Если ошибка повторится, отправь отчёт из «Диагностики».')));
    expect(refreshes, 3);
    expect((await secrets.readSessionPair(hostPlatform: platform, installId: installId))?.refreshToken,
      'rotated-refresh');
  });

  test('terminal refresh rejection stops background requests and retains recovery metadata',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-refresh-failure-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists())
        await tempDirectory.delete(recursive: true);
    });
    var starts = 0;
    var refreshes = 0;
    var requests = 0;
    final secrets = MemoryAppFirstSessionSecretStore();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        requests++;
        await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/start-trial') {
          starts += 1;
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'access_token': 'expired-access',
              'refresh_token': 'refresh-one',
              'account_id': '42',
              'provisioning': <String, Object?>{
                'status': 'ready',
                'sync_ok': true
              },
            }));
        } else if (request.uri.path == '/api/client/route-policy') {
          request.response
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
        } else if (request.uri.path == '/api/client/profile/managed') {
          request.response.statusCode = HttpStatus.unauthorized;
        } else if (request.uri.path == '/api/client/session/refresh') {
          refreshes += 1;
          request.response
            ..statusCode = HttpStatus.unauthorized
            ..headers.set('X-POKROV-Auth-Error', 'session_identity_changed');
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: secrets,
      delayScheduler: (_) async {},
    );
    await expectLater(
      bootstrapper.resolveManagedProfile(
        hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel,
      ),
      throwsA(
        isA<BootstrapFailure>()
            .having(
              (error) => error.message,
              'message',
              contains('Восстановить вход'),
            )
            .having(
              (error) => error.code,
              'code',
              'session_identity_changed',
            )
            .having((error) => error.sessionRejected, 'definite rejection', isTrue),
      ),
    );
    expect(starts, 1);
    expect(refreshes, 1);
    final file = File('${tempDirectory.path}/app-first-session-windows.json');
    final state = jsonDecode(await file.readAsString()) as Map;
    expect(state['session_token_storage'], 'secure');
    expect(state['account_id'], '42');
    expect(await secrets.readSessionPair(hostPlatform: HostPlatform.windows,
      installId: state['install_id'] as String), isNull);
    final requestsBeforeRecovery = requests;
    final recoveryRequired = throwsA(isA<BootstrapFailure>()
        .having((error) => error.code, 'code', 'device_recovery_required'));
    await expectLater(bootstrapper.fetchClientSubscription(hostPlatform: HostPlatform.windows), recoveryRequired);
    expect(await bootstrapper.reportRuntimeStats(hostPlatform: HostPlatform.windows,
      runtimePhase: 'failed', connected: false), isFalse);
    expect(await bootstrapper.submitReleaseHealthBatch(hostPlatform: HostPlatform.windows,
      batch: const {}, correlationId: '11111111-1111-4111-8111-111111111111'), isFalse);
    await bootstrapper.refreshNetworkContext(hostPlatform: HostPlatform.windows);
    expect(requests, requestsBeforeRecovery, reason: 'a rejected pair is never retried by background work');
  });

  test(
      'materializes a tunnel-ready runtime config from an outbounds-only profile',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-materialize-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        if (request.uri.path == '/api/client/session/start-trial') {
          final decoded = jsonDecode(body) as Map<String, dynamic>;
          expect(decoded['install_id'], isNotEmpty);
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'session': <String, Object?>{
                    'session_token': 'session-token-3',
                    'account_id': '126',
                  },
                  'provisioning': <String, Object?>{
                    'status': 'ready',
                    'sync_ok': true,
                    'managed_manifest': <String, Object?>{
                      'url': '/api/client/profile/managed',
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        if (request.uri.path == '/api/client/route-policy') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{'ok': true}));
          await request.response.close();
          continue;
        }

        if (request.uri.path == '/api/client/profile/managed') {
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode(
                <String, Object?>{
                  'provisioning': <String, Object?>{
                    'status': 'ready',
                    'sync_ok': true,
                  },
                  'profile_revision': 'rev-materialized',
                  'config_format': 'singbox-json',
                  'support_context': <String, Object?>{
                    'reality_tls_fragment': <String, Object?>{
                      'enabled': true,
                      'fragment': true,
                      'record_fragment': true,
                      'fragment_fallback_delay': '250ms',
                    },
                  },
                  'config_payload': <String, Object?>{
                    '_meta': <String, Object?>{
                      'source': 'managed',
                    },
                    'outbounds': <Object?>[
                      <String, Object?>{
                        'type': 'vless',
                        'tag': 'legacy-reality-fallback',
                        'server': 'nl.kiwunaka.space',
                        'server_port': 443,
                        'uuid': 'test-uuid',
                        'tcp_fast_open': true,
                        'tls': <String, Object?>{
                          'enabled': true,
                          'server_name': 'www.cloudflare.com',
                          'reality': <String, Object?>{
                            'enabled': true,
                            'public_key': 'test-public-key',
                            'short_id': '0123456789abcdef',
                          },
                        },
                      },
                    ],
                    'route': <String, Object?>{
                      'rules': <Object?>[
                        <String, Object?>{
                          'rule_set': <String>['geoip-ru'],
                          'outbound': 'direct',
                        },
                        <String, Object?>{
                          'process_name': <String>['steam.exe'],
                          'outbound': 'direct',
                        },
                        <String, Object?>{
                          'ip_is_private': true,
                          'outbound': 'direct',
                        },
                      ],
                    },
                  },
                },
              ),
            );
          await request.response.close();
          continue;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    }());

    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
    );

    final payload = await bootstrapper.resolveManagedProfile(
      hostPlatform: HostPlatform.windows,
      routeMode: RouteMode.fullTunnel,
    );
    final config = jsonDecode(payload.configPayload) as Map<String, dynamic>;
    final inbounds = (config['inbounds'] as List).cast<Map<String, dynamic>>();
    final outbounds =
        (config['outbounds'] as List).cast<Map<String, dynamic>>();
    final realityOutbound = outbounds.singleWhere(
      (outbound) => outbound['tag'] == 'legacy-reality-fallback',
    );
    final realityTls = realityOutbound['tls'] as Map<String, dynamic>;
    final route = config['route'] as Map<String, dynamic>;
    final routeRules = (route['rules'] as List).cast<Map<String, dynamic>>();
    final dns = config['dns'] as Map<String, dynamic>;
    final dnsServers = (dns['servers'] as List).cast<Map<String, dynamic>>();
    final tunInbound =
        inbounds.singleWhere((inbound) => inbound['type'] == 'tun');

    expect(inbounds, hasLength(1));
    expect(payload.disableMemoryLimit, isTrue);
    expect(payload.configPayload, isNot(contains('12334')));
    expect(tunInbound['stack'], 'system');
    expect(tunInbound['address'], isNotEmpty);
    expect(tunInbound.containsKey('inet4_address'), isFalse);
    expect(tunInbound.containsKey('endpoint_independent_nat'), isFalse);
    expect(tunInbound.containsKey('sniff'), isFalse);
    expect(tunInbound.containsKey('domain_strategy'), isFalse);
    expect(inbounds.where((inbound) => inbound['tag'] == 'dns-in'), isEmpty);
    expect(config.containsKey('_meta'), isFalse);
    expect(route['final'], 'select');
    expect(route['auto_detect_interface'], true);
    expect(route.containsKey('override_android_vpn'), isFalse);
    expect(routeRules.first, <String, dynamic>{
      'port': 53,
      'action': 'hijack-dns',
    });
    expect(routeRules[1], <String, dynamic>{'action': 'sniff'});
    expect(
      routeRules.indexWhere((rule) => rule['ip_is_private'] == true),
      greaterThan(1),
    );
    expect(
      routeRules.any((rule) =>
          (rule['rule_set'] as List?)?.contains('geoip-ru') == true &&
          rule['outbound'] == 'direct'),
      isFalse,
    );
    expect(
      routeRules.any((rule) =>
          (rule['process_name'] as List?)?.contains('steam.exe') == true &&
          rule['outbound'] == 'direct'),
      isFalse,
    );
    expect(
      routeRules.any((rule) =>
          rule['ip_is_private'] == true && rule['outbound'] == 'direct'),
      isTrue,
    );
    expect(route['default_domain_resolver'], <String, dynamic>{
      'server': 'dns-direct',
      'strategy': 'ipv4_only',
    });
    expect(dns['final'], 'dns-remote');
    expect(
      dnsServers.singleWhere((server) => server['tag'] == 'dns-remote'),
      containsPair('type', 'tcp'),
    );
    expect(
      dnsServers.singleWhere((server) => server['tag'] == 'dns-direct'),
      containsPair('type', 'udp'),
    );
    expect(
      outbounds.where((outbound) => outbound['type'] == 'dns'),
      isEmpty,
    );
    expect(
      outbounds.singleWhere((outbound) => outbound['type'] == 'urltest'),
      containsPair('interrupt_exist_connections', false),
    );
    expect(
      outbounds.singleWhere((outbound) => outbound['tag'] == route['final']),
      containsPair('interrupt_exist_connections', true),
    );
    expect(realityTls['fragment'], true);
    expect(realityTls['record_fragment'], true);
    expect(realityTls['fragment_fallback_delay'], '250ms');
    expect(realityOutbound['tcp_fast_open'], false);
  });

  test('client update discovery is anonymous and defaults to stable', () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-public-update-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    var starts = 0;
    String? authorization;
    Uri? requestUri;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(() async {
      await for (final request in server) {
        if (request.uri.path == '/api/client/session/start-trial') {
          starts += 1;
          request.response.statusCode = HttpStatus.internalServerError;
        } else if (request.uri.path == '/api/public/client-apps') {
          requestUri = request.uri;
          authorization =
              request.headers.value(HttpHeaders.authorizationHeader);
          request.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(<String, Object?>{
              'android': <String, Object?>{
                'version': '1.0.6',
                'update': <String, Object?>{
                  'platform': 'android',
                  'channel': 'stable',
                  'latest_version': '1.0.6',
                  'update_policy': 'recommended',
                  'url':
                      'https://github.com/Kiwunaka/pokrov/releases/download/v1.0.6/pokrov-android-arm64-v8a.apk',
                },
              },
              'windows': <String, Object?>{},
              'update_check': <String, Object?>{'mode': 'prompt'},
            }));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      androidAbiResolver: (_) async => 'x86_64',
      maxRequestAttempts: 1,
    );

    final metadata = await bootstrapper.fetchClientApps(
      hostPlatform: HostPlatform.android,
      currentVersion: '1.0.5',
    );

    expect(metadata.android.update.latestVersion, '1.0.6');
    expect(metadata.android.update.channel, 'stable');
    expect(requestUri?.queryParameters['channel'], 'stable');
    expect(requestUri?.queryParameters['current_version'], '1.0.5');
    expect(requestUri?.queryParameters['android_abi'], 'x86_64');
    expect(authorization, isNull);
    expect(starts, 0);
    expect(
      File('${tempDirectory.path}${Platform.pathSeparator}'
              'app-first-session-android.json')
          .existsSync(),
      isFalse,
    );
  });

  test(
      'rejects a hostile persisted managed manifest before authorized requests',
      () async {
    final tempDirectory = await Directory.systemTemp.createTemp(
      'pokrov-bootstrap-persisted-managed-path-test-',
    );
    addTearDown(() async {
      if (await tempDirectory.exists()) {
        await tempDirectory.delete(recursive: true);
      }
    });
    const installId = 'hostile-persisted-managed-path';
    await File(
      '${tempDirectory.path}${Platform.pathSeparator}'
      'app-first-session-windows.json',
    ).writeAsString(jsonEncode(<String, Object?>{
      'install_id': installId,
      'session_token_storage': 'secure',
      'managed_manifest_path': 'https://untrusted.invalid/profile',
      'profile_revision': '',
    }));
    final secretStore = MemoryAppFirstSessionSecretStore();
    await secretStore.writeSessionPair(
      hostPlatform: HostPlatform.windows,
      installId: installId,
      pair: const AppFirstSessionCredentials(
        accessToken: 'persisted-access',
        refreshToken: 'persisted-refresh',
      ),
    );
    var requests = 0;
    var authorizedRequests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    unawaited(() async {
      await for (final request in server) {
        requests += 1;
        if ((request.headers.value(HttpHeaders.authorizationHeader) ?? '')
            .isNotEmpty) {
          authorizedRequests += 1;
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => tempDirectory,
      sessionSecretStore: secretStore,
    );

    await expectLater(
      bootstrapper.resolveManagedProfile(
        hostPlatform: HostPlatform.windows,
        routeMode: RouteMode.fullTunnel,
      ),
      throwsA(isA<BootstrapFailure>()
        .having((error) => error.message, 'user action', contains('Обнови доступ'))
        .having((error) => error.apiFailureKind, 'safe reason', 'managed_path_invalid')
        .having((error) => error.httpStatusForDiagnostics, 'no HTTP response', isNull)),
    );
    expect(requests, 0);
    expect(authorizedRequests, 0);
  });

}
