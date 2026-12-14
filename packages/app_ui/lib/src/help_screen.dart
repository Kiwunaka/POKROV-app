import 'package:flutter/material.dart';

import 'brand.dart';
import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// «Помощь»: the connection check first, then quick topics for the AI
/// helper, a person, the report and the rarer tools.
class HelpScreen extends StatelessWidget {
  const HelpScreen({
    super.key,
    required this.phase,
    this.status,
    this.onTickets,
    this.onGuides,
    required this.onCheck,
    this.topics = const ['Не подключается', 'Медленно', 'Сайт не открывается'],
    this.onTopic,
    this.onAssistant,
    this.onHuman,
    this.onReport,
    this.onHistory,
    this.onFeedback,
  });

  final ConnectionPhase phase;
  final VoidCallback onCheck;
  final Widget? status;
  final VoidCallback? onTickets;
  final VoidCallback? onGuides;
  final List<String> topics;
  final ValueChanged<String>? onTopic;
  final VoidCallback? onAssistant;
  final VoidCallback? onHuman;
  final VoidCallback? onReport;
  final VoidCallback? onHistory;
  final VoidCallback? onFeedback;

  @override
  Widget build(BuildContext context) {
    final (status, hint) = switch (phase) {
      ConnectionPhase.on => ('Защита работает', 'Если сайт не открывается, проверь соединение на этом устройстве.'),
      ConnectionPhase.connecting => ('Подключаемся…', 'Результаты проверки появятся после подключения.'),
      ConnectionPhase.error => ('Нет подключения', 'Проверь, на каком шаге возникла проблема. Там же можно восстановить соединение.'),
      ConnectionPhase.off => ('Защита выключена', 'Включи защиту, чтобы проверить соединение на этом устройстве.'),
    };
    final rows = [
      if (onTickets != null) (Icons.forum_outlined, 'Мои обращения', 'Ответы, решённые вопросы и отправка без сети', onTickets),
      if (onAssistant != null) (Icons.chat_bubble_outline_rounded, 'Спросить помощника', 'ИИ подскажет, что проверить', onAssistant),
      if (onHuman != null) (Icons.support_agent_rounded, 'Позвать оператора', 'Напиши вопрос в чат поддержки', onHuman),
      if (onReport != null) (Icons.description_outlined, 'Открыть диагностику', 'Посмотри отчёт перед отправкой', onReport),
      if (onHistory != null) (Icons.history_rounded, 'История и скорость', 'Проверь скорость и последние подключения', onHistory),
      if (onFeedback != null) (Icons.lightbulb_outline_rounded, 'Предложить идею', 'Расскажи, что улучшить в POKROV', onFeedback),
    ];
    return PokrovPageColumns(
        leading: [
          Text('Помощь', style: pokrovTextStyle(context, PokrovText.title), textScaler: pokrovTitleScaler(context)),
          const SizedBox(height: 14),
          PokrovBanner(
            connected: phase == ConnectionPhase.on, warning: phase == ConnectionPhase.error,
            child: Container(
              padding: const EdgeInsets.all(18),
              decoration: const BoxDecoration(gradient: LinearGradient(
                begin: Alignment.topCenter, end: Alignment.bottomCenter,
                colors: [Color(0x65051311), Color(0x52051311), Color(0x00051311)],
                stops: [0, .66, 1],
              )),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  const PokrovMark(size: 28, color: Colors.white),
                  const SizedBox(width: 10),
                  Expanded(child: Text(status, style: const TextStyle(
                    fontFamily: pokrovDisplayFontFamily, fontSize: 17, fontWeight: FontWeight.w700,
                    height: 1.25, letterSpacing: -.3, color: Colors.white,
                  ))),
                ]),
                const SizedBox(height: 10),
                Text(hint, style: const TextStyle(
                  color: Colors.white, fontFamily: pokrovFontFamily, fontSize: 15, height: 1.4,
                )),
                const SizedBox(height: 16),
                FilledButton.icon(
                  key: const ValueKey('help-check-connection'),
                  onPressed: onCheck,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 50), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    backgroundColor: Colors.white, foregroundColor: PokrovColors.accentText,
                    textStyle: const TextStyle(fontFamily: pokrovFontFamily, fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                  icon: const Icon(Icons.monitor_heart_outlined, size: 22),
                  label: const Text('Проверить соединение', textAlign: TextAlign.center),
                ),
              ]),
            ),
          ),
          if (onGuides != null)
            TextButton.icon(onPressed: onGuides, icon: const Icon(Icons.menu_book_outlined),
              label: const Text('Пошаговая помощь')),
          if (this.status != null) this.status!,
          if (onTopic != null && topics.isNotEmpty) ...[
            const SectionLabel('Что случилось?'),
            Text('Выбери тему, чтобы задать вопрос помощнику.', style: pokrovTextStyle(context, PokrovText.body)),
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final topic in topics) ActionChip(
                label: Text(topic),
                materialTapTargetSize: MaterialTapTargetSize.padded,
                onPressed: () => onTopic!(topic),
              ),
            ]),
          ],
        ],
        trailing: [
          if (rows.isNotEmpty) ...[
            const SectionLabel('Поддержка и инструменты'),
            PokrovCard(child: Column(children: [
              for (final (i, row) in rows.indexed)
                PokrovEntryRow(icon: row.$1, title: row.$2, hint: row.$3, onTap: row.$4, divider: i < rows.length - 1),
            ])),
          ],
        ],
    );
  }
}
