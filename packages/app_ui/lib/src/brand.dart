import 'package:flutter/material.dart';

import 'tokens.dart';

/// Shared treatment for the primary action on the current screen.
class PokrovBanner extends StatefulWidget {
  const PokrovBanner({super.key, required this.child, this.warning = false, this.connected = false});

  final Widget child;
  final bool warning;
  final bool connected;

  @override
  State<PokrovBanner> createState() => _PokrovBannerState();
}

class _PokrovBannerState extends State<PokrovBanner> {
  // Only the artwork stays still while speed and traffic keep changing.
  // Buttons, status and the connection ring always paint live.
  final _artwork = SnapshotController(allowSnapshotting: true);

  @override
  void didUpdateWidget(PokrovBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.warning != oldWidget.warning || widget.connected != oldWidget.connected) {
      _artwork.allowSnapshotting = false;
    }
  }

  @override
  void dispose() {
    _artwork.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(26),
    child: Stack(fit: StackFit.passthrough, children: [
      Positioned.fill(child: _background(context, AnimatedContainer(
          onEnd: () => _artwork.allowSnapshotting = true,
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : PokrovMotion.quick,
          decoration: BoxDecoration(gradient: RadialGradient(
            center: const Alignment(1.02, .94),
            radius: 2.4,
            colors: widget.warning
                ? const [Color(0xffedb59b), Color(0xff9f4d38), Color(0xff6a3027), Color(0xff381d21)]
                : widget.connected
                    ? const [Color(0xffbbffe0),Color(0xff19bb7f),Color(0xff006044),Color(0xff003524)]
                    : const [Color(0xffadf1d8),Color(0xff259f7e),Color(0xff005145),Color(0xff062f28)],
            stops: const [0, .22, .58, 1],
            transform: const GradientRotation(.03),
          )),
          child: const RepaintBoundary(child: CustomPaint(painter: _SilkPainter(), isComplex: true)),
        ))),
      Material(type: MaterialType.transparency, child: widget.child),
    ]),
  );

  Widget _background(BuildContext context, Widget child) {
    // Resizing a desktop window otherwise creates a synchronous image per size.
    if (Theme.of(context).platform == TargetPlatform.windows) {
      return RepaintBoundary(child: child);
    }
    return SnapshotWidget(controller: _artwork, autoresize: true, child: child);
  }
}

class _SilkPainter extends CustomPainter {
  const _SilkPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final paint = Paint()..style = PaintingStyle.stroke..strokeWidth = .85;
    for (var n = 0; n < 28; n++) {
      final t = n/28;
      paint.color = Colors.white.withValues(alpha: .046 + t * .16);
      canvas.drawPath(Path()..moveTo(0,h*(.50 + t*.25))
        ..cubicTo(.4*w,h*(.37+t),.47*w,h*(1.68-t*.35),1.04*w,h*(.24+t*.68)),paint);
    }
    canvas.drawRect(Offset.zero & size, Paint()..shader = const LinearGradient(
      colors: [Color(0x70002820), Color(0x5200291f), Colors.transparent],
      stops: [0,.49,.79],
    ).createShader(Offset.zero & size));
  }
  @override
  bool shouldRepaint(_SilkPainter oldDelegate) => false;
}

/// The POKROV mark from the brand assets (the same file the app ships).
class PokrovMark extends StatelessWidget {
  const PokrovMark({super.key, this.size = 30, this.color});

  final double size;

  /// Optional tint, e.g. white on the green access card.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      'assets/brand/pokrov_mark_256.png',
      package: 'pokrov_app_ui',
      width: size,
      height: size,
      color: color ?? (Theme.of(context).brightness == Brightness.dark ? pokrovColor(context, PokrovColors.accent) : null),
      colorBlendMode: BlendMode.srcIn,
      semanticLabel: 'POKROV',
    );
  }
}

/// Logo + «POKROV VPN» wordmark, as in the current app header.
class PokrovWordmark extends StatelessWidget {
  const PokrovWordmark({super.key});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PokrovMark(size: 34),
        SizedBox(width: 8),
        Flexible(
          child: Text(
            'POKROV VPN',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textScaler: pokrovTitleScaler(context),
            style: TextStyle(fontFamily: pokrovDisplayFontFamily, fontSize: 16, fontWeight: FontWeight.w700, color: pokrovColor(context, PokrovColors.ink)),
          ),
        ),
      ],
    );
  }
}
