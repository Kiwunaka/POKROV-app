import 'package:flutter/material.dart';

import 'brand.dart';
import 'connect_button.dart';
import 'models.dart';
import 'season.dart';
import 'tokens.dart';
import 'widgets.dart';

part 'desktop_home.dart';

/// The same verified connection state drives both dashboard layouts.
class HomeScreen extends StatelessWidget {
  const HomeScreen({
    super.key,
    required this.data,
    required this.onToggle,
    this.onOpenStatus,
    this.onAutoWhitelistChanged,
    this.onOpenAccess,
    this.onNotifications,
    this.onEditTiles,
    this.onTip,
    this.onHelp,
    this.onRepair,
    this.routeAlternative,
    this.trialReminder,
    this.desktop = false,
    this.dnsOnly = false,
    this.locations,
    this.locationsOpen = false,
    this.routeLabel = '',
    this.countryCode = '',
    this.onLocations,
    this.onRoute,
    this.statistics,
    this.pendingChanges,
    this.showErrorCard = true,
    this.connectionPath,
    this.noticeBanner,
    this.adSlot,
  });

  final HomeViewData data;
  final bool desktop;
  final bool dnsOnly;
  final Widget? locations;
  final bool locationsOpen;
  final String routeLabel;
  final String countryCode;
  final VoidCallback? onLocations;
  final VoidCallback? onRoute;
  final Widget? statistics;
  final Widget? pendingChanges;
  final bool showErrorCard;
  final VoidCallback? onToggle;
  final VoidCallback? onOpenStatus;
  final ValueChanged<bool>? onAutoWhitelistChanged;
  final VoidCallback? onOpenAccess;
  final VoidCallback? onNotifications;
  final VoidCallback? onEditTiles;
  final VoidCallback? onTip;
  final VoidCallback? onHelp;
  final VoidCallback? onRepair;
  final ({String label, VoidCallback onTap})? routeAlternative;
  final Widget? trialReminder;
  final Widget? connectionPath;
  final Widget? noticeBanner;
  final Widget? adSlot;

  Widget? get _autoBypass => data.autoWhitelistEnabled == null ? null : CheckboxListTile(
    key: const ValueKey('home-auto-whitelist'),
    title: const Text('Автоматический обход'),
    value: data.autoWhitelistEnabled,
    onChanged: onAutoWhitelistChanged == null ? null : (value) => onAutoWhitelistChanged!(value!),
    controlAffinity: ListTileControlAffinity.leading,
    contentPadding: EdgeInsets.zero,
  );

  String get _connectionStatus => switch (data.phase) {
    ConnectionPhase.on => dnsOnly ? 'SmartDNS включён' : 'VPN подключён',
    ConnectionPhase.off => 'VPN выключен',
    ConnectionPhase.connecting => data.statusLabel ?? 'Подключаемся…',
    ConnectionPhase.error => data.statusLabel ?? 'VPN не подключён',
  };

  String get _countryLabel => dnsOnly ? 'Выбрать страну'
      : data.connectedCountry == 'Автоматически' || data.connectedCountry.isEmpty
          ? 'Авто' : data.connectedCountry;

  @override
  Widget build(BuildContext context) {
    final error = data.phase == ConnectionPhase.error;
    if (desktop) return _DesktopHome(home: this);
    return PokrovSeasonBackdrop(phase: data.phase, child: SafeArea(
      bottom: false,
      child: ListView(
        key: const PageStorageKey('mobile-connection'),
        padding: const EdgeInsets.fromLTRB(14, 4, 14, 24),
        children: [
          _Header(accessBadge: data.accessBadge, onAccess: onOpenAccess, onNotifications: onNotifications, unread: data.notificationsUnread),
          const SizedBox(height: 8),
          _MobileProtection(home: this),
          if (_autoBypass case final toggle?) toggle,
          if (trialReminder case final reminder?) reminder,
          if (pendingChanges != null) pendingChanges!,
          if (error && showErrorCard) ...[
            _HomeProblem(home: this),
            const SizedBox(height: 12),
          ],
          if (statistics != null) statistics!,
          if (noticeBanner case final banner?) ...[const SizedBox(height: 8), banner],
          if (data.tiles.isNotEmpty || onEditTiles != null) _QuickActions(home: this),
          if (connectionPath case final path?) ...[const SizedBox(height: 10), path],
          if (!error && data.tip != null && onTip != null) ...[
            const SizedBox(height: 12),
            _TipCard(tip: data.tip!, onTap: onTip),
          ],
          if (!error && data.showAdSlot && adSlot != null) ...[const SizedBox(height: 10), adSlot!],
        ],
      ),
    ));
  }
}

class _MobileProtection extends StatelessWidget {
  const _MobileProtection({required this.home});
  final HomeScreen home;

  @override
  Widget build(BuildContext context) {
    final data = home.data;
    final connected = data.phase == ConnectionPhase.on;
    final small = MediaQuery.sizeOf(context).height <= 720;
    final status = home._connectionStatus;
    final country = home._countryLabel;
    return PokrovBanner(
      connected: connected, warning: data.phase == ConnectionPhase.error,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, small ? 2 : 8, 12, small ? 10 : 16),
        child: Column(children: [
          Semantics(
            liveRegion: true, button: home.onOpenStatus != null,
            label: 'Состояние защиты: $status', onTap: home.onOpenStatus, excludeSemantics: true,
            child: InkWell(
              key: const ValueKey('home-status'), onTap: home.onOpenStatus,
              borderRadius: BorderRadius.circular(14),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Center(child: Text(status, textAlign: TextAlign.center, textScaler: pokrovTitleScaler(context),
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: small ? 23 : 26,
                    letterSpacing: -.7, height: 1.12, color: Colors.white))),
              ),
            ),
          ),
          PokrovConnectButton(
            key: const ValueKey('connect-action'), phase: data.phase, label: data.actionLabel,
            diameter: small ? 118 : 156, onPressed: home.onToggle, onBanner: true,
          ),
          if (home.onLocations != null) FilledButton(
            key: const ValueKey('home-country-picker'),
            onPressed: home.onLocations,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xd504382a), foregroundColor: Colors.white,
              minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Colors.white24)),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (home.countryCode.isNotEmpty && !home.dnsOnly)
                FlagTile(code: home.countryCode, size: 25)
              else Icon(country == 'Авто' ? Icons.bolt_rounded : Icons.language_rounded, size: 21),
              const SizedBox(width: 8),
              Flexible(child: Text(country, textAlign: TextAlign.center, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
              const SizedBox(width: 6),
              const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
            ]),
          ),
          if (home.dnsOnly) const Padding(padding: EdgeInsets.only(top: 6),
            child: Text('Трафик идёт напрямую', style: TextStyle(color: Colors.white))),
        ]),
      ),
    );
  }
}
class _Header extends StatelessWidget {
  const _Header({required this.accessBadge, required this.onAccess, this.onNotifications, this.unread = 0});

  final String accessBadge;
  final VoidCallback? onAccess;
  final VoidCallback? onNotifications;
  final int unread;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        // Large text keeps the mark and gives the room to the actions.
        Expanded(child: Align(alignment: Alignment.centerLeft,
          child: MediaQuery.textScalerOf(context).scale(16) > 24 ? PokrovMark(size: 34) : PokrovWordmark())),
        if (onNotifications != null) IconButton(
          key: ValueKey('home-notifications-action'),
          onPressed: onNotifications,
          tooltip: unread > 0 ? 'Уведомления · $unread' : 'Уведомления',
          icon: Badge(isLabelVisible: unread > 0, label: Text('$unread'), child: Icon(Icons.notifications_none_rounded, color: pokrovColor(context, PokrovColors.ink))),
        ),
        if (onAccess != null) ConstrainedBox(
          constraints: BoxConstraints(maxWidth: (MediaQuery.sizeOf(context).width * .49).clamp(128.0, 208.0)),
          child: OutlinedButton(
          onPressed: onAccess,
          style: OutlinedButton.styleFrom(
            foregroundColor: pokrovColor(context, PokrovColors.accentDeep),
            backgroundColor: pokrovColor(context, PokrovColors.accentSoft),
            side: BorderSide.none,
            shape: StadiumBorder(),
            padding: EdgeInsets.only(left: 14, right: 8),
            minimumSize: Size(0, 48),
            textStyle: TextStyle(fontFamily: pokrovFontFamily, fontSize: 14, fontWeight: FontWeight.w700),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [Flexible(child: Text(accessBadge, textAlign: TextAlign.center)), Icon(Icons.chevron_right_rounded, size: 18)],
          ),
        )),
      ],
    );
  }
}


class _TipCard extends StatelessWidget {
  const _TipCard({required this.tip, this.onTap});

  final NextStepTip tip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: pokrovColor(context, PokrovColors.surface),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22), side: BorderSide(color: pokrovColor(context, PokrovColors.line))),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.all(14),
          child: Row(
            children: [
              IconSquare(icon: tip.icon),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('СЛЕДУЮЩИЙ ШАГ', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 0.4, color: pokrovColor(context, PokrovColors.accent))),
                    Text(tip.title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    Text(tip.text, style: TextStyle(fontSize: 13, color: pokrovColor(context, PokrovColors.soft))),
                  ],
                ),
              ),
              Icon(Icons.chevron_right_rounded, color: pokrovColor(context, PokrovColors.faint)),
            ],
          ),
        ),
      ),
    );
  }
}

class _SmallButton extends StatelessWidget {
  const _SmallButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          backgroundColor: pokrovColor(context, PokrovColors.surface),
          foregroundColor: pokrovColor(context, PokrovColors.ink),
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 8),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          textStyle: TextStyle(fontFamily: pokrovFontFamily, fontSize: 15, fontWeight: FontWeight.w700),
        ),
        child: Text(label, textAlign: TextAlign.center),
      ),
    );
  }
}
