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
    final listed = {for (final c in data.countries)
      if (c.connected || c.code == data.selectedCode ||
          c.available && !data.favoriteCountries.contains(c.code)) c.code: c};
    // Recent picks decide membership, never move the clicked row under the pointer.
    final visible = {
      for (final c in listed.values) if (c.connected) c.code,
      ...recent.where(listed.containsKey), ...listed.keys,
    }.take(3).toSet();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text('Страна', style: pokrovTextStyle(context, PokrovText.heading),
          textScaler: pokrovTitleScaler(context))),
        TextButton(focusNode: openFocus, onPressed: onOpen, key: const ValueKey('all-countries'), child: const Row(
          mainAxisSize: MainAxisSize.min, children: [Text('Все страны'), Icon(Icons.chevron_right_rounded, size: 20)])),
      ]),
      _CountryRow(selected: data.selectedCode == null, onTap: onAuto),
      for (final c in listed.values.where((c) => visible.contains(c.code)))
        _CountryRow(country: c, selected: data.selectedCode == c.code,
          onTap: !c.available || onSelect == null ? null : () => onSelect!(c.code),
          star: _FavoriteStar.country(data, c)),
      _Favorites(data: data, onSelect: onSelect),
      const SizedBox(height: 8),
      Text(data.notice ?? (connected ? 'При смене страны VPN переподключится.'
          : 'Выбор сохранится до подключения.'),
        style: pokrovTextStyle(context, PokrovText.caption)),
    ]);
  }
}

class _FavoriteStar extends StatelessWidget {
  const _FavoriteStar({required this.code, required this.name, required this.selected,
      required this.onToggle, this.inList = false});

  factory _FavoriteStar.country(LocationsViewData data, CountryOption country, {bool inList = false}) =>
      _FavoriteStar(code: country.code, name: country.name, selected: data.favoriteCountries.contains(country.code),
          onToggle: data.onFavoriteCountry, inList: inList);

  final String code;
  final String name;
  final bool selected;
  final bool inList;
  final ValueChanged<String>? onToggle;

  @override
  Widget build(BuildContext context) => onToggle == null ? const SizedBox.shrink() : IconButton(
    key: ValueKey('${inList ? 'unstar' : 'star'}-$code'),
    tooltip: selected ? 'Убрать из избранного · $name' : 'В избранное · $name',
    onPressed: () => onToggle!(code),
    style: IconButton.styleFrom(minimumSize: const Size.square(48)),
    icon: Icon(selected ? Icons.star_rounded : Icons.star_border_rounded,
        color: selected ? pokrovColor(context, PokrovColors.warnDot) : pokrovColor(context, PokrovColors.soft)),
  );
}

class _Favorites extends StatelessWidget {
  const _Favorites({required this.data, required this.onSelect});
  final LocationsViewData data;
  final ValueChanged<String>? onSelect;

  @override
  Widget build(BuildContext context) {
    if (data.favoriteCountries.isEmpty && data.favoriteNodes.isEmpty) return const SizedBox.shrink();
    final rows = <Widget>[
      for (final country in data.countries)
        if (data.favoriteCountries.contains(country.code))
          _CountryRow(country: country, selected: data.selectedCode == country.code,
            inList: true, star: _FavoriteStar.country(data, country, inList: true),
            onTap: onSelect == null ? null : country.available ? () => onSelect!(country.code)
                : () => data.onUnavailable?.call(country, null)),
      for (final country in data.countries)
        for (final server in country.servers)
          if (data.favoriteNodes.contains(server.code))
            _ServerStatusRow(data: data, country: country, server: server, busy: onSelect == null, inList: true),
    ];
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SectionLabel('Избранное · ${rows.length}'),
      PokrovCard(padding: const EdgeInsets.all(6), child: Column(children: [
        for (final (index, row) in rows.indexed) ...[
          if (index > 0) Divider(height: 1, color: pokrovColor(context, PokrovColors.line)),
          row,
        ],
      ])),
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
      if (!searching) _Favorites(data: data, onSelect: widget.onSelect),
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
                onTap: widget.onSelect == null ? null : c.available ? () => widget.onSelect!(c.code)
                    : data.onUnavailable == null ? null : () => data.onUnavailable!(c, null));
              final star = _FavoriteStar.country(data, c);
              final open = _expanded.contains(c.code);
              Widget heading = Row(children: [Expanded(child: row), star]);
              if (c.servers.isNotEmpty) {
                final count = c.servers.length;
                final word = count % 100 >= 11 && count % 100 <= 14 ? 'серверов'
                    : switch (count % 10) { 1 => 'сервер', 2 || 3 || 4 => 'сервера', _ => 'серверов' };
                Widget toggle(bool compact) => Semantics(expanded: open, label: c.name, child: TextButton(
                  key: ValueKey('expand-servers-${c.code}'),
                  onPressed: () => updateRow(() {
                    if (open) { _expanded.remove(c.code); } else { _expanded.add(c.code); }
                  }),
                  style: TextButton.styleFrom(minimumSize: const Size(48,48),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    textStyle: const TextStyle(fontFamily: pokrovFontFamily, fontSize: 13, fontWeight: FontWeight.w600)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text(compact ? '$count' : '$count $word', semanticsLabel: '$count $word')),
                    Icon(open ? Icons.expand_less : Icons.expand_more, size: 18),
                  ]),
                ));
                heading = LayoutBuilder(builder: (context, box) => many || box.maxWidth < 295
                    ? Column(children: [Row(children: [Expanded(child: row), star]),
                        Align(alignment: Alignment.centerRight, child: toggle(false))])
                    : Row(children: [Expanded(child: row), toggle(box.maxWidth < 335), star]));
              }
              return Column(children: [
                heading,
                if (widget.protocol != null && c.code == selected)
                  Padding(padding: const EdgeInsets.only(left: 14, bottom: 10), child: widget.protocol),
                if (open) for (final server in c.servers)
                  _ServerStatusRow(data: data, country: c, server: server, busy: widget.onSelect == null),
              ]);
            }),
          ],
        ]),
      ),
    ]);
  }
}

class _CountryRow extends StatelessWidget {
  const _CountryRow({this.country, required this.selected, required this.onTap, this.star, this.inList = false});
  final Widget? star;
  final bool inList;
  final CountryOption? country;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = country;
    final ping = c?.pingMs;
    final caption = [
      if (c == null) 'POKROV выберет страну',
      if (c != null && !selected && !c.connected && c.available && (inList || c.servers.isNotEmpty)) 'Автовыбор сервера',
      if (c != null && selected && !c.connected) 'Выбрано',
      if (c?.selectionNote case final note?) note,
      if (ping != null && c!.available) '$ping мс',
    ].join(' · ');
    final row = Semantics(
      key: ValueKey(c == null ? 'quick-auto' : inList ? 'favorite-country-${c.code}' : 'locations-country-${c.code}'),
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
    return star == null ? row : Row(children: [Expanded(child: row), star!]);
  }
}
class _ServerStatusRow extends StatelessWidget {
  const _ServerStatusRow({required this.data, required this.country, required this.server, required this.busy,
      this.inList = false});

  final LocationsViewData data;
  final CountryOption country;
  final bool inList;
  final LocationServerOption server;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final color = switch (server.state) {
      LocationServerState.maintenance || LocationServerState.degraded => pokrovColor(context, PokrovColors.warnDot),
      _ when server.connected => pokrovColor(context, PokrovColors.connected),
      LocationServerState.operational => pokrovColor(context, PokrovColors.connected),
      LocationServerState.unavailable => Theme.of(context).colorScheme.error,
      LocationServerState.unknown => pokrovColor(context, PokrovColors.soft),
    };
    final unavailable = data.onUnavailable != null && (server.state == LocationServerState.maintenance ||
        server.state == LocationServerState.unavailable || data.favoriteNodes.contains(server.code));
    return Row(children: [
      Expanded(child: Semantics(
      selected: server.selected,
      child: InkWell(
        key: ValueKey(inList ? 'favorite-server-${server.code}' : 'location-server-${server.code}'),
        onTap: busy ? null : server.onTap ?? (unavailable ? () => data.onUnavailable!(country, server) : null),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.fromLTRB(12, 8, 2, 8),
          child: Row(
            children: [
              if (inList) FlagTile(code: country.code, size: 30)
              else Icon(Icons.circle, size: 7, color: color),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(server.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                    Text(server.description, style: pokrovTextStyle(context, PokrovText.caption)),
                  ],
                ),
              ),
              SelectionCheck(visible: server.selected),
            ],
          ),
        ),
      ),
      )),
      _FavoriteStar(code: server.code, name: server.name, inList: inList,
          selected: data.favoriteNodes.contains(server.code), onToggle: data.onFavoriteNode),
    ]);
  }
}
