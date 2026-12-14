import 'package:country_flags/country_flags.dart';
import 'package:flutter/material.dart';

import 'tokens.dart';

/// Groups that belong together stay in reading order on compact screens.
/// Desktop panes scroll independently so the primary action stays visible.
class PokrovPageColumns extends StatelessWidget {
  const PokrovPageColumns({super.key, required this.leading, required this.trailing,
    this.wideLeading = const [], this.wideTrailing, this.leadingFlex = 5});
  final List<Widget> leading;
  final List<Widget> trailing;
  final List<Widget> wideLeading;
  final List<Widget>? wideTrailing;
  final int leadingFlex;

  @override
  Widget build(BuildContext context) => SafeArea(
    bottom: false,
    child: LayoutBuilder(builder: (context, size) {
      final split = size.maxWidth >= (MediaQuery.textScalerOf(context).scale(16) > 24 ? 1000 : 780);
      if (!split) return ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [...leading, ...trailing],
      );
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(flex: leadingFlex, child: ListView(
          primary: false,
          padding: const EdgeInsets.fromLTRB(26, 24, 12, 30),
          children: [...leading, ...wideLeading],
        )),
        Expanded(flex: 11 - leadingFlex, child: ListView(
          primary: false,
          padding: const EdgeInsets.fromLTRB(12, 24, 26, 30),
          children: wideTrailing ?? trailing,
        )),
      ]);
    }),
  );
}

class PokrovCard extends StatelessWidget {
  const PokrovCard({super.key, required this.child, this.padding = const EdgeInsets.symmetric(horizontal: 16), this.color = PokrovColors.surface, this.borderColor = PokrovColors.line, this.radius = PokrovRadii.card});

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color color;
  final Color borderColor;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: pokrovColor(context, color),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: pokrovColor(context, borderColor)),
      ),
      // Row focus and pressed feedback must paint above the card fill.
      child: Material(type: MaterialType.transparency, child: child),
    );
  }
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(6, 14, 6, 8),
      child: Text(text.toUpperCase(), style: pokrovTextStyle(context, PokrovText.section)),
    );
  }
}

/// One row inside a [PokrovCard]: title, optional value and chevron.
class PokrovRow extends StatelessWidget {
  const PokrovRow({super.key, required this.title, this.value, this.valueColor, this.valueBold = false, this.trailing, this.onTap, this.divider = true, this.height = 54});

  final String title;
  final String? value;
  final Color? valueColor;
  final bool valueBold;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool divider;
  final double height;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: BoxConstraints(minHeight: height),
      decoration: BoxDecoration(
        border: divider ? Border(bottom: BorderSide(color: pokrovColor(context, PokrovColors.line))) : null,
      ),
      child: Row(
        children: [
          Expanded(child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: OverflowBar(
              alignment: MainAxisAlignment.spaceBetween, spacing: 12, overflowSpacing: 4,
              children: [
                Text(title, style: TextStyle(fontSize: 16, color: pokrovColor(context, PokrovColors.ink))),
                if (value != null) Text(value!, style: TextStyle(
                    fontSize: 14,
                    color: valueColor ?? pokrovColor(context, PokrovColors.muted),
                    fontWeight: valueBold ? FontWeight.w700 : FontWeight.w400,
                  )),
              ],
            ),
          )),
          if (trailing != null) ...[SizedBox(width: 8), trailing!],
          if (onTap != null && trailing == null) ...[
            SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 20, color: pokrovColor(context, PokrovColors.faint)),
          ],
        ],
      ),
    );
    if (onTap == null) return row;
    return InkWell(onTap: onTap, child: row);
  }
}

class PrimaryButton extends StatelessWidget {
  const PrimaryButton({super.key, required this.label, required this.onPressed, this.icon, this.height = 56});

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final double height;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: height, minWidth: double.infinity),
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: pokrovColor(context, PokrovColors.accent),
          foregroundColor: pokrovOnAccent(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(PokrovRadii.button)),
          textStyle: TextStyle(fontFamily: pokrovFontFamily, fontSize: 17, fontWeight: FontWeight.w700),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[Icon(icon, size: 20), SizedBox(width: 8)],
            Flexible(child: Text(label, textAlign: TextAlign.center)),
          ],
        ),
      ),
    );
  }
}

class SecondaryButton extends StatelessWidget {
  const SecondaryButton({super.key, required this.label, required this.onPressed, this.height = 54, this.filled = false});

  final String label;
  final VoidCallback? onPressed;
  final double height;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: height, minWidth: double.infinity),
      child: TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          backgroundColor: filled ? pokrovColor(context, PokrovColors.chip) : pokrovColor(context, PokrovColors.surface),
          foregroundColor: pokrovColor(context, PokrovColors.ink),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(PokrovRadii.button),
            side: filled ? BorderSide.none : BorderSide(color: Color(0x1A111814)),
          ),
          textStyle: TextStyle(fontFamily: pokrovFontFamily, fontSize: 16, fontWeight: FontWeight.w600),
        ),
        child: Text(label),
      ),
    );
  }
}

class LinkButton extends StatelessWidget {
  const LinkButton({super.key, required this.label, required this.onPressed, this.color = PokrovColors.accent});

  final String label;
  final VoidCallback? onPressed;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: pokrovColor(context, color),
        textStyle: TextStyle(fontFamily: pokrovFontFamily, fontSize: 15, fontWeight: FontWeight.w600),
      ),
      child: Text(label),
    );
  }
}

/// Round back button used by pushed screens.
class BackCircle extends StatelessWidget {
  const BackCircle({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: pokrovColor(context, PokrovColors.surface),
      shape: CircleBorder(),
      child: InkWell(
        customBorder: CircleBorder(),
        onTap: onPressed,
        child: SizedBox(
          width: 48,
          height: 48,
          child: Icon(Icons.arrow_back_rounded, size: 22, color: pokrovColor(context, PokrovColors.ink), semanticLabel: 'Назад'),
        ),
      ),
    );
  }
}

/// Header of a pushed screen: back button, title and optional subtitle.
class ScreenHeader extends StatelessWidget {
  const ScreenHeader({super.key, required this.title, this.subtitle, this.onBack});

  final String title;
  final String? subtitle;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        if (onBack != null) ...[BackCircle(onPressed: onBack!), SizedBox(width: 10)],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: onBack != null ? pokrovTextStyle(context, PokrovText.heading) : pokrovTextStyle(context, PokrovText.title), textScaler: pokrovTitleScaler(context)),
              if (subtitle != null) Text(subtitle!, style: pokrovTextStyle(context, PokrovText.caption)),
            ],
          ),
        ),
      ],
    );
  }
}

/// Spring toggle in the POKROV look (green track when on).
class PokrovToggle extends StatelessWidget {
  const PokrovToggle({super.key, required this.value, required this.onChanged, required this.semanticLabel});

  final bool value;
  final ValueChanged<bool> onChanged;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      label: semanticLabel,
      button: true,
      child: GestureDetector(
        onTap: () => onChanged(!value),
        child: AnimatedContainer(
          duration: PokrovMotion.quick,
          width: 52,
          height: 32,
          padding: EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: value ? pokrovColor(context, PokrovColors.connected) : Color(0xFFD5DBD8),
            borderRadius: BorderRadius.circular(16),
          ),
          child: AnimatedAlign(
            duration: Duration(milliseconds: 350),
            curve: PokrovMotion.spring,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: pokrovOnAccent(context),
                shape: BoxShape.circle,
                boxShadow: [BoxShadow(color: Color(0x2E000000), blurRadius: 6, offset: Offset(0, 2))],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Two-option segmented control with a sliding thumb.
class PokrovSegmented extends StatelessWidget {
  const PokrovSegmented({super.key, required this.labels, required this.index, required this.onChanged, this.height = 36});

  final List<String> labels;
  final int index;
  final ValueChanged<int> onChanged;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: height,
      padding: EdgeInsets.all(3),
      decoration: BoxDecoration(color: pokrovColor(context, PokrovColors.chip), borderRadius: BorderRadius.circular(12)),
      child: Stack(
        children: [
          AnimatedAlign(
            duration: Duration(milliseconds: 400),
            curve: PokrovMotion.spring,
            alignment: Alignment(labels.length == 1 ? 0 : -1 + 2 * index / (labels.length - 1), 0),
            child: FractionallySizedBox(
              widthFactor: 1 / labels.length,
              heightFactor: 1,
              child: Container(
                decoration: BoxDecoration(
                  color: pokrovColor(context, PokrovColors.surface),
                  borderRadius: BorderRadius.circular(10),
                  boxShadow: [BoxShadow(color: Color(0x1F101814), blurRadius: 6, offset: Offset(0, 2))],
                ),
              ),
            ),
          ),
          Row(
            children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: Semantics(
                    selected: i == index,
                    button: true,
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(10),
                        onTap: () => onChanged(i),
                        child: Center(
                          child: Text(
                            labels[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: i == index ? pokrovColor(context, PokrovColors.ink) : pokrovColor(context, PokrovColors.soft),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Rounded-square flag, or the green «Авто» badge when [code] is null.
class FlagTile extends StatelessWidget {
  const FlagTile({super.key, this.code, this.size = 40});

  final String? code;
  final double size;

  @override
  Widget build(BuildContext context) {
    final radius = size * 0.28;
    final region = code?.trim().toUpperCase();
    // XB is the separately selectable German Boost pool.
    final flag = region == 'XB' ? 'DE' : region;
    if (code == null) {
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(color: pokrovColor(context, PokrovColors.accentSoft), borderRadius: BorderRadius.circular(radius)),
        child: Icon(Icons.bolt_rounded, color: pokrovColor(context, PokrovColors.accent), size: size * 0.55),
      );
    }
    return Container(
      width: size,
      height: size,
      padding: EdgeInsets.all(size * 0.12),
      decoration: BoxDecoration(
        color: pokrovColor(context, PokrovColors.chip),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: flag == null || FlagCode.fromCountryCode(flag) == null
          ? Icon(Icons.public_rounded, size: size * .6)
          : CountryFlag.fromCountryCode(
              flag,
              theme: ImageTheme(width: size * 0.76, height: size * 0.56, shape: RoundedRectangle(size * 0.12)),
            ),
    );
  }
}

/// Mint square with an icon, the current app's list icon style.
class IconSquare extends StatelessWidget {
  const IconSquare({super.key, required this.icon, this.size = 44, this.background = PokrovColors.accentSoft, this.color = PokrovColors.accent});

  final IconData icon;
  final double size;
  final Color background;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: pokrovColor(context, background), borderRadius: BorderRadius.circular(size * 0.32)),
      child: Icon(icon, size: size * 0.5, color: pokrovColor(context, color)),
    );
  }
}

/// Animated green check that fades and pops in when [visible].
class SelectionCheck extends StatelessWidget {
  const SelectionCheck({super.key, required this.visible});

  final bool visible;

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: visible ? 1 : 0.6,
      duration: PokrovMotion.quick,
      curve: PokrovMotion.spring,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: PokrovMotion.quick,
        child: Icon(Icons.check_rounded, color: pokrovColor(context, PokrovColors.accent), size: 24),
      ),
    );
  }
}

/// Real creative supplied by the shell; 132 px in simple mode, 84 px in advanced.
class AdSlot extends StatelessWidget {
  const AdSlot({super.key, required this.child, this.compact = false});

  final Widget child;
  final bool compact;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Реклама',
    child: ClipRRect(
      borderRadius: BorderRadius.circular(compact ? 18 : 22),
      child: SizedBox(height: compact ? 84 : 132, width: double.infinity, child: Stack(
        fit: StackFit.expand, children: [
          child,
          Positioned(left: 8, top: 6, child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(color: pokrovColor(context, PokrovColors.surface).withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(8)),
            child: Text('Реклама', style: TextStyle(fontSize: 10, color: pokrovColor(context, PokrovColors.muted))),
          )),
        ],
      )),
    ),
  );
}

/// Amber notice card used for errors and «needs attention» states.
class WarnCard extends StatelessWidget {
  const WarnCard({super.key, required this.title, required this.body, this.actions = const <Widget>[]});

  final String title;
  final String body;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return PokrovCard(
      color: pokrovColor(context, PokrovColors.warnBg),
      borderColor: pokrovColor(context, PokrovColors.warnLine),
      padding: EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(color: pokrovOnAccent(context), shape: BoxShape.circle),
                child: Icon(Icons.error_outline_rounded, size: 20, color: pokrovColor(context, PokrovColors.warnIcon)),
              ),
              SizedBox(width: 10),
              Expanded(child: Text(title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: pokrovColor(context, PokrovColors.warnTitle)))),
            ],
          ),
          if (actions.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(spacing: 6, runSpacing: 8, children: actions),
          ],
          const SizedBox(height: 10),
          Text(body, style: TextStyle(fontSize: 14, height: 1.45, color: pokrovColor(context, PokrovColors.warnBody))),
        ],
      ),
    );
  }
}

/// Row with an icon, a one-line «what is it for» hint and an optional
/// value or switch. The whole row is the tap target, so it works from the
/// keyboard and reads as one control on screen readers.
class PokrovEntryRow extends StatelessWidget {
  const PokrovEntryRow({super.key, required this.icon, required this.title, this.hint = '', this.value, this.toggled, this.onTap, this.divider = true});

  final IconData icon;
  final String title;
  final String hint;
  final String? value;
  final bool? toggled;
  final VoidCallback? onTap;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: BoxConstraints(minHeight: 60),
      padding: EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        border: divider ? Border(bottom: BorderSide(color: pokrovColor(context, PokrovColors.line))) : null,
      ),
      child: Row(
        children: [
          IconSquare(icon: icon, size: 36),
          SizedBox(width: 12),
          // The value sits under the title, so long titles keep the full width.
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: pokrovColor(context, PokrovColors.ink))),
                if (value != null) Text(value!, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: pokrovColor(context, PokrovColors.accent))),
                if (hint.isNotEmpty) Text(hint, style: pokrovTextStyle(context, PokrovText.caption)),
              ],
            ),
          ),
          if (toggled != null) ...[
            SizedBox(width: 10),
            IgnorePointer(child: PokrovToggle(value: toggled!, onChanged: (_) {}, semanticLabel: title)),
          ] else if (onTap != null) ...[
            SizedBox(width: 4),
            Icon(Icons.chevron_right_rounded, size: 20, color: pokrovColor(context, PokrovColors.faint)),
          ],
        ],
      ),
    );
    return Semantics(
      button: toggled == null && onTap != null,
      toggled: toggled,
      label: [title, if (value != null) value!, if (hint.isNotEmpty) hint].join(', '),
      excludeSemantics: true,
      onTap: onTap,
      child: onTap == null ? row : InkWell(onTap: onTap, child: row),
    );
  }
}
