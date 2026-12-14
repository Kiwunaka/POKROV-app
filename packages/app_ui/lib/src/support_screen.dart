import 'package:flutter/material.dart';

import 'brand.dart';
import 'models.dart';
import 'tokens.dart';
import 'widgets.dart';

/// «Помощь»: quick topics, the AI answer split into «Коротко» and «Что
/// сделать», a visible way to reach a person and one composer.
class SupportScreen extends StatefulWidget {
  const SupportScreen({super.key, required this.data, required this.onSend, required this.onBack,
    this.onTopic, this.onHuman, this.onAnswerAction, this.onRetry, this.onAssistant,
    this.retryLabel = 'Загрузить переписку', this.sendLabel = 'Отправить', this.onRemoveReport, this.onDraftChanged,
    this.onReport, this.onFeedback, this.composer, this.composerFocus, this.scrollController, this.adSlot,
    this.threadActions, this.hideComposer = false, this.onTickets, this.onNewQuestion});

  final SupportViewData data;
  final ValueChanged<String> onSend;
  final VoidCallback onBack;
  final ValueChanged<String>? onTopic;
  final VoidCallback? onHuman;
  final ValueChanged<String>? onAnswerAction;
  final VoidCallback? onRetry;
  final String retryLabel;
  final String sendLabel;
  final VoidCallback? onRemoveReport;
  final ValueChanged<String>? onDraftChanged;
  final VoidCallback? onAssistant;
  final VoidCallback? onReport;
  final VoidCallback? onFeedback;
  final TextEditingController? composer;
  final FocusNode? composerFocus;
  final ScrollController? scrollController;
  final Widget? adSlot;
  final Widget? threadActions;
  final bool hideComposer;
  final VoidCallback? onTickets;
  final VoidCallback? onNewQuestion;

  @override
  State<SupportScreen> createState() => _SupportScreenState();
}

class _SupportScreenState extends State<SupportScreen> {
  late final _input = widget.composer ?? TextEditingController();
  double? _height;
  @override
  void dispose() {
    if (widget.composer == null) _input.dispose();
    super.dispose();
  }

  void _send() {
    final text = _input.text.trim();
    if (text.isEmpty || widget.data.busy) return;
    widget.onSend(text);
    if (widget.composer == null) _input.clear();
  }

  Widget _topics() => ValueListenableBuilder<TextEditingValue>(
    valueListenable: _input,
    builder: (context, value, _) => Wrap(spacing: 8, runSpacing: 8, children: [
      for (final topic in widget.data.topics)
        ActionChip(
          label: Text(topic),
          materialTapTargetSize: MaterialTapTargetSize.padded,
          onPressed: widget.data.busy || value.text.trim().isNotEmpty ? null : () => widget.onTopic!(topic),
        ),
    ]),
  );

  List<(IconData, String, VoidCallback)> get _tools => [
    if (widget.onNewQuestion != null) (Icons.add_comment_outlined, 'Новый вопрос', widget.onNewQuestion!),
    if (widget.onTickets != null) (Icons.forum_outlined, 'Мои обращения', widget.onTickets!),
    if (widget.onReport != null) (Icons.description_outlined, 'Открыть диагностику', widget.onReport!),
    if (widget.onAssistant != null) (Icons.chat_bubble_outline_rounded, 'Спросить помощника', widget.onAssistant!),
    if (widget.onFeedback != null) (Icons.lightbulb_outline_rounded, 'Оставить отзыв', widget.onFeedback!),
  ];

  Widget _actions() {
    final rows = _tools;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (widget.onHuman != null)
        SecondaryButton(label: 'Позвать человека', onPressed: widget.data.busy ? null : widget.onHuman),
      if (rows.isNotEmpty) PokrovCard(child: Column(children: [
        for (final (i, row) in rows.indexed)
          PokrovEntryRow(icon: row.$1, title: row.$2, onTap: row.$3, divider: i + 1 < rows.length),
      ])),
    ]);
  }

  Widget _notice(BuildContext context) => Semantics(
    liveRegion: true,
    child: Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: PokrovCard(
          padding: const EdgeInsets.all(14), color: PokrovColors.warnBg, borderColor: PokrovColors.warnLine,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.info_outline_rounded, color: pokrovColor(context, PokrovColors.warnIcon), size: 22),
              const SizedBox(width: 8),
              Flexible(child: Text(widget.data.notice!, style: TextStyle(
                fontSize: 15, height: 1.4, fontWeight: FontWeight.w600, color: pokrovColor(context, PokrovColors.warnTitle),
              ))),
            ]),
            if (widget.onRetry != null) ...[
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: widget.data.busy ? null : widget.onRetry,
                style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                icon: const Icon(Icons.refresh_rounded, size: 20), label: Text(widget.retryLabel),
              ),
            ],
          ]),
        ),
      ),
    ),
  );

  Widget _conversation(BuildContext context, {required bool wide}) => ListView(
    key: const ValueKey('support-chat-message-list'), controller: widget.scrollController,
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
    children: [
      if (widget.adSlot != null) widget.adSlot!,
      if (!wide && widget.onTopic != null) Padding(padding: const EdgeInsets.only(bottom: 12), child: _topics()),
      if (widget.onTopic != null && widget.data.messages.isEmpty)
        const Padding(
          padding: EdgeInsets.only(bottom: 12),
          child: _AssistantBubble(message: ChatMessage.assistant(
            short: 'Что случилось? Выбери тему или задай вопрос. Не присылай пароли, коды и личные ссылки.',
            steps: [], author: 'Помощник POKROV',
          )),
        ),
      for (final message in widget.data.messages) Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: message.fromUser ? _UserBubble(text: message.text)
            : _AssistantBubble(message: message, onAction: widget.data.busy ? null : widget.onAnswerAction)),
      if (widget.data.busy)
        Semantics(liveRegion: true, child: Padding(padding: const EdgeInsets.all(12), child: Text(widget.data.busyLabel))),
      if (widget.data.notice != null) _notice(context)
      else if (widget.onRetry != null) LinkButton(label: widget.retryLabel, onPressed: widget.data.busy ? null : widget.onRetry),
      if (widget.threadActions != null) widget.threadActions!,
      if (!wide && widget.onHuman != null) Padding(padding: const EdgeInsets.only(top: 12),
        child: SecondaryButton(label: 'Позвать человека', onPressed: widget.data.busy ? null : widget.onHuman)),
    ],
  );

  Widget _compose(BuildContext context, bool wide, bool compact, double height) {
    final retry = widget.sendLabel != 'Отправить';
    final stacked = retry && !wide && height >= 410;
    final field = TextField(
      key: const ValueKey('support-composer'), controller: _input, focusNode: widget.composerFocus,
      onChanged: widget.onDraftChanged,
      onSubmitted: (_) => _send(), minLines: 1, maxLines: compact ? 1 : 4,
      decoration: InputDecoration(
        hintText: widget.onHuman == null ? 'Сообщение оператору' : 'Задай вопрос…',
        hintMaxLines: 1,
        filled: true, fillColor: pokrovColor(context, PokrovColors.surface),
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide(color: pokrovColor(context, PokrovColors.line))),
      ),
    );
    final submit = ValueListenableBuilder<TextEditingValue>(
      valueListenable: _input,
      builder: (context, value, _) {
        final enabled = !widget.data.busy && value.text.trim().isNotEmpty;
        if (wide || stacked) {
          return FilledButton.icon(
            key: const ValueKey('support-send-action'), onPressed: enabled ? _send : null,
            style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
            icon: Icon(retry ? Icons.refresh_rounded : Icons.send_rounded, size: 20), label: Text(widget.sendLabel),
          );
        }
        return IconButton.filled(key: const ValueKey('support-send-action'),
          onPressed: enabled ? _send : null, tooltip: widget.sendLabel,
          style: IconButton.styleFrom(
            foregroundColor: pokrovOnAccent(context),
            backgroundColor: pokrovColor(context, PokrovColors.accent),
            minimumSize: const Size(50, 50),
          ),
          icon: Icon(retry ? Icons.refresh_rounded : Icons.arrow_upward_rounded));
      },
    );
    return Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 12), child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (widget.onRemoveReport != null)
          Row(children: [
            Expanded(child: Text('Краткая сводка', style: pokrovTextStyle(context, PokrovText.caption))),
            IconButton(tooltip: 'Убрать сводку', onPressed: widget.data.busy ? null : widget.onRemoveReport,
              icon: const Icon(Icons.close_rounded)),
          ]),
        if (stacked) ...[field, const SizedBox(height: 8), submit] else Row(children: [
          Expanded(child: field),
          const SizedBox(width: 8),
          if (wide) ConstrainedBox(constraints: const BoxConstraints(maxWidth: 235), child: submit) else submit,
        ]),
      ],
    ));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(child: LayoutBuilder(builder: (context, box) {
      // When the keyboard opens on a failed message, keep the explanation
      // by the composer. Let someone reading older messages stay in place.
      final scroll = widget.scrollController;
      if (box.maxHeight < (_height ?? 0) && widget.data.notice != null &&
          scroll != null && scroll.hasClients && scroll.position.extentAfter < 4) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
        });
      }
      _height = box.maxHeight;
      final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
      final wide = box.maxWidth >= 820 && scale < 1.5;
      final compact = box.maxHeight < 360 * scale;
      return Align(alignment: Alignment.topCenter, child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1280),
        child: Column(children: [
          Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 8), child: Row(children: [
            Expanded(child: ScreenHeader(title: widget.onHuman == null ? 'Поддержка' : 'Помощник',
              subtitle: compact ? null : widget.data.subtitle, onBack: widget.onBack)),
            if (!wide && _tools.isNotEmpty) PopupMenuButton<VoidCallback>(
              icon: const Icon(Icons.more_vert_rounded), tooltip: 'Действия в чате',
              onSelected: (action) => action(),
              itemBuilder: (context) => [
                for (final (icon, label, action) in _tools)
                  PopupMenuItem(value: action, child: Row(children: [
                    Icon(icon), const SizedBox(width: 10), Expanded(child: Text(label)),
                  ])),
              ],
            ),
          ])),
          Expanded(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: Column(children: [
              Expanded(child: _conversation(context, wide: wide)),
              if (!widget.hideComposer) _compose(context, wide, compact, box.maxHeight),
            ])),
            if (wide) SizedBox(
              width: 312,
              child: ListView(primary: false, padding: const EdgeInsets.fromLTRB(0, 4, 16, 16), children: [
                PokrovBanner(child: Padding(padding: const EdgeInsets.all(18), child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const PokrovMark(size: 32, color: Colors.white),
                    const SizedBox(height: 12),
                    Text(widget.onTopic != null ? 'Быстрые вопросы' : 'Перед отправкой',
                      style: const TextStyle(fontFamily: pokrovDisplayFontFamily, fontSize: 17,
                        fontWeight: FontWeight.w700, color: Colors.white)),
                    const SizedBox(height: 8),
                    Text(widget.onTopic != null ? 'Выбери тему или задай свой вопрос внизу.'
                        : 'Скрой пароли, коды и личные данные в сообщении и на снимках экрана.',
                      style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.4)),
                    const SizedBox(height: 18),
                    if (widget.onTopic != null) _topics(),
                  ],
                ))),
                const SizedBox(height: 12),
                _actions(),
              ]),
            ),
          ])),
        ]),
      ));
    })),
  );
}

class _UserBubble extends StatelessWidget {
  const _UserBubble({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 540),
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: pokrovColor(context, PokrovColors.accent),
            borderRadius: BorderRadius.only(topLeft: Radius.circular(18), topRight: Radius.circular(18), bottomLeft: Radius.circular(18), bottomRight: Radius.circular(6)),
          ),
          child: Text(text, style: TextStyle(fontSize: 15, height: 1.4, color: pokrovOnAccent(context))),
        ),
      ),
    );
  }
}

class _AssistantBubble extends StatelessWidget {
  const _AssistantBubble({required this.message, this.onAction});

  final ChatMessage message;
  final ValueChanged<String>? onAction;

  @override
  Widget build(BuildContext context) {
    final label = TextStyle(fontSize: 12, fontWeight: FontWeight.w800, letterSpacing: 0.3, color: pokrovColor(context, PokrovColors.accent));
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 620),
        child: Container(
          padding: EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: pokrovColor(context, PokrovColors.surface),
            border: Border.all(color: pokrovColor(context, PokrovColors.line)),
            borderRadius: BorderRadius.only(topLeft: Radius.circular(6), topRight: Radius.circular(18), bottomLeft: Radius.circular(18), bottomRight: Radius.circular(18)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(message.author, style: label),
              SizedBox(height: 4),
              Text(message.short ?? '', style: TextStyle(fontSize: 15, height: 1.4)),
              if (message.steps.isNotEmpty) ...[
                SizedBox(height: 8),
                Text('ЧТО СДЕЛАТЬ', style: label),
                SizedBox(height: 4),
                for (final (i, step) in message.steps.indexed) Text('${i + 1}. $step', style: TextStyle(fontSize: 15, height: 1.45)),
              ],
              if (onAction != null && message.actions.isNotEmpty) Wrap(spacing: 8, children: [
                for (final action in message.actions) TextButton(
                  onPressed: () => onAction!(action.id), child: Text(action.label)),
              ]),
            ],
          ),
        ),
      ),
    );
  }
}
