import 'package:pokrov_runtime_engine/runtime_engine.dart';

import '../../../app_first_runtime_bootstrap.dart';

/// Owns account actions, access/subscription state and ordered summary refresh.
/// Local routing, runtime truth and rendering remain outside this boundary.
class AccountSessionCoordinator {
  AccountSessionCoordinator({required this.accountActions});

  final AppFirstAccountActionService? accountActions;
  FreeProfileAccess? _freeProfileAccess;
  ClientSubscriptionInfo? _subscriptionInfo;
  Future<void>? _summaryRefresh;
  String? _loginRecoveryDetail;

  FreeProfileAccess? get freeProfileAccess => _freeProfileAccess;
  ClientSubscriptionInfo? get subscriptionInfo => _subscriptionInfo;
  bool get loginRecoveryRequired => _loginRecoveryDetail != null;
  String? get loginRecoveryDetail => _loginRecoveryDetail;

  // A session-guarded subscription owns the account label; cached profile
  // access still governs the capabilities of that profile.
  FreeProfileAccess? get freeProfileAccessForDisplay =>
      _subscriptionInfo?.lane == 'paidUnlimited' ? null : _freeProfileAccess;

  void updateFreeProfileAccess(FreeProfileAccess? value) {
    _freeProfileAccess = value;
  }

  void updateSubscriptionInfo(ClientSubscriptionInfo? value) {
    _subscriptionInfo = value;
    _loginRecoveryDetail = null;
  }

  bool recordSessionFailure(Object error) {
    if (loginRecoveryRequired || error is! BootstrapFailure ||
        !(error.sessionRejected || const {
          'auth_session_expired', 'device_recovery_required', 'fresh_auth_required',
        }.contains(error.code))) return false;
    _loginRecoveryDetail = switch (error.code) {
      'auth_session_expired' || 'refresh_expired' => 'Срок входа истёк. Войди снова по почте или коду.',
      'session_revoked' => 'Сеанс завершён. Войди снова по почте или коду.',
      'device_revoked' => 'Доступ этого устройства отозван. Подключи его заново.',
      'device_recovery_required' => 'Сохранённый вход недоступен. Войди по почте или коду.',
      _ => 'Войди по коду из Telegram или почты аккаунта.',
    };
    return true;
  }

  void clearSubscriptionInfo() {
    _subscriptionInfo = null;
  }

  Future<void> refreshSummary({
    required Future<bool> Function() refreshSubscription,
    required Future<void> Function() refreshBonus,
    required Future<void> Function() refreshInbox,
    required bool Function() isActive,
  }) {
    return _summaryRefresh ??= _loadSummary(
      refreshSubscription: refreshSubscription,
      refreshBonus: refreshBonus,
      refreshInbox: refreshInbox,
      isActive: isActive,
    ).whenComplete(() {
      _summaryRefresh = null;
    });
  }

  Future<void> _loadSummary({
    required Future<bool> Function() refreshSubscription,
    required Future<void> Function() refreshBonus,
    required Future<void> Function() refreshInbox,
    required bool Function() isActive,
  }) async {
    if (loginRecoveryRequired) return;
    // These reads can refresh the same expired session. Preserve their order
    // to avoid competing account transactions during first launch.
    await refreshSubscription();
    if (!loginRecoveryRequired && isActive()) {
      await refreshBonus();
    }
    if (!loginRecoveryRequired && isActive()) {
      await refreshInbox();
    }
  }
}
