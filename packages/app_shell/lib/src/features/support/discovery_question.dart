part of pokrov_app_shell;

class DiscoveryQuestion extends StatefulWidget {
  const DiscoveryQuestion({super.key, required this.care, this.trialReminder});
  final ClientCare care;
  final Widget? trialReminder;

  @override
  State<DiscoveryQuestion> createState() => _DiscoveryQuestionState();
}

class _DiscoveryQuestionState extends State<DiscoveryQuestion> {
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
  String? _error;
  Timer? _timer;
  bool _claiming = false;
  bool _claimed = false;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(DiscoveryQuestion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trialReminder != null) {
      _timer?.cancel();
    } else if (oldWidget.trialReminder != null) {
      _schedule();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _schedule([int attempt = 0]) {
    // The server can observe traffic later than the local VPN status.
    const waits = [2, 8, 20, 30];
    if (_claimed ||
        _claiming ||
        widget.trialReminder != null ||
        attempt >= waits.length) return;
    _timer = Timer(Duration(seconds: waits[attempt]), () async {
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          ModalRoute.of(context)?.isCurrent == false) {
        _schedule(attempt + 1);
        return;
      }
      _claiming = true;
      try {
        final state = await widget.care.discovery('claim');
        if (!mounted) return;
        _claimed = state == 'show' || state == 'closed';
        if (state == 'show') setState(() => _visible = true);
      } catch (_) {
        // The optional survey must not interrupt a working connection.
      } finally {
        _claiming = false;
      }
      if (mounted) _schedule(attempt + 1);
    });
  }

  Future<void> _answer(String choice) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.care.discovery(choice);
      if (mounted) setState(() => _visible = false);
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = choice == 'skip'
              ? 'Не удалось сохранить пропуск. Нажмите «Пропустить» ещё раз.'
              : 'Ответ не сохранился. Повторите выбор или пропустите вопрос.';
          _busy = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.trialReminder case final reminder?) return reminder;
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
            if (_error case final message?) Text(message),
          ],
        ),
      ),
    );
  }
}
