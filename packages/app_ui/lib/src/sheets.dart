import 'package:flutter/material.dart';

import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// Opens a frame bottom sheet (drag handle, rounded top, scrollable).
Future<T?> showPokrovSheet<T>(BuildContext context, WidgetBuilder builder) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: builder,
  );
}

enum FirstRouteChoice { wholePhone, someApps }

/// Asked once before the first connection.
class FirstConnectSheet extends StatelessWidget {
  const FirstConnectSheet({super.key, required this.choice, required this.onChanged, required this.onContinue, this.canSelectApps = true, this.wholeDeviceLabel = 'Весь телефон'});

  final FirstRouteChoice choice;
  final ValueChanged<FirstRouteChoice> onChanged;
  final VoidCallback onContinue;
  final bool canSelectApps;
  final String wholeDeviceLabel;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Что пускать через POKROV?', style: pokrovTextStyle(context, PokrovText.heading), textScaler: pokrovTitleScaler(context)),
            SizedBox(height: 6),
            Text('Выбери один раз. Поменять можно в Настройках.', style: pokrovTextStyle(context, PokrovText.body)),
            SizedBox(height: 16),
            _ChoiceCard(
              selected: choice == FirstRouteChoice.wholePhone,
              icon: Icons.smartphone_rounded,
              iconFilled: true,
              title: wholeDeviceLabel,
              badge: 'советуем',
              text: 'Российские сайты и банки — как обычно',
              onTap: () => onChanged(FirstRouteChoice.wholePhone),
            ),
            SizedBox(height: 10),
            if (canSelectApps) _ChoiceCard(
              selected: choice == FirstRouteChoice.someApps,
              icon: Icons.apps_rounded,
              title: 'Только некоторые приложения',
              text: 'Выберешь сам, какие',
              onTap: () => onChanged(FirstRouteChoice.someApps),
            ),
            SizedBox(height: 16),
            PrimaryButton(label: 'Продолжить и подключить', onPressed: onContinue),
          ],
        ),
      ),
    );
  }
}

class _ChoiceCard extends StatelessWidget {
  const _ChoiceCard({required this.selected, required this.icon, required this.title, required this.text, required this.onTap, this.badge, this.iconFilled = false});

  final bool selected;
  final IconData icon;
  final String title;
  final String text;
  final String? badge;
  final bool iconFilled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      button: true,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: PokrovMotion.quick,
          padding: EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: selected ? pokrovColor(context, PokrovColors.accentWash) : pokrovColor(context, PokrovColors.surface),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: selected ? pokrovColor(context, PokrovColors.accent) : Color(0x14111814), width: 2),
          ),
          child: Row(
            children: [
              IconSquare(
                icon: icon,
                background: iconFilled ? pokrovColor(context, PokrovColors.accent) : pokrovColor(context, PokrovColors.chip),
                color: iconFilled ? pokrovOnAccent(context) : pokrovColor(context, PokrovColors.ink),
              ),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        text: title,
                        style: pokrovTextStyle(context, PokrovText.rowStrong),
                        children: [
                          if (badge != null)
                            TextSpan(text: ' · $badge', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: pokrovColor(context, PokrovColors.accent))),
                        ],
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(text, style: pokrovTextStyle(context, PokrovText.caption)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// «Состояние защиты» in plain words. Technical evidence lives behind
/// [onDetails] (the diagnostics screen).
class StatusSheet extends StatelessWidget {
  const StatusSheet({super.key, required this.data, required this.onPrimary, required this.onDetails,
    this.onDisconnect, this.onChooseCountry, this.countryActionLabel, this.connectionPath, this.actionLabel});

  final StatusViewData data;
  final String? actionLabel;
  final VoidCallback? onPrimary;
  final VoidCallback onDetails;
  final VoidCallback? onDisconnect;
  final VoidCallback? onChooseCountry;
  final String? countryActionLabel;
  final Widget? connectionPath;

  @override
  Widget build(BuildContext context) {
    final on = data.phase == ConnectionPhase.on;
    final warning = data.phase == ConnectionPhase.error;
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 22;
    final icon = TweenAnimationBuilder<double>(
      tween: Tween(begin: .85, end: 1),
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : PokrovMotion.quick,
      curve: Curves.easeOut,
      builder: (context, scale, child) => Transform.scale(scale: scale, child: child),
      child: CircleAvatar(
        radius: largeText ? 22 : 28,
        backgroundColor: pokrovColor(context, warning ? PokrovColors.warnBg : on ? PokrovColors.accent : PokrovColors.chip),
        child: Icon(
          warning ? Icons.error_outline_rounded : on ? Icons.check_rounded : Icons.power_settings_new_rounded,
          size: largeText ? 26 : 32,
          color: warning ? pokrovColor(context, PokrovColors.warnIcon)
              : on ? pokrovOnAccent(context) : pokrovColor(context, PokrovColors.soft),
        ),
      ),
    );
    final checks = PokrovCard(
      color: pokrovColor(context, PokrovColors.canvas),
      borderColor: Colors.transparent,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      child: Column(children: [
        for (final (index, row) in data.rows.indexed) ...[
          if (index > 0) Divider(height: 1, color: pokrovColor(context, PokrovColors.line)),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Row(children: [
              CircleAvatar(
                radius: 15,
                backgroundColor: pokrovColor(context, row.ok ? PokrovColors.accentSoft : PokrovColors.chip),
                child: Icon(row.ok ? Icons.check_rounded : Icons.remove_rounded, size: 18,
                  color: pokrovColor(context, row.ok ? PokrovColors.accentDeep : PokrovColors.soft)),
              ),
              const SizedBox(width: 12),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(row.title, style: pokrovTextStyle(context, PokrovText.rowTitle)),
                Text(row.detail, style: pokrovTextStyle(context, PokrovText.body)
                    .copyWith(fontSize: 14, fontWeight: FontWeight.w500)),
              ])),
            ]),
          ),
        ],
      ]),
    );
    final actions = Column(children: [
      on
          ? SecondaryButton(label: actionLabel ?? 'Проверить снова', onPressed: onPrimary, filled: true)
          : PrimaryButton(label: actionLabel ?? 'Проверить и восстановить', onPressed: onPrimary, height: 54),
      if (onChooseCountry != null) LinkButton(label: countryActionLabel ?? 'Выбрать страну', onPressed: onChooseCountry),
      if (onDisconnect != null) LinkButton(label: 'Отключить защиту сети', onPressed: onDisconnect),
    ]);
    final path = connectionPath;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 2, 20, 12),
        child: LayoutBuilder(builder: (context, bounds) {
          final wide = bounds.maxWidth >= 720 && path != null;
          return Column(mainAxisSize: MainAxisSize.min, children: [
            Semantics(header: true, liveRegion: true, child: Row(children: [
              icon,
              const SizedBox(width: 14),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(data.title, style: pokrovTextStyle(context, PokrovText.heading),
                    textScaler: pokrovTitleScaler(context)),
                const SizedBox(height: 5),
                Text(data.subtitle, style: pokrovTextStyle(context, PokrovText.body)),
              ])),
            ])),
            const SizedBox(height: 18),
            if (wide)
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: Column(children: [checks, const SizedBox(height: 16), actions])),
                const SizedBox(width: 18),
                Expanded(child: path),
              ])
            else ...[
              checks,
              const SizedBox(height: 16),
              actions,
              if (path != null) ...[const SizedBox(height: 6), path],
            ],
            const SizedBox(height: 4),
            LinkButton(label: 'Подробности для поддержки', onPressed: onDetails),
          ]);
        }),
      ),
    );
  }
}
