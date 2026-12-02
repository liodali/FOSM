import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import 'package:fosm/src/common/tile_work_scheduler.dart';
import 'package:fosm/src/api/tile.dart' show Tile;
import 'package:fosm/src/api/map_load_state.dart';
import 'package:fosm/src/api/tile_source.dart'
    show
        TileDecodeAborted,
        TileDecoder,
        TileFetcher,
        TilePayloadException,
        TileResourceKeyBuilder,
        downloadTileBytes,
        MapRequestSession;
import 'package:fosm/src/isolate/mvt_isolate.dart'
    if (dart.library.io) 'package:fosm/src/isolate/mvt_isolate_native.dart';
import 'package:fosm/src/isolate/mvt_worker.dart';
import 'package:fosm/src/vector/mvt/vector_tile.dart';
import 'package:fosm/src/vector/style/map_style.dart' show StyleLayerType;
import 'package:fosm/src/vector/style/style_loader.dart';
import 'package:fosm/src/vector/render/label_overlay.dart';
import 'package:fosm/src/vector/render/sprite_atlas.dart';
import 'package:fosm/src/vector/render/vector_tile_renderer.dart';
import 'package:fosm/src/vector/render/vector_trace.dart';

/// A parsed source tile, shared by every logical tile that over-zooms from
/// it (e.g. four z15 tiles reading one z14 source tile parse it once).
class ParsedVectorTile {
  final DecodedVectorTile decoded;

  /// Zoom of the actual source tile ([decoded]'s coordinates).
  final int srcZ;

  /// [decoded.estimatedBytes], computed once at parse time so attribution
  /// can sum retained parsed data without re-walking every feature.
  final int estimatedBytes;

  ParsedVectorTile({required this.decoded, required this.srcZ})
    : estimatedBytes = decoded.estimatedBytes;
}

/// Owns everything stateful for rendering one vector style: parsed-tile
/// LRU, raster-source tiles, sprite atlas, and the fetch/decode closures
/// handed to [TileManager].
class VectorTileRuntime {
  final LoadedVectorStyle loaded;
  final String namespace;

  /// Experimental lower-resolution snapshots during camera motion.
  final bool adaptiveResolution;
  bool motionActive = false;

  /// Vector tile render resolution, in square pixels per side
  /// (`--dart-define=fosm.vectorTileResolution`, default 512). Rendered
  /// tile images are enlarged whenever the fractional camera zoom exceeds
  /// the integer grid zoom (zoomScale up to √2 ≈ 1.41 between source
  /// zooms); 512 px quarters that bitmap upscale versus the tile-space
  /// identity — measured 2.3× edge energy at the max-enlargement pose on
  /// macOS/Impeller (see
  /// docs/performance/vector-render-improvement/zoom-softness-diagnostic.md)
  /// — at 4× pixel memory and `toImage` cost. The static stays mutable for
  /// tests and the benchmark harness.
  static const int resolutionByDefine = int.fromEnvironment(
    'fosm.vectorTileResolution',
    defaultValue: 512,
  );
  static int resolution = resolutionByDefine;

  /// Span-log identity of this runtime instance (`r3`): runtime #3.
  ///
  /// Attempts are namespaced by runtime because tile coordinates alone
  /// cannot identify a rendering attempt — return pans, retries and style
  /// switches reuse coordinates. Each style load/remount creates a new
  /// runtime and therefore a fresh attempt sequence, so attempt ids stay
  /// unambiguous across the whole capture.
  late final String traceId = 'r${_runtimeSequence++}';

  static int _runtimeSequence = 1;

  /// Monotonic decode-attempt counter for [traceId]-prefixed attempt ids.
  int _attemptSequence = 0;

  /// Whether to use the platform's asynchronous parse path: a persistent
  /// worker on native or cooperative chunking on web. Set to `false` in
  /// tests that require fully synchronous parsing.
  final bool parseOffThread;
  Duration requestTimeout;

  /// Shared with the map's raster/image work; owned by MapView.
  final TileWorkScheduler? workScheduler;
  final MapRequestSession _networkCancel = MapRequestSession();

  VectorTileRuntime({
    required this.loaded,
    required this.namespace,
    this.parseOffThread = true,
    this.adaptiveResolution = false,
    this.workScheduler,
    this.requestTimeout = TileLoadException.defaultRequestTimeout,
  }) {
    validateRequestTimeout(requestTimeout);
    _loadSprite();
    // Spawn the persistent MVT decode isolate on native so per-tile
    // `compute()` spawns are avoided. On web [MvtIsolate] is a stub
    // whose spawn() is a no-op and isReady stays false.
    if (parseOffThread) {
      // A failed or dispose-aborted spawn surfaces here as a rejected
      // future. Swallow the rejection eagerly — decodes treat it as
      // "worker unavailable" and fall back to one-shot compute — so a
      // failure with no decode in flight cannot become an unhandled
      // async error.
      _mvtSpawn = _mvtIsolate.spawn().then<void>(
        (_) {},
        onError: (Object _) {},
      );
    }
  }

  ResolvedTileSource get vectorSource {
    final source = loaded.primaryVectorSource;
    if (source == null) {
      throw StateError('style has no vector source');
    }
    return source;
  }

  // ── Parsed source tiles (LRU, shared across over-zoom siblings) ──────
  static const int maxParsedTiles = 32;
  final LinkedHashMap<String, ParsedVectorTile> _parsedTiles = LinkedHashMap();

  /// Lifetime count of parsed tiles dropped by the LRU capacity bound
  /// (plan-13 attribution: measures reparsing pressure when a source
  /// footprint exceeds [maxParsedTiles]).
  int _parsedEvictions = 0;

  /// Parsed tiles evicted by the capacity bound so far. Monotonic; diff
  /// snapshots across a workload window.
  int get parsedEvictions => _parsedEvictions;

  /// Parsed source tiles currently retained.
  int get parsedTileCount => _parsedTiles.length;

  /// Coarse heap estimate of the retained parsed tiles.
  int get parsedTileEstimatedBytes {
    var total = 0;
    for (final parsed in _parsedTiles.values) {
      total += parsed.estimatedBytes;
    }
    return total;
  }

  // ── Raster source tiles (for raster layers like natural earth relief) ─
  static const int maxRasterTiles = 24;
  final LinkedHashMap<String, ui.Image> _rasterTiles = LinkedHashMap();

  /// Raster-source tiles currently retained.
  int get rasterTileCount => _rasterTiles.length;

  /// Estimated RGBA pixel bytes of the retained raster-source tiles.
  int get rasterTileBytes {
    var total = 0;
    for (final image in _rasterTiles.values) {
      total += image.width * image.height * 4;
    }
    return total;
  }

  // ── Network ─────────────────────────────────────────────────────────
  /// In-flight byte fetches by URL — over-zoom siblings share one download.
  final Map<String, Future<Uint8List>> _inFlightUrls = {};

  // ── Persistent MVT decode isolate ───────────────────────────────────
  final MvtIsolate _mvtIsolate = MvtIsolate();
  Future<void>? _mvtSpawn;

  /// Source layers referenced by this style. Other protobuf layer messages
  /// can be skipped without decoding their features or geometry.
  late final Set<String> _sourceLayers = {
    for (final layer in loaded.style.layers)
      if (layer.isVisible &&
          layer.source == vectorSource.name &&
          layer.sourceLayer != null)
        layer.sourceLayer!,
  };

  /// In-flight parses keyed by the resolved source [TileCoord]. Over-zoom
  /// siblings (e.g. four z15 tiles reading one z14 source tile) share one
  /// parse future instead of starting duplicate decodes before the first
  /// result lands in the parsed-tile LRU.
  final Map<TileCoord, Future<ParsedVectorTile>> _inFlightParses = {};

  /// Logical `z/x/y` tiles currently awaiting each shared source parse. A
  /// shared parse aborts only when *every* waiter has left the viewport, so
  /// one over-zoom sibling going stale never cancels another's parse.
  final Map<TileCoord, Set<String>> _parseRequesters = {};

  SpriteAtlas? sprite;
  Future<void>? _spriteLoading;

  /// The single label overlay for this runtime, created lazily and kept
  /// for the lifetime of the loaded style. Returning a fresh overlay on
  /// every rebuild (the old behaviour) discarded all prepared-label and
  /// `TextPainter` caches on each tile arrival, making label preparation
  /// grow ~quadratically during progressive loading.
  LabelOverlay? _labelOverlay;

  /// The stable label overlay owned by this runtime. Created once and
  /// preserved across tile-arrival rebuilds so cached `TextPainter`s
  /// survive. Disposed in [dispose].
  LabelOverlay get labelOverlay => _labelOverlay ??= LabelOverlay(this);

  /// Tiles with prepared labels for attribution; `0` before the overlay
  /// was first needed (the getter avoids creating it).
  int get labelOverlayPreparedTiles => _labelOverlay?.preparedTiles ?? 0;

  /// Prepared labels for attribution; `0` before the overlay was first
  /// needed.
  int get labelOverlayPreparedLabels => _labelOverlay?.preparedLabels ?? 0;

  /// Label-preparation work still outstanding: queued jobs plus the
  /// active preparation. A stable [labelOverlayPreparedTiles] count alone
  /// does not prove preparation finished — this counter is what settles.
  int get labelJobsOutstanding =>
      _labelQueue.length + (_activeLabelPrep ? 1 : 0);

  /// Optional stale-work predicate set by [TileManager]. When it returns
  /// `false` for a logical tile, an in-progress decode aborts with
  /// [TileDecodeAborted] before the next expensive stage (parse, style
  /// evaluation, vector render, `Picture.toImage`) instead of wasting a
  /// render slot on an off-screen tile.
  bool Function(int z, int x, int y)? isTileRelevant;

  /// Strictly-visible predicate (strict viewport, not the padding ring
  /// and not speculative relevance). The manager wires both callbacks;
  /// label scheduling distinguishes the two — an admitted speculative
  /// tile is deliberately relevant while offscreen, but only a visible
  /// tile needs its labels at decode completion.
  bool Function(int z, int x, int y)? isTileVisible;

  /// Optional decode priority supplied by [TileManager]. Higher values are
  /// dispatched first when the presentation lane frees up. Evaluated at
  /// selection time, so a camera change re-ranks already-queued work
  /// (newest generation, then visible before padding, then centre-most).
  int Function(int z, int x, int y)? tilePriority;

  bool _disposed = false;

  /// Number of images disposed because label preparation failed after
  /// `toImage` created them (test hook). Retained for compatibility; base
  /// images are now published before labels, so this stays at zero.
  @visibleForTesting
  int debugDisposedImages = 0;

  /// Fires when a tile's labels finish preparing after its base image was
  /// already published. The label surface listens so label-only updates
  /// repaint without rebuilding the base tiles, markers, or controls.
  final _LabelsNotifier _labelsNotifier = _LabelsNotifier();
  Listenable get labelsNotifier => _labelsNotifier;

  /// Lower-priority, single-lane label-preparation queue. Kept separate from
  /// the vector presentation lane so labels never delay base images.
  final List<_LabelJob> _labelQueue = [];
  final Set<String> _labelQueued = {};
  bool _activeLabelPrep = false;
  Timer? _labelPumpTimer;

  /// Logical tiles whose label-recovery parse is in flight; guards the
  /// window between promotion and label-job scheduling, where repeated
  /// cache-hit callbacks (grid rebuilds) would otherwise start duplicate
  /// parses for the same tile.
  final Set<String> _labelRecovery = {};

  // ── Decode/render gating ────────────────────────────────────────────
  // Switching to vector mode schedules every visible tile at once; on web
  // the parse runs on the main thread, so doing them back-to-back freezes
  // the UI (and can exhaust CanvasKit's wasm heap). A small worker pool
  // spreads the work across frames.
  //
  // On web only 1 decode at a time — each decode involves heavy CPU work
  // (protobuf parse + Canvas path building + toImage) that already takes
  // a full frame. Running more than one concurrently just piles them up
  // on the event loop and freezes the UI.
  static final int maxConcurrentDecodes = kIsWeb ? 1 : 3;

  /// Test override for [maxConcurrentDecodes] so the demand-aware waiter
  /// queue can be exercised deterministically (tests run with the native
  /// concurrency of 3 otherwise).
  @visibleForTesting
  static int? debugMaxConcurrentDecodesOverride;

  int get _maxConcurrentDecodes =>
      debugMaxConcurrentDecodesOverride ?? maxConcurrentDecodes;

  int _activeDecodes = 0;

  /// Demand-aware decode waiters. When the presentation lane frees up the
  /// highest-priority still-relevant waiter runs next; waiters whose tile
  /// left the viewport are released immediately without touching CPU.
  final List<_DecodeWaiter> _decodeWaiters = [];

  /// Coordinates of tiles whose decode slot was acquired, in order (test
  /// hook for verifying latest-demand ordering).
  @visibleForTesting
  final List<String> debugDecodeOrder = [];

  /// Invoked once a decode slot is acquired, before the job runs. Tests use
  /// it to hold the single lane open deterministically.
  @visibleForTesting
  Future<void> Function(int z, int x, int y)? debugOnDecodeStarted;

  /// Number of tiles currently waiting for a presentation slot (test hook).
  @visibleForTesting
  int get debugWaiterCount => _decodeWaiters.length;

  /// Tile fetcher for [TileManager]: returns raw MVT bytes for a logical
  /// tile, transparently over-zooming to the source's max zoom.
  ///
  /// Download attribution lives in the tile manager's `fetch` span (it
  /// wraps the canonical resource path — native HttpIsolate downloads
  /// included), so this closure stays uninstrumented; a byte-cache or
  /// disk hit never reaches it either. Over-zoom siblings and wrapped-X
  /// duplicates share one download through [_fetchShared].
  TileFetcher get fetcher => (z, x, y) {
    final source = vectorSource;
    return _fetchShared(source.urlFor(z, x, y));
  };

  /// URL builder for [TileManager]'s HTTP isolate. Builds the vector
  /// tile URL with over-zoom applied.
  String Function(int z, int x, int y) get urlBuilder =>
      (z, x, y) => vectorSource.urlFor(z, x, y);

  /// Canonical source identity for [TileManager]: the source name plus the
  /// resolved (over-zoomed, wrapped) coordinate. This keeps persistent keys
  /// opaque — no URL, query string, or token is ever stored.
  TileResourceKeyBuilder get resourceKeyBuilder => (z, x, y) {
    final coord = vectorSource.resolve(z, x, y);
    return '${vectorSource.name}/${coord.z}/${coord.x}/${coord.y}';
  };

  /// Tile decoder for [TileManager]: parses MVT bytes, caches the parsed
  /// source tile, and rasterizes the logical 256px tile image. Jobs pass
  /// through a demand-aware concurrency gate to keep frames responsive.
  TileDecoder get decoder =>
      (bytes, z, x, y) => _gated(
        z,
        x,
        y,
        (attempt) => _decodeAndRender(bytes, z, x, y, attempt),
      );

  /// Decoder variant for idle-time speculative preparation (plan 06):
  /// the identical decode pipeline, minus label preparation — an
  /// offscreen tile's labels would be discarded by the relevance-gated
  /// label pump anyway, so preparing them is pure waste. Promotion of the
  /// pre-rendered image arranges preparation via [ensureLabelsPrepared].
  TileDecoder get speculativeDecoder =>
      (bytes, z, x, y) => _gated(
        z,
        x,
        y,
        (attempt) =>
            _decodeAndRender(bytes, z, x, y, attempt, speculative: true),
      );

  /// Arranges label preparation for a tile whose image was served from
  /// the rendered cache (the promotion path for pre-rendered speculative
  /// images, whose decode skipped labels). No-op when preparation is
  /// already queued or done. When no parsed tile survives the runtime
  /// LRU but [bytes] carries the tile payload, it is parsed for label
  /// preparation alone — the rendered image keeps painting; waiting for
  /// a full decode would leave cached tiles labelless.
  void ensureLabelsPrepared(int z, int x, int y, {Uint8List? bytes}) {
    if (_disposed) return;
    final key = '$z/$x/$y';
    if (_labelQueued.contains(key)) return;
    // Recovery parse in flight: repeated promotions (grid rebuilds re-fire
    // the cache-hit callback) must not start duplicate work while no label
    // job exists yet.
    if (_labelRecovery.contains(key)) return;
    if (labelOverlayPreparedTileKeys.contains(key)) return;
    // Warm parsed data: straight to the label lane.
    if (parsedTileFor(z, x, y) != null) {
      _scheduleLabels(z, x, y, '$traceId.promote.${_attemptSequence++}');
      return;
    }
    // No payload anywhere reachable: labels return on the tile's next
    // full decode.
    if (bytes == null) return;
    _labelRecovery.add(key);
    unawaited(_ensureLabelsParsed(z, x, y, key, bytes));
  }

  Future<void> _ensureLabelsParsed(
    int z,
    int x,
    int y,
    String key,
    Uint8List bytes,
  ) async {
    var recovered = false;
    try {
      final coord = vectorSource.resolve(z, x, y);
      // The shared source-parse path: repeat promotions and over-zoom
      // siblings join one in-flight parse instead of re-reading and
      // re-decoding the same payload per key.
      await _parseAndStoreDedup(
        bytes,
        coord,
        z,
        x,
        y,
        attempt: '$traceId.promote.${_attemptSequence++}',
        tile: key,
      );
      recovered = !_disposed;
    } catch (_) {
      // Payload unreadable or stale: labels return on the tile's next
      // full decode; the cached image keeps painting.
    } finally {
      _labelRecovery.remove(key);
    }
    if (!recovered) return;
    if (labelOverlayPreparedTileKeys.contains(key)) return;
    _scheduleLabels(z, x, y, '$traceId.promote.${_attemptSequence++}');
  }

  Future<T> _gated<T>(
    int z,
    int x,
    int y,
    Future<T> Function(String attempt) job,
  ) async {
    // The attempt id is assigned at gate entry — before queueing — so the
    // queueWait span and every later stage of this rendering attempt
    // share one id even when the tile scrolled away mid-queue.
    final attempt = '$traceId.${_attemptSequence++}';
    final tile = '$z/$x/$y';
    final queuedAt = VectorSpanLog.nowUs();
    while (_activeDecodes >= _maxConcurrentDecodes && !_disposed) {
      // A tile that scrolled away while queued must not occupy the lane.
      if (!_isRelevant(z, x, y)) {
        VectorSpanLog.mark('staleAbort', tile: tile, attempt: attempt);
        throw const TileDecodeAborted();
      }
      _pruneStaleWaiters();
      final waiter = _DecodeWaiter(z, x, y);
      _decodeWaiters.add(waiter);
      await waiter.completer.future;
      // Released by [dispose] or [releaseNext]: if the tile went stale while
      // waiting, drop out before spending any CPU.
      if (!_isRelevant(z, x, y)) {
        VectorSpanLog.mark('staleAbort', tile: tile, attempt: attempt);
        throw const TileDecodeAborted();
      }
    }
    if (_disposed) throw const TileDecodeAborted();
    _activeDecodes++;
    // Elapsed from gate entry to slot acquisition, including the relevance
    // rechecks. Span-log only (no timeline event) because it wraps the
    // queue, not work; kind `async` — never sum as CPU.
    if (VectorSpanLog.enabled) {
      VectorSpanLog.record(
        'queueWait',
        tile,
        queuedAt,
        VectorSpanLog.nowUs() - queuedAt,
        attempt: attempt,
      );
    }
    if (debugDecodeOrder.length > 4096) debugDecodeOrder.clear();
    debugDecodeOrder.add(tile);
    try {
      await debugOnDecodeStarted?.call(z, x, y);
      if (kIsWeb) {
        // Yield two frames so the browser can paint between decode jobs.
        // One Duration.zero only flushes the microtask queue; a second
        // delay gives the rasterizer a chance to submit the previous frame.
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      return await job(attempt);
    } finally {
      _activeDecodes--;
      // A pressure flush waits for the presentation lane to go idle so no
      // disposed raster image can still be referenced by a running decode.
      if (_activeDecodes == 0 && _rasterFlushPending) {
        _flushRasterTilesIfIdle();
      }
      _releaseNext();
    }
  }

  /// Releases the highest-priority still-relevant waiter, or nothing when
  /// the queue is empty. Stale waiters are completed and discarded first.
  void _releaseNext() {
    _pruneStaleWaiters();
    if (_decodeWaiters.isEmpty) return;
    var best = 0;
    var bestPriority = _decodePriority(_decodeWaiters[0]);
    for (var i = 1; i < _decodeWaiters.length; i++) {
      final priority = _decodePriority(_decodeWaiters[i]);
      if (priority > bestPriority) {
        best = i;
        bestPriority = priority;
      }
    }
    _decodeWaiters.removeAt(best).completer.complete();
  }

  /// Drops waiters whose tile is no longer relevant, releasing their futures
  /// so the callers can unwind without running any presentation work.
  void _pruneStaleWaiters() {
    if (isTileRelevant == null) return;
    _decodeWaiters.removeWhere((waiter) {
      if (_isRelevant(waiter.z, waiter.x, waiter.y)) return false;
      if (!waiter.completer.isCompleted) waiter.completer.complete();
      return true;
    });
  }

  int _decodePriority(_DecodeWaiter waiter) {
    final priority = tilePriority;
    return priority == null ? 0 : priority(waiter.z, waiter.x, waiter.y);
  }

  /// Whether the logical tile still justifies further work: not disposed
  /// and, when a predicate is installed, still relevant.
  bool _isRelevant(int z, int x, int y) {
    if (_disposed) return false;
    final predicate = isTileRelevant;
    return predicate == null || predicate(z, x, y);
  }

  /// Aborts the current decode when [isTileRelevant] reports the logical
  /// tile is no longer needed. No-op when no predicate is installed.
  void _checkRelevant(int z, int x, int y) {
    if (!_isRelevant(z, x, y)) {
      throw const TileDecodeAborted();
    }
  }

  /// Queues label preparation for [z]/[x]/[y] after its base image has been
  /// published. Deduplicated so a tile re-decoded while its labels are still
  /// queued does not prepare twice. [attempt] ties the label spans to the
  /// decode attempt that published the base image.
  void _scheduleLabels(int z, int x, int y, String attempt) {
    if (_disposed) return;
    final key = '$z/$x/$y';
    if (!_labelQueued.add(key)) return;
    _labelQueue.add(_LabelJob(z, x, y, key, attempt));
    _pumpLabels();
  }

  void _pumpLabels() {
    if (_disposed ||
        _activeLabelPrep ||
        _labelPumpTimer != null ||
        _labelQueue.isEmpty) {
      return;
    }

    // Labels are intentionally deferred to a later event-loop turn. Calling
    // prepare directly here would execute its synchronous prefix before the
    // decoder can publish the already-created base image.
    _labelPumpTimer = Timer(Duration.zero, () {
      _labelPumpTimer = null;
      if (_disposed || _activeLabelPrep) return;
      _labelQueue.removeWhere((job) {
        final stale = !_isRelevant(job.z, job.x, job.y);
        if (stale) _labelQueued.remove(job.key);
        return stale;
      });
      if (_labelQueue.isEmpty) return;
      _labelQueue.sort(
        (a, b) => _labelPriority(b).compareTo(_labelPriority(a)),
      );
      _activeLabelPrep = true;
      unawaited(_runLabelPrep(_labelQueue.removeAt(0)));
    });
  }

  int _labelPriority(_LabelJob job) {
    final priority = tilePriority;
    return priority == null ? 0 : priority(job.z, job.x, job.y);
  }

  Future<void> _runLabelPrep(_LabelJob job) async {
    try {
      await workScheduler?.checkpoint(
        isRelevant: () => _isRelevant(job.z, job.x, job.y),
      );
      await labelOverlay.prepare(
        job.z,
        job.x,
        job.y,
        isRelevant: () => _isRelevant(job.z, job.x, job.y),
        traceAttempt: job.attempt,
        yieldBudget: workScheduler == null
            ? const Duration(milliseconds: 4)
            : Duration.zero,
        yieldControl: workScheduler == null
            ? null
            : () => workScheduler!.checkpoint(
                isRelevant: () => _isRelevant(job.z, job.x, job.y),
              ),
      );
      if (_isRelevant(job.z, job.x, job.y)) {
        _labelsNotifier.notifyLabelsUpdated();
      }
    } catch (_) {
      // Stale or failed label preparation: the base image is already
      // published, so these labels are simply skipped.
    } finally {
      _labelQueued.remove(job.key);
      _activeLabelPrep = false;
      if (!_disposed) _pumpLabels();
    }
  }

  /// Bridges the vector pipeline's [VectorTileCancelled] to the package's
  /// [TileDecodeAborted], which [TileManager] treats as a stale (non-failing)
  /// outcome so bytes are retained for a later pan.
  Future<ui.Image> _decodeAndRender(
    Uint8List bytes,
    int z,
    int x,
    int y,
    String attempt, {
    bool speculative = false,
  }) async {
    final tile = '$z/$x/$y';
    try {
      final image = await _decodeAndRenderInner(
        bytes,
        z,
        x,
        y,
        attempt,
        tile,
        speculative: speculative,
      );
      // Note the attempt so the tile manager's `publish` marker (which
      // runs after this future resolves, across the decoder API) can
      // carry the identity of the decode whose image is being placed.
      VectorSpanLog.noteDecodeAttempt(tile, attempt);
      return image;
    } on VectorTileCancelled {
      // Stale work stopped itself before an expensive stage. Mark it so
      // workload captures can count wasted presentations per attempt.
      VectorSpanLog.mark('staleAbort', tile: tile, attempt: attempt);
      throw const TileDecodeAborted();
    }
  }

  Future<ui.Image> _decodeAndRenderInner(
    Uint8List bytes,
    int z,
    int x,
    int y,
    String attempt,
    String tile, {
    bool speculative = false,
  }) async {
    if (_disposed) throw StateError('runtime disposed');
    _checkRelevant(z, x, y);
    final source = vectorSource;
    try {
      final coord = source.resolve(z, x, y);
      // Identity of the source tile feeding this attempt: over-zoom
      // siblings share one source (and one parse), so `parseWait` spans
      // of different logical tiles correlate through this id.
      final sourceTile = '$coord';
      final ParsedVectorTile parsed;
      try {
        parsed =
            _parsedTileFor(coord) ??
            await VectorTrace.async(
              'parseWait',
              () => _parseAndStoreDedup(
                bytes,
                coord,
                z,
                x,
                y,
                attempt: attempt,
                tile: tile,
              ),
              tile: tile,
              attempt: attempt,
              source: sourceTile,
            );
      } on TileDecodeAborted {
        rethrow;
      } on VectorTileCancelled {
        // The parser aborted because the camera moved. This is stale work,
        // not a corrupt payload: rethrow so `_decodeAndRender` bridges it to
        // `TileDecodeAborted` and the freshly fetched bytes are retained.
        rethrow;
      } catch (error) {
        // The protobuf payload itself could not be parsed. Report it as a
        // corrupt payload so the caller invalidates and refetchs instead of
        // retrying the same bytes forever.
        VectorSpanLog.mark(
          'payloadInvalid',
          tile: tile,
          attempt: attempt,
          source: sourceTile,
        );
        throw TilePayloadException('$error');
      }

      // The tile can become stale while waiting for the shared parse.
      _checkRelevant(z, x, y);

      // Yield to the event loop between heavy stages so the UI thread
      // can process input and paint. Critical on web where everything
      // runs on the main thread.
      if (kIsWeb) await Future<void>.delayed(Duration.zero);

      // Only fetch raster tiles if there are actually visible raster
      // layers at this zoom. Liberty has one raster layer (natural
      // earth relief) that's only visible at very low zooms — skip
      // the entire loop for the common case.
      final hasVisibleRaster = loaded.style.layers.any(
        (l) =>
            l.type == StyleLayerType.raster &&
            l.isVisible &&
            z >= l.minZoom &&
            z <= l.maxZoom,
      );

      final rasterImages = <String, ui.Image>{};
      final rasterCoords = <String, TileCoord>{};
      if (hasVisibleRaster) {
        for (final layer in loaded.style.layers) {
          if (_disposed) break;
          if (layer.type != StyleLayerType.raster || !layer.isVisible) continue;
          if (z < layer.minZoom || z > layer.maxZoom) continue;
          final sourceName = layer.source;
          if (sourceName == null) continue;
          final rasterSource = loaded.sources[sourceName];
          if (rasterSource == null) continue;

          final rasterCoord = rasterSource.resolve(z, x, y);
          rasterCoords[sourceName] = rasterCoord;
          final image = await _rasterTileFor(rasterSource, rasterCoord);
          if (image != null) rasterImages[sourceName] = image;
        }
      }
      if (_disposed) {
        throw StateError('runtime disposed during decode');
      }

      // Last relevance gate before the two most expensive stages.
      _checkRelevant(z, x, y);

      // Yield before the heavy Canvas path-building step.
      if (kIsWeb) await Future<void>.delayed(Duration.zero);

      await workScheduler?.checkpoint(isRelevant: () => _isRelevant(z, x, y));

      // Use the time-budgeted renderer. It cooperatively yields between
      // layers, features, and large geometry batches on every platform.
      final imageSize = adaptiveResolution && motionActive && !speculative
          ? 128
          : resolution;
      final picture = await VectorTrace.async(
        'record',
        () => VectorTileRenderer(loaded).renderAsync(
          decoded: parsed.decoded,
          srcZ: parsed.srcZ,
          z: z,
          x: x,
          y: y,
          rasterTiles: rasterImages,
          rasterCoords: rasterCoords,
          isRelevant: () => _isRelevant(z, x, y),
          yieldBudget: workScheduler == null
              ? VectorTileRenderer.defaultYieldBudget
              : Duration.zero,
          yieldControl: workScheduler == null
              ? null
              : () => workScheduler!.checkpoint(
                  isRelevant: () => _isRelevant(z, x, y),
                ),
          traceAttempt: attempt,
          imageSize: imageSize,
        ),
        tile: tile,
        attempt: attempt,
        source: sourceTile,
      );
      try {
        // Skip the `toImage` snapshot too if the tile went stale while
        // rendering — it is the single most expensive stage.
        if (!_isRelevant(z, x, y)) {
          // Counted as `snapshotDiscard`, distinct from `staleAbort`: this
          // attempt finished recording and reached the snapshot stage, so
          // the discard measures obsolete work the image lane would have
          // spent on a tile the camera no longer wants.
          VectorSpanLog.mark('snapshotDiscard', tile: tile, attempt: attempt);
          throw const TileDecodeAborted();
        }
        // Enter a new event-loop turn before toImage. On CanvasKit/SkWasm
        // this snapshot can take 5-15ms; a real timer gives an already
        // scheduled browser/desktop frame a chance to run first.
        await Future<void>.delayed(const Duration(milliseconds: 1));
        // The tile may have gone stale during the delay; never enter
        // `toImage` (the single most expensive stage) for a stale tile.
        if (!_isRelevant(z, x, y)) {
          VectorSpanLog.mark('snapshotDiscard', tile: tile, attempt: attempt);
          throw const TileDecodeAborted();
        }
        final scheduler = workScheduler;
        Future<ui.Image> snapshot() => VectorTrace.async(
          'toImage',
          () => picture.toImage(imageSize, imageSize),
          tile: tile,
          attempt: attempt,
        );
        final image = await VectorTrace.async(
          'imageWait',
          () => scheduler == null
              ? snapshot()
              : scheduler.image(
                  snapshot,
                  priority: () => tilePriority?.call(z, x, y) ?? 0,
                  isRelevant: () => _isRelevant(z, x, y),
                  // The lane drops irrelevant work before its slot;
                  // count those drops per tile/attempt in spans.
                  onRelevanceDrop: () => VectorSpanLog.mark(
                    'laneDiscard',
                    tile: tile,
                    attempt: attempt,
                  ),
                ),
          tile: tile,
          attempt: attempt,
        );
        if (adaptiveResolution) {
          VectorSpanLog.mark(
            imageSize == 128 ? 'motionPreview' : 'fullResolution',
            tile: tile,
            attempt: attempt,
          );
        }
        // Publish the base image immediately. Label preparation runs on a
        // separate lower-priority lane afterwards and notifies only the label
        // surface when it finishes, so visible coverage and zoom readiness
        // never wait for feature scanning and text layout. Speculative
        // decodes schedule labels only when the tile is STRICTLY visible
        // (the became-visible-mid-flight case, which publishes into the
        // grid with no cache-hit promotion callback): relevance alone
        // cannot decide this, because admitted speculative tiles are
        // deliberately relevant while still offscreen.
        if (!speculative || (isTileVisible?.call(z, x, y) ?? false)) {
          _scheduleLabels(z, x, y, attempt);
        }
        return image;
      } finally {
        picture.dispose();
      }
    } catch (e) {
      rethrow;
    }
  }

  /// The parsed source tile covering a logical tile, or `null` if not
  /// parsed yet. Used by the label overlay to avoid re-parsing.
  ParsedVectorTile? parsedTileFor(int z, int x, int y) {
    try {
      final coord = vectorSource.resolve(z, x, y);
      return _parsedTileFor(coord);
    } catch (_) {
      return null;
    }
  }

  /// Logical tiles (`z/x/y`) whose label preparation completed —
  /// including tiles that prepared successfully with zero labels, so a
  /// completed no-label tile is distinct from one never prepared. Empty
  /// before the overlay was first needed and in raster mode.
  Set<String> get labelOverlayPreparedTileKeys =>
      _labelOverlay?.preparedTileKeys ?? const <String>{};

  ParsedVectorTile? _parsedTileFor(TileCoord coord) {
    final key = _parsedKey(coord);
    final hit = _parsedTiles.remove(key);
    if (hit != null) {
      _parsedTiles[key] = hit; // refresh LRU
      return hit;
    }
    return null;
  }

  /// Deduplicates in-flight parses by resolved source [TileCoord]. When
  /// over-zoom siblings request the same source tile before the first
  /// parse completes, they all share one future (and one decode) instead
  /// of each spawning their own. The shared parse's worker spans carry
  /// the *triggering* attempt's identity (the first requester).
  Future<ParsedVectorTile> _parseAndStoreDedup(
    Uint8List bytes,
    TileCoord coord,
    int z,
    int x,
    int y, {
    required String attempt,
    required String tile,
  }) {
    final requester = '$z/$x/$y';
    final existing = _inFlightParses[coord];
    if (existing != null) {
      (_parseRequesters[coord] ??= <String>{}).add(requester);
      // Joining a shared future is exactly what `parseWait` sums hide:
      // one slow source parse multiplied by every waiting sibling. Record
      // it separately so the extractor can split trigger from joiner
      // waits (the outer `parseWait` span still measures the total).
      return VectorTrace.async(
        'parseSharedWait',
        () => existing,
        tile: tile,
        attempt: attempt,
        source: '$coord',
      );
    }
    _parseRequesters[coord] = <String>{requester};
    final future = _parseAndStore(
      bytes,
      coord,
      isRelevant: () => _anyRequesterRelevant(coord),
      traceTile: tile,
      traceAttempt: attempt,
    );
    _inFlightParses[coord] = future;
    // Remove the in-flight entry once it settles so later cache misses
    // (after an LRU eviction) can parse again. Use an explicit error handler:
    // `whenComplete()` forwards the error to the returned future, which is
    // unhandled here and would surface as an uncaught async error whenever a
    // shared parse is cancelled.
    unawaited(
      future.then<void>(
        (_) => _clearParseBookkeeping(coord),
        onError: (Object _, StackTrace _) => _clearParseBookkeeping(coord),
      ),
    );
    return future;
  }

  void _clearParseBookkeeping(TileCoord coord) {
    _inFlightParses.remove(coord);
    _parseRequesters.remove(coord);
  }

  /// True while at least one logical tile waiting on [coord] is still
  /// relevant. A shared parse may only abort when every waiter left the
  /// viewport (or the runtime was disposed).
  bool _anyRequesterRelevant(TileCoord coord) {
    if (_disposed) return false;
    final predicate = isTileRelevant;
    if (predicate == null) return true;
    final requesters = _parseRequesters[coord];
    if (requesters == null || requesters.isEmpty) return true;
    for (final key in requesters) {
      final parts = key.split('/');
      if (parts.length != 3) continue;
      final z = int.tryParse(parts[0]);
      final x = int.tryParse(parts[1]);
      final y = int.tryParse(parts[2]);
      if (z == null || x == null || y == null) continue;
      if (predicate(z, x, y)) return true;
    }
    return false;
  }

  Future<ParsedVectorTile> _parseAndStore(
    Uint8List bytes,
    TileCoord coord, {
    bool Function()? isRelevant,
    String? traceTile,
    String? traceAttempt,
  }) async {
    // On native, route through the persistent MVT isolate (one long-lived
    // worker) instead of spawning a fresh `compute()` isolate per tile.
    // On web, or when parseOffThread is false (tests), decode on the
    // current thread.
    final DecodedVectorTile decoded;
    if (parseOffThread) {
      try {
        await _mvtSpawn;
      } catch (_) {
        // A worker startup failure falls back to one-shot compute below.
      }
    }
    if (parseOffThread && _mvtIsolate.isReady) {
      decoded = await _mvtIsolate.decode(
        bytes,
        sourceLayers: _sourceLayers,
        traceTile: traceTile,
        traceAttempt: traceAttempt,
        traceSource: '$coord',
      );
    } else {
      decoded = await decodeMvtAsync(
        bytes,
        useIsolate: parseOffThread,
        sourceLayers: _sourceLayers,
        isRelevant: isRelevant,
      );
    }
    final parsed = ParsedVectorTile(decoded: decoded, srcZ: coord.z);
    if (_disposed) return parsed;

    final key = _parsedKey(coord);
    _parsedTiles
      ..remove(key)
      ..[key] = parsed;
    while (_parsedTiles.length > maxParsedTiles) {
      _parsedTiles.remove(_parsedTiles.keys.first);
      _parsedEvictions++;
    }
    return parsed;
  }

  String _parsedKey(TileCoord coord) => coord.toString();

  Future<Uint8List> _fetchShared(String url) {
    final existing = _inFlightUrls[url];
    if (existing != null) return existing;
    final future =
        downloadTileBytes(
          url,
          requestTimeout: requestTimeout,
          requestSession: _networkCancel,
        ).whenComplete(() {
          _inFlightUrls.remove(url);
        });
    _inFlightUrls[url] = future;
    return future;
  }

  Future<ui.Image?> _rasterTileFor(
    ResolvedTileSource source,
    TileCoord coord,
  ) async {
    final key = '${source.name}/$coord';
    final hit = _rasterTiles.remove(key);
    if (hit != null) {
      _rasterTiles[key] = hit;
      return hit;
    }
    try {
      final bytes = await _fetchShared(source.urlForCoord(coord));
      final image = await Tile.decodeImage(bytes);
      if (_disposed) {
        image.dispose();
        return null;
      }
      _rasterTiles[key] = image;
      while (_rasterTiles.length > maxRasterTiles) {
        final evicted = _rasterTiles.remove(_rasterTiles.keys.first);
        evicted?.dispose();
      }
      return image;
    } catch (_) {
      return null; // raster layer is decorative — never fail the tile
    }
  }

  Future<void> _loadSprite() async {
    final spriteUrl = loaded.style.sprite;
    if (spriteUrl == null) return;
    _spriteLoading =
        SpriteAtlas.load(
              spriteUrl,
              requestTimeout: requestTimeout,
              requestSession: _networkCancel,
            )
            .then((atlas) {
              if (_disposed) {
                atlas?.dispose();
                return;
              }
              sprite = atlas;
            })
            .catchError((_) {});
  }

  /// Resolves once the sprite attempt (if any) finished — used by tests.
  Future<void> get spriteReady => _spriteLoading ?? Future<void>.value();

  /// Returns the stable label overlay owned by this runtime.
  ///
  /// Kept for backwards compatibility with callers that expect a factory
  /// method; new code should prefer the [labelOverlay] getter. Either way
  /// the same instance is returned for the lifetime of the runtime, so
  /// prepared labels and `TextPainter`s survive tile-arrival rebuilds.
  LabelOverlay createLabelOverlay() => labelOverlay;

  bool _rasterFlushPending = false;

  /// Disposes the retained raster-source images once no decode can still
  /// be using them. While presentations are active the flush is deferred
  /// via [_rasterFlushPending] and runs when the lane goes idle.
  void _flushRasterTilesIfIdle() {
    if (_disposed || _rasterTiles.isEmpty) {
      _rasterFlushPending = false;
      return;
    }
    if (_activeDecodes > 0) {
      _rasterFlushPending = true;
      return;
    }
    _rasterFlushPending = false;
    for (final image in _rasterTiles.values) {
      image.dispose();
    }
    _rasterTiles.clear();
  }

  /// Deliberate response to system memory pressure.
  ///
  /// Drops every rebuildable vector-side cache: parsed source tiles
  /// (re-parseable from the byte/disk caches), raster-source images (once
  /// the presentation lane is idle, so no in-flight render references a
  /// disposed image) and prepared label painters (laid out again when a
  /// tile next decodes). Base tile imagery is owned by the map's
  /// [RenderedTileCache] and handled by its own pressure response.
  ///
  /// After this call labels return progressively: any tile that decodes
  /// again (zoom changes, newly revealed cells, evicted-then-reloaded
  /// imagery) re-prepares its labels; already-cached visible tiles keep
  /// painting without labels until then.
  void handleMemoryPressure() {
    if (_disposed) return;
    _parsedTiles.clear();
    _flushRasterTilesIfIdle();
    final overlay = _labelOverlay;
    if (overlay != null) {
      overlay.releasePrepared();
      // Repaint the label surface so it stops showing released painters'
      // last rasterized content.
      _labelsNotifier.notifyLabelsUpdated();
    }
  }

  /// Releases every runtime resource and unwinds outstanding work. Safe to
  /// call more than once; later calls are no-ops (teardown paths may run
  /// after an explicit dispose, e.g. style switches inside widget teardown).
  void dispose() {
    if (_disposed) return;
    _networkCancel.cancel('Map disposed');
    _disposed = true;
    _labelPumpTimer?.cancel();
    _labelPumpTimer = null;
    _labelQueue.clear();
    _labelQueued.clear();
    _labelsNotifier.dispose();
    _labelOverlay?.dispose();
    _labelOverlay = null;
    _inFlightUrls.clear();
    _inFlightParses.clear();
    _parseRequesters.clear();
    _mvtIsolate.dispose();
    _parsedTiles.clear();
    for (final image in _rasterTiles.values) {
      image.dispose();
    }
    _rasterTiles.clear();
    sprite?.dispose();
    sprite = null;
    // Release queued decodes so their futures complete (and fail fast in
    // the disposed check) instead of hanging forever.
    while (_decodeWaiters.isNotEmpty) {
      final waiter = _decodeWaiters.removeAt(0);
      if (!waiter.completer.isCompleted) waiter.completer.complete();
    }
  }
}

/// Exposes label-change notifications without leaking `notifyListeners`.
class _LabelsNotifier extends ChangeNotifier {
  void notifyLabelsUpdated() => notifyListeners();
}

/// A tile waiting for the lower-priority label-preparation lane.
class _LabelJob {
  final int z;
  final int x;
  final int y;
  final String key;

  /// Decode attempt id that published the base image, so label spans
  /// correlate with their attempt.
  final String attempt;

  _LabelJob(this.z, this.x, this.y, this.key, this.attempt);
}

/// A logical tile waiting for one of the runtime's presentation slots.
/// Carries its coordinates so priority and relevance can be evaluated when
/// the lane frees up, not when it was queued.
class _DecodeWaiter {
  final int z;
  final int x;
  final int y;
  final Completer<void> completer = Completer<void>();

  _DecodeWaiter(this.z, this.x, this.y);
}
