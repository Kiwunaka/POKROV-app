part of pokrov_app_shell;

class _RewardsState {
  const _RewardsState({this.summary, this.busy = false, this.error, this.reward, this.renewal});

  final AppFirstBonusSummary? summary;
  final bool busy;
  final String? error;
  final AppFirstBonusRewardResult? reward;
  final String? renewal;

  ClientBonusWheel? get wheel => reward?.wheelState ?? summary?.wheelState;
  bool get canSpin => !busy && error == null && reward == null && wheel?.canSpin == true;
}

String _ruMonths(int count) {
  final ending = count % 100;
  if (ending >= 11 && ending <= 14) return '$count месяцев';
  return switch (count % 10) {
    1 => '$count месяц',
    2 || 3 || 4 => '$count месяца',
    _ => '$count месяцев',
  };
}

String _loyaltyCaption(ClientLoyalty loyalty) {
  final next = loyalty.nextMonths;
  final days = loyalty.nextDays;
  final earned = loyalty.awardedDays > 0 ? 'Начислено ${ruDays(loyalty.awardedDays)}. ' : '';
  if (next == null || days == null) return '${earned}Все награды получены.';
  if (next <= loyalty.paidMonths) return '${earned}При следующей оплате добавим ${ruDays(days)} за прошлые покупки.';
  return '${earned}За ${_ruMonths(next)} добавим ${earned.isEmpty ? '' : 'ещё '}${ruDays(days)}.';
}

extension _RewardScreens on _PokrovSeedShellState {
  void _openRewards() {
    if (pokrovPrivateClient || _accountSessionChanging) return;
    unawaited(_loadBonusSummary(force: true));
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (context) => ValueListenableBuilder(
        valueListenable: _rewards,
        builder: (context, state, _) => _rewardsPage(context, state),
      ),
    ));
  }

  Widget _rewardsPage(BuildContext context, _RewardsState state) {
    final summary = state.summary;
    final loyalty = summary?.loyalty;
    final wheel = state.wheel;
    final paidRequired = summary?.rewardAccess.eligible != true;
    final canInvite = _subscriptionInfo?.familyCanInvite == true;
    final familyUntil = _formatClientDate(_subscriptionInfo?.familyExpiresAt ?? '');
    void details(Widget child) => ui.showPokrovSheet<void>(context,
        (_) => SafeArea(top: false, child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24), child: child)));
    void refresh() => unawaited(_loadBonusSummary(force: true));

    return ui.BonusesScreen(
      data: ui.BonusesViewData(
        total: loyalty == null ? '' : _ruMonths(loyalty.paidMonths),
        totalCaption: loyalty == null ? 'Бонусы и подарки' : 'Оплаченный стаж',
        breakdown: loyalty == null ? 'Приглашай друзей и получай дни к подписке.' : _loyaltyCaption(loyalty),
        notice: state.busy ? 'Обновляем бонусы…' : state.error,
        items: [
          if (wheel != null) ui.BonusItem(id: 'wheel', title: 'Рулетка',
            subtitle: _wheelStatus(wheel),
            state: wheel.canSpin ? ui.BonusState.available : ui.BonusState.locked),
          if (summary != null) ui.BonusItem(id: 'telegram', title: 'Telegram',
            subtitle: summary.channelBonusClaimed ? 'Бонус получен'
                : _telegramBonusCanClaim ? 'Забрать ${ruDays(_availableTelegramBonusDays(summary))}'
                : _telegramBonusHomeLabel(summary),
            state: summary.channelBonusClaimed ? ui.BonusState.done : ui.BonusState.available),
          ui.BonusItem(id: 'referral', title: 'Пригласить друга',
            subtitle: 'Другу ${ruDays(PlatformProductFacts.referralFriendDays)}, тебе ${ruDays(PlatformProductFacts.referralReferrerDays)}',
            state: paidRequired ? ui.BonusState.locked : ui.BonusState.available),
          const ui.BonusItem(id: 'gift', title: 'Подарить подписку',
            subtitle: 'Открытка с пожеланием и отдельный доступ', state: ui.BonusState.available),
          ui.BonusItem(id: 'family', title: canInvite ? 'Пригласить близкого' : 'Семейный доступ',
            subtitle: familyUntil.isNotEmpty ? 'Место на этом устройстве до $familyUntil'
                : canInvite ? 'Выделить свободное место в своей подписке' : 'На тарифе с пятью устройствами',
            state: ui.BonusState.available),
          const ui.BonusItem(id: 'switch', title: 'Уже оплатил другой VPN?',
            subtitle: 'Перенести до 30 дней при первой покупке от 250 ₽', state: ui.BonusState.available),
          if (summary?.promoSlots.visibleForPlacement('rewards').isNotEmpty ?? false)
            const ui.BonusItem(id: 'promos', title: 'Акции', subtitle: 'Предложения для тебя', state: ui.BonusState.available),
          const ui.BonusItem(id: 'history', title: 'История бонусов', subtitle: 'Последние начисления', state: ui.BonusState.available),
        ],
        achievements: [for (final item in summary?.achievementItems ?? const <AppFirstAchievementItem>[])
          ui.Achievement(item.title, earned: item.unlocked, description: item.description)],
      ),
      loyalty: loyalty == null ? null : _LoyaltyProgress(
          loyalty: loyalty, onTap: () => details(_LoyaltyDetails(loyalty: loyalty))),
      onBack: () => Navigator.of(context).maybePop(),
      onRefresh: state.busy ? null : refresh,
      onItem: (item) {
        switch (item.id) {
          case 'wheel':
            if (wheel?.state == 'cooldown' &&
                DateTime.tryParse(wheel!.nextSpinAt)?.isBefore(DateTime.now()) == true) {
              refresh();
            }
            details(_RewardWheelSheet(rewards: _rewards, onSpin: _spinBonusWheelInApp, onRefresh: refresh));
          case 'telegram': details(_RewardsTelegramCard(summary: summary,
              canClaim: _telegramBonusCanClaim,
              onTelegramBonus: _telegramBonusBusy ? null : () async {
                final claiming = _telegramBonusCanClaim;
                await _claimTelegramBonusInApp();
                if (!mounted || !context.mounted) return;
                if (_telegramBonusCanClaim) refresh();
                if (!claiming || _telegramBonusError != null) {
                  showPokrovSnack(context, _telegramBonusError ?? _telegramBonusStatus);
                }
              }, onOpenHandoff: _showSeedHandoff));
          case 'referral': details(_RewardsReferralCard(referralCode: summary?.referralCode ?? '',
              referralSummary: summary == null ? AppFirstReferralSummary.empty : _rewardsReferralSummary(summary),
              paidRequired: paidRequired, onOpenHandoff: _showSeedHandoff));
          case 'gift': details(_RewardOffer(
              icon: Icons.mail_outline_rounded, title: 'Подписка в подарок',
              text: 'Выбери срок и напиши пожелание. После оплаты отправь близкому ссылку на открытку.\n\n'
                  'У близкого будет своя подписка на пять устройств. Твои места сохранятся. Стаж за покупку получишь ты.',
              action: 'Оформить открытку', onOpen: () => _openCabinetWithHandoff('/gift/')));
          case 'family':
            if (canInvite || familyUntil.isNotEmpty) {
              unawaited(_openCabinetWithHandoff('/devices/'));
            } else {
              details(_RewardOffer(
                icon: Icons.people_outline_rounded, title: 'Семейный доступ',
                text: 'На тарифе с пятью устройствами можно бесплатно выделить свободное место близкому. '
                    'Он войдёт в свой аккаунт. Твой код для входа ему не нужен.',
                action: 'Открыть устройства', onOpen: () => _openCabinetWithHandoff('/devices/')));
            }
          case 'switch': details(_RewardOffer(
              icon: Icons.event_available_outlined, title: 'Перенести оставшиеся дни',
              text: 'Добавим до 30 оплаченных дней другого VPN при первой личной покупке тарифа от 250 ₽ до скидок.\n\n'
                  'Подай заявку до покупки или в течение 7 дней после неё. Нужен чек или снимок с названием сервиса и сроком подписки. Скрой платёжные данные и коды доступа.',
              action: 'Открыть заявку', onOpen: () => _openCabinetWithHandoff('/programs/#competitor_switch')));
          case 'history': details(_RewardsHistorySection(summary: summary));
          case 'promos': details(_RewardsPromoSlotsSection(promoSlots: summary!.promoSlots,
              onOpenHandoff: _showSeedHandoff, onPromoEvent: _reportPromoEvent));
        }
      },
    );
  }
}

class _RewardOffer extends StatelessWidget {
  const _RewardOffer({required this.icon, required this.title, required this.text,
    required this.action, required this.onOpen});

  final IconData icon;
  final String title;
  final String text;
  final String action;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    ui.IconSquare(icon: icon, size: 44),
    const SizedBox(height: 12),
    Text(title, style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
    const SizedBox(height: 10),
    Text(text, style: ui.pokrovTextStyle(context, ui.PokrovText.body)),
    const SizedBox(height: 20),
    ui.PrimaryButton(label: action, icon: Icons.open_in_new_rounded, onPressed: () {
      Navigator.of(context).pop();
      onOpen();
    }),
  ]);
}

class _RewardsTelegramCard extends StatelessWidget {
  const _RewardsTelegramCard({
    required this.summary,
    this.canClaim = false,
    required this.onTelegramBonus,
    required this.onOpenHandoff,
  });

  final AppFirstBonusSummary? summary;
  final VoidCallback? onTelegramBonus;
  final bool canClaim;
  final void Function(String label, String value) onOpenHandoff;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final claimed = (summary?.channelBonusClaimedAt ?? '').trim().isNotEmpty;
    final reportedBonusDays = summary?.channelBonusPremiumDays ?? 0;
    final bonusDays =
        claimed ? reportedBonusDays : _availableTelegramBonusDays(summary);
    final channel = (summary?.channelUsername ?? 'pokrov_vpn').trim();
    final handle = channel.isEmpty
        ? '@pokrov_vpn'
        : channel.startsWith('@')
            ? channel
            : '@$channel';
    final copy = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          claimed ? 'Telegram-бонус активен' : 'Telegram +${ruDays(bonusDays)}',
          style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: p.ink,
                fontWeight: FontWeight.w700,
              ),
        ),
        const SizedBox(height: 4),
        Text(
          claimed
              ? 'Бонус уже учтён в твоём доступе.'
              : 'Подпишись на канал и проверь бонус — оплата не нужна.',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: p.muted,
                height: 1.3,
              ),
        ),
        if (claimed && bonusDays > 0) ...[
          const SizedBox(height: 2),
          Text(
            '+${ruDays(bonusDays)} добавлены к доступу.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: p.muted,
                  height: 1.3,
                ),
          ),
        ],
      ],
    );
    final actions = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!claimed && onTelegramBonus != null) OutlinedButton.icon(
          key: const ValueKey('rewards-telegram-refresh-action'),
          onPressed: () {
            Navigator.of(context).maybePop();
            onTelegramBonus!();
          },
          icon: Icon(canClaim ? Icons.redeem : Icons.refresh_rounded),
          label: Text(canClaim ? 'Забрать ${ruDays(bonusDays)}' : 'Проверить'),
        ),
        FilledButton.tonalIcon(
          key: const ValueKey('rewards-telegram-open-channel'),
          onPressed: () {
            Navigator.of(context).maybePop();
            onOpenHandoff('community', handle);
          },
          icon: const Icon(Icons.open_in_new_rounded),
          label: const Text('Открыть канал'),
        ),
      ],
    );
    return Container(
      key: const ValueKey('rewards-telegram-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.accent.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: p.accent.withValues(alpha: 0.16)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(Icons.send_outlined, color: p.accent),
              ),
              const SizedBox(width: 12),
              Expanded(child: copy),
            ],
          ),
          const SizedBox(height: 12),
          actions,
        ],
      ),
    );
  }
}

class _RewardsHistorySection extends StatelessWidget {
  const _RewardsHistorySection({
    required this.summary,
  });

  final AppFirstBonusSummary? summary;

  IconData _historyIcon(AppFirstBonusHistoryItem item) {
    switch (item.kind) {
      case 'telegram_channel':
        return Icons.send_outlined;
      case 'wheel_spin':
        return Icons.casino_outlined;
      case 'loyalty':
        return Icons.emoji_events_outlined;
      case 'promo':
        return Icons.card_giftcard_outlined;
      case 'opening_bonus':
        return Icons.auto_awesome_outlined;
      default:
        return Icons.history_rounded;
    }
  }

  String _historyValue(AppFirstBonusHistoryItem item) {
    if (item.days != 0) return '${item.days > 0 ? '+' : ''}${ruDays(item.days)}';
    if (item.discountPct > 0) return 'Скидка ${item.discountPct}%';
    return item.codePreview;
  }

  @override
  Widget build(BuildContext context) {
    final items = summary?.historyItems ?? const <AppFirstBonusHistoryItem>[];
    final p = PokrovPalette.of(context);
    return Container(
      key: const ValueKey('rewards-history-section'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'История',
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  color: p.ink,
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 8),
          if (items.isEmpty)
            Text(
              'Пока пусто.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: p.muted,
                    height: 1.35,
                  ),
            )
          else
            for (final entry in items.indexed)
              ui.PokrovEntryRow(
                key: ValueKey('rewards-history-item-${entry.$1}'),
                hint: _rewardDate(entry.$2.occurredAt),
                divider: entry.$1 < items.length - 1,
                icon: _historyIcon(entry.$2),
                title: entry.$2.title,
                value: _historyValue(entry.$2),
              ),
        ],
      ),
    );
  }
}

class _RewardsPromoSlotsSection extends StatelessWidget {
  const _RewardsPromoSlotsSection({
    required this.promoSlots,
    required this.onOpenHandoff,
    required this.onPromoEvent,
  });

  final AppFirstPromoSlots promoSlots;
  final void Function(String label, String value) onOpenHandoff;
  final void Function(AppFirstPromoSlot slot, String eventName) onPromoEvent;

  @override
  Widget build(BuildContext context) {
    final slots = promoSlots.visibleForPlacement('rewards');
    final p = PokrovPalette.of(context);
    return Container(
      key: const ValueKey('rewards-promo-slots-section'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.local_offer_outlined,
                color: p.accent,
                size: 19,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Акции',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        color: p.ink,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              _StatusPill(
                label: promoSlots.remoteAvailable ? 'Обновлено' : 'Нет акций',
                icon: Icons.verified_outlined,
                tone: promoSlots.remoteAvailable
                    ? _SectionTone.accent
                    : _SectionTone.muted,
              ),
            ],
          ),
          const SizedBox(height: 10),
          ...slots.map(
            (slot) => Padding(
              key: ValueKey('rewards-promo-slot-${slot.slotId}'),
              padding: const EdgeInsets.only(top: 10),
              child: _HomeAdminPromoCard(
                slot: slot,
                keyPrefix: 'rewards-promo-slot-${slot.slotId}',
                onOpenHandoff: (label, value) {
                  Navigator.of(context).maybePop();
                  onOpenHandoff(label, value);
                },
                onPromoEvent: onPromoEvent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RewardsReferralCard extends StatefulWidget {
  const _RewardsReferralCard({
    required this.referralCode,
    required this.referralSummary,
    required this.paidRequired,
    required this.onOpenHandoff,
  });

  final String referralCode;
  final AppFirstReferralSummary referralSummary;
  final bool paidRequired;
  final void Function(String label, String value) onOpenHandoff;

  @override
  State<_RewardsReferralCard> createState() => _RewardsReferralCardState();
}

class _RewardsReferralCardState extends State<_RewardsReferralCard> {
  static const _copiedHold = Duration(milliseconds: 1600);

  bool _linkCopied = false;
  Timer? _linkCopiedTimer;

  @override
  void dispose() {
    _linkCopiedTimer?.cancel();
    super.dispose();
  }

  /// Confirms the copy inside the open sheet: the copy icon morphs into a
  /// check for a moment instead of a snack hidden under the sheet.
  void _flashCopied() {
    PokrovHaptics.tap();
    setState(() => _linkCopied = true);
    final timer = Timer(_copiedHold, () {
      if (!mounted) {
        return;
      }
      setState(() => _linkCopied = false);
    });
    _linkCopiedTimer?.cancel();
    _linkCopiedTimer = timer;
  }

  Widget _copyMorphIcon({required bool copied, required IconData idleIcon}) {
    final motion = _MotionScope.of(context);
    return AnimatedSwitcher(
      duration: motion.duration(PokrovMotionTokens.quick),
      switchInCurve: PokrovMotionTokens.spring,
      switchOutCurve: PokrovMotionTokens.ease,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(scale: animation, child: child),
      ),
      child: Icon(
        copied ? Icons.check_rounded : idleIcon,
        key: ValueKey(copied),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final rawCode = widget.referralSummary.code.trim().isNotEmpty
        ? widget.referralSummary.code.trim()
        : widget.referralCode.trim();
    final code = rawCode == 'POKROV' ? '' : rawCode;
    final referralShareLink = widget.referralSummary.shareLink.trim().isNotEmpty
        ? widget.referralSummary.shareLink
        : code.isEmpty
            ? ''
            : 'https://t.me/pokrov_vpnbot?start=ref_$code';
    final shareLink = _safeReferralShareHref(referralShareLink);
    final days = widget.referralSummary.bonusDays > 0
        ? widget.referralSummary.bonusDays
        : PlatformProductFacts.referralReferrerDays;
    return Container(
      key: const ValueKey('rewards-referral-card'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.group_add_outlined, color: p.accent),
              const SizedBox(width: 10),
              Expanded(child: Text('Пригласить друга',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(color: p.ink, fontWeight: FontWeight.w700))),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Пусть друг откроет ссылку и нажмёт «Старт» до первой покупки. '
            'За первую личную оплату он получит ${ruDays(PlatformProductFacts.referralFriendDays)}. '
            'Скидка 50 ₽ сохранится до первой покупки тарифа от 250 ₽. Если доступна скидка больше, применим её.\n\n'
            'Тебе добавим ${ruDays(days)} после проверки, не раньше чем через '
            '${PlatformProductFacts.referralHoldHours} часа после оплаты. '
            'При возврате платежа бонусы отменяются.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: p.ink, height: 1.45, fontWeight: FontWeight.w500),
          ),
          if (widget.paidRequired || shareLink == null) ...[
            const SizedBox(height: 12),
            Container(
              key: const ValueKey('rewards-referral-unavailable'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: p.surface.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: p.line),
              ),
              child: Row(
                children: [
                  Icon(
                    widget.paidRequired
                        ? Icons.lock_outline_rounded
                        : Icons.sync_rounded,
                    color: p.muted,
                    size: 19,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      widget.paidRequired
                          ? 'Чтобы пригласить друга из приложения, нужна действующая платная подписка.'
                          : 'Ссылка пока не загрузилась. Закрой это окно и обнови бонусы.',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: p.muted,
                            height: 1.3,
                          ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (!widget.paidRequired && shareLink != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('rewards-referral-share-action'),
                  onPressed: () => widget.onOpenHandoff('download', Uri.https('t.me', '/share/url', {
                    'url': shareLink.toString(),
                    'text': 'Приглашаю в POKROV VPN',
                  }).toString()),
                  icon: const Icon(Icons.ios_share_rounded),
                  label: const Text('Поделиться'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('rewards-referral-copy-action'),
                  onPressed: () async {
                    try {
                      await Clipboard.setData(ClipboardData(text: shareLink.toString()));
                      if (mounted) _flashCopied();
                    } on PlatformException {
                      if (context.mounted) showPokrovSnack(context, 'Не удалось скопировать ссылку. Нажми «Поделиться».');
                    }
                  },
                  icon: _copyMorphIcon(
                    copied: _linkCopied,
                    idleIcon: Icons.link_rounded,
                  ),
                  label: Text(_linkCopied ? 'Скопировано' : 'Скопировать ссылку'),
                ),
              ],
            ),
          ],
          if (widget.referralSummary.conversion.invited > 0 ||
              widget.referralSummary.history.isNotEmpty) ...[
            const SizedBox(height: 12),
            Divider(height: 1, color: p.line),
            const SizedBox(height: 12),
            Text(
              'Твои приглашения',
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: p.ink,
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _ReferralMetric(
                  label: 'Приглашено',
                  value: widget.referralSummary.conversion.invited,
                ),
                _ReferralMetric(
                  label: 'Оплатили',
                  value: widget.referralSummary.conversion.paid,
                ),
                _ReferralMetric(
                  label: 'Начислено',
                  value: widget.referralSummary.conversion.rewarded,
                ),
              ],
            ),
            if (widget.referralSummary.history.isNotEmpty) ...[
              const SizedBox(height: 14),
              Text(
                'Последние приглашения',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: p.ink,
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const SizedBox(height: 6),
              for (final item in widget.referralSummary.history.take(3))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(
                        _referralStatusIcon(item.status),
                        color: item.status == 'rewarded' ? p.success : p.muted,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _referralStatusLabel(item.status),
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: p.ink,
                                    fontWeight: FontWeight.w600,
                                  ),
                        ),
                      ),
                      Text(
                        _shortReferralDate(item.createdAt),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: p.muted,
                            ),
                      ),
                    ],
                  ),
                ),
            ],
            const SizedBox(height: 6),
            Text(
              widget.referralSummary.privacy.trim().isEmpty
                  ? 'Имена и аккаунты приглашённых не показываются.'
                  : widget.referralSummary.privacy,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: p.muted,
                    height: 1.3,
                  ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ReferralMetric extends StatelessWidget {
  const _ReferralMetric({required this.label, required this.value});

  final String label;
  final int value;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    return Container(
      constraints: const BoxConstraints(minWidth: 112),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: p.surface.withValues(alpha: 0.68),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$value',
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  color: p.ink,
                  fontWeight: FontWeight.w800,
                ),
          ),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: p.muted,
                ),
          ),
        ],
      ),
    );
  }
}

String _referralStatusLabel(String value) => switch (value) {
      'activated' => 'Активировал доступ',
      'hold' => 'Оплата на проверке',
      'paid' => 'Оплата подтверждена',
      'rewarded' => 'Бонус начислен',
      'review' => 'Требует проверки',
      'rejected' => 'Бонус не одобрен',
      'reversed' => 'Платёж возвращён',
      _ => 'Перешёл по приглашению',
    };

IconData _referralStatusIcon(String value) => switch (value) {
      'rewarded' => Icons.check_circle_rounded,
      'paid' || 'hold' => Icons.payments_outlined,
      'activated' => Icons.person_add_alt_1_rounded,
      'review' => Icons.schedule_rounded,
      'rejected' || 'reversed' => Icons.info_outline_rounded,
      _ => Icons.link_rounded,
    };

String _shortReferralDate(String value) {
  final parsed = DateTime.tryParse(value)?.toLocal();
  if (parsed == null) {
    return '';
  }
  final day = parsed.day.toString().padLeft(2, '0');
  final month = parsed.month.toString().padLeft(2, '0');
  return '$day.$month';
}

AppFirstReferralSummary _rewardsReferralSummary(AppFirstBonusSummary summary) {
  final remote = summary.referralSummary;
  if (remote.code.trim().isNotEmpty ||
      remote.link.trim().isNotEmpty ||
      remote.count > 0 ||
      remote.bonusDays > 0) {
    return remote;
  }
  return AppFirstReferralSummary(
    count: summary.referralCount,
    code: summary.referralCode,
    link: '',
    bonusDays: summary.referralBonusDays,
    tierKey: summary.tierKey,
    tierPercent: summary.tierPercent,
    paidReferrals: summary.paidReferrals,
    nextTierKey: summary.nextTierKey,
    nextTierAt: summary.nextTierAt,
  );
}

Uri? _safeReferralShareHref(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null || !uri.hasScheme) {
    return null;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'tg') {
    return uri;
  }
  if (scheme != 'https') {
    return null;
  }
  if (uri.host.toLowerCase() != 't.me') {
    return null;
  }
  return uri;
}
