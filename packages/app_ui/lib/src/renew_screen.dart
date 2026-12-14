import 'package:flutter/material.dart';

import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// The caller supplies plans in the customer's order of preference.
class RenewScreen extends StatefulWidget {
  const RenewScreen({
    super.key,
    required this.data,
    required this.onSelect,
    required this.onPay,
    required this.onBack,
    this.onIntroOffer,
    this.onActivationCode,
    this.onAnnualVisible,
    this.onAsk,
    this.details,
    this.error = '',
    this.payLabel = 'Перейти к оплате',
    this.busy = false,
  });

  final RenewViewData data;
  final ValueChanged<String> onSelect;
  final VoidCallback? onPay;
  final VoidCallback onBack;
  final VoidCallback? onIntroOffer, onActivationCode, onAnnualVisible, onAsk;
  final Widget? details;
  final String error, payLabel;
  final bool busy;

  @override
  State<RenewScreen> createState() => _RenewScreenState();
}

class _RenewScreenState extends State<RenewScreen> {
  final _annual = GlobalKey();
  final _viewport = GlobalKey();
  bool expanded = false;

  void _reportOffer() {
    if (widget.onAnnualVisible == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.of(context)?.isCurrent == false) return;
      final card = _annual.currentContext?.findRenderObject() as RenderBox?;
      final window = _viewport.currentContext?.findRenderObject() as RenderBox?;
      if (card == null || window == null || !card.hasSize || !window.hasSize) return;
      final center = card.localToGlobal(card.size.center(Offset.zero), ancestor: window);
      if ((Offset.zero & window.size).contains(center)) widget.onAnnualVisible?.call();
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final plan = data.selected;
    final all = expanded || data.plans.indexWhere((p) => p.id == data.selectedId) >= 3;
    final busy = widget.busy;
    _reportOffer();
    return Scaffold(
      body: SafeArea(
        child: Center(
            child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                    child: NotificationListener<ScrollNotification>(
                  onNotification: (event) {
                    _reportOffer();
                    return false;
                  },
                  child: SingleChildScrollView(
                    key: _viewport,
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      BackCircle(onPressed: widget.onBack),
                      const SizedBox(height: 12),
                      Text(data.plans.any((p) => p.id == 'start_99') ? 'Выбери подписку' : 'Продлить доступ',
                          style: pokrovTextStyle(context, PokrovText.title),
                          textScaler: pokrovTitleScaler(context)),
                      const SizedBox(height: 6),
                      Text(data.current, style: pokrovTextStyle(context, PokrovText.body)),
                      const SizedBox(height: 16),
                      for (final option in all ? data.plans : data.plans.take(3))
                        _PlanCard(
                          key: option.id == '12_months' && widget.onAnnualVisible != null
                              ? _annual
                              : ValueKey(option.id),
                          option: option,
                          selected: option.id == data.selectedId,
                          onTap: busy ? null : () => widget.onSelect(option.id),
                        ),
                      if (!all && data.plans.length > 3)
                        Center(
                            child: TextButton.icon(
                          onPressed: busy ? null : () => setState(() => expanded = true),
                          label: const Text('Все сроки'),
                          icon: const Icon(Icons.expand_more_rounded),
                        )),
                      if (widget.onIntroOffer != null && data.introOffer.isNotEmpty)
                        LinkButton(label: data.introOffer, onPressed: widget.onIntroOffer),
                      if (widget.details != null) widget.details!,
                      if (widget.onActivationCode != null)
                        LinkButton(label: 'Есть код активации? Ввести', onPressed: widget.onActivationCode),
                    ]),
                  ),
                )),
                if (widget.error.isNotEmpty)
                  Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child:
                          Text(widget.error, style: TextStyle(color: Theme.of(context).colorScheme.error))),
                const SizedBox(height: 8),
                PrimaryButton(
                  label: busy
                      ? 'Проверяем условия…'
                      : plan == null
                          ? 'Выбери тариф'
                          : '${widget.payLabel} · ${plan.price}',
                  onPressed: busy || plan == null ? null : widget.onPay,
                ),
                if (widget.onAsk != null)
                  LinkButton(
                      label: 'Попросить оплатить', onPressed: busy || plan == null ? null : widget.onAsk),
              ],
            ),
          ),
        )),
      ),
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({super.key, required this.option, required this.selected, required this.onTap});

  final PlanOption option;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final accent = pokrovColor(context, PokrovColors.accent);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Semantics(
        selected: selected,
        button: true,
        inMutuallyExclusiveGroup: true,
        child: Material(
          color: pokrovColor(context, selected ? PokrovColors.accentWash : PokrovColors.surface),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                  color: selected ? accent : pokrovColor(context, PokrovColors.line),
                  width: selected ? 2 : 1)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Icon(selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                        color: selected ? accent : pokrovColor(context, PokrovColors.faint), size: 23),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8,
                            runSpacing: 4,
                            children: [
                          Text(option.title, style: pokrovTextStyle(context, PokrovText.rowStrong)),
                          Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                            if (option.originalPrice.isNotEmpty)
                              Text(option.originalPrice,
                                  style: pokrovTextStyle(context, PokrovText.body)
                                      .copyWith(decoration: TextDecoration.lineThrough)),
                            Text(option.price,
                                textScaler: pokrovTitleScaler(context),
                                style: pokrovTextStyle(context, PokrovText.heading).copyWith(fontSize: 18)),
                          ]),
                        ])),
                  ]),
                  const SizedBox(height: 6),
                  if (option.short.isNotEmpty)
                    Text(option.short, style: pokrovTextStyle(context, PokrovText.body)),
                  Wrap(spacing: 12, runSpacing: 4, children: [
                    if (option.perMonth.isNotEmpty)
                      Text(option.perMonth,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: accent)),
                    if (option.saving.isNotEmpty)
                      Text(option.saving,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: accent)),
                  ]),
                  if (option.comparison.isNotEmpty)
                    Text(option.comparison, style: pokrovTextStyle(context, PokrovText.caption)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
