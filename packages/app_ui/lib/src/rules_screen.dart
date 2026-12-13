import 'package:flutter/material.dart';

import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// «Что идёт через POKROV»: one list of modes with checkmarks, entry rows and a
/// one-line warning instead of error cards. The apply bar slides in only
/// when the selection differs from what is applied.
class RulesScreen extends StatelessWidget {
  const RulesScreen({
    super.key,
    required this.data,
    required this.onSelect,
    this.onApply,
    this.pendingChanges,
    this.onApps,
    this.onPresets,
    this.onExpert,
    this.onWarning,
    this.onServices,
    this.expertContent,
    this.focusedSetting = false,
    this.onBack,
  });

  final RulesViewData data;
  final ValueChanged<String> onSelect;
  final VoidCallback? onApply;
  final Widget? pendingChanges;
  final VoidCallback? onApps;
  final VoidCallback? onPresets;
  final VoidCallback? onExpert;
  final VoidCallback? onWarning;
  final VoidCallback? onServices;
  final Widget? expertContent;
  final bool focusedSetting;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final selected = data.modes.firstWhere((m) => m.id == data.selectedId, orElse: () => data.modes.first);
    final modes = <Widget>[
      ScreenHeader(title: 'Что идёт через POKROV', onBack: onBack),
      SizedBox(height: 4),
      PokrovCard(
        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        child: Column(
          children: [
            for (final (i, m) in data.modes.indexed)
              Semantics(
                selected: m.id == data.selectedId,
                button: true,
                child: InkWell(
                  onTap: () => onSelect(m.id),
                  child: Container(
                    constraints: BoxConstraints(minHeight: 54),
                    padding: EdgeInsets.symmetric(vertical: 6),
                    decoration: BoxDecoration(
                      border: i < data.modes.length - 1
                          ? Border(bottom: BorderSide(color: pokrovColor(context, PokrovColors.line)))
                          : null,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(m.title, style: pokrovTextStyle(context, PokrovText.rowTitle)),
                              if (m.recommended)
                                Text('советуем',
                                    style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: pokrovColor(context, PokrovColors.accent))),
                            ],
                          ),
                        ),
                        SelectionCheck(visible: m.id == data.selectedId),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      Padding(
        padding: EdgeInsets.fromLTRB(8, 8, 8, 6),
        child: AnimatedSwitcher(
          duration: PokrovMotion.quick,
          child: Text(selected.description,
              key: ValueKey(selected.id), style: pokrovTextStyle(context, PokrovText.caption)),
        ),
      ),
      SizedBox(height: 8),
      PokrovCard(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          children: [
            if (onApps != null) PokrovRow(title: 'Приложения', value: data.appsSummary, onTap: onApps),
            if (onPresets != null)
              PokrovRow(title: 'Готовые наборы', value: data.presetsSummary, onTap: onPresets),
            if (onServices != null) PokrovRow(title: 'Выбрать сервисы и режим', onTap: onServices),
            if (onExpert != null)
              PokrovRow(title: 'Для опытных', value: data.expertSummary, onTap: onExpert, divider: false),
          ],
        ),
      ),
      if (data.warning != null)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: onWarning,
            icon: Container(
                width: 7,
                height: 7,
                decoration:
                    BoxDecoration(color: pokrovColor(context, PokrovColors.warnDot), shape: BoxShape.circle)),
            label: Text.rich(
              TextSpan(
                text: '${data.warning} · ',
                style: TextStyle(
                    fontSize: 13,
                    color: pokrovColor(context, PokrovColors.warnStrong),
                    fontWeight: FontWeight.w400),
                children: [
                  TextSpan(
                      text: 'Обновить',
                      style:
                          TextStyle(color: pokrovColor(context, PokrovColors.accent), fontWeight: FontWeight.w700))
                ],
              ),
            ),
          ),
        ),
    ];
    return SafeArea(
      bottom: false,
      child: LayoutBuilder(builder: (context, size) {
        final split = size.maxWidth >= (MediaQuery.textScalerOf(context).scale(16) > 24 ? 1000 : 830);
        final changes = pendingChanges ??
            (onApply != null && data.hasPendingChange
                ? PrimaryButton(label: 'Сохранить настройки', icon: Icons.check_rounded, onPressed: onApply)
                : null);
        // A second scroll region hides the decision buttons at large text
        // sizes. Keep the whole review in the normal reading order there.
        final inline = MediaQuery.textScalerOf(context).scale(16) > 24 || size.maxHeight < 420;
        final controls = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ListView(
                key: const PageStorageKey('routing-controls'),
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                children: [
                  if (focusedSetting && !split)
                    ScreenHeader(title: 'Настройки', onBack: onBack)
                  else
                    ...modes,
                  if (inline && changes != null) changes,
                  if (!split && expertContent != null) expertContent!,
                ],
              ),
            ),
            if (!inline && changes != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: size.maxHeight * (split ? .47 : .38)),
                  child: SingleChildScrollView(primary: false, child: changes),
                ),
              ),
          ],
        );
        if (!split) return controls;
        return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(flex: 5, child: controls),
          Expanded(
              flex: 6,
              child: ListView(
                primary: false,
                key: const PageStorageKey('routing-advanced'),
                padding: const EdgeInsets.fromLTRB(6, 24, 24, 30),
                children: [
                  Text('Параметры подключения', style: pokrovTextStyle(context, PokrovText.rowTitle)),
                  const SizedBox(height: 14),
                  if (expertContent != null) expertContent!,
                ],
              )),
        ]);
      }),
    );
  }
}
