import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('space.pokrov/runtime_engine');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('Windows and Android forward the full Psiphon probe timeout', () async {
    final sent = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'runtimeEngine.probeCandidate');
      final args = call.arguments as Map;
      final config = jsonDecode(args['configContent'] as String);
      final outbounds = (config['outbounds'] as List).cast<Map>();
      final helper = outbounds.singleWhere((row) => row['type'] == 'psiphon');
      expect(outbounds.singleWhere((row) => row['tag'] == 'node')['detour'],
          helper['tag']);
      sent.add(args['timeoutMs'] as int);
      return {'success': true, 'failure_kind': '', 'duration_ms': 1, 'udp_status': 'limited'};
    });
    final payload = ManagedProfilePayload(
      profileName: 'candidate',
      configPayload: '{"outbounds":[{"type":"vless","tag":"node"}],'
          '"route":{"final":"node"}}',
      warpPolicy: WarpRuntimePolicy.clientLocalDefault
          .withTransport(WarpRuntimeTransport.psiphon)
          .withUserConsent(true),
    );
    Future<RuntimeCandidateProbeResult> probe(HostPlatform platform, int ms) =>
        (createRuntimeEngine(hostPlatform: platform) as RuntimeCandidateProbing)
            .probeCandidate(
          probeId: 'candidate-psiphon',
          payload: payload,
          timeout: Duration(milliseconds: ms),
          expectedNetworkContext: 'network-context',
        );

    for (final platform in [HostPlatform.windows, HostPlatform.android]) {
      final result = await probe(platform, 60000);
      expect(result.success, isTrue);
      expect(result.udpAvailable, isFalse);
      await expectLater(probe(platform, 60001), throwsArgumentError);
    }
    await expectLater(probe(HostPlatform.ios, 30001), throwsArgumentError);
    expect(sent, [60000, 60000]);
  });

  test(
      'candidate probe uses the exact WARP chain and leaves ordinary payload alone',
      () async {
    const base =
        '{"outbounds":[{"type":"vless","tag":"node"},{"type":"direct","tag":"direct"}],"route":{"final":"node"}}';
    final sent = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      sent.add((call.arguments as Map)['configContent'] as String);
      return {'success': true, 'failure_kind': '', 'duration_ms': 1};
    });
    final runtime =
        MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.android);
    for (final mode in ['proxy_over_warp', 'warp_over_proxy']) {
      await runtime.probeCandidate(
          probeId: 'candidate-$mode',
          payload: ManagedProfilePayload(
              profileName: 'candidate',
              configPayload: base,
              warpPolicy: WarpRuntimePolicy(
                  enabled: true,
                  runtimeReady: true,
                  userConsented: true,
                  state: 'consented',
                  source: 'client_local',
                  mode: mode)),
          timeout: const Duration(seconds: 3),
          expectedNetworkContext: 'network-context');
    }
    await runtime.probeCandidate(
        probeId: 'candidate-ordinary',
        payload: const ManagedProfilePayload(
            profileName: 'candidate', configPayload: base),
        timeout: const Duration(seconds: 3),
        expectedNetworkContext: 'network-context');
    final before = jsonDecode(sent[0]) as Map<String, dynamic>;
    final after = jsonDecode(sent[1]) as Map<String, dynamic>;
    expect((before['route'] as Map)['final'], 'node');
    expect(
        ((before['outbounds'] as List).first as Map)['detour'], 'pokrov-warp');
    expect(((after['endpoints'] as List).single as Map)['detour'], 'node');
    expect((after['route'] as Map)['final'], 'pokrov-warp');
    expect(sent[2], base);
  });

  test('Windows selected-apps probe targets the protected process outbound',
      () async {
    const config =
        '{"outbounds":[{"type":"selector","tag":"🌍 Страны","outbounds":["de"]},'
        '{"type":"direct","tag":"direct"}],"route":{"final":"direct",'
        '"rules":[{"process_name":["discord.exe"],"outbound":"🌍 Страны"}]}}';
    String? probedConfig;
    messenger.setMockMethodCallHandler(channel, (call) async {
      probedConfig = (call.arguments as Map)['configContent'] as String;
      return {'success': true, 'failure_kind': '', 'duration_ms': 1};
    });
    final runtime =
        MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.windows);
    await runtime.probeCandidate(
        probeId: 'candidate-selected-apps',
        payload: const ManagedProfilePayload(
            profileName: 'candidate',
            configPayload: config,
            routeMode: RouteMode.selectedApps),
        timeout: const Duration(seconds: 3),
        expectedNetworkContext: 'network-context');
    final probed = jsonDecode(probedConfig!) as Map<String, dynamic>;
    expect((probed['route'] as Map)['final'], '🌍 Страны');
    expect((jsonDecode(config)['route'] as Map)['final'], 'direct');
  });

  test('candidate cancellation awaits native settlement without staging TUN',
      () async {
    final cancellationStarted = Completer<void>();
    final nativeSettled = Completer<void>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'runtimeEngine.probeCandidate') {
        expect((call.arguments as Map)['expectedNetworkContext'],
            'network-context');
        await nativeSettled.future;
        return {
          'success': false,
          'failure_kind': 'cancelled',
          'duration_ms': 4
        };
      }
      if (call.method == 'runtimeEngine.cancelCandidateProbe') {
        cancellationStarted.complete();
        await nativeSettled.future;
        return null;
      }
      fail('candidate probe called ${call.method}');
    });
    final runtime =
        MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.android);
    final probe = runtime.probeCandidate(
        probeId: 'candidate-1',
        payload: const ManagedProfilePayload(
            profileName: 'candidate', configPayload: '{}'),
        timeout: const Duration(seconds: 3),
        expectedNetworkContext: 'network-context');
    var cancelReturned = false;
    final cancel = runtime
        .cancelCandidateProbe('candidate-1')
        .then((_) => cancelReturned = true);
    await cancellationStarted.future;
    expect(cancelReturned, false);
    nativeSettled.complete();
    await cancel;
    expect((await probe).failureKind, 'cancelled');
    expect(calls,
        ['runtimeEngine.probeCandidate', 'runtimeEngine.cancelCandidateProbe']);
  });

  test('candidate bridge accepts only a safe result and nullable OS facts',
      () async {
    Object? nativeReply = {'success': true, 'failure_kind': 'raw native detail', 'duration_ms': 3};
    PlatformException? channelError;
    var dispatched = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.candidateNetwork') {
        return {
          'selection_key': 'uplink-stable',
          'context_ref': 'context-new',
          'network_class': 'ethernet',
          'mcc_mnc': 'not-a-code',
          'network_available': true,
          'ipv6_available': false,
          'captive_portal': null
        };
      }
      dispatched++;
      if (channelError != null) throw channelError;
      return nativeReply;
    });
    final runtime =
        MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.windows);
    final network = await runtime.readCandidateNetwork();
    expect(network.selectionKey, 'uplink-stable');
    expect(network.networkClass, 'ethernet');
    expect(network.mccMnc, isNull);
    expect(network.networkAvailable, true);
    expect(network.ipv6Available, false);
    expect(network.captivePortal, null);
    Future<RuntimeCandidateProbeResult> probe() => runtime.probeCandidate(
        probeId: 'candidate-2',
        payload: const ManagedProfilePayload(
            profileName: 'candidate', configPayload: '{}'),
        timeout: const Duration(seconds: 3),
        expectedNetworkContext: 'context-new');
    expect((await probe()).failureKind, 'probe_reply_invalid');
    nativeReply = 'not-json';
    expect((await probe()).failureKind, 'probe_reply_invalid');
    nativeReply = {'success': false, 'failure_kind': 'unavailable', 'duration_ms': 0};
    final unavailable = await probe();
    expect((unavailable.failureKind, unavailable.duration, unavailable.probeStage),
        ('unavailable', Duration.zero, null));
    channelError = PlatformException(code: 'untrusted-code', message: 'untrusted-message');
    final rejected = await probe();
    expect((rejected.failureKind, rejected.duration, rejected.probeStage),
        ('probe_channel_rejected', Duration.zero, null));
    final callsBeforeMaterialization = dispatched;
    final malformed = await runtime.probeCandidate(
      probeId: 'malformed-chain',
      payload: ManagedProfilePayload(profileName: 'candidate', configPayload: '{}',
          warpPolicy: WarpRuntimePolicy.clientLocalDefault.withUserConsent(true)),
      timeout: const Duration(seconds: 3), expectedNetworkContext: 'context-new',
    );
    expect((malformed.failureKind, malformed.duration, malformed.probeStage),
        ('probe_adapter_failed', Duration.zero, null));
    expect(dispatched, callsBeforeMaterialization, reason: 'invalid Dart material never reaches native');
  });

  test('candidate bridge retains closed native stages and accepts stage-less replies', () async {
    Object? nativeStage;
    Object? nativeHttp64kFailure;
    Object? nativeHttp64kObservation;
    Object? nativeProbeError;
    var nativeFailureKind = 'probe_failed';
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'runtimeEngine.probeCandidate');
      return jsonEncode({
        'success': false,
        'failure_kind': nativeFailureKind,
        'duration_ms': 777,
        if (nativeStage != null) 'stage': nativeStage,
        if (nativeHttp64kFailure != null) 'http_64k_failure': nativeHttp64kFailure,
        if (nativeHttp64kObservation != null) 'http_64k_observation': nativeHttp64kObservation,
        if (nativeProbeError != null) 'probe_error': nativeProbeError,
      });
    });
    final runtime = MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.windows);
    final stages = <String?>[];
    for (final stage in ['proxy_dial', 'tls_read', 'unknown_phase', null]) {
      nativeStage = stage;
      final result = await runtime.probeCandidate(
        probeId: 'candidate-stage',
        payload: const ManagedProfilePayload(profileName: 'candidate', configPayload: '{}'),
        timeout: const Duration(seconds: 3),
        expectedNetworkContext: 'network-context',
      );
      expect(result.success, false);
      expect(result.failureKind, 'probe_failed');
      expect(result.duration, const Duration(milliseconds: 777));
      stages.add(result.probeStage);
    }
    expect(stages, ['proxy_dial', 'tls_read', null, null]);
    nativeStage = 'http_64k';
    nativeHttp64kFailure = 'body_short';
    nativeHttp64kObservation = {'target': 'owned_api', 'status': 200, 'received_bytes': 0, 'expected_bytes': 65536};
    Future<RuntimeCandidateProbeResult> detailedProbe() => runtime.probeCandidate(
      probeId: 'candidate-http-detail',
      payload: const ManagedProfilePayload(profileName: 'candidate', configPayload: '{}'),
      timeout: const Duration(seconds: 3), expectedNetworkContext: 'network-context',
    );
    final detailed = await detailedProbe();
    expect((detailed.failureKind, detailed.probeStage, detailed.http64kFailure),
        ('probe_failed', 'http_64k', 'body_short'));
    expect(detailed.http64kObservation, nativeHttp64kObservation);
    expect(() => detailed.http64kObservation!['received_bytes'] = 1, throwsUnsupportedError);
    nativeHttp64kObservation = {'target': 'owned_reserve', 'status': 200, 'received_bytes': 16384, 'expected_bytes': 65536};
    expect((await detailedProbe()).http64kObservation, nativeHttp64kObservation);
    nativeHttp64kFailure = 'unknown_detail';
    final unknown = await detailedProbe();
    expect((unknown.failureKind, unknown.http64kFailure), ('probe_failed', null));
    expect(unknown.http64kObservation, isNull);
    nativeFailureKind = 'timeout';
    nativeHttp64kFailure = 'body_short';
    expect((await detailedProbe()).http64kObservation, isNull);
    nativeFailureKind = 'cancelled';
    nativeStage = 'http_204';
    nativeProbeError = {'operation': 'read_headers', 'cause': 'closed', 'cancel_state': 'cancelled',
      'target': 'owned_reserve', 'request': 'egress_204', 'elapsed_ms': 77,
      'stage_started_ms': 700, 'duration_ms': 777};
    expect((await detailedProbe()).probeError, nativeProbeError);
    final primary = {'operation': 'read_headers', 'cause': 'timeout', 'cancel_state': 'deadline',
      'target': 'owned_api', 'request': 'egress_204', 'elapsed_ms': 400,
      'stage_started_ms': 200, 'duration_ms': 600};
    nativeProbeError = {...nativeProbeError as Map, 'primary_error': primary};
    expect((await detailedProbe()).probeError, nativeProbeError);
    expect(utf8.encode(jsonEncode({'primary_error': primary})).length, lessThan(350));
    final paired = nativeProbeError;
    nativeProbeError = {...paired, 'primary_error': {...primary, 'primary_error': primary}};
    expect((await detailedProbe()).probeError, isNull);
    nativeProbeError = {...paired, 'primary_error': {...primary, 'raw_error': 'private-host'}};
    expect((await detailedProbe()).probeError, isNull);
    nativeProbeError = {...paired, 'raw_error': 'sensitive-host'};
    expect((await detailedProbe()).probeError, isNull);
  });

  test('candidate bridge preserves cellular carrier and Core data stall', () async {
    var carrier = ' Test Carrier ';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'runtimeEngine.candidateNetwork') {
        return {
          'selection_key': 'android:cellular:25099',
          'context_ref': 'context-cellular',
          'network_class': 'cellular',
          'mcc_mnc': '25099',
          'carrier': carrier,
        };
      }
      return {'success': false, 'failure_kind': 'data_stalled', 'duration_ms': 2000};
    });
    final runtime = MobileArtifactRuntimeEngine(hostPlatform: HostPlatform.android);
    final network = await runtime.readCandidateNetwork();
    expect(network.carrierName, 'Test Carrier');
    expect(network.ipv6Available, isNull);
    carrier = List.filled(81, 'x').join();
    expect((await runtime.readCandidateNetwork()).carrierName, isNull);
    final result = await runtime.probeCandidate(
      probeId: 'candidate-stalled',
      payload: const ManagedProfilePayload(profileName: 'candidate', configPayload: '{}'),
      timeout: const Duration(seconds: 3),
      expectedNetworkContext: 'context-cellular',
    );
    expect(result.failureKind, 'data_stalled');
  });
}
