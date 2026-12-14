part of pokrov_app_shell;

class _LoyaltyProgress extends StatelessWidget {
  const _LoyaltyProgress({required this.loyalty, required this.onTap});

  final ClientLoyalty loyalty;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: const Color(0x63003027),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(children: [
              Row(children: [
                for (final (index, level) in loyalty.levels.indexed) ...[
                  if (index != 0) const SizedBox(width: 4),
                  Expanded(
                      child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: ColoredBox(
                      color: level.awarded ? const Color(0xffa9f6d5) : Colors.white24,
                      child: const SizedBox(height: 5),
                    ),
                  )),
                ],
              ]),
              const SizedBox(height: 9),
              Row(children: [
                const Expanded(
                    child: Text('Награды за стаж', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700))),
                Text('${loyalty.levels.where((level) => level.awarded).length} из ${loyalty.levels.length}',
                    style: const TextStyle(color: Colors.white)),
                const Icon(Icons.chevron_right_rounded, color: Colors.white, size: 20),
              ]),
            ]),
          ),
        ),
      );
}

class _LoyaltyDetails extends StatelessWidget {
  const _LoyaltyDetails({required this.loyalty});

  final ClientLoyalty loyalty;

  @override
  Widget build(BuildContext context) {
    final text = ui.pokrovTextStyle(context, ui.PokrovText.body);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('Награды за стаж', style: ui.pokrovTextStyle(context, ui.PokrovText.heading)),
      const SizedBox(height: 8),
      Text('Оплачено ${_ruMonths(loyalty.paidMonths)}. ${_loyaltyCaption(loyalty)}', style: text),
      const SizedBox(height: 14),
      ui.PokrovCard(
          child: Column(children: [
        for (final (index, level) in loyalty.levels.indexed)
          ui.PokrovEntryRow(
            icon: level.awarded ? Icons.check_circle_outline_rounded : Icons.card_giftcard_rounded,
            title: '${_ruMonths(level.months)} · +${ruDays(level.days)}',
            hint: level.awarded
                ? 'Получено'
                : level.creditedDays > 0
                    ? 'Уже начислено ${ruDays(level.creditedDays)}'
                    : level.months <= loyalty.paidMonths
                        ? 'Начислим при следующей оплате'
                        : 'Осталось оплатить ${_ruMonths(level.months - loyalty.paidMonths)}',
            divider: index < loyalty.levels.length - 1,
          ),
      ])),
      const SizedBox(height: 14),
      Text(
          'В стаж входят личные покупки и подписки, которые ты даришь. '
          'Бесплатные дни и полученные подарки стаж не увеличивают. '
          'Каждую награду начисляем автоматически один раз.',
          style: text),
    ]);
  }
}
