import 'package:flutter/widgets.dart';

/// Colors of everything fosm draws on top of the tiles: the zoom and
/// recenter controls, default cluster badges, the user-location dot, the
/// scale bar, the default error panel and the attribution label.
///
/// fosm depends on no design system, so nothing here follows an app theme
/// automatically. Pass a style to [MapView.uiStyle] to match your app:
///
/// ```dart
/// MapView(
///   latLng: center,
///   zoom: 12,
///   uiStyle: const MapUiStyle(
///     accentColor: Color(0xFF6750A4),
///     clusterColor: Color(0xFF6750A4),
///     userLocationColor: Color(0xFF6750A4),
///   ),
/// )
/// ```
///
/// Widgets built inside the map read it with [MapUiStyle.of]; outside a
/// map that falls back to the defaults below.
@immutable
class MapUiStyle {
  const MapUiStyle({
    this.controlBackgroundColor = const Color(0xEBFFFFFF),
    this.controlForegroundColor = const Color(0xFF424242),
    this.controlDisabledColor = const Color(0xFFBDBDBD),
    this.controlDividerColor = const Color(0xFFE0E0E0),
    this.controlShadowColor = const Color(0x26000000),
    this.accentColor = const Color(0xFF1976D2),
    this.clusterColor = const Color(0xFF1976D2),
    this.clusterBorderColor = const Color(0xFFFFFFFF),
    this.clusterTextColor = const Color(0xFFFFFFFF),
    this.userLocationColor = const Color(0xFF1976D2),
    this.userLocationStaleColor = const Color(0xFF9E9E9E),
    this.userLocationBorderColor = const Color(0xFFFFFFFF),
    this.scaleBarColor = const Color(0xDD000000),
    this.scaleBarBackgroundColor = const Color(0xEBFFFFFF),
    this.placeholderColor = const Color(0xFFF5F5F5),
    this.attributionTextColor = const Color(0x99000000),
    this.attributionBackgroundColor = const Color(0xB3FFFFFF),
  });

  /// Fill of the zoom, recenter and error panels.
  final Color controlBackgroundColor;

  /// Control glyphs and error message text.
  final Color controlForegroundColor;

  /// Glyphs of controls that cannot act (at a zoom limit, no fix yet).
  final Color controlDisabledColor;

  /// Line between the zoom-in and zoom-out buttons.
  final Color controlDividerColor;

  /// Drop shadow under control panels.
  final Color controlShadowColor;

  /// Active state: the recenter glyph while following, the Retry action.
  final Color accentColor;

  /// Fill, ring and count text of the default cluster badge. A
  /// [MarkerClusterOptions.builder] replaces the badge entirely.
  final Color clusterColor;
  final Color clusterBorderColor;
  final Color clusterTextColor;

  /// The position dot, bearing arrow and accuracy circle.
  final Color userLocationColor;

  /// The dot while the location stream reports an error (last known fix).
  final Color userLocationStaleColor;

  /// Ring around the position dot.
  final Color userLocationBorderColor;

  /// Scale bar ruler and label, and its backdrop.
  final Color scaleBarColor;
  final Color scaleBarBackgroundColor;

  /// Map background before a vector style or tiles have loaded.
  final Color placeholderColor;

  /// Provider attribution label and its backdrop.
  final Color attributionTextColor;
  final Color attributionBackgroundColor;

  /// The style of the enclosing map, or the defaults outside one.
  static MapUiStyle of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MapUiStyleScope>()?.style ??
      const MapUiStyle();

  MapUiStyle copyWith({
    Color? controlBackgroundColor,
    Color? controlForegroundColor,
    Color? controlDisabledColor,
    Color? controlDividerColor,
    Color? controlShadowColor,
    Color? accentColor,
    Color? clusterColor,
    Color? clusterBorderColor,
    Color? clusterTextColor,
    Color? userLocationColor,
    Color? userLocationStaleColor,
    Color? userLocationBorderColor,
    Color? scaleBarColor,
    Color? scaleBarBackgroundColor,
    Color? placeholderColor,
    Color? attributionTextColor,
    Color? attributionBackgroundColor,
  }) => MapUiStyle(
    controlBackgroundColor:
        controlBackgroundColor ?? this.controlBackgroundColor,
    controlForegroundColor:
        controlForegroundColor ?? this.controlForegroundColor,
    controlDisabledColor: controlDisabledColor ?? this.controlDisabledColor,
    controlDividerColor: controlDividerColor ?? this.controlDividerColor,
    controlShadowColor: controlShadowColor ?? this.controlShadowColor,
    accentColor: accentColor ?? this.accentColor,
    clusterColor: clusterColor ?? this.clusterColor,
    clusterBorderColor: clusterBorderColor ?? this.clusterBorderColor,
    clusterTextColor: clusterTextColor ?? this.clusterTextColor,
    userLocationColor: userLocationColor ?? this.userLocationColor,
    userLocationStaleColor:
        userLocationStaleColor ?? this.userLocationStaleColor,
    userLocationBorderColor:
        userLocationBorderColor ?? this.userLocationBorderColor,
    scaleBarColor: scaleBarColor ?? this.scaleBarColor,
    scaleBarBackgroundColor:
        scaleBarBackgroundColor ?? this.scaleBarBackgroundColor,
    placeholderColor: placeholderColor ?? this.placeholderColor,
    attributionTextColor: attributionTextColor ?? this.attributionTextColor,
    attributionBackgroundColor:
        attributionBackgroundColor ?? this.attributionBackgroundColor,
  );

  List<Color> get _fields => [
    controlBackgroundColor,
    controlForegroundColor,
    controlDisabledColor,
    controlDividerColor,
    controlShadowColor,
    accentColor,
    clusterColor,
    clusterBorderColor,
    clusterTextColor,
    userLocationColor,
    userLocationStaleColor,
    userLocationBorderColor,
    scaleBarColor,
    scaleBarBackgroundColor,
    placeholderColor,
    attributionTextColor,
    attributionBackgroundColor,
  ];

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MapUiStyle) return false;
    final a = _fields, b = other._fields;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_fields);
}

/// Provides a [MapUiStyle] to the map's overlay widgets. [MapView] inserts
/// one; wrap standalone [MapZoomControls] or [MapLocationControl] in one
/// to style them outside a map.
class MapUiStyleScope extends InheritedWidget {
  const MapUiStyleScope({super.key, required this.style, required super.child});

  final MapUiStyle style;

  @override
  bool updateShouldNotify(MapUiStyleScope oldWidget) =>
      oldWidget.style != style;
}
