import 'package:flutter/material.dart';

import 'brand.dart';
import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

class BonusesScreen extends StatelessWidget {
  const BonusesScreen({super.key, required this.data, required this.onBack, this.onItem, this.onRefresh, this.loyalty});

  final BonusesViewData data;
  final VoidCallback onBack;
  final ValueChanged<BonusItem>? onItem;
  final VoidCallback? onRefresh;
  final Widget? loyalty;

  @override
  Widget build(BuildContext context) {
    final earned = data.achievements.where((a) => a.earned).length;
    final actions = PokrovCard(child: Column(children: [
      for (final (index, item) in data.items.indexed)
        PokrovEntryRow(
          icon: switch (item.state) {
            BonusState.done => Icons.check_circle_outline_rounded,
            BonusState.locked => Icons.lock_outline_rounded,
            BonusState.available => switch (item.id) {
              'telegram' => Icons.send_outlined,
              'referral' => Icons.group_add_outlined,
              'wheel' => Icons.casino_outlined,
              'family' => Icons.people_outline_rounded,
              'gift' => Icons.mail_outline_rounded,
              'switch' => Icons.event_available_outlined,
              'history' => Icons.history_rounded,
              _ => Icons.card_giftcard_rounded,
            },
          },
          title: item.title,
          hint: item.subtitle,
          divider: index < data.items.length - 1,
          onTap: onItem == null || !item.actionable ? null : () => onItem!(item),
        ),
    ]));
    final milestones = <Widget>[
      Row(children: [
        Expanded(child: Text('Достижения', style: pokrovTextStyle(context, PokrovText.heading),
            textScaler: pokrovTitleScaler(context))),
        const SizedBox(width: 8),
        Text('$earned из ${data.achievements.length}', style: pokrovTextStyle(context, PokrovText.value)),
      ]),
      const SizedBox(height: 12),
      PokrovCard(child: Column(children: [
        for (final (index, item) in data.achievements.indexed)
          Semantics(
            label: '${item.earned ? 'Получено' : 'Пока закрыто'}. ${item.label}. ${item.description}',
            excludeSemantics: true,
            child: PokrovEntryRow(
              icon: item.earned ? Icons.emoji_events_outlined : Icons.lock_outline_rounded,
              title: item.label,
              hint: item.description,
              divider: index < data.achievements.length - 1,
            ),
          ),
      ])),
    ];
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120),
          child: PokrovPageColumns(
            leadingFlex: 6,
            leading: [
              Row(children: [
                Expanded(child: ScreenHeader(title: 'Бонусы', onBack: onBack)),
                IconButton(tooltip: 'Обновить бонусы', onPressed: onRefresh, icon: const Icon(Icons.refresh_rounded)),
              ]),
              const SizedBox(height: 12),
              PokrovBanner(child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (data.total.isNotEmpty)
                    Text(data.total, textScaler: pokrovTitleScaler(context), style: const TextStyle(
                      fontFamily: pokrovDisplayFontFamily, fontSize: 32, fontWeight: FontWeight.w800, color: Colors.white,
                    )),
                  Text(data.totalCaption, style: const TextStyle(fontFamily: pokrovFontFamily,
                      fontSize: 18, fontWeight: FontWeight.w800, color: Colors.white)),
                  const SizedBox(height: 4),
                  Text(data.breakdown, style: const TextStyle(fontFamily: pokrovFontFamily,
                      fontSize: 14, fontWeight: FontWeight.w500, height: 1.4, color: Colors.white)),
                  if (loyalty != null) ...[const SizedBox(height: 12), loyalty!],
                ]),
              )),
              if (data.notice != null) Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Semantics(liveRegion: true, child: Text(data.notice!, style: pokrovTextStyle(context, PokrovText.body))),
              ),
              const SizedBox(height: 12),
            ],
            trailing: [actions, if (data.achievements.isNotEmpty) ...[const SizedBox(height: 20), ...milestones]],
            wideLeading: [if (data.achievements.isNotEmpty) actions],
            wideTrailing: data.achievements.isEmpty ? [actions] : milestones,
          ),
        ),
      ),
    );
  }
}
