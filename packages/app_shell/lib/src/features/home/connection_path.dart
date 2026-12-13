part of pokrov_app_shell;

class _ConnectionPath {
  const _ConnectionPath(this.summary, {this.hops = const [], this.detail});

  final String summary;
  final List<String> hops;
  final String? detail;
}

extension on _PokrovSeedShellState {
  _ConnectionPath? get _currentConnectionPath {
    final presentation = _connectionPresentation;
    final snapshot = presentation.experience.snapshot;
    if (!presentation.isVerified) {
      if (_connectionManager._canResumeWindowsGuard) return null;
      if (presentation.isDegraded)
        return _ConnectionPath(presentation.subtitle);
      if (presentation.showsTunnelActive) {
        return const _ConnectionPath('Проверяем выход в интернет…');
      }
      if (presentation.discMotionBusy)
        return _ConnectionPath(presentation.subtitle);
      if (_warpRuntimeConsent) {
        return _ConnectionPath(
            '${_connectionManager._connectionHelperLabel} настроен',
            detail: 'Можно использовать при следующем подключении.');
      }
      return null;
    }

    if (_connectionManager._smartAccessRouteProfile?.policy.vpnAvailable ==
            false &&
        snapshot?.effectiveProfileDigest ==
            _connectionManager._smartAccessRouteProfile?.digest) {
      return const _ConnectionPath('SmartDNS для выбранных сервисов',
          detail: 'Остальной трафик идёт напрямую.');
    }

    final helper =
        _warpRuntimeIsActive ? _connectionManager._activeHelperPath : null;
    final helperLabel =
        helper?.transport == WarpRuntimeTransport.psiphon ? 'Psiphon' : 'WARP';
    final helperIsExit =
        helper?.mode == 'warp_direct' || helper?.mode == 'warp_over_proxy';
    final usesPokrovServer = helper?.mode != 'warp_direct';
    final confirmed =
        _connectionManager.confirmedConnectionForDiagnostics(snapshot);
    final location = !helperIsExit && _activeNodeCode.isNotEmpty
        ? _locationLabelForNodeCode(_activeNodeCode,
            variantId: _activeVariantId)
        : '';
    final mode = _connectionManager._displayedRoute;
    final scope =
        (!_managedProfileDirty || _connectionManager.previousSettingsActive) && mode != null && mode != RouteMode.fullTunnel
            ? _routeModeShortLabel(mode)
            : null;
    if (helper == null && confirmed == null && location.isEmpty) {
      return _ConnectionPath('Выход через VPN подтверждён',
          hops: const ['Устройство', 'VPN', 'Интернет'], detail: scope);
    }
    final exit = helperIsExit
        ? 'WARP'
        : location.isNotEmpty
            ? 'POKROV · $location'
            : 'POKROV';
    return _ConnectionPath(
      helper == null
          ? 'Выход через $exit'
          : helperIsExit
              ? 'Выход через WARP'
              : '$helperLabel до сервера · $exit',
      hops: [
        'Устройство',
        if (helper != null && !helperIsExit) helperLabel,
        if (confirmed?.throughBridge == true) 'Входной узел',
        if (usesPokrovServer) 'Сервер POKROV',
        if (helperIsExit) helperLabel,
        'Интернет',
      ],
      detail: scope,
    );
  }
}

class _ConnectionPathCard extends StatelessWidget {
  const _ConnectionPathCard({required this.path});

  final _ConnectionPath path;

  @override
  Widget build(BuildContext context) {
    final palette = PokrovPalette.of(context);
    final caption = ui.pokrovTextStyle(context, ui.PokrovText.body)
        .copyWith(fontSize: 14, fontWeight: FontWeight.w500);
    return Container(
      key: const ValueKey('connection-path-details'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border.all(color: palette.line),
        borderRadius: PokrovRadii.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(path.summary, style: ui.pokrovTextStyle(context, ui.PokrovText.rowTitle)),
          if (path.hops.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (index, label) in path.hops.indexed)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (index != 0) ...[
                        Icon(Icons.arrow_forward_rounded,
                            size: 14, color: caption.color),
                        const SizedBox(width: 6),
                      ],
                      Flexible(child: Text(label, style: caption)),
                    ],
                  ),
              ],
            ),
          ],
          if (path.detail case final detail?) ...[
            const SizedBox(height: 6),
            Text(detail, style: caption),
          ],
        ],
      ),
    );
  }
}
