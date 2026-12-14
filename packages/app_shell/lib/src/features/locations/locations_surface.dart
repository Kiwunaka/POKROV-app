part of pokrov_app_shell;

class _LocationsSection extends StatefulWidget {
  const _LocationsSection({
    this.onShowAll,
    required this.allCountriesButton,
    required this.activeNode,
    required this.pending,
    required this.onReviewFailure,
    required this.appContext,
    required this.interfaceMode,
    required this.onBack,
    required this.preferredCountryCode,
    required this.preferredCandidateRef,
    required this.transportCatalog,
    required this.onPreferredCountrySelected,
    required this.onPreferredCandidateSelected,
    required this.selectedRouteMode,
    required this.hasProvisionedAccess,
    required this.smartConnectProfile,
    required this.hasOrdinaryTransportCatalog,
    required this.locationsCatalog,
    required this.locationsCatalogBusy,
    required this.readingStatus,
    required this.locationsCatalogError,
    required this.locationsUsingCache,
    required this.locationsCachedAt,
    required this.onRefreshLocationsCatalog,
    required this.preferredNodeCode,
    required this.preferredVariantId,
    required this.nodePreferenceBusy,
    required this.onAutomaticLocationSelected,
    required this.onPreferredNodeSelected,
    required this.favoriteNodeCodes,
    required this.favoriteCountryCodes,
    required this.onFavoriteCountryToggle,
    required this.onIncident,
    required this.recentNodeCodes,
    required this.onFavoriteNodeToggle,
    this.onMtsBridge,
    this.mtsBridgeRunning = false,
  });

  final SeedAppContext appContext;
  final PokrovInterfaceMode interfaceMode;
  final VoidCallback? onShowAll;
  final FocusNode allCountriesButton;
  final String activeNode;
  final bool pending;
  final VoidCallback? onReviewFailure;

  /// Manual connection choice is honoured by the runtime only with this
  /// stored flag on; picking a connection turns it on first.
  final VoidCallback onBack;
  final String preferredCountryCode;
  final String preferredCandidateRef;
  final TransportCandidateCatalog? transportCatalog;
  final ValueChanged<String> onPreferredCountrySelected;
  final ValueChanged<String> onPreferredCandidateSelected;
  final RouteMode selectedRouteMode;
  final bool hasProvisionedAccess;
  final SmartConnectProfile? smartConnectProfile;
  final bool hasOrdinaryTransportCatalog;
  final ClientLocationsCatalog? locationsCatalog;
  final bool locationsCatalogBusy;
  final bool readingStatus;
  final String? locationsCatalogError;
  final bool locationsUsingCache;
  final String locationsCachedAt;
  final VoidCallback onRefreshLocationsCatalog;
  final String preferredNodeCode;
  final String preferredVariantId;
  final bool nodePreferenceBusy;
  final VoidCallback onAutomaticLocationSelected;
  final void Function(String nodeCode, String variantId)
      onPreferredNodeSelected;
  final List<String> favoriteNodeCodes;
  final List<String> favoriteCountryCodes;
  final ValueChanged<String> onFavoriteCountryToggle;
  final Future<void> Function(ClientIncident, {String? nodeCode, String? countryCode}) onIncident;
  final List<String> recentNodeCodes;
  final ValueChanged<String> onFavoriteNodeToggle;
  final VoidCallback? onMtsBridge;
  final bool mtsBridgeRunning;

  @override
  State<_LocationsSection> createState() => _LocationsSectionState();
}

extension _LocationVariants on ClientLocationCity {
  bool supportsVariant(String variantId) => variants.isEmpty
      ? variantId == 'direct'
      : variants.any((variant) => variant.available && variant.id == variantId);
}

extension _LocationDisplay on ClientLocationsCatalog {
  ClientLocationCity? cityForNode(String code) => code.isEmpty ? null : countries
      .expand((country) => country.cities)
      .where((city) => city.code.trim().toLowerCase() == code)
      .firstOrNull;

  // Browsing the list must not replace a chosen bridge with a direct route.
  String? variantNotice(String code, String variantId) =>
      cityForNode(code)?.supportsVariant(variantId) == false
          ? 'Этот способ подключения больше недоступен. Выбери сервер заново.'
          : null;

  // A working node can still be in the status list after it stops being
  // offered for new connections. Its label does not grant selection.
  ClientServerStatus? statusForNode(String code) =>
      serverStatuses.where((server) => server.code == code).firstOrNull;

  String? countryForNode(String code) {
    if (code.isEmpty) return null;
    return countries.where((country) => country.cities.any((city) => city.code == code))
        .firstOrNull?.code ?? statusForNode(code)?.countryCode;
  }
}

List<ui.CountryOption> _countryOptions(
  BuildContext context, {
  required ClientLocationsCatalog? locationsCatalog,
  required SmartConnectProfile? smartConnectProfile,
  required bool locationsUsingCache,
  required String preferredNodeCode,
  required String activeNode,
  required void Function(String, String) onPreferredNodeSelected,
}) {
  ui.LocationServerOption serverOption(
    ClientServerStatus server,
    ClientLocationCity? city,
    String countryName,
    DateTime now,
  ) {
    final starts = server.maintenanceStartsAt?.toLocal();
    final ends = server.maintenanceUntil?.toLocal();
    final workActive = starts != null && ends != null &&
        !starts.isAfter(now) && ends.isAfter(now);
    final state = workActive
        ? ui.LocationServerState.maintenance
        : switch (locationsUsingCache ? '' : server.status) {
            'operational' => ui.LocationServerState.operational,
            'unavailable' => ui.LocationServerState.unavailable,
            'degraded' => ui.LocationServerState.degraded,
            _ => ui.LocationServerState.unknown,
          };
    final material = MaterialLocalizations.of(context);
    String timeLabel(DateTime date) {
      final time = material.formatTimeOfDay(TimeOfDay.fromDateTime(date));
      return DateUtils.isSameDay(now, date) ? time : '${material.formatShortDate(date)}, $time';
    }

    final details = workActive
        ? 'до ${timeLabel(ends)}'
        : starts != null && starts.isAfter(now) ? 'Техработы с ${timeLabel(starts)}' : null;
    final selectable = server.selectable &&
        state != ui.LocationServerState.maintenance &&
        state != ui.LocationServerState.unavailable && city != null &&
        (city.variants.isEmpty || city.variants.any((variant) => variant.available));
    final variant = city?.variants.where((variant) => variant.available).firstOrNull?.id ?? 'direct';
    return ui.LocationServerOption(
      code: server.code,
      name: server.number > 0 ? '$countryName ${server.number}' : server.label,
      state: state,
      detail: details,
      selected: server.code == preferredNodeCode,
      connected: activeNode == server.code,
      pingMs: !locationsUsingCache && (city?.latencyMs ?? 0) > 0 ? city!.latencyMs : null,
      onTap: selectable ? () => onPreferredNodeSelected(server.code, variant) : null,
    );
  }

  final countries = <String, (String, bool)>{};
  final cities = <String, ClientLocationCity>{};
  for (final country in locationsCatalog?.countries ??
      const <ClientLocationCountry>[]) {
    for (final city in country.cities) {
      cities[city.code] = city;
    }
    countries[country.code.toUpperCase()] = (
      _locationCountryDisplayName(country.code, country.country),
      country.cities.any((city) =>
          city.variants.isEmpty ||
          city.variants.any((variant) => variant.available)),
    );
  }
  if (countries.isEmpty) {
    for (final node in smartConnectProfile?.shortlist ??
        const <SmartConnectNode>[]) {
      final code = _locationCountryCodeFromNode(node.code, node.country);
      if (code.isNotEmpty) {
        countries[code] =
            (_locationCountryDisplayName(code, node.country), true);
      }
    }
  }
  final servers = <String, List<ui.LocationServerOption>>{};
  final now = DateTime.now();
  for (final server in locationsCatalog?.serverStatuses ?? const <ClientServerStatus>[]) {
    final country = countries.putIfAbsent(server.countryCode,
        () => (_locationCountryDisplayName(server.countryCode, server.country), false));
    servers.putIfAbsent(server.countryCode, () => []).add(
      serverOption(server, cities[server.code], country.$1, now),
    );
  }
  return [for (final country in countries.entries) ui.CountryOption(
      code: country.key, name: country.value.$1,
      available: country.value.$2 && !(servers[country.key]?.isNotEmpty == true &&
          servers[country.key]!.every((server) => server.state == ui.LocationServerState.maintenance ||
              server.state == ui.LocationServerState.unavailable)),
      servers: servers[country.key] ?? const [],
    )];
}

class _LocationsSectionState extends State<_LocationsSection> {
  Future<void> _unavailable(ui.CountryOption country, ui.LocationServerOption? server) async {
    final catalog = widget.locationsCatalog;
    final active = widget.activeNode;
    final currentCountry = catalog?.countryForNode(active);
    final replacement = server == null ? null : country.servers
        .where((other) => other.onTap != null && other.code != server.code &&
            other.state == ui.LocationServerState.operational)
        .firstOrNull;
    final incident = widget.locationsUsingCache ? null : catalog?.incidents.where((item) =>
        !item.ended && (item.scope == 'global' || item.scope == 'location' && (server == null
            ? country.servers.any((s) => item.nodeCodes.contains(s.code))
            : item.nodeCodes.contains(server.code)))).firstOrNull;
    final result = await ui.showPokrovSheet<String>(context, (sheet) =>
      SingleChildScrollView(padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Text(server == null ? '${country.name} временно недоступна' : 'Сервер временно недоступен',
              style: ui.pokrovTextStyle(sheet, ui.PokrovText.heading)),
          if (currentCountry != null) Padding(padding: const EdgeInsets.only(top: 14), child:
            ui.ConnectionChoiceTile(title: _countryLabel(currentCountry), subtitle: 'Текущее подключение',
                leading: ui.FlagTile(code: currentCountry), trailing: const Icon(Icons.check_rounded))),
          const SizedBox(height: 12),
          if (server != null) Text('${server.name} · ${server.description}'),
          if (incident != null) ...[
            const SizedBox(height: 8),
            Text(incident.title, style: ui.pokrovTextStyle(sheet, ui.PokrovText.body)),
            if (incident.summary.isNotEmpty) Text(incident.summary),
          ],
          const SizedBox(height: 12),
          Text(replacement == null
              ? 'Выбери другую страну вручную. Избранное сохранится.'
              : active.isEmpty ? 'Можно выбрать другой сервер в этой стране. Избранное сохранится.'
              : 'При смене сервера VPN переподключится. Избранное сохранится.'),
          const SizedBox(height: 16),
          if (replacement != null && replacement.code != active)
            ui.PrimaryButton(label: '${active.isEmpty ? 'Выбрать' : 'Подключиться'} · ${replacement.name}',
                onPressed: () => Navigator.pop(sheet, 'replace')),
          if (incident != null) TextButton.icon(
            onPressed: () => Navigator.pop(sheet, 'incident'),
            icon: const Icon(Icons.notifications_none_rounded),
            label: Text(incident.subscribed ? 'Подробнее о сбое' : 'Сообщить, когда заработает'),
          ),
          TextButton(onPressed: () => Navigator.pop(sheet),
              child: Text(active.isEmpty ? 'Закрыть' : 'Оставить текущее подключение')),
        ],
      )));
    if (!mounted || result == null) return;
    if (result == 'incident' && incident != null) {
      await widget.onIncident(incident, nodeCode: server?.code, countryCode: server == null ? country.code : null);
      return;
    }
    if (widget.nodePreferenceBusy || widget.activeNode != active || widget.locationsCatalog != catalog) {
      showPokrovSnack(context, 'Список серверов изменился. Выбери сервер ещё раз.');
      return;
    }
    replacement?.onTap?.call();
  }

  domain.TransportCandidate? get _preferredCandidate => widget.transportCatalog?.candidates
      .where((candidate) => candidate.candidateRef == widget.preferredCandidateRef).firstOrNull;

  String get _selectedCountryCode => _preferredCandidate?.nodeCountryCode(widget.transportCatalog!.candidates)
      ?? widget.preferredCountryCode;

  String _countryLabel(String code) =>
      code == 'ZZ' ? 'Без привязки к стране' : _locationCountryDisplayName(code, code);

  String? _candidateDetails(
    domain.TransportCandidate candidate,
    String protocol,
    String? countryName,
  ) {
    final bridge = candidate.bridgeId;
    final parts = candidate.displayName?.split(' · ') ?? [
      _locationCandidateCity(candidate, widget.locationsCatalog) ?? _countryLabel(candidate.countryCode),
      if (bridge != null) bridge.endsWith('-xhttp') ? 'Мост XHTTP' : 'Через мост',
      if (candidate.warpMode == 'proxy_over_warp') 'Вход через WARP',
      if (candidate.warpMode == 'warp_over_proxy') 'Выход через WARP',
    ];
    final details = parts.where((part) => part != protocol && part != countryName).join(' · ');
    return details.isEmpty ? null : details;
  }

  Future<void> _selectConnection() async {
    if (widget.nodePreferenceBusy) return;
    final catalog = widget.transportCatalog!;
    final countryCode = _selectedCountryCode;
    final scoped = countryCode.isNotEmpty && countryCode != 'ZZ';
    final countryName = scoped ? _countryLabel(countryCode) : null;
    final countries = <String, List<domain.TransportCandidate>>{};
    for (final candidate in catalog.candidates) {
      if (candidate.usesWhitelistTransport) continue;
      final code = candidate.nodeCountryCode(catalog.candidates);
      if (!scoped || code == countryCode) {
        (countries[code] ??= []).add(candidate);
      }
    }
    final selected = await ui.showPokrovSheet<String>(
      context,
      (context) => ui.ConnectionPickerSheet(
        title: 'Протокол',
        subtitle: countryName ?? 'Все страны',
        leading: scoped ? ui.FlagTile(code: countryCode) : null,
        children: [
          ui.ConnectionChoiceTile(
            key: const ValueKey('location-candidate-auto'),
            title: 'Авто',
            subtitle: scoped
                ? 'POKROV подберёт протокол в этой стране'
                : 'POKROV подберёт страну и протокол',
            leading: const ui.FlagTile(size: 40),
            selected: widget.preferredCandidateRef.isEmpty && widget.preferredNodeCode.isEmpty,
            onTap: () => Navigator.of(context).pop(''),
          ),
          if (countries.isEmpty) ...[
            const SizedBox(height: 10),
            const ui.ConnectionChoiceTile(
              title: 'Нет протоколов для ручного выбора',
              subtitle: 'Можно оставить «Авто» или выбрать другую страну.',
              leading: ui.IconSquare(icon: Icons.info_outline_rounded, size: 40),
            ),
          ],
          for (final country in countries.entries) ...[
            ui.SectionLabel(scoped ? 'Выбрать вручную' : _countryLabel(country.key)),
            for (final candidate in country.value)
              _protocolOption(context, candidate, countryName),
          ],
        ],
      ),
    );
    if (selected == null || !mounted) return;
    if (selected.isEmpty) {
      if (scoped) {
        widget.onPreferredCountrySelected(countryCode);
      } else {
        widget.onAutomaticLocationSelected();
      }
    } else {
      widget.onPreferredCandidateSelected(selected);
    }
  }

  Widget _protocolOption(
    BuildContext context,
    domain.TransportCandidate candidate,
    String? countryName,
  ) {
    final protocol = _locationCandidateProtocol(candidate);
    final icon = switch (candidate.protocol) {
      'awg' => Icons.shield_outlined,
      'hysteria2' => Icons.compare_arrows_rounded,
      'naive' => Icons.language_rounded,
      _ => Icons.route_outlined,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ui.ConnectionChoiceTile(
        key: ValueKey('location-candidate-${candidate.candidateRef}'),
        title: protocol,
        subtitle: _candidateDetails(candidate, protocol, countryName),
        leading: ui.IconSquare(icon: icon, size: 40),
        selected: candidate.candidateRef == widget.preferredCandidateRef,
        onTap: () => Navigator.of(context).pop(candidate.candidateRef),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final countries = _countryOptions(context,
      locationsCatalog: widget.locationsCatalog,
      smartConnectProfile: widget.smartConnectProfile,
      locationsUsingCache: widget.locationsUsingCache,
      preferredNodeCode: widget.preferredNodeCode,
      activeNode: widget.activeNode,
      onPreferredNodeSelected: widget.onPreferredNodeSelected,
    );
    final automatic = widget.preferredCountryCode.isEmpty &&
        widget.preferredNodeCode.isEmpty && widget.preferredCandidateRef.isEmpty;
    final preferredCandidate = _preferredCandidate;
    final whitelist = whitelistProfile(widget.preferredCandidateRef);
    final protocolAvailable = widget.transportCatalog?.candidates
        .any((candidate) => !candidate.usesWhitelistTransport) ?? false;
    final selectedNodeCountry = widget.locationsCatalog?.countryForNode(widget.preferredNodeCode);
    final data = ui.LocationsViewData(
        favoriteCountries: widget.favoriteCountryCodes,
        favoriteNodes: widget.favoriteNodeCodes,
        onFavoriteCountry: widget.onFavoriteCountryToggle,
        onFavoriteNode: widget.onFavoriteNodeToggle,
        onUnavailable: _unavailable,
        selectedCode: automatic ? null : _selectedCountryCode.isNotEmpty
            ? _selectedCountryCode : selectedNodeCountry?.toUpperCase(),
        countries: countries,
        notice: widget.locationsCatalogBusy && countries.isEmpty ? 'Загружаем страны…'
            : widget.nodePreferenceBusy && !widget.readingStatus ? 'Проверяем подключение…'
            : (widget.locationsCatalogError ?? '').isNotEmpty
                ? widget.locationsCatalogError
                : countries.isEmpty ? 'Пока доступен автоматический выбор.'
                : widget.locationsCatalog?.variantNotice(widget.preferredNodeCode, widget.preferredVariantId) ??
                    (widget.pending ? 'Страна изменится вместе с настройками. Примени изменения на главной.' : null),
      );
    if (widget.onShowAll case final show?) {
      final recent = <String>{
        if (data.selectedCode != null) data.selectedCode!,
        for (final node in widget.recentNodeCodes)
          for (final country in widget.locationsCatalog?.countries ?? const <ClientLocationCountry>[])
            if (country.cities.any((city) => city.code == node)) country.code.toUpperCase(),
      };
      return ui.QuickCountries(data: data, recent: recent,
        openFocus: widget.allCountriesButton,
        onOpen: show, connected: widget.activeNode.isNotEmpty,
        onAuto: widget.nodePreferenceBusy ? null : widget.onAutomaticLocationSelected,
        onSelect: widget.nodePreferenceBusy ? null : widget.onPreferredCountrySelected);
    }
    final picker = ui.LocationsScreen(
      data: data,
      busy: widget.nodePreferenceBusy,
      onAuto: widget.nodePreferenceBusy ? null : widget.onAutomaticLocationSelected,
      onSelect: widget.onPreferredCountrySelected,
      onRefresh: widget.onRefreshLocationsCatalog,
      refreshing: widget.locationsCatalogBusy || widget.readingStatus,
      onSelectConnection: (!pokrovPrivateClient || pokrovPrivateTools) && protocolAvailable
          ? _selectConnection : null,
      onBack: widget.onBack,
      selectedConnectionLabel: whitelist.isNotEmpty ? 'Обход белых списков · ${_whitelistMethod(whitelist).name}'
          : preferredCandidate == null ? null : _locationCandidateProtocol(preferredCandidate),
      onMtsBridge: preferredCandidate?.transport == 'mts' || widget.mtsBridgeRunning
          ? widget.onMtsBridge : null,
      mtsBridgeRunning: widget.mtsBridgeRunning,
    );
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Expanded(child: picker),
      if (widget.onReviewFailure != null && !widget.nodePreferenceBusy)
        SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Semantics(
            liveRegion: true,
            child: FilledButton.icon(
              key: const ValueKey('locations-review-failure'),
              onPressed: widget.onReviewFailure,
              style: FilledButton.styleFrom(
                backgroundColor: ui.pokrovColor(context, ui.PokrovColors.warnBg),
                foregroundColor: ui.pokrovColor(context, ui.PokrovColors.warnTitle),
                minimumSize: const Size(0, 52),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              ),
              icon: const Icon(Icons.error_outline_rounded),
              label: const Text('Не удалось переключиться. Что делать?', textAlign: TextAlign.center),
            ),
          ),
        ),
    ]);
  }
}
