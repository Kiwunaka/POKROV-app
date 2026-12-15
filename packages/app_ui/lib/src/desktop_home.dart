part of 'home_screen.dart';

class _DesktopHome extends StatelessWidget {
  const _DesktopHome({required this.home});
  final HomeScreen home;

  @override
  Widget build(BuildContext context) {
    final data = home.data;
    final scale = MediaQuery.textScalerOf(context).scale(16);
    return LayoutBuilder(builder: (context, size) {
      final split = size.maxWidth >= (scale > 22 ? 1040 : 830);
      final side = split ? (size.maxWidth * 0.335).clamp(324.0, 414.0) : size.maxWidth;
      final compact = MediaQuery.sizeOf(context).width < 610;
      final sidebarHidesDays = !compact && (MediaQuery.sizeOf(context).width < 1120 || scale > 20);
      final padding = size.maxWidth > 960 ? 24.0 : 16.0;
      final showSide = split || home.locationsOpen;
      final shortcuts = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!home.locationsOpen && home.locations != null) home.locations!,
        const Divider(height: 34),
        _QuickActions(home: home),
      ]);
      return Stack(fit: StackFit.expand, children: [
        Padding(
          padding: EdgeInsets.only(right: split ? side : 0),
          child: Visibility(
            visible: !home.locationsOpen || split,
            maintainState: true,
            child: ListView(
              key: const PageStorageKey('desktop-connection'),
              primary: false,
              padding: EdgeInsets.all(padding),
              children: [
                if (compact) Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: _Header(accessBadge: data.accessBadge, onAccess: home.onOpenAccess,
                    onNotifications: home.onNotifications, unread: data.notificationsUnread)),
                _ConnectionBanner(home: home),
                if (sidebarHidesDays && home.onOpenAccess != null)
                  Row(children: [
                    Expanded(child: home._autoBypass ?? const SizedBox.shrink()),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 188),
                      child: TextButton.icon(
                        onPressed: home.onOpenAccess,
                        icon: const Icon(Icons.calendar_today_outlined, size: 17),
                        label: Text(data.accessBadge),
                      ),
                    ),
                  ])
                else if (home._autoBypass case final toggle?) toggle,
                if (home.trialReminder case final reminder?) reminder,
                if (home.pendingChanges case final pending?) pending,
                if (home.noticeBanner case final notice?) notice,
                if (data.phase == ConnectionPhase.error && home.showErrorCard)
                  _HomeProblem(home: home),
                if (home.statistics case final stats?) stats,
                if (home.connectionPath case final path?) ...[
                  const SizedBox(height: 14), path,
                ],
                if (!split && !home.locationsOpen) shortcuts,
                if (data.tip != null && home.onTip != null)
                  _TipCard(tip: data.tip!, onTap: home.onTip),
                if (data.showAdSlot && home.adSlot != null) home.adSlot!,
              ],
            ),
          ),
        ),
        if (showSide) Align(
          alignment: Alignment.centerRight,
          child: SizedBox(width: side, height: double.infinity, child: Material(
            color: pokrovColor(context, PokrovColors.surface),
            child: _SidePane(
              picker: home.locationsOpen ? home.locations : null,
              shortcuts: home.locationsOpen ? null : ListView(
                    key: const PageStorageKey('desktop-actions'),
                    primary: false,
                    padding: EdgeInsets.symmetric(horizontal: side < 352 ? 14 : 22, vertical: 18),
                    children: [shortcuts],
                  ),
            ),
          )),
        ),
      ]);
    });
  }
}

/// Keep the opener and the country search mounted across panel switches.
/// Only the visible pane receives new data, input and animation ticks.
class _SidePane extends StatefulWidget {
  const _SidePane({this.picker, this.shortcuts});
  final Widget? picker;
  final Widget? shortcuts;

  @override
  State<_SidePane> createState() => _SidePaneState();
}

class _SidePaneState extends State<_SidePane> {
  final _pickerFocus = FocusScopeNode();
  Widget? _picker;
  Widget? _shortcuts;

  @override
  void didUpdateWidget(_SidePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.picker != null && oldWidget.picker == null && _picker != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.picker != null) _pickerFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _pickerFocus.dispose();
    super.dispose();
  }

  Widget _pane(Widget? child, bool active) => Offstage(
    offstage: !active,
    child: ExcludeFocus(excluding: !active, child: TickerMode(
      enabled: active, child: RepaintBoundary(child: child),
    )),
  );

  @override
  Widget build(BuildContext context) {
    final open = widget.picker != null;
    if (open) {
      _picker = FocusScope(node: _pickerFocus, autofocus: true, child: widget.picker!);
    } else {
      _shortcuts = widget.shortcuts;
    }
    return Stack(fit: StackFit.expand, children: [
      _pane(_shortcuts, !open),
      _pane(_picker, open),
    ]);
  }
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.home});
  final HomeScreen home;

  @override
  Widget build(BuildContext context) {
    final tiles = home.data.tiles;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text('Быстрые действия', style: pokrovTextStyle(context, PokrovText.heading)
          .copyWith(fontSize: 17), textScaler: pokrovTitleScaler(context))),
        if (home.onEditTiles != null)
          IconButton(key: const ValueKey('home-edit-tiles'), tooltip: 'Изменить виджеты',
            icon: const Icon(Icons.tune_rounded), onPressed: home.onEditTiles),
      ]),
      if (tiles.isNotEmpty) PokrovCard(
        color: home.desktop ? PokrovColors.canvas : PokrovColors.surface,
        borderColor: home.desktop ? PokrovColors.canvas : PokrovColors.line,
        padding: EdgeInsets.symmetric(horizontal: home.desktop ? 0 : 14),
        child: Column(children: [
          for (final (index, tile) in tiles.indexed) PokrovEntryRow(
            key: ValueKey('home-tile-${tile.id}'), title: tile.title, icon: tile.icon, hint: tile.value,
            toggled: tile.toggled, onTap: tile.onTap, divider: index < tiles.length - 1),
        ]),
      ),
    ]);
  }
}

class _HomeProblem extends StatelessWidget {
  const _HomeProblem({required this.home});
  final HomeScreen home;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 14),
    child: WarnCard(
      title: home.data.errorTitle,
      body: home.data.errorMessage ?? 'Проверь интернет или выбери другую страну.',
      actions: [
        if (home.routeAlternative case final offer?)
          FilledButton(onPressed: offer.onTap, child: Text(offer.label, textAlign: TextAlign.center)),
        if (home.onRepair != null) _SmallButton(label: 'Проверить и восстановить', onTap: home.onRepair),
        if (home.onHelp != null) _SmallButton(label: 'Помощь', onTap: home.onHelp),
      ],
    ),
  );
}

/// Only a verified connection can reach the on state. The action and
/// the current state are separate targets, including for a screen reader.
class _ConnectionBanner extends StatelessWidget {
  const _ConnectionBanner({required this.home});
  final HomeScreen home;

  @override
  Widget build(BuildContext context) {
    final data = home.data;
    final phase = data.phase;
    final verified = phase == ConnectionPhase.on;
    final status = home._connectionStatus;
    final label = home._countryLabel;
    return LayoutBuilder(builder: (context, size) {
      final compact = size.maxWidth < 480;
      final enlarged = MediaQuery.textScalerOf(context).scale(16) > 24;
      final stacked = size.maxWidth < 310 || (enlarged && size.maxWidth < 520);
      final titleSize = compact ? 24.0 : size.maxWidth > 640 ? 40.0 : 32.0;
      final diameter = stacked ? 132.0 : compact ? 106.0 : size.maxWidth > 620 ? 146.0 : 130.0;
      final action = PokrovConnectButton(
        key: const ValueKey('connect-action'),
        phase: phase,
        label: data.actionLabel,
        diameter: diameter,
        onPressed: home.onToggle,
        onBanner: true,
      );
      final title = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Semantics(liveRegion: true, child: Tooltip(
          message: 'Сведения о подключении',
          child: InkWell(
            key: const ValueKey('home-status'),
            borderRadius: BorderRadius.circular(12), onTap: home.onOpenStatus,
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 5), child: Text(
              status, textScaler: pokrovTitleScaler(context),
              style: TextStyle(color: Colors.white, fontSize: titleSize, letterSpacing: -0.8,
                height: 1.09, fontWeight: FontWeight.w800))),
          ),
        )),
        const SizedBox(height: 10),
        OutlinedButton(
          key: const ValueKey('home-country-picker'),
          onPressed: home.onLocations,
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white, backgroundColor: const Color(0x30294139),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            side: const BorderSide(color: Colors.white54),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            minimumSize: const Size(48, 48)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (!compact || stacked) ...[
              if (home.countryCode.isNotEmpty && !home.dnsOnly)
                FlagTile(code: home.countryCode, size: 25)
              else Icon(label == 'Авто' ? Icons.bolt_rounded : Icons.language_rounded, size: 20),
              const SizedBox(width: 8),
            ],
            Flexible(child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16))),
            const SizedBox(width: 4), const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
          ]),
        ),
        if (home.routeLabel.isNotEmpty) TextButton(
          onPressed: home.onRoute, style: TextButton.styleFrom(
            foregroundColor: Colors.white, padding: EdgeInsets.zero, alignment: Alignment.centerLeft,
            textStyle: const TextStyle(fontFamily: pokrovFontFamily, fontSize: 14, fontWeight: FontWeight.w600)),
          child: Text(home.dnsOnly ? 'Только DNS · трафик идёт напрямую' : home.routeLabel),
        ),
      ]);
      return PokrovBanner(
        warning: phase == ConnectionPhase.error, connected: verified,
        child: Padding(
          padding: EdgeInsets.fromLTRB(compact ? 17 : 28, compact ? 13 : 26,
              compact ? 11 : 26, compact ? 8 : 20),
          child: stacked ? Column(children: [title, action])
            : Row(children: [Expanded(child: title), const SizedBox(width: 6), action]),
        ),
      );
    });
  }
}
