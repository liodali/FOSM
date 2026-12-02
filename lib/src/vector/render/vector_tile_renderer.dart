import 'dart:async';
import 'dart:ui' as ui;

import 'package:fosm/src/vector/mvt/vector_tile.dart';
import 'package:fosm/src/vector/style/css_color.dart';
import 'package:fosm/src/vector/style/expression.dart';
import 'package:fosm/src/vector/style/map_style.dart';
import 'package:fosm/src/vector/style/style_loader.dart';
import 'package:fosm/src/vector/render/vector_dash_diagnostics.dart';
import 'package:fosm/src/vector/render/vector_trace.dart';

/// Maps source-layer coordinates (0..extent of the *source* tile) to pixel
/// coordinates inside the 256px tile being rendered, including the
/// over-zoom case where the source tile is an ancestor at a lower zoom.
class TileTransform {
  /// Pixels per source-unit.
  final double scale;

  /// Sub-tile origin in source units (0 when not over-zoomed).
  final double offsetX;
  final double offsetY;

  const TileTransform({
    required this.scale,
    required this.offsetX,
    required this.offsetY,
  });

  factory TileTransform.forLayer({
    required int z,
    required int x,
    required int y,
    required int srcZ,
    required int extent,
  }) {
    final dz = z - srcZ;
    if (dz <= 0) {
      final unitPx = 256.0 / extent;
      return TileTransform(scale: unitPx, offsetX: 0, offsetY: 0);
    }
    final sub = 1 << dz;
    final extentPerTile = extent / sub;
    final relX = ((x % sub) + sub) % sub;
    final relY = ((y % sub) + sub) % sub;
    return TileTransform(
      scale: 256.0 / extentPerTile,
      offsetX: relX * extentPerTile,
      offsetY: relY * extentPerTile,
    );
  }

  double x(double sourceX) => (sourceX - offsetX) * scale;
  double y(double sourceY) => (sourceY - offsetY) * scale;
}

/// Renders one decoded vector tile into a 256×256 [ui.Picture] following
/// the style's layer order and paint properties.
///
/// Performance: features of a layer are batched into as few paths as
/// possible — one path when the layer's paint properties are
/// feature-independent (the common case), or one per distinct evaluated
/// paint signature for data-driven layers — because per-feature
/// [Canvas.drawPath] calls dominate render time on large tiles.
/// Geometry whose bounds fall entirely outside the tile's pixel window
/// (plus a stroke margin) is culled before path building.
///
/// Symbol layers are skipped here — labels need viewport-level collision
/// layout and are painted by the label overlay instead.
class VectorTileRenderer {
  final LoadedVectorStyle loaded;

  VectorTileRenderer(this.loaded);

  static const double tileSize = 256;

  /// Maximum cooperative work interval before yielding to the event loop.
  static const Duration defaultYieldBudget = Duration(milliseconds: 8);

  /// Logical `z/x/y` of the tile being rendered, set by [renderAsync] so
  /// trace spans and span-log entries correlate per tile. One renderer
  /// instance renders one tile.
  String? _traceTile;

  /// Rendering-attempt id (`<runtimeId>.<sequence>`) supplied by the
  /// runtime, so nested recording spans correlate with the decode attempt
  /// that caused them (return pans and retries reuse coordinates).
  String? _traceAttempt;

  /// Renders the tile asynchronously with a time budget on every platform.
  /// Checkpoints exist between layers, features, and geometry batches so a
  /// single dense source layer cannot monopolise the UI isolate.
  ///
  /// [isRelevant] is checked before work starts and at every cooperative
  /// checkpoint; when it returns `false` the render aborts with
  /// [VectorTileCancelled] so a stale camera generation stops at its next
  /// yield instead of finishing picture recording.
  ///
  /// [yieldBudget] and [yieldControl] are exposed for deterministic tests;
  /// standalone callers can use the defaults. MapView supplies a shared
  /// scheduler through [yieldControl] with a zero local budget.
  Future<ui.Picture> renderAsync({
    required DecodedVectorTile decoded,
    required int srcZ,
    required int z,
    required int x,
    required int y,
    Map<String, ui.Image> rasterTiles = const {},
    Map<String, TileCoord> rasterCoords = const {},
    Duration yieldBudget = defaultYieldBudget,
    Future<void> Function()? yieldControl,
    bool Function()? isRelevant,
    String? traceAttempt,
    int imageSize = 256,
  }) async {
    assert(imageSize > 0);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(
      recorder,
      ui.Rect.fromLTWH(0, 0, imageSize.toDouble(), imageSize.toDouble()),
    )..scale(imageSize / tileSize);
    final ctx = EvaluationContext(zoom: z.toDouble());
    _traceTile = '$z/$x/$y';
    _traceAttempt = traceAttempt;
    // Pre-filter: collect only the layers that will actually draw at
    // this zoom. OpenFreeMap Liberty has 111 layers but typically
    // 50-70 are visible at any zoom — skipping invisible ones up-front
    // avoids re-checking per batch.
    final visible = <StyleLayer>[
      for (final layer in loaded.style.layers)
        if (layer.isVisible && z >= layer.minZoom && z <= layer.maxZoom) layer,
    ];

    final stopwatch = Stopwatch()..start();
    final yieldNow = yieldControl ?? () => Future<void>.delayed(Duration.zero);

    void check() {
      final predicate = isRelevant;
      if (predicate != null && !predicate()) throw const VectorTileCancelled();
    }

    /// Yields when [yieldBudget] elapsed, re-checking relevance after the
    /// resume so work cancelled during a yield stops before more CPU is spent.
    Future<void> maybeYield() async {
      if (stopwatch.elapsed < yieldBudget) return;
      check();
      await yieldNow();
      stopwatch.reset();
      check();
    }

    try {
      check();
      for (final layer in visible) {
        Iterable<void> chunks = const <void>[];
        switch (layer.type) {
          case StyleLayerType.background:
            _paintBackground(canvas, layer, ctx);
          case StyleLayerType.raster:
            _paintRaster(
              canvas,
              layer,
              ctx,
              z,
              x,
              y,
              rasterTiles,
              rasterCoords,
            );
          case StyleLayerType.fill:
            chunks = _paintFillLikeChunks(
              canvas,
              layer,
              decoded,
              srcZ,
              z,
              x,
              y,
              ctx,
              extrusion: false,
            );
          case StyleLayerType.line:
            chunks = _paintLineChunks(
              canvas,
              layer,
              decoded,
              srcZ,
              z,
              x,
              y,
              ctx,
            );
          case StyleLayerType.circle:
            chunks = _paintCircleChunks(
              canvas,
              layer,
              decoded,
              srcZ,
              z,
              x,
              y,
              ctx,
            );
          case StyleLayerType.fillExtrusion:
            chunks = _paintFillLikeChunks(
              canvas,
              layer,
              decoded,
              srcZ,
              z,
              x,
              y,
              ctx,
              extrusion: true,
            );
          case StyleLayerType.symbol:
            continue; // label overlay
          case StyleLayerType.unknown:
            continue;
        }

        // Sync spans end before awaiting a frame; their duration excludes
        // scheduler waits. Layer id identifies style-heavy vs geometry-heavy
        // work when inspecting CPU samples inside a recording chunk.
        final iterator = chunks.iterator;
        while (VectorTrace.syncSpans
            ? VectorTrace.sync(
                'recordChunk.${layer.id}',
                iterator.moveNext,
                tile: _traceTile,
                attempt: _traceAttempt,
              )
            : iterator.moveNext()) {
          await maybeYield();
        }
        await maybeYield();
      }

      return recorder.endRecording();
    } catch (_) {
      // Cancellation or render failure: end the recorder and dispose the
      // partial picture so CanvasKit/Skia resources are released now rather
      // than when the abandoned recorder is garbage collected.
      try {
        recorder.endRecording().dispose();
      } catch (_) {
        // The recorder may already be unusable; the dispose is best-effort.
      }
      rethrow;
    }
  }

  /// Synchronous render for callers that don't need chunking (tests,
  /// or native code paths that already isolate the decode).
  ui.Picture render({
    required DecodedVectorTile decoded,
    required int srcZ,
    required int z,
    required int x,
    required int y,
    Map<String, ui.Image> rasterTiles = const {},
    Map<String, TileCoord> rasterCoords = const {},
  }) {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(
      recorder,
      const ui.Rect.fromLTWH(0, 0, tileSize, tileSize),
    );
    final ctx = EvaluationContext(zoom: z.toDouble());
    _traceTile = '$z/$x/$y';

    for (final layer in loaded.style.layers) {
      if (!layer.isVisible) continue;
      if (z < layer.minZoom || z > layer.maxZoom) continue;

      switch (layer.type) {
        case StyleLayerType.background:
          _paintBackground(canvas, layer, ctx);
        case StyleLayerType.raster:
          _paintRaster(canvas, layer, ctx, z, x, y, rasterTiles, rasterCoords);
        case StyleLayerType.fill:
          _paintFillLike(
            canvas,
            layer,
            decoded,
            srcZ,
            z,
            x,
            y,
            ctx,
            extrusion: false,
          );
        case StyleLayerType.line:
          _paintLines(canvas, layer, decoded, srcZ, z, x, y, ctx);
        case StyleLayerType.circle:
          _paintCircles(canvas, layer, decoded, srcZ, z, x, y, ctx);
        case StyleLayerType.fillExtrusion:
          _paintFillLike(
            canvas,
            layer,
            decoded,
            srcZ,
            z,
            x,
            y,
            ctx,
            extrusion: true,
          );
        case StyleLayerType.symbol:
          break;
        case StyleLayerType.unknown:
          break;
      }
    }

    return recorder.endRecording();
  }

  void _paintBackground(
    ui.Canvas canvas,
    StyleLayer layer,
    EvaluationContext ctx,
  ) {
    final color =
        _styleColor(layer.paint['background-color'], ctx) ??
        const ui.Color(0xFF000000);
    final opacity = _styleNumber(
      layer.paint['background-opacity'],
      ctx,
      fallback: 1,
    ).clamp(0.0, 1.0);
    canvas.drawRect(
      const ui.Rect.fromLTWH(0, 0, tileSize, tileSize),
      ui.Paint()..color = _alpha(color, opacity),
    );
  }

  void _paintRaster(
    ui.Canvas canvas,
    StyleLayer layer,
    EvaluationContext ctx,
    int z,
    int x,
    int y,
    Map<String, ui.Image> rasterTiles,
    Map<String, TileCoord> rasterCoords,
  ) {
    final sourceName = layer.source;
    if (sourceName == null) return;
    final image = rasterTiles[sourceName];
    final coord = rasterCoords[sourceName];
    if (image == null || coord == null) return;

    final opacity = _styleNumber(
      layer.paint['raster-opacity'],
      ctx,
      fallback: 1,
    ).clamp(0.0, 1.0);
    if (opacity <= 0) return;

    // The raster tile may be an ancestor (over-zoom): draw the sub-rect
    // covering this logical tile.
    final dz = z - coord.z;
    final sub = 1 << dz;
    final relX = ((x % sub) + sub) % sub;
    final relY = ((y % sub) + sub) % sub;
    final srcSize = image.width / sub;
    final src = ui.Rect.fromLTWH(
      relX * srcSize,
      relY * srcSize,
      srcSize,
      srcSize,
    );
    canvas.drawImageRect(
      image,
      src,
      const ui.Rect.fromLTWH(0, 0, tileSize, tileSize),
      ui.Paint()
        ..color = const ui.Color(0xFFFFFFFF).withValues(alpha: opacity)
        ..filterQuality = ui.FilterQuality.medium,
    );
  }

  DecodedLayer? _sourceData(StyleLayer layer, DecodedVectorTile decoded) {
    final sourceLayer = layer.sourceLayer;
    if (sourceLayer == null) return null;
    return decoded.layerByName(sourceLayer);
  }

  TileTransform _transformFor(
    DecodedLayer data,
    int srcZ,
    int z,
    int x,
    int y,
  ) => TileTransform.forLayer(
    z: z,
    x: x,
    y: y,
    srcZ: srcZ,
    extent: data.extent,
  );

  // ── Fills (and flat fill-extrusions) ─────────────────────────────────

  void _paintFillLike(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx, {
    required bool extrusion,
  }) {
    for (final _ in _paintFillLikeChunks(
      canvas,
      layer,
      decoded,
      srcZ,
      z,
      x,
      y,
      baseCtx,
      extrusion: extrusion,
    )) {
      // Consume all chunks synchronously.
    }
  }

  Iterable<void> _paintFillLikeChunks(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx, {
    required bool extrusion,
  }) sync* {
    final data = _sourceData(layer, decoded);
    if (data == null || data.features.isEmpty) return;

    final prefix = extrusion ? 'fill-extrusion' : 'fill';
    final colorExpr = layer.paint['$prefix-color'];
    final opacityExpr = layer.paint['$prefix-opacity'];

    final colorIsStatic = !dependsOnProperties(colorExpr);
    final opacityIsStatic = !dependsOnProperties(opacityExpr);

    // A static opacity of 0 retires the layer before any geometry work.
    if (opacityIsStatic) {
      final opacity = _styleNumber(
        opacityExpr,
        baseCtx,
        fallback: 1,
      ).clamp(0.0, 1.0);
      if (opacity <= 0) return;
    }

    final transform = _transformFor(data, srcZ, z, x, y);
    final bounds = const ui.Rect.fromLTWH(-4, -4, tileSize + 8, tileSize + 8);

    final staticColor = colorIsStatic
        ? (_styleColor(colorExpr, baseCtx) ?? const ui.Color(0xFF000000))
        : null;
    final staticOpacity = opacityIsStatic
        ? _styleNumber(opacityExpr, baseCtx, fallback: 1).clamp(0.0, 1.0)
        : 0.0;

    // Batch key → (color, opacity, path). Static layers collapse to one.
    // A record key avoids `(argb << 8)` packing, which overflows 32 bits on
    // dart2js and could merge distinct colors into one batch.
    final groups = <(int, int), _FillBatch>{};

    for (final feature in data.features) {
      yield null;
      if (feature.geomType != MvtGeomType.polygon) continue;
      final featureCtx = EvaluationContext(
        zoom: baseCtx.zoom,
        properties: feature.properties,
        geometryType: feature.geomType.styleName,
      );
      if (!_styleFilter(layer.filter, featureCtx)) continue;

      final ui.Color color;
      final double opacity;
      if (staticColor != null && opacityIsStatic) {
        color = staticColor;
        opacity = staticOpacity;
      } else {
        color =
            _styleColor(colorExpr, featureCtx) ?? const ui.Color(0xFF000000);
        opacity = _styleNumber(
          opacityExpr,
          featureCtx,
          fallback: 1,
        ).clamp(0.0, 1.0);
        if (opacity <= 0) continue;
      }

      final key = (color.toARGB32(), (opacity * 100).round());
      final batch = groups.putIfAbsent(key, () => _FillBatch(color, opacity));
      yield* _addPartsChunks(
        batch.path,
        feature,
        transform,
        bounds,
        close: true,
      );
    }

    for (final batch in groups.values) {
      canvas.drawPath(
        batch.path,
        ui.Paint()..color = _alpha(batch.color, batch.opacity),
      );
    }
  }

  // ── Lines ────────────────────────────────────────────────────────────

  void _paintLines(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx,
  ) {
    for (final _ in _paintLineChunks(
      canvas,
      layer,
      decoded,
      srcZ,
      z,
      x,
      y,
      baseCtx,
    )) {
      // Consume all chunks synchronously.
    }
  }

  Iterable<void> _paintLineChunks(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx,
  ) sync* {
    final data = _sourceData(layer, decoded);
    if (data == null || data.features.isEmpty) return;

    final colorExpr = layer.paint['line-color'];
    final opacityExpr = layer.paint['line-opacity'];
    final widthExpr = layer.paint['line-width'];

    final cache = _StaticPaintCache(
      layer,
      baseCtx,
      traceTile: _traceTile,
      traceAttempt: _traceAttempt,
    );
    final transform = _transformFor(data, srcZ, z, x, y);

    final cap = _strokeCap(cache.raw(baseCtx, layer.layout, 'line-cap'));
    final join = _strokeJoin(cache.raw(baseCtx, layer.layout, 'line-join'));
    final dashRaw = cache.raw(baseCtx, layer.paint, 'line-dasharray');
    final hasDash = dashRaw is List && dashRaw.length >= 2;

    final dataDriven =
        dependsOnProperties(colorExpr) ||
        dependsOnProperties(opacityExpr) ||
        dependsOnProperties(widthExpr);

    final staticWidth = dataDriven
        ? null
        : cache
              .number(baseCtx, layer.paint, 'line-width', fallback: 1)
              .clamp(0.0, 100.0);

    // Cull margin covers stroke bleed past the tile edge.
    final margin = (staticWidth ?? 16) / 2 + 4;
    final bounds = ui.Rect.fromLTWH(
      -margin,
      -margin,
      tileSize + 2 * margin,
      tileSize + 2 * margin,
    );

    final groups = <String, _LineBatch>{};
    ui.Color staticColor = const ui.Color(0xFF000000);
    double staticOpacity = 1, staticWidthValue = 1;

    if (!dataDriven) {
      staticColor =
          cache.color(baseCtx, layer.paint, 'line-color') ??
          const ui.Color(0xFF000000);
      staticOpacity = cache
          .number(baseCtx, layer.paint, 'line-opacity', fallback: 1)
          .clamp(0.0, 1.0);
      staticWidthValue = staticWidth ?? 1;
      if (staticOpacity <= 0 || staticWidthValue <= 0) return;
    }

    for (final feature in data.features) {
      yield null;
      if (feature.geomType != MvtGeomType.lineString) continue;
      final featureCtx = EvaluationContext(
        zoom: baseCtx.zoom,
        properties: feature.properties,
        geometryType: feature.geomType.styleName,
      );
      if (!_styleFilter(layer.filter, featureCtx)) continue;

      final ui.Color color;
      final double opacity, width;
      if (!dataDriven) {
        color = staticColor;
        opacity = staticOpacity;
        width = staticWidthValue;
      } else {
        color =
            _styleColor(colorExpr, featureCtx) ?? const ui.Color(0xFF000000);
        opacity = _styleNumber(
          opacityExpr,
          featureCtx,
          fallback: 1,
        ).clamp(0.0, 1.0);
        width = _styleNumber(
          widthExpr,
          featureCtx,
          fallback: 1,
        ).clamp(0.0, 100.0);
        if (opacity <= 0 || width <= 0) continue;
      }

      final key = '${color.toARGB32()}:$opacity:$width';
      final batch = groups.putIfAbsent(
        key,
        () => _LineBatch(color, opacity, width),
      );
      yield* _addPartsChunks(
        batch.path,
        feature,
        transform,
        bounds,
        close: false,
      );
    }

    for (final batch in groups.values) {
      final paint = ui.Paint()
        ..color = _alpha(batch.color, batch.opacity)
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = batch.width
        ..strokeCap = cap
        ..strokeJoin = join;
      if (hasDash && batch.width >= 0.5) {
        yield* _traceChunks(
          'dash',
          _drawDashedChunks(
            canvas,
            batch.path,
            paint,
            dashRaw,
            batch.width,
            layer.id,
          ),
        );
      } else {
        canvas.drawPath(batch.path, paint);
      }
    }
  }

  // ── Circles ──────────────────────────────────────────────────────────

  void _paintCircles(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx,
  ) {
    for (final _ in _paintCircleChunks(
      canvas,
      layer,
      decoded,
      srcZ,
      z,
      x,
      y,
      baseCtx,
    )) {
      // Consume all chunks synchronously.
    }
  }

  Iterable<void> _paintCircleChunks(
    ui.Canvas canvas,
    StyleLayer layer,
    DecodedVectorTile decoded,
    int srcZ,
    int z,
    int x,
    int y,
    EvaluationContext baseCtx,
  ) sync* {
    final data = _sourceData(layer, decoded);
    if (data == null || data.features.isEmpty) return;

    final cache = _StaticPaintCache(
      layer,
      baseCtx,
      traceTile: _traceTile,
      traceAttempt: _traceAttempt,
    );
    final transform = _transformFor(data, srcZ, z, x, y);

    final dataDriven = const [
      'circle-color',
      'circle-opacity',
      'circle-radius',
    ].any((k) => dependsOnProperties(layer.paint[k]));

    final staticColor =
        cache.color(baseCtx, layer.paint, 'circle-color') ??
        const ui.Color(0xFF000000);
    final staticOpacity = cache
        .number(baseCtx, layer.paint, 'circle-opacity', fallback: 1)
        .clamp(0.0, 1.0);
    final staticRadius = cache
        .number(baseCtx, layer.paint, 'circle-radius', fallback: 5)
        .clamp(0.0, 512.0);
    final strokeWidth = cache
        .number(baseCtx, layer.paint, 'circle-stroke-width', fallback: 0)
        .clamp(0.0, 100.0);
    final strokeColor =
        cache.color(baseCtx, layer.paint, 'circle-stroke-color') ??
        const ui.Color(0xFF000000);
    final strokeOpacity = cache
        .number(baseCtx, layer.paint, 'circle-stroke-opacity', fallback: 1)
        .clamp(0.0, 1.0);

    if (!dataDriven && (staticOpacity <= 0 || staticRadius <= 0)) return;

    final fill = ui.Paint()..color = _alpha(staticColor, staticOpacity);
    final stroke = (strokeWidth > 0 && strokeOpacity > 0)
        ? (ui.Paint()
            ..color = _alpha(strokeColor, strokeOpacity)
            ..style = ui.PaintingStyle.stroke
            ..strokeWidth = strokeWidth)
        : null;

    final margin = staticRadius + strokeWidth + 4;
    final bounds = ui.Rect.fromLTRB(
      -margin,
      -margin,
      tileSize + margin,
      tileSize + margin,
    );

    for (final feature in data.features) {
      yield null;
      final featureCtx = EvaluationContext(
        zoom: baseCtx.zoom,
        properties: feature.properties,
        geometryType: feature.geomType.styleName,
      );
      if (!_styleFilter(layer.filter, featureCtx)) continue;

      double opacity = staticOpacity, radius = staticRadius;
      ui.Color color = staticColor;
      if (dataDriven) {
        opacity = _styleNumber(
          layer.paint['circle-opacity'],
          featureCtx,
          fallback: staticOpacity,
        ).clamp(0.0, 1.0);
        radius = _styleNumber(
          layer.paint['circle-radius'],
          featureCtx,
          fallback: staticRadius,
        ).clamp(0.0, 512.0);
        color =
            _styleColor(layer.paint['circle-color'], featureCtx) ?? staticColor;
        if (opacity <= 0 || radius <= 0) continue;
      }

      var pointCount = 0;
      for (final part in feature.geometry) {
        if (part.length < 2) continue;
        final center = ui.Offset(
          transform.x(part[0]),
          transform.y(part[1]),
        );
        if (!bounds.contains(center)) continue;
        canvas.drawCircle(
          center,
          radius,
          dataDriven ? (ui.Paint()..color = _alpha(color, opacity)) : fill,
        );
        if (stroke != null) canvas.drawCircle(center, radius, stroke);
        pointCount++;
        if (pointCount % 256 == 0) yield null;
      }
    }
  }

  // ── Geometry → path helpers ──────────────────────────────────────────

  /// Adds a feature's geometry to [path], skipping parts whose bounds fall
  /// entirely outside [bounds] (cheap pixel-space pre-test — the raster
  /// would clip them anyway, but they cost path verbs and draw dispatch).
  Iterable<void> _addPartsChunks(
    ui.Path path,
    DecodedFeature feature,
    TileTransform transform,
    ui.Rect bounds, {
    required bool close,
  }) => _traceChunks(
    'geometry',
    _addPartsWork(path, feature, transform, bounds, close: close),
  );

  Iterable<void> _addPartsWork(
    ui.Path path,
    DecodedFeature feature,
    TileTransform transform,
    ui.Rect bounds, {
    required bool close,
  }) sync* {
    var verbs = 0;
    for (final part in feature.geometry) {
      if (part.length < 4) {
        if (!close && part.length >= 2) {
          // Degenerate single-segment line: keep it for round-cap dots.
          final px = transform.x(part[0]);
          final py = transform.y(part[1]);
          if (px < bounds.left || px > bounds.right) continue;
          if (py < bounds.top || py > bounds.bottom) continue;
          path.moveTo(px, py);
          path.lineTo(px, py);
        }
        continue;
      }
      // Stop scanning as soon as the accumulated bounds overlap. Bounds only
      // grow, so later vertices cannot make this part eligible for culling.
      // Entirely off-tile parts still yield while scanning (before any verbs).
      var minX = double.infinity, minY = double.infinity;
      var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
      var outside = true;
      for (var i = 0; i + 1 < part.length; i += 2) {
        final px = transform.x(part[i]);
        final py = transform.y(part[i + 1]);
        if (px < minX) minX = px;
        if (px > maxX) maxX = px;
        if (py < minY) minY = py;
        if (py > maxY) maxY = py;
        if (maxX >= bounds.left &&
            minX <= bounds.right &&
            maxY >= bounds.top &&
            minY <= bounds.bottom) {
          outside = false;
          break;
        }
        verbs++;
        if (verbs % 512 == 0) yield null;
      }
      if (outside) continue;
      for (var i = 0; i + 1 < part.length; i += 2) {
        final px = transform.x(part[i]);
        final py = transform.y(part[i + 1]);
        if (i == 0) {
          path.moveTo(px, py);
        } else {
          path.lineTo(px, py);
        }
        verbs++;
        if (verbs % 512 == 0) yield null;
      }
      if (close) path.close();
    }
  }

  /// Flutter has no dash API — walk path metrics and stroke the "on"
  /// segments. Dash values are multiples of the line width (style spec).
  Iterable<void> _drawDashedChunks(
    ui.Canvas canvas,
    ui.Path path,
    ui.Paint paint,
    List<dynamic> dash,
    double width,
    String layerId,
  ) sync* {
    VectorDashStats? stats() =>
        VectorDashDiagnostics.row(_traceTile, _traceAttempt, layerId);
    final clock = VectorDashDiagnostics.enabled ? Stopwatch() : null;
    final pattern = <double>[
      for (final v in dash) (v is num ? v.toDouble() : 0.0) * width,
    ];
    final anyPositive = pattern.any((v) => v > 0);
    if (!anyPositive) {
      final diagnostic = VectorDashDiagnostics.enabled ? stats() : null;
      if (diagnostic != null) diagnostic.solidFallbacks++;
      canvas.drawPath(path, paint);
      return;
    }

    var segments = 0;
    const cullOffscreen = bool.fromEnvironment('fosm.vectorDashCull');
    // Stroke can reach miterLimit * half-width from its centerline. Two
    // extra logical pixels cover antialiasing and numerical uncertainty.
    final strokeMargin =
        width * (paint.strokeMiterLimit > 2 ? paint.strokeMiterLimit : 2) / 2 +
        2;
    for (final metric in path.computeMetrics()) {
      final contourStats = VectorDashDiagnostics.enabled ? stats() : null;
      if (contourStats != null) contourStats.contours++;
      // Advancing the native metric iterator is indivisible, but extraction
      // and draw dispatch must not monopolise the rest of a frame.
      yield null;
      var distance = 0.0;
      var segment = 0;
      var draw = true;
      final length = metric.length;
      while (distance < length) {
        final diagnostic = VectorDashDiagnostics.enabled ? stats() : null;
        if (diagnostic != null) diagnostic.patternSteps++;
        final segmentLength = pattern[segment % pattern.length];
        final next = (distance + segmentLength).clamp(0.0, length);
        if (draw && segmentLength > 0) {
          var outside = false;
          if (cullOffscreen && strokeMargin.isFinite && next.isFinite) {
            // Every point on a dash is within its arc length of its start.
            // This conservative square avoids extracting the path solely
            // to discover its bounds. Fall back for unknown/huge values.
            final radius = next - distance + strokeMargin;
            final tangent = metric.getTangentForOffset(distance);
            if (tangent != null &&
                radius.isFinite &&
                radius >= 0 &&
                radius < 1e6) {
              final p = tangent.position;
              if (p.dx.isFinite &&
                  p.dy.isFinite &&
                  p.dx.abs() < 1e6 &&
                  p.dy.abs() < 1e6) {
                outside =
                    p.dx + radius < 0 ||
                    p.dy + radius < 0 ||
                    p.dx - radius > tileSize ||
                    p.dy - radius > tileSize;
              }
            }
          }
          if (outside) {
            if (diagnostic != null) {
              diagnostic.culledExtractions++;
              // Diagnostic captures independently check the candidate's
              // decision against the extracted path's expanded bounds.
              // This extra extraction must never run in clean comparisons.
              final rect = metric.extractPath(distance, next).getBounds();
              if (!_dashBoundsOutside(rect, strokeMargin)) {
                diagnostic.culledUnproven++;
              }
            }
          } else if (diagnostic == null) {
            canvas.drawPath(metric.extractPath(distance, next), paint);
          } else {
            clock!
              ..reset()
              ..start();
            final segmentPath = metric.extractPath(distance, next);
            clock.stop();
            diagnostic.extractionTicks += clock.elapsedTicks;
            diagnostic.extractions++;
            // Diagnostic only: account for possible stroke joins/caps and
            // antialiasing before declaring a dash outside the tile. Do not
            // rely on Rect.overlaps: horizontal/vertical path bounds can
            // have zero height/width while still contributing pixels.
            final rect = segmentPath.getBounds();
            final margin = strokeMargin;
            if (!rect.left.isFinite ||
                !rect.top.isFinite ||
                !rect.right.isFinite ||
                !rect.bottom.isFinite ||
                !margin.isFinite) {
              diagnostic.unknownBounds++;
            } else if (_dashBoundsOutside(rect, margin)) {
              diagnostic.offscreenExtractions++;
            }
            clock
              ..reset()
              ..start();
            canvas.drawPath(segmentPath, paint);
            clock.stop();
            diagnostic.drawDispatchTicks += clock.elapsedTicks;
          }
        }
        distance = next;
        segment++;
        draw = !draw;
        segments++;
        if (segments % 64 == 0) yield null;
        if (segmentLength <= 0 && segment > pattern.length * 2) break;
      }
    }
  }

  static bool _dashBoundsOutside(ui.Rect rect, double margin) =>
      rect.left.isFinite &&
      rect.top.isFinite &&
      rect.right.isFinite &&
      rect.bottom.isFinite &&
      margin.isFinite &&
      (rect.right < -margin ||
          rect.bottom < -margin ||
          rect.left > tileSize + margin ||
          rect.top > tileSize + margin);

  static ui.Color _alpha(ui.Color color, double opacity) =>
      color.withValues(alpha: color.a * opacity.clamp(0.0, 1.0));

  static ui.StrokeCap _strokeCap(dynamic value) => switch (value) {
    'round' => ui.StrokeCap.round,
    'square' => ui.StrokeCap.square,
    _ => ui.StrokeCap.butt,
  };

  static ui.StrokeJoin _strokeJoin(dynamic value) => switch (value) {
    'round' => ui.StrokeJoin.round,
    'bevel' => ui.StrokeJoin.bevel,
    _ => ui.StrokeJoin.miter,
  };

  ui.Color? _styleColor(dynamic expr, EvaluationContext ctx) =>
      VectorTrace.syncSpans
      ? VectorTrace.sync(
          'style',
          () => evaluateColorExpr(expr, ctx),
          tile: _traceTile,
          attempt: _traceAttempt,
        )
      : evaluateColorExpr(expr, ctx);

  double _styleNumber(
    dynamic expr,
    EvaluationContext ctx, {
    required double fallback,
  }) => VectorTrace.syncSpans
      ? VectorTrace.sync(
          'style',
          () => evaluateNumExpr(expr, ctx, fallback: fallback),
          tile: _traceTile,
          attempt: _traceAttempt,
        )
      : evaluateNumExpr(expr, ctx, fallback: fallback);

  bool _styleFilter(dynamic filter, EvaluationContext ctx) =>
      VectorTrace.syncSpans
      ? VectorTrace.sync(
          'style',
          () => matchesFilter(filter, ctx),
          tile: _traceTile,
          attempt: _traceAttempt,
        )
      : matchesFilter(filter, ctx);

  Iterable<void> _traceChunks(String name, Iterable<void> chunks) =>
      VectorTrace.syncSpans ? _tracedChunks(name, chunks) : chunks;

  Iterable<void> _tracedChunks(String name, Iterable<void> chunks) sync* {
    final iterator = chunks.iterator;
    while (VectorTrace.sync(
      name,
      iterator.moveNext,
      tile: _traceTile,
      attempt: _traceAttempt,
    )) {
      yield null;
    }
  }
}

class _FillBatch {
  final ui.Color color;
  final double opacity;

  /// nonZero (MVT exterior-CW / hole-CCW winding) so overlapping polygons
  /// of the same batch union instead of XOR-ing holes into each other.
  final ui.Path path = ui.Path();

  _FillBatch(this.color, this.opacity);
}

class _LineBatch {
  final ui.Color color;
  final double opacity;
  final double width;
  final ui.Path path = ui.Path();

  _LineBatch(this.color, this.opacity, this.width);
}

/// Caches paint values that only depend on zoom (not on feature
/// properties), so they are evaluated once per layer per tile instead of
/// once per feature.
class _StaticPaintCache {
  final EvaluationContext baseCtx;
  final String? traceTile;
  final String? traceAttempt;
  final Map<String, dynamic> _cache = {};

  _StaticPaintCache(
    StyleLayer layer,
    this.baseCtx, {
    this.traceTile,
    this.traceAttempt,
  });

  dynamic raw(
    EvaluationContext featureCtx,
    Map<String, dynamic> props,
    String key,
  ) {
    final expr = props[key];
    if (expr == null) return null;
    if (dependsOnProperties(expr)) {
      return VectorTrace.syncSpans
          ? VectorTrace.sync(
              'style',
              () => evaluateExpression(expr, featureCtx),
              tile: traceTile,
              attempt: traceAttempt,
            )
          : evaluateExpression(expr, featureCtx);
    }
    if (VectorTrace.syncSpans) {
      return _cache.putIfAbsent(
        key,
        () => VectorTrace.sync(
          'style',
          () => evaluateExpression(expr, baseCtx),
          tile: traceTile,
          attempt: traceAttempt,
        ),
      );
    }
    return _cache.putIfAbsent(key, () => evaluateExpression(expr, baseCtx));
  }

  double number(
    EvaluationContext featureCtx,
    Map<String, dynamic> props,
    String key, {
    required double fallback,
  }) {
    final value = raw(featureCtx, props, key);
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? fallback;
    return fallback;
  }

  ui.Color? color(
    EvaluationContext featureCtx,
    Map<String, dynamic> props,
    String key,
  ) {
    final value = raw(featureCtx, props, key);
    if (value is ui.Color) return value;
    if (value is String) return parseCssColor(value);
    return null;
  }
}

// Keep expression spans outside the recursive evaluator: one event per paint
// value/filter, rather than one event for every expression-tree node. The
// helpers below are instance methods so each span carries the logical tile
// being rendered (see [_traceTile]).
