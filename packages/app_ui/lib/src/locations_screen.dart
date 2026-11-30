import 'package:flutter/material.dart';

import 'connection_picker.dart';
import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// «Страна»: Auto first, then the list. A measured delay is shown in
/// milliseconds; nothing is shown without a measurement.
class LocationsScreen extends StatelessWidget {
  const LocationsScreen({super.key, required this.data, required this.onAuto, required this.onSelect,
    this.onRefresh, this.refreshing = false, this.onSelectConnection, this.selectedConnectionLabel,
    this.onMtsBridge, this.mtsBridgeRunning = false, this.onBack});

  final LocationsViewData data;
  final VoidCallback? onAuto;
  final ValueChanged<String> onSelect;
  final VoidCallback? onRefresh;
  final bool refreshing;
  final VoidCallback? onSelectConnection;
  final String? selectedConnectionLabel;
  final VoidCallback? onMtsBridge;
  final bool mtsBridgeRunning;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final auto = data.selectedCode == null;
    final hasCountryRow = data.countries.any((country) => country.code == data.selectedCode);
    final protocolTile = onSelectConnection == null ? null : ConnectionChoiceTile(
      key: const ValueKey('locations-select-connection'),
      title: 'Протокол',
      subtitle: selectedConnectionLabel ?? 'Авто',
      leading: const IconSquare(icon: Icons.tune_rounded, size: 36),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: onSelectConnection,
    );
    return SafeArea(
      bottom: false,
      child: ListView(
        padding: EdgeInsets.fromLTRB(16, 12, 16, 112),
        children: [
          Row(
            children: [
              Expanded(child: ScreenHeader(title: 'Страна', onBack: onBack)),
              if (onRefresh != null) IconButton.filledTonal(
                key: ValueKey('locations-refresh-measurements'),
                onPressed: refreshing ? null : onRefresh,
                tooltip: 'Обновить список',
                style: IconButton.styleFrom(backgroundColor: pokrovColor(context, PokrovColors.surface), foregroundColor: pokrovColor(context, PokrovColors.accent)),
                icon: Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          SizedBox(height: 12),
          Semantics(
            key: ValueKey('locations-auto-section'),
            selected: auto,
            button: true,
            child: InkWell(
              onTap: onAuto,
              borderRadius: BorderRadius.circular(PokrovRadii.card),
              child: AnimatedContainer(
                duration: PokrovMotion.quick,
                padding: EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: auto ? pokrovColor(context, PokrovColors.accentWash) : pokrovColor(context, PokrovColors.surface),
                  borderRadius: BorderRadius.circular(PokrovRadii.card),
                  border: Border.all(color: auto ? pokrovColor(context, PokrovColors.accent) : pokrovColor(context, PokrovColors.line), width: 2),
                ),
                child: Row(
                  children: [
                    IconSquare(icon: Icons.bolt_rounded, size: 48, background: pokrovColor(context, PokrovColors.accent), color: pokrovOnAccent(context)),
                    SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Авто · все страны', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                          Text('POKROV выберет страну и соединение', style: pokrovTextStyle(context, PokrovText.caption)),
                        ],
                      ),
                    ),
                    SelectionCheck(visible: auto),
                  ],
                ),
              ),
            ),
          ),
          if (protocolTile != null && !hasCountryRow)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: protocolTile,
            ),
          SectionLabel('Или выбери страну'),
          if (data.notice != null) Padding(padding: EdgeInsets.only(bottom: 12), child: Text(data.notice!, style: pokrovTextStyle(context, PokrovText.caption))),
          PokrovCard(
            padding: EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            child: Column(
              children: [
                for (final (i, c) in data.countries.indexed) ...[
                  _CountryRow(
                    country: c,
                    selected: c.code == data.selectedCode,
                    divider: i < data.countries.length - 1 &&
                        (protocolTile == null || c.code != data.selectedCode),
                    onTap: () => onSelect(c.code),
                  ),
                  if (protocolTile != null && c.code == data.selectedCode)
                    Padding(
                      padding: const EdgeInsets.only(left: 14, bottom: 10),
                      child: protocolTile,
                    ),
                ],
              ],
            ),
          ),
          if (onMtsBridge != null)
            TextButton.icon(
              key: const ValueKey('locations-mts-bridge'),
              onPressed: onMtsBridge,
              icon: const Icon(Icons.link_rounded),
              label: Text(mtsBridgeRunning
                  ? 'Hiddify и Happ: запущено'
                  : 'Подключить Hiddify или Happ'),
            ),
        ],
      ),
    );
  }
}

class _CountryRow extends StatelessWidget {
  const _CountryRow({required this.country, required this.selected, required this.divider, required this.onTap});

  final CountryOption country;
  final bool selected;
  final bool divider;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ping = country.pingMs;
    final fast = ping != null && ping < 60;
    return Semantics(
      key: ValueKey('locations-country-${country.code}'),
      selected: selected,
      button: true,
      child: InkWell(
        onTap: country.available ? onTap : null,
        child: Container(
          constraints: BoxConstraints(minHeight: 64),
          padding: EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(border: divider ? Border(bottom: BorderSide(color: pokrovColor(context, PokrovColors.line))) : null),
          child: Row(
            children: [
              FlagTile(code: country.code, size: 40),
              SizedBox(width: 14),
              Expanded(child: Text(country.name, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600))),
              if (ping != null) Container(width: 8, height: 8, decoration: BoxDecoration(color: fast ? pokrovColor(context, PokrovColors.connected) : pokrovColor(context, PokrovColors.warnDot), shape: BoxShape.circle)),
              if (ping != null) SizedBox(width: 6),
              if (ping != null || !country.available) Text(
                !country.available ? 'Недоступна' : '$ping мс',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: pokrovColor(context, PokrovColors.soft), fontFeatures: [FontFeature.tabularFigures()]),
              ),
              SizedBox(width: 8),
              SelectionCheck(visible: selected),
            ],
          ),
        ),
      ),
    );
  }
}
