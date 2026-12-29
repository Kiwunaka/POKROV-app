import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

const _sensitiveRuntimeDetail =
    'vless://9f4a4b2c-7e10-4e9b-9df3-1a2b3c4d5e6f@203.0.113.17:443?token=runtime-test-token';

void _expectNoSensitiveRuntimeDetail(String value) {
  expect(value, isNot(contains('vless://')));
  expect(value, isNot(contains('203.0.113.17:443')));
  expect(value, isNot(contains('9f4a4b2c-7e10-4e9b-9df3-1a2b3c4d5e6f')));
  expect(value, isNot(contains('runtime-test-token')));
}

String _coreCapabilityDescriptor({
  int schemaVersion = 1,
  int desktopAbi = 2,
  int eventAbi = 1,
  Set<String> capabilities = CoreRuntimeCompatibility.supportedCapabilities,
  Set<String> lifecycleEvents =
      CoreRuntimeCompatibility.supportedLifecycleEvents,
}) {
  return jsonEncode(<String, Object?>{
    'schema_version': schemaVersion,
    'desktop_abi': desktopAbi,
    'event_abi': eventAbi,
    'capabilities': capabilities.toList()..sort(),
    'lifecycle_events': lifecycleEvents.toList(),
  });
}

class _FakeDesktopBindings implements DesktopRuntimeBindings {
  _FakeDesktopBindings({
    this.setupResult = '',
  });

  int setupCalls = 0;
  int startCalls = 0;
  int stopCalls = 0;
  int secureFileCalls = 0;
  final String setupResult;

  @override
  String secureFile(String path) {
    secureFileCalls += 1;
    return '';
  }

  @override
  String setup({
    required String baseDir,
    required String workingDir,
    required String tempDir,
    required int statusPort,
    required bool debug,
  }) {
    setupCalls += 1;
    return setupResult;
  }

  @override
  String start({
    required String configPath,
    required bool disableMemoryLimit,
  }) {
    startCalls += 1;
    return '';
  }

  @override
  String stop() {
    stopCalls += 1;
    return '';
  }
}

RuntimeSnapshot _runningSnapshot({
  required HostPlatform hostPlatform,
  bool? coreEgressValidated,
  String? effectiveProfileRevision,
}) {
  return RuntimeSnapshot(
    hostPlatform: hostPlatform,
    lane: hostPlatform == HostPlatform.windows
        ? RuntimeLane.desktopFfi
        : RuntimeLane.mobileArtifact,
    phase: RuntimePhase.running,
    artifactDirectory: '/host/runtime',
    coreBinaryPath: '/host/runtime/pokrov-core',
    helperBinaryPath: null,
    stagedConfigPath: '/host/runtime/pokrov-seed-runtime.json',
    supportsLiveConnect: true,
    canInitialize: true,
    canConnect: true,
    message: 'Runtime service is running.',
    hostHealth: RuntimeHostHealth.healthy,
    dnsState: RuntimeDiagnosticState.healthy,
    uplinkState: RuntimeDiagnosticState.healthy,
    dnsReady: true,
    coreEgressValidated: coreEgressValidated,
    effectiveProfileSource: effectiveProfileRevision == null
        ? null
        : RuntimeProfileSource(
            revision: effectiveProfileRevision,
            origin: RuntimeProfileSourceOrigin.managedManifest,
          ),
  );
}

void main() {
  test('speed test accepts only complete positive measurements from the active native profile', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.android);
    final profile = List.filled(64, 'a').join();
    var response = '{"latency_ms":23.5,"download_mbps":12,"upload_mbps":5}';
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'runtimeEngine.connectionSpeedTest');
      expect(call.arguments, {'profileDigest': profile});
      return response;
    });
    final result = await engine.measureConnectionSpeed(profile);
    expect(result?.latencyMs, 23.5);
    expect(result?.downloadMbps, 12);
    expect(result?.uploadMbps, 5);

    response = '{"latency_ms":23.5,"download_mbps":12}';
    expect(await engine.measureConnectionSpeed(profile), isNull);
  });

  for (final (transport, mode) in [
    (WarpRuntimeTransport.psiphon, 'proxy_over_warp'),
    (WarpRuntimeTransport.masqueH2, 'proxy_over_warp'),
    (WarpRuntimeTransport.masqueH2, 'warp_over_proxy'),
  ]) {
    test('desktop materializes ${transport.name} $mode with the intended chain and protected DNS', () async {
      final root = await Directory.systemTemp.createTemp('pokrov-helper-test-');
      addTearDown(() async { if (await root.exists()) await root.delete(recursive: true); });
      final platform = Directory(p.join(root.path, 'windows'))..createSync(recursive: true);
      File(p.join(platform.path, 'pokrov-core.dll')).writeAsStringSync('stub');
      final engine = DesktopRuntimeEngine(hostPlatform: HostPlatform.windows,
          assetRootOverride: root.path, connectivityProbe: () async => null,
          bindingsLoader: (_) => _FakeDesktopBindings());
      final staged = await engine.stageManagedProfile(ManagedProfilePayload(
        profileName: 'connection-helper', materializedForRuntime: true, routeMode: RouteMode.fullTunnel,
        warpPolicy: WarpRuntimePolicy.clientLocalDefault.withTransport(transport).withUserConsent(true).copyWith(mode: mode),
        configPayload: jsonEncode({
          'outbounds': [
            {'type': 'selector', 'tag': 'proxy', 'outbounds': ['node'], 'default': 'node'},
            {'type': 'vless', 'tag': 'node', 'server': 'node.example', 'server_port': 443},
            {'type': 'vless', 'tag': 'pokrov-youtube-boost-bridge', 'server': 'bridge.example', 'server_port': 443},
            {'type': 'vless', 'tag': 'pokrov-youtube-boost', 'server': 'boost.example', 'server_port': 443,
              'detour': 'pokrov-youtube-boost-bridge'},
            {'type': 'pokrov-youtube', 'tag': 'pokrov-youtube',
              'outbounds': ['pokrov-youtube-boost', mode == 'warp_over_proxy' ? 'pokrov-warp' : 'node']},
            {'type': 'direct', 'tag': 'direct'},
          ],
          'route': {'final': 'proxy', 'rules': [
            {'domain_suffix': ['youtube.com'], 'outbound': 'pokrov-youtube'},
          ]},
          'dns': {'servers': [{'tag': 'remote', 'address': 'tcp://1.1.1.1', 'detour': 'proxy'}]},
        }),
      ));
      await engine.connect();
      addTearDown(engine.disconnect);
      final config = jsonDecode(await File(staged.stagedConfigPath!).readAsString()) as Map;
      final outbounds = (config['outbounds'] as List).cast<Map>();
      final dnsServers = (config['dns']['servers'] as List).cast<Map>();
      final remoteDns = dnsServers.singleWhere((value) => value['tag'] == 'remote');
      final youtube = outbounds.singleWhere((value) => value['type'] == 'pokrov-youtube');
      expect(youtube.containsKey('detour'), isFalse);
      expect(youtube['outbounds'], ['pokrov-youtube-boost', mode == 'warp_over_proxy' ? 'pokrov-warp' : 'node']);
      expect(config['route']['rules'].single['outbound'], 'pokrov-youtube');
      expect(config['route']['final'], mode == 'warp_over_proxy' ? 'pokrov-warp' : 'proxy');
      expect(outbounds.singleWhere((value) => value['tag'] == 'pokrov-youtube-boost')['detour'],
          'pokrov-youtube-boost-bridge');
      expect(outbounds.singleWhere((value) => value['tag'] == 'pokrov-youtube-boost-bridge')['detour'],
          mode == 'proxy_over_warp' ? 'pokrov-warp' : null);
      if (transport == WarpRuntimeTransport.psiphon) {
        final helper = outbounds.singleWhere((value) => value['type'] == 'psiphon');
        expect(helper.containsKey('detour'), isFalse);
        expect(outbounds.singleWhere((value) => value['tag'] == 'node')['detour'], helper['tag']);
        expect(remoteDns['detour'], 'proxy');
        expect(helper['domain_resolver']['server'], 'pokrov-helper-bootstrap');
        expect(config['endpoints'], isEmpty);
      } else {
        final helper = (config['endpoints'] as List).single as Map;
        expect(helper['mode'], 'masque_h2');
        if (mode == 'proxy_over_warp') {
          expect(helper.containsKey('detour'), isFalse);
          expect((helper['profile'] as Map).containsKey('detour'), isFalse);
          expect(outbounds.singleWhere((value) => value['tag'] == 'node')['detour'], helper['tag']);
          expect(remoteDns['detour'], 'proxy');
          expect(helper['domain_resolver']['server'], 'pokrov-helper-bootstrap');
        } else {
          expect(helper['detour'], 'proxy');
          expect(remoteDns['detour'], helper['tag']);
          expect(helper.containsKey('domain_resolver'), isFalse);
        }
      }
      if (mode == 'proxy_over_warp') {
        final bootstrap = dnsServers.singleWhere((value) => value['tag'] == 'pokrov-helper-bootstrap');
        expect(bootstrap['type'], 'https');
        expect(bootstrap['server'], '1.1.1.1');
        expect(bootstrap.containsKey('detour'), isFalse);
      }
    });
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  test('desktop ABI 2 negotiates the exact capability and event contract', () {
    final decision = CoreRuntimeCompatibility.negotiate(
      desktopAbi: 2,
      descriptorJson: _coreCapabilityDescriptor(),
    );

    expect(decision.mode, CoreRuntimeCompatibilityMode.negotiated);
    expect(decision.contract?.schemaVersion, 1);
    expect(decision.contract?.eventAbi, 1);
    expect(
      decision.contract?.lifecycleEvents,
      CoreRuntimeCompatibility.supportedLifecycleEvents,
    );
    expect(
      RuntimeLifecycleEventType.values.map((event) => event.wireName).toSet(),
      CoreRuntimeCompatibility.supportedLifecycleEvents,
    );
  });

  test('desktop ABI negotiation fails closed on future contract versions', () {
    expect(
      () => CoreRuntimeCompatibility.negotiate(
        desktopAbi: 3,
        descriptorJson: _coreCapabilityDescriptor(desktopAbi: 3),
      ),
      throwsA(isA<UnsupportedError>()),
    );
    expect(
      () => CoreRuntimeCompatibility.negotiate(
        desktopAbi: 2,
        descriptorJson: _coreCapabilityDescriptor(schemaVersion: 2),
      ),
      throwsA(isA<UnsupportedError>()),
    );
    expect(
      () => CoreRuntimeCompatibility.negotiate(
        desktopAbi: 2,
        descriptorJson: _coreCapabilityDescriptor(eventAbi: 2),
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test(
      'desktop ABI negotiation rejects missing capabilities and unknown events',
      () {
    expect(
      () => CoreRuntimeCompatibility.negotiate(
        desktopAbi: 2,
        descriptorJson: _coreCapabilityDescriptor(
          capabilities: <String>{
            ...CoreRuntimeCompatibility.supportedCapabilities,
          }..remove('secure_profile_file'),
        ),
      ),
      throwsA(isA<UnsupportedError>()),
    );
    expect(
      () => CoreRuntimeCompatibility.negotiate(
        desktopAbi: 2,
        descriptorJson: _coreCapabilityDescriptor(
          lifecycleEvents: <String>{
            ...CoreRuntimeCompatibility.supportedLifecycleEvents,
            'future_unknown_event',
          },
        ),
      ),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('parses the managed-profile free access contract conservatively', () {
    final pending = FreeProfileAccess.tryParse(
      access: <String, Object?>{
        'access_state': 'free_monthly',
        'soft_mode_active': false,
        'free_profile_state': 'soft_transition_pending',
        'free_profile_active_role': 'free_standard',
        'free_profile_job_id': 81,
      },
      freeCaps: <String, Object?>{
        'transition_state': 'soft_transition_pending',
        'active_role': 'free_standard',
        'provisioning_job_id': 81,
      },
    );
    expect(pending?.isPending, isTrue);
    expect(pending?.isFreeAccess, isTrue);
    expect(pending?.provisioningJobId, 81);

    final soft = FreeProfileAccess.tryParse(
      access: <String, Object?>{
        'access_state': 'free_soft_mode',
        'soft_mode_active': true,
        'free_profile_state': 'soft_active',
        'free_profile_active_role': 'free_soft',
      },
      freeCaps: <String, Object?>{
        'transition_state': 'soft_active',
        'active_role': 'free_soft',
      },
    );
    expect(soft?.isConfirmedSoftMode, isTrue);

    final freeError = FreeProfileAccess.tryParse(
      access: <String, Object?>{
        'access_state': 'free_monthly',
        'free_profile_state': 'error',
      },
    );
    expect(freeError?.hasRecoverableError, isTrue);

    final paidWithOldFreeError = FreeProfileAccess.tryParse(
      access: <String, Object?>{
        'access_state': 'paid_unlimited',
        'free_profile_state': 'error',
      },
      freeCaps: <String, Object?>{
        'transition_state': 'error',
        'error_code': 'target_traffic_reset_failed',
      },
    );
    expect(paidWithOldFreeError?.hasRecoverableError, isFalse);
    expect(paidWithOldFreeError?.needsConservativePresentation, isFalse);

    final mismatch = FreeProfileAccess.tryParse(
      access: <String, Object?>{
        'access_state': 'free_monthly',
        'free_profile_state': 'standard',
      },
      freeCaps: <String, Object?>{
        'transition_state': 'soft_active',
      },
    );
    expect(mismatch?.needsConservativePresentation, isTrue);

    final unknown = FreeProfileAccess.tryParse(
      access: <String, Object?>{'access_state': 'future_access_state'},
      freeCaps: <String, Object?>{'transition_state': 'future_transition'},
    );
    expect(unknown?.needsConservativePresentation, isTrue);
  });

  test('clean health requires DNS and selected-outbound egress proof', () {
    final pending = _runningSnapshot(
      hostPlatform: HostPlatform.android,
    );
    final failed = _runningSnapshot(
      hostPlatform: HostPlatform.android,
      coreEgressValidated: false,
    );
    final validated = _runningSnapshot(
      hostPlatform: HostPlatform.android,
      coreEgressValidated: true,
    );
    final windows = _runningSnapshot(
      hostPlatform: HostPlatform.windows,
      coreEgressValidated: true,
    );
    final windowsWithoutProof =
        _runningSnapshot(hostPlatform: HostPlatform.windows);
    final explicitDnsFailure = RuntimeSnapshot(
      hostPlatform: HostPlatform.windows,
      lane: RuntimeLane.desktopFfi,
      phase: RuntimePhase.running,
      artifactDirectory: '/host/runtime',
      coreBinaryPath: '/host/runtime/pokrov-core',
      helperBinaryPath: null,
      stagedConfigPath: '/host/runtime/pokrov-seed-runtime.json',
      supportsLiveConnect: true,
      canInitialize: true,
      canConnect: true,
      message: 'Runtime service is running.',
      hostHealth: RuntimeHostHealth.healthy,
      dnsState: RuntimeDiagnosticState.healthy,
      uplinkState: RuntimeDiagnosticState.healthy,
      dnsReady: false,
      coreEgressValidated: true,
    );

    expect(pending.isCoreEgressValidationPending, isTrue);
    expect(pending.hasDegradedHostDiagnostics, isFalse);
    expect(pending.isCleanlyHealthy, isFalse);
    expect(pending.phaseLabel, 'Проверяем выход через VPN');

    expect(failed.hasCoreEgressValidationFailure, isTrue);
    expect(failed.hasDegradedHostDiagnostics, isTrue);
    expect(failed.isCleanlyHealthy, isFalse);
    expect(failed.phaseLabel, 'Подключено с предупреждением');

    expect(validated.isCleanlyHealthy, isTrue);
    expect(validated.phaseLabel, 'Подключено');

    expect(windows.requiresCoreEgressValidation, isFalse);
    expect(windows.isCleanlyHealthy, isTrue);
    expect(windows.phaseLabel, 'Подключено');
    expect(windowsWithoutProof.isCleanlyHealthy, isFalse);
    expect(windowsWithoutProof.phaseLabel, 'Проверяем выход через VPN');
    expect(explicitDnsFailure.isCleanlyHealthy, isFalse);
    expect(explicitDnsFailure.phaseLabel, 'Подключено с предупреждением');
  });

  test('mobile lane uses a native host bridge to initialize and stage profiles',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    String? stagedConfigPath;
    Map<Object?, Object?>? stagedArguments;
    final profileDigest = 'a'.padLeft(64, 'a');
    final leaseId = 'b'.padLeft(32, 'b');
    final selection = <String, Object?>{
      'service_id': 'gemini', 'lease_id': leaseId, 'selection_index': 0,
      'state': 'gateway', 'available': true,
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'runtimeEngine.readSmartAccessLeases':
          expect((call.arguments as Map)['profileDigest'], profileDigest);
          return <String, Object?>{
            'schema': 1, 'profileDigest': profileDigest,
            'leaseIdsJson': jsonEncode({
              'schema': 1, 'lease_ids': [leaseId], 'selections': [selection],
            }),
          };
        case 'runtimeEngine.snapshot':
          return <String, Object?>{
            'phase': 'artifactReady',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': false,
            'message': 'Host bridge ready.',
          };
        case 'runtimeEngine.initialize':
          return <String, Object?>{
            'phase': 'initialized',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': false,
            'message': 'Runtime bootstrap completed on the host bridge.',
          };
        case 'runtimeEngine.stageManagedProfile':
          final arguments = Map<Object?, Object?>.from(call.arguments as Map);
          stagedArguments = arguments;
          stagedConfigPath = '/host/runtime/${arguments['profileName']}.json';
          return <String, Object?>{
            'phase': 'configStaged',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'stagedConfigPath': stagedConfigPath,
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': false,
            'message': 'Managed profile staged on the host bridge.',
          };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final engine = createRuntimeEngine(hostPlatform: HostPlatform.android);

    final initialized = await engine.initialize();
    final staged = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'android-seed',
        configPayload:
            '{"outbounds":[{"type":"vless","tag":"node"},{"type":"selector","tag":"proxy","outbounds":["node"]},{"type":"direct","tag":"direct"}],"route":{"final":"proxy"}}',
        materializedForRuntime: true,
        quickSettingsEligible: true,
        warpPolicy: WarpRuntimePolicy(
          enabled: true,
          runtimeReady: true,
          userConsented: true,
          state: 'consented',
          mode: 'warp_over_proxy',
          source: 'client_local',
          id: 'android-warp',
        ),
      ),
    );

    expect(initialized.phase, RuntimePhase.initialized);
    expect(initialized.supportsLiveConnect, isTrue);
    expect(staged.phase, RuntimePhase.configStaged);
    expect(staged.stagedConfigPath, stagedConfigPath);
    expect(staged.message, 'Настройки POKROV готовы.');
    expect(stagedArguments?['runtimeOptionsJson'], isNull);
    expect(stagedArguments?['quickSettingsEligible'], isTrue);
    expect(stagedArguments?['coreEgressProbeRequired'], isTrue);
    final config = jsonDecode(stagedArguments?['configPayload']! as String)
        as Map<String, dynamic>;
    final endpoints = config['endpoints'] as List<dynamic>;
    final warp = endpoints.single as Map<String, dynamic>;
    expect(warp['type'], 'warp');
    expect(warp['unique_identifier'], 'android-warp');
    expect(warp['detour'], 'proxy');
    final node =
        (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
    expect(node['detour'], isNull);
    expect((config['route'] as Map<String, dynamic>)['final'], 'pokrov-warp');

    final control = engine as RuntimeSmartAccessBackgroundControl;
    expect((await control.readSmartAccessLeases(profileDigest))
        .selections['gemini']!.readiness, isNull);
    selection['readiness'] = null;
    expect((await control.readSmartAccessLeases(profileDigest))
        .selections['gemini']!.readiness, isNull);
    final stages = <Map<String, Object?>>[
      for (final stage in ['resolver', 'dns', 'tls'])
        {'stage': stage, 'result': 'pass', 'observed_at_ms': 1010,
         'duration_ms': 0},
    ];
    final readiness = <String, Object?>{
      'probe_id': 7, 'lease_id': leaseId, 'started_at_ms': 1000,
      'completed_at_ms': 1020, 'status': 'pass', 'stages': stages,
      'fallback_guard_closed': false,
    };
    selection['readiness'] = readiness;
    readiness['completed_at_ms'] = null;
    readiness['status'] = 'pending';
    readiness['stages'] = [stages.first];
    expect((await control.readSmartAccessLeases(profileDigest))
        .selections['gemini']!.readiness!.hasCompletedStagePasses, isFalse);
    readiness['completed_at_ms'] = 1020;
    readiness['status'] = 'pass';
    readiness['stages'] = stages;
    var observed = (await control.readSmartAccessLeases(profileDigest))
        .selections['gemini']!.readiness!;
    expect(observed.hasCompletedStagePasses, isTrue);
    expect(observed.probeId, 7);
    expect(observed.leaseId, leaseId);
    expect(observed.stages.map((stage) => stage.stage), ['resolver', 'dns', 'tls']);
    expect(observed.stages.last.durationMs, 0);

    stages.removeLast();
    await expectLater(control.readSmartAccessLeases(profileDigest), throwsStateError);
    stages.last['result'] = 'failure';
    stages.last['reason'] = 'dns_lookup';
    readiness['status'] = 'failure';
    readiness['fallback_guard_closed'] = true;
    observed = (await control.readSmartAccessLeases(profileDigest))
        .selections['gemini']!.readiness!;
    expect(observed.hasCompletedStagePasses, isFalse);
    expect(observed.stages.last.reason, 'dns_lookup');
    expect(observed.fallbackGuardClosed, isTrue);

    stages.first['result'] = 'failure';
    stages.last.remove('reason');
    for (final reason in const ['doh_dial', 'doh_tls', 'doh_http_exchange', 'doh_http_status']) {
      stages.first['reason'] = reason;
      observed = (await control.readSmartAccessLeases(profileDigest))
          .selections['gemini']!.readiness!;
      expect(observed.stages.first.reason, reason);
      expect(observed.hasCompletedStagePasses, isFalse);
    }
    stages.first['result'] = 'pass';
    stages.first.remove('reason');
    stages.last['reason'] = 'unknown_sensitive_reason';
    await expectLater(control.readSmartAccessLeases(profileDigest), throwsStateError);
    stages.last['reason'] = 'dns_lookup';
    readiness['unknown_field'] = 'sensitive';
    await expectLater(control.readSmartAccessLeases(profileDigest), throwsStateError);
  });

  test('Android and Windows recovery channel sends only material for the acknowledged profile and route scope', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final digest = 'a' * 64;
    final offers = <Map>[];
    Map? staged;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.stageManagedProfile') {
        staged = jsonDecode(call.arguments['configPayload'] as String) as Map;
        return {'phase': 'configStaged', 'stagedProfileDigest': digest, 'supportsLiveConnect': true,
          'stagedConfigPath': '/host/runtime/managed.json', 'canConnect': true};
      }
      if (call.method == 'runtimeEngine.configureRecoveryProfiles' ||
          call.method == 'runtimeEngine.configureRecoveryAccess') {
        offers.add(call.arguments as Map);
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.android);
    final until = DateTime.utc(2030);
    final payload = ManagedProfilePayload(profileName: 'fixture', resolvedNodeCode: 'de',
        configPayload: '{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"socks","tag":"node"}],"route":{"final":"node"}}',
        lanScopeVersion: 1, recoveryUntil: until, materializedForRuntime: true);
    await engine.stageManagedProfile(payload);
    await engine.configureRecoveryProfiles('b' * 64, [payload], until);
    expect(offers, isEmpty);
    await engine.configureRecoveryProfiles(digest, [
      payload.copyWith(routeMode: RouteMode.selectedApps),
      payload.copyWith(coreEgressProbeRequired: false),
      payload.copyWith(resolvedNodeCode: 'de2'),
    ], until);
    final offer = offers.single;
    expect(offer['digest'], digest);
    final reserve = (offer['profiles'] as List).single as Map;
    expect(reserve['node'], 'de2');
    expect(reserve['until'], until.millisecondsSinceEpoch);
    expect((jsonDecode(reserve['config'] as String) as Map)['route']['final'], 'node');
    final grant = RuntimeProfileGrant(capability: 'synthetic', until: until, accessState: 'active',
        country: 'DE', node: '', clientRelease: 'qa', coreRelease: '', features: 'singbox_vless_v1');
    await engine.configureRecoveryAccess('b' * 64, grant);
    expect(offers, hasLength(1));
    await engine.configureRecoveryAccess(digest, grant);
    expect(offers.last.keys, unorderedEquals(['digest', 'capability', 'until', 'accessState',
        'country', 'node', 'clientRelease', 'coreRelease', 'features']));
    expect(offers.last['digest'], digest);
    expect(offers.last['country'], 'DE');

    final windows = MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.windows);
    await windows.stageManagedProfile(payload);
    await windows.configureRecoveryProfiles(digest, [
      payload.copyWith(routeMode: RouteMode.selectedApps),
      payload.copyWith(resolvedNodeCode: 'de2', configPayload: payload.configPayload.replaceAll('node', 'резерв')),
    ], until);
    final bundle = offers.last['bundle'] as String;
    final bytes = utf8.encode(bundle);
    var offset = 0;
    String line() {
      final end = bytes.indexOf(10, offset);
      final text = utf8.decode(bytes.sublist(offset, end));
      offset = end + 1;
      return text;
    }
    expect(line(), digest);
    for (final tag in ['node', 'резерв']) {
      if (tag != 'node') expect(line(), isEmpty);
      expect(line(), tag == 'node' ? '@de' : '@de2');
      expect(int.parse(line()), until.millisecondsSinceEpoch);
      final length = int.parse(line());
      final config = jsonDecode(utf8.decode(bytes.sublist(offset + 2, offset + length))) as Map;
      expect((config['route'] as Map)['final'], tag);
      expect((config['inbounds'] as List).single['interface_name'], 'POKROV');
      offset += length;
    }
    expect(offset, bytes.length);
    await windows.configureRecoveryAccess(digest, grant);
    final fields = (offers.last['grant'] as String).split('\n');
    expect(fields.length, 10);
    expect(fields.last, 'de');
    expect(fields.first, digest);
    expect(fields[4], 'DE');
    for (final host in [engine, windows]) {
      final remote = payload.copyWith(configPayload: jsonEncode({
        ...jsonDecode(payload.configPayload) as Map,
        '_meta': {'kill_switch': false, 'lan_subnets': ['10.0.0.0/8']},
      }));
      await host.stageManagedProfile(remote);
      expect(staged?['_meta']?['kill_switch'], isNull);
      expect(staged?['_meta']?['lan_subnets'], isNull);
      await host.stageManagedProfile(remote.copyWith(lanSubnets: const ['192.168.3.0/24']));
      expect(staged?['_meta']?['lan_subnets'], identical(host, windows) ? ['192.168.3.0/24'] : null);
      await host.stageManagedProfile(payload.copyWith(killSwitch: false));
      expect(staged?['_meta']?['kill_switch'], isFalse);
    }
  });

  test('mobile lane forwards materialized runtime configs without re-parsing',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    Map<Object?, Object?>? stagedArguments;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'runtimeEngine.stageManagedProfile':
          stagedArguments = Map<Object?, Object?>.from(call.arguments as Map);
          return <String, Object?>{
            'phase': 'configStaged',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'stagedConfigPath': '/host/runtime/materialized.json',
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': true,
            'message': 'Managed profile staged on the host bridge.',
          };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final engine = createRuntimeEngine(hostPlatform: HostPlatform.android);

    await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'materialized',
        configPayload:
            '{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[{"ip_is_private":true,"outbound":"direct"},{"protocol":"dns","action":"hijack-dns"}],"final":"direct"},"experimental":{"cache_file":{"enabled":true}},"_meta":{"title":"display only","local_dpi":{"catalog_envelope":"original signed bytes"},"runtime_variant_probe":{"group_tag":"probe","mappings":[{"id":"direct","outbound_tag":"direct"}]}}}',
        materializedForRuntime: true,
        coreEgressProbeRequired: false,
      ),
    );

    expect(stagedArguments?['materializedForRuntime'], isTrue);
    expect(stagedArguments?['quickSettingsEligible'], isFalse);
    expect(stagedArguments?['coreEgressProbeRequired'], isFalse);
    expect(stagedArguments?['runtimeOptionsJson'], isNull);
    expect(stagedArguments?['configPayload'], isA<String>());
    final stagedConfig =
        jsonDecode(stagedArguments?['configPayload']! as String)
            as Map<String, dynamic>;
    expect(stagedConfig['_meta'], <String, dynamic>{
      'local_dpi': <String, dynamic>{'catalog_envelope': 'original signed bytes'},
      'runtime_variant_probe': <String, dynamic>{
        'group_tag': 'probe',
        'mappings': <Map<String, String>>[
          <String, String>{'id': 'direct', 'outbound_tag': 'direct'},
        ],
      },
    });
    expect(stagedConfig, isNot(contains('experimental')));
    final route = stagedConfig['route'] as Map<String, dynamic>;
    final rules = (route['rules'] as List).cast<Map<String, dynamic>>();
    expect(rules.first, <String, dynamic>{
      'port': 53,
      'action': 'hijack-dns',
    });
    expect(rules[1]['ip_is_private'], isTrue);
  });

  test('mobile invalidation removes the reusable host profile before restaging',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'runtimeEngine.stageManagedProfile':
          return <String, Object?>{
            'phase': 'configStaged',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'stagedConfigPath': '/host/runtime/managed.json',
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': true,
            'message': 'Managed profile staged.',
          };
        case 'runtimeEngine.invalidateManagedProfile':
          return <String, Object?>{
            'phase': 'initialized',
            'artifactDirectory': '/host/runtime',
            'coreBinaryPath': '/host/runtime/pokrov-core.aar',
            'supportsLiveConnect': true,
            'canInitialize': true,
            'canConnect': false,
            'message': 'Reusable profile invalidated.',
          };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final engine = createRuntimeEngine(hostPlatform: HostPlatform.android);
    await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'managed',
        configPayload:
            '{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}',
        materializedForRuntime: true,
      ),
    );
    final invalidated = await engine.invalidateManagedProfile();

    expect(
      calls,
      containsAllInOrder(const <String>[
        'runtimeEngine.stageManagedProfile',
        'runtimeEngine.invalidateManagedProfile',
      ]),
    );
    expect(invalidated.stagedConfigPath, isNull);
    expect(invalidated.canConnect, isFalse);
  });

  test('Native client directory gates helper selection without rewriting the Core inventory', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final inventory = jsonEncode({'schema': 1,
      'features': ['pokrov_bitrix_board_hy2_v1', 'pokrov_room_hy2_v1', 'singbox_vless_v1', 'slipstream_vless_v1']});
    final response = <String, Object?>{
      'phase': 'initialized', 'transportCapabilitiesJson': inventory,
    };
    messenger.setMockMethodCallHandler(channel, (call) async => response);
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.android);
    final unavailable = await engine.snapshot();
    expect(unavailable.slipstreamClientReady, isFalse);
    expect(unavailable.availableTransportFeatures, {RuntimeTransportFeature.vless});
    expect(unavailable.transportCapabilities?.canonicalJson, inventory);
    response['slipstreamClientReady'] = true;
    final ready = await engine.snapshot();
    expect(ready.availableTransportFeatures, contains(RuntimeTransportFeature.slipstreamVless));
    expect(ready.availableTransportFeatures, contains(RuntimeTransportFeature.roomHy2));
    expect(ready.availableTransportFeatures, contains(RuntimeTransportFeature.bitrixBoardHy2));
    expect(ready.transportCapabilities?.canonicalJson, inventory);
    expect(unavailable.hasSameStateAs(ready), isFalse);
  });

  test('Windows temporary country requires a proven matching service profile', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final response = <String, Object?>{
      'phase': 'running', 'hostHealth': 'healthy', 'dnsState': 'healthy',
      'uplinkState': 'healthy', 'dnsReady': true, 'coreEgressValidated': true, 'temporaryCountry': 'DE',
      'stagedProfileDigest': 'a' * 64, 'effectiveProfileDigest': 'a' * 64,
      'profileIdentityOrigin': 'windows_service_stage_request_sha256',
    };
    messenger.setMockMethodCallHandler(channel, (call) async => response);
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
    expect((await engine.snapshot()).temporaryCountry, 'DE');
    response['effectiveProfileDigest'] = 'b' * 64;
    expect((await engine.snapshot()).temporaryCountry, isNull);
    response['effectiveProfileDigest'] = 'a' * 64;
    response['coreEgressValidated'] = false;
    expect((await engine.snapshot()).temporaryCountry, isNull);
  });

  test('Android proof follows native egress completion without renewal by polling', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final firstTime = DateTime.now().toUtc().subtract(const Duration(minutes: 1));
    final response = <String, Object?>{
      'phase': 'running', 'hostHealth': 'healthy', 'dnsState': 'healthy',
      'uplinkState': 'healthy', 'dns_ready': true, 'core_egress_validated': true,
      'stagedProfileDigest': 'a' * 64, 'effectiveProfileDigest': 'a' * 64,
      'coreEgressValidatedAt': firstTime.toIso8601String(),
    };
    messenger.setMockMethodCallHandler(channel, (call) async => response);
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.android);
    final first = await engine.snapshot();
    expect(first.proofObservedAt, firstTime, reason: 'cold attach uses the real native completion time');
    expect((await engine.snapshot()).proofObservedAt, firstTime,
        reason: 'an unchanged healthy snapshot is not a new egress check');
    final nextTime = DateTime.now().toUtc().subtract(const Duration(seconds: 1));
    response['coreEgressValidatedAt'] = nextTime.toIso8601String();
    final renewed = await engine.snapshot();
    expect(renewed.proofObservedAt, nextTime);
    expect(first.hasSameStateAs(renewed), isFalse);
    response.remove('coreEgressValidatedAt');
    expect((await engine.snapshot()).proofObservedAt, isNull);
    response['coreEgressValidatedAt'] = DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String();
    expect((await engine.snapshot()).proofObservedAt, isNull);
    response['coreEgressValidatedAt'] = nextTime.toIso8601String();
    response['core_egress_validated'] = false;
    expect((await engine.snapshot()).proofObservedAt, isNull,
        reason: 'the retained timestamp cannot prove a failed current tunnel');
  });

  test('running egress failure preserves its observation without claiming a stop',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final cases = <String, String>{
      'core_egress_probe_failed': 'POKROV не подтвердил защищенное подключение',
      'core_egress_connect_failed': 'Не удалось соединиться с сервером проверки',
      'core_egress_tls_timeout': 'Не удалось вовремя установить защищённое соединение с сервером проверки',
      'core_egress_probe_unavailable': 'POKROV не завершил проверку защищённого подключения',
    };
    for (final entry in cases.entries) {
      messenger.setMockMethodCallHandler(channel, (call) async => {
            'phase': 'running',
            'last_failure_kind': entry.key,
            'core_egress_validated': false,
          });
      final snapshot =
          await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
      expect(snapshot.phase, RuntimePhase.running);
      expect(snapshot.lastFailureKind, entry.key);
      expect(snapshot.isCleanlyHealthy, isFalse);
      expect(snapshot.message, contains(entry.value));
      expect(snapshot.message, isNot(contains('отключил')));
      expect(snapshot.message, contains('VPN остаётся включённым'));
    }
  });

  test('mobile lane redacts native runtime details from public snapshots',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var nativeFailure = _sensitiveRuntimeDetail;
    var guardCode = 'S12-0';
    var nativeSummary = _sensitiveRuntimeDetail;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.snapshot') {
        return <String, Object?>{
          'phase': 'running',
          'supportsLiveConnect': true,
          'canInitialize': true,
          'canConnect': true,
          'message': _sensitiveRuntimeDetail,
          'default_network_interface': _sensitiveRuntimeDetail,
          'last_failure_kind': nativeFailure,
          'guardFailureCode': guardCode,
          'last_stop_reason': _sensitiveRuntimeDetail,
          'hostDiagnosticsSummary': nativeSummary,
          'hostDiagnostics': <String, Object?>{
            'summary': _sensitiveRuntimeDetail,
          },
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final snapshot =
        await createRuntimeEngine(hostPlatform: HostPlatform.android)
            .snapshot();
    final warp = WarpApplyResult.fromMap(<String, Object?>{
      'applied': false,
      'reason': _sensitiveRuntimeDetail,
    });

    expect(
        snapshot.message, 'POKROV не смог завершить действие на устройстве.');
    expect(snapshot.defaultNetworkInterface, 'network_available');
    expect(snapshot.lastFailureKind, 'runtime_failure');
    expect(snapshot.lastStopReason, 'runtime_stopped');
    expect(warp.reason, 'runtime_failure');
    for (final value in <String>[
      snapshot.message,
      snapshot.diagnosticsLabel ?? '',
      snapshot.defaultNetworkInterface ?? '',
      snapshot.lastFailureKind ?? '',
      snapshot.lastStopReason ?? '',
      snapshot.toString(),
      warp.reason ?? '',
      warp.toString(),
    ]) {
      _expectNoSensitiveRuntimeDetail(value);
    }
    const localDpi = 'Локальный DPI: готово 1, ожидание 0, сбой 0, отключено 0; '
        'TCP напрямую 21, через VPN 0; отклонено соединений QUIC 3';
    nativeSummary = '$_sensitiveRuntimeDetail | $localDpi';
    final accepted = await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
    expect(accepted.hostDiagnosticsSummary, contains(localDpi));
    _expectNoSensitiveRuntimeDetail(accepted.hostDiagnosticsSummary!);
    const earlyRead = '$localDpi; причина early_read · early_read_cause=remote_closed';
    nativeSummary = earlyRead;
    final withCause = await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
    expect(withCause.hostDiagnosticsSummary, contains(earlyRead));
    nativeSummary = 'Локальный DPI: naive_fallback_vpn';
    final fallback = await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
    expect(fallback.hostDiagnosticsSummary, contains('Локальный DPI: для выбранных сервисов используется VPN.'));
    nativeSummary = '$localDpi; причина early_read · early_read_cause=$_sensitiveRuntimeDetail';
    final rejectedCause = await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
    expect(rejectedCause.hostDiagnosticsSummary, isNot(contains('Локальный DPI:')));
    _expectNoSensitiveRuntimeDetail(rejectedCause.hostDiagnosticsSummary!);
    nativeSummary = '$localDpi; причина $_sensitiveRuntimeDetail';
    final rejected = await createRuntimeEngine(hostPlatform: HostPlatform.android).snapshot();
    expect(rejected.hostDiagnosticsSummary, isNot(contains('Локальный DPI:')));
    _expectNoSensitiveRuntimeDetail(rejected.hostDiagnosticsSummary!);
    final closed = <String, String?>{};
    for (final kind in ['core_start_failed', 'local_dpi_withdraw_failed',
        'recovery_network_restore_failed', 'profile_payload_invalid',
        'network_context_unavailable', 'transition_guard_active', 'transition_guard_failed', 'deadline_exceeded']) {
      nativeFailure = kind;
      final windows = await createRuntimeEngine(hostPlatform: HostPlatform.windows).snapshot();
      closed[kind] = windows.lastFailureKind;
      expect(windows.guardFailureCode, kind == 'transition_guard_failed' ? 'S12-0' : null);
      _expectNoSensitiveRuntimeDetail(windows.message);
      if (kind == 'profile_payload_invalid') {
        expect(windows.message, 'POKROV не смог применить настройки VPN. В разделе «Помощь» нажми «Проверить соединение».');
      }
    }
    nativeFailure = 'transition_guard_failed';
    guardCode = _sensitiveRuntimeDetail;
    expect((await createRuntimeEngine(hostPlatform: HostPlatform.windows).snapshot()).guardFailureCode, isNull);
    expect(closed, {
      'core_start_failed': 'core_start_failed',
      'local_dpi_withdraw_failed': 'local_dpi_withdraw_failed',
      'recovery_network_restore_failed': 'recovery_network_restore_failed',
      'profile_payload_invalid': 'profile_payload_invalid',
      'network_context_unavailable': 'network_context_unavailable',
      'transition_guard_active': 'transition_guard_active',
      'transition_guard_failed': 'transition_guard_failed',
      'deadline_exceeded': 'deadline_exceeded',
    });
  });

  test('mobile lane preserves actionable VPN permission denial', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.snapshot') {
        return <String, Object?>{
          'phase': 'configStaged',
          'supportsLiveConnect': true,
          'canInitialize': true,
          'canConnect': true,
          'message': _sensitiveRuntimeDetail,
          'last_failure_kind': 'vpn_permission_denied',
        };
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final snapshot =
        await createRuntimeEngine(hostPlatform: HostPlatform.android)
            .snapshot();

    expect(snapshot.lastFailureKind, 'vpn_permission_denied');
    expect(snapshot.message, contains('Разрешить VPN'));
    _expectNoSensitiveRuntimeDetail(snapshot.message);
  });

  test('mobile lane redacts PlatformException details after fallback fails',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(
        code: _sensitiveRuntimeDetail,
        message: _sensitiveRuntimeDetail,
        details: _sensitiveRuntimeDetail,
      );
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final snapshot =
        await createRuntimeEngine(hostPlatform: HostPlatform.android).connect();

    expect(snapshot.message, 'Не удалось связаться с системным модулем.');
    _expectNoSensitiveRuntimeDetail(snapshot.message);
    _expectNoSensitiveRuntimeDetail(snapshot.toString());
  });

  test('windows factory uses the authenticated service bridge', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return <String, Object?>{
        'phase': 'artifactReady',
        'helperBinaryPath': 'service://pokrov_service.exe',
        'supportsLiveConnect': true,
        'canInitialize': true,
        'canConnect': false,
        'coreEgressValidated': false,
        'coreEgressValidationRequired': true,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
    final snapshot = await engine.snapshot();

    expect(snapshot.lane, RuntimeLane.windowsService);
    expect(snapshot.protectionRetained, isFalse);
    expect(snapshot.phase, RuntimePhase.artifactReady);
    expect(snapshot.helperBinaryPath, 'service://pokrov_service.exe');
    expect(snapshot.coreBinaryPath, isNull);
    expect(snapshot.canInitialize, isTrue);
    expect(snapshot.coreEgressValidated, isFalse);
    expect(snapshot.isCleanlyHealthy, isFalse);
    expect(calls, ['runtimeEngine.snapshot']);
    expect(snapshot.windowsLocalDpiAdmissionVersion, 0);
    messenger.setMockMethodCallHandler(channel, (call) async => <String, Object?>{
          'phase': 'configStaged',
          'canConnect': true,
          'coreEgressValidated': false,
          'dnsReady': false,
          'lastFailureKind': 'core_egress_response_timeout',
          'egressProbeObservation': {'stage': 'response', 'outcome': 'timeout',
            'error_domain': 'winhttp', 'error_code': 12002, 'elapsed_ms': 6000},
          'protectionRetained': true,
          'windowsLocalDpiAdmissionVersion': 1,
        });
    final failed = await engine.snapshot();
    expect(failed.windowsLocalDpiAdmissionVersion, 1);
    expect(failed.lastFailureKind, 'core_egress_response_timeout');
    expect(failed.egressProbeObservation, (stage: 'response', outcome: 'timeout',
      errorDomain: 'winhttp', errorCode: 12002, elapsedMs: 6000,
      target: null, ownerRemainingMsAtEntry: null, dnsAAccepted: null, httpLocalIsTun: null));
    final fullObservation = <String, Object?>{'stage': 'tls', 'outcome': 'deadline',
      'error_domain': 'none', 'error_code': 0, 'elapsed_ms': 1438,
      'target': 'owned_reserve', 'owner_remaining_ms_at_entry': 1425, 'dns_a_accepted': true,
      'http_local_is_tun': true};
    expect(runtimeEgressProbeObservationFromWire(fullObservation),
      (stage: 'tls', outcome: 'deadline', errorDomain: 'none', errorCode: 0, elapsedMs: 1438,
        target: 'owned_reserve', ownerRemainingMsAtEntry: 1425, dnsAAccepted: true, httpLocalIsTun: true));
    expect(runtimeEgressProbeObservationFromWire({...fullObservation,
      'owner_remaining_ms_at_entry': null, 'dns_a_accepted': null, 'http_local_is_tun': null}),
      (stage: 'tls', outcome: 'deadline', errorDomain: 'none', errorCode: 0, elapsedMs: 1438,
        target: 'owned_reserve', ownerRemainingMsAtEntry: null, dnsAAccepted: null, httpLocalIsTun: null));
    expect(runtimeEgressProbeObservationFromWire({...fullObservation}..remove('http_local_is_tun'))?.httpLocalIsTun, isNull);
    expect(runtimeEgressProbeObservationFromWire({'stage': 'response', 'outcome': 'timeout',
      'error_domain': 'winhttp', 'error_code': 12002, 'elapsed_ms': 6000, 'http_local_is_tun': false})?.httpLocalIsTun, isFalse);
    expect(runtimeEgressProbeObservationFromWire({...fullObservation, 'http_local_is_tun': 'false'}), isNull);
    expect(runtimeEgressProbeObservationFromWire({...fullObservation}..remove('dns_a_accepted')), isNull);
    expect(runtimeEgressProbeObservationFromWire({...fullObservation, 'owner_remaining_ms_at_entry': 3001}), isNull);
    expect(runtimeEgressProbeObservationFromWire({'stage': 'response', 'outcome': 'timeout',
      'error_domain': 'winhttp', 'error_code': 12002, 'elapsed_ms': 6000, 'raw': 'private'}), isNull);
    expect(failed.protectionRetained, isTrue);
    expect(failed.hasCoreEgressProbeFailure, isTrue);
    expect(failed.isCleanlyHealthy, isFalse);
    expect(failed.message,
        'Сервер проверки не ответил вовремя после установки соединения. POKROV отключил VPN.');
  });

  test('windows DPI runtime observation decodes by value and stays unknown when invalid',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final response = <String, Object?>{'phase': 'running'};
    messenger.setMockMethodCallHandler(channel, (call) async => response);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
    expect((await engine.snapshot()).windowsLocalDpiRuntime, isNull);

    final observation = <String, int>{
      'services': 1,
      'admitted': 0,
      'failed': 0,
      'withdraw_completed': 1,
      'local_handoffs': 2,
      'vpn_handoffs': 0,
    };
    response['windowsLocalDpiRuntime'] = observation;
    final withdrawn = await engine.snapshot();
    expect(withdrawn.windowsLocalDpiRuntime?.withdrawCompleted, 1);
    expect(withdrawn.windowsLocalDpiRuntime?.localHandoffs, 2);
    expect(withdrawn.hasSameStateAs(await engine.snapshot()), isTrue);

    observation['vpn_handoffs'] = 1;
    final vpnObserved = await engine.snapshot();
    expect(vpnObserved.windowsLocalDpiRuntime?.vpnHandoffs, 1);
    expect(withdrawn.hasSameStateAs(vpnObserved), isFalse);
    expect(withdrawn.windowsLocalDpiRuntime?.vpnHandoffs, 0);

    response['connectionPending'] = true;
    expect((await engine.snapshot()).windowsLocalDpiRuntime, isNull);
    response['connectionPending'] = false;
    observation['admitted'] = 1;
    expect((await engine.snapshot()).windowsLocalDpiRuntime, isNull);
  });

  test('negative bound Connect preserves the matched native cause through failed cleanup', () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final core = 'a' * 64;
    final profile = 'b' * 64;
    const boot = 'windows:0123456789abcdef0123456789abcdef';
    String? requestId;
    var stopConfirmed = false;
    var stops = 0;
    var protectionRetained = false;
    var explicitStops = 0;
    var observationWire = <String, Object?>{
      'stage': 'response', 'outcome': 'timeout', 'error_domain': 'winhttp',
      'error_code': 12002, 'elapsed_ms': 6000,
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map? ?? {};
      if (call.method == 'runtimeEngine.snapshot') {
        return {'phase': 'initialized', 'routingCatalogControlVersion': 3,
          'protectionRetained': protectionRetained};
      }
      if (call.method == 'runtimeEngine.clockSnapshot') {
        return {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1};
      }
      if (call.method == 'runtimeEngine.connectWithCoreIdentity') {
        requestId = args['requestId'] as String;
        throw PlatformException(code: 'core_identity_connect_failed', message: _sensitiveRuntimeDetail,
          details: {'schema': 1, 'requestId': requestId, 'operation': 'core_connect',
            'nativePhase': 'config_staged', 'failureKind': 'core_egress_probe_failed',
            'moduleMatches': true, 'profileMatches': true,
            if (observationWire.isNotEmpty)
              'egressProbeObservation': Map<String, Object?>.of(observationWire)});
      }
      if (call.method == 'runtimeEngine.cancelAndConfirmConnectStopped') {
        expect(args['requestId'], requestId);
        stops++;
        observationWire = {};
        protectionRetained = stopConfirmed;
        return {'schema': 1, 'requestId': requestId, 'settled': stopConfirmed};
      }
      if (call.method == 'runtimeEngine.disconnect') {
        expect(protectionRetained, isTrue);
        explicitStops++;
        protectionRetained = false;
        return {'phase': 'initialized', 'protectionRetained': false};
      }
      throw StateError('unexpected_test_runtime_call');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
    try {
      Object? failure;
      await expectLater((engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
        expectedCoreModuleSha256: core, expectedProfileDigest: profile,
        budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
          {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
        budget: const Duration(seconds: 18), onRequestCreated: (_) => fail('guard must reject before dispatch')),
        throwsA(isA<PlatformException>().having((error) => error.code, 'literal guard', 'network_context_unavailable')
          .having((error) => error.message, 'no raw message', isNull).having((error) => error.details, 'no raw details', isNull)));
      await expectLater(MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.ios).connectWithCoreIdentity(
        expectedCoreModuleSha256: core, expectedProfileDigest: profile,
        budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
          {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
        budget: const Duration(seconds: 18), onRequestCreated: (_) => fail('unsupported guard must precede dispatch')),
        throwsA(isA<PlatformException>().having((error) => error.code, 'literal guard', 'core_identity_connect_unavailable')));
      await expectLater((engine as RuntimeSmartAccessControl).stageSmartAccessProfile(
        const ManagedProfilePayload(profileName: 'guard', configPayload: '{"outbounds":[{"type":"direct","tag":"direct"}]}',
          materializedForRuntime: true),
        persistRestrictions: (_, __) async => fail('control guard must precede restriction writes'), operationIsCurrent: () => true),
        throwsA(isA<PlatformException>().having((error) => error.code, 'literal guard', 'catalog_native_control_unsupported')));
      for (final invalid in const [('bad', Duration(seconds: 18), 'invalid_connect_identity'),
          (null, Duration.zero, 'invalid_connect_deadline')]) {
        await expectLater((engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
          expectedCoreModuleSha256: invalid.$1 ?? core, expectedProfileDigest: profile,
          expectedNetworkContextRef: 'network_0123456789abcdef0123456789abcdef',
          budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
            {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
          budget: invalid.$2, onRequestCreated: (_) => fail('argument guard must precede dispatch')),
          throwsA(isA<PlatformException>().having((error) => error.code, 'literal guard', invalid.$3)));
      }
      try {
        await (engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
          expectedCoreModuleSha256: core, expectedProfileDigest: profile,
          expectedNetworkContextRef: 'network_0123456789abcdef0123456789abcdef',
          budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
            {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
          budget: const Duration(seconds: 18), onRequestCreated: (_) {});
      } on Object catch (error) { failure = error; }
      expect(stops, 1);
      expect((engine as RuntimeConnectCancellation).activeConnectRequestId, requestId,
        reason: 'unconfirmed cleanup must retain the exact owner');
      expect(failure, isA<RuntimeBoundConnectFailure>()
        .having((value) => value.failureKind, 'primary cause', 'core_egress_probe_failed')
        .having((value) => value.nativePhase, 'native phase', 'config_staged')
        .having((value) => value.moduleMatches && value.profileMatches, 'identity matched', isTrue)
        .having((value) => value.cleanupConfirmed, 'cleanup', isFalse)
        .having((value) => value.egressProbeObservation?.errorCode, 'pre-stop error', 12002)
        .having((value) => value.egressProbeObservation?.elapsedMs, 'pre-stop duration', 6000));
      expect(observationWire, isEmpty, reason: 'cleanup cleared the native observation');
      expect(failure.toString(), contains('core_egress_probe_failed'));
      expect(failure.toString(), contains('core_identity_connect_cancel_unconfirmed'));
      _expectNoSensitiveRuntimeDetail(failure.toString());
    } finally {
      stopConfirmed = true;
      if (requestId != null) {
        expect((await engine.disconnect()).protectionRetained, isFalse);
        expect((engine as RuntimeConnectSettlement).boundConnectRequestId, isNull);
        expect(explicitStops, 1, reason: 'explicit Stop releases the Windows guard after exact settlement');
      }
    }
    await expectLater((engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
      expectedCoreModuleSha256: core, expectedProfileDigest: profile,
      expectedNetworkContextRef: 'network_0123456789abcdef0123456789abcdef',
      budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
        {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
      budget: const Duration(seconds: 18), onRequestCreated: (_) {}),
      throwsA(isA<RuntimeBoundConnectFailure>().having(
        (value) => value.egressProbeObservation, 'legacy optional observation', isNull)));
    observationWire = {'stage': 'response', 'outcome': 'timeout', 'error_domain': 'winhttp',
      'error_code': 12002, 'elapsed_ms': 6000, 'raw_message': _sensitiveRuntimeDetail};
    await expectLater((engine as RuntimeCoreIdentityConnect).connectWithCoreIdentity(
      expectedCoreModuleSha256: core, expectedProfileDigest: profile,
      expectedNetworkContextRef: 'network_0123456789abcdef0123456789abcdef',
      budgetStartedAt: RuntimeBootClockSnapshot.fromWire(
        {'schema': 1, 'boot_ref': boot, 'elapsed_ms': 1000, 'quantum_ms': 1}, HostPlatform.windows),
      budget: const Duration(seconds: 18), onRequestCreated: (_) {}),
      throwsA(isA<PlatformException>()),
      reason: 'unknown observation fields must not enter the closed negative receipt');
    expect(stops, 4, reason: 'legacy and invalid diagnostics still settle the dispatched owner');
  });

  test('windows profile mismatch remains unprotected with explicit recovery',
      () async {
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final digest = 'a' * 64;
    messenger.setMockMethodCallHandler(
        channel,
        (call) async => <String, Object?>{
              'phase': 'configStaged',
              'supportsLiveConnect': true,
              'canConnect': false,
              'lastFailureKind': 'profile_identity_mismatch',
              'coreEgressValidated': false,
              'coreEgressValidationRequired': true,
              'stagedProfileDigest': digest,
              'effectiveProfileDigest': '',
              'profileIdentityOrigin': 'windows_service_stage_request_sha256',
            });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final engine = createRuntimeEngine(hostPlatform: HostPlatform.windows);
    final snapshot = await engine.connect();
    expect(snapshot.stagedProfileDigest, digest);
    expect(snapshot.effectiveProfileDigest, isNull);
    expect(
        snapshot.profileIdentityOrigin, 'windows_service_stage_request_sha256');
    expect(snapshot.isCleanlyHealthy, isFalse);
    expect(snapshot.canConnect, isFalse);
    expect(snapshot.message, contains('Новые настройки не применены'));
  });

  test('desktop lane stages a materialized runtime config without parse',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-materialized-desktop-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();

    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      connectivityProbe: () async => null,
      bindingsLoader: (_) => bindings,
    );

    final staged = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'materialized-desktop',
        configPayload:
            '{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}',
        materializedForRuntime: true,
      ),
    );

    expect(staged.phase, RuntimePhase.configStaged);
    expect(bindings.setupCalls, 1);
    final stagedFile = File(staged.stagedConfigPath!);
    expect(stagedFile.uri.pathSegments.last, 'managed-profile.json');
    expect(await stagedFile.readAsString(), contains('"inbounds"'));
    expect(
      Directory(
        p.join(stagedFile.parent.parent.parent.path, 'data'),
      ).existsSync(),
      isTrue,
    );
    expect(
      Directory(
        p.join(stagedFile.parent.parent.path, 'data'),
      ).existsSync(),
      isTrue,
    );
  });

  test('POKROV Core desktop ABI starts only a materialized profile', () async {
    final root = await Directory.systemTemp.createTemp('pokrov-core-connect-');
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();
    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      connectivityProbe: () async => null,
      bindingsLoader: (_) => bindings,
    );

    await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'pokrov-core-materialized',
        configPayload:
            '{"inbounds":[{"type":"tun"}],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}',
        materializedForRuntime: true,
      ),
    );
    final running = await engine.connect();

    expect(running.phase, RuntimePhase.running);
    expect(bindings.startCalls, 1);
  });

  test('POKROV Core desktop ABI rejects a nonmaterialized profile', () async {
    final root = await Directory.systemTemp.createTemp('pokrov-core-parse-');
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();
    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      bindingsLoader: (_) => bindings,
    );

    final snapshot = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'pokrov-core-unmaterialized',
        configPayload: 'vless://example',
        materializedForRuntime: false,
      ),
    );

    expect(snapshot.phase, RuntimePhase.initialized);
    expect(snapshot.canConnect, isFalse);
    expect(snapshot.message, contains('Обнови приложение или профиль доступа'));
  });

  test('desktop lane redacts setup errors instead of generic ready text',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-desktop-setup-error-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings(setupResult: _sensitiveRuntimeDetail);

    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      bindingsLoader: (_) => bindings,
    );

    final snapshot = await engine.initialize();

    expect(snapshot.phase, RuntimePhase.artifactReady);
    expect(snapshot.message, 'Не удалось подготовить подключение.');
    expect(snapshot.lastFailureKind, 'runtime_initialization_failed');
    _expectNoSensitiveRuntimeDetail(snapshot.message);
    expect(snapshot.canConnect, isFalse);
  });

  test(
      'desktop lane never reports running when proxy passes but Windows TUN fails',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-desktop-tun-probe-failure-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();
    var mixedProbeCalls = 0;
    var systemProbeCalls = 0;
    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      mixedProxyProbe: () async {
        mixedProbeCalls += 1;
        return null;
      },
      systemTunnelProbe: () async {
        systemProbeCalls += 1;
        return 'host path unavailable';
      },
      bindingsLoader: (_) => bindings,
    );

    final staged = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'windows-tun-probe-failure',
        configPayload:
            '{"inbounds":[{"type":"tun","tag":"tun-in"},{"type":"mixed","tag":"mixed-in","listen":"127.0.0.1","listen_port":12334}],"outbounds":[{"type":"selector","tag":"proxy"}],"route":{"final":"proxy"}}',
        materializedForRuntime: true,
        routeMode: RouteMode.fullTunnel,
      ),
    );
    final snapshot = await engine.connect();

    expect(mixedProbeCalls, 1);
    expect(systemProbeCalls, 3);
    expect(snapshot.phase, RuntimePhase.configStaged);
    expect(snapshot.lastFailureKind, 'desktop_tun_egress_probe_failed');
    expect(snapshot.message, contains('Windows не пропускает через него данные'));
    expect(bindings.startCalls, 1);
    expect(bindings.stopCalls, 1);

    final refreshed = await engine.snapshot();
    expect(refreshed.phase, RuntimePhase.configStaged);
    expect(refreshed.lastFailureKind, 'desktop_tun_egress_probe_failed');
    expect(refreshed.message, contains('Windows не пропускает через него данные'));
    expect(refreshed.message, isNot(contains('Профиль доступа готов')));
    final journal = File(
      '${File(staged.stagedConfigPath!).parent.parent.path}'
      '${Platform.pathSeparator}pokrov-runtime-events.jsonl',
    );
    expect(await journal.exists(), isTrue);
    final journalText = await journal.readAsString();
    expect(journalText, contains('"event":"egress"'));
    expect(journalText, contains('"probe":"mixed_proxy"'));
    expect(journalText, contains('"probe":"windows_tun"'));
    expect(journalText, contains('"event":"recovery"'));
    expect(journalText, contains('"attempt":3'));
    expect(
      journalText,
      contains('"failure_kind":"desktop_tun_egress_probe_failed"'),
    );
    _expectNoSensitiveRuntimeDetail(journalText);
  });

  test('desktop lane blocks a known competing Windows VPN before Core start',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-desktop-competing-vpn-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();
    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      competingVpnProbe: () async => true,
      bindingsLoader: (_) => bindings,
    );

    await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'windows-competing-vpn',
        configPayload:
            '{"inbounds":[{"type":"tun","tag":"tun-in"}],"outbounds":[{"type":"selector","tag":"proxy"}],"route":{"final":"proxy"}}',
        materializedForRuntime: true,
        routeMode: RouteMode.fullTunnel,
      ),
    );
    final snapshot = await engine.connect();

    expect(snapshot.phase, RuntimePhase.configStaged);
    expect(snapshot.lastFailureKind, 'desktop_competing_vpn_active');
    expect(snapshot.message, contains('Другой VPN уже работает в Windows'));
    expect(bindings.startCalls, 0);
  });

  test('desktop lane keeps runtime-ready WARP disabled without user consent',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-desktop-warp-no-consent-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();

    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      connectivityProbe: () async => null,
      bindingsLoader: (_) => bindings,
    );

    final staged = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'connect-desktop-warp-no-consent',
        configPayload:
            '{"outbounds":[{"type":"selector","tag":"proxy"}],"route":{"final":"proxy"}}',
        materializedForRuntime: true,
        routeMode: RouteMode.fullTunnel,
        warpPolicy: WarpRuntimePolicy(
          enabled: true,
          runtimeReady: true,
          state: 'ready',
          mode: 'proxy_over_warp',
          source: 'backend_managed',
          wireguardConfigJson:
              '{"private-key":"test-private-key","local-address-ipv4":"172.16.0.2","peer-public-key":"test-peer-public-key","client-id":"test-client-id"}',
          accountId: 'test-account-id',
          accessToken: 'test-access-token',
        ),
      ),
    );

    await engine.connect();

    final stagedText = await File(staged.stagedConfigPath!).readAsString();
    final config = jsonDecode(stagedText) as Map<String, dynamic>;
    expect(config.containsKey('endpoints'), isFalse);
    expect(stagedText, isNot(contains('test-private-key')));
    expect(stagedText, isNot(contains('test-access-token')));
  });

  test('desktop lane maps consented runtime-ready WARP into core endpoint',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'pokrov-runtime-desktop-warp-consent-',
    );
    addTearDown(() async {
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
    });

    final platformDirectory = Directory(p.join(root.path, 'windows'))
      ..createSync(recursive: true);
    File(p.join(platformDirectory.path, 'pokrov-core.dll'))
        .writeAsStringSync('stub');
    final bindings = _FakeDesktopBindings();

    final engine = DesktopRuntimeEngine(
      hostPlatform: HostPlatform.windows,
      assetRootOverride: root.path,
      connectivityProbe: () async => null,
      bindingsLoader: (_) => bindings,
    );

    final staged = await engine.stageManagedProfile(
      const ManagedProfilePayload(
        profileName: 'connect-desktop-warp-consent',
        configPayload:
            '{"outbounds":[{"type":"selector","tag":"proxy"}],"route":{"final":"proxy"}}',
        materializedForRuntime: true,
        routeMode: RouteMode.fullTunnel,
        warpPolicy: WarpRuntimePolicy(
          enabled: true,
          runtimeReady: true,
          userConsented: true,
          state: 'ready',
          mode: 'proxy_over_warp',
          source: 'backend_managed',
          wireguardConfigJson:
              '{"private-key":"test-private-key","local-address-ipv4":"172.16.0.2","peer-public-key":"test-peer-public-key","client-id":"test-client-id"}',
          accountId: 'test-account-id',
          accessToken: 'test-access-token',
        ),
      ),
    );

    await engine.connect();

    final config = jsonDecode(
      await File(staged.stagedConfigPath!).readAsString(),
    ) as Map<String, dynamic>;
    final endpoint =
        (config['endpoints'] as List<dynamic>).single as Map<String, dynamic>;
    final profile = endpoint['profile'] as Map<String, dynamic>;
    expect(endpoint['type'], 'warp');
    expect(endpoint['unique_identifier'], 'p1');
    expect(profile['id'], 'test-account-id');
    expect(profile['auth_token'], 'test-access-token');
    expect(profile['private_key'], 'test-private-key');
  });

}

