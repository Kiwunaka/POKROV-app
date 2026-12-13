import 'package:flutter/material.dart';

import 'models.dart';
import 'tokens.dart';

const pokrovTabs = <(PokrovTab, String, IconData, IconData)>[
  (PokrovTab.protection, 'Защита', Icons.shield_outlined, Icons.shield_rounded),
  (PokrovTab.access, 'Доступ', Icons.vpn_key_outlined, Icons.vpn_key_rounded),
  (PokrovTab.help, 'Помощь', Icons.help_outline_rounded, Icons.help_rounded),
  (PokrovTab.settings, 'Настройки', Icons.settings_outlined, Icons.settings_rounded),
];

/// The opaque edge keeps scrolling content out from under the labels.
class PokrovTabBar extends StatelessWidget {
  const PokrovTabBar({super.key, required this.current, required this.onSelect});

  final PokrovTab current;
  final ValueChanged<PokrovTab> onSelect;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      minimum: EdgeInsets.zero,
      child: Container(
        constraints: BoxConstraints(minHeight: 72),
        padding: EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        decoration: BoxDecoration(
          color: pokrovColor(context, PokrovColors.surface),
          border: Border(top: BorderSide(color: pokrovColor(context, PokrovColors.line))),
        ),
        child: Material(type: MaterialType.transparency, child: Row(
          children: [
            for (final (tab, label, icon, activeIcon) in pokrovTabs)
              Expanded(
                child: Semantics(
                  key: ValueKey('nav-${tab.name}'),
                  selected: tab == current,
                  button: true,
                  label: label,
                  onTap: () => onSelect(tab),
                  excludeSemantics: true,
                  child: InkWell(
                    onTap: () => onSelect(tab),
                    borderRadius: BorderRadius.circular(14),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 3),
                      child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: 64),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedContainer(
                            width: 58,
                            height: 32,
                            duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : PokrovMotion.quick,
                            decoration: BoxDecoration(borderRadius: BorderRadius.circular(13),
                              color: tab == current ? pokrovColor(context, PokrovColors.accentSoft) : Colors.transparent),
                            child: Icon(tab == current ? activeIcon : icon, size: 24, color: tab == current ? pokrovColor(context, PokrovColors.accent) : pokrovColor(context, PokrovColors.muted)),
                          ),
                          SizedBox(height: 3),
                          // Large text shrinks the label instead of clipping it.
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.center,
                            child: AnimatedDefaultTextStyle(
                              duration: PokrovMotion.quick,
                              style: TextStyle(
                                fontFamily: pokrovFontFamily,
                                fontSize: 12,
                                fontWeight: tab == current ? FontWeight.w800 : FontWeight.w600,
                                color: tab == current ? pokrovColor(context, PokrovColors.ink) : pokrovColor(context, PokrovColors.muted),
                              ),
                              child: Text(label, maxLines: 1,
                                textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.25)),
                            ),
                          ),
                        ],
                      ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        )),
      ),
    );
  }
}
