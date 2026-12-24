import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_app_shell/src/shell/managed_profile_cache.dart';

class _DelayedStorage extends TestFlutterSecureStoragePlatform {
  _DelayedStorage(super.data);
  bool pending = true;

  @override
  Future<String?> read({required String key, required Map<String, String> options}) async {
    if (pending && key.startsWith('pokrov.app_first.session.')) {
      pending = false;
      return null;
    }
    return super.read(key: key, options: options);
  }
}

class _CountingCache extends ManagedProfileCache {
  int clears = 0;
  @override
  Future<void> clear(String platform) async {
    clears += 1;
  }
}

class _Fixture {
  _Fixture(this.directory, this.server);
  final Directory directory;
  final HttpServer server;
  final secrets = MemoryAppFirstSessionSecretStore();
  final cache = _CountingCache();
  final entered = Completer<void>();
  final release = Completer<void>();
  final authorized = <String>[];
  String pausedPath = '/api/client/session/start-trial';
  String cabinetUrl = 'https://app.pokrov.space/?handoff_token=synthetic-A-handoff';
  bool expiredReply = false;
  bool rejectInitialAccess = false;
  bool rejectRefresh = false;
  bool rejectInitialBonusAccess = false;
  String initialBonusAccess = 'A-access';
  int rejectRefreshCount = 0;
  int rewards = 0;
  int starts = 0;
  String? firstProof;
  bool interruptedTrial = false;
  bool busyTrial = false;
  bool requireRecovery = false;
  bool proofOutsideTrial = false;
  bool proofReused = false;
  int refreshes = 0;
  int resumes = 0;
  bool rejectKey = false;
  bool unavailable = false;
  static final deviceKey = 'pkr_dk_${'x' * 64}';
  final emailRequests = <String>[];
  final recoveryInstalls = <String>[];
  static const install = 'synthetic-install';
  File get file => File('${directory.path}/app-first-session-windows.json');
  late final bootstrapper = AppFirstRuntimeBootstrapper(
    apiBaseUrl: 'http://127.0.0.1:${server.port}/',
    supportDirectoryResolver: () async => directory,
    sessionSecretStore: secrets,
    managedProfileCache: cache,
    deviceNameResolver: (_) async => 'Synthetic device',
    maxRequestAttempts: 1,
    requestTimeout: const Duration(seconds: 5),
  );

  static Future<_Fixture> create() async {
    final directory =
        await Directory.systemTemp.createTemp('pokrov-session-fence-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = _Fixture(directory, server);
    server.listen((request) {
      unawaited(fixture.handle(request));
    });
    addTearDown(() async {
      if (!fixture.release.isCompleted) fixture.release.complete();
      await server.close(force: true);
      await directory.delete(recursive: true);
    });
    await fixture.state('', '');
    return fixture;
  }

  Future<void> state(String account, String access,
      {String? refresh, bool loggedOut = false}) async {
    if (access.isEmpty) {
      await secrets.deleteSessionToken(
          hostPlatform: HostPlatform.windows, installId: install);
    } else {
      await secrets.writeSessionPair(
          hostPlatform: HostPlatform.windows,
          installId: install,
          pair: AppFirstSessionCredentials(
              accessToken: access, refreshToken: refresh ?? '$access-refresh'));
    }
    await file.writeAsString(jsonEncode({
      'version': 1,
      'install_id': install,
      'account_id': account,
      if (access.isNotEmpty || loggedOut) 'session_token_storage': 'secure',
      'managed_manifest_path': '/api/client/profile/managed',
      'profile_revision': 'profile-$account',
    }));
  }

  Future<void> handle(HttpRequest request) async {
    final body = await utf8.decoder.bind(request).join();
    final path = request.uri.path;
    final proof = request.headers.value('X-POKROV-Bootstrap-Proof');
    if (proof != null && (path != '/api/client/session/start-trial' || body.contains(proof))) {
      proofOutsideTrial = true;
    }
    final authorization =
        request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (path == '/api/client/subscription') authorized.add(authorization);
    if (path == pausedPath && !entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    request.response.headers.contentType = ContentType.json;
    if (path == '/api/auth/email/otp/start') {
      expect(authorization, isEmpty);
      emailRequests.add((jsonDecode(body) as Map)['email'] as String);
      request.response.write('{"ok":true,"otp_requested":true}');
    } else if (path == '/api/auth/email/otp/finish') {
      expect(authorization, isEmpty);
      final payload = jsonDecode(body) as Map;
      expect(payload['email'], 'account@example.invalid');
      expect(payload['code'], '123456');
      recoveryInstalls.add(payload['install_id'] as String);
      request.response.write(jsonEncode({'ok': true, 'session': {
        'access_token': 'recovered-access', 'refresh_token': 'recovered-refresh',
        'account_id': 'A', 'canonical_account_id': 'A', 'scope': 'client',
      }}));
    } else if (path == '/api/client/session/start-trial') {
      starts += 1;
      proofReused = firstProof != null && firstProof == proof;
      firstProof ??= proof;
      if (busyTrial && starts == 1) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.headers.set('X-POKROV-Error', 'trial_busy');
        request.response.headers.set(HttpHeaders.retryAfterHeader, '2');
        request.response.write('{}');
        await request.response.close();
        return;
      }
      if (interruptedTrial && starts == 1) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        await socket.close();
        return;
      }
      if (requireRecovery) {
        request.response.statusCode = HttpStatus.conflict;
        request.response.headers.set('X-POKROV-Auth-Error', 'device_recovery_required');
        request.response.write('{}');
        await request.response.close();
        return;
      }
      request.response.write(jsonEncode({
        'session': {
          'access_token': 'trial-access',
          'refresh_token': 'trial-refresh',
          'account_id': 'A'
        },
        'provisioning': {'status': 'ready', 'sync_ok': true}
      }));
    } else if (path == '/api/client/session/device-key') {
      expect(authorization, startsWith('Bearer '));
      expect((jsonDecode(body) as Map)['refresh_token'], isNotEmpty);
      request.response.write(jsonEncode({'device_key': deviceKey}));
    } else if (path == '/api/client/session/resume') {
      resumes++;
      expect(authorization, isEmpty);
      expect(jsonDecode(body), {'install_id': install, 'device_key': deviceKey});
      if (unavailable) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.write('{}');
      } else if (rejectKey) {
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set('X-POKROV-Auth-Error', 'session_revoked');
        request.response.write('{}');
      } else {
        request.response.write(jsonEncode({'session': {
          'scope': 'client', 'canonical_account_id': 'A',
          'access_token': 'restored-access', 'refresh_token': 'restored-refresh',
        }}));
      }
    } else if (path == '/api/client/session/refresh') {
      refreshes += 1;
      if (rejectRefresh || refreshes <= rejectRefreshCount) {
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set('X-POKROV-Auth-Error', 'refresh_token_invalid');
        request.response.write('{"detail":"Invalid refresh token"}');
      } else {
        request.response.write(jsonEncode({
          'session': {
            'access_token': 'renewed-access',
            'refresh_token': 'renewed-refresh',
            'account_id': 'A'
          }
        }));
      }
    } else if (path == '/api/client/cabinet-token') {
      request.response.write(jsonEncode({
        'token': 'synthetic-A-handoff',
        'handoff_url': cabinetUrl,
        'expires_in': 60,
        'target_path': '/',
        'scope': 'cabinet_handoff',
      }));
    } else if (path == '/api/client/device-pairing/claim') {
      request.response.write(jsonEncode({
        'ok': true,
        'canonical_account_id': 'B',
        'session': {
          'account_id': 'B',
          'access_token': 'B-paired-access',
          'refresh_token': 'B-paired-refresh',
        },
      }));
    } else if (path == '/api/client/telegram/link') {
      request.response.write(jsonEncode({
        'ok': true,
        'start_code': 'synthetic-A-link',
        'bot_url': 'https://t.me/pokrov_bot?start=synthetic-A-link',
      }));
    } else if (path == '/api/bonuses/summary') {
      if (rejectInitialBonusAccess && authorization == 'Bearer $initialBonusAccess') {
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set('X-POKROV-Auth-Error', 'access_expired');
        request.response.write('{"detail":"Access token expired"}');
      } else {
        request.response.write('{"referral_code":"synthetic-A-bonus"}');
      }
    } else if (path == '/api/bonuses/wheel/spin') {
      rewards += 1;
      request.response.write('{"ok":true,"reward_days":1}');
    } else if (path == '/api/channel/subscriber/check' ||
        path == '/api/bonuses/channel/claim') {
      request.response.write('{"ok":true,"claim_required":true,"bonus_days":5,"premium_days":5}');
    } else if (path == '/api/client/subscription') {
      if (rejectInitialAccess && authorization == 'Bearer old-access') {
        request.response.statusCode = HttpStatus.unauthorized;
        request.response.headers.set('X-POKROV-Auth-Error', 'access_expired');
        request.response.write('{"detail":"Access token expired"}');
      } else {
        request.response.write(jsonEncode({
          'lane': expiredReply ? 'expiredOrBlocked' : 'paid',
          'access_state': expiredReply ? 'expired' : 'paid_unlimited',
          'days_left': 30,
        }));
      }
    } else {
      request.response.statusCode = HttpStatus.notFound;
      request.response.write('{}');
    }
    await request.response.close();
  }

  Future<void> expectState(String account, String access) async {
    final state = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    expect(state['account_id'], account);
    final pair = await secrets.readSessionPair(
        hostPlatform: HostPlatform.windows, installId: install);
    expect(pair?.accessToken ?? '', access);
  }

  Future<void> wait() => entered.future.timeout(const Duration(seconds: 5));
  Future<ClientSubscriptionInfo> fetch() =>
      bootstrapper.fetchClientSubscription(hostPlatform: HostPlatform.windows);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
  });
  final changed =
      isA<BootstrapFailure>().having((e) => e.code, 'code', 'session_changed');

  test('notification cache owner follows the local account and install', () async {
    final f = await _Fixture.create();
    await f.state('A', 'A-access');
    final owner = await f.bootstrapper.notificationCacheOwner(hostPlatform: HostPlatform.windows);
    expect(jsonDecode(owner!), ['A', _Fixture.install]);
    expect(owner, isNot(contains('A-access')));
    await f.state('A', 'rotated-access');
    expect(await f.bootstrapper.notificationCacheOwner(hostPlatform: HostPlatform.windows), owner);
    await f.state('B', 'B-access');
    expect(await f.bootstrapper.notificationCacheOwner(hostPlatform: HostPlatform.windows), isNot(owner));
    await f.state('B', '', loggedOut: true);
    expect(await f.bootstrapper.notificationCacheOwner(hostPlatform: HostPlatform.windows), isNull);
  });

  test('cabinet requires an existing session and its exact website handoff', () async {
    final f = await _Fixture.create();
    f.pausedPath = '';
    Future<CabinetHandoff> open() => f.bootstrapper.createCabinetHandoff(
      hostPlatform: HostPlatform.windows, targetPath: '/programs/#competitor_switch');
    await expectLater(open(), throwsA(isA<BootstrapFailure>()
        .having((error) => error.code, 'code', 'login_required')));
    expect(f.starts, 0);
    await f.state('A', 'A-access');
    f.cabinetUrl = 'https://t.me/programs/?handoff_token=synthetic-A-handoff#competitor_switch';
    await expectLater(open(), throwsA(isA<BootstrapFailure>()));
    f.cabinetUrl = 'https://app.pokrov.space/programs/?handoff_token=synthetic-A-handoff#competitor_switch';
    expect((await open()).handoffUrl, Uri.parse(f.cabinetUrl));
  });

  test('late cabinet handoff cannot open the previous account', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/cabinet-token';
    await f.state('A', 'A-access');
    final pending = f.bootstrapper.createCabinetHandoff(
      hostPlatform: HostPlatform.windows);
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
  });

  test('late Telegram link cannot link the previous account', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/telegram/link';
    await f.state('A', 'A-access');
    final pending = f.bootstrapper.createTelegramLink(
      hostPlatform: HostPlatform.windows);
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
  });

  test('late Telegram bonus replies cannot publish after pairing another account', () async {
    for (final path in ['/api/channel/subscriber/check', '/api/bonuses/channel/claim']) {
      final f = await _Fixture.create();
      f.pausedPath = path;
      await f.state('A', 'A-access');
      final pending = path == '/api/channel/subscriber/check'
          ? f.bootstrapper.checkChannelBonus(hostPlatform: HostPlatform.windows)
          : f.bootstrapper.claimChannelBonus(hostPlatform: HostPlatform.windows);
      final assertion = expectLater(pending, throwsA(changed));
      await f.wait();
      final paired = await f.bootstrapper.claimDevicePairingCode(
          hostPlatform: HostPlatform.windows, code: 'ABCD-2345');
      expect(paired.accountId, 'B');
      f.release.complete();
      await assertion;
    }
  });

  test('late bonus history cannot publish the previous account summary', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/bonuses/history';
    await f.state('A', 'A-access');
    final pending = f.bootstrapper.fetchBonusSummary(
      hostPlatform: HostPlatform.windows);
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
  });

  test('accepted reward is not repeated or published after terminal session rejection', () async {
    final f = await _Fixture.create();
    await f.state('A', 'A-access');
    f.rejectInitialBonusAccess = true;
    f.rejectRefreshCount = 1;

    await expectLater(
      f.bootstrapper.spinBonusWheel(hostPlatform: HostPlatform.windows),
      throwsA(isA<BootstrapFailure>().having(
        (error) => error.code, 'code', 'device_recovery_required')),
    );
    expect(f.rewards, 1);
    expect(f.refreshes, 1);
    expect(await f.secrets.readSessionPair(
      hostPlatform: HostPlatform.windows, installId: _Fixture.install), isNull);
    expect(f.cache.clears, 1);
  });

  test('current account links and reward survive a same-account summary refresh', () async {
    final f = await _Fixture.create();
    await f.state('A', 'A-access');
    final cabinet = await f.bootstrapper.createCabinetHandoff(
      hostPlatform: HostPlatform.windows);
    expect(cabinet.handoffUrl.queryParameters['handoff_token'], 'synthetic-A-handoff');
    final telegram = await f.bootstrapper.createTelegramLink(
      hostPlatform: HostPlatform.windows);
    expect(telegram.startCode, 'synthetic-A-link');

    f.rejectInitialBonusAccess = true;
    final reward = await f.bootstrapper.spinBonusWheel(
      hostPlatform: HostPlatform.windows);
    expect(reward.rewardDays, 1);
    expect(reward.summary?.referralCode, 'synthetic-A-bonus');
    expect(f.rewards, 1);
    expect(f.refreshes, 1);
    await f.expectState('A', 'renewed-access');
  });

  test('acknowledged reward permits authenticated canonical account migration', () async {
    final f = await _Fixture.create();
    final access = '${base64Url.encode(utf8.encode(jsonEncode({
      'id': 42, 'account_id': 'A',
      'session_id': 'synthetic-session', 'device_id': 'synthetic-device',
    })))}.fixture-signature';
    await f.state('42', access);
    f.initialBonusAccess = access;
    f.rejectInitialBonusAccess = true;

    final result = await f.bootstrapper.spinBonusWheel(
      hostPlatform: HostPlatform.windows);
    expect(result.ok, isTrue);
    expect(result.summary?.referralCode, 'synthetic-A-bonus');
    expect(f.rewards, 1);
    await f.expectState('A', 'renewed-access');
  });

  test('acknowledged reward cannot publish after another account signs in', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/bonuses/history';
    await f.state('A', 'A-access');
    final pending = f.bootstrapper.spinBonusWheel(
      hostPlatform: HostPlatform.windows);
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    expect(f.rewards, 1);
    await f.expectState('B', 'B-access');
  });

  test('failed pairing state write preserves the previous account session', () async {
    final f = await _Fixture.create();
    await f.state('A', 'A-access');
    final bootstrapper = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
      supportDirectoryResolver: () async => f.directory,
      sessionSecretStore: f.secrets,
      deviceNameResolver: (_) async => 'Synthetic device',
      stateFileWriter: (file, contents) async {
        if ((jsonDecode(contents) as Map)['account_id'] == 'B') {
          throw const FileSystemException('Synthetic state write failure');
        }
        await file.writeAsString(contents);
      },
      maxRequestAttempts: 1,
    );

    await expectLater(bootstrapper.claimDevicePairingCode(
      hostPlatform: HostPlatform.windows, code: 'ABCD-2345'),
      throwsA(isA<FileSystemException>()));
    await f.expectState('A', 'A-access');
    expect((await f.fetch()).lane, 'paid');
  });

  test('email OTP restores missing secure pair on the same install and fences old refresh', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/session/refresh';
    f.rejectInitialAccess = true;
    await f.state('A', 'old-access');
    final pending = f.fetch();
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.secrets.deleteSessionToken(
      hostPlatform: HostPlatform.windows, installId: _Fixture.install);

    await f.bootstrapper.requestEmailLoginCode(
      hostPlatform: HostPlatform.windows, email: 'account@example.invalid');
    final recovered = await f.bootstrapper.recoverEmailSession(
      hostPlatform: HostPlatform.windows, email: 'account@example.invalid', code: '123456');
    expect(recovered.installId, _Fixture.install);
    expect(f.emailRequests, ['account@example.invalid']);
    expect(f.recoveryInstalls, [_Fixture.install]);
    await f.expectState('A', 'recovered-access');
    f.release.complete();
    await assertion;
    await f.expectState('A', 'recovered-access');
    expect(f.starts, 0);
    expect((await f.fetch()).lane, 'paid');
  });

  test('late trial cannot replace a newer account', () async {
    final f = await _Fixture.create();
    final pending = f.fetch();
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
    expect(f.authorized, isEmpty);
  });

  test('late trial retains the same-account winner without replacing its pair',
      () async {
    final f = await _Fixture.create();
    final pending = f.fetch();
    await f.wait();
    await f.state('A', 'winning-access');
    f.release.complete();
    expect((await pending).lane, 'paid');
    await f.expectState('A', 'winning-access');
    expect(f.authorized, ['Bearer winning-access']);
  });

  test('late subscription denial does not clear the new account cache',
      () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/subscription';
    f.expiredReply = true;
    await f.state('A', 'old-access');
    final pending = f.fetch();
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
    expect(f.cache.clears, 0);
  });

  test(
      'failed old refresh cannot retry an account request with a new account token',
      () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/session/refresh';
    f.rejectInitialAccess = true;
    f.rejectRefresh = true;
    await f.state('A', 'old-access');
    final pending = f.fetch();
    final assertion = expectLater(pending, throwsA(changed));
    await f.wait();
    await f.state('B', 'B-access');
    f.release.complete();
    await assertion;
    await f.expectState('B', 'B-access');
    expect(f.authorized, ['Bearer old-access']);
  });

  test('concurrent refresh rotation retains complete same-account state',
      () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/session/refresh';
    f.rejectInitialAccess = true;
    f.rejectRefresh = true;
    await f.state('A', 'old-access');
    final pending = f.fetch();
    await f.wait();
    await f.state('A', 'rotated-access');
    f.release.complete();
    expect((await pending).lane, 'paid');
    await f.expectState('A', 'rotated-access');
    expect(f.authorized, ['Bearer old-access', 'Bearer rotated-access']);
  });

  test('late successful refresh cannot restore a logged-out session', () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/session/refresh';
    f.rejectInitialAccess = true;
    await f.state('A', 'old-access');
    final pending = f.fetch();
    final assertion = expectLater(pending, throwsA(isA<BootstrapFailure>()));
    await f.wait();
    await f.state('A', '', loggedOut: true);
    f.release.complete();
    await assertion;
    await f.expectState('A', '');
  });

  test('ordinary initial trial still returns the subscription', () async {
    final f = await _Fixture.create();
    f.release.complete();
    expect((await f.fetch()).lane, 'paid');
    await f.expectState('A', 'trial-access');
    expect(f.starts, 1);
  });

  test('a busy trial waits for the server delay and reuses the original proof', () async {
    final f = await _Fixture.create();
    f.busyTrial = true;
    f.release.complete();
    final delays = <Duration>[];
    final runtime = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
      supportDirectoryResolver: () async => f.directory,
      sessionSecretStore: f.secrets,
      deviceNameResolver: (_) async => 'PC',
      delayScheduler: (delay) async => delays.add(delay),
    );
    final info = await runtime.fetchClientSubscription(hostPlatform: HostPlatform.windows);
    expect(info.lane, 'paid');
    expect(delays, [const Duration(seconds: 2)]);
    expect(f.starts, 2);
    expect(f.proofReused, isTrue);
    expect(f.proofOutsideTrial, isFalse);
  });

  test('an interrupted first start retries the same attempt once', () async {
    final f = await _Fixture.create();
    f.interruptedTrial = true;
    f.release.complete();
    final runtime = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
      supportDirectoryResolver: () async => f.directory,
      sessionSecretStore: f.secrets,
      deviceNameResolver: (_) async => 'Phone',
      delayScheduler: (_) async {},
    );
    final info = await runtime.fetchClientSubscription(hostPlatform: HostPlatform.android);
    expect(info.lane, 'paid');
    expect(f.starts, 2);
    expect(f.proofReused, isTrue);
    expect(f.proofOutsideTrial, isFalse);
  });

  for (final host in HostPlatform.values) {
    test('an interrupted ${host.name} setup resumes from protected storage after restart', () async {
      final f = await _Fixture.create();
      f.interruptedTrial = true;
      f.release.complete();
      final previous = FlutterSecureStoragePlatform.instance;
      addTearDown(() => FlutterSecureStoragePlatform.instance = previous);
      final entries = <String, String>{};
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(entries);
      Future<ClientSubscriptionInfo> restart() => AppFirstRuntimeBootstrapper(
        apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
        supportDirectoryResolver: () async => f.directory,
        deviceNameResolver: (_) async => 'Test device',
        maxRequestAttempts: 1,
      ).fetchClientSubscription(hostPlatform: host);
      await expectLater(restart(), throwsA(isA<BootstrapFailure>()));
      final proof = f.firstProof ?? '';
      expect(proof.length, 43);
      expect(entries.values.contains(proof), isTrue);
      final file = File('${f.directory.path}/app-first-session-${host.name}.json');
      expect((await file.readAsString()).contains(proof), isFalse);
      expect((await restart()).lane, 'paid');
      expect(f.proofReused, isTrue);
      expect(f.proofOutsideTrial, isFalse);
      expect(entries.values.any((value) => value.contains(proof)), isFalse);
      expect((await file.readAsString()).contains(proof), isFalse);
      expect((await restart()).lane, 'paid');
      expect(f.starts, 2);
    });
  }

  for (final host in [HostPlatform.android, HostPlatform.windows]) {
    test('${host.name} silently resumes a retained refresh after an empty storage read', () async {
      final f = await _Fixture.create();
      await f.state('A', 'old-access');
      if (host == HostPlatform.android) {
        await f.file.copy('${f.directory.path}/app-first-session-android.json');
      }
      final previous = FlutterSecureStoragePlatform.instance;
      addTearDown(() => FlutterSecureStoragePlatform.instance = previous);
      final key = 'pokrov.app_first.session.${host.name}.${_Fixture.install}';
      final entries = {key: jsonEncode({'version': 1, 'refresh_token': 'saved-refresh'})};
      FlutterSecureStoragePlatform.instance = _DelayedStorage(entries);
      final runtime = AppFirstRuntimeBootstrapper(
        apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
        supportDirectoryResolver: () async => f.directory,
      );
      final results = await Future.wait([
        runtime.fetchClientSubscription(hostPlatform: host),
        runtime.fetchClientSubscription(hostPlatform: host),
      ]);
      expect(results.map((info) => info.lane), ['paid', 'paid']);
      expect(f.starts, 0);
      expect(f.refreshes, 1);
      expect(f.authorized, everyElement('Bearer renewed-access'));
      expect(jsonDecode(entries[key]!)['refresh_token'], 'renewed-refresh');
    });
  }

  for (final host in [HostPlatform.android, HostPlatform.windows]) {
    test('${host.name} restores two lost tokens after restart and honors key revocation', () async {
      final f = await _Fixture.create();
      await f.state('A', 'old-access');
      final file = host == HostPlatform.android
          ? await f.file.copy('${f.directory.path}/app-first-session-android.json') : f.file;
      final previous = FlutterSecureStoragePlatform.instance;
      addTearDown(() => FlutterSecureStoragePlatform.instance = previous);
      final slot = 'pokrov.app_first.session.${host.name}.${_Fixture.install}';
      final entries = {slot: jsonEncode({'version': 1, 'access_token': 'old-access', 'refresh_token': 'old-refresh'})};
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(entries);
      AppFirstRuntimeBootstrapper restart() => AppFirstRuntimeBootstrapper(
        apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
        supportDirectoryResolver: () async => f.directory,
        delayScheduler: (_) async {},
      );
      await restart().fetchClientSubscription(hostPlatform: host);
      expect(entries.containsValue(_Fixture.deviceKey), isTrue);
      entries.remove(slot);
      f.unavailable = true;
      await expectLater(restart().fetchClientSubscription(hostPlatform: host),
          throwsA(isA<BootstrapFailure>().having((e) => e.sessionRejected, 'rejected', false)));
      expect(entries.containsValue(_Fixture.deviceKey), isTrue);
      f.unavailable = false;
      final app = restart();
      await Future.wait([for (var i = 0; i < 2; i++) app.fetchClientSubscription(hostPlatform: host)]);
      expect(f.resumes, 2);
      expect(f.authorized.last, 'Bearer restored-access');
      expect(jsonDecode(entries[slot]!)['refresh_token'], 'restored-refresh');
      expect(await file.readAsString(), isNot(contains(_Fixture.deviceKey)));
      f.rejectKey = true;
      entries.remove(slot);
      await expectLater(restart().fetchClientSubscription(hostPlatform: host),
          throwsA(isA<BootstrapFailure>().having((e) => e.sessionRejected, 'rejected', true)));
      expect(entries.containsValue(_Fixture.deviceKey), isFalse);
      expect(f.starts, 0);
    });
  }

  test('a rejected partial session cannot start a trial or reuse a revoked key', () async {
    final f = await _Fixture.create();
    f.rejectRefresh = true;
    await f.state('A', 'old-access');
    final previous = FlutterSecureStoragePlatform.instance;
    addTearDown(() => FlutterSecureStoragePlatform.instance = previous);
    const key = 'pokrov.app_first.session.windows.${_Fixture.install}';
    final entries = {key: jsonEncode({'version': 1, 'refresh_token': 'revoked'})};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(entries);
    final runtime = AppFirstRuntimeBootstrapper(
      apiBaseUrl: 'http://127.0.0.1:${f.server.port}/',
      supportDirectoryResolver: () async => f.directory,
      managedProfileCache: f.cache,
    );
    Future<ClientSubscriptionInfo> read() =>
        runtime.fetchClientSubscription(hostPlatform: HostPlatform.windows);
    await expectLater(read(), throwsA(isA<BootstrapFailure>()
        .having((error) => error.sessionRejected, 'rejected', isTrue)));
    expect(entries.containsKey(key), isFalse);
    await expectLater(read(), throwsA(isA<BootstrapFailure>()
        .having((error) => error.code, 'code', 'device_recovery_required')));
    expect(f.refreshes, 1);
    expect(f.starts, 0);
    expect(f.authorized, isEmpty);
  });

  test('a previously registered installation prompts for account recovery', () async {
    final f = await _Fixture.create();
    f.requireRecovery = true;
    f.release.complete();
    await expectLater(f.fetch(), throwsA(isA<BootstrapFailure>()
        .having((error) => error.code, 'code', 'device_recovery_required')
        .having((error) => error.message, 'message', contains('Восстановить вход'))));
    await f.expectState('', '');
    expect(f.authorized, isEmpty);
    expect(f.starts, 1);
  });

  test('ordinary expired session refresh does not create a second trial',
      () async {
    final f = await _Fixture.create();
    f.pausedPath = '/api/client/session/refresh';
    f.rejectInitialAccess = true;
    f.release.complete();
    await f.state('A', 'old-access');
    expect((await f.fetch()).lane, 'paid');
    await f.expectState('A', 'renewed-access');
    expect(f.starts, 0);
    expect(f.refreshes, 1);
  });
}
