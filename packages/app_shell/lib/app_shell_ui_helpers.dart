part of pokrov_app_shell;

class _KeyValueLine extends StatelessWidget {
  const _KeyValueLine({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final p = PokrovPalette.of(context);
    final title = Text(label, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: p.muted));
    final detail = Text(value, style: Theme.of(context).textTheme.bodyMedium?.copyWith(
      color: p.ink, fontWeight: FontWeight.w600,
    ));
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: LayoutBuilder(builder: (context, box) {
        if (box.maxWidth < MediaQuery.textScalerOf(context).scale(14) * 18 || label.length > 16) {
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [title, detail]);
        }
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(flex: 4, child: title),
          const SizedBox(width: 12),
          Expanded(flex: 6, child: Align(alignment: Alignment.centerRight, child: detail)),
        ]);
      }),
    );
  }
}
