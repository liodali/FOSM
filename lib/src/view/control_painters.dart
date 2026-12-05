import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Drop shadow under the built-in control panels.
List<BoxShadow> controlShadow(Color color) => [
  BoxShadow(color: color, blurRadius: 6, offset: const Offset(0, 2)),
];

/// A tappable control cell: no ink, a pressed-state tint, a semantics
/// button with [label], and no reaction when [onTap] is null.
class ControlButton extends StatefulWidget {
  const ControlButton({
    super.key,
    required this.label,
    required this.onTap,
    required this.child,
    this.size = 44,
  });

  final String label;
  final VoidCallback? onTap;
  final Widget child;
  final double size;

  @override
  State<ControlButton> createState() => _ControlButtonState();
}

class _ControlButtonState extends State<ControlButton> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed != value) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onTapDown: enabled ? (_) => _setPressed(true) : null,
        onTapUp: enabled ? (_) => _setPressed(false) : null,
        onTapCancel: enabled ? () => _setPressed(false) : null,
        child: ColoredBox(
          color: _pressed ? const Color(0x14000000) : const Color(0x00000000),
          child: SizedBox.square(
            dimension: widget.size,
            child: Center(child: widget.child),
          ),
        ),
      ),
    );
  }
}

/// A `+` (with [vertical]) or `−` glyph.
class PlusMinusPainter extends CustomPainter {
  const PlusMinusPainter({required this.color, required this.vertical});

  final Color color;
  final bool vertical;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final c = size.center(Offset.zero);
    final r = size.shortestSide * 0.34;
    canvas.drawLine(c.translate(-r, 0), c.translate(r, 0), paint);
    if (vertical) canvas.drawLine(c.translate(0, -r), c.translate(0, r), paint);
  }

  @override
  bool shouldRepaint(PlusMinusPainter old) =>
      old.color != color || old.vertical != vertical;
}

/// The recenter glyph: a ring with four crosshair ticks, a filled center
/// when [filled], and a diagonal slash when [slashed].
class LocateGlyphPainter extends CustomPainter {
  const LocateGlyphPainter({
    required this.color,
    this.filled = false,
    this.slashed = false,
  });

  final Color color;
  final bool filled;
  final bool slashed;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final c = size.center(Offset.zero);
    final s = size.shortestSide;
    final ring = s * 0.30;
    canvas.drawCircle(c, ring, stroke);
    for (var i = 0; i < 4; i++) {
      final a = i * math.pi / 2;
      final dir = Offset(math.cos(a), math.sin(a));
      canvas.drawLine(c + dir * ring, c + dir * (s * 0.45), stroke);
    }
    if (filled) {
      canvas.drawCircle(c, s * 0.13, Paint()..color = color);
    }
    if (slashed) {
      canvas.drawLine(
        c.translate(-s * 0.38, -s * 0.38),
        c.translate(s * 0.38, s * 0.38),
        stroke,
      );
    }
  }

  @override
  bool shouldRepaint(LocateGlyphPainter old) =>
      old.color != color || old.filled != filled || old.slashed != slashed;
}
