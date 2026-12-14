import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';

void main() {
  testWidgets('trial gives the main action to a purchase in the last day or after the bonus', (tester) async {
    for (final (hours, claimed) in [(25, false), (24, false), (120, true)]) {
      await tester.pumpWidget(PokrovSeedApp(
        appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
        bootstrapper: _TrialClient(hours, claimed),
        firstLaunchStore: _CompletedFirstLaunch(), clientExperienceStore: _MemoryExperience(),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('nav-access')));
      await tester.pumpAndSettle();
      final bonusFirst = hours > 24 && !claimed;
      final primary = find.widgetWithText(FilledButton,
          bonusFirst ? 'Получить 5 дней за Telegram' : 'Выбрать тариф от 100 ₽');
      expect(primary, findsOneWidget);
      expect(find.text('Выбрать тариф от 100 ₽'), findsOneWidget);
      expect(find.text('Ещё 5 дней за Telegram'), !bonusFirst && !claimed ? findsOneWidget : findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('device actions show failures and remain retryable', (tester) async {
    final client = _DeviceClient();
    await tester.pumpWidget(PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.android),
      bootstrapper: client,
      firstLaunchStore: _CompletedFirstLaunch(),
      clientExperienceStore: _MemoryExperience(),
    ));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Доступ').last);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Устройства'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Не удалось загрузить устройства.'), findsOneWidget);
    expect(find.text('Пока нет других устройств.'), findsNothing);
    client.failFetch = false;
    await tester.tap(find.byKey(const ValueKey('profile-devices-retry')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Other device'), findsOneWidget);

    final revoke = find.byKey(const ValueKey('profile-device-revoke-other'));
    await tester.ensureVisible(revoke);
    await tester.tap(revoke);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('profile-device-revoke-confirm')), findsNothing);
    await tester.tap(revoke);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('profile-device-revoke-approve')));
    await tester.pumpAndSettle();
    expect(find.text('Не удалось отвязать устройство. Попробуй ещё раз.'), findsOneWidget);
    expect(revoke, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('profile-device-revoke-cancel')));
    await tester.pumpAndSettle();

    final issue = find.byKey(const ValueKey('profile-device-pairing-issue'));
    await tester.ensureVisible(issue);
    await tester.tap(issue);
    await tester.pump();
    final cancel = find.byKey(const ValueKey('profile-device-pairing-cancel'));
    await tester.ensureVisible(cancel);
    await tester.tap(cancel);
    await tester.pump();
    expect(find.text('Не удалось отменить код устройства.'), findsOneWidget);
    expect(cancel, findsOneWidget);
    client.failCancel = false;
    await tester.tap(cancel);
    await tester.pump();
    expect(find.byKey(const ValueKey('profile-device-pairing-issue')), findsOneWidget);
    client.confirm = true;
    await tester.ensureVisible(revoke);
    await tester.tap(revoke);
    await tester.pumpAndSettle();
    final approve = find.byKey(const ValueKey('profile-device-revoke-approve'));
    await tester.tap(approve);
    await tester.pumpAndSettle();
    final code = find.byKey(const ValueKey('profile-device-confirmation-code'));
    expect(find.textContaining('сообщения в Telegram'), findsOneWidget);
    await tester.enterText(code, '123456');
    await tester.pump();
    await tester.tap(approve);
    await tester.pumpAndSettle();
    expect(find.textContaining('Код не подошёл'), findsOneWidget);
    await tester.enterText(code, '012345');
    await tester.pump();
    await tester.tap(approve);
    await tester.pumpAndSettle();
    expect(revoke, findsNothing);
    expect(find.textContaining('Занято мест · 1 из 2'), findsOneWidget);
    expect(find.text('Это устройство'), findsOneWidget);
    expect(find.byKey(const ValueKey('profile-device-revoke-phone')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _DeviceClient implements ManagedProfileBootstrapper, AppFirstClientDataService {
  bool failFetch = true;
  bool failCancel = true;
  bool confirm = false;
  bool removed = false;

  @override
  Future<ClientDeviceList> fetchClientDevices({required HostPlatform hostPlatform}) async {
    if (failFetch) throw StateError('offline');
    return ClientDeviceList.fromJson({
      'limit': 2, 'accountId': 'test',
      'items': [
        {'id': 'other', 'label': 'Other device', 'registryId': 'laptop', 'version': 4,
          'platform': 'windows', 'active': !removed, 'current': false},
        {'id': 'phone', 'platform': 'android', 'active': true, 'current': true},
      ],
    });
  }

  @override
  Future<ClientDeviceConfirmation?> revokeClientDevice({
    required HostPlatform hostPlatform, required ClientDeviceInfo device, String? confirmationId, String? code,
  }) async {
    if (!confirm) throw StateError('offline');
    if (confirmationId == null) return const ClientDeviceConfirmation(id: 'chosen', via: 'telegram');
    if (code != '012345' || confirmationId != 'chosen' || device.registryId != 'laptop' || device.version != 4) {
      throw const BootstrapFailure('invalid', code: 'confirmation_invalid');
    }
    removed = true;
    throw StateError('lost reply');
  }

  @override
  Future<ClientDevicePairingCode> issueDevicePairingCode({required HostPlatform hostPlatform}) async =>
      const ClientDevicePairingCode(id: 'pair', code: 'ABCD-9XYZ', pairingUri: '', expiresAt: '', ttlSeconds: 600);

  @override
  Future<bool> cancelDevicePairingCode({required HostPlatform hostPlatform, required String pairingId}) async {
    if (failCancel) throw StateError('offline');
    return true;
  }

  @override
  Future<ClientNotificationInbox> fetchClientNotifications({required HostPlatform hostPlatform, String after = ''}) async =>
      const ClientNotificationInbox(items: [], nextCursor: '', unreadCount: 0);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _TrialClient extends _DeviceClient implements AppFirstBonusActionService {
  _TrialClient(this.hours, this.claimed);
  final int hours;
  final bool claimed;

  @override
  Future<ClientSubscriptionInfo> fetchClientSubscription({required HostPlatform hostPlatform,
      Duration? requestTimeout, Future<void>? cancelled}) async => ClientSubscriptionInfo.fromJson({
    'lane': claimed ? 'bonusPremium' : 'trialPremium',
    'daysLeft': (hours / 24).ceil(),
    'expiresAt': DateTime.now().toUtc().add(Duration(hours: hours)).toIso8601String(),
    'plans': [{'id': 'start_99', 'title': 'Первый месяц', 'price': '100 ₽'}],
  });

  @override
  Future<AppFirstBonusSummary> fetchBonusSummary({required HostPlatform hostPlatform}) async => AppFirstBonusSummary(
    referralCount: 0, referralCode: '', referralBonusDays: 10, channelBonusPremiumDays: 5,
    channelBonusClaimedAt: claimed ? DateTime.now().toUtc().toIso8601String() : '',
    openingBonusPremiumDays: 0, openingBonusClaimed: false, channelUsername: '',
    tierKey: '', tierPercent: 0, paidReferrals: 0, nextTierKey: '', nextTierAt: null,
  );
}

class _CompletedFirstLaunch implements PokrovFirstLaunchStore {
  @override
  Future<bool> isCompleted() async => true;
  @override
  Future<void> markCompleted() async {}
}

class _MemoryExperience implements PokrovClientExperienceStore {
  @override
  Future<PokrovClientExperienceState> read() async => const PokrovClientExperienceState.empty();
  @override
  Future<void> write(PokrovClientExperienceState state) async {}
}
