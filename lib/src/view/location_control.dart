import 'package:flutter/widgets.dart';

import 'package:fosm/src/api/map_ui_style.dart';

import 'package:fosm/src/api/map_location_controller.dart';
import 'package:fosm/src/view/control_painters.dart';

/// Recenter/follow button, also available as MapView's built-in overlay.
class MapLocationControl extends StatelessWidget {
  const MapLocationControl({
    super.key,
    required this.controller,
    this.alignment = Alignment.bottomRight,
    this.padding = const EdgeInsets.fromLTRB(16, 16, 16, 120),
  });

  final MapLocationController controller;
  final Alignment alignment;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final ui = MapUiStyle.of(context);
      final hasFix = controller.location != null;
      final following = controller.isFollowing;
      final canFollow = hasFix && controller.error == null;
      final tooltip = controller.error != null
          ? 'Location unavailable'
          : !hasFix
          ? 'Waiting for location'
          : following
          ? 'Following location'
          : 'Recenter and follow location';
      return SafeArea(
        child: Align(
          alignment: alignment,
          child: Padding(
            padding: padding,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: ui.controlBackgroundColor,
                borderRadius: BorderRadius.circular(8),
                boxShadow: controlShadow(ui.controlShadowColor),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ControlButton(
                  label: tooltip,
                  onTap: canFollow ? controller.follow : null,
                  child: CustomPaint(
                    size: const Size.square(24),
                    painter: LocateGlyphPainter(
                      color: canFollow
                          ? (following
                                ? ui.accentColor
                                : ui.controlForegroundColor)
                          : ui.controlDisabledColor,
                      filled: following,
                      slashed: controller.error != null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
