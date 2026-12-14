import 'package:flutter/material.dart';

import 'brand.dart';
import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// «Доступ»: how much access is left, the next useful step, devices and
/// codes, then bonuses and sharing. Every row says what it is for.
class AccessScreen extends StatelessWidget {
  const AccessScreen({
    super.key,
    required this.data,
    required this.onRenew,
    this.accessActionLabel = 'Продлить',
    this.steps = const <NextStepTip>[],
    this.onStep,
    this.onDevices,
    this.onAddDevice,
    this.onInviteFamily,
    this.onActivate,
    this.onAccount,
    this.onGuide,
    this.onBonuses,
    this.onTelegramProxy,
    this.onShare,
    this.devicePanel,
    this.adSlot,
  });

  final AccessViewData data;
  final VoidCallback onRenew;
  final String accessActionLabel;
  final List<NextStepTip> steps;
  final ValueChanged<int>? onStep;
  final VoidCallback? onDevices;
  final VoidCallback? onAddDevice;
  final VoidCallback? onInviteFamily;
  final VoidCallback? onActivate;
  final VoidCallback? onAccount;
  final VoidCallback? onGuide;
  final VoidCallback? onBonuses;
  final VoidCallback? onTelegramProxy;
  final VoidCallback? onShare;
  final Widget? adSlot;
  final Widget? devicePanel;

  @override
  Widget build(BuildContext context) {
    final family = [
      if (onInviteFamily != null)
        (Icons.group_add_outlined, 'Пригласить близкого', 'Выделить свободное место без передачи кода входа', onInviteFamily),
    ];
    final device = [
      if (onDevices != null) (Icons.devices_rounded, 'Устройства', 'Где ты вошёл в POKROV', onDevices),
      if (onAddDevice != null) (Icons.add_to_home_screen_rounded,
          family.isEmpty ? 'Добавить устройство' : 'Добавить своё устройство', 'Получить код для входа на другом устройстве', onAddDevice),
      ...family,
    ];
    final account = [
      if (onActivate != null) (Icons.key_rounded, 'Ввести код', '«Код для входа» или «Код активации»', onActivate),
      if (onAccount != null) (Icons.alternate_email_rounded, 'Telegram и почта', 'Привязать аккаунт или получить резервный код', onAccount),
    ];
    final more = [
      if (onBonuses != null) (Icons.card_giftcard_rounded, 'Бонусы и друзья', 'Дополнительные дни к доступу', onBonuses),
      if (onTelegramProxy != null) (Icons.send_rounded, 'Telegram-прокси', 'Бесплатно ускоряет Telegram', onTelegramProxy),
      if (onShare != null) (Icons.ios_share_rounded, 'Поделиться приложением', 'Отправить POKROV другу', onShare),
    ];
    Widget group(List<(IconData, String, String, VoidCallback?)> rows) => PokrovCard(
      child: Column(children: [
        for (final (i, row) in rows.indexed) PokrovEntryRow(
          icon: row.$1, title: row.$2, hint: row.$3, onTap: row.$4,
          value: row.$2 == 'Бонусы и друзья' && data.bonuses.isNotEmpty ? data.bonuses
              : row.$2 == 'Telegram и почта' && data.accountLinked.isNotEmpty ? data.accountLinked : null,
          divider: i < rows.length - 1,
        ),
      ]),
    );
    return PokrovPageColumns(
        leading: [
          Row(children: [
            Expanded(child: Text('Доступ', style: pokrovTextStyle(context, PokrovText.title), textScaler: pokrovTitleScaler(context))),
            if (onGuide != null) IconButton(onPressed: onGuide, tooltip: 'Как войти на другом устройстве',
              icon: const Icon(Icons.help_outline_rounded)),
          ]),
          SizedBox(height: 12),
          _AccessCard(data: data, onRenew: onRenew, actionLabel: accessActionLabel),
          if (adSlot != null) Padding(padding: const EdgeInsets.only(top: 12), child: adSlot!),
          if (steps.isNotEmpty) ...[
            SectionLabel('Твой следующий шаг'),
            PokrovCard(child: Column(children: [
              for (final (i, step) in steps.indexed) PokrovEntryRow(
                icon: step.icon, title: step.title, hint: step.text,
                onTap: onStep == null ? null : () => onStep!(i), divider: i < steps.length - 1,
              ),
            ])),
          ],
        ],
        trailing: [
          if (device.isNotEmpty || account.isNotEmpty) ...[SectionLabel('Устройства и вход'), group([...device, ...account])],
          if (more.isNotEmpty) ...[SectionLabel('Ещё'), group(more)],
        ],
        wideLeading: [
          if (devicePanel != null) ...[
            if (account.isNotEmpty) ...[const SectionLabel('Аккаунт'), group(account)],
            if (more.isNotEmpty) ...[const SectionLabel('Ещё'), group(more)],
          ],
        ],
        wideTrailing: devicePanel == null ? null : [
          if (family.isNotEmpty) ...[group(family), const SizedBox(height: 12)],
          devicePanel!,
        ],
    );
  }
}

class _AccessCard extends StatelessWidget {
  const _AccessCard({required this.data, required this.onRenew, required this.actionLabel});

  final AccessViewData data;
  final VoidCallback onRenew;
  final String actionLabel;

  @override
  Widget build(BuildContext context) => PokrovBanner(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const PokrovMark(size: 26, color: Colors.white),
            const SizedBox(width: 8),
            Expanded(child: Text(data.accessBadge, style: const TextStyle(
              fontFamily: pokrovFontFamily, fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white,
            ))),
          ]),
          const SizedBox(height: 8),
          Text(data.accessTitle, style: const TextStyle(
            fontFamily: pokrovDisplayFontFamily, fontSize: 20, fontWeight: FontWeight.w700,
            height: 1.24, letterSpacing: -.4, color: Colors.white,
          )),
          if (data.accessDetail.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(data.accessDetail, style: const TextStyle(
              fontFamily: pokrovFontFamily, fontSize: 14, fontWeight: FontWeight.w500, height: 1.4, color: Colors.white,
            )),
          ],
          if (data.accessProgress != null) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: data.accessProgress,
              minHeight: 5,
              borderRadius: BorderRadius.circular(8),
              backgroundColor: Colors.white24,
              color: Colors.white,
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: onRenew,
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white, foregroundColor: const Color(0xff004832),
              minimumSize: const Size(0, 48),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              textStyle: const TextStyle(fontFamily: pokrovFontFamily, fontSize: 15, fontWeight: FontWeight.w700),
            ),
            child: Text(actionLabel, textAlign: TextAlign.center),
          ),
        ],
      ),
    ),
  );
}
