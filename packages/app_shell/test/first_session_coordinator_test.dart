import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_observability_contracts/observability_contracts.dart';

class _PairingActions implements ManagedProfileBootstrapper, AppFirstAccountActionService, AppFirstExperienceService {
  int claims = 0;
  int redeems = 0;
  bool reuseCurrentDevice = false;
  BootstrapFailure failure = const BootstrapFailure('Код истёк. Получи новый в кабинете.',
      statusCode: 504, operation: 'POST /api/client/device-pairing/claim',
      apiFailureKind: 'request_timeout');
  final reports = <Map<Symbol, dynamic>>[];
  String? requestedEmail;
  String? recoveredEmail;
  String? recoveryCode;
  BootstrapFailure? emailFailure;

  @override
  Future<void> requestEmailLoginCode({required HostPlatform hostPlatform, required String email}) async {
    requestedEmail = email;
  }

  @override
  Future<DevicePairingClaimResult> recoverEmailSession({
    required HostPlatform hostPlatform, required String email, required String code,
  }) async {
    if (emailFailure case final failure?) throw failure;
    recoveredEmail = email;
    recoveryCode = code;
    return const DevicePairingClaimResult(ok: true, accountId: 'fixture-account',
      installId: 'fixture-install', existingDevice: true);
  }

  @override
  Future<DevicePairingClaimResult> claimDevicePairingCode({
    required HostPlatform hostPlatform,
    required String code,
  }) async {
    claims++;
    if (reuseCurrentDevice) {
      return const DevicePairingClaimResult(ok: true, accountId: 'fixture-account',
          installId: 'fixture-install', existingDevice: true);
    }
    throw failure;
  }

  @override
  Future<AppFirstRedeemResult> redeemCode({required HostPlatform hostPlatform, required String code}) async {
    redeems++;
    throw failure;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #reportRuntimeStats) {
      reports.add(invocation.namedArguments);
      return Future<bool>.value(true);
    }
    throw UnimplementedError();
  }
}

class _AcquisitionActions extends _PairingActions
    implements AppFirstAcquisitionService, AppFirstClientDataService {
  final claimsAtConsumption = <int>[];

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({
    required HostPlatform hostPlatform, Duration? requestTimeout, Future<void>? cancelled,
  }) async => ClientSubscriptionInfo.fromJson({'lane': claims == 0 ? 'trialPremium' : 'paid'});

  @override
  Future<void> consumeAcquisitionHandoff({
    required HostPlatform hostPlatform, required String handle, required String purpose,
  }) async {
    claimsAtConsumption.add(claims);
  }
}

class _QrActions extends _PairingActions implements DeviceLinkClient, AppFirstClientDataService {
  static const link = 'https://app.pokrov.space/device-link/#abcdefghijklmnopqrstuvwxyz123456';
  bool approved = false;
  int requests = 0;
  int decisions = 0;
  bool delivered = false;

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({
    required HostPlatform hostPlatform, Duration? requestTimeout, Future<void>? cancelled,
  }) async => ClientSubscriptionInfo.fromJson({
    'lane': 'trialPremium', 'deviceCount': delivered ? 2 : 1, 'deviceLimit': 2,
  });

  @override
  Future<DeviceLinkTicket> start({String purpose = 'login', String platform = 'windows'}) async {
    requests++;
    final ticket = DeviceLinkTicket.fromJson({
      'request_id': Uri.parse(link).fragment, 'url': link, 'receiver': 'test-only',
      'expires_in': 300, 'interval': 3, 'check_code': '2756',
      'purpose': purpose,
      if (purpose == 'transfer') 'phone_code': 'ABCD-2345',
    });
    if (purpose == 'transfer') {
      ticket.remindersTransferred = true;
      ticket.settings = {
        'theme': 'dark', 'interface': 'simple', 'tiles': ['devices', 'help'],
        'mode': 'selectedApps', 'apps': ['com.example.missing'], 'autoWhitelist': false, 'bypass': false,
      };
    }
    return ticket;
  }

  @override
  Future<void> cancel(DeviceLinkTicket ticket) async {}

  @override
  Future<String> status(DeviceLinkTicket ticket) async => approved ? 'approved' : 'pending';

  @override
  Future<DevicePairingClaimResult?> receive(DeviceLinkTicket ticket) async {
    claims++;
    return const DevicePairingClaimResult(ok: true, accountId: 'target', installId: 'pc');
  }

  @override
  Future<DeviceLinkReview> review(String id) async => DeviceLinkReview.fromJson({
    'purpose': 'login', 'status': delivered ? 'completed' : 'ready', 'account_label': '@test', 'device_name': 'Ноутбук',
    'platform': 'windows', 'check_code': '2756', 'review': 'test',
  });

  @override
  Future<DeviceLinkReview> progress(String id) => review(id);

  @override
  Future<DeviceLinkReview> decide(String id, DeviceLinkReview view, {required bool approve}) async {
    decisions++;
    return DeviceLinkReview.fromJson({'purpose': 'login', 'status': approve ? 'approved' : 'declined'});
  }
}

class _VerifiedBackup implements DeviceReplacementLogin {
  @override
  final review = DeviceLinkReview.fromJson({'status': 'ready'});
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _RecoveryActions extends _QrActions {
  String get fixture => 'PKR-${List.filled(3, 'TEST').join('-')}';
  int issued = 0;
  int checked = 0;

  @override
  Future<String> rotateRecoveryCode() async {
    issued++;
    return fixture;
  }

  @override
  Future<DeviceReplacementLogin> replacementLogin({String? email, required String code}) async {
    checked++;
    if (checked == 1 || code != fixture) throw const BootstrapFailure('invalid', code: 'recovery_code_invalid');
    return _VerifiedBackup();
  }

  @override
  Future<DevicePairingClaimResult> completeLogin(DeviceReplacementLogin login, DeviceReplacement? selected) async {
    claims++;
    return const DevicePairingClaimResult(ok: true, accountId: 'target', installId: 'phone');
  }
}

class _MemoryFirstLaunchStore implements PokrovFirstLaunchStore {
  _MemoryFirstLaunchStore({this.completed = false, this.fail = false, this.pending});

  bool completed;
  final bool fail;
  final Future<bool>? pending;
  int writes = 0;

  @override
  Future<bool> isCompleted() async {
    if (pending case final result?) return result;
    if (fail) {
      throw StateError('read failed');
    }
    return completed;
  }

  @override
  Future<void> markCompleted() async {
    writes += 1;
    if (fail) {
      throw StateError('write failed');
    }
    completed = true;
  }
}

class _MemoryExperience implements PokrovClientExperienceStore {
  @override
  Future<PokrovClientExperienceState> read() async => const PokrovClientExperienceState.empty();

  @override
  Future<void> write(PokrovClientExperienceState state) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const runtimeChannel = MethodChannel('space.pokrov/runtime_engine');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final nativeCalls = <String>[];
  setUp(() {
    nativeCalls.clear();
    messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
      nativeCalls.add(call.method);
      return switch (call.method) {
        'runtimeEngine.snapshot' || 'runtimeEngine.disconnect' ||
        'runtimeEngine.invalidateManagedProfile' => <String, Object?>{
          'phase': 'initialized', 'supportsLiveConnect': true,
          'canInitialize': false, 'canConnect': false,
        },
        _ => null,
      };
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(runtimeChannel, null));

  Future<void> waitForLocalRead(WidgetTester tester, Finder target) async {
    // Both the marker and the saved session may need a real disk read.
    for (var i = 0; i < 50 && target.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(target, findsOneWidget);
  }

  testWidgets('a damaged session can be retried without creating a trial when the marker is lost', (tester) async {
    final directory = Directory.systemTemp.createTempSync('pokrov-marker-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/app-first-session-android.json')..writeAsStringSync('{');
    final marker = _MemoryFirstLaunchStore();
    final bootstrapper = AppFirstRuntimeBootstrapper(
      supportDirectoryResolver: () async => directory,
      sessionSecretStore: MemoryAppFirstSessionSecretStore(),
      // The empty credential retry can begin after the last timed pump.
      delayScheduler: (_) async {},
      httpClientFactory: () => fail('A returning device must not start a trial'),
    );
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: bootstrapper, firstLaunchStore: marker,
      clientExperienceStore: _MemoryExperience(),
    ));
    await waitForLocalRead(tester, find.text('Повторить'));
    expect(file.readAsStringSync(), '{');
    expect(marker.writes, 0);
    expect(find.byKey(const ValueKey('first-launch-choice-screen')), findsNothing);
    file.writeAsStringSync('{"schema_version":1,"install_id":"returning","account_id":"42","session_token_storage":"secure"}');
    await tester.tap(find.text('Повторить'));
    await waitForLocalRead(tester, find.byKey(const ValueKey('connect-action')));
    expect(marker.writes, 1);
    expect(find.byKey(const ValueKey('first-launch-choice-screen')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await waitForLocalRead(tester, find.textContaining('Сохранённый вход недоступен'));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows]) {
    testWidgets('${platform.name} welcome offers optional connection diagnostics', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = platform == HostPlatform.android ? const Size(360, 740) : const Size(960, 680);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final directory = Directory.systemTemp.createTempSync('pokrov-welcome-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final bootstrapper = AppFirstRuntimeBootstrapper(supportDirectoryResolver: () async => directory);
      final service = bootstrapper.connectionDiagnostics;
      await tester.runAsync(() async {
        for (final family in ['Onest', 'Unbounded']) {
          final loader = FontLoader('packages/pokrov_app_ui/$family');
          loader.addFont(rootBundle.load('packages/pokrov_app_ui/assets/fonts/$family-Bold.ttf'));
          if (family == 'Onest') {
            loader.addFont(rootBundle.load('packages/pokrov_app_ui/assets/fonts/Onest-Regular.ttf'));
          }
          await loader.load();
        }
      });
      expect(await tester.runAsync(() => service.enabled(platform)), isFalse);
      await tester.pumpWidget(PokrovSeedApp(
        appContext: buildSeedAppContext(hostPlatform: platform),
        bootstrapper: bootstrapper,
        firstLaunchStore: _MemoryFirstLaunchStore(),
        clientExperienceStore: _MemoryExperience(),
      ));
      final consent = find.byKey(const ValueKey('connection-diagnostics-consent'));
      await waitForLocalRead(tester, consent);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.widget<SwitchListTile>(consent).onChanged, isNotNull);
      expect(tester.widget<SwitchListTile>(consent).value, isFalse);
      expect(find.text('Подключиться бесплатно').hitTestable(), findsOneWidget);
      expect(find.text('У меня уже есть доступ').hitTestable(), findsOneWidget);
      expect(find.textContaining('После входа'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(consent);
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (!await service.enabled(platform) && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
      });
      await tester.pump();
      expect(tester.widget<SwitchListTile>(consent).value, isTrue);
      if (platform == HostPlatform.android) {
        await tester.tap(find.text('У меня уже есть доступ'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        const code = 'P-ABCD-EFGH-IJKL-MNOP';
        service.startupReceipt.value = (code: code, delivered: false);
        await tester.pump();
        expect(find.textContaining('Поддержка пока его не видит'), findsOneWidget);
        service.startupReceipt.value = (code: code, delivered: true);
        await tester.pump();
        expect(find.textContaining('Отчёт о входе доставлен'), findsOneWidget);
        expect(find.text(code), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }, skip: pokrovPrivateClient);
  }

  testWidgets('private client opens ready with connection country and help only', (tester) async {
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _PairingActions(),
      firstLaunchStore: _MemoryFirstLaunchStore(),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('connect-action')), findsOneWidget);
    expect(find.byKey(const ValueKey('home-tile-country')), findsOneWidget);
    expect(find.byKey(const ValueKey('home-tile-help')), findsOneWidget);
    for (final key in ['home-edit-tiles', 'home-notifications-action', 'home-tile-access',
        'home-tile-bonuses', 'home-tile-route', 'home-tile-devices']) {
      expect(find.byKey(ValueKey(key)), findsNothing);
    }
    for (final text in ['У меня уже есть доступ', 'Доступ', 'Настройки', 'Бонусы']) {
      expect(find.text(text), findsNothing);
    }
    await tester.tap(find.byKey(const ValueKey('home-tile-country')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Авто · все страны'), findsOneWidget);
    expect(find.text('Выбрать соединение'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byKey(const ValueKey('connect-action')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }, skip: !pokrovPrivateClient);

  testWidgets('returning Android user never sees a trial while local state loads', (tester) async {
    final loaded = Completer<bool>();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _PairingActions(), firstLaunchStore: _MemoryFirstLaunchStore(pending: loaded.future),
      clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('first-launch-choice-screen')), findsNothing);
    expect(find.byKey(const ValueKey('connect-action')), findsNothing);
    loaded.complete(true);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('connect-action')), findsOneWidget);
    expect(find.text('У меня уже есть доступ'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('initial runtime timeout stays in the shell and resume can recover', (tester) async {
    final stalled = Completer<Map<String, Object?>>();
    var snapshots = 0;
    var completedSnapshots = 0;
    const stopped = <String, Object?>{
      'phase': 'initialized', 'supportsLiveConnect': true,
      'canInitialize': false, 'canConnect': true,
    };
    messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
      if (call.method != 'runtimeEngine.snapshot') return null;
      snapshots++;
      final snapshot = await stalled.future;
      completedSnapshots++;
      return snapshot;
    });
    final shell = PokrovShellController();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: _PairingActions(),
      firstLaunchStore: _MemoryFirstLaunchStore(completed: true),
      shellController: shell,
      runtimeActionTimeout: const Duration(milliseconds: 20),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 21));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(shell.isBusy, isFalse);
    expect(shell.isConnected, isFalse);
    expect(find.text('Не удалось проверить состояние POKROV. Повтори проверку.'), findsOneWidget);

    stalled.complete(stopped);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(snapshots, 2);
    expect(completedSnapshots, 2);
    expect(shell.isBusy, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    shell.dispose();
  });

  testWidgets('email recovery sheet completes the existing restore flow', (tester) async {
    final actions = _PairingActions();
    final store = _MemoryFirstLaunchStore();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: actions, firstLaunchStore: store,
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('У меня уже есть доступ'));
    await tester.pump();
    final emailAction = find.text('Войти по почте');
    await tester.ensureVisible(emailAction);
    await tester.tap(emailAction);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.enterText(find.byKey(const ValueKey('email-recovery-address')), 'account@example.invalid');
    final submit = find.byKey(const ValueKey('email-recovery-submit'));
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(actions.requestedEmail, 'account@example.invalid');
    expect(actions.recoveredEmail, isNull);
    await tester.enterText(find.byKey(const ValueKey('email-recovery-code')), '123456');
    const requestId = '11111111-1111-4111-8111-111111111111';
    actions.emailFailure = const BootstrapFailure('Код из письма не подошёл. Запроси новый код.',
      statusCode: 401, code: 'email_otp_invalid', operation: 'POST /api/auth/email/otp/finish', requestId: requestId);
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(find.text('Код из письма не подошёл. Запроси новый код.'), findsOneWidget);
    expect(find.text('Код для поддержки'), findsOneWidget);
    final failed = actions.reports.lastWhere((args) => args[#errorCode] == 'email_login_failed');
    expect(failed[#failureOperation], 'email_otp_finish');
    expect(failed[#failureReason], PortalFailureReason.emailOtpInvalid);
    expect(failed[#failureRequestId], requestId);
    expect(failed.toString(), isNot(contains('account@example.invalid')));
    expect(failed.toString(), isNot(contains('123456')));
    actions.emailFailure = null;
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(actions.recoveredEmail, 'account@example.invalid');
    expect(actions.recoveryCode, '123456');
    expect(nativeCalls, containsAll([
      'runtimeEngine.disconnect', 'runtimeEngine.invalidateManagedProfile',
    ]));
    expect(store.completed, isTrue);
    expect(find.byKey(const ValueKey('first-launch-restore-screen')), findsNothing);
    expect(find.byKey(const ValueKey('email-recovery-code')), findsNothing);
    expect(find.byKey(const ValueKey('first-launch-gate-exited')), findsOneWidget);
    expect(actions.claims, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('an install handoff cannot carry another platform or account data', () {
    const handle = 'site-attribution-fixture-for-a-cold-launch';
    const link = 'pokrov://acquisition/continue?handle=$handle&purpose=ubuntu_install';
    for (final candidate in [
      link.replaceFirst('ubuntu_install', 'windows_install'),
      link.replaceFirst('ubuntu_install', 'telegram_continue'),
      link.replaceFirst('acquisition', 'user@acquisition'),
      link.replaceFirst('acquisition', 'acquisition:42'),
      '$link&handle=$handle',
      '$link&purpose=ubuntu_install',
      '$link&account=untrusted',
      '$link#extra',
    ]) {
      expect(PokrovAcquisitionHandoff.tryParse(
        Uri.parse(candidate), hostPlatform: HostPlatform.linux,
      ), isNull);
    }
  });

  for (final platform in [HostPlatform.android, HostPlatform.windows, HostPlatform.linux]) {
    testWidgets('cold acquisition waits for the selected account on ${platform.name}', (tester) async {
      final actions = _AcquisitionActions()..reuseCurrentDevice = true;
      final store = _MemoryFirstLaunchStore();
      final purpose = platform == HostPlatform.linux ? 'ubuntu_install' : '${platform.name}_install';
      final link = Uri.parse('pokrov://acquisition/continue?handle=site-attribution-fixture-for-a-cold-launch&purpose=$purpose');
      final links = StreamController<Uri>();
      addTearDown(links.close);
      await tester.pumpWidget(PokrovSeedApp(
        appContext: buildSeedAppContext(hostPlatform: platform),
        bootstrapper: actions, firstLaunchStore: store,
        clientExperienceStore: _MemoryExperience(), initialAcquisitionUri: link,
        acquisitionUriStream: links.stream,
      ));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(actions.claimsAtConsumption, isEmpty);
      if (platform == HostPlatform.android) {
        await tester.tap(find.text('Подключиться бесплатно'));
      } else {
        await tester.tap(find.text('У меня уже есть доступ'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(actions.claimsAtConsumption, isEmpty);
        await tester.enterText(find.byKey(const ValueKey('first-launch-restore-code-field')), 'ABCD-9XYZ');
        final submit = find.byKey(const ValueKey('first-launch-restore-redeem'));
        await tester.ensureVisible(submit);
        await tester.tap(submit);
      }
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(store.completed, isTrue);
      links.add(link);
      await tester.pump();
      expect(actions.claimsAtConsumption, [platform == HostPlatform.android ? 0 : 1]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('first launch redeems a non-pairing code only after explicit account creation', (tester) async {
    final actions = _PairingActions();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: actions, firstLaunchStore: _MemoryFirstLaunchStore(),
      clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('У меня уже есть доступ'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final field = find.byKey(const ValueKey('first-launch-restore-code-field'));
    final submit = find.byKey(const ValueKey('first-launch-restore-redeem'));
    await tester.enterText(field, 'ABC');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(actions.redeems, 0);
    expect(actions.claims, 0);
    await tester.tap(find.text('Исправить код'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<TextField>(field).controller?.text, 'ABC');
    expect(actions.redeems, 0);
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Создать аккаунт и активировать'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(actions.redeems, 1);
    expect(actions.claims, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('backup login can retry and issuing a new code is explicit and shown once', (tester) async {
    final service = _RecoveryActions();
    final store = _MemoryFirstLaunchStore();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: service, firstLaunchStore: store, clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('У меня уже есть доступ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Войти по резервному коду'));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('recovery-code-input'));
    final submit = find.byKey(const ValueKey('recovery-code-submit'));
    expect(tester.widget<TextField>(input).obscureText, isTrue);
    await tester.enterText(input, service.fixture.toLowerCase());
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(store.completed, isFalse);
    expect(find.textContaining('Код не подошёл'), findsOneWidget);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(store.completed, isTrue);
    expect((service.claims, service.redeems), (1, 0));
    await tester.tap(find.byKey(const ValueKey('nav-access')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Telegram и почта'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telegram и почта'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Резервный код'));
    await tester.pumpAndSettle();
    expect(service.issued, 0);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(service.issued, 1);
    expect(find.byType(SelectableText), findsOneWidget);
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectableText), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows QR sign-in waits for approval and leaves VPN off', (tester) async {
    final service = _QrActions();
    final store = _MemoryFirstLaunchStore();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.windows),
      bootstrapper: service, firstLaunchStore: store, clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pumpAndSettle();
    expect(find.text('2756'), findsNothing);
    await tester.tap(find.text('У меня уже есть доступ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Войти по QR-коду'));
    await tester.pumpAndSettle();
    expect(find.text('2756'), findsOneWidget);
    expect(find.byKey(const ValueKey('connect-action')), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    expect(service.claims, 0);
    expect(store.completed, isFalse);
    service.approved = true;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(service.claims, 1);
    expect(store.completed, isTrue);
    expect(find.byKey(const ValueKey('first-launch-gate-exited')), findsOneWidget);
    expect(nativeCalls, isNot(contains('runtimeEngine.connect')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('new Android keeps access when transferred reminders and settings are skipped', (tester) async {
    const notices = MethodChannel('space.pokrov/client_notices');
    messenger.setMockMethodCallHandler(notices, (call) async {
      nativeCalls.add(call.method);
      if (call.method == 'status') return {'available': true, 'enabled': false};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(notices, null));
    final service = _QrActions();
    final store = _MemoryFirstLaunchStore();
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: service, firstLaunchStore: store, clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('У меня уже есть доступ'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Перенести доступ'));
    await tester.pumpAndSettle();
    expect(find.text('ABCD-2345'), findsOneWidget);
    expect(find.text('2756'), findsOneWidget);
    expect(store.completed, isFalse);
    service.approved = true;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Получать напоминания на этом телефоне?'), findsOneWidget);
    await tester.tap(find.text('Позже'));
    await tester.pumpAndSettle();
    expect(nativeCalls, isNot(contains('enable')));
    expect(find.text('Доступ перенесён'), findsOneWidget);
    expect(find.textContaining('Совпадений нет'), findsOneWidget);
    final skip = find.text('Пропустить настройки');
    await tester.ensureVisible(skip);
    await tester.tap(skip);
    await tester.pumpAndSettle();
    expect(store.completed, isTrue);
    expect(service.claims, 1);
    expect(nativeCalls, isNot(contains('runtimeEngine.connect')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('phone review is explicit and leaving the app uses a different path', (tester) async {
    final service = _QrActions();
    final link = Uri.parse(_QrActions.link);
    for (final invalid in [link.replace(scheme: 'http'), link.replace(userInfo: 'foreign'),
        link.replace(host: 'other.example'), link.replace(path: '/device-link/browser/'), link.replace(fragment: 'short')]) {
      expect(pokrovDeviceLinkId(invalid), isNull);
    }
    expect(pokrovDeviceLinkId(deviceLinkBrowserUrl(link.fragment)), isNull);
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: service, firstLaunchStore: _MemoryFirstLaunchStore(completed: true),
      clientExperienceStore: _MemoryExperience(), initialAcquisitionUri: link,
    ));
    await tester.pumpAndSettle();
    expect(find.text('2756'), findsOneWidget);
    expect(find.textContaining('@test'), findsOneWidget);
    expect(service.decisions, 0);
    final confirm = find.byKey(const ValueKey('phone-link-confirm'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(service.decisions, 1);
    expect(service.claims, 0);
    expect(find.text('Ждём ответ от ПК'), findsOneWidget);
    service.delivered = true;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('Вход подтверждён'), findsOneWidget);
    await tester.tap(find.text('Закрыть'));
    await tester.pumpAndSettle();
    expect(find.text('Занято мест · 2 из 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('cold and running pairing links wait for explicit code submission', (tester) async {
    final actions = _PairingActions();
    final links = StreamController<Uri>.broadcast();
    final link = Uri.parse('pokrov://pair?code=ABCD-9XYZ');
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: actions,
      firstLaunchStore: _MemoryFirstLaunchStore(),
      initialAcquisitionUri: link,
      acquisitionUriStream: links.stream,
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final field = find.byKey(const ValueKey('profile-redeem-code-field'));
    expect(tester.widget<TextField>(field).controller?.text, 'ABCD-9XYZ');
    expect(actions.claims, 0);
    links.add(link);
    await tester.pump();
    expect(field, findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(actions.claims, 0);
    links.add(link);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('profile-redeem-submit')));
    await tester.pump();
    expect(actions.claims, 1);
    expect(find.text('Код истёк. Получи новый в кабинете.'), findsOneWidget);
    final report = actions.reports.lastWhere((args) => args[#errorCode] == 'pairing_claim_failed');
    expect(report[#failureKind], 'request_timeout');
    expect(report[#failureOperation], 'device_pairing_claim');
    expect(report[#failureHttpStatus], isNull);
    expect(connectionFailureOperations, containsAll(['device_pairing_claim', 'redeem']));
    actions.failure = const BootstrapFailure('local session unavailable', statusCode: 401);
    ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first)).clearSnackBars();
    links.add(link);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('profile-redeem-submit')));
    await tester.pump();
    final localReport = actions.reports.lastWhere((args) => args[#errorCode] == 'pairing_claim_failed');
    expect(localReport[#failureOperation], isNull);
    expect(localReport[#failureHttpStatus], isNull);
    actions.failure = const BootstrapFailure('private response text', statusCode: 410,
        operation: 'POST /api/redeem', code: 'private_server_reason');
    ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first)).clearSnackBars();
    links.add(link);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.enterText(field, 'POKROV-ACCESS-TEST');
    await tester.ensureVisible(find.byKey(const ValueKey('profile-redeem-submit')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('profile-redeem-submit')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Создать аккаунт и активировать'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final redeemReport = actions.reports.lastWhere((args) => args[#errorCode] == 'redeem_failed');
    expect(actions.redeems, 1);
    expect(redeemReport[#failureOperation], 'redeem');
    expect(redeemReport[#failureHttpStatus], 410);
    expect(redeemReport[#failureReason], isNull);
    expect(redeemReport.toString(), isNot(contains('private_server_reason')));
    expect(redeemReport.toString(), isNot(contains('private response text')));
    ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first)).clearSnackBars();
    actions.reuseCurrentDevice = true;
    links.add(link);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('profile-redeem-submit')));
    await tester.pump();
    expect(actions.claims, 3);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Вход подтверждён. Устройство уже связано с этим аккаунтом.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await links.close();
  });

  test('pairing continuation accepts only one bounded login code', () {
    for (final path in ['', '/']) {
      final pairing = PokrovDevicePairingHandoff.tryParse(
        Uri.parse('pokrov://pair$path?code=ABCD-9XYZ'),
      );
      expect(pairing?.code, 'ABCD-9XYZ');
    }
    for (final link in [
      'pokrov://pair?code=ABCD-9XYZ&code=EFGH-2345',
      'pokrov://pair?code=ABCD-9XYZ&session=untrusted',
      'pokrov://pair/?code=ABCD-9XYZ&session=untrusted',
      'pokrov://pair?code=invalid',
      'https://pair?code=ABCD-9XYZ',
      'pokrov://pair/another?code=ABCD-9XYZ',
      'pokrov://pair//?code=ABCD-9XYZ',
      'pokrov://other@pair/?code=ABCD-9XYZ',
      'pokrov://pair:42/?code=ABCD-9XYZ',
      'pokrov://pair?code=ABCD-9XYZ#extra',
      'pokrov://pair/?code=ABCD-9XYZ#extra',
    ]) {
      expect(PokrovDevicePairingHandoff.tryParse(Uri.parse(link)), isNull);
    }
  });

  test('persisted completion silently restores the ready state', () async {
    final coordinator = FirstSessionCoordinator(
      store: _MemoryFirstLaunchStore(completed: true),
    );

    expect(await coordinator.loadPersistedCompletion(), isTrue);
    expect(coordinator.isReady, isTrue);
    expect(coordinator.exitAnimated, isFalse);
    expect(coordinator.markAuthenticatedAppOpenSeen(), isFalse);
    expect(coordinator.markFirstHomeSeen(), isFalse);
  });

  test('restore lifecycle owns choice busy failure and shared handover',
      () async {
    final store = _MemoryFirstLaunchStore();
    final coordinator = FirstSessionCoordinator(store: store);

    expect(coordinator.isChoice, isTrue);
    coordinator.openRestore();
    expect(coordinator.isRestore, isTrue);

    expect(coordinator.beginRestore(), isTrue);
    expect(coordinator.beginRestore(), isFalse);
    coordinator.backToChoice();
    expect(coordinator.isRestore, isTrue,
        reason: 'busy restore cannot navigate');

    coordinator.finishRestore(succeeded: false);
    expect(coordinator.busy, isFalse);
    expect(coordinator.isRestore, isTrue);

    expect(coordinator.beginRestore(), isTrue);
    coordinator.finishRestore(succeeded: true);
    await coordinator.persistCompletion();
    expect(coordinator.isReady, isTrue);
    expect(coordinator.exitAnimated, isTrue);
    expect(store.completed, isTrue);
    expect(store.writes, 1);
  });

  test('persistence failure never blocks first-session completion', () async {
    final coordinator = FirstSessionCoordinator(
      store: _MemoryFirstLaunchStore(fail: true),
    );

    expect(await coordinator.loadPersistedCompletion(), isFalse);
    await expectLater(coordinator.persistCompletion(), completes);
    coordinator.complete(animated: true);
    expect(coordinator.isReady, isTrue);
  });

  test('trial and existing-access selections share one gate owner', () {
    final trial = FirstSessionCoordinator(store: _MemoryFirstLaunchStore());
    expect(trial.selectTrial(), isTrue);
    expect(trial.isReady, isTrue);

    final restore = FirstSessionCoordinator(store: _MemoryFirstLaunchStore());
    expect(restore.selectExistingAccess(), isTrue);
    expect(restore.isRestore, isTrue);
    expect(restore.beginRestore(), isTrue);
    expect(restore.selectTrial(), isFalse,
        reason: 'an active restore cannot be replaced by a second access path');
  });

  test('acquisition is ephemeral deduplicated and never blocks access choice',
      () {
    final coordinator =
        FirstSessionCoordinator(store: _MemoryFirstLaunchStore());

    expect(coordinator.beginAcquisition('opaque-handle'), isTrue);
    expect(
        coordinator.acquisitionState, FirstSessionAcquisitionState.consuming);
    expect(coordinator.selectTrial(), isTrue,
        reason: 'attribution must not hold the access gate');
    coordinator.finishAcquisition(succeeded: false);
    expect(coordinator.acquisitionState, FirstSessionAcquisitionState.failed);
    expect(coordinator.beginAcquisition('opaque-handle'), isFalse,
        reason: 'the same opaque handoff is consumed at most once per process');
  });

  test('invalid acquisition leaves restore available', () {
    final coordinator =
        FirstSessionCoordinator(store: _MemoryFirstLaunchStore());

    expect(coordinator.rejectInvalidAcquisition(), isTrue);
    expect(coordinator.acquisitionState, FirstSessionAcquisitionState.failed);
    expect(coordinator.selectExistingAccess(), isTrue);
    expect(coordinator.isRestore, isTrue);
  });

  test('VPN permission explanation has denied recovery and verified finish',
      () {
    final coordinator =
        FirstSessionCoordinator(store: _MemoryFirstLaunchStore());

    expect(coordinator.beginVpnPermissionExplanation(), isTrue);
    expect(coordinator.beginVpnPermissionRequest(), isTrue);
    coordinator.finishVpnPermissionRequest(granted: false, denied: true);
    expect(coordinator.vpnPermissionDenied, isTrue);

    expect(coordinator.beginVpnPermissionExplanation(), isTrue,
        reason: 'denial must return to a recoverable explainer');
    expect(coordinator.beginVpnPermissionRequest(), isTrue);
    coordinator.finishVpnPermissionRequest(granted: true, denied: false);
    expect(
        coordinator.vpnPermissionState, FirstSessionVpnPermissionState.granted);
    expect(coordinator.beginVpnPermissionExplanation(), isFalse);
  });

  test('first home and verified-connect milestones are idempotent', () {
    final coordinator =
        FirstSessionCoordinator(store: _MemoryFirstLaunchStore());

    expect(coordinator.markFirstHomeSeen(), isTrue);
    expect(coordinator.markFirstHomeSeen(), isFalse);
    expect(coordinator.markAuthenticatedAppOpenSeen(), isTrue);
    expect(coordinator.markAuthenticatedAppOpenSeen(), isFalse);
    expect(coordinator.markFirstVerifiedConnectSeen(), isTrue);
    expect(coordinator.markFirstVerifiedConnectSeen(), isFalse);
  });
}
