import 'package:flutter/material.dart';

import 'tokens.dart';
import 'widgets.dart';

class ConnectionPickerSheet extends StatelessWidget {
  const ConnectionPickerSheet({
    super.key,
    required this.title,
    required this.children,
    this.subtitle,
    this.leading,
  });

  final String title;
  final String? subtitle;
  final Widget? leading;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 12, 12),
            child: Row(
              children: [
                if (leading != null) ...[leading!, const SizedBox(width: 12)],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          title,
                          style: pokrovTextStyle(context, PokrovText.heading),
                          textScaler: pokrovTitleScaler(context),
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 4),
                        Text(subtitle!,
                            style: pokrovTextStyle(context, PokrovText.body)),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Закрыть',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ConnectionChoiceTile extends StatelessWidget {
  const ConnectionChoiceTile({
    super.key,
    required this.title,
    required this.leading,
    this.subtitle,
    this.selected = false,
    this.onTap,
    this.trailing,
  });

  final String title;
  final Widget leading;
  final String? subtitle;
  final bool selected;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(PokrovRadii.button),
      side: BorderSide(
          color: pokrovColor(
        context,
        selected ? PokrovColors.accentBorder : PokrovColors.line,
      )),
    );
    return Semantics(
      button: onTap != null,
      selected: selected,
      child: Material(
        shape: shape,
        color: pokrovColor(
          context,
          selected ? PokrovColors.accentWash : PokrovColors.surface,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                ExcludeSemantics(child: leading),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style:
                              pokrovTextStyle(context, PokrovText.rowStrong)),
                      if (subtitle != null) ...[
                        const SizedBox(height: 3),
                        Text(subtitle!,
                            style:
                                pokrovTextStyle(context, PokrovText.caption)),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                ExcludeSemantics(
                  child: IconTheme.merge(
                    data: IconThemeData(
                      color: pokrovColor(context,
                          selected ? PokrovColors.accent : PokrovColors.muted),
                    ),
                    child: trailing ?? SelectionCheck(visible: selected),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
