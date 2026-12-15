import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_diagnostics_collectors/diagnostics_collectors.dart';
import 'package:pokrov_support_bundle/support_bundle.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

void main() {
  final now = DateTime.utc(2026, 8, 21, 12);

  test('failed support mode disable stops collection and remains retryable', () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-support-disable-');
    final stateFile = File('${directory.path}/support-mode-state-v1.json');
    addTearDown(() async {
      if (await stateFile.exists()) await stateFile.delete();
      final next = File('${stateFile.path}.next');
      if (await next.exists()) await next.delete();
    });
    final signing = Ed25519();
    final key = await signing.newKeyPair();
    final publicKey = _b64((await key.extractPublicKey()).bytes);
    final payload = <String, Object?>{
      'allowed_categories': ['build', 'network', 'redaction'],
      'allowed_collectors': ['build_summary', 'network_summary', 'redaction_report'],
      'audience': {'app_version': '1.2.0+30', 'build_number': 'candidate-test', 'platform': 'windows'},
      'expires_at': now.add(const Duration(minutes: 20)).toIso8601String(),
      'issued_at': now.toIso8601String(),
      'maximum_bundle_bytes': 1024 * 1024, 'maximum_total_bytes': 2 * 1024 * 1024,
      'maximum_bundles': 2, 'nonce': 'AAAAAAAAAAAAAAAAAAAAAA',
      'policy_id': 'spol-0123456789abcdef01234567', 'profile': 'extended',
      'schema_version': 2, 'type': 'pokrov.support.collection_policy',
    };
    final bytes = utf8.encode(jsonEncode(payload));
    final envelope = <String, Object?>{
      'algorithm': 'Ed25519', 'key_id': 'root-test', 'payload_b64': _b64(bytes),
      'schema_version': 1, 'signature_b64': _b64((await signing.sign(bytes, keyPair: key)).bytes),
    };
    final policy = await SupportSignedContractVerifier(signingPublicKeysById: {'root-test': publicKey})
        .verifyCollectionPolicy(envelope, now: now, platform: 'windows',
          appVersion: '1.2.0+30', buildNumber: 'candidate-test');
    var failWrite = false;
    final controller = PokrovSupportModeController(
      signingPublicKeysById: {'root-test': publicKey}, platform: 'windows',
      appVersion: '1.2.0+30', buildNumber: 'candidate-test', clock: () => now,
      directoryResolver: () async {
        if (failWrite) throw const FileSystemException('synthetic write failure');
        return directory;
      },
    );
    addTearDown(controller.dispose);
    await controller.activate(SupportModeActivation(signedPolicy: envelope, policy: policy), userConfirmed: true);
    expect(controller.activePolicy, isNotNull);
    failWrite = true;
    await expectLater(controller.disable(), throwsA(isA<FileSystemException>()));
    expect(controller.activePolicy, isNull);
    expect(controller.view.active, isTrue);
    expect(controller.view.disablePending, isTrue);
    final prepared = const SupportBundleBuilder().prepare(
      snapshot: _snapshot(), profile: SupportDiagnosticProfile.summary, now: now,
    );
    await expectLater(controller.registerBundle(prepared),
      throwsA(isA<SupportBundleFailure>().having((e) => e.code, 'code', 'support_mode_inactive')));
    failWrite = false;
    await controller.disable();
    expect(controller.view.active, isFalse);
    expect((jsonDecode(await stateFile.readAsString()) as Map)['session'], isNull);
  });

  test('restarted service completes saved ciphertext without a fresh preview or key',
      () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-retry-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final previousSecureStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
    addTearDown(() async {
      FlutterSecureStoragePlatform.instance = previousSecureStorage;
      await server.close(force: true);
      await temporary.delete(recursive: true);
    });
    final prepared = const SupportBundleBuilder().prepare(
      snapshot: _snapshot(),
      profile: SupportDiagnosticProfile.summary,
      now: now,
    );
    final encrypted = await prepared.encrypt(
      recipient: await _recipient(now),
      now: now,
    );
    final oldOutbox = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );
    final saved = await oldOutbox.save(encrypted);
    final checksum = (await Sha256().hash(saved.bytes)).bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final paths = <String>[];
    Map<String, dynamic>? issuedRequest;
    const uploadId = '01234567-89ab-4cde-8fab-0123456789ab';
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        final path = request.uri.path;
        paths.add(path);
        request.response.headers.contentType = ContentType.json;
        if (path == '/api/client/session/start-trial') {
          request.response.write(jsonEncode({
            'session': {
              'session_token': 'retry-fixture-session',
              'account_id': 'retry-fixture-account',
            },
            'provisioning': {'status': 'ready', 'sync_ok': true},
          }));
        } else if (path == '/api/client/support/bundles/upload-tickets') {
          issuedRequest = jsonDecode(body) as Map<String, dynamic>;
          expect(request.headers.value(HttpHeaders.authorizationHeader),
              'Bearer retry-fixture-session');
          request.response.write(jsonEncode({
            'upload_id': uploadId,
            'upload_ticket': 'fixture-upload-ticket',
            'ticket_id': 56,
            'next_offset': saved.bytes.length,
            'status': 'uploading',
          }));
        } else if (path == '/api/client/support/bundles/uploads/$uploadId/complete') {
          request.response.write('{"status":"queued"}');
        } else {
          request.response.statusCode = 404;
          request.response.write('{}');
        }
        await request.response.close();
      }
    }());
    final restarted = AppFirstSupportTicketService(
      apiBaseUrl: 'http://127.0.0.1:${server.port}',
      supportDirectoryResolver: () async => temporary,
      supportSigningPublicKeysById: const {'old-root': 'not-needed-for-retry'},
      maxRequestAttempts: 1,
      delayScheduler: (_) async {},
    );
    expect(await restarted.listPendingSupportBundles(), [saved.diagnosticId]);
    final result = await restarted.retrySupportBundle(
      hostPlatform: HostPlatform.windows,
      diagnosticId: saved.diagnosticId,
    );
    expect(result.state, SupportBundleDeliveryState.queued);
    expect(result.ticketId, 56);
    expect(result.diagnosticId, saved.diagnosticId);
    expect(issuedRequest?['bundle_id'], saved.diagnosticId);
    expect(issuedRequest?['sha256'], checksum);
    expect(issuedRequest?['size_bytes'], saved.bytes.length);
    expect(issuedRequest?['idempotency_key'],
        'bundle-${saved.diagnosticId.substring(5)}-${checksum.substring(0, 16)}');
    expect(paths, [
      '/api/client/session/start-trial',
      '/api/client/support/bundles/upload-tickets',
      '/api/client/support/bundles/uploads/$uploadId/complete',
    ]);
    expect(await restarted.listPendingSupportBundles(), isEmpty);
    expect(await File(saved.reference).exists(), isFalse);
  });

  test('file outbox stores and restores only the encrypted envelope', () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-outbox-');
    addTearDown(() => temporary.delete(recursive: true));
    final recipient = await _recipient(now);
    final prepared = const SupportBundleBuilder().prepare(
      snapshot: _snapshot(),
      profile: SupportDiagnosticProfile.summary,
      now: now,
    );
    final encrypted = await prepared.encrypt(recipient: recipient, now: now);
    final outbox = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );

    final stored = await outbox.save(encrypted);
    final restored = await outbox.load(prepared.preview.diagnosticId);
    final rendered = utf8.decode(restored!.bytes);

    expect(stored.reference, endsWith('.pokrov-support'));
    expect(restored.bytes, encrypted.bytes);
    expect(rendered, contains('ciphertext_b64'));
    expect(rendered, isNot(contains('connection_state')));
    expect(rendered, isNot(contains('files')));
    expect(
      temporary.listSync(recursive: true).whereType<File>().length,
      1,
    );

    await File('${stored.reference}.next').writeAsString('interrupted fixture');
    await File('${File(stored.reference).parent.path}/other.pokrov-support')
        .writeAsString('unrelated fixture');
    expect(await outbox.listDiagnosticIds(), [stored.diagnosticId]);

    await outbox.remove(restored);
    expect(await outbox.load(prepared.preview.diagnosticId), isNull);
    expect(await outbox.listDiagnosticIds(), isEmpty);
  });

  test('full outbox preserves retries and bounds concurrent admission',
      () async {
    final temporary =
        await Directory.systemTemp.createTemp('pokrov-outbox-cap-');
    addTearDown(() => temporary.delete(recursive: true));
    final recipient = await _recipient(now);
    final bundles = <EncryptedSupportBundle>[];
    for (final buildId in ['candidate-a', 'candidate-b']) {
      bundles.add(await const SupportBundleBuilder()
          .prepare(
              snapshot: _snapshot(buildId: buildId),
              profile: SupportDiagnosticProfile.summary,
              now: now)
          .encrypt(recipient: recipient, now: now));
    }
    final first = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );
    final second = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );
    final root = Directory('${temporary.path}/support-bundle-outbox');
    await root.create();
    // An interrupted write still occupies capacity and must not be purged.
    final interrupted = File('${root.path}/retained.pokrov-support.next');
    final available = bundles.map((b) => b.bytes.length).reduce(
          (a, b) => a > b ? a : b,
        );
    final handle = await interrupted.open(mode: FileMode.write);
    await handle.truncate(24 * 1024 * 1024 - available);
    await handle.close();
    final preservedLength = await interrupted.length();
    final outcomes = await Future.wait<Object>([
      first.save(bundles[0]).then<Object>((v) => v, onError: (Object e) => e),
      second.save(bundles[1]).then<Object>((v) => v, onError: (Object e) => e),
    ]);
    final stored = outcomes.whereType<StoredEncryptedSupportBundle>().single;
    final failure = outcomes.whereType<SupportBundleTransferFailure>().single;
    expect(failure.code, 'outbox_full');
    final accepted =
        bundles.singleWhere((b) => b.diagnosticId == stored.diagnosticId);
    final rejected =
        bundles.singleWhere((b) => b.diagnosticId != stored.diagnosticId);
    expect((await second.save(accepted)).bytes, accepted.bytes);
    expect(await first.load(rejected.diagnosticId), isNull);
    final files =
        await root.list().where((e) => e is File).cast<File>().toList();
    var totalBytes = 0;
    for (final file in files) {
      totalBytes += await file.length();
    }
    expect(totalBytes, lessThanOrEqualTo(24 * 1024 * 1024));
    expect(await interrupted.length(), preservedLength);
    expect(files, hasLength(2));
    await first.remove(stored);
    expect((await second.save(rejected)).bytes, rejected.bytes);
    expect(await interrupted.length(), preservedLength);
  });

  test('file outbox rejects planted plaintext and build pin stays explicit',
      () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-outbox-');
    addTearDown(() => temporary.delete(recursive: true));
    final diagnosticId = 'diag-0123456789abcdef01234567';
    final root = Directory('${temporary.path}/support-bundle-outbox');
    await root.create(recursive: true);
    await File('${root.path}/$diagnosticId.pokrov-support').writeAsString(
      '{"diagnostic_id":"$diagnosticId","files":["plaintext"]}',
      flush: true,
    );
    final outbox = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );

    await expectLater(
      outbox.load(diagnosticId),
      throwsA(isA<SupportBundleTransferFailure>()),
    );
    expect(
      AppFirstSupportTicketService(
        supportDirectoryResolver: () async => temporary,
      ).supportBundleEncryptionConfigured,
      isFalse,
    );
    expect(
      AppFirstSupportTicketService(
        supportDirectoryResolver: () async => temporary,
        supportSigningPublicKeysById: const <String, String>{
          'root-test': 'explicit-build-pin',
        },
      ).supportBundleEncryptionConfigured,
      isTrue,
    );
  });

  test('file outbox rejects an encrypted envelope with unknown fields',
      () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-outbox-');
    addTearDown(() => temporary.delete(recursive: true));
    final now = DateTime.utc(2026, 8, 21, 12);
    final recipient = await _recipient(now);
    final prepared = SupportBundleBuilder().prepare(
      snapshot: _snapshot(),
      profile: SupportDiagnosticProfile.summary,
      now: now,
    );
    final encrypted = await prepared.encrypt(recipient: recipient, now: now);
    final outbox = PokrovFileSupportBundleOutbox(
      directoryResolver: () async => temporary,
    );
    final stored = await outbox.save(encrypted);
    final tampered =
        jsonDecode(utf8.decode(stored.bytes)) as Map<String, dynamic>;
    tampered['files'] = <String>['plaintext'];
    await File(stored.reference)
        .writeAsString(jsonEncode(tampered), flush: true);

    await expectLater(
      outbox.load(prepared.preview.diagnosticId),
      throwsA(isA<SupportBundleTransferFailure>()),
    );
  });

  test('manual export destination receives only an encrypted container',
      () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-export-');
    addTearDown(() => temporary.delete(recursive: true));
    final exportNow = DateTime.now().toUtc();
    final fixture = await _keySetFixture(exportNow);
    await File(
      '${temporary.path}${Platform.pathSeparator}support-key-set-v1.json',
    ).writeAsString(jsonEncode(fixture.envelope), flush: true);
    final destination = _RecordingExportDestination();
    final service = AppFirstSupportTicketService(
      apiBaseUrl: 'http://127.0.0.1:1/',
      supportDirectoryResolver: () async => temporary,
      supportSigningPublicKeysById: <String, String>{
        'root-test': fixture.signingPublicKey,
      },
      supportBundleExportDestination: destination,
      maxRequestAttempts: 1,
      connectionTimeout: const Duration(milliseconds: 100),
      requestTimeout: const Duration(milliseconds: 100),
    );
    final report = PokrovDiagnosticsPresenter.fromRuntime(
      hostPlatform: HostPlatform.windows, routeMode: RouteMode.fullTunnel,
      statusLabel: 'failed', warpState: 'disabled', now: exportNow,
      appVersion: '1.5.0', buildNumber: '4242', releaseChannel: 'private',
      candidateLabel: 'fixture', encryptedDeliveryAvailable: true,
      attemptedTransport: 'hysteria2',
      snapshot: const RuntimeSnapshot(
        hostPlatform: HostPlatform.windows, lane: RuntimeLane.windowsService,
        phase: RuntimePhase.configStaged, artifactDirectory: null,
        coreBinaryPath: null, helperBinaryPath: null, stagedConfigPath: null,
        supportsLiveConnect: true, canInitialize: false, canConnect: true,
        message: 'Bearer private-fixture https://private.invalid/profile',
        coreVersion: '1.2.15', dnsReady: false, coreEgressValidated: false, ipv4RouteCount: 0,
        ipv6RouteCount: 0, lastFailureKind: 'core_egress_dns_failed',
        egressProbeObservation: (stage: 'dns_setup', outcome: 'failed',
          errorDomain: 'winsock', errorCode: 10049, elapsedMs: 3,
          target: 'owned_api', ownerRemainingMsAtEntry: 2997,
          dnsAAccepted: false, httpLocalIsTun: false),
      ),
    );
    final prepared = report.preparedBundle;

    final result = await service.exportSupportBundle(
      hostPlatform: HostPlatform.windows,
      prepared: prepared,
    );

    final exported = destination.bundle;
    expect(result.state, SupportBundleExportState.exported);
    expect(result.fileName, '${prepared.preview.diagnosticId}.pokrov-support');
    expect(destination.platform, HostPlatform.windows);
    expect(exported, isNotNull);
    final decoded = jsonDecode(utf8.decode(exported!.bytes)) as Map;
    expect(decoded['algorithm'], 'X25519-HKDF-SHA256-AES-256-GCM');
    expect(decoded['diagnostic_id'], prepared.preview.diagnosticId);
    expect(decoded['ciphertext_b64'], isNotEmpty);
    expect(decoded, isNot(contains('files')));
    expect(decoded, isNot(contains('connection_state')));
    final agreement = X25519();
    final shared = await agreement.sharedSecretKey(
      keyPair: await agreement.newKeyPairFromSeed(List<int>.filled(32, 8)),
      remotePublicKey: SimplePublicKey(base64Url.decode(base64Url.normalize(
        decoded['ephemeral_public_key_b64'] as String)), type: KeyPairType.x25519),
    );
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: shared, nonce: utf8.encode(prepared.preview.diagnosticId),
      info: utf8.encode('pokrov-support-bundle-v1'),
    );
    List<int> bytes(String field) => base64Url.decode(base64Url.normalize(decoded[field] as String));
    final plaintext = await AesGcm.with256bits().decrypt(
      SecretBox(bytes('ciphertext_b64'), nonce: bytes('nonce_b64'), mac: Mac(bytes('mac_b64'))),
      secretKey: key, aad: utf8.encode(prepared.manifestSha256),
    );
    final payload = jsonDecode(utf8.decode(plaintext)) as Map;
    final files = (payload['files'] as List).cast<Map>();
    expect(files.map((file) => file['path']),
      ['build/identity.json', 'network/summary.json', 'redaction/report.json']);
    final network = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(
      files.singleWhere((file) => file['path'] == 'network/summary.json')['content_b64'] as String)))) as Map;
    expect(network['dns_state'], 'failed');
    expect(network['egress_state'], 'unknown');
    expect(network['connection_diagnostic'], containsPair('egress_error_code', 10049));
    expect(network['connection_diagnostic'], containsPair('egress_stage', 'dns_setup'));
    expect(network['connection_diagnostic'], containsPair('egress_dns_a_accepted', false));
    expect(network['connection_diagnostic'], containsPair('egress_http_local_is_tun', false));
    expect(network['connection_diagnostic'], containsPair('attempted_transport', 'hysteria2'));
    expect(utf8.decode(plaintext), isNot(contains('private-fixture')));
    expect(utf8.decode(plaintext), isNot(contains('private.invalid')));
  });

  test('expired recipient contract blocks both actions and a renewed contract recovers',
      () async {
    final temporary = await Directory.systemTemp.createTemp('pokrov-key-expiry-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final previousSecureStorage = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
    addTearDown(() async {
      FlutterSecureStoragePlatform.instance = previousSecureStorage;
      await server.close(force: true);
      await temporary.delete(recursive: true);
    });
    final current = DateTime.now().toUtc();
    final expired = await _keySetFixture(current.subtract(const Duration(days: 8)));
    final renewed = await _keySetFixture(current);
    var envelope = expired.envelope;
    var expiredApiResponse = false;
    var uploadRequests = 0;
    const uploadId = '01234567-89ab-4cde-8fab-0123456789ab';
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/client/session/start-trial':
            request.response.write(jsonEncode({
              'session': {'session_token': 'expiry-fixture-session',
                'account_id': 'expiry-fixture-account'},
              'provisioning': {'status': 'ready', 'sync_ok': true},
            }));
          case '/api/client/support/bundles/key-set':
            if (expiredApiResponse) {
              request.response.statusCode = HttpStatus.serviceUnavailable;
              request.response.headers.set('X-POKROV-Auth-Error', 'support_key_set_expired');
              request.response.write('{"detail":{"code":"support_key_set_expired"}}');
            } else {
              request.response.write(jsonEncode(envelope));
            }
          case '/api/client/support/bundles/upload-tickets':
            uploadRequests++;
            final upload = jsonDecode(body) as Map<String, dynamic>;
            request.response.write(jsonEncode({
              'upload_id': uploadId, 'upload_ticket': 'fixture-upload-ticket',
              'ticket_id': 57, 'next_offset': upload['size_bytes'],
              'status': 'uploading',
            }));
          case '/api/client/support/bundles/uploads/$uploadId/complete':
            request.response.write('{"status":"queued"}');
          default:
            request.response.statusCode = 404;
            request.response.write('{}');
        }
        await request.response.close();
      }
    }());
    final destination = _RecordingExportDestination();
    final service = AppFirstSupportTicketService(
      apiBaseUrl: 'http://127.0.0.1:${server.port}',
      supportDirectoryResolver: () async => temporary,
      supportSigningPublicKeysById: {
        'root-test': expired.signingPublicKey,
      },
      supportBundleExportDestination: destination,
      maxRequestAttempts: 1,
    );
    final prepared = const SupportBundleBuilder().prepare(
      snapshot: _snapshot(), profile: SupportDiagnosticProfile.summary,
      now: current,
    );
    final expiredFailure = throwsA(isA<SupportBundleFailure>().having(
      (error) => error.code, 'code', 'support_key_set_expired'));
    await expectLater(service.exportSupportBundle(
      hostPlatform: HostPlatform.windows, prepared: prepared), expiredFailure);
    expiredApiResponse = true;
    await expectLater(service.deliverSupportBundle(
      hostPlatform: HostPlatform.windows, prepared: prepared,
      caseSummary: 'Owned expiry regression'), expiredFailure);
    expect(destination.bundle, isNull);
    expect(await service.listPendingSupportBundles(), isEmpty);
    expect(uploadRequests, 0);

    envelope = renewed.envelope;
    expiredApiResponse = false;
    expect((await service.exportSupportBundle(
      hostPlatform: HostPlatform.windows, prepared: prepared)).state,
      SupportBundleExportState.exported);
    expect((await service.deliverSupportBundle(
      hostPlatform: HostPlatform.windows, prepared: prepared,
      caseSummary: 'Owned expiry regression')).state,
      SupportBundleDeliveryState.queued);
    expect(uploadRequests, 1);
    expect(await service.listPendingSupportBundles(), isEmpty);
  });
}

Future<VerifiedSupportRecipient> _recipient(DateTime now) async {
  return (await _keySetFixture(now)).recipient;
}

Future<
    ({
      Map<String, Object?> envelope,
      String signingPublicKey,
      VerifiedSupportRecipient recipient,
    })> _keySetFixture(DateTime now) async {
  final signing = Ed25519();
  final signingPair = await signing.newKeyPairFromSeed(List<int>.filled(32, 7));
  final signingPublic = await signingPair.extractPublicKey();
  final recipientPair = await X25519().newKeyPairFromSeed(List<int>.filled(32, 8));
  final recipientPublic = await recipientPair.extractPublicKey();
  final payload = <String, Object?>{
    'expires_at': now.add(const Duration(days: 7)).toIso8601String(),
    'issued_at': now.subtract(const Duration(minutes: 1)).toIso8601String(),
    'keys': <Object?>[
      <String, Object?>{
        'algorithm': 'X25519-HKDF-SHA256-AES-256-GCM',
        'key_id': 'support-test-1',
        'not_after': now.add(const Duration(days: 6)).toIso8601String(),
        'public_key_b64': _b64(recipientPublic.bytes),
      },
    ],
    'schema_version': 1,
    'type': 'pokrov.support.key_set',
  };
  final payloadBytes = utf8.encode(jsonEncode(payload));
  final signature = await signing.sign(payloadBytes, keyPair: signingPair);
  final signingPublicKey = _b64(signingPublic.bytes);
  final envelope = <String, Object?>{
    'algorithm': 'Ed25519',
    'key_id': 'root-test',
    'payload_b64': _b64(payloadBytes),
    'schema_version': 1,
    'signature_b64': _b64(signature.bytes),
  };
  final keySet = await SupportSignedContractVerifier(
    signingPublicKeysById: <String, String>{
      'root-test': signingPublicKey,
    },
  ).verifyKeySet(
    envelope,
    now: now,
  );
  return (
    envelope: envelope,
    signingPublicKey: signingPublicKey,
    recipient: keySet.activeRecipient(now),
  );
}

DiagnosticSnapshot _snapshot({String buildId = 'candidate-test'}) =>
    DiagnosticSnapshot(
      build: DiagnosticBuildSummary(
        platform: 'windows',
        appVersion: '1.2.0',
        buildId: buildId,
        channel: 'stable',
      ),
      network: DiagnosticNetworkSummary(
        routeMode: 'all_except_ru',
        connectionState: 'degraded',
        hostHealth: 'healthy',
        dnsState: 'healthy',
        egressState: 'failed',
        warpState: 'fallback',
      ),
    );

String _b64(List<int> value) => base64UrlEncode(value).replaceAll('=', '');

final class _RecordingExportDestination
    implements SupportBundleExportDestination {
  HostPlatform? platform;
  EncryptedSupportBundle? bundle;

  @override
  Future<bool> save({
    required HostPlatform hostPlatform,
    required EncryptedSupportBundle bundle,
  }) async {
    platform = hostPlatform;
    this.bundle = bundle;
    return true;
  }
}
