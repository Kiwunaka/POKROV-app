part of pokrov_app_shell;

class _DiscoveryQuestion extends StatefulWidget {
  const _DiscoveryQuestion({super.key, required this.care});
  final ClientCare care;

  @override
  State<_DiscoveryQuestion> createState() => _DiscoveryQuestionState();
}

class _DiscoveryQuestionState extends State<_DiscoveryQuestion> {
  static const _choices = {
    'ai': 'ChatGPT, DeepSeek или другой ИИ',
    'search': 'Поисковик',
    'telegram': 'Telegram',
    'social': 'Социальные сети',
    'article': 'Статья или обзор',
    'friend': 'Знакомые',
    'other': 'Другое',
  };

  bool _visible = false;
  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_claim());
  }

  Future<void> _claim() async {
    // The local connection can be ready before the server observes traffic.
    for (final delay in const [2, 8, 20, 30]) {
      await Future<void>.delayed(Duration(seconds: delay));
      if (!mounted) return;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent == false) {
        continue;
      }
      try {
        final state = await widget.care.discovery('claim');
        if (!mounted) return;
        if (state == 'waiting') continue;
        if (state == 'show') setState(() => _visible = true);
        return;
      } catch (_) {
        // This optional question must never interfere with a working tunnel.
        return;
      }
    }
  }

  Future<void> _answer(String choice) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
      if (choice == 'skip') _visible = false;
    });
    try {
      await widget.care.discovery(choice);
      if (mounted) setState(() => _visible = false);
    } catch (_) {
      if (mounted) {
        setState(() {
          _failed = true;
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    return Card(
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Откуда вы узнали о POKROV?',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final entry in _choices.entries)
                ActionChip(
                  label: Text(entry.value, maxLines: 2),
                  onPressed: _busy ? null : () => _answer(entry.key),
                ),
              TextButton(
                onPressed: _busy ? null : () => _answer('skip'),
                child: const Text('Пропустить'),
              ),
            ]),
            if (_failed)
              const Text(
                  'Ответ не сохранился. Повторите выбор или пропустите вопрос.'),
          ],
        ),
      ),
    );
  }
}
