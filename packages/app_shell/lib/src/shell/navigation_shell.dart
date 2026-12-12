part of pokrov_app_shell;

class _DesktopShell extends StatelessWidget {
  const _DesktopShell({
    required this.selectedIndex,
    required this.tabIndex,
    required this.sectionBuilders,
    required this.onSelected,
    required this.onClosePage,
    required this.access,
    required this.onNotifications,
    required this.unread,
  });

  final int selectedIndex;
  final int tabIndex;
  final List<WidgetBuilder> sectionBuilders;
  final ValueChanged<int> onSelected;
  final VoidCallback onClosePage;
  final String access;
  final VoidCallback onNotifications;
  final int unread;

  @override
  Widget build(BuildContext context) {
    final subpage = selectedIndex >= SeedTab.locations.index;
    // Keep the dashboard mounted while the country picker occupies its side pane.
    final visible = selectedIndex == SeedTab.locations.index && tabIndex == 0 ? 0 : selectedIndex;
    return PopScope(
      canPop: !subpage,
      onPopInvokedWithResult: (popped, _) { if (!popped) onClosePage(); },
      child: CallbackShortcuts(
        bindings: {if (subpage) const SingleActivator(LogicalKeyboardKey.escape): onClosePage},
        child: LayoutBuilder(builder: (context, size) {
          final collapsed = size.maxWidth < 1120 || MediaQuery.textScalerOf(context).scale(16) > 20;
          final compact = size.maxWidth < 610;
          return Center(child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1780),
            child: Column(children: [
              Expanded(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (!compact) Material(
                  color: ui.pokrovColor(context, ui.PokrovColors.surface),
                  child: PokrovDesktopSidebar(
                    collapsed: collapsed, selectedIndex: tabIndex, onSelected: onSelected,
                    destinations: [
                      for (final (tab, label, icon, active) in ui.pokrovTabs)
                        PokrovSidebarDestination(itemKey: ValueKey('nav-${tab.name}'),
                          label: label, icon: icon, selectedIcon: active),
                    ],
                    footer: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      const Divider(),
                      TextButton(
                        onPressed: onNotifications,
                        style: TextButton.styleFrom(padding: const EdgeInsets.all(8)),
                        child: Tooltip(message: 'Уведомления', child: Row(
                          mainAxisAlignment: collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
                          children: [
                            Badge.count(count: unread, isLabelVisible: unread > 0,
                              child: const Icon(Icons.notifications_none_rounded)),
                            if (!collapsed) const Expanded(child: Padding(
                              padding: EdgeInsets.only(left: 12), child: Text('Уведомления'))),
                          ],
                        )),
                      ),
                      TextButton(
                        onPressed: () => onSelected(SeedTab.access.index),
                        style: TextButton.styleFrom(padding: const EdgeInsets.all(8)),
                        child: Tooltip(message: 'Мой аккаунт · $access', child: Row(
                          mainAxisAlignment: collapsed ? MainAxisAlignment.center : MainAxisAlignment.start,
                          children: [
                            const Icon(Icons.person_outline_rounded),
                            if (!collapsed) Expanded(child: Padding(padding: const EdgeInsets.only(left: 12),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                const Text('Мой аккаунт'),
                                Text(access, style: ui.pokrovTextStyle(context, ui.PokrovText.caption)),
                              ]))),
                          ],
                        )),
                      ),
                    ]),
                  ),
                ),
                Expanded(key: const ValueKey('desktop-content'), child: _TabTransition(
                  index: visible,
                  child: _LazyIndexedStack(index: visible, builders: sectionBuilders),
                )),
              ])),
              if (compact) ui.PokrovTabBar(current: ui.PokrovTab.values[tabIndex],
                onSelect: (tab) => onSelected(tab.index)),
            ]),
          ));
        }),
      ),
    );
  }
}

class _MobileShell extends StatelessWidget {
  const _MobileShell({required this.selectedIndex, required this.tabIndex,
    required this.sectionBuilders, required this.onSelected, required this.onClosePage});

  final int selectedIndex;

  /// Highlighted tab; a page (country, route) keeps the tab it came from.
  final int tabIndex;
  final List<WidgetBuilder> sectionBuilders;
  final ValueChanged<int> onSelected;
  final VoidCallback onClosePage;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: selectedIndex < SeedTab.locations.index,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) onClosePage();
    },
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Stack(children: [
          Positioned.fill(child: _TabTransition(
            index: selectedIndex,
            child: _LazyIndexedStack(index: selectedIndex, builders: sectionBuilders),
          )),
          if (!pokrovPrivateClient) Align(alignment: Alignment.bottomCenter, child: ui.PokrovTabBar(
            current: ui.PokrovTab.values[tabIndex],
            onSelect: (tab) {
              if (tab.index == selectedIndex) return;
              PokrovHaptics.tap();
              onSelected(tab.index);
            },
          )),
        ]),
      ),
    ),
  );
}

/// Calm cross-tab transition: fades 0.92 -> 1 over [_MotionTokens.short]
/// while the content drifts 8px in from the side of travel (vertically for
/// the desktop sidebar), confirming the spatial model of the navigation.
/// The wrapped [_LazyIndexedStack] keeps every opened tab alive and reduced
/// motion switches instantly.
class _TabTransition extends StatefulWidget {
  const _TabTransition({
    required this.index,
    required this.child,
  }) : super(key: const ValueKey('tab-transition-motion'));

  final int index;
  final Widget child;


  @override
  State<_TabTransition> createState() => _TabTransitionState();
}

class _TabTransitionState extends State<_TabTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _MotionTokens.short,
    value: 1,
  );

  /// +1 when moving to a later tab, -1 for an earlier one: the new content
  /// enters from the direction of travel.
  double _direction = 1;

  @override
  void didUpdateWidget(covariant _TabTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) {
      return;
    }
    _direction = widget.index > oldWidget.index ? 1 : -1;
    if (_MotionScope.of(context).disableAnimations) {
      _controller.value = 1;
    } else {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final progress = _MotionScope.of(context).disableAnimations
            ? 1.0
            : _MotionTokens.emphasized.transform(_controller.value);
        // Hard-capped at 8px: any more and the fade-dominant transition
        // starts reading as a carousel.
        final drift = (1 - progress) * 8 * _direction;
        return Opacity(
          opacity: 0.92 + 0.08 * progress,
          child: Transform.translate(
            offset: Offset(drift, 0),
            child: child,
          ),
        );
      },
    );
  }
}

class _LazyIndexedStack extends StatefulWidget {
  const _LazyIndexedStack({
    required this.index,
    required this.builders,
  }) : super(key: const ValueKey('lazy-indexed-stack'));

  final int index;
  final List<WidgetBuilder> builders;

  @override
  State<_LazyIndexedStack> createState() => _LazyIndexedStackState();
}

class _LazyIndexedStackState extends State<_LazyIndexedStack> {
  late List<Widget?> _children;

  @override
  void initState() {
    super.initState();
    _children = List<Widget?>.filled(widget.builders.length, null);
  }

  @override
  void didUpdateWidget(_LazyIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.builders.length != widget.builders.length) {
      final previous = _children;
      _children = List<Widget?>.generate(
        widget.builders.length,
        (index) => index < previous.length ? previous[index] : null,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep inactive widget configurations stable. Activation uses the latest
    // builder so account and runtime changes are visible before the tab paints.
    for (final entry in widget.builders.indexed) {
      if (entry.$1 == widget.index) {
        _children[entry.$1] = entry.$2(context);
      }
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        for (final entry in _children.indexed)
          Offstage(
            offstage: entry.$1 != widget.index,
            child: ExcludeFocus(excluding: entry.$1 != widget.index, child: TickerMode(
              enabled: entry.$1 == widget.index,
              child: RepaintBoundary(
                child: entry.$2 ?? const SizedBox.shrink(),
              ),
            )),
          ),
      ],
    );
  }
}

class _BrandMark extends PokrovBrandMark {
  const _BrandMark({
    required double size,
    double opacity = 1,
  }) : super(
          size: size,
          opacity: opacity,
          assetName: _pokrovBrandMarkAsset,
        );
}
