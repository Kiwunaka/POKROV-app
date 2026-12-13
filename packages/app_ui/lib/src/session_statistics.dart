import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'tokens.dart';

String formatTrafficBytes(int value) {
  const units = ['Б', 'КБ', 'МБ', 'ГБ', 'ТБ'];
  var amount = value.toDouble();
  var unit = 0;
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit++;
  }
  final places = amount == amount.truncate() || amount >= 100 ? 0 : amount >= 10 ? 1 : 2;
  return '${amount.toStringAsFixed(places).replaceFirst('.', ',')} ${units[unit]}';
}

typedef _Point = ({DateTime time, int? down, int? up});

class SessionStatistics extends StatefulWidget {
  const SessionStatistics({super.key, required this.started, required this.bytes,
    required this.rates, required this.speedTest, required this.compact,
    required this.connected, required this.missing});

  final DateTime? started;
  final int? bytes;
  final List<_Point> rates;
  final Widget speedTest;
  final bool compact;
  final bool connected;
  final bool missing;

  @override
  State<SessionStatistics> createState() => _SessionStatisticsState();
}

class _SessionStatisticsState extends State<SessionStatistics> {
  bool _expanded = false;
  double _summaryOffset = 0;

  void _toggle() {
    final list = Scrollable.maybeOf(context)?.position;
    if (!_expanded) {
      _summaryOffset = list?.pixels ?? 0;
    } else if (list != null && list.hasPixels) {
      list.jumpTo(_summaryOffset.clamp(list.minScrollExtent, list.maxScrollExtent));
    }
    setState(() => _expanded = !_expanded);
  }

  String _rate(int? bytes) {
    if (bytes == null) return '—';
    if (bytes > 0 && bytes < 12500) return '<0,1';
    return (bytes / 125000).toStringAsFixed(1).replaceFirst('.', ',');
  }

  String _elapsed(DateTime start) {
    final elapsed = DateTime.now().difference(start);
    if (elapsed.inSeconds < 60) return '${math.max(0, elapsed.inSeconds)} с';
    if (elapsed.inHours == 0) return '${elapsed.inMinutes} мин';
    return '${elapsed.inHours} ч ${elapsed.inMinutes.remainder(60)} мин';
  }

  @override
  Widget build(BuildContext context) {
    final latest = widget.rates.lastOrNull;
    final down = latest?.down;
    final up = latest?.up;
    final compact = widget.compact;
    final open = !compact || _expanded;
    final ink = pokrovColor(context, PokrovColors.ink);
    final soft = pokrovColor(context, PokrovColors.soft);
    final green = pokrovColor(context, PokrovColors.accentDeep);
    final purple = Theme.of(context).brightness == Brightness.dark ? const Color(0xffbfafff) : const Color(0xff6641c5);
    final total = widget.bytes == null ? '—' : formatTrafficBytes(widget.bytes!);
    final elapsed = widget.started == null ? '' : ' · ${_elapsed(widget.started!)}';
    final state = !widget.connected
        ? widget.started == null ? 'Скорость и трафик появятся после подключения.' : 'Сеанс сохранён. Ждём подключения.'
        : widget.missing ? 'Нет данных о скорости. Проверим автоматически.'
        : down == null || up == null ? 'Получаем данные…'
        : up == 0 && down == 0 ? 'Нет передачи' : null;
    final number = TextStyle(fontWeight: FontWeight.w700, fontSize: compact ? 15 : 21,
      height: 1.15, color: ink, fontFeatures: const [FontFeature.tabularFigures()]);
    Widget rate(String name, int? current, Color color, IconData icon) => Semantics(
      label: '$name ${_rate(current)} Мбит/с',
      excludeSemantics: true,
      child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 4, children: [
        Icon(icon, size: 18, color: color),
        if (!compact || open) Text(name, style: TextStyle(color: color, fontSize: 14)),
        Text(_rate(current), style: number),
        if (!compact || open) Text('Мбит/с', style: TextStyle(color: soft, fontSize: 13)),
      ]),
    );
    final header = Wrap(
      alignment: WrapAlignment.spaceBetween, crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: 8, spacing: 12, children: [
        Text('Сейчас через VPN', textScaler: pokrovTitleScaler(context),
          style: pokrovTextStyle(context, PokrovText.heading).copyWith(fontSize: compact ? 15 : 18)),
        Text.rich(TextSpan(children: [
          const TextSpan(text: 'За сеанс '),
          TextSpan(text: total, style: number.copyWith(fontSize: 16)),
          TextSpan(text: elapsed),
        ]), style: TextStyle(fontSize: 14, color: soft, fontFeatures: const [FontFeature.tabularFigures()])),
      ]);
    final values = Wrap(spacing: compact ? 10 : 24, runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center, children: [
        rate('Скачивание', down, green, Icons.south_rounded),
        rate('Отдача', up, purple, Icons.north_rounded),
        if (!open) Text('Мбит/с', style: TextStyle(color: soft, fontSize: 12)),
      ]);
    final card = Padding(
      padding: EdgeInsets.only(top: compact ? 10 : 20),
      child: Material(
        color: compact ? pokrovColor(context, PokrovColors.surface) : Colors.transparent,
        borderRadius: BorderRadius.circular(20), clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (compact) Semantics(
            expanded: _expanded, button: true, label: 'Статистика сеанса',
            child: InkWell(key: const ValueKey('toggle-session-stats'),
              onTap: _toggle,
              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(children: [
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Wrap(alignment: WrapAlignment.spaceBetween, spacing: 12, runSpacing: 4, children: [
                      Text('Скорость сейчас', style: TextStyle(fontSize: 14, color: ink, fontWeight: FontWeight.w700)),
                      Text('За сеанс $total', style: TextStyle(fontSize: 14, color: soft,
                        fontFeatures: const [FontFeature.tabularFigures()])),
                    ]),
                    const SizedBox(height: 5),
                    if (!open) values
                    else if (widget.started != null) Text('Время сеанса · ${_elapsed(widget.started!)}',
                      style: TextStyle(fontSize: 14, color: soft)),
                    if (!open && (widget.missing || !widget.connected)) Text(state!, style: pokrovTextStyle(context, PokrovText.caption)),
                  ])),
                  Icon(open ? Icons.expand_less : Icons.expand_more, color: green),
                ])),
            ),
          ) else Padding(padding: const EdgeInsets.symmetric(horizontal: 12), child: header),
          _StatsExpansion(
            animate: compact && !MediaQuery.disableAnimationsOf(context),
            child: !open ? const SizedBox.shrink() : Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (widget.started != null) values,
                if (state != null || widget.started != null)
                  Padding(padding: const EdgeInsets.only(top: 6), child: Text(state ?? ' ',
                    style: pokrovTextStyle(context, PokrovText.caption))),
                if (widget.rates.any((p) => p.down != null || p.up != null)) ...[
                  const SizedBox(height: 16),
                  RepaintBoundary(child: SizedBox(height: compact ? 84 : 96, child: CustomPaint(
                    painter: _RateChart(widget.rates, green, purple, pokrovColor(context, PokrovColors.track))))),
                  Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                    Text('Минуту назад', style: pokrovTextStyle(context, PokrovText.caption)),
                    Text('Сейчас', style: pokrovTextStyle(context, PokrovText.caption)),
                  ]),
                ],
                const Divider(height: 26), widget.speedTest,
              ]),
            ),
          ),
        ]),
      ),
    );
    if (!compact || ModalRoute.of(context) == null) return card;
    return PopScope(
      canPop: !open || !TickerMode.of(context),
      onPopInvokedWithResult: (popped, _) {
        if (!popped && _expanded && TickerMode.of(context)) _toggle();
      },
      child: card,
    );
  }
}

class _StatsExpansion extends StatelessWidget {
  const _StatsExpansion({required this.animate, required this.child});
  final bool animate;
  final Widget child;

  @override
  Widget build(BuildContext context) => !animate ? child : AnimatedSize(
    alignment: Alignment.topCenter, duration: const Duration(milliseconds: 210),
    curve: Curves.easeOutCubic, child: child,
  );
}

class _RateChart extends CustomPainter {
  const _RateChart(this.rates, this.down, this.up, this.grid);
  final List<_Point> rates;
  final Color down, up, grid;

  @override
  void paint(Canvas canvas, Size size) {
    final now = DateTime.now();
    final height = size.height - 8;
    var peak = 125000;
    for (final p in rates) {
      peak = math.max(peak, math.max(p.down ?? 0, p.up ?? 0));
    }
    final gridPaint = Paint()..color = grid;
    for (int i = 0; i < 3; i++) {
      final y = 4 + i * height / 2;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
    }
    void trace(Color color, int? Function(_Point) read) {
      final path = Path();
      final paint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      Offset? previous;
      for (final point in rates) {
        final value = read(point);
        final age = now.difference(point.time).inMilliseconds;
        if (value == null || age > 60000) {
          previous = null;
          continue;
        }
        final pos = Offset(size.width * (1 - age.clamp(0, 60000) / 60000),
            4 + height * (1 - value / peak));
        if (previous == null) {
          path.moveTo(pos.dx, pos.dy);
        } else {
          path.lineTo(pos.dx, pos.dy);
        }
        previous = pos;
      }
      canvas.drawPath(path, paint);
      if (previous != null) canvas.drawCircle(previous, 3.5, paint..style = PaintingStyle.fill);
    }
    trace(up, (p) => p.up);
    trace(down, (p) => p.down);
  }

  @override
  bool shouldRepaint(_RateChart old) => rates != old.rates || down != old.down || up != old.up || grid != old.grid;
}
