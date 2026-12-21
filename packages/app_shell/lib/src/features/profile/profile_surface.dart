part of pokrov_app_shell;

/// The old Profile is split: account things live on «Доступ», settings on
/// «Настройки». Both tabs share the sheets below.
enum _ProfilePart { access, settings }

class _ProfileSection extends StatelessWidget {
  const _ProfileSection({
    required this.part,
    this.pendingChanges,
    this.returnOffer,
    this.onReminders,
    this.subscriptionReadFailed = false,
    this.pendingCheckout = false,
    required this.appContext,
    required this.freeProfileAccess,
    required this.loginRecoveryDetail,
    required this.selectedRouteMode,
    required this.hasProvisionedAccess,
    required this.onOpenHandoff,
    required this.onPromoEvent,
    required this.onOpenSupportHub,
    required this.onOpenDiagnostics,
    this.onOpenConnectionDiagnostics,
    required this.onShareApp,
    required this.appShareBusy,
    required this.onCreateTelegramLink,
    required this.onCheckTelegramBonus,
    required this.onClaimTelegramBonus,
    required this.telegramBonusStatus,
    required this.telegramBonusBusy,
    required this.telegramBonusCanClaim,
    required this.telegramBonusError,
    required this.bonusSummary,
    required this.bonusSummaryBusy,
    required this.onOpenRewards,
    required this.accountRefreshBusy,
    required this.onRefreshAccountSummary,
    required this.onRefreshBonusSummary,
    required this.warpPolicy,
    required this.warpRuntimeConsent,
    required this.warpBusy,
    required this.connectionPresentation,
    required this.runtimeHeadline,
    required this.onOpenWarp,
    this.onOpenBypass,
    this.onOpenWhitelist,
    this.whitelistSelection,
    required this.themeMode,
    required this.onThemeModeChanged,
    this.seasonalTheme = true,
    this.onSeasonalThemeChanged,
    required this.onOpenRules,
    required this.onOpenLocations,
    required this.onOpenHomeTiles,
    this.onWarpConsentChanged,
    this.bypassEnabled = false,
    required this.subscriptionInfo,
    required this.systemSurfacePreferences,
    required this.onSystemSurfacePreferencesChanged,
    required this.windowsShellPreferences,
    required this.onWindowsShellPreferencesChanged,
    required this.onOpenNotificationSettings,
    required this.notifications,
    required this.notificationsUnread,
    required this.notificationsBusy,
    required this.notificationsUsingCache,
    required this.notificationsCachedAt,
    required this.onOpenNotifications,
    required this.onRefreshNotifications,
    required this.onDismissNotifications,
    required this.onFetchDevices,
    required this.onRevokeDevice,
    required this.onIssuePairingCode,
    this.onTransfer,
    required this.onCancelPairingCode,
  });

  final SeedAppContext appContext;
  final FreeProfileAccess? freeProfileAccess;
  final String? loginRecoveryDetail;
  bool get loginRecoveryRequired => loginRecoveryDetail != null;
  final RouteMode selectedRouteMode;
  final bool hasProvisionedAccess;
  final void Function(String label, String value) onOpenHandoff;
  final void Function(AppFirstPromoSlot slot, String eventName) onPromoEvent;
  final VoidCallback onOpenSupportHub;
  final VoidCallback onOpenDiagnostics;
  final VoidCallback? onOpenConnectionDiagnostics;
  final Future<void> Function() onShareApp;
  final bool appShareBusy;
  final VoidCallback onCreateTelegramLink;
  final VoidCallback onCheckTelegramBonus;
  final VoidCallback onClaimTelegramBonus;
  final String telegramBonusStatus;
  final bool telegramBonusBusy;
  final bool telegramBonusCanClaim;
  final String? telegramBonusError;

  final AppFirstBonusSummary? bonusSummary;
  final bool bonusSummaryBusy;
  final VoidCallback onOpenRewards;
  final bool accountRefreshBusy;
  final Future<void> Function() onRefreshAccountSummary;
  final Future<void> Function() onRefreshBonusSummary;
  final WarpRuntimePolicy warpPolicy;
  final bool warpRuntimeConsent;
  final bool warpBusy;
  final ConnectionPresentation connectionPresentation;
  final String? runtimeHeadline;
  final Future<void> Function() onOpenWarp;
  final VoidCallback? onOpenBypass;
  final VoidCallback? onOpenWhitelist;
  final String? whitelistSelection;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final bool seasonalTheme;
  final ValueChanged<bool>? onSeasonalThemeChanged;
  final _ProfilePart part;
  final Widget? returnOffer;
  final VoidCallback? onReminders;
  final Widget? pendingChanges;
  final void Function({_RuleTarget? target}) onOpenRules;
  final VoidCallback onOpenLocations;
  final VoidCallback onOpenHomeTiles;
  final ValueChanged<bool>? onWarpConsentChanged;
  final bool bypassEnabled;
  final ClientSubscriptionInfo? subscriptionInfo;
  final bool subscriptionReadFailed;
  final bool pendingCheckout;
  final PokrovSystemSurfacePreferences systemSurfacePreferences;
  final Future<bool> Function(PokrovSystemSurfacePreferences preferences)
      onSystemSurfacePreferencesChanged;
  final PokrovWindowsShellPreferences windowsShellPreferences;
  final Future<bool> Function(PokrovWindowsShellPreferences preferences)
      onWindowsShellPreferencesChanged;
  final Future<bool> Function() onOpenNotificationSettings;
  final List<ClientNotificationItem> notifications;
  final int notificationsUnread;
  final bool notificationsBusy;
  final bool notificationsUsingCache;
  final String notificationsCachedAt;
  final VoidCallback onOpenNotifications;
  final Future<void> Function() onRefreshNotifications;
  final Future<bool> Function(List<String> ids) onDismissNotifications;
  final Future<ClientDeviceList> Function() onFetchDevices;
  final _RemoveDevice onRevokeDevice;
  final Future<ClientDevicePairingCode> Function() onIssuePairingCode;
  final VoidCallback? onTransfer;
  final Future<bool> Function(String pairingId) onCancelPairingCode;

  String _bonusHubValue() {
    final summary = bonusSummary;
    if (bonusSummaryBusy) {
      return 'Обновляем';
    }
    if (summary == null) {
      return _bonusPaidRequired(null)
          ? _PlatformProductCopy.telegramRewardLabel
          : 'Открыть';
    }
    if (summary.wheelState?.canSpin == true) return 'Можно крутить рулетку';
    if (summary.loyalty case final loyalty? when loyalty.paidMonths > 0) {
      return 'Стаж · ${_ruMonths(loyalty.paidMonths)}';
    }
    if (_bonusPaidRequired(summary)) {
      if (summary.channelBonusClaimed) {
        return 'Telegram получен';
      }
      final bonusDays = _availableTelegramBonusDays(summary);
      return bonusDays > 0 ? '+${ruDays(bonusDays)}' : 'Telegram';
    }
    final claimed = summary.channelBonusClaimed;
    final bonusDays = claimed
        ? summary.channelBonusPremiumDays
        : _availableTelegramBonusDays(summary);
    final parts = <String>[
      if (bonusDays > 0) '+${ruDays(bonusDays)}',
      if (summary.referralCount > 0) '${summary.referralCount} реф.',
    ];
    return parts.isEmpty ? 'Открыть' : parts.join(' · ');
  }

  bool _bonusPaidRequired(AppFirstBonusSummary? summary) {
    if (summary?.rewardAccess.paidRequired ?? false) {
      return true;
    }
    return _effectiveAccessLane(appContext, subscriptionInfo) ==
        AccessLane.trialPremium;
  }

  Future<void> _showLoginOptions(BuildContext context) => _showRedeemSheet(
    context, hintCode: appContext.redeemHint,
    onRedeem: (code) => onOpenHandoff('redeem', code),
    onTelegramCode: () => onOpenHandoff('telegram-login-code', ''),
    onEmailRecovery: () => onOpenHandoff('email-recovery', ''),
    onBackupLogin: () => onOpenHandoff('backup-login', ''),
  );

  VoidCallback? get _inviteFamily => subscriptionInfo?.familyCanInvite == true
      ? () => onOpenHandoff('cabinet', '/devices/') : null;

  void _devices(BuildContext context) => _showDevicesSheet(
    context, onSupport: onOpenSupportHub,
    onTransfer: onTransfer,
    onInviteFamily: _inviteFamily,
    onFetchDevices: onFetchDevices, onRevokeDevice: onRevokeDevice,
    onIssuePairingCode: onIssuePairingCode, onCancelPairingCode: onCancelPairingCode,
  );

  void _account(BuildContext context) {
    final telegramLinked = subscriptionInfo?.telegramLinked == true;
    final emailLinked = subscriptionInfo?.emailVerified == true;
    ui.showPokrovSheet<void>(context, (context) => SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Telegram и почта', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
        ui.PokrovRow(title: 'Telegram', value: telegramLinked ? 'Привязан' : 'Привязать',
          onTap: telegramLinked || telegramBonusBusy ? null : onCreateTelegramLink),
        ui.PokrovRow(title: 'Почта', value: emailLinked ? 'Подтверждена' : 'Добавить',
          onTap: emailLinked ? null : () => _showEmailRecoverySheet(context,
            appContext: appContext, onOpenHandoff: onOpenHandoff)),
        ui.PokrovRow(title: 'Резервный код', value: 'Получить', onTap: () {
          Navigator.pop(context);
          onOpenHandoff('recovery-code', '');
        }),
        ui.PokrovRow(title: 'Личный кабинет', onTap: () => onOpenHandoff('cabinet', appContext.cabinetUrl)),
      ]),
    ));
  }

  void _about(BuildContext context) => ui.showPokrovSheet<void>(context, (context) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('POKROV ' + pokrovClientVersion, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
      Text('Обновления приходят в уведомления.', style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
      ui.PokrovRow(title: 'Проверить обновление', onTap: () {
        Navigator.of(context).pop();
        onOpenHandoff('check-update', '');
      }),
      ui.PokrovRow(title: 'Публичная оферта', onTap: () => onOpenHandoff('legal', PlatformProductFacts.offerUrl)),
      ui.PokrovRow(title: 'Конфиденциальность', onTap: () => onOpenHandoff('legal', PlatformProductFacts.privacyUrl)),
      ui.PokrovRow(title: 'Официальные релизы', onTap: () => onOpenHandoff('release', PlatformProductFacts.githubReleasesUrl)),
    ]),
  ));

  @override
  Widget build(BuildContext context) {
    final summary = bonusSummary;
    final linked = <String>[
      if (subscriptionInfo?.telegramLinked == true) 'Telegram',
      if (subscriptionInfo?.emailVerified == true) 'почта',
    ];
    return RefreshIndicator(
      onRefresh: part == _ProfilePart.access
          ? onRefreshAccountSummary
          : () async => Future.wait<void>([onRefreshBonusSummary(), onRefreshNotifications()]),
      child: part == _ProfilePart.access
          ? SafeArea(
              bottom: false,
              child: Column(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: OutlinedButton.icon(
                      key: const ValueKey('access-refresh'),
                      onPressed: accountRefreshBusy ? null : onRefreshAccountSummary,
                      icon: const Icon(Icons.refresh),
                      label: Text(accountRefreshBusy ? 'Обновляем…' : 'Обновить доступ'),
                    ),
                  ),
                ),
                Expanded(child: _buildAccess(context, summary, linked)),
              ]),
            )
          : ui.SettingsScreen(entries: _settingsEntries(context), pendingChanges: pendingChanges),
    );
  }

  Widget _buildAccess(BuildContext context, AppFirstBonusSummary? summary, List<String> linked) {
    final accountPromo = (summary?.promoSlots.visibleForPlacement('account') ?? const <AppFirstPromoSlot>[])
        .where(_isRenderableHomePromoSlot).firstOrNull;
    final expires = _formatClientDate(subscriptionInfo?.expiresAt ?? '');
    final unknown = subscriptionInfo == null && freeProfileAccess == null;
    final info = subscriptionInfo;
    final activate = info?.lane == 'paidUnlimited' && info?.awaitingFirstConnection == true && !pendingCheckout;
    final trial = !loginRecoveryRequired && info != null && !info.lifetime &&
        (info.lane == 'trialPremium' || info.lane == 'bonusPremium');
    final expiresAt = DateTime.tryParse(info?.expiresAt ?? '');
    final channelStep = summary?.channelBonusEligible == true && summary?.channelBonusClaimed != true;
    final bonusFirst = trial && channelStep && !pendingCheckout && !subscriptionReadFailed &&
        (expiresAt == null ? info.daysLeft > 1 : expiresAt.difference(DateTime.now()) > const Duration(days: 1));
    final intro = info?.plans.where((plan) => plan.id == 'start_99').firstOrNull;
    final purchase = pendingCheckout ? 'Проверить оплату'
        : trial ? intro == null || intro.price.isEmpty ? 'Выбрать тариф' : 'Выбрать тариф от ${intro.price}'
        : 'Продлить доступ';
    void buy() => onOpenHandoff('renew', '');
    void bonus() {
      if (telegramBonusBusy) return;
      if (telegramBonusCanClaim) return onClaimTelegramBonus();
      if (info?.telegramLinked == false) return onCreateTelegramLink();
      ui.showPokrovSheet<void>(context, (_) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: _RewardsTelegramCard(summary: summary, onTelegramBonus: onCheckTelegramBonus, onOpenHandoff: onOpenHandoff),
      ));
    }
    final bonusDays = ruDays(_availableTelegramBonusDays(summary));
    final emailStep = !trial && subscriptionInfo != null && subscriptionInfo?.emailVerified != true;
    final steps = <(ui.NextStepTip, VoidCallback)>[
      if (bonusFirst) (ui.NextStepTip(title: purchase, text: 'Посмотреть сроки и способы оплаты',
          icon: Icons.calendar_month_rounded), buy)
      else if (channelStep) (ui.NextStepTip(title: telegramBonusCanClaim ? 'Забрать $bonusDays' : 'Ещё $bonusDays за Telegram',
          text: telegramBonusError ?? 'За подписку на канал POKROV', icon: Icons.send_rounded), bonus),
      if (emailStep) (const ui.NextStepTip(title: 'Добавь почту', text: 'Чтобы не потерять доступ',
          icon: Icons.alternate_email_rounded), () => _account(context)),
    ];
    return ui.AccessScreen(
      onGuide: () => onOpenHandoff('help-guide', 'account'),
      devicePanel: appContext.hostPlatform == HostPlatform.windows
          ? ui.PokrovCard(padding: const EdgeInsets.symmetric(vertical: 14), child: _DevicesSheet(
            key: ValueKey(subscriptionInfo),
            embedded: true, onSupport: onOpenSupportHub,
            onFetchDevices: onFetchDevices, onRevokeDevice: onRevokeDevice,
            onIssuePairingCode: onIssuePairingCode, onCancelPairingCode: onCancelPairingCode,
          ))
          : null,
      data: ui.AccessViewData(
        accessBadge: loginRecoveryRequired ? 'Аккаунт' : switch (subscriptionInfo?.lane) {
          'paidUnlimited' => 'Подписка',
          'trialPremium' => 'Пробный период',
          'bonusPremium' => 'Бонусные дни',
          'expiredOrBlocked' => 'Срок подписки',
          _ => 'Твой аккаунт',
        },
        accessTitle: loginRecoveryRequired ? 'Нужно восстановить вход'
            : unknown ? (subscriptionReadFailed ? 'Не удалось проверить доступ' : 'Проверяем доступ…')
            : activate || trial && info.awaitingFirstConnection ? '${ruDays(info!.daysLeft)} после подключения'
            : trial && info.daysLeft > 0 ? _trialTimeLeft(info, sentence: true)
            : _accessMainLabel(appContext, summary, freeProfileAccess, subscriptionInfo),
        accessDetail: loginRecoveryRequired ? loginRecoveryDetail!
            : [
              if (subscriptionReadFailed)
                unknown ? 'Проверь интернет и нажми «Обновить доступ».'
                    : 'Не удалось обновить доступ. Показаны последние данные.',
              _freeProfileAccessNotice(freeProfileAccess) ?? (expires.isEmpty ? '' : 'До $expires'),
              if (trial && info.deviceUsage.isNotEmpty) 'Устройства · ${info.deviceUsage}',
              if (trial) 'При покупке остаток сохранится.',
              if (_formatClientDate(info?.familyExpiresAt ?? '').isNotEmpty)
                'Семейное место на этом устройстве до ${_formatClientDate(info!.familyExpiresAt)}',
              if (bonusFirst && telegramBonusError != null) telegramBonusError!,
              if (subscriptionInfo != null && (subscriptionInfo!.usageSource.isNotEmpty || subscriptionInfo!.trafficUsedBytes > 0))
                'Трафик всех устройств · ${ui.formatTrafficBytes(subscriptionInfo!.trafficUsedBytes)}',
            ].where((line) => line.isNotEmpty).join('\n'),
        accountLinked: loginRecoveryRequired ? 'Войти' : subscriptionInfo == null ? 'Проверить'
            : linked.isEmpty ? 'Добавить' : linked.join(' · '),
        bonuses: _bonusHubValue(),
      ),
      adSlot: returnOffer == null && accountPromo == null ? null : Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (returnOffer != null) returnOffer!,
          if (accountPromo != null) _HomeAdminPromoCard(slot: accountPromo, compact: false,
            keyPrefix: 'profile-promo', onOpenHandoff: onOpenHandoff, onPromoEvent: onPromoEvent),
        ]),
      accessActionLabel: loginRecoveryRequired ? 'Восстановить вход'
          : unknown && !pendingCheckout ? 'Открыть кабинет'
          : subscriptionInfo?.lifetime == true ? 'Мои устройства'
          : activate ? 'Подключить VPN'
          : bonusFirst ? telegramBonusBusy ? 'Проверяем…' : telegramBonusCanClaim
              ? 'Забрать $bonusDays' : 'Получить $bonusDays за Telegram'
          : purchase,
      onRenew: loginRecoveryRequired ? () => _showLoginOptions(context)
          : unknown && !pendingCheckout ? () => onOpenHandoff('cabinet', appContext.cabinetUrl)
          : subscriptionInfo?.lifetime == true ? () => _devices(context)
          : activate ? () => onOpenHandoff('activate-vpn', '')
          : bonusFirst ? bonus : buy,
      steps: [for (final step in steps) step.$1],
      onStep: (index) => steps[index].$2(),
      onDevices: () => _devices(context),
      onAddDevice: () => _devices(context),
      onInviteFamily: _inviteFamily,
      onActivate: () => _showLoginOptions(context),
      onAccount: loginRecoveryRequired ? () => _showLoginOptions(context)
          : subscriptionInfo == null ? onRefreshAccountSummary : () => _account(context),
      onBonuses: onOpenRewards,
      onTelegramProxy: () => onOpenHandoff('cabinet',
        Uri.parse(appContext.cabinetUrl).resolve('/telegram/').toString()),
      onShare: appShareBusy ? null : () => unawaited(onShareApp()),
    );
  }

  /// Every setting in one list; the screen's search runs over the same
  /// entries, so expert settings are found without opening their section.
  List<ui.SettingsEntry> _settingsEntries(BuildContext context) {
    const connection = 'Подключение';
    const app = 'Приложение';
    const expert = ui.pokrovExpertGroup;
    final windows = appContext.hostPlatform == HostPlatform.windows;
    final managedDns = windows && windowsOwnedDnsConfigured;
    final appSettings = windows
        ? () => _showWindowsShellPreferencesSheet(context, preferences: windowsShellPreferences,
            onChanged: onWindowsShellPreferencesChanged)
        : appContext.hostPlatform == HostPlatform.android
            ? () => _showSystemSurfacePreferencesSheet(context, onOpenNotificationSettings: onOpenNotificationSettings)
            : null;
    return [
      ui.SettingsEntry(group: connection, title: 'Что идёт через POKROV', hint: 'Режим, приложения и сервисы',
        value: _routeModeShortLabel(selectedRouteMode), keywords: 'маршрут правила россия напрямую приложения сервисы',
        icon: Icons.alt_route_rounded, onTap: () => onOpenRules()),
      ui.SettingsEntry(group: connection, title: 'Страна', hint: 'Авто или конкретная страна',
        keywords: 'локация сервер соединение вручную мост', icon: Icons.public_rounded, onTap: onOpenLocations),
      ui.SettingsEntry(group: connection, title: 'Запасной путь', hint: 'Дополнительный маршрут подключения',
        keywords: 'warp cloudflare', icon: Icons.cloud_outlined, toggled: warpRuntimeConsent,
        onTap: warpPolicy.canOfferRuntime && onWarpConsentChanged != null
            ? () => onWarpConsentChanged!(!warpRuntimeConsent) : () => unawaited(onOpenWarp())),
      ui.SettingsEntry(group: connection, title: 'Способ подключения', hint: 'WARP, WARP через HTTPS или Psiphon',
        keywords: 'warp cloudflare https psiphon', icon: Icons.info_outline_rounded, onTap: () => unawaited(onOpenWarp())),
      if (onOpenBypass != null) ui.SettingsEntry(group: connection, title: 'Обход блокировок',
        hint: 'Поддерживаемые сервисы сначала напрямую, при сбое через VPN', value: bypassEnabled ? 'Включён' : 'Выключен',
        keywords: 'dpi youtube zapret byedpi', icon: Icons.turn_right_rounded, onTap: onOpenBypass),
      ui.SettingsEntry(group: app, title: 'Виджеты на главной', hint: 'Что показывать на экране «Защита»',
        keywords: 'главная плитки', icon: Icons.dashboard_customize_outlined, onTap: onOpenHomeTiles),
      ui.SettingsEntry(group: app, title: 'Тема', hint: 'Светлая, тёмная, праздничное оформление',
        value: _themeModeLabel(themeMode), keywords: 'тёмная светлая праздник оформление', icon: Icons.palette_outlined,
        onTap: () => _showThemeModeSheet(context, selected: themeMode, onChanged: onThemeModeChanged,
          seasonal: seasonalTheme, onSeasonalChanged: onSeasonalThemeChanged)),
      if (onReminders != null)
        ui.SettingsEntry(group: app, title: 'Напоминания', hint: 'Когда, куда и на какое устройство писать',
          keywords: 'уведомления каналы почта Telegram подписка', icon: Icons.notifications_active_outlined,
          onTap: onReminders!),
      ui.SettingsEntry(group: app, title: 'Уведомления', hint: 'Новости POKROV и ответы поддержки',
        value: notificationsUnread > 0 ? 'Новых: $notificationsUnread' : null, icon: Icons.notifications_none_rounded,
        onTap: () {
          onOpenNotifications();
          _showNotificationsSheet(context, notifications: notifications,
            usingCache: notificationsUsingCache, cachedAt: notificationsCachedAt,
            onRefresh: onRefreshNotifications, onDismiss: onDismissNotifications,
            onOpenHandoff: onOpenHandoff, onOpenAction: (action) => onOpenHandoff('notice', action));
        }),
      if (appSettings != null) ui.SettingsEntry(group: app, title: 'Работа приложения',
        hint: windows ? 'Автозапуск и сворачивание в трей' : 'Плитка в шторке и уведомление о VPN',
        keywords: 'автозапуск трей шторка плитка', icon: Icons.tune_rounded, onTap: appSettings),
      if (onOpenConnectionDiagnostics != null) ui.SettingsEntry(group: app, title: 'Диагностика подключений',
        hint: 'Отправка сведений о подключениях и сбоях',
        icon: Icons.health_and_safety_outlined, onTap: onOpenConnectionDiagnostics!),
      ui.SettingsEntry(group: app, title: 'О приложении', hint: 'Обновление, оферта и конфиденциальность',
        value: pokrovClientVersion, keywords: 'обновление версия оферта релизы', icon: Icons.info_outline_rounded,
        onTap: () => _about(context)),
      if (onOpenWhitelist != null) ui.SettingsEntry(group: expert, title: 'Обход белых списков',
        hint: 'Ручной выбор способа подключения', value: whitelistSelection,
        keywords: 'бс автообход', icon: Icons.route_outlined, onTap: onOpenWhitelist),
      ui.SettingsEntry(group: expert, title: 'DNS',
        hint: managedDns ? 'POKROV или другой DNS через HTTPS' : 'Защищённый DNS, SmartDNS, DNS напрямую',
        keywords: 'doh adguard cloudflare google comss quad9 9.9.9.9 wlrus walrus dns-ai malw gemini'
            ' geohide magicdns rockblack xrock перевал pereval dagami${managedDns ? "" : " smartdns"}',
        icon: Icons.dns_outlined,
        onTap: () => onOpenRules(target: _RuleTarget.dns)),
      ui.SettingsEntry(group: expert, title: 'Локальная сеть', hint: 'Принтер, NAS и телевизор напрямую',
        keywords: 'lan подсети принтер', icon: Icons.lan_outlined, onTap: () => onOpenRules(target: _RuleTarget.lan)),
      ui.SettingsEntry(group: expert, title: 'Готовые маршруты и свои правила', hint: 'Сайт через VPN или напрямую',
        keywords: 'правило домен ip адрес видео ии соцсети игры', icon: Icons.rule_rounded,
        onTap: () => onOpenRules(target: _RuleTarget.routes)),
      ui.SettingsEntry(group: expert, title: 'Доверенный Wi-Fi', hint: 'Пауза дома, защита в чужих сетях',
        keywords: 'wifi сеть', icon: Icons.wifi_rounded, onTap: () => onOpenRules(target: _RuleTarget.wifi)),
      ui.SettingsEntry(group: expert, title: 'Защита при обрыве и запуске', hint: windows ? 'Kill Switch и запуск Windows' : 'Kill Switch и постоянный VPN',
        keywords: 'kill switch killswitch обрыв защита блокировка always-on постоянная автозапуск', icon: Icons.shield_outlined,
        onTap: () => onOpenRules(target: _RuleTarget.startup)),
      if (windows) ui.SettingsEntry(group: expert, title: 'Сетевой стек', hint: 'Совместимость, по совету поддержки',
        keywords: 'tun gvisor system mixed', icon: Icons.settings_ethernet_rounded,
        onTap: () => onOpenRules(target: _RuleTarget.stack)),
    ];
  }
}

class _SettingsRowDivider extends StatelessWidget {
  const _SettingsRowDivider();

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Divider(height: 1, thickness: 1, indent: 46, color: p.line);
  }
}

/// Screen-Time-style living counter for entitlement numbers: counts old→new
/// once per data change (the first arrival counts up from zero), rebuilds
/// its text every frame so RU plural forms track the interpolated value, and
/// lands with one soft spring pulse. Static under reduced motion or when the
/// target is zero — bad news is never dramatized.
String _themeModeLabel(ThemeMode mode) {
  return switch (mode) {
    ThemeMode.system => 'Системная',
    ThemeMode.light => 'Светлая',
    ThemeMode.dark => 'Тёмная',
  };
}

void _showThemeModeSheet(
  BuildContext context, {
  required ThemeMode selected,
  required ValueChanged<ThemeMode> onChanged,
  bool seasonal = true,
  ValueChanged<bool>? onSeasonalChanged,
}) {
  void select(ThemeMode mode) {
    // Apply immediately so the springy checkmark is visible, then let the
    // sheet leave once the selection has settled. The settle delay follows
    // the motion scope: under reduced motion the sheet pops right away.
    onChanged(mode);
    final settle = _MotionScope.of(
      context,
    ).duration(const Duration(milliseconds: 320));
    Future<void>.delayed(settle, () {
      if (context.mounted) {
        Navigator.of(context).pop();
      }
    });
  }

  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        key: const ValueKey('profile-theme-sheet'),
        padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Тема', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              'POKROV может следовать системе или всегда открываться в выбранном оформлении.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: PokrovPalette.of(context).muted,
                    height: 1.35,
                  ),
            ),
            const SizedBox(height: 14),
            PokrovCheckRow(
              key: const ValueKey('profile-theme-system'),
              icon: Icons.brightness_auto_outlined,
              title: 'Системная',
              selected: selected == ThemeMode.system,
              onTap: () => select(ThemeMode.system),
            ),
            PokrovCheckRow(
              key: const ValueKey('profile-theme-light'),
              icon: Icons.light_mode_outlined,
              title: 'Светлая',
              selected: selected == ThemeMode.light,
              onTap: () => select(ThemeMode.light),
            ),
            PokrovCheckRow(
              key: const ValueKey('profile-theme-dark'),
              icon: Icons.dark_mode_outlined,
              title: 'Тёмная',
              selected: selected == ThemeMode.dark,
              onTap: () => select(ThemeMode.dark),
            ),
            if (onSeasonalChanged != null) StatefulBuilder(
              builder: (context, setSheet) => SwitchListTile.adaptive(
                key: const ValueKey('profile-seasonal-theme'),
                contentPadding: EdgeInsets.zero,
                title: const Text('Праздничное оформление'),
                subtitle: const Text('Украшения в праздники по дате на устройстве'),
                value: seasonal,
                onChanged: (value) {
                  setSheet(() => seasonal = value);
                  onSeasonalChanged(value);
                },
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

void _showSystemSurfacePreferencesSheet(
  BuildContext context, {
  required Future<bool> Function() onOpenNotificationSettings,
}) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          22,
          4,
          22,
          24 + MediaQuery.viewInsetsOf(sheetContext).bottom,
        ),
        child: Column(
          key: const ValueKey('profile-system-surfaces-sheet'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Шторка и VPN-уведомление',
              style: Theme.of(sheetContext).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              'Android получает только общий статус защиты. Страна, маршрут, приложения, узел и скорость доступны только внутри разблокированного POKROV.',
              style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                    color: PokrovPalette.of(sheetContext).muted,
                    height: 1.35,
                  ),
            ),
            const SizedBox(height: 16),
            Text(
              'Быстрая кнопка',
              style: Theme.of(sheetContext).textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              'Если плитки POKROV нет: открой шторку, нажми «Изменить» и перетащи POKROV в активные кнопки.',
              style: Theme.of(sheetContext).textTheme.bodySmall?.copyWith(
                    color: PokrovPalette.of(sheetContext).muted,
                    height: 1.35,
                  ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const ValueKey(
                  'system-surface-notification-settings-action',
                ),
                onPressed: () {
                  Navigator.of(sheetContext).pop();
                  unawaited(onOpenNotificationSettings());
                },
                icon: const Icon(Icons.settings_outlined),
                label: const Text('Настройки уведомлений Android'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

void _showWindowsShellPreferencesSheet(
  BuildContext context, {
  required PokrovWindowsShellPreferences preferences,
  required Future<bool> Function(PokrovWindowsShellPreferences preferences)
      onChanged,
}) {
  var current = preferences;
  var busy = false;

  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (sheetContext) => StatefulBuilder(
      builder: (sheetContext, setSheetState) {
        Future<void> save(PokrovWindowsShellPreferences next) async {
          if (busy) {
            return;
          }
          setSheetState(() => busy = true);
          final saved = await onChanged(next);
          if (!sheetContext.mounted) {
            return;
          }
          setSheetState(() {
            if (saved) {
              current = next;
            }
            busy = false;
          });
          if (!saved) {
            showPokrovSnack(
              sheetContext,
              'Не удалось сохранить настройки Windows.',
              tone: PokrovSnackTone.danger,
            );
          }
        }

        Widget toggleRow({
          required Key key,
          required String title,
          required String description,
          required bool value,
          required PokrovWindowsShellPreferences Function(bool value) next,
        }) {
          return Padding(
            key: key,
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: Theme.of(sheetContext).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        description,
                        style: Theme.of(sheetContext)
                            .textTheme
                            .bodySmall
                            ?.copyWith(
                              color: PokrovPalette.of(sheetContext).muted,
                              height: 1.3,
                            ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
                PokrovSwitch(
                  value: value,
                  onChanged: busy
                      ? null
                      : (value) {
                          unawaited(save(next(value)));
                        },
                ),
              ],
            ),
          );
        }

        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              22,
              4,
              22,
              24 + MediaQuery.viewInsetsOf(sheetContext).bottom,
            ),
            child: Column(
              key: const ValueKey('profile-windows-shell-sheet'),
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'POKROV в Windows',
                  style: Theme.of(sheetContext).textTheme.titleLarge,
                ),
                const SizedBox(height: 8),
                Text(
                  'Автозапуск открывает приложение, но не включает VPN. Windows запросит разрешение только при подключении.',
                  style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                        color: PokrovPalette.of(sheetContext).muted,
                        height: 1.35,
                      ),
                ),
                const SizedBox(height: 8),
                toggleRow(
                  key: const ValueKey('windows-launch-at-login-toggle'),
                  title: 'Запускать вместе с Windows',
                  description:
                      'POKROV откроется после входа в систему, а подключаться или нет, решаешь ты.',
                  value: current.launchAtLogin,
                  next: (value) => current.copyWith(launchAtLogin: value),
                ),
                const Divider(height: 1),
                toggleRow(
                  key: const ValueKey('windows-close-to-tray-toggle'),
                  title: 'Крестик сворачивает в трей',
                  description:
                      'Если выключить, крестик полностью закроет POKROV. Пункт «Выход» в трее работает всегда.',
                  value: current.closeToTray,
                  next: (value) => current.copyWith(closeToTray: value),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

String _formatClientDate(String iso) {
  final parsed = DateTime.tryParse(iso.trim());
  if (parsed == null) {
    return '';
  }
  final local = parsed.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(local.day)}.${two(local.month)}.${local.year}';
}

void _showEmailRecoverySheet(
  BuildContext context, {
  required SeedAppContext appContext,
  required void Function(String label, String value) onOpenHandoff,
}) {
  final emailUrl = Uri.parse(
    appContext.cabinetUrl,
  ).replace(path: '/settings/');
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    sheetAnimationStyle: _pokrovSheetAnimationStyle(context),
    builder: (context) => SafeArea(
      top: false,
      child: SingleChildScrollView(
        key: const ValueKey('profile-email-recovery-sheet'),
        padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Почта и восстановление',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              'Добавь почту в настройках кабинета, чтобы входить по коду из письма.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: PokrovPalette.of(context).muted,
                    height: 1.35,
                  ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.icon(
                  key: const ValueKey('profile-email-add-action'),
                  onPressed: () {
                    Navigator.of(context).pop();
                    onOpenHandoff('cabinet', emailUrl.toString());
                  },
                  icon: const Icon(Icons.alternate_email_rounded),
                  label: const Text('Добавить почту'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('profile-email-cabinet-action'),
                  onPressed: () {
                    Navigator.of(context).pop();
                    onOpenHandoff('cabinet', appContext.cabinetUrl);
                  },
                  icon: const Icon(Icons.web_outlined),
                  label: const Text('Кабинет'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('profile-email-recovery-action'),
                  onPressed: () {
                    Navigator.of(context).pop();
                    onOpenHandoff('email-recovery', '');
                  },
                  icon: const Icon(Icons.lock_reset_rounded),
                  label: const Text('Восстановить'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
