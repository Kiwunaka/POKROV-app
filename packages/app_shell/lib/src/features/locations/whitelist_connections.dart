part of pokrov_app_shell;

({String name, IconData icon}) _whitelistMethod(String profile) =>
    switch (profile) {
      'mts_vless' => (name: 'Тип 1', icon: Icons.dashboard_outlined),
      'dnstt_vless' => (name: 'Тип 2', icon: Icons.dns_outlined),
      'slipstream_vless' => (name: 'Тип 3', icon: Icons.dns_outlined),
      'bitrix_hy2' => (name: 'Тип 6', icon: Icons.work_outline_rounded),
      'vk_teams_hy2' => (name: 'Тип 7', icon: Icons.groups_outlined),
      'yandex_board_hy2' => (name: 'Тип 8', icon: Icons.draw_outlined),
      'bitrix_board_hy2' => (name: 'Битрикс24 Доски', icon: Icons.draw_outlined),
      'mtslink_vless' => (name: 'Тип 9', icon: Icons.video_call_outlined),
      'ktalk_vless' => (name: 'Тип 10', icon: Icons.forum_outlined),
      _ => (name: 'Обход БС', icon: Icons.route_outlined),
    };

class _WhitelistConnectionsSheet extends StatefulWidget {
  const _WhitelistConnectionsSheet({
    required this.manager,
    required this.loading,
    required this.locations,
  });

  final ConnectionManager manager;
  final Future<void> loading;
  final ClientLocationsCatalog? locations;

  @override
  State<_WhitelistConnectionsSheet> createState() =>
      _WhitelistConnectionsSheetState();
}

class _WhitelistConnectionsSheetState
    extends State<_WhitelistConnectionsSheet> {
  String? _expandedProfile;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: widget.loading,
      builder: (context, loading) => ListenableBuilder(
        listenable: widget.manager,
        builder: (context, _) {
          final preferred =
              widget.manager._editing.profile.preferredCandidateRef;
          final profile = whitelistProfile(preferred);
          final automatic = profile.isEmpty && widget.manager._editing.profile.autoWhitelistEnabled;
          final profiles = <String, List<domain.TransportCandidate>>{};
          for (final candidate in widget.manager.whitelistCandidates) {
            final exits = profiles[candidate.profileRef] ??= [];
            final sameExit = exits.indexWhere((row) =>
                whitelistExit(row.candidateRef) == whitelistExit(candidate.candidateRef));
            if (sameExit < 0) {
              exits.add(candidate);
            } else if (candidate.candidateRef == preferred ||
                exits[sameExit].candidateRef != preferred && candidate.priority < exits[sameExit].priority) {
              exits[sameExit] = candidate;
            }
          }
          final selectedExits = profiles.remove(profile);
          final methods = [
            if (selectedExits != null) MapEntry(profile, selectedExits),
            for (final key in whitelistProfiles)
              if (profiles[key] case final exits?) MapEntry(key, exits),
          ];
          return ui.ConnectionPickerSheet(
            title: 'Обход белых списков',
            subtitle:
                'Для сетей, где открываются только сайты из белого списка.',
            children: [
              ui.ConnectionChoiceTile(
                key: const ValueKey('whitelist-automatic'),
                title: 'Автоматический выбор',
                subtitle: 'POKROV подберёт способ под сеть',
                leading:
                    const ui.IconSquare(icon: Icons.public_rounded, size: 40),
                selected: automatic,
                onTap: automatic
                    ? null
                    : () => Navigator.of(context).pop(''),
              ),
              const ui.SectionLabel('Способы обхода'),
              if (methods.isEmpty)
                ui.ConnectionChoiceTile(
                  title: loading.connectionState != ConnectionState.done
                      ? 'Загружаем способы обхода'
                      : loading.hasError
                          ? 'Не удалось загрузить способы'
                          : 'Нет доступных способов',
                  subtitle: loading.connectionState != ConnectionState.done
                      ? null
                      : 'Попробуй открыть этот раздел ещё раз.',
                  leading: const ui.IconSquare(
                      icon: Icons.info_outline_rounded, size: 40),
                  trailing: loading.connectionState == ConnectionState.done
                      ? null
                      : const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                ),
              for (final entry in methods)
                _methodOptions(entry.key, entry.value, preferred, profile),
            ],
          );
        },
      ),
    );
  }

  Widget _methodOptions(
    String profile,
    List<domain.TransportCandidate> exits,
    String preferred,
    String preferredProfile,
  ) {
    final method = _whitelistMethod(profile);
    final selected = profile == preferredProfile;
    final expanded = profile == (_expandedProfile ?? preferredProfile);
    final auto = automaticWhitelistPreference(profile);
    final exit = exits
        .where((candidate) => whitelistExit(candidate.candidateRef) == whitelistExit(preferred))
        .firstOrNull;
    final country = exit?.countryCode;
    final summary = !selected
        ? null
        : preferred == auto
            ? 'Выбрано · Авто'
            : country != null
                ? 'Выбрано · ${_locationCountryDisplayName(country, country)}'
                : 'Выбранный выход недоступен';
    return Builder(
      key: ValueKey(profile),
      builder: (context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              expanded: expanded,
              child: ui.ConnectionChoiceTile(
                key: ValueKey('whitelist-method-$profile'),
                title: method.name,
                subtitle: summary,
                leading: ui.IconSquare(icon: method.icon, size: 40),
                selected: selected,
                trailing: Icon(expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded),
                onTap: () =>
                    setState(() => _expandedProfile = expanded ? '' : profile),
              ),
            ),
            AnimatedSize(
              duration: ui.PokrovMotion.quick,
              alignment: Alignment.topCenter,
              onEnd: expanded && _expandedProfile == profile
                  ? () => Scrollable.ensureVisible(context,
                      duration: ui.PokrovMotion.quick)
                  : null,
              child: expanded
                  ? Padding(
                      padding: const EdgeInsets.only(left: 14, top: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ui.ConnectionChoiceTile(
                            key: ValueKey('whitelist-auto-$profile'),
                            title: 'Авто',
                            subtitle: 'POKROV сам выберет страну выхода',
                            leading: const ui.FlagTile(size: 36),
                            selected: auto == preferred,
                            onTap: () => Navigator.of(context).pop(auto),
                          ),
                          const ui.SectionLabel('Страна выхода'),
                          for (final candidate in exits)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: ui.ConnectionChoiceTile(
                                key: ValueKey(
                                    'whitelist-candidate-${candidate.candidateRef}'),
                                title: _locationCountryDisplayName(
                                    candidate.countryCode,
                                    candidate.countryCode),
                                subtitle: exits
                                            .where((exit) =>
                                                exit.countryCode ==
                                                candidate.countryCode)
                                            .length >
                                        1
                                    ? candidate.displayName ??
                                        _locationCandidateCity(
                                            candidate, widget.locations)
                                    : null,
                                leading: ui.FlagTile(
                                    code: candidate.countryCode, size: 36),
                                selected: whitelistExit(candidate.candidateRef) == whitelistExit(preferred),
                                onTap: () => Navigator.of(context)
                                    .pop(candidate.candidateRef),
                              ),
                            ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }
}
