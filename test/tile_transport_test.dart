import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fosm/src/api/geo_point.dart';
import 'package:fosm/src/api/lane_budget.dart' show LaneBudget;
import 'package:fosm/src/api/map_load_state.dart'
    show TileFailureKind, TileLoadException;
import 'package:fosm/src/api/tile.dart';
import 'package:fosm/src/api/tile_manager.dart';
import 'package:fosm/src/isolate/http_fetch.dart';
import 'package:fosm/src/isolate/http_isolate.dart'
    if (dart.library.io) 'package:fosm/src/isolate/http_isolate_native.dart';
import 'package:fosm/src/isolate/tile_transport.dart';

Future<void> _flush(WidgetTester tester, {int turns = 20}) async {
  await tester.runAsync(() async {
    for (var i = 0; i < turns; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  });
  await tester.pump();
}

final Uint8List fakeTilePng = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

TileHttpTransport _transport(List<String> urls) => TileHttpTransport(
      fetch: (url, {required requestTimeout, handle}) async {
        urls.add(url);
        return HttpFetchResult(
            fakeTilePng, const Duration(milliseconds: 42));
      },
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('TileHttpTransport (injected tile transport)', () {
    testWidgets('a transport replaces the worker for tile downloads', (
      tester,
    ) async {
      final urls = <String>[];
      final manager = TileManager.init(
        width: 512,
        height: 512,
        centerLatLng: const LatLng(latitude: 0, longitude: 0),
        zoom: 12,
        urlBuilder: (z, x, y) => 'https://tiles.example.org/$z/$x/$y.pbf',
        decoder: (bytes, z, x, y) => Tile.decodeImage(bytes),
        tilePadding: 0,
        preloadAdjacentZoom: false,
        transport: _transport(urls),
      );
      addTearDown(manager.dispose);
      manager.calculate();
      await _flush(tester);

      expect(urls, isNotEmpty);
      expect(urls.first, contains('tiles.example.org'),
          reason: 'tile downloads go through the injected transport');
      expect(manager.visibleTileCount, greaterThan(0));
      expect(manager.loadState?.failedTiles, 0);
    });

    testWidgets('first-byte timing reaches the lane budget', (tester) async {
      final urls = <String>[];
      final lines = <String>[];
      final previousSink = LaneBudget.debugSink;
      LaneBudget.debugSink = lines.add;
      addTearDown(() => LaneBudget.debugSink = previousSink);
      final manager = TileManager.init(
        width: 512,
        height: 512,
        centerLatLng: const LatLng(latitude: 0, longitude: 0),
        zoom: 12,
        urlBuilder: (z, x, y) => 'https://tiles.example.org/$z/$x/$y.pbf',
        decoder: (bytes, z, x, y) => Tile.decodeImage(bytes),
        tilePadding: 0,
        preloadAdjacentZoom: false,
        transport: _transport(urls),
        laneBudget: LaneBudget(minimumRateSpanUs: 0),
      );
      addTearDown(manager.dispose);
      manager.calculate();
      await _flush(tester);

      expect(
        lines.any((line) => line.contains('ttfb=42ms')),
        true,
        reason:
            'the transport reports header latency like the worker does; '
            'a transport that omits it silently degrades the lanes',
      );
    });

    testWidgets('cancellation settles the request and the transport sees it',
        (tester) async {
      final cancelled = <bool>[];
      final manager = TileManager.init(
        width: 512,
        height: 512,
        centerLatLng: const LatLng(latitude: 0, longitude: 0),
        zoom: 12,
        urlBuilder: (z, x, y) => 'https://tiles.example.org/$z/$x/$y.pbf',
        decoder: (bytes, z, x, y) => Tile.decodeImage(bytes),
        tilePadding: 0,
        preloadAdjacentZoom: false,
        transport: TileHttpTransport(
          fetch: (url, {required requestTimeout, handle}) async {
            final h = handle!;
            h.attach(() => cancelled.add(h.isCancelled));
            // Never completes on its own: the cancel must settle the fetch.
            await Completer<HttpFetchResult>().future;
            throw StateError('unreachable');
          },
        ),
      );
      addTearDown(manager.dispose);
      manager.calculate();
      await _flush(tester);
      // The manager drops the camera's jobs between generations; a dispose
      // cancels every outstanding handle.
      manager.dispose();
      await _flush(tester, turns: 4);
      expect(cancelled, isNotEmpty,
          reason: 'the transport must observe cancellation, like the worker');
    });

    test('transportTimeout throws the shared timeout exception', () async {
      await expectLater(
        transportTimeout(Completer<void>().future, const Duration(milliseconds: 20)),
        throwsA(isA<TileLoadException>()
            .having((e) => e.kind, 'kind', TileFailureKind.timeout)),
      );
    });

    testWidgets('an injected transport keeps the HTTP worker unspawned',
        (tester) async {
      final unspawned = HttpIsolate();
      final manager = TileManager.init(
        width: 512,
        height: 512,
        centerLatLng: const LatLng(latitude: 0, longitude: 0),
        zoom: 12,
        urlBuilder: (z, x, y) => 'https://tiles.example.org/$z/$x/$y.pbf',
        decoder: (bytes, z, x, y) => Tile.decodeImage(bytes),
        tilePadding: 0,
        preloadAdjacentZoom: false,
        transport: _transport(<String>[]),
        httpIsolate: unspawned,
      );
      addTearDown(manager.dispose);
      manager.calculate();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)));
      await _flush(tester);

      expect(unspawned.isReady, false,
          reason: 'the transport replaces the worker entirely; spawning the '
              'isolate would contradict that and spend startup work the run '
              'never uses');
    });

    testWidgets('without a transport the worker still spawns', (tester) async {
      final spawned = HttpIsolate();
      final manager = TileManager.init(
        width: 512,
        height: 512,
        centerLatLng: const LatLng(latitude: 0, longitude: 0),
        zoom: 12,
        urlBuilder: (z, x, y) => 'https://tiles.example.org/$z/$x/$y.pbf',
        decoder: (bytes, z, x, y) => Tile.decodeImage(bytes),
        tilePadding: 0,
        preloadAdjacentZoom: false,
        httpIsolate: spawned,
      );
      addTearDown(manager.dispose);
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (!spawned.isReady && DateTime.now().isBefore(deadline)) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      expect(spawned.isReady, true,
          reason: 'the gate must not over-block: the worker spawns when it '
              'is the download path');
    });
  });
}

