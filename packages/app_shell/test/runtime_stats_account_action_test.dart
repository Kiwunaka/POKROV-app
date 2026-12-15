import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_first_runtime_bootstrap.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart';
import 'package:pokrov_observability_runtime/observability_runtime.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('startup failures keep their original network across login and retry without an identity', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    final directory = await Directory.systemTemp.createTemp('startup-diagnostics-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    const channel = MethodChannel('space.pokrov/runtime_engine');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var network = 'wifi';
    messenger.setMockMethodCallHandler(channel, (call) async =>
        call.method == 'runtimeEngine.candidateNetwork' ? {'network_class': network} : null);
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      HttpOverrides.global = previous;
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    const platform = HostPlatform.windows;
    final reports = <Map<String, dynamic>>[];
    var accepted = false;
    var activationCalls = 0;
    final deliveryFailed = Completer<void>();
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/auth/email/otp/start':
            request.response.statusCode = 503;
            request.response.write('{"message":"private-fixture"}');
          case '/api/client/session/start-trial':
            if (++activationCalls == 1) {
              request.response.statusCode = 503;
              request.response.write('{}');
            } else {
              request.response.write(jsonEncode({'session': {'session_token': 'fixture', 'account_id': 'qa-account'},
                'provisioning': {'status': 'ready', 'sync_ok': true}}));
            }
          case '/api/redeem':
            request.response.write('{"ok":true,"kind":"promo","result":{}}');
          case '/api/public/diagnostics/startup':
            expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
            expect(request.headers.value(HttpHeaders.cookieHeader), isNull);
            expect(request.uri.query, isEmpty);
            reports.add(jsonDecode(body) as Map<String, dynamic>);
            request.response.statusCode = accepted ? 200 : 503;
            request.response.write(accepted ? '{"ok":true}' : '{}');
            if (!deliveryFailed.isCompleted) deliveryFailed.complete();
          default:
            request.response.statusCode = 404;
        }
        await request.response.close();
      }
    }());
    final secrets = MemoryAppFirstSessionSecretStore();
    AppFirstRuntimeBootstrapper restart() => AppFirstRuntimeBootstrapper(
      sessionSecretStore: secrets,
      apiBaseUrl: 'http://127.0.0.1:${server.port}/', supportDirectoryResolver: () async => directory,
      delayScheduler: (_) async {},
    );
    final first = restart();
    Future<void> failedLogin(AppFirstRuntimeBootstrapper app) => expectLater(
        app.requestEmailLoginCode(hostPlatform: platform, email: 'private-fixture@example.invalid'),
        throwsA(isA<BootstrapFailure>()));
    await failedLogin(first);
    expect(first.connectionDiagnostics.startupReceipt.value, isNull);
    await first.connectionDiagnostics.setEnabled(platform, true);
    await failedLogin(first);
    await deliveryFailed.future.timeout(const Duration(seconds: 4));
    final initial = reports.single;
    expect(initial['operation'], 'email_start');
    expect(initial['network_class'], 'wifi');
    expect(initial['outcome'], 'failed');
    expect(first.connectionDiagnostics.startupReceipt.value?.delivered, isFalse);
    network = 'cellular';
    accepted = true;
    final resumed = restart();
    await resumed.connectionDiagnostics.enabled(platform);
    await resumed.redeemCode(hostPlatform: platform, code: 'fixture-code');
    await resumed.connectionDiagnostics.start(platform, null);
    final until = DateTime.now().add(const Duration(seconds: 4));
    while (resumed.connectionDiagnostics.startupReceipt.value?.delivered != true &&
        DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(reports, hasLength(3));
    expect(reports[1], initial);
    expect(reports.last, containsPair('outcome', 'recovered'));
    expect(reports.last['cause'], 'server');
    expect(reports.last['attempts'], 2);
    expect(reports.last['network_class'], 'cellular');
    expect(reports.last['code'], isNot(initial['code']));
    expect(jsonEncode(reports), isNot(matches('private-fixture|qa-account|install_id|session|device_id|email@')));
    accepted = false;
    await failedLogin(resumed);
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (reports.length == 3 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(reports, hasLength(4));
    await resumed.connectionDiagnostics.setEnabled(platform, false);
    expect(resumed.connectionDiagnostics.startupReceipt.value, isNull);
    final stored = File('${directory.path}/connection-diagnostics-startup-windows.json');
    expect(jsonDecode(await stored.readAsString())['pending'], isEmpty);
    await resumed.connectionDiagnostics.setEnabled(platform, true);
    expect(jsonDecode(await stored.readAsString())['pending'], isEmpty);
  });

  test('detailed diagnostics retry after restart and opt-out clears pending reports', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final directory = await Directory.systemTemp.createTemp('pokrov-connect-stats-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
      HttpOverrides.global = previousOverrides;
    });
    const platform = HostPlatform.windows;
    final reports = <Map<String, dynamic>>[];
    var accepts = false;
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/client/session/start-trial':
            request.response.write(jsonEncode({'session': {
              'session_token': 'fixture-token', 'account_id': 'fixture-account'},
              'provisioning': {'status': 'ready', 'sync_ok': true}}));
          case '/api/redeem':
            request.response.write('{"ok":true,"kind":"promo","result":{}}');
          case '/api/client/runtime/stats':
            final report = jsonDecode(body) as Map<String, dynamic>;
            if (accepts) reports.add(report);
            request.response.statusCode = accepts ? HttpStatus.ok : HttpStatus.serviceUnavailable;
            request.response.write(accepts ? '{"ok":true}' : '{}');
          default:
            request.response.statusCode = 404;
        }
        await request.response.close();
      }
    }());
    final secrets = MemoryAppFirstSessionSecretStore();
    AppFirstRuntimeBootstrapper restart() => AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: secrets,
      delayScheduler: (_) async {},
    );
    await File('${directory.path}/connection-diagnostics-setting-windows.json')
        .writeAsString('{"enabled":true}');
    final original = restart();
    await original.redeemCode(hostPlatform: platform, code: 'fixture-code');
    expect(await original.connectionDiagnostics.enabled(platform), isFalse,
        reason: 'the old detailed-only preference cannot grant the wider consent');
    accepts = true;
    expect(await original.reportRuntimeStats(hostPlatform: platform,
        runtimePhase: 'failed', connected: false), isFalse);
    expect(reports, isEmpty);
    accepts = false;
    await original.connectionDiagnostics.setEnabled(platform, true);
    await original.connectionDiagnostics.start(platform, null);
    final attempt = original.connectionDiagnostics.beginAttempt(platform, 1)!;
    final outbox = File('${directory.path}/runtime-stats-outbox-windows.json');
    attempt.enter(ConnectionDiagnosticStage.profile);
    final until = DateTime.now().add(const Duration(seconds: 2));
    while (!await outbox.exists() && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    List<Map> pending() => (jsonDecode(outbox.readAsStringSync())['records'] as List)
        .map((record) => record['body'] as Map).toList();
    final early = pending().single;
    expect(early['runtime_phase'], 'connect_trace');
    expect((early['connection_trace']['points'] as List).single, containsPair('outcome', 'started'));
    expect(early['attempt_number'], 1);
    attempt.recordCandidate('de2', 'vless_reality',
      const SmartConnectCandidateProbeResult.failure('timeout', duration: Duration(milliseconds: 30),
        probeStage: 'tls_handshake'));
    attempt.enter(ConnectionDiagnosticStage.core);
    attempt.enter(ConnectionDiagnosticStage.egress);
    await attempt.finish('failed', errorCode: 'EGRESS-001');
    Map pendingDiagnostic() => pending().singleWhere((record) => record['runtime_phase'] == 'connect_diagnostic');
    final delayed = pendingDiagnostic();
    expect(delayed['connected'], isNull);
    expect(delayed['attempt_number'], 1);
    final recovering = restart();
    await recovering.connectionDiagnostics.start(platform, PreviousExitReport(
      kind: PreviousExitKind.crash, runId: 'diagnostic-test', occurredAtUtc: DateTime.now().toUtc(),
      errorCode: 'CRASH-001', crashSignature: '0123456789abcdef', breadcrumbs: const [],
    ));
    accepts = true;
    expect(await recovering.reportRuntimeStats(hostPlatform: platform,
      runtimePhase: 'app_opened', connected: false), isTrue);
    expect(reports.singleWhere((report) => report['runtime_phase'] == 'connect_diagnostic'), delayed);
    final trace = reports.where((report) => report['runtime_phase'] == 'connect_trace')
      .expand((report) => (report['connection_trace']['points'] as List).cast<Map>()).toList();
    expect(trace.where((point) => point['kind'] == 'candidate').single,
      allOf(containsPair('transport', 'vless_reality'), containsPair('stage', 'tls_handshake')));
    expect(trace.map((point) => point['sequence']).toSet().length, trace.length);
    expect(reports.singleWhere((report) => report['runtime_phase'] == 'exit_diagnostic')['exit_diagnostic'],
      containsPair('kind', 'dart_crash'));
    accepts = false;
    final second = recovering.connectionDiagnostics.beginAttempt(platform, 2)!;
    second.enter(ConnectionDiagnosticStage.profile);
    await second.finish('failed', errorCode: 'API-002');
    expect(pendingDiagnostic()['attempt_number'], 2);
    expect(pending().any((record) => record['runtime_phase'] == 'connect_trace'), isTrue);
    await recovering.reportRuntimeStats(hostPlatform: platform, runtimePhase: 'failed', connected: false);
    expect(pending().any((record) => record['runtime_phase'] == 'failed'), isTrue);
    await recovering.connectionDiagnostics.setEnabled(platform, false);
    final fresh = restart();
    final disabled = fresh.connectionDiagnostics;
    expect(await disabled.enabled(platform), isFalse);
    expect(disabled.beginAttempt(platform, 3), isNull);
    expect((jsonDecode(outbox.readAsStringSync()) as Map)['records'], isEmpty);
    reports.clear();
    accepts = true;
    await fresh.reportRuntimeStats(hostPlatform: platform, runtimePhase: 'app_opened', connected: false);
    expect(reports, isEmpty);
    await disabled.setEnabled(platform, true);
    await disabled.start(platform, null);
    await fresh.reportRuntimeStats(hostPlatform: platform, runtimePhase: 'app_opened', connected: false);
    expect(reports.map((report) => report['runtime_phase']), ['app_opened']);
    accepts = false;
    for (final number in [4, 5]) {
      final attempt = disabled.beginAttempt(platform, number)!;
      attempt.enter(ConnectionDiagnosticStage.profile);
      if (number == 5) {
        attempt.recordCandidate('de', 'vless_reality',
            const SmartConnectCandidateProbeResult.failure('timeout', duration: Duration(milliseconds: 20)));
        attempt.enter(ConnectionDiagnosticStage.routeSwitch);
      }
      attempt.recordFirstConnect({'rights_ms': 950, 'profile_ms': 1110, 'reserve_wait_ms': 100,
        'ready_exits': 2, 'ready_bridges': 1});
      attempt.enter(ConnectionDiagnosticStage.core);
      attempt.recordTunnelStart(83);
      await attempt.finish('verified', node: 'nl', egressDurationMs: 120);
      final rows = pending().where((row) => row['attempt_number'] == number);
      final result = rows.singleWhere((row) => row['runtime_phase'] == 'connect_diagnostic');
      final steps = result['connection_diagnostic']['steps'] as List;
      expect(result['connection_diagnostic']['first_connect'], containsPair('tunnel_start_ms', 83));
      expect(steps.last, containsPair('stage', 'egress'));
      expect(result['selected_node_code'], 'nl');
      final points = rows.where((row) => row['runtime_phase'] == 'connect_trace')
          .expand((row) => (row['connection_trace']['points'] as List).cast<Map>()).toList();
      if (number == 4) {
        expect(steps, hasLength(1));
        expect(points.single['outcome'], 'started');
      } else {
        expect(steps.map((step) => step['stage']), contains('route_switch'));
        expect(points.singleWhere((point) => point['kind'] == 'candidate')['passed'], isFalse);
      }
    }
    await disabled.setEnabled(platform, false);
  });

  test('account-action diagnostics survive the real runtime stats outbox', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final directory = await Directory.systemTemp.createTemp('pokrov-action-stats-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await directory.delete(recursive: true);
      HttpOverrides.global = previousOverrides;
    });
    final reports = <Map<String, dynamic>>[];
    var denialCode = 'device_limit_reached';
    var denialHeader = '';
    const requestId = '11111111-1111-4111-8111-111111111111';
    unawaited(() async {
      await for (final request in server) {
        final body = await utf8.decoder.bind(request).join();
        request.response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/client/session/start-trial':
            request.response.write(jsonEncode({'session': {
              'session_token': 'fixture-token', 'account_id': 'fixture-account'},
              'provisioning': {'status': 'ready', 'sync_ok': true}}));
          case '/api/redeem':
            request.response.write('{"ok":true,"kind":"promo","result":{}}');
          case '/api/client/device-pairing/claim':
            request.response.statusCode = 409;
            request.response.headers.set('X-Request-ID', requestId);
            if (denialHeader.isNotEmpty) request.response.headers.set('X-POKROV-Error', denialHeader);
            request.response.write(jsonEncode({'detail': {'code': denialCode,
              'message': 'Private server response must not enter diagnostics'}}));
          case '/api/client/runtime/stats':
            reports.add(jsonDecode(body) as Map<String, dynamic>);
            request.response.write('{"ok":true}');
          default:
            request.response.statusCode = 404;
        }
        await request.response.close();
      }
    }());
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${server.port}/',
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
    );
    await bootstrapper.redeemCode(hostPlatform: HostPlatform.windows, code: 'fixture-code');
    await bootstrapper.connectionDiagnostics.setEnabled(HostPlatform.windows, true);
    expect(await bootstrapper.reportRuntimeStats(
      hostPlatform: HostPlatform.windows, runtimePhase: 'failed', connected: false,
      errorCode: 'pairing_claim_failed', failureKind: 'request_timeout',
      failureOperation: 'device_pairing_claim',
    ), isTrue);
    final report = reports.single;
    expect(report['failure_kind'], 'request_timeout');
    expect(report['failure_operation'], 'device_pairing_claim');
    expect(report.containsKey('failure_http_status'), isFalse);
    expect(jsonEncode(report), isNot(contains('fixture-code')));
    expect(await bootstrapper.reportRuntimeStats(
      hostPlatform: HostPlatform.windows, runtimePhase: 'failed', connected: false,
      errorCode: 'redeem_failed', failureKind: 'unknown',
      failureOperation: 'redeem', failureHttpStatus: 410,
    ), isTrue);
    expect((reports.last['failure_operation'], reports.last['failure_http_status']), ('redeem', 410));

    Future<BootstrapFailure> claimFailure() async {
      try {
        await bootstrapper.claimDevicePairingCode(hostPlatform: HostPlatform.windows, code: 'ABCD-9XYZ');
      } on BootstrapFailure catch (failure) {
        return failure;
      }
      throw StateError('the fixture must reject this claim');
    }
    final limited = await claimFailure();
    expect(limited.reason, PortalFailureReason.deviceLimitReached);
    expect(limited.operationalErrorCode, 'AUTH-004');
    expect(limited.message,
        'Все места заняты. Выбери устройство, которое хочешь заменить.');
    expect(limited.requestId, requestId);
    expect(await bootstrapper.reportRuntimeStats(
      hostPlatform: HostPlatform.windows, runtimePhase: 'failed', connected: false,
      errorCode: 'pairing_claim_failed', failureOperation: 'device_pairing_claim',
      failureHttpStatus: limited.statusCode, failureReason: limited.reason,
      failureRequestId: limited.requestId,
    ), isTrue);
    expect(reports.last['failure_reason'], 'device_limit_reached');
    expect(reports.last['failure_request_id'], requestId);
    expect(jsonEncode(reports.last), isNot(contains('Private server response')));
    denialCode = 'pairing_code_used';
    final used = await claimFailure();
    expect(used.reason, PortalFailureReason.pairingCodeUsed);
    expect(used.message, contains('уже использован'));
    expect(used.message, isNot(contains('Лимит устройств')));
    denialHeader = 'access_key_revoked';
    final revoked = await claimFailure();
    expect(revoked.reason, PortalFailureReason.accessKeyRevoked);
    expect(revoked.message, contains('отозван'));
    denialHeader = 'active_access_required';
    final accessRequired = await claimFailure();
    expect(accessRequired.reason, PortalFailureReason.activeAccessRequired);
    expect(accessRequired.message, contains('нужен действующий доступ'));
    expect(accessRequired.message, isNot(contains('истёк')));
    expect(accessRequired.message, isNot(contains('заблокирован')));
    denialHeader = '';
    denialCode = 'private_unknown_reason';
    final unknown = await claimFailure();
    expect(unknown.reason, isNull);
    expect(unknown.message, contains('Код обращения: $requestId'));
    expect(await bootstrapper.reportRuntimeStats(
      hostPlatform: HostPlatform.windows, runtimePhase: 'failed', connected: false,
      errorCode: 'pairing_claim_failed', failureOperation: 'device_pairing_claim',
      failureHttpStatus: unknown.statusCode, failureReason: unknown.reason,
      failureRequestId: unknown.requestId,
    ), isTrue);
    expect(reports.last.containsKey('failure_reason'), isFalse);
    expect(reports.last['failure_request_id'], requestId);
    expect(jsonEncode(reports.last), isNot(contains('private_unknown_reason')));
    expect(await bootstrapper.reportRuntimeStats(
      hostPlatform: HostPlatform.windows, runtimePhase: 'failed', connected: false,
      errorCode: 'pairing_claim_failed', failureRequestId: 'private-invalid-id',
    ), isTrue);
    expect(reports.last.containsKey('failure_request_id'), isFalse);
  });
}
