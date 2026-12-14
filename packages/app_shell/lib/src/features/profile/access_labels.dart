part of pokrov_app_shell;

String _trialTimeLeft(ClientSubscriptionInfo info, {bool sentence = false}) {
  final remaining = DateTime.tryParse(info.expiresAt)?.difference(DateTime.now()) ?? Duration(days: info.daysLeft);
  if (remaining <= Duration.zero) return 'Срок истёк';
  if (remaining < const Duration(hours: 1)) return sentence ? 'Осталось меньше часа' : 'Меньше часа';
  final hours = remaining <= const Duration(days: 1);
  final count = (remaining.inMilliseconds / (hours ? Duration.millisecondsPerHour : Duration.millisecondsPerDay)).ceil();
  final singular = count % 10 == 1 && count % 100 != 11;
  final word = singular ? 'час' : count >= 11 && count <= 14 ? 'часов'
      : count % 10 >= 2 && count % 10 <= 4 ? 'часа' : 'часов';
  final value = hours ? '$count $word' : ruDays(count);
  return sentence ? '${singular ? 'Остался' : 'Осталось'} $value' : value;
}

String _accessMainLabel(
  SeedAppContext appContext,
  AppFirstBonusSummary? bonus, [
  FreeProfileAccess? freeProfileAccess,
  ClientSubscriptionInfo? subscriptionInfo,
]) {
  final freeLabel = _freeProfileAccessLabel(freeProfileAccess);
  if (subscriptionInfo?.lifetime == true) return 'Бессрочный доступ';
  if (freeLabel != null) {
    return freeLabel;
  }
  final claimed = (bonus?.channelBonusClaimedAt ?? '').trim().isNotEmpty;
  final lane = _effectiveAccessLane(appContext, subscriptionInfo);
  final liveDays = subscriptionInfo?.daysLeft ?? 0;
  return switch (lane) {
    AccessLane.trialPremium => liveDays > 0
        ? '${ruDays(liveDays)} ${claimed ? 'доступа' : 'пробного доступа'}'
        : 'Пробный доступ',
    AccessLane.bonusPremium =>
      liveDays > 0 ? '${ruDays(liveDays)} доступа' : 'Бонусный доступ',
    AccessLane.paidUnlimited =>
      liveDays > 0 ? '${ruDays(liveDays)} доступа' : 'Премиум активен',
    AccessLane.freeMonthly => 'Базовый режим',
    AccessLane.freeSoftMode => 'Лимит закончился',
    AccessLane.expiredOrBlocked => 'Доступ не активен',
    null => 'Статус доступа уточняется',
  };
}

String _accessShortValue(
  SeedAppContext appContext,
  AppFirstBonusSummary? bonus, [
  FreeProfileAccess? freeProfileAccess,
  ClientSubscriptionInfo? subscriptionInfo,
]) {
  final freeValue = _freeProfileAccessShortValue(freeProfileAccess);
  if (subscriptionInfo?.lifetime == true) return 'Бессрочно';
  if (freeValue != null) {
    return freeValue;
  }
  final lane = _effectiveAccessLane(appContext, subscriptionInfo);
  final liveDays = subscriptionInfo?.daysLeft ?? 0;
  return switch (lane) {
    AccessLane.trialPremium => liveDays > 0 ? _trialTimeLeft(subscriptionInfo!) : 'Пробный',
    AccessLane.bonusPremium => liveDays > 0 ? _trialTimeLeft(subscriptionInfo!) : 'Бонусный',
    AccessLane.paidUnlimited => liveDays > 0 ? ruDays(liveDays) : 'Премиум',
    AccessLane.freeMonthly => 'Базовый',
    AccessLane.freeSoftMode => 'Лимит',
    AccessLane.expiredOrBlocked => 'Нет доступа',
    null => 'Узнать срок',
  };
}

AccessLane? _effectiveAccessLane(
  SeedAppContext appContext,
  ClientSubscriptionInfo? subscriptionInfo,
) {
  return switch (subscriptionInfo?.lane.trim()) {
    'trialPremium' => AccessLane.trialPremium,
    'bonusPremium' => AccessLane.bonusPremium,
    'paidUnlimited' => AccessLane.paidUnlimited,
    'freeMonthly' => AccessLane.freeMonthly,
    'freeSoftMode' => AccessLane.freeSoftMode,
    'expiredOrBlocked' => AccessLane.expiredOrBlocked,
    _ => null,
  };
}

String? _freeProfileAccessLabel(FreeProfileAccess? access) {
  if (access == null) {
    return null;
  }
  if (access.hasRecoverableError) {
    return 'Базовый доступ требует обновления';
  }
  if (access.isPending) {
    return 'Обновляем базовый доступ';
  }
  if (access.needsConservativePresentation) {
    return 'Статус доступа уточняется';
  }
  if (access.isConfirmedSoftMode || access.isFreeAccess) {
    return 'Базовый режим';
  }
  return null;
}

String? _freeProfileAccessShortValue(FreeProfileAccess? access) {
  if (access == null) {
    return null;
  }
  if (access.hasRecoverableError) {
    return 'Обновить';
  }
  if (access.isPending) {
    return 'Обновляем';
  }
  if (access.needsConservativePresentation) {
    return 'Проверяем';
  }
  if (access.isConfirmedSoftMode || access.isFreeAccess) {
    return 'Базовый';
  }
  return null;
}

String? _freeProfileAccessNotice(FreeProfileAccess? access) {
  if (access == null) {
    return null;
  }
  if (access.hasRecoverableError) {
    return 'Не удалось обновить базовый доступ. Через минуту нажми «Обновить доступ». Если ошибка повторится, напиши в поддержку.';
  }
  if (access.isPending) {
    return 'Мы обновляем базовый доступ. Попробуй подключиться через минуту.';
  }
  if (access.isConfirmedSoftMode) {
    return 'Лимит базового режима закончился. Доступ продолжится в базовом режиме.';
  }
  if (access.needsConservativePresentation) {
    return 'Статус базового доступа уточняется. Перед подключением нажми «Обновить доступ».';
  }
  return null;
}

String _telegramBonusHomeLabel(
  AppFirstBonusSummary? bonus,
) {
  final claimed = (bonus?.channelBonusClaimedAt ?? '').trim().isNotEmpty;
  if (claimed) {
    return 'Telegram-бонус активен';
  }
  return '+${ruDays(_availableTelegramBonusDays(bonus))} за Telegram';
}

/// New claims use the server-advertised positive reward, with the current
/// product fallback when the summary has not loaded yet. A claimed reward is
/// rendered separately from its backend-returned value and is never coerced
/// to this fallback.
int _availableTelegramBonusDays(AppFirstBonusSummary? bonus) {
  final days = bonus?.channelBonusPremiumDays ?? 0;
  return days > 0 ? days : 5;
}
