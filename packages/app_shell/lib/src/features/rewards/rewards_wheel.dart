part of pokrov_app_shell;

String _rewardDate(String raw) {
  final date = DateTime.tryParse(raw)?.toLocal();
  if (date == null) return '';
  String two(int value) => value.toString().padLeft(2, '0');
  return '${_formatClientDate(raw)} в ${two(date.hour)}:${two(date.minute)}';
}

String _wheelStatus(ClientBonusWheel wheel) {
  if (wheel.state == 'ineligible') return 'Нужна действующая платная подписка';
  if (wheel.state == 'cooldown') {
    final date = _rewardDate(wheel.nextSpinAt);
    return date.isEmpty ? 'Попытка использована' : 'Следующая попытка $date';
  }
  if (!wheel.canSpin) return 'Сейчас недоступна';
  if (wheel.cooldownHours <= 0) return 'Призы и шансы';
  return 'Одна попытка раз в ${ruDays(wheel.cooldownHours ~/ 24)}';
}

String _wheelPrize(String kind, int value) => kind == 'discount' ? 'Скидка $value%' : '+${ruDays(value)}';

String _wheelOutcome(AppFirstBonusRewardResult reward) {
  if (reward.rewardKind == 'discount') {
    return 'Скидка ${reward.discountPct}% на одно продление';
  }
  final expiry = _rewardDate(reward.expiryAt);
  return 'Добавили ${ruDays(reward.rewardDays)}.${expiry.isEmpty ? '' : ' Доступ до $expiry.'}';
}

class _RewardWheelSheet extends StatefulWidget {
  const _RewardWheelSheet({required this.rewards, required this.onSpin, required this.onRefresh});

  final ValueNotifier<_RewardsState> rewards;
  final Future<void> Function() onSpin;
  final VoidCallback onRefresh;

  @override
  State<_RewardWheelSheet> createState() => _RewardWheelSheetState();
}

class _RewardWheelSheetState extends State<_RewardWheelSheet> with SingleTickerProviderStateMixin {
  late final AnimationController _turns;
  ClientBonusWheel? _played;

  @override
  void initState() {
    super.initState();
    _turns = AnimationController.unbounded(vsync: this);
  }

  @override
  void dispose() {
    _turns.dispose();
    super.dispose();
  }

  Future<void> _spin() async {
    final state = widget.rewards.value;
    if (!state.canSpin) return;
    final wheel = _played = state.wheel!;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (!reduceMotion) _turns.repeat(min: 0, max: 1, period: const Duration(milliseconds: 760));
    await widget.onSpin();
    if (!mounted) return;
    _turns.stop();
    final reward = widget.rewards.value.reward;
    if (reward == null) {
      setState(() => _played = null);
      return;
    }
    // Keep the original sectors. A won discount changes the next draw's odds.
    double start = 0;
    for (final prize in wheel.prizes) {
      if (prize.key == reward.rewardKey) {
        final target = _turns.value.ceil() + 1 - (start + prize.chancePct / 2) / 100;
        _turns.animateTo(target,
            duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 900), curve: Curves.easeOutCubic);
        break;
      }
      start += prize.chancePct;
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: widget.rewards,
        builder: (context, state, _) {
          final wheel = state.wheel;
          final p = PokrovPalette.of(context);
          final text = ui.pokrovTextStyle(context, ui.PokrovText.body);
          if (wheel == null) return Text('Рулетка сейчас недоступна.', style: text);
          final reward = state.reward;
          final prizes = (_played ?? wheel).prizes;
          final last = switch (wheel) {
            ClientBonusWheel(lastDiscountPct: final pct) when pct > 0 => 'Скидка $pct%',
            ClientBonusWheel(lastRewardDays: final days) when days > 0 => '+${ruDays(days)}',
            _ => '',
          };
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Expanded(child: Text('Рулетка', style: ui.pokrovTextStyle(context, ui.PokrovText.heading))),
              IconButton(
                  onPressed: () => Navigator.pop(context), tooltip: 'Закрыть', icon: const Icon(Icons.close_rounded)),
            ]),
            Text(_wheelStatus(wheel), style: text),
            if (wheel.cooldownHours > 0 && !wheel.canSpin)
              Text('Одна попытка раз в ${ruDays(wheel.cooldownHours ~/ 24)}', style: text),
            if (reward != null) ...[
              const SizedBox(height: 12),
              Semantics(
                  liveRegion: true,
                  child:
                      Text(_wheelOutcome(reward), style: text.copyWith(color: p.accent, fontWeight: FontWeight.w700))),
              if (state.renewal case final renewal?) Text(renewal, style: text),
            ] else if (last.isNotEmpty)
              Text('Прошлый приз · $last', style: text),
            if (prizes.isNotEmpty && (wheel.canSpin || _played != null)) ...[
              Center(
                  child: SizedBox.square(
                      dimension: 164,
                      child: Stack(alignment: Alignment.center, children: [
                        RotationTransition(
                            turns: _turns,
                            child: CustomPaint(
                              size: const Size.square(124),
                              painter: _PrizeRing([for (final prize in prizes) prize.chancePct]),
                            )),
                        Positioned(top: -2, child: Icon(Icons.arrow_drop_down_rounded, size: 38, color: p.ink)),
                        Icon(reward != null ? Icons.redeem : Icons.auto_awesome_rounded, size: 32, color: p.accent),
                      ]))),
              Text('Призы и шансы', style: text.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 5),
              for (final (index, prize) in prizes.indexed)
                Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(children: [
                      Icon(Icons.circle, size: 12, color: _PrizeRing.color(index)),
                      const SizedBox(width: 8),
                      Expanded(
                          child: Text(_wheelPrize(prize.kind, prize.value),
                              style: text.copyWith(
                                  fontWeight: reward?.rewardKey == prize.key ? FontWeight.w800 : FontWeight.w500))),
                      Text('${prize.chancePct.toString().replaceFirst(RegExp(r'\.0$'), '').replaceFirst('.', ',')}%',
                          style: text),
                    ])),
            ],
            if (state.error case final error?) ...[
              const SizedBox(height: 10),
              Text(error, style: text),
            ],
            const SizedBox(height: 18),
            if (state.error != null || wheel.state == 'unavailable')
              ui.PrimaryButton(
                  label: 'Обновить бонусы',
                  onPressed: state.busy
                      ? null
                      : () {
                          setState(() => _played = null);
                          widget.onRefresh();
                        })
            else if (state.canSpin || state.busy)
              ui.PrimaryButton(
                  label: state.busy ? 'Проверяем…' : 'Крутить рулетку', onPressed: state.canSpin ? _spin : null)
            else
              ui.PrimaryButton(label: 'Понятно', onPressed: () => Navigator.pop(context)),
          ]);
        },
      );
}

class _PrizeRing extends CustomPainter {
  const _PrizeRing(this.chances);
  final List<num> chances;

  static Color color(int index) => const [
        Color(0xff149476),
        Color(0xffdda13d),
        Color(0xff438cce),
        Color(0xffe87d59),
        Color(0xff73c99f),
        Color(0xff9676c9),
        Color(0xff247069),
        Color(0xffe2c36e),
      ][index % 8];

  @override
  void paint(Canvas canvas, Size size) {
    final brush = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 28;
    final ring = (Offset.zero & size).deflate(14);
    var angle = -math.pi / 2;
    for (final (index, chance) in chances.indexed) {
      final sweep = chance * 2 * math.pi / 100;
      final gap = math.min(.03, sweep / 5);
      canvas.drawArc(ring, angle + gap / 2, sweep - gap, false, brush..color = color(index));
      angle += sweep;
    }
  }

  @override
  bool shouldRepaint(_PrizeRing oldDelegate) => !listEquals(chances, oldDelegate.chances);
}
