import 'package:flutter/widgets.dart';

import 'package:fosm/src/api/map_ui_style.dart';

import 'package:fosm/src/view/control_painters.dart';

/// Floating zoom controls overlay (+/− buttons).
///
/// Styled after Google Maps: semi-transparent white background,
/// rounded corners, subtle shadow. Disabled buttons are grayed out.
///
/// ### Usage
/// ```dart
/// Stack(
///   children: [
///     MapView(...),
///     MapZoomControls(
///       zoom: 7,
///       minZoom: 1,
///       maxZoom: 19,
///       onZoomIn: () => zoomIn(),
///       onZoomOut: () => zoomOut(),
///     ),
///   ],
/// )
/// ```
///
/// Or just pass `showZoomControls: true` to [MapView] and it handles
/// everything automatically.
class MapZoomControls extends StatelessWidget {
  /// Current zoom level.
  final num zoom;

  /// Minimum allowed zoom.
  final int minZoom;

  /// Maximum allowed zoom.
  final int maxZoom;

  /// Called when the user taps the + button.
  final VoidCallback onZoomIn;

  /// Called when the user taps the − button.
  final VoidCallback onZoomOut;

  /// Position of the controls on the map.
  final Alignment alignment;

  const MapZoomControls({
    super.key,
    required this.zoom,
    required this.minZoom,
    required this.maxZoom,
    required this.onZoomIn,
    required this.onZoomOut,
    this.alignment = Alignment.bottomRight,
  });

  @override
  Widget build(BuildContext context) {
    final atMin = zoom <= minZoom;
    final atMax = zoom >= maxZoom;
    final ui = MapUiStyle.of(context);

    Widget button(String label, bool plus, bool disabled, VoidCallback cb) =>
        ControlButton(
          label: label,
          onTap: disabled ? null : cb,
          child: CustomPaint(
            size: const Size.square(24),
            painter: PlusMinusPainter(
              color: disabled
                  ? ui.controlDisabledColor
                  : ui.controlForegroundColor,
              vertical: plus,
            ),
          ),
        );

    return Align(
      alignment: alignment,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            boxShadow: controlShadow(ui.controlShadowColor),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: DecoratedBox(
              decoration: BoxDecoration(color: ui.controlBackgroundColor),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  button('Zoom in', true, atMax, onZoomIn),
                  SizedBox(
                    width: 32,
                    height: 1,
                    child: ColoredBox(color: ui.controlDividerColor),
                  ),
                  button('Zoom out', false, atMin, onZoomOut),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
