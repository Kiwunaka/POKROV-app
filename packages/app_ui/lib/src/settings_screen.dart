import 'package:flutter/material.dart';

import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// Group whose entries carry the «leave it if unsure» note.
const String pokrovExpertGroup = 'Для опытных';

/// «Настройки»: one search over every entry, then the entries by group.
/// The query is the only state here; entries and actions come from the app.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.entries, this.pendingChanges});

  final List<SettingsEntry> entries;
  final Widget? pendingChanges;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _query = TextEditingController();
  final _searchKey = GlobalKey();
  String? _selectedGroup;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  bool _matches(SettingsEntry entry, String q) =>
      '${entry.title} ${entry.hint} ${entry.keywords} ${entry.group}'.toLowerCase().contains(q);

  @override
  Widget build(BuildContext context) {
    final q = _query.text.trim().toLowerCase();
    final shown = q.isEmpty ? widget.entries : widget.entries.where((e) => _matches(e, q)).toList();
    final groups = <String, List<SettingsEntry>>{};
    for (final entry in shown) {
      (groups[entry.group] ??= []).add(entry);
    }
    final current = groups.containsKey(_selectedGroup) ? _selectedGroup : groups.keys.firstOrNull;
    List<Widget> settings({bool single = false}) => [
      if (shown.isEmpty) Padding(
        padding: const EdgeInsets.only(top: 20),
        child: Text('Ничего не нашли. Попробуй другое слово или открой «Помощь».', style: pokrovTextStyle(context, PokrovText.body)),
      ),
      for (final MapEntry(key: group, value: entries) in groups.entries)
        if (!single || group == current) ...[
          SectionLabel(group),
          if (group == pokrovExpertGroup && q.isEmpty) Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
            child: Text('Оставь текущие настройки, если всё работает.', style: pokrovTextStyle(context, PokrovText.caption)),
          ),
          PokrovCard(child: Column(children: [
            for (final (i, entry) in entries.indexed) PokrovEntryRow(
              key: ValueKey('settings-${entry.title}'),
              icon: entry.icon, title: entry.title, hint: entry.hint, value: entry.value,
              toggled: entry.toggled, onTap: entry.onTap, divider: i < entries.length - 1,
            ),
          ])),
        ],
    ];
    return PokrovPageColumns(
        leadingFlex: 4,
        leading: [
          Text('Настройки', style: pokrovTextStyle(context, PokrovText.title), textScaler: pokrovTitleScaler(context)),
          SizedBox(height: 12),
          KeyedSubtree(key: _searchKey, child: TextField(
            key: const ValueKey('settings-search'),
            controller: _query,
            style: TextStyle(color: pokrovColor(context, PokrovColors.ink), fontWeight: FontWeight.w500),
            onChanged: (_) => setState(() {}),
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: 'Поиск: DNS, Wi-Fi, код, тема…',
              prefixIcon: Icon(Icons.search_rounded),
              suffixIcon: q.isEmpty ? null : IconButton(
                tooltip: 'Очистить поиск',
                icon: Icon(Icons.close_rounded),
                onPressed: () => setState(_query.clear),
              ),
              filled: true,
              fillColor: pokrovColor(context, PokrovColors.surface),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide(color: pokrovColor(context, PokrovColors.line))),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide(color: pokrovColor(context, PokrovColors.line))),
            ),
          )),
          if (widget.pendingChanges != null) widget.pendingChanges!,
        ],
        trailing: settings(),
        wideLeading: [
          const SizedBox(height: 18),
          if (q.isEmpty) for (final group in groups.keys) Material(
            color: Colors.transparent,
            child: ListTile(
            selected: group == current,
            selectedColor: pokrovColor(context, PokrovColors.accentDeep),
            selectedTileColor: pokrovColor(context, PokrovColors.accentSoft),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            title: Text(group), trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => setState(() => _selectedGroup = group),
          )),
        ],
        wideTrailing: settings(single: q.isEmpty),
    );
  }
}
