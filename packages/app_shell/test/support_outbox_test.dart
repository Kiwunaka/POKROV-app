import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_first_runtime_bootstrap.dart';
import 'package:pokrov_core_domain/core_domain.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('lost receipt survives restart, isolates accounts and keeps the original message id', () async {
    final original = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() {
      HttpOverrides.global = overrides;
      FlutterSecureStoragePlatform.instance = original;
    });
    final directory = await Directory.systemTemp.createTemp('support-outbox-');
    addTearDown(() => directory.delete(recursive: true));
    const host = HostPlatform.windows;
    final file = File('${directory.path}/app-first-session-windows.json');
    Future<void> account(String name) => file.writeAsString(jsonEncode({
          'schema_version': 1,
          'install_id': 'support-test',
          'account_id': name,
          'session_token_storage': 'secure',
          'managed_manifest_path': '/api/client/profile/managed',
        }));
    final store = MemoryAppFirstSessionSecretStore();
    await account('first');
    await store.writeSessionToken(hostPlatform: host, installId: 'support-test', sessionToken: 'test-only');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    final paths = <String>[];
    var loseResponse = true;
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      paths.add(request.uri.path);
      requests.add(jsonDecode(body) as Map<String, dynamic>);
      if (loseResponse) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"ticket":{"id":22,"status":"open","assistant_only":true,"version":3}}');
      await request.response.close();
    });
    AppFirstSupportTicketService start() => AppFirstSupportTicketService(
        bootstrapper: AppFirstRuntimeBootstrapper(
            apiBaseUrl: 'http://127.0.0.1:${server.port}/',
            supportDirectoryResolver: () async => directory,
            sessionSecretStore: store,
            maxRequestAttempts: 1));
    final service = start();
    await expectLater(
        service.createTicket(
          hostPlatform: host,
          routeMode: RouteMode.allExceptRu,
          statusLabel: '',
          body: 'Вопрос о доступе',
          clientMessageId: 'offline-ticket-0001',
        ),
        throwsA(isA<SupportPendingFailure>()));
    expect(requests, hasLength(1));
    expect(requests.single, isNot(contains('media_payload')));
    final restarted = start().outbox;
    expect((await restarted.pending(host)).single.text, 'Вопрос о доступе');
    await account('second');
    await restarted.flush(host);
    expect(await restarted.pending(host), isEmpty);
    expect(requests, hasLength(1));
    await account('first');
    loseResponse = false;
    final delivered = restarted.events.first;
    restarted.setActive(host, true);
    restarted.setActive(host, true);
    expect((await delivered.timeout(const Duration(seconds: 5))).ticketId, 22);
    restarted.setActive(host, false);
    expect(requests, hasLength(2));
    expect(requests[0], requests[1]);
    expect(paths, ['/api/tickets', '/api/tickets']);
    expect(await restarted.pending(host), isEmpty);

    loseResponse = true;
    await expectLater(
        service.sendMessage(
            hostPlatform: host,
            ticketId: 22,
            body: 'Проверенная сводка',
            requestOperator: true,
            expectedVersion: 3,
            clientMessageId: 'offline-message-0002'),
        throwsA(isA<SupportPendingFailure>()));
    expect(paths.last, '/api/tickets/22/messages');
    expect(requests.last['expected_version'], 3);
    await restarted.cancel((await restarted.pending(host)).single);
    loseResponse = false;
    await restarted.flush(host);
    expect(requests, hasLength(3));
    expect(await restarted.pending(host), isEmpty);
  });
}
