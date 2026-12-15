part of pokrov_app_shell;

// The refreshed catalog can omit a retired pin. Keep its constraints with
// this failure and offer only candidates admitted by the new catalog.
class _ManualRouteExhausted extends BootstrapFailure {
  const _ManualRouteExhausted(this.original, this.catalog)
      : super('Рабочее подключение не найдено. Проверь сеть и попробуй ещё раз.',
            code: 'candidate_selection_exhausted', operationalCode: 'CONN-008');

  final domain.TransportCandidate original;
  final TransportCandidateCatalog catalog;
}

class _CachedCountryUnavailable extends BootstrapFailure {
  const _CachedCountryUnavailable(this.availableCountry)
      : super('В выбранной стране сейчас нет доступного подключения.',
            code: 'candidate_country_unavailable', operationalCode: 'CONN-008');

  final String availableCountry;
}

class _RouteAlternative {
  const _RouteAlternative(this.country, this.candidate, this.target, this.message);

  final String country;
  final String candidate;
  final String target;
  final String message;

  String get label => 'Подключиться через $target';
}

String _throughCountry(String code, String name) {
  final display = _locationCountryDisplayName(code, name);
  if (display.endsWith('я')) return '${display.substring(0, display.length - 1)}ю';
  if (display.endsWith('а')) return '${display.substring(0, display.length - 1)}у';
  return display;
}

extension _RouteAlternatives on ConnectionManager {
  bool get _canOfferRoute => !_disposed && !_accessDenialPending &&
      !_cachedProfileFallbackGate.authorizationDenied &&
      _subscriptionInfo?.lane != 'expiredOrBlocked' &&
      !_accountSessionCoordinator.loginRecoveryRequired &&
      _pendingFirstProviderQaAdmissionId == null && _invitationAuthority == null &&
      !_localSmartAccessSelected && _tcpFallbackFromRevision.isEmpty &&
      _offlineState != ManagedProfileOfflineState.accessEnded &&
      _offlineState != ManagedProfileOfflineState.noNetwork &&
      _offlineState != ManagedProfileOfflineState.captivePortal;

  Future<_RouteAlternative?> _countryAlternative(String country) async {
    if (country.isEmpty) return null;
    var catalog = _locationsCatalog;
    if (catalog == null || catalog.countries.isEmpty) {
      final service = _bootstrapper;
      if (service is! AppFirstClientDataService) return null;
      final revision = _managedProfileRevision;
      try {
        catalog = await (service as AppFirstClientDataService)
            .fetchLocationsCatalog(hostPlatform: _appContext.hostPlatform)
            .timeout(const Duration(seconds: 3));
      } on Object {
        return null;
      }
      if (!_canOfferRoute || revision != _managedProfileRevision) return null;
    }
    final excluded = _activeAutomaticNodeExclusions();
    final unavailable = {for (final row in catalog.serverStatuses) if (!row.selectable) row.code};
    ClientLocationCountry? best;
    int? latency;
    for (final option in catalog.countries) {
      final code = option.code.toUpperCase();
      if (code == country || code == 'ZZ' || !RegExp(r'^[A-Z]{2}$').hasMatch(code)) continue;
      for (final city in option.cities) {
        if (unavailable.contains(city.code) || excluded.contains(city.code)) continue;
        final ping = city.latencyMs;
        if (best == null || ping != null && ping > 0 && (latency == null || ping < latency)) {
          best = option;
          latency = ping != null && ping > 0 ? ping : null;
        }
      }
    }
    if (best == null) return null;
    return _countryOffer(country, best.code, best.country);
  }

  _RouteAlternative _countryOffer(String country, String code, String name) {
    final current = _throughCountry(country, country);
    return _RouteAlternative(code.toUpperCase(), '', _throughCountry(code, name),
        'Не удалось подключиться через $current. Можно сменить страну до отключения VPN.');
  }

  Future<_RouteAlternative?> _alternativeFor(Object error) async {
    if (error is! BootstrapFailure || error.sessionRejected || !_canOfferRoute ||
        _temporaryRoute != null || error.statusCode == 401 || error.statusCode == 403 ||
        !(error.code == 'candidate_selection_exhausted' || error.code == 'candidate_country_unavailable' ||
            error.code == 'country_route_unavailable' || error.isUnavailableManagedCandidate)) return null;
    final inputs = _managedProfileCacheInputs;
    if (error is _CachedCountryUnavailable) {
      return _countryOffer(inputs.preferredCountryCode, error.availableCountry, error.availableCountry);
    }
    if (inputs.preferredCandidateRef.isEmpty) return _countryAlternative(inputs.preferredCountryCode);
    final catalog = error is _ManualRouteExhausted ? error.catalog : _transportCatalog;
    if (catalog == null) return null;
    final original = error is _ManualRouteExhausted ? error.original : inputs.manualRoute(catalog);
    if (inputs.whitelist.isNotEmpty) {
      final automatic = isAutomaticWhitelistPreference(inputs.preferredCandidateRef);
      if (!automatic && original == null) return null;
      final country = original?.countryCode ?? inputs.preferredCountryCode;
      final next = catalog.candidates.where((row) => row.usesWhitelistTransport &&
          row.profileRef != inputs.whitelist && (country.isEmpty || row.countryCode == country)).firstOrNull;
      if (next == null) return null;
      return _RouteAlternative(country, automatic ? automaticWhitelistPreference(next.profileRef) : next.candidateRef,
          _whitelistMethod(next.profileRef).name,
          'Выбранный способ сейчас недоступен. Можно сменить его до отключения VPN.');
    }
    if (original == null) return null;
    final eligible = catalog.candidates.where((row) =>
        row.countryCode == original.countryCode && row.warpMode == null && !row.usesWhitelistTransport &&
        (row.bridgeId == null) == (original.bridgeId == null) &&
        (row.protocol, row.transport, row.protection) !=
            (original.protocol, original.transport, original.protection));
    final next = eligible.where((row) => row.nodeCode == original.nodeCode).firstOrNull ?? eligible.firstOrNull;
    if (next == null) return null;
    String protocol(domain.TransportCandidate row) =>
        row.protocol == 'hysteria2' ? 'Hysteria2' : _locationCandidateProtocol(row);
    return _RouteAlternative(original.countryCode, next.candidateRef, protocol(next),
        '${protocol(original)} сейчас недоступен. Можно сменить протокол до отключения VPN.');
  }

  void _clearRouteAlternative() {
    _routeOffer = null;
    _pendingRebootNotice = false;
    if (_temporaryRoute != null) {
      _temporaryRoute = null;
      _managedProfileDirty = true;
    }
  }

  Future<void> _acceptAlternative(_RouteAlternative offer) async {
    if (!identical(offer, _routeOffer) || !_canOfferRoute || _runtimeBusy ||
        _activePhase != ConnectionPhase.actionRequired) return;
    _routeOffer = null;
    _temporaryRoute = offer;
    _managedProfileDirty = true;
    _cachedProfileFallbackGate.markUserChange();
    await connect();
  }
}
