import 'package:flutter/foundation.dart' show listEquals;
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
    this.onMtsBridge, this.mtsBridgeRunning = false, this.onBack, this.busy = false});

  final bool busy;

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
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Row(
            children: [
              Expanded(child: ScreenHeader(title: 'Страна', onBack: onBack)),
              if (onRefresh != null) IconButton.filledTonal(
                key: ValueKey('locations-refresh-measurements'),
                onPressed: refreshing ? null : onRefresh,
                tooltip: refreshing ? 'Обновляем список' : 'Обновить список',
                style: IconButton.styleFrom(backgroundColor: pokrovColor(context, PokrovColors.surface), foregroundColor: pokrovColor(context, PokrovColors.accent)),
                icon: refreshing
                    ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: 'Обновляем страны'))
                    : const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Semantics(
            key: ValueKey('locations-auto-section'),
            selected: auto,
            button: true,
            child: Material(
              color: pokrovColor(context, auto ? PokrovColors.accentWash : PokrovColors.surface),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(PokrovRadii.card),
                side: BorderSide(color: pokrovColor(context, auto ? PokrovColors.accent : PokrovColors.line), width: 2),
              ),
              animationDuration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : PokrovMotion.quick,
              child: InkWell(
                onTap: onAuto,
                borderRadius: BorderRadius.circular(PokrovRadii.card),
                child: Padding(padding: const EdgeInsets.all(18), child: Row(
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
                )),
              ),
            ),
          ),
          _Countries(
            data: data,
            protocol: protocolTile,
            onSelect: busy ? null : onSelect,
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

/// Recent and selected countries use the same availability and selection
/// handlers as the full picker. A refresh never selects a country.
class QuickCountries extends StatelessWidget {
  const QuickCountries({super.key, required this.data, required this.recent,
    required this.onAuto, required this.onOpen, this.openFocus, required this.onSelect,
    required this.connected});

  final LocationsViewData data;
  final Set<String> recent;
  final VoidCallback? onAuto;
  final VoidCallback onOpen;
  final FocusNode? openFocus;
  final ValueChanged<String>? onSelect;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final available = {for (final c in data.countries) if (c.available) c.code: c};
    // Recent picks decide membership, never move the clicked row under the pointer.
    final visible = {...recent.where(available.containsKey), ...available.keys}.take(3).toSet();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text('Страна', style: pokrovTextStyle(context, PokrovText.heading),
          textScaler: pokrovTitleScaler(context))),
        TextButton(focusNode: openFocus, onPressed: onOpen, key: const ValueKey('all-countries'), child: const Row(
          mainAxisSize: MainAxisSize.min, children: [Text('Все страны'), Icon(Icons.chevron_right_rounded, size: 20)])),
      ]),
      _CountryRow(selected: data.selectedCode == null, onTap: onAuto),
      for (final code in available.keys.where(visible.contains))
        _CountryRow(country: available[code], selected: data.selectedCode == code,
          onTap: onSelect == null ? null : () => onSelect!(code)),
      const SizedBox(height: 8),
      Text(data.notice ?? (connected ? 'При смене страны VPN переподключится.'
          : 'Выбор сохранится до подключения.'),
        style: pokrovTextStyle(context, PokrovText.caption)),
    ]);
  }
}

class _Countries extends StatefulWidget {
  const _Countries({required this.data, required this.protocol, required this.onSelect});
  final LocationsViewData data;
  final Widget? protocol;
  final ValueChanged<String>? onSelect;

  @override
  State<_Countries> createState() => _CountriesState();
}

class _CountriesState extends State<_Countries> with AutomaticKeepAliveClientMixin {
  final _query = TextEditingController();
  final _expanded = <String>{};

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final data = widget.data;
    final empty = _query.text.isEmpty;
    final searching = _query.text.trim().isNotEmpty;
    final selected = data.selectedCode;
    List<CountryOption> matches(String text) {
      final query = text.trim().toLowerCase();
      if (query.isEmpty) return data.countries;
      return data.countries.where((c) =>
          c.name.toLowerCase().contains(query) || c.code.toLowerCase() == query).toList();
    }
    final countries = matches(_query.text);
    final many = MediaQuery.textScalerOf(context).scale(16) > 20;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (widget.protocol != null && !data.countries.any((c) => c.code == selected))
        Padding(padding: const EdgeInsets.only(top: 10), child: widget.protocol),
      if (data.notice case final notice?) Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Text(notice, style: pokrovTextStyle(context, PokrovText.caption))),
      Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: TextField(
        key: const ValueKey('country-search'), controller: _query,
        autofocus: Theme.of(context).platform == TargetPlatform.windows,
        style: TextStyle(color: pokrovColor(context, PokrovColors.ink), fontWeight: FontWeight.w500),
        onChanged: (text) {
          // The field paints each keystroke. Rebuild the list only if its contents change.
          if (empty != text.isEmpty || searching != text.trim().isNotEmpty || !listEquals(countries, matches(text))) {
            setState(() {});
          }
        },
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: 'Найти страну', prefixIcon: const Icon(Icons.search_rounded),
          suffixIcon: empty ? null : IconButton(
            tooltip: 'Очистить поиск', icon: const Icon(Icons.close_rounded),
            onPressed: () => setState(_query.clear)),
          filled: true, fillColor: pokrovColor(context, PokrovColors.chip),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
        ),
      )),
      if (countries.isEmpty && searching)
        const Text('Такой страны нет в списке. Проверь название или очисти поиск.'),
      if (countries.isNotEmpty) PokrovCard(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Column(children: [
          for (final (i, c) in countries.indexed) ...[
            if (i > 0) Divider(height: 1, color: pokrovColor(context, PokrovColors.line)),
            StatefulBuilder(key: ValueKey('country-group-${c.code}'), builder: (context, updateRow) {
              final row = _CountryRow(country: c, selected: c.code == selected,
                onTap: !c.available || widget.onSelect == null ? null : () => widget.onSelect!(c.code));
              final open = _expanded.contains(c.code);
              Widget heading = row;
              if (c.servers.isNotEmpty) {
                final count = c.servers.length;
                final word = count % 100 >= 11 && count % 100 <= 14 ? 'серверов'
                    : switch (count % 10) { 1 => 'сервер', 2 || 3 || 4 => 'сервера', _ => 'серверов' };
                final toggle = Semantics(expanded: open, label: c.name, child: TextButton(
                  key: ValueKey('expand-servers-${c.code}'),
                  onPressed: () => updateRow(() {
                    if (open) { _expanded.remove(c.code); } else { _expanded.add(c.code); }
                  }),
                  style: TextButton.styleFrom(minimumSize: const Size(48,48),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    textStyle: const TextStyle(fontFamily: pokrovFontFamily, fontSize: 13, fontWeight: FontWeight.w600)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text('$count $word')),
                    Icon(open ? Icons.expand_less : Icons.expand_more, size: 18),
                  ]),
                ));
                heading = many || MediaQuery.sizeOf(context).width < 370
                    ? Column(children: [row, Align(alignment: Alignment.centerRight, child: toggle)])
                    : Row(children: [Expanded(child: row), toggle]);
              }
              return Column(children: [
                heading,
                if (widget.protocol != null && c.code == selected)
                  Padding(padding: const EdgeInsets.only(left: 14, bottom: 10), child: widget.protocol),
                if (open) for (final server in c.servers) _ServerStatusRow(server: server),
              ]);
            }),
          ],
        ]),
      ),
    ]);
  }
}

class _CountryRow extends StatelessWidget {
  const _CountryRow({this.country, required this.selected, required this.onTap});
  final CountryOption? country;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = country;
    final ping = c?.pingMs;
    final connected = c != null && c.servers.any((server) => server.connected);
    final caption = [
      if (c == null) 'POKROV выберет страну',
      if (connected) 'Сейчас подключено' else if (selected && c != null) 'Выбрано',
      if (c != null && !c.available) 'Недоступна' else if (ping != null) '$ping мс',
    ].join(' · ');
    return Semantics(
      key: ValueKey(c == null ? 'quick-auto' : 'locations-country-${c.code}'),
      selected: selected, button: true, enabled: onTap != null,
      child: Ink(
        decoration: selected ? BoxDecoration(
          color: pokrovColor(context, PokrovColors.accentSoft),
          borderRadius: BorderRadius.circular(14),
        ) : null,
        child: InkWell(onTap: onTap, borderRadius: BorderRadius.circular(14), child: Container(
          constraints: const BoxConstraints(minHeight: 50),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          child: Row(children: [
            FlagTile(code: c?.code, size: 32),
            const SizedBox(width: 9),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(c?.name ?? 'Авто', style: TextStyle(fontSize: 16,
                fontWeight: selected ? FontWeight.w800 : FontWeight.w600)),
              if (caption.isNotEmpty) Text(caption, style: pokrovTextStyle(context, PokrovText.caption)),
            ])),
            if (selected) Icon(Icons.check_rounded, color: pokrovColor(context, PokrovColors.accent), size: 20),
          ]),
        )),
      ),
    );
  }
}
class _ServerStatusRow extends StatelessWidget {
  const _ServerStatusRow({required this.server});

  final LocationServerOption server;

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (server.state) {
      LocationServerState.operational => ('Работает', pokrovColor(context, PokrovColors.connected)),
      LocationServerState.maintenance => ('Техработы', pokrovColor(context, PokrovColors.warnDot)),
      LocationServerState.degraded => ('Есть сбои', pokrovColor(context, PokrovColors.warnDot)),
      LocationServerState.unavailable => ('Недоступен', Theme.of(context).colorScheme.error),
      LocationServerState.unknown => ('Статус неизвестен', pokrovColor(context, PokrovColors.soft)),
    };
    return Semantics(
      selected: server.selected,
      child: InkWell(
        key: ValueKey('location-server-${server.code}'),
        onTap: server.onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.fromLTRB(12, 8, 2, 8),
          child: Row(
            children: [
              Icon(Icons.circle, size: 7, color: color),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(server.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                    Text(
                      [if (server.connected) 'Подключён' else if (server.selected) 'Выбран',
                       if (!server.connected || server.state != LocationServerState.operational) label,
                       if (server.detail != null) server.detail!,
                       if (server.pingMs != null) '${server.pingMs} мс'].join(' · '),
                      style: pokrovTextStyle(context, PokrovText.caption),
                    ),
                  ],
                ),
              ),
              SelectionCheck(visible: server.selected),
            ],
          ),
        ),
      ),
    );
  }
}
