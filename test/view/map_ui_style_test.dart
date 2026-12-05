import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fosm/fosm.dart';

Widget _host(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(data: const MediaQueryData(), child: child),
    );

void main() {
  test('copyWith changes only the named colors', () {
    const base = MapUiStyle();
    final purple = base.copyWith(accentColor: const Color(0xFF6750A4));
    expect(purple.accentColor, const Color(0xFF6750A4));
    expect(purple.clusterColor, base.clusterColor);
    expect(purple, isNot(base));
    expect(base.copyWith(), base);
    expect(base.copyWith().hashCode, base.hashCode);
  });

  testWidgets('of() falls back to defaults outside a map', (tester) async {
    late MapUiStyle seen;
    await tester.pumpWidget(Builder(builder: (context) {
      seen = MapUiStyle.of(context);
      return const SizedBox();
    }));
    expect(seen, const MapUiStyle());
  });

  testWidgets('standalone zoom controls take colors from the scope',
      (tester) async {
    const style = MapUiStyle(
      controlBackgroundColor: Color(0xFF101010),
      controlDividerColor: Color(0xFF202020),
    );
    await tester.pumpWidget(_host(MapUiStyleScope(
      style: style,
      child: MapZoomControls(
        zoom: 5,
        minZoom: 1,
        maxZoom: 19,
        onZoomIn: () {},
        onZoomOut: () {},
      ),
    )));
    final fills = tester
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .map((b) => (b.decoration as BoxDecoration).color);
    expect(fills, contains(const Color(0xFF101010)));
    expect(
      tester
          .widgetList<ColoredBox>(find.byType(ColoredBox))
          .map((b) => b.color),
      contains(const Color(0xFF202020)),
    );
    expect(find.bySemanticsLabel('Zoom in'), findsOneWidget);
    expect(find.bySemanticsLabel('Zoom out'), findsOneWidget);
  });

  testWidgets('zoom buttons stop acting at the zoom limits', (tester) async {
    var ins = 0, outs = 0;
    await tester.pumpWidget(_host(MapZoomControls(
      zoom: 19,
      minZoom: 1,
      maxZoom: 19,
      onZoomIn: () => ins++,
      onZoomOut: () => outs++,
    )));
    await tester.tap(find.bySemanticsLabel('Zoom in'));
    await tester.tap(find.bySemanticsLabel('Zoom out'));
    expect((ins, outs), (0, 1));
  });

  testWidgets('a vector map shows no default loading widget, only the '
      'placeholder color', (tester) async {
    await tester.pumpWidget(_host(const MapView(
      latLng: LatLng(latitude: 0, longitude: 0),
      zoom: 3,
      // Never resolves inside the test, so the style placeholder stays up.
      vectorStyle: VectorMapStyle(
        id: 'pending',
        styleUrl: 'https://127.0.0.1:9/never.json',
      ),
      uiStyle: MapUiStyle(placeholderColor: Color(0xFF123456)),
    )));
    await tester.pump();
    expect(
      tester
          .widgetList<ColoredBox>(find.byType(ColoredBox))
          .map((b) => b.color),
      contains(const Color(0xFF123456)),
    );
    expect(find.byType(Text), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
