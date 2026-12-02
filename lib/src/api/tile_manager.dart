import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show Size, Offset;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'package:fosm/src/common/cache_tile_mixin.dart';
import 'package:fosm/src/common/rendered_tile_cache.dart';
import 'package:fosm/src/common/url_digest.dart';
import 'package:fosm/src/common/tile_coverage.dart';
import 'package:fosm/src/common/tile_work_scheduler.dart';
import 'package:fosm/src/isolate/tile_transport.dart';
import 'package:fosm/src/common/osm_transformation_utilities.dart';
import 'package:fosm/src/common/utils.dart';
import 'package:fosm/src/api/geo_point.dart';
import 'package:fosm/src/api/lat_lng_bounds.dart';
import 'package:fosm/src/api/lane_budget.dart';
import 'package:fosm/src/isolate/http_isolate.dart'
    if (dart.library.io) 'package:fosm/src/isolate/http_isolate_native.dart'
    if (dart.library.js_interop) 'package:fosm/src/isolate/http_isolate.dart';
import 'package:fosm/src/api/tile.dart';
import 'package:fosm/src/api/tile_source.dart';
import 'package:fosm/src/api/map_load_state.dart';
// Fetch tracing and publication markers: vector_trace imports nothing from
// this library, so the dependency direction stays acyclic.
import 'package:fosm/src/vector/render/vector_trace.dart'
    show VectorSpanLog, VectorTrace;

// ─── Tile manager ────────────────────────────────────────────────────────────

class _PendingFetch {
  final Completer<Uint8List> result = Completer<Uint8List>();
  late Timer timer;

  /// The fetch's abort handle, when the transport takes one. Dispose
  /// cancels it so an injected transport (whose downloads live outside
  /// the manager's worker and network session) stops using bandwidth too.
  HttpFetchHandle? handle;
}

/// Manages the visible tile grid, in-memory image cache, and network fetches.
class TileManager with CacheTiles {
  @Deprecated('Rendered images now use maxRenderedCacheBytes instead.')
  static const int maxMemoryCachedTiles = 200;
  static const int maxByteCacheBytes = 100 * 1024 * 1024; // 100MB compressed
  static const Duration failureBackoff = Duration(seconds: 5);
  static const int defaultTilePadding = 2;

  /// How long to wait after the user stops panning before pre-loading
  /// adjacent zoom tiles. Prevents flooding the network during active drag.
  /// Set to [Duration.zero] to disable debouncing (useful for tests).
  final Duration preloadDebounce;

  /// Maximum number of adjacent-zoom preload jobs a single preload pass
  /// enqueues. This bounds how much work is added to the queue at once; the
  /// scheduler separately bounds how many actually execute.
  static const int maxConcurrentPreloads = 20;

  /// Maximum number of foreground load jobs executing at once. Foreground
  /// work is a strict-viewport tile or a raster padding tile. Excess jobs
  /// stay queued so a newer camera generation can jump ahead of stale
  /// queued requests instead of them leaving the queue immediately.
  static const int maxConcurrentVisibleLoads = 6;

  /// `--dart-define=fosm.visibleLoads=N` overrides the vector foreground
  /// lane width for measurement A/B runs (0 = shipped default).
  static const int _visibleLoadsDefine =
      int.fromEnvironment('fosm.visibleLoads');

  /// Whether a `fosm.visibleLoads` or `fosm.backgroundLoads` define pins the
  /// lane widths. A pinned run measures that exact width, so the adaptive
  /// [LaneBudget] stays off for it.
  static bool get laneWidthPinned =>
      _visibleLoadsDefine > 0 || _backgroundLoadsDefine > 0;

  /// Foreground lane width for vector payloads. A pinch exposes about 30 new
  /// cells at once; a 6 wide lane fetches them in waves of one network round
  /// trip each. iPhone 12 mini, cold gestures, three launches per arm, median
  /// stale area at 6 / 12 / 24 wide: cold pinch 1979 / 1445 / 1335 ms at
  /// 250 ms latency and 3765 / 2124 / 1620 ms at 600 ms; cold pinch and pan
  /// 1634 / 1387 / 1384 ms and 2682 / 1892 / 1510 ms; cold fling mean time for
  /// a new cell to turn sharp at 250 ms 1617 / 982 / 348 ms. UI p99 stayed at
  /// or below 5.8 ms, no frame went over 16.7 ms and peak memory did not
  /// change. 12 is chosen over 24 because the measurement link had unlimited
  /// bandwidth: on a slow link a very wide lane delivers the whole viewport
  /// at once instead of the centre first (not measured). Raster keeps
  /// [maxConcurrentVisibleLoads].
  static const int vectorVisibleLoads =
      _visibleLoadsDefine > 0 ? _visibleLoadsDefine : 12;

  /// Maximum number of background preload jobs executing at once. Background
  /// work is bytes-only vector padding, adjacent-zoom preloading and (when
  /// enabled) speculative preparation; it only starts when no foreground
  /// download or presentation is queued or active.
  static const int maxConcurrentBackgroundLoads =
      _backgroundLoadsDefine > 0 ? _backgroundLoadsDefine : (kIsWeb ? 6 : 2);

  /// `--dart-define=fosm.backgroundLoads=N` overrides the lane width for
  /// measurement A/B runs (0 = shipped default). On the web the lane is 6
  /// wide (the browser's per-host connection limit): idle-time adjacent-zoom
  /// preloads at 2 wide filled too slowly to matter at realistic latency
  /// (400 ms RTT: no zoom-in gain; 6 wide: 1.68 s → ~0.5 s to 95 % sharp).
  /// Native raster keeps 2; native vector uses [vectorBackgroundLoads].
  static const int _backgroundLoadsDefine =
      int.fromEnvironment('fosm.backgroundLoads');

  /// Background lane width for vector payloads. Vector padding is bytes-only
  /// and the adjacent-zoom preload and the prepared zoom window share this
  /// lane, so a lane that is too narrow never finishes preparing the next
  /// zoom level inside an idle pause once tiles take a network round trip.
  /// iPhone 12 mini, one-level zoom after a 4 s idle, three launches per
  /// arm, stale area: at 250 ms latency 2 wide 454 to 553 ms, 6 and 12 wide
  /// 0 ms; at 600 ms 2 wide 880 to 917 ms, 6 wide 744 to 784 ms (prepared
  /// window promoted 0), 12 wide 0 ms (promoted 11 to 12). The cold pinch and
  /// cold fling (foreground work arriving while idle work is in flight)
  /// stayed within noise at every width and no frame went over 16.7 ms.
  /// Raster padding is foreground work and never needed this.
  static const int vectorBackgroundLoads =
      _backgroundLoadsDefine > 0 ? _backgroundLoadsDefine : 12;

  /// Test/debug hook: receives a compact trace line for every
  /// speculative admission decision, revocation and camera-generation
  /// reset. Null in production; set from tests to record decisions
  /// deterministically instead of parsing driver state after the fact.
  static void Function(String line)? debugSpeculativeTrace;
  static void _trace(String line) => debugSpeculativeTrace?.call(line);

  /// Compile-time switch for measurement A/B runs of speculative vector
  /// preparation: `--dart-define=fosm.vectorSpeculation=true` enables
  /// [speculativePrepare] in every map while everything else in the binary
  /// stays identical. Off by default — speculation ships disabled until
  /// plan-06 acceptance is met.
  static const bool speculativeEnabledByDefine =
      bool.fromEnvironment('fosm.vectorSpeculation');

  /// Experiment knob for the plan-06 deeper-ring revision: speculative
  /// admission covers Chebyshev rings 1..N around the strict viewport
  /// instead of the shipped nearest ring (N=1). Ring-2+ tiles lie outside
  /// the padded grid, so admitting them also fetches their bytes on the
  /// background lane — every admitted deep tile costs real network bytes,
  /// bounded by [maxSpeculativePrepares] per camera generation. 0 keeps
  /// the shipped ring 1.
  static const int speculativeRingDepthByDefine =
      int.fromEnvironment('fosm.vectorSpeculationRing');

  /// Experiment knob for the per-generation speculative budget
  /// ([maxSpeculativePrepares]). The deeper-ring arm needs a larger
  /// budget so ring-2 tiles can be admitted after ring-1 saturates the
  /// shipped 12. 0 keeps the constructor default.
  static const int speculativeBudgetByDefine =
      int.fromEnvironment('fosm.vectorSpeculationBudget');

  /// Adjacent-zoom byte preload depth: tiles at `zoom ± 1 … ± depth` are
  /// fetched (bytes only) during idle time. `0` disables the preload.
  /// `--dart-define=fosm.preloadZoomDepth=N` overrides it for measurement
  /// A/B runs; the default keeps the shipped ±1.
  static const int preloadZoomDepthByDefine =
      int.fromEnvironment('fosm.preloadZoomDepth', defaultValue: 1);

  /// Prepared zoom window (plan 13 Phase E, separately gated): predict
  /// the next viewport from zoom direction and the gesture focal point,
  /// then prepare full drawable tile images for the nearest zoom levels
  /// first, expanding toward ±2 within budgets.
  ///
  /// Accepted on the phone A/B (plan13-phasee-ab/): zoom-step reveal
  /// 102–332 ms → 0 ms every leg both pairs, minSharp 0.0 → 1.0, labels
  /// 5–8× faster, 0 over-budget frames; bounded costs (peak rendered
  /// 4–5 → 18 MB, +12–20 fetches/window).
  ///
  /// The manager-level default is off; [MapView] enables it for the
  /// product surface via `fosm.preparedZoomWindow` (its own define,
  /// default true — `=false` disables). The bytes-only idle preload
  /// remains enabled alongside it.
  static const bool preparedWindowByDefine =
      bool.fromEnvironment('fosm.preparedZoomWindow', defaultValue: false);

  /// Prepared window depth in zoom levels either side: 1 prepares only
  /// the nearest levels; 2 extends the rolling window per the plan's
  /// product direction (nearest levels complete before outer shells
  /// admit). Values < 1 disable the window.
  static const int preparedWindowDepthByDefine =
      int.fromEnvironment('fosm.preparedWindowDepth', defaultValue: 1);

  /// Whether to speculatively prepare nearest-ring vector padding tiles
  /// during idle time: their bytes are already cached bytes-only, and a
  /// speculative job runs the full parse → record → `toImage` pipeline so
  /// the rendered image waits in the rendered cache. When such a tile
  /// scrolls into view it promotes via a synchronous cache hit instead of
  /// paying the on-demand pipeline (plan 06 measured 0.35–0.8 s mean, up
  /// to 2 s worst, per revealed cell).
  ///
  /// Speculative jobs are admitted only after foreground downloads and
  /// presentations settle, bounded per camera generation by
  /// [maxSpeculativePrepares], run on the background lane and never
  /// outrank visible work at any queue. They skip label preparation; the
  /// promotion path arranges it via [onTileServedFromCache].
  final bool speculativePrepare;

  /// Upper bound on speculative decodes admitted per camera generation.
  /// Rendered images are ~256 KB each, so this is also the extra memory
  /// bound for speculation while the camera rests. With ring depth ≥ 2 it
  /// additionally bounds the deep-ring byte fetches (network use).
  final int maxSpeculativePrepares;

  /// Chebyshev ring depth speculative admission covers around the strict
  /// viewport: 1 prepares only the nearest ring (the padded grid's
  /// bytes-only outline, the shipped behavior); 2+ extends admission to
  /// tiles beyond the padded grid, whose bytes are fetched on the
  /// background lane when the foreground is quiet. Values < 1 are
  /// clamped to 1 at admission time.
  final int speculativeRingDepth;

  /// Decoder used for speculative jobs instead of [TileDecoder] when set.
  /// The vector runtime provides a variant that skips label preparation
  /// for offscreen tiles; `null` falls back to the regular decoder.
  final TileDecoder? speculativeDecoder;

  /// Invoked when a *visible* tile is served synchronously from the
  /// rendered cache during a grid rebuild (the promotion path for
  /// pre-rendered speculative images). The view wires this to arrange
  /// label preparation, which speculative decodes deliberately skip;
  /// [bytes] carries the tile payload from the manager's byte cache so
  /// labels can be prepared even when the runtime's parsed LRU has
  /// evicted the tile. May be null when no bytes are cached.
  void Function(int z, int x, int y, Uint8List? bytes)? onTileServedFromCache;

  final TileFetcher _fetcher;

  /// Turns fetched bytes into a [ui.Image] — the raster codec by default,
  /// the vector parse+render pipeline in vector mode.
  final TileDecoder _decoder;

  /// Internal A/B policy; enabled only for vector runtimes using motion previews.
  final bool adaptiveResolution;
  bool _motionActive = false;
  bool get motionActive => _motionActive;

  String _previewKey(String key) => '$key@motion128';
  bool _hasRenderedImage(String key) =>
      _memoryCache.containsKey(key) ||
      (adaptiveResolution && _memoryCache.containsKey(_previewKey(key)));

  /// Stop admitting upgrades when motion resumes; keep all published imagery.
  void setMotionActive(bool moving) {
    if (_disposed || !adaptiveResolution || moving == _motionActive) return;
    _motionActive = moving;
    if (moving) {
      _loadQueue.removeWhere((job) {
        if (job.jobClass != _JobClass.refinement) return false;
        _queued.remove(job.key);
        _jobsByKey.remove(job.key);
        return true;
      });
      _presentQueue.removeWhere((entry) {
        if (entry.job.jobClass != _JobClass.refinement) return false;
        _inFlight.remove(entry.job.key);
        return true;
      });
    }
    _pumpLoadQueue();
  }

  void _queuePreviewUpgrades() {
    if (!adaptiveResolution || _motionActive || _disposed) return;
    for (final tile in _renderTiles) {
      final key = tile.index;
      if (!tile.isPreview ||
          !_visibleKeys.contains(key) ||
          _memoryCache.containsKey(key) ||
          _queued.contains(key) ||
          _inFlight.contains(key)) {
        continue;
      }
      final dx = tile.lngIndex - centerTileLng;
      final dy = tile.latIndex - centerTileLat;
      _enqueueJob(_LoadJob(
          key: key,
          resourceKey: _resourceKey(zoom, tile.lngIndex, tile.latIndex),
          z: zoom,
          x: tile.lngIndex,
          y: tile.latIndex,
          generation: _generation,
          jobClass: _JobClass.refinement,
          distance: dx * dx + dy * dy,
          byteOnly: false));
    }
  }

  Set<String> _protectedImageKeys(Iterable<String> keys) => {
        for (final key in keys) ...[
          key,
          if (adaptiveResolution && !_memoryCache.containsKey(key))
            _previewKey(key),
        ],
      };

  /// Optional map-owned frame pacing; vector image creation uses the same
  /// scheduler in VectorTileRuntime instead of gating its entire pipeline.
  final TileWorkScheduler? workScheduler;

  /// Whether the supplied decoder already schedules its own heavy stages
  /// through [workScheduler] — `VectorTileRuntime` submits `Picture.toImage`
  /// through the shared image lane itself.
  ///
  /// When true, this manager calls the decoder directly and leaves image
  /// pacing to it. Wrapping such a decoder in the scheduler's image lane
  /// would nest one lane reservation inside another: every active slot
  /// would be held by a decode waiting for a slot itself, stalling the
  /// lane until relevance checks or disposal break the wait.
  ///
  /// This is scheduling ownership, deliberately independent of
  /// [byteOnlyPadding] (which only decides whether padding tiles decode).
  final bool decoderOwnsImageScheduling;

  /// Prefix for all cache keys (memory, byte and Hive). Vector styles set
  /// this to the style id so their entries never collide with raster ones.
  final String cacheNamespace;

  // ── Grid geometry ───────────────────────────────────────────────────
  late int horizontalTileCount;
  late int verticalTileCount;
  late int leftColumnTilesLngIndex;
  late int topRowTilesLatIndex;
  late double leftColumnTilesCanvasX;
  late double topRowTilesCanvasY;

  // ── Center ──────────────────────────────────────────────────────────
  double centerTileLng = 0;
  double centerTileLat = 0;
  double centerCanvasX = 0;
  double centerCanvasY = 0;
  double width;
  double height;
  LatLng centerLatLng;
  int zoom;
  double? _cameraZoom;
  double _zoomScale = 1;

  /// Displayed zoom; network and decode keys continue to use integer [zoom].
  double get cameraZoom => _cameraZoom ?? zoom.toDouble();
  double get zoomScale => _zoomScale;
  double get renderedTileWidth => tileWidth * zoomScale;
  double get renderedTileHeight => tileHeight * zoomScale;

  // ── Visible slots ───────────────────────────────────────────────────
  final List<Tile> _renderTiles = [];
  List<Tile> get renderTiles => _renderTiles;

  // ── Caches ──────────────────────────────────────────────────────────

  /// Owns decoded images, including recently viewed grids and snapshots.
  final RenderedTileCache _memoryCache;

  /// Estimated RGBA pixel memory of retained rendered tiles.
  int get renderedCacheBytes => _memoryCache.bytes;

  /// Point-in-time attribution of the rendered-image cache.
  RenderedTileCacheStats get renderedCacheStats => _memoryCache.stats;

  /// Lifetime rendered-cache eviction reasons (expiry, byte budget,
  /// memory pressure). Monotonic; diff snapshots across a workload.
  RenderedTileCacheMisses get renderedCacheMisses => _memoryCache.misses;

  /// Compressed payload bytes currently retained in memory.
  int get byteCacheBytes => _byteCacheSize;

  /// Entries currently retained in the compressed byte cache.
  int get byteCacheEntries => _byteCache.length;

  /// Logical tiles currently being fetched or decoded.
  int get inFlightLoadCount => _inFlight.length;

  /// Load jobs waiting for a concurrency slot.
  int get queuedLoadCount => _loadQueue.length;

  /// Decoded-but-unpublished presentations (queued plus active).
  int get pendingPresentationCount =>
      _presentQueue.length + _activePresentEntries.length;

  /// Presentations queued but not yet started.
  int get queuedPresentationCount => _presentQueue.length;

  /// Presentations currently decoding/publishing on the presentation lane.
  int get activePresentationCount => _activePresentEntries.length;

  /// Raw network fetches awaiting bytes or timeout.
  int get pendingFetchCount => _pendingFetches.length;

  /// Deliberate response to system memory pressure.
  ///
  /// Drops the in-memory compressed byte cache and every rendered image
  /// that is not protected by the current grid or a pin (zoom-fallback
  /// regions, snapshots). Visible tiles keep painting; evicted imagery is
  /// reloadable from the persistent disk cache or the network. Load state,
  /// failure tracking and the persistent cache are untouched.
  void handleMemoryPressure() {
    if (_disposed) return;
    // Stop speculative work immediately under pressure: drop its queue
    // entries and relevance keys so in-flight decodes abort at their next
    // gate. The rendered images themselves are evicted by the cache flush
    // unless the grid protects them.
    if (speculativePrepare) {
      _loadQueue.removeWhere((job) {
        if (job.jobClass != _JobClass.speculative) return false;
        _queued.remove(job.key);
        _jobsByKey.remove(job.key);
        _speculativeKeys.remove(job.key);
        return true;
      });
      // Speculative presentations waiting for a decode slot are dropped
      // the same way. Already-running decodes cannot be interrupted, but
      // with their relevance keys cleared they abort at the first gate
      // after the decoder returns and dispose their images.
      _presentQueue.removeWhere((entry) {
        if (entry.job.jobClass != _JobClass.speculative) return false;
        _inFlight.remove(entry.job.key);
        _speculativeKeys.remove(entry.job.key);
        return true;
      });
      _speculativeKeys.clear();
      // Suspend re-admission until the camera moves: the system just
      // asked for memory back and idle decodes would rebuild it.
      _speculativeSuspended = true;
    }
    // Prepared zoom window: identical treatment — its queue entries and
    // relevance keys drop so in-flight decodes abort at their next gate,
    // and admission suspends until the camera generation changes (a
    // cleared cache must not refill with offscreen speculation).
    if (preparedZoomWindow && _preparedKeys.isNotEmpty) {
      var cancelled = 0;
      for (final key in _preparedKeys) {
        if (!_hasRenderedImage(key)) cancelled++;
      }
      _loadQueue.removeWhere((job) {
        if (job.jobClass != _JobClass.preparedZoom) return false;
        _queued.remove(job.key);
        _jobsByKey.remove(job.key);
        return true;
      });
      _presentQueue.removeWhere((entry) {
        if (entry.job.jobClass != _JobClass.preparedZoom) return false;
        _inFlight.remove(entry.job.key);
        return true;
      });
      _preparedStats['cancelled'] = _preparedStats['cancelled']! + cancelled;
      _preparedKeys.clear();
      _preparedAdmitted = 0;
      _preparedSuspended = true;
      _trace('prepared: pressure-cancelled=$cancelled');
    }
    _byteCache.clear();
    _byteCacheSize = 0;
    _memoryCache.flushUnused();
  }

  /// Workload-only reload of a settled viewport, preserving parsed data
  /// owned by the vector runtime. The view must release image pins first.
  void reloadRenderedImagesForWorkload() {
    if (_disposed) throw StateError('Tile manager disposed');
    if (pendingPresentationCount != 0) {
      throw StateError(
          'Wait for tile presentations to settle before reloading');
    }
    if (_memoryCache.hasPinnedImages) {
      throw StateError('Release image pins before a workload reload');
    }
    _renderTiles.clear();
    _memoryCache.setActiveKeys({});
    _memoryCache.flushUnused();
    _calcZoom = -1;
    calculate();
    _scheduleTileNotification();
  }

  /// Protects cached images held by a zoom snapshot until it is released.
  VoidCallback retainSnapshot(Iterable<Tile> tiles) =>
      pinRenderedImages(tiles.map((tile) => tile.index));

  void updateRenderedCachePolicy({
    required int maxBytes,
    required Duration retention,
  }) =>
      _memoryCache.updatePolicy(maxBytes: maxBytes, retention: retention);

  /// Compressed PNG bytes for pre-loaded adjacent zoom tiles.
  /// Checked in [_scheduleLoad] for instant decode when a tile becomes visible.
  final LinkedHashMap<String, Uint8List> _byteCache = LinkedHashMap();
  int _byteCacheSize = 0;

  /// Lifetime count of byte-cache entries evicted by the capacity trim
  /// (plan-13 attribution: distinguishes capacity pressure from
  /// deliberate removals such as invalidation and disposal).
  int _byteCacheEvictions = 0;

  /// Evictions [_trimByteCache] performed because the compressed-byte
  /// budget was exceeded. Monotonic; diff snapshots across a workload.
  int get byteCacheEvictions => _byteCacheEvictions;

  /// Tile keys currently being fetched or decoded.
  final Set<String> _inFlight = {};

  /// Tiles that failed recently; retried only after [failureBackoff].
  final Map<String, DateTime> _failedUntil = {};
  final Map<String, TileLoadException> _loadFailures = {};
  ValueChanged<MapTileFailure>? onTileError;
  Duration requestTimeout;
  final Set<_PendingFetch> _pendingFetches = {};
  final MapRequestSession _networkCancel = MapRequestSession();

  MapLoadState get loadState {
    final missing = missingVisibleTileCount;
    final failures = <MapTileFailure>[];
    for (final key in _visibleKeys) {
      final error = _loadFailures[key];
      final job = _jobsByKey[key];
      if (error != null && job != null && !_hasRenderedImage(key)) {
        failures
            .add(MapTileFailure(zoom: job.z, x: job.x, y: job.y, error: error));
      }
    }
    return MapLoadState(
        totalTiles: _visibleKeys.length,
        loadedTiles: _visibleKeys.length - missing,
        loadingTiles: missing - failures.length,
        failures: failures);
  }

  /// Retries missing viewport tiles immediately, including permanent HTTP
  /// failures explicitly requested by the user. Loaded tiles stay intact.
  void retryVisibleTiles() {
    if (_disposed) return;
    for (final key in _visibleKeys) {
      _retryTimers.remove(key)?.cancel();
      _failedUntil.remove(key);
      _loadFailures.remove(key);
      final job = _jobsByKey[key];
      if (job != null && !_memoryCache.containsKey(key)) _enqueueJob(job);
    }
    _scheduleTileNotification();
    _pumpLoadQueue();
  }

  // ── Padding & pre-loading ───────────────────────────────────────────
  final int tilePadding;
  final bool preloadAdjacentZoom;

  /// Adjacent-zoom byte preload depth (levels either side). See
  /// [preloadZoomDepthByDefine].
  final int preloadZoomDepth;

  /// Prepared zoom window enabled. See [preparedWindowByDefine].
  final bool preparedZoomWindow;

  /// Prepared window depth (levels either side). See
  /// [preparedWindowDepthByDefine].
  final int preparedWindowDepth;

  /// Maximum prepared-window jobs outstanding (queued or in flight) at
  /// once — the shipped default. Prepared jobs run the full pipeline, so
  /// this bounds their CPU/network share of the background lane; the
  /// per-generation budget bounds the total.
  static const int defaultMaxConcurrentPrepared = 12;

  /// Default per-generation prepared admissions (~256 KB rendered each,
  /// so this also bounds the extra rendered-cache occupancy while the
  /// camera rests).
  static const int defaultMaxPreparedPerGeneration = 48;

  /// Upper bound on prepared tiles admitted per camera generation. See
  /// [defaultMaxPreparedPerGeneration].
  final int maxPreparedPerGeneration;

  /// Upper bound on prepared-window jobs executing at once. See
  /// [defaultMaxConcurrentPrepared].
  final int maxConcurrentPrepared;

  /// Optional hard bounding box the camera can never leave. `null`
  /// disables the constraint.
  LatLngBounds? cameraBounds;

  /// When `true`, the off-screen padding ring is fetched as compressed
  /// bytes only and is **not** decoded until it enters the viewport.
  ///
  /// Vector mode sets this: a vector tile decode runs MVT parsing, ~74
  /// style-layer passes, path construction, and `Picture.toImage`, so
  /// decoding all 80 padded tiles at mode switch dominates the frame
  /// budget. Raster mode leaves it `false` because a raster decode is
  /// cheap and the padded images make panning instant.
  ///
  /// Visible tiles are always decoded immediately regardless of this
  /// flag. When a prefetched padding tile scrolls into view, the next
  /// `calculate()` finds its bytes in the byte cache and decodes on
  /// demand.
  final bool byteOnlyPadding;

  /// How many background jobs (bytes-only padding, adjacent-zoom preload,
  /// speculative and prepared-window work) may execute at once. Defaults to
  /// [maxConcurrentBackgroundLoads]; vector payloads pass
  /// [vectorBackgroundLoads]. With a [laneBudget] the width follows the link.
  int get backgroundLoadLimit =>
      laneBudget?.backgroundLimit(activeForeground: _activeForegroundLoads) ??
      _fixedBackgroundLoads;
  final int _fixedBackgroundLoads;

  /// How many foreground (strict-viewport) loads may execute at once.
  /// Defaults to [maxConcurrentVisibleLoads]; vector payloads pass
  /// [vectorVisibleLoads]. With a [laneBudget] the width follows the link.
  int get visibleLoadLimit =>
      laneBudget?.foregroundLimit ?? _fixedVisibleLoads;
  final int _fixedVisibleLoads;

  /// Sizes both lanes from measured throughput and first-byte latency instead
  /// of fixed constants (see [LaneBudget]). Null keeps the fixed widths.
  /// [MapView] creates one for native vector payloads.
  final LaneBudget? laneBudget;

  /// Aborts requests the camera has moved away from when visible tiles are
  /// waiting for a lane slot, so their slot and their share of the link go to
  /// the viewport instead of finishing a download nobody wants. Only requests
  /// whose every waiting job is stale are aborted, and only where the
  /// transport can abort (the native HTTP worker and the Dio fetcher).
  final bool cancelStaleLoads;

  /// How long a request's tile must have been unwanted before it is aborted.
  /// A pinch oscillates across zoom levels about every second and a half; a
  /// request aborted on the way out is requested again on the way back, and
  /// with no grace period nothing ever finishes (Galaxy A33, 8 Mbit/s, cold
  /// pinch: 270 requests aborted for 14 completed). A tile that comes back
  /// inside the grace period keeps its download.
  final Duration cancelStaleGrace;

  /// Gesture-driven prefetch: while a zoom gesture moves, fetch the bytes of
  /// the next level in its direction (z+1 zooming in, z-1 zooming out) around
  /// the predicted viewport, so the grid switch finds them cached. Bytes only:
  /// nothing is parsed, recorded or rasterized during the gesture, so it adds
  /// no UI work. Off by default at the manager level; [MapView] enables it
  /// for vector payloads.
  final bool gesturePrefetch;

  /// Upper bound on prefetch tiles admitted per gesture direction.
  static const int maxGesturePrefetch = 32;

  /// Zoom distance (levels) a gesture must travel before its direction is
  /// trusted, and the hysteresis against jitter reversals is twice this.
  static const double gesturePrefetchMinZoomDelta = 0.05;

  /// A pause this long between zoom updates starts a new gesture.
  static const Duration _gestureIdleReset = Duration(milliseconds: 400);

  int _gestureDirection = 0;
  double _gestureExtremeZoom = 0;
  int _gestureAdmitted = 0;
  DateTime? _gestureLastAt;

  /// Debounce timer for adjacent zoom pre-loading.
  Timer? _preloadTimer;

  /// Debounce timer for prepared-window re-admission after ANY camera
  /// change (pans included): prediction inputs are invalidated by a pan,
  /// and the idle tick re-predicts around the live center so a zoom
  /// shortly after a pan finds its level already prepared. Zoom changes
  /// admit instantly through the queue pump instead.
  Timer? _preparedIdleTimer;

  /// The zoom level that was last pre-loaded for.
  int _lastPreloadedZoom = -1;

  /// The tile coords of the center when pre-loading last ran.
  int _lastPreloadCenterX = 0;
  int _lastPreloadCenterY = 0;

  /// True while a preload pass left candidates unqueued (cap or byte-cache
  /// share reached); a continuation timer re-runs it as the lane drains.
  bool _preloadPending = false;

  // ── Prepared zoom window (plan 13 Phase E) ───────────────────────────

  /// Admitted prepared-window keys at the current camera generation:
  /// queued, in flight or imaged-but-unseen. Gates the queue relevance
  /// check (prepared tiles live off-grid) and bounds double admission.
  final Set<String> _preparedKeys = {};

  /// Prepared tiles admitted this camera generation (budget counter).
  int _preparedAdmitted = 0;

  /// The camera generation the prepared budget belongs to.
  int _preparedGeneration = -1;

  /// Prediction inputs captured at the last camera change, in the
  /// capture-time zoom's tile units: the gesture focal point, the camera
  /// center and the captured fractional scale. The focal-preserving
  /// projection maps the camera center to a target zoom z' as
  /// `C' = [C + (F − C)·(1 − zoomScale)]·2^(z' − captureZoom)` — the
  /// geographic point under the fingers stays at its screen offset.
  /// Null until the first camera change; a pan invalidates the capture
  /// (it moves the camera without re-capturing the focal relation), and
  /// prediction then falls back to the live center.
  double? _preparedFocalLng;
  double? _preparedFocalLat;
  double? _preparedCenterLng;
  double? _preparedCenterLat;
  double? _preparedZoomScale;

  /// The integer zoom the prediction inputs were captured at. Growth
  /// factors are computed against this base, never against the current
  /// zoom — after a zoom change the capture lives in a different
  /// coordinate system than `zoom + dz`.
  int? _preparedCaptureZoom;

  /// Guard while a zoom-change method performs its own center mutation:
  /// the setters below invalidate a stale capture, but the zoom methods
  /// immediately install a fresh one.
  bool _suppressPredictionInvalidation = false;

  /// A pan moves the camera without re-capturing the focal relation.
  /// Drop the capture so prediction follows the live center instead of
  /// continuing around a previous location.
  void _invalidatePreparedCapture() {
    if (_suppressPredictionInvalidation) return;
    _preparedFocalLng = null;
    _preparedFocalLat = null;
    _preparedCenterLng = null;
    _preparedCenterLat = null;
    _preparedZoomScale = null;
    _preparedCaptureZoom = null;
  }

  /// Sign of the most recent camera zoom change (+1 in, −1 out, 0 none):
  /// orders which level sign prepares first within a shell.
  int _zoomDirection = 0;

  /// True after memory pressure cleared prepared work; admission stays
  /// suspended until the camera generation changes (the system just asked
  /// for memory back — idle preparation would rebuild it).
  bool _preparedSuspended = false;

  /// A/B counters: admitted (jobs enqueued), promoted (image became
  /// visible through the cache-hit path), cancelled (dropped by a camera
  /// change before completing).
  final Map<String, int> _preparedStats = {
    'admitted': 0,
    'promoted': 0,
    'cancelled': 0,
  };

  /// Prepared-window A/B counters (process-lifetime). Wasted preparation
  /// rate ≈ (admitted − promoted) / admitted.
  Map<String, int> get debugPreparedWindowStats =>
      Map.unmodifiable(_preparedStats);

  // ── Strict viewport (Phase 1) ───────────────────────────────────────
  //
  // [calculate] retains the un-padded viewport ranges so readiness checks
  // and the scheduler can distinguish tiles that must be decoded from the
  // padding ring that intentionally may stay as bytes only.

  int _visibleHorizontalCount = 0;
  int _visibleVerticalCount = 0;

  /// Keys of currently visible, valid-world slots.
  final Set<String> _visibleKeys = {};

  /// Tiles with admitted speculative work (queued, loading or presenting).
  /// Extends [isTileRelevant] so the runtime does not abort speculative
  /// decodes; cleared when the job terminates or the tile leaves the
  /// padded grid.
  final Set<String> _speculativeKeys = {};

  /// Speculative decodes admitted for the current camera generation;
  /// reset by every grid membership change in [calculate].
  int _speculativeAdmitted = 0;

  /// Whether memory pressure suspended speculative admission until the
  /// next camera generation — re-admitting straight after a flush would
  /// immediately rebuild the memory the system just asked to release.
  bool _speculativeSuspended = false;

  /// Membership signature of the last reconciled grid. Sub-tile camera
  /// motion that keeps this signature unchanged only refreshes paint
  /// anchors instead of rebuilding slots, jobs and cache keys.
  int _calcZoom = -1;
  int _calcLeftLng = 0;
  int _calcTopLat = 0;
  int _calcHCount = -1;
  int _calcVCount = -1;

  // ── Generation-aware scheduler (Phase 2) ────────────────────────────
  //
  // All load work enters [_loadQueue] and is drained in priority order:
  // newer camera generation first, then visible > padding > adjacent
  // zoom, then nearest-to-center. Visible work has its own concurrency
  // gate and always runs ahead of background preloads.

  int _generation = 0;

  /// The current camera generation. Bumped whenever grid geometry changes.
  int get generation => _generation;

  final List<_LoadJob> _loadQueue = [];

  /// Keys that are queued but not yet executing.
  final Set<String> _queued = {};

  /// Foreground load jobs currently executing. Bounded by
  /// [maxConcurrentVisibleLoads]; background preloads are held back while
  /// this is nonzero so visible work never competes for sockets with
  /// padding/adjacent-zoom fetches.
  int _activeForegroundLoads = 0;

  /// Background preload jobs currently executing. Bounded by
  /// [backgroundLoadLimit].
  int _activeBackgroundLoads = 0;

  /// Lane slots held by resource-stage jobs, so a request the camera has left
  /// can be found and aborted.
  final Set<_LanePermit> _permits = {};

  /// Re-runs the scheduler when the first unwanted request's grace period ends.
  Timer? _staleTimer;

  /// Abort handle of the network request behind each in-flight resource.
  final Map<String, HttpFetchHandle> _resourceHandles = {};

  /// Monotonic clock for fetch durations fed to [laneBudget]. One clock for the
  /// whole process: the budget is shared between maps, so timestamps from
  /// different managers must be on the same time base (a per-manager clock
  /// mixed bases and turned a 1 MB/s link into a 14 MB/s estimate).
  static final Stopwatch _fetchClock = Stopwatch()..start();

  /// Current time on the fetch clock, in microseconds.
  @visibleForTesting
  static int get fetchClockMicros => _fetchClock.elapsedMicroseconds;

  // ── Presentation stage (split from resource fetching) ───────────────
  //
  // Resource jobs (disk/network) only acquire bytes and populate the byte
  // cache, then hand off to this separate, bounded presentation queue. The
  // resource permit is released as soon as bytes exist, so a new camera
  // generation can fetch its centre tiles without waiting behind an older
  // tile that is still rendering. Queued presentations are dropped on a
  // camera change without discarding already-downloaded bytes.

  /// Jobs that have bytes and are waiting for the decode lane.
  final List<_PresentJob> _presentQueue = [];

  /// Presentation jobs currently decoding.
  int _activePresentations = 0;

  /// Presentations run on the UI/raster budget independently of network
  /// fetches. Kept at the visible-fetch limit so raster coverage is not
  /// slowed; the vector runtime further gates its own lane (1 on web) and
  /// re-orders waiters by demand.
  static const int maxConcurrentPresentations = maxConcurrentVisibleLoads;

  /// Payload-versioned corruption recovery per canonical resource. A rejected
  /// payload keeps one shared recovery future until all presentations holding
  /// that payload drain, so stale siblings cannot invalidate its replacement.
  final Map<String, _CorruptResourceState> _corruptResources = {};

  /// Presentations currently inside [_present], used to retire corruption
  /// state only after no stale sibling can report the rejected payload.
  final Set<_PresentJob> _activePresentEntries = {};

  /// Stable identity token attached to each in-memory payload object.
  final Expando<Object> _payloadVersions = Expando<Object>();

  /// One-shot timers that re-enqueue a failed job after [failureBackoff],
  /// so retries no longer depend on a grid-rebuilding `calculate()`.
  final Map<String, Timer> _retryTimers = {};

  /// The latest (highest-priority) job descriptor seen for each key. Retry
  /// timers use this instead of the descriptor captured when the failure was
  /// scheduled, so a tile promoted from padding to visible is retried with
  /// its current generation/class/`byteOnly` rather than stale metadata.
  final Map<String, _LoadJob> _jobsByKey = {};

  // ── HTTP isolate (persistent background isolate for all network I/O) ─
  /// Handed in by the caller when a worker was started earlier (with warm
  /// connections); this manager owns and disposes it either way.
  final HttpIsolate _httpIsolate;

  /// Alternative tile transport replacing the worker's downloads
  /// (`MapView(tileTransport:)`): HTTP/2-capable clients plug in from the
  /// application for measurement runs. Null keeps the native worker.
  final TileHttpTransport? transport;

  /// Builds a tile URL from coordinates. When set, network requests
  /// go through the HTTP isolate for TCP connection reuse. When null,
  /// falls back to the [_fetcher] function.
  final String Function(int z, int x, int y)? _urlBuilder;

  /// Builds the canonical source identity of a logical tile. When null a
  /// digest of the URL builder is used, then the wrapped logical coordinates.
  final TileResourceKeyBuilder? _resourceKeyBuilder;

  /// In-flight shared source fetches keyed by resource identity. A single
  /// resource future fans out to every logical slot waiting on it, so
  /// over-zoom siblings and wrapped-X duplicates download once.
  final Map<String, Future<Uint8List>> _resourceFetches = {};

  /// Writes currently committing. Legacy records await this exact future
  /// before deletion instead of treating a merely scheduled write as success.
  final Map<String, Future<bool>> _resourceWrites = {};

  /// Legacy logical disk key associated with bytes in [_byteCache]. Retained
  /// across aborts/transient decoder failures until canonical migration wins.
  final Map<String, String> _legacyDiskKeys = {};

  // ── Lifecycle ───────────────────────────────────────────────────────
  bool _disposed = false;

  /// Grid/camera revision — bumped only when the visible grid geometry
  /// (center, zoom, or viewport size) changes.
  int _gridRevision = 0;

  /// Tile-content revision — bumped when a tile image is published.
  int _contentRevision = 0;

  /// Combined revision used by painters' `shouldRepaint`. Strictly
  /// increasing because both parts only ever increment.
  int get revision => _gridRevision + _contentRevision;

  int get gridRevision => _gridRevision;
  int get contentRevision => _contentRevision;

  /// True while a content-change notification is registered for the next
  /// frame. Completing many tiles in one frame produces one callback.
  bool _tileNotificationScheduled = false;

  VoidCallback? onTilesChanged;

  // ── Strict viewport readiness (Phase 1) ─────────────────────────────

  /// Number of tiles in the strict (un-padded) viewport that have no
  /// image yet. Padding and invalid world-Y cells are ignored, so a
  /// vector-mode padding ring that is intentionally bytes-only never
  /// blocks readiness.
  int get missingVisibleTileCount {
    if (_visibleHorizontalCount <= 0 || _visibleVerticalCount <= 0) return 0;
    final n = 1 << zoom;
    var missing = 0;
    for (var h = 0; h < _visibleHorizontalCount; h++) {
      final row = (h + tilePadding) * verticalTileCount;
      for (var v = 0; v < _visibleVerticalCount; v++) {
        final listIndex = row + tilePadding + v;
        if (listIndex >= _renderTiles.length) continue;
        final tile = _renderTiles[listIndex];
        if (tile.latIndex < 0 || tile.latIndex >= n) continue;
        if (tile.sourceTile == null) missing++;
      }
    }
    return missing;
  }

  /// `true` when every visible, valid-world slot has an image. Padding
  /// and off-world cells are ignored.
  bool get visibleTilesReady => missingVisibleTileCount == 0;

  /// Number of strict-viewport grid cells (including off-world rows).
  int get visibleTileCount => _visibleHorizontalCount * _visibleVerticalCount;

  /// Point-in-time strict-viewport coverage for workload measurement:
  /// which cells show imagery — their own published image, or fallback
  /// imagery when [isFallbackCovered] says a cell has it — and which
  /// retain their own current-zoom image (sharp), ignoring off-world
  /// rows and padding. Reports cell identities and pixel-area-weighted
  /// fractions beside the cell counts so harnesses can distinguish
  /// cell-count coverage from visible pixel area and track cells newly
  /// exposed during motion.
  FosmTileCoverage coverage(
      {bool Function(String cellKey)? isFallbackCovered}) {
    if (_visibleHorizontalCount <= 0 || _visibleVerticalCount <= 0) {
      return const FosmTileCoverage.empty();
    }
    final n = 1 << zoom;
    final tileW = renderedTileWidth;
    final tileH = renderedTileHeight;
    // Strict-viewport origin within the padded grid: the grid anchors
    // were rebased onto the padded origin by [calculate], so the first
    // strict cell sits `tilePadding` cells in.
    final gridLeft = leftColumnTilesCanvasX + tilePadding * tileW;
    final gridTop = topRowTilesCanvasY + tilePadding * tileH;
    var visible = 0;
    var covered = 0;
    var sharp = 0;
    var visibleArea = 0.0;
    var coveredArea = 0.0;
    var sharpArea = 0.0;
    final visibleIds = <String>{};
    final coveredIds = <String>{};
    final sharpIds = <String>{};
    for (var h = 0; h < _visibleHorizontalCount; h++) {
      final row = (h + tilePadding) * verticalTileCount;
      for (var v = 0; v < _visibleVerticalCount; v++) {
        final listIndex = row + tilePadding + v;
        if (listIndex >= _renderTiles.length) continue;
        final tile = _renderTiles[listIndex];
        if (tile.latIndex < 0 || tile.latIndex >= n) continue;
        visible++;
        visibleIds.add(tile.index);
        // Pixel-area weight: this cell's intersection with the viewport
        // rectangle ([0, width] × [0, height] in canvas coordinates).
        final cellLeft = gridLeft + h * tileW;
        final cellTop = gridTop + v * tileH;
        final overlapW =
            (cellLeft + tileW).clamp(0.0, width) - cellLeft.clamp(0.0, width);
        final overlapH =
            (cellTop + tileH).clamp(0.0, height) - cellTop.clamp(0.0, height);
        final area = overlapW * overlapH;
        visibleArea += area;
        // Non-promoting probe: a measurement getter must not refresh LRU
        // positions and thereby perturb the eviction behaviour it watches.
        if (_memoryCache.containsKey(tile.index)) {
          sharp++;
          covered++;
          sharpIds.add(tile.index);
          coveredIds.add(tile.index);
          sharpArea += area;
          coveredArea += area;
        } else if (tile.sourceTile != null ||
            (isFallbackCovered?.call(tile.index) ?? false)) {
          // Published into the grid but not (yet) retained at the
          // current-zoom key, or covered by zoom-fallback imagery — the
          // cell shows something, but not its own sharp tile.
          covered++;
          coveredIds.add(tile.index);
          coveredArea += area;
        }
      }
    }
    return FosmTileCoverage(
      visibleCells: visible,
      coveredCells: covered,
      sharpCells: sharp,
      visibleCellIds: visibleIds,
      coveredCellIds: coveredIds,
      sharpCellIds: sharpIds,
      visibleAreaPx: visibleArea,
      coveredAreaPx: coveredArea,
      sharpAreaPx: sharpArea,
    );
  }

  /// Strict (un-padded) viewport grid dimensions last computed by
  /// [calculate]. Exposed for the per-region zoom-fallback coverage,
  /// which walks exactly the cells readiness ignores padding for.
  int get visibleHorizontalCount => _visibleHorizontalCount;
  int get visibleVerticalCount => _visibleVerticalCount;

  /// Whether [z]/[x]/[y] still justifies the expensive decode of the
  /// current mode.
  ///
  /// In vector mode (`byteOnlyPadding == true`) only strict-viewport slots
  /// are decode-relevant: the padding ring is deliberately bytes-only, so a
  /// visible tile that scrolls into padding must abort before parse/render/
  /// `toImage` and must not publish an image or repaint. The exception is
  /// admitted speculative preparation (plan 06), whose tiles must stay
  /// relevant until they finish or leave the padded grid. Raster mode keeps
  /// decoding its padded render set because raster decodes are cheap and the
  /// padded images make panning instant.
  bool isTileRelevant(int z, int x, int y) {
    final key = _key(z, x, y);
    if (byteOnlyPadding) {
      return _visibleKeys.contains(key) ||
          _speculativeKeys.contains(key) ||
          _preparedKeys.contains(key);
    }
    return _renderIndex(key) != -1;
  }

  /// Whether the logical tile is in the strict viewport — visible demand,
  /// not the padding ring and not speculative relevance. The runtime's
  /// label path distinguishes the two for speculative decodes: relevance
  /// alone cannot decide label timing, because admitted speculation is
  /// deliberately relevant while offscreen.
  bool isTileVisible(int z, int x, int y) =>
      _visibleKeys.contains(_key(z, x, y));

  /// Presentation priority for [VectorTileRuntime]'s decode lane: higher
  /// values run first. Newer camera generations outrank older ones; within a
  /// generation visible tiles outrank padding, and nearer-centre tiles
  /// outrank the edge.
  ///
  /// Evaluated when the single presentation slot frees up, so a camera change
  /// re-ranks work that is already queued instead of letting the old FIFO
  /// order persist.
  int tileDecodePriority(int z, int x, int y) {
    final key = _key(z, x, y);
    final visible = _visibleKeys.contains(key);
    final speculative = _speculativeKeys.contains(key);
    final inRender = _renderIndex(key) != -1;
    // Speculative work ranks below every foreground class: below visible
    // tiles and below raster-mode padding decodes, so a camera change that
    // queues real work preempts it at the decode lane.
    final preview = adaptiveResolution &&
        _renderIndex(key) != -1 &&
        _renderTiles[_renderIndex(key)].isPreview;
    final classRank = visible
        ? (preview ? 2 : 3)
        : (inRender && !speculative ? 2 : (speculative ? 1 : 0));
    var proximity = 0;
    if (z == zoom) {
      final dx = (x + 0.5) - centerTileLng;
      final dy = (y + 0.5) - centerTileLat;
      proximity = (1000 / (1 + dx * dx + dy * dy)).round().clamp(0, 1000);
    }
    return _generation * 100000 + classRank * 10000 + proximity;
  }

  TileManager.init({
    required this.width,
    required this.height,
    required this.centerLatLng,
    required this.zoom,
    double? cameraZoom,
    TileFetcher? fetcher,
    TileDecoder? decoder,
    this.workScheduler,
    String Function(int z, int x, int y)? urlBuilder,
    this._resourceKeyBuilder,
    this.cacheNamespace = '',
    this.tilePadding = defaultTilePadding,
    this.preloadAdjacentZoom = true,
    this.preloadZoomDepth = preloadZoomDepthByDefine,
    this.preparedZoomWindow = preparedWindowByDefine,
    this.preparedWindowDepth = preparedWindowDepthByDefine,
    this.maxPreparedPerGeneration = defaultMaxPreparedPerGeneration,
    this.maxConcurrentPrepared = defaultMaxConcurrentPrepared,
    this.byteOnlyPadding = false,
    int? backgroundLoads,
    int? visibleLoads,
    this.laneBudget,
    this.cancelStaleLoads = false,
    this.cancelStaleGrace = const Duration(seconds: 1),
    this.gesturePrefetch = false,
    this.decoderOwnsImageScheduling = false,
    this.adaptiveResolution = false,
    this.preloadDebounce = const Duration(milliseconds: 500),
    this.speculativePrepare = false,
    this.maxSpeculativePrepares = 12,
    this.speculativeRingDepth = 1,
    this.speculativeDecoder,
    this.cameraBounds,
    int maxRenderedCacheBytes = RenderedTileCache.defaultMaxBytes,
    Duration renderedCacheRetention = RenderedTileCache.defaultRetention,
    this.requestTimeout = TileLoadException.defaultRequestTimeout,
    HttpIsolate? httpIsolate,
    this.transport,
  })  : _httpIsolate = httpIsolate ?? HttpIsolate(),
        _memoryCache = RenderedTileCache(
          maxBytes: maxRenderedCacheBytes,
          retention: renderedCacheRetention,
        ),
        _fetcher = fetcher ?? osmTileFetcher,
        _decoder = decoder ?? _decodeRasterTile,
        _fixedBackgroundLoads = backgroundLoads ?? maxConcurrentBackgroundLoads,
        _fixedVisibleLoads = visibleLoads ?? maxConcurrentVisibleLoads,
        _urlBuilder = urlBuilder {
    validateRequestTimeout(requestTimeout);
    if (cameraZoom != null) {
      _validateCameraZoom(cameraZoom);
      _cameraZoom = cameraZoom;
      zoom = cameraZoom.round();
      _zoomScale = math.pow(2, cameraZoom - zoom).toDouble();
    }
    centerCanvasX = width / 2;
    centerCanvasY = height / 2;
    setCenterTile();

    // Spawn the HTTP isolate when this manager downloads through it so
    // that visible tile fetches and preloads use the persistent background
    // isolate (TCP connection reuse). An injected transport replaces the
    // worker's downloads entirely — spawning it would contradict that and
    // spend startup work the run never uses. On web this is a no-op.
    if (urlBuilder != null && transport == null) {
      unawaited(_httpIsolate.spawn().catchError((Object _) {}));
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _tileNotificationScheduled = false;
    _preloadTimer?.cancel();
    _preloadTimer = null;
    _preparedIdleTimer?.cancel();
    _preparedIdleTimer = null;
    for (final timer in _retryTimers.values) {
      timer.cancel();
    }
    _retryTimers.clear();
    _jobsByKey.clear();
    _resourceFetches.clear();
    _permits.clear();
    _resourceHandles.clear();
    _staleTimer?.cancel();
    _staleTimer = null;
    _resourceWrites.clear();
    _legacyDiskKeys.clear();
    _httpIsolate.dispose();
    _networkCancel.cancel('Map disposed');
    for (final fetch in _pendingFetches.toList()) {
      fetch.timer.cancel();
      // An injected transport aborts through its handle (the worker's
      // sockets die with _httpIsolate.dispose above; Dio's with
      // _networkCancel).
      fetch.handle?.cancel();
      if (!fetch.result.isCompleted) {
        fetch.result.completeError(const TileLoadException(
            TileFailureKind.cancelled, 'Map request cancelled'));
      }
    }
    _pendingFetches.clear();
    onTilesChanged = null;
    onTileError = null;
    _loadFailures.clear();
    _renderTiles.clear();
    _inFlight.clear();
    _loadQueue.clear();
    _queued.clear();
    _visibleKeys.clear();
    _failedUntil.clear();
    _presentQueue.clear();
    _activePresentEntries.clear();
    _corruptResources.clear();
    _activeForegroundLoads = 0;
    _activeBackgroundLoads = 0;
    _activePresentations = 0;
    _memoryCache.dispose();
    _byteCache.clear();
    _byteCacheSize = 0;
  }

  // ── Center helpers ──────────────────────────────────────────────────

  void setCenterTile({LatLng? latLng}) {
    if (latLng != null) centerLatLng = latLng;
    final lat = clampLatitude(centerLatLng.latitude);
    final lng = clampLongitude(centerLatLng.longitude);
    centerLatLng = LatLng(latitude: lat, longitude: lng);
    centerTileLng = lon2TileX(lng, zoom);
    centerTileLat = lat2TileY(lat, zoom);
    _clampTileCoords();
    final unclampedLng = centerTileLng;
    final unclampedLat = centerTileLat;
    _clampToCameraBounds();
    // Re-derive the geographic center only when the camera-bounds clamp
    // actually moved the camera, so an unconstrained setCenterTile keeps
    // the exact lat/lng it was given.
    if (centerTileLng != unclampedLng || centerTileLat != unclampedLat) {
      centerLatLng = LatLng(
        latitude: tileY2Lat(centerTileLat, zoom),
        longitude: tileX2Lng(centerTileLng, zoom),
      );
    }
    _invalidatePreparedCapture();
  }

  void setCenterFromTileCoords(double tileLng, double tileLat) {
    final n = math.pow(2, zoom).toDouble();
    centerTileLng = tileLng.clamp(0.0, n);
    centerTileLat = tileLat.clamp(0.0, n);
    _clampToCameraBounds();
    centerLatLng = LatLng(
      latitude: tileY2Lat(centerTileLat, zoom),
      longitude: tileX2Lng(centerTileLng, zoom),
    );
    _invalidatePreparedCapture();
  }

  void _clampTileCoords() {
    final n = math.pow(2, zoom).toDouble();
    centerTileLng = centerTileLng.clamp(0.0, n);
    centerTileLat = centerTileLat.clamp(0.0, n);
  }

  /// Constrains the camera center so the viewport never shows anything
  /// outside [cameraBounds] at the current zoom. When the bounds are
  /// smaller than the viewport, the camera pins to the bounds' center.
  void _clampToCameraBounds() {
    final bounds = cameraBounds;
    if (bounds == null) return;
    final minX = lon2TileX(bounds.west, zoom);
    final maxX = lon2TileX(bounds.east, zoom);
    final minY = lat2TileY(bounds.north, zoom); // north = smaller tile Y
    final maxY = lat2TileY(bounds.south, zoom);
    final halfW = width / (2 * renderedTileWidth);
    final halfH = height / (2 * renderedTileHeight);
    // Bounds smaller than viewport → pin to their center; else clamp.
    centerTileLng = (maxX - minX <= halfW * 2)
        ? (minX + maxX) / 2
        : centerTileLng.clamp(minX + halfW, maxX - halfW);
    centerTileLat = (maxY - minY <= halfH * 2)
        ? (minY + maxY) / 2
        : centerTileLat.clamp(minY + halfH, maxY - halfH);
  }

  /// Sets the hard camera constraint to [bounds] (`null` frees the
  /// camera) and snaps the current camera inside it if it was outside.
  void setCameraBounds(LatLngBounds? bounds) {
    cameraBounds = bounds;
    _clampToCameraBounds();
    centerLatLng = LatLng(
      latitude: tileY2Lat(centerTileLat, zoom),
      longitude: tileX2Lng(centerTileLng, zoom),
    );
    calculate();
  }

  /// Projects a geographic point to viewport-local pixels under the
  /// current camera (center + zoom). Valid for the frame in which it is
  /// called — pan/zoom update the camera continuously.
  Offset latLngToScreen(LatLng point) {
    final tileX = lon2TileX(point.longitude, zoom);
    final tileY = lat2TileY(point.latitude, zoom);
    return Offset(
      (tileX - centerTileLng) * renderedTileWidth + centerCanvasX,
      (tileY - centerTileLat) * renderedTileHeight + centerCanvasY,
    );
  }

  /// Inverse viewport projection. Longitudes wrap to [-180, 180); latitude
  /// clamps to the Web Mercator range when the press is outside world rows.
  LatLng screenToLatLng(Offset position) {
    if (!position.dx.isFinite || !position.dy.isFinite) {
      throw ArgumentError.value(position, 'position', 'must be finite');
    }
    final x = centerTileLng + (position.dx - centerCanvasX) / renderedTileWidth;
    final y =
        centerTileLat + (position.dy - centerCanvasY) / renderedTileHeight;
    return LatLng(
      latitude: tileY2Lat(y.clamp(0.0, (1 << zoom).toDouble()), zoom),
      longitude: (tileX2Lng(x, zoom) + 180) % 360 - 180,
    );
  }

  void resize(Size size) {
    width = size.width;
    height = size.height;
    centerCanvasX = width / 2;
    centerCanvasY = height / 2;
    final unclampedLng = centerTileLng;
    final unclampedLat = centerTileLat;
    _clampToCameraBounds();
    if (centerTileLng != unclampedLng || centerTileLat != unclampedLat) {
      centerLatLng = LatLng(
        latitude: tileY2Lat(centerTileLat, zoom),
        longitude: tileX2Lng(centerTileLng, zoom),
      );
    }
  }

  void setZoom(int newZoom) {
    if (newZoom == zoom && _cameraZoom == null) return;
    _zoomDirection = newZoom > zoom ? 1 : -1;
    // Capture at the pre-change zoom.
    final captureZoom = zoom;
    final capturedCenterLng = centerTileLng;
    final capturedCenterLat = centerTileLat;
    final capturedScale = _zoomScale;
    _suppressPredictionInvalidation = true;
    _cameraZoom = null;
    _zoomScale = 1;
    zoom = newZoom;
    setCenterTile();
    _suppressPredictionInvalidation = false;
    // Center-preserving integer jump: focal == center.
    _preparedFocalLng = capturedCenterLng;
    _preparedFocalLat = capturedCenterLat;
    _preparedCenterLng = capturedCenterLng;
    _preparedCenterLat = capturedCenterLat;
    _preparedZoomScale = capturedScale;
    _preparedCaptureZoom = captureZoom;
    calculate();
  }

  void setZoomWithFocalPoint(int newZoom, Offset focalLocal, int oldZoom) {
    if (newZoom == zoom && cameraZoom == newZoom) return;
    _zoomDirection = newZoom > oldZoom ? 1 : -1;
    // Capture at the pre-change zoom (the focal vars below are already
    // in old-zoom tile units) before anything mutates.
    final captureZoom = zoom;
    final capturedScale = _zoomScale;
    final capturedCenterLng = centerTileLng;
    final capturedCenterLat = centerTileLat;
    final capturedFocalLng =
        centerTileLng + (focalLocal.dx - centerCanvasX) / renderedTileWidth;
    final capturedFocalLat =
        centerTileLat + (focalLocal.dy - centerCanvasY) / renderedTileHeight;
    final focalLng = tileX2Lng(capturedFocalLng, oldZoom);
    final focalLat = tileY2Lat(capturedFocalLat, oldZoom);

    final newFocalTileLng = lon2TileX(focalLng, newZoom);
    final newFocalTileLat = lat2TileY(focalLat, newZoom);

    _cameraZoom = null;
    _zoomScale = 1;
    final newCenterTileLng =
        newFocalTileLng - (focalLocal.dx - centerCanvasX) / renderedTileWidth;
    final newCenterTileLat =
        newFocalTileLat - (focalLocal.dy - centerCanvasY) / renderedTileHeight;

    zoom = newZoom;
    _suppressPredictionInvalidation = true;
    setCenterFromTileCoords(newCenterTileLng, newCenterTileLat);
    _suppressPredictionInvalidation = false;
    _preparedFocalLng = capturedFocalLng;
    _preparedFocalLat = capturedFocalLat;
    _preparedCenterLng = capturedCenterLng;
    _preparedCenterLat = capturedCenterLat;
    _preparedZoomScale = capturedScale;
    _preparedCaptureZoom = captureZoom;
    calculate();
  }

  static void _validateCameraZoom(double value) {
    if (!value.isFinite || value < 0 || value > 30) {
      throw ArgumentError.value(
          value, 'cameraZoom', 'must be finite and between 0 and 30');
    }
  }

  /// Changes the display scale while selecting the nearest integer tile grid.
  /// The geographic point under [focalPoint] remains stationary unless bounds
  /// clamp the camera. Calling with the same value is a true no-op.
  void setCameraZoom(double value, {Offset? focalPoint}) {
    _validateCameraZoom(value);
    if (value == cameraZoom) return;
    final previousCameraZoom = cameraZoom;
    // Prepared-window prediction inputs: zoom direction, the gesture
    // focal point, the camera center, the fractional scale and the
    // capture zoom — all in capture-time tile units, so the
    // focal-preserving projection can map the center to each target
    // zoom from the capture's own coordinate system.
    _zoomDirection = value > cameraZoom ? 1 : -1;
    final focal = focalPoint ?? Offset(centerCanvasX, centerCanvasY);
    final focalX =
        centerTileLng + (focal.dx - centerCanvasX) / renderedTileWidth;
    final focalY =
        centerTileLat + (focal.dy - centerCanvasY) / renderedTileHeight;
    final captureZoom = zoom;
    final capturedCenterLng = centerTileLng;
    final capturedCenterLat = centerTileLat;
    final capturedScale = _zoomScale;
    final oldZoom = zoom;
    zoom = value.round();
    _cameraZoom = value;
    _zoomScale = math.pow(2, value - zoom).toDouble();
    final ratio = math.pow(2, zoom - oldZoom).toDouble();
    _suppressPredictionInvalidation = true;
    setCenterFromTileCoords(
      focalX * ratio - (focal.dx - centerCanvasX) / renderedTileWidth,
      focalY * ratio - (focal.dy - centerCanvasY) / renderedTileHeight,
    );
    _suppressPredictionInvalidation = false;
    _preparedFocalLng = focalX;
    _preparedFocalLat = focalY;
    _preparedCenterLng = capturedCenterLng;
    _preparedCenterLat = capturedCenterLat;
    _preparedZoomScale = capturedScale;
    _preparedCaptureZoom = captureZoom;
    calculate();
    if (gesturePrefetch) _prefetchAlongGesture(previousCameraZoom, value);
  }

  /// Tracks the zoom gesture's direction and admits the prefetch for it.
  void _prefetchAlongGesture(double from, double to) {
    if (_disposed) return;
    final now = DateTime.now();
    final last = _gestureLastAt;
    _gestureLastAt = now;
    if (last == null || now.difference(last) > _gestureIdleReset) {
      // A new gesture: forget the old direction and budget.
      _gestureDirection = 0;
      _gestureExtremeZoom = from;
      _gestureAdmitted = 0;
    }
    if (_gestureDirection == 0) {
      if ((to - _gestureExtremeZoom).abs() < gesturePrefetchMinZoomDelta) {
        return;
      }
      _gestureDirection = to > _gestureExtremeZoom ? 1 : -1;
      _gestureExtremeZoom = to;
      _gestureAdmitted = 0;
    } else if ((to - _gestureExtremeZoom) * _gestureDirection > 0) {
      _gestureExtremeZoom = to;
    } else if ((_gestureExtremeZoom - to) * _gestureDirection >=
        2 * gesturePrefetchMinZoomDelta) {
      // The user reversed: the old level is no longer the one needed.
      _gestureDirection = -_gestureDirection;
      _gestureExtremeZoom = to;
      _gestureAdmitted = 0;
      _loadQueue.removeWhere((job) {
        if (!job.gesture) return false;
        _queued.remove(job.key);
        _jobsByKey.remove(job.key);
        return true;
      });
    }
    _admitGesturePrefetch();
  }

  /// Enqueues byte-only jobs for the tiles the next level in the gesture's
  /// direction will need. The viewport is predicted with the same
  /// focal-preserving projection as the prepared zoom window; the +1 pad
  /// absorbs the prediction error.
  void _admitGesturePrefetch() {
    if (_gestureAdmitted >= maxGesturePrefetch) return;
    final target = zoom + _gestureDirection;
    if (target < 0 || target > 19) return;
    final growth =
        math.pow(2, (target - (_preparedCaptureZoom ?? zoom)).toDouble());
    final captureScale = _preparedZoomScale ?? 1.0;
    final focalLng = _preparedFocalLng ?? centerTileLng;
    final focalLat = _preparedFocalLat ?? centerTileLat;
    final capCenterLng = _preparedCenterLng ?? centerTileLng;
    final capCenterLat = _preparedCenterLat ?? centerTileLat;
    final predictedLng =
        focalLng * growth - (focalLng - capCenterLng) * captureScale;
    final predictedLat =
        focalLat * growth - (focalLat - capCenterLat) * captureScale;
    final halfW = width / 512 + 1;
    final halfH = height / 512 + 1;
    final world = 1 << target;
    final minY = (predictedLat - halfH).floor().clamp(0, world - 1);
    final maxY = (predictedLat + halfH).floor().clamp(0, world - 1);
    final byteBudget = (maxByteCacheBytes * _preloadByteShare).round();
    final candidates = <_LoadJob>[];
    for (var y = minY; y <= maxY; y++) {
      for (var x = (predictedLng - halfW).floor();
          x <= (predictedLng + halfW).floor();
          x++) {
        final wx = ((x % world) + world) % world;
        final key = _key(target, wx, y);
        final resource = _resourceKey(target, wx, y);
        if (_memoryCache.containsKey(key) ||
            _byteCache.containsKey(resource) ||
            _inFlight.contains(key) ||
            _queued.contains(key)) {
          continue;
        }
        final dx = x + 0.5 - predictedLng;
        final dy = y + 0.5 - predictedLat;
        candidates.add(_LoadJob(
          key: key,
          resourceKey: resource,
          z: target,
          x: wx,
          y: y,
          generation: _generation,
          jobClass: _JobClass.adjacentZoom,
          distance: dx * dx + dy * dy,
          byteOnly: true,
          gesture: true,
        ));
      }
    }
    if (candidates.isEmpty) return;
    candidates.sort((a, b) => a.distance.compareTo(b.distance));
    for (final job in candidates) {
      if (_gestureAdmitted >= maxGesturePrefetch ||
          _byteCacheSize >= byteBudget) {
        break;
      }
      _gestureAdmitted++;
      _enqueueJob(job);
    }
    _pumpLoadQueue();
  }

  // ── Grid computation ────────────────────────────────────────────────

  /// Reconciles the camera with the tile grid. Cheap and synchronous —
  /// call on every pan frame.
  ///
  /// Two tiers keep motion affordable:
  ///
  /// * Camera/paint anchors (`leftColumnTilesCanvasX`,
  ///   `topRowTilesCanvasY`, …) recompute from the live camera on every
  ///   call — a handful of arithmetic operations.
  /// * Slot membership — which source tiles cover the viewport at this
  ///   zoom, viewport size and padding — reconciles only when it actually
  ///   changes. While the same window covers the viewport, sub-tile
  ///   motion keeps the existing descriptors, queued jobs, cache keys,
  ///   [generation] and [revision] untouched, so panning neither
  ///   reallocates the grid nor reprioritises in-flight work.
  ///
  /// Recalculation stays idempotent: an unchanged camera returns after the
  /// anchor refresh without clearing the grid, recreating jobs, sorting, or
  /// pumping the scheduler. Tile completions update the existing grid in
  /// place, and failure/backoff retries are driven by timers, so neither
  /// needs a recalculation to make progress.
  ///
  /// Only an actual membership change bumps [revision]/[generation] and
  /// rebuilds.
  ///
  /// Phase-12 attribution: when the span log is on, one `grid.anchor` or
  /// `grid.membership` span is recorded per call — the anchor-only camera
  /// refresh versus the full membership rebuild — so motion windows can
  /// split grid reconciliation cost by path.
  void calculate() {
    if (_disposed) return;
    // Prepared-window re-admission re-arms on every camera change (pan
    // frames included): pans invalidate the prediction capture, and the
    // debounced tick re-predicts around the live center so a zoom
    // shortly after a pan finds its level prepared (plan-13 Phase E:
    // reevaluate on pan). Zoom changes admit instantly through the
    // queue pump instead.
    _schedulePreparedIdleAdmission();
    if (!VectorSpanLog.enabled) {
      _calculateGrid();
      return;
    }
    final startUs = VectorSpanLog.nowUs();
    final membershipChanged = _calculateGrid();
    VectorSpanLog.record(
        membershipChanged ? 'grid.membership' : 'grid.anchor',
        null,
        startUs,
        VectorSpanLog.nowUs() - startUs);
  }

  /// The [calculate] body. Returns whether grid membership was rebuilt, as
  /// opposed to an anchor-only camera refresh.
  bool _calculateGrid() {
    if (_disposed) return false;
    final centerPointTileX = (centerTileLng % 1) * renderedTileWidth;
    final centerPointTileY = (centerTileLat % 1) * renderedTileHeight;

    final centerCanvasTileX = centerCanvasX - centerPointTileX;
    final centerCanvasTileY = centerCanvasY - centerPointTileY;

    final leftColumnsBeforeCenterCount =
        (centerCanvasTileX / renderedTileWidth).ceil();
    leftColumnTilesCanvasX =
        centerCanvasTileX - leftColumnsBeforeCenterCount * renderedTileWidth;

    final topRowsBeforeCenterCount =
        (centerCanvasTileY / renderedTileHeight).ceil();
    topRowTilesCanvasY =
        centerCanvasTileY - topRowsBeforeCenterCount * renderedTileHeight;

    final centerTileLngIndex = centerTileLng.floor();
    leftColumnTilesLngIndex = centerTileLngIndex - leftColumnsBeforeCenterCount;

    final centerTileLatIndex = centerTileLat.floor();
    topRowTilesLatIndex = centerTileLatIndex - topRowsBeforeCenterCount;

    horizontalTileCount =
        ((width + -leftColumnTilesCanvasX) / renderedTileWidth).ceil();
    verticalTileCount =
        ((height + -topRowTilesCanvasY) / renderedTileHeight).ceil();

    // Capture the strict (un-padded) viewport ranges before expansion so
    // readiness checks and the scheduler can tell visible slots from the
    // padding ring that intentionally may never decode in vector mode.
    _visibleHorizontalCount = horizontalTileCount;
    _visibleVerticalCount = verticalTileCount;

    final visibleHCount = horizontalTileCount;
    final visibleVCount = verticalTileCount;

    // Expand by [tilePadding] on each side.
    final paddedHCount = horizontalTileCount + 2 * tilePadding;
    final paddedVCount = verticalTileCount + 2 * tilePadding;
    final paddedLeftLng = leftColumnTilesLngIndex - tilePadding;
    final paddedTopLat = topRowTilesLatIndex - tilePadding;
    final paddedLeftCanvasX =
        leftColumnTilesCanvasX - tilePadding * renderedTileWidth;
    final paddedTopCanvasY =
        topRowTilesCanvasY - tilePadding * renderedTileHeight;

    horizontalTileCount = paddedHCount;
    verticalTileCount = paddedVCount;
    leftColumnTilesLngIndex = paddedLeftLng;
    topRowTilesLatIndex = paddedTopLat;
    leftColumnTilesCanvasX = paddedLeftCanvasX;
    topRowTilesCanvasY = paddedTopCanvasY;

    // Camera-only update: the same window still covers the viewport, so
    // the anchors refreshed above are all that changed. Keep the existing
    // descriptors, jobs, cache keys, generation and revision.
    final membershipChanged = _calcZoom != zoom ||
        _calcLeftLng != leftColumnTilesLngIndex ||
        _calcTopLat != topRowTilesLatIndex ||
        _calcHCount != horizontalTileCount ||
        _calcVCount != verticalTileCount;
    if (!membershipChanged) return false;
    _calcZoom = zoom;
    _calcLeftLng = leftColumnTilesLngIndex;
    _calcTopLat = topRowTilesLatIndex;
    _calcHCount = horizontalTileCount;
    _calcVCount = verticalTileCount;
    _generation++;
    _trace('generation reset (left $_calcLeftLng to $leftColumnTilesLngIndex)');
    // A new camera generation restarts the speculative budget: the ring
    // moved, and the new payment of attention belongs to it. Revoke stale
    // speculative relevance so in-flight speculation cannot keep holding
    // decode slots after foreground demand returns: queued speculative
    // load and presentation work is dropped outright, and in-flight
    // decodes abort at their next relevance gate (admission re-covers
    // whichever ring tiles the new camera still cares about). A
    // memory-pressure suspension lifts here too — the camera moved, so
    // the pressure landscape changed.
    _speculativeAdmitted = 0;
    _speculativeSuspended = false;
    _revokeSpeculativeWork();
    // A camera change lifts the pressure suspension too: the pressure
    // landscape moved with the camera, and supersede re-admits the new
    // prediction from a clean budget.
    _preparedSuspended = false;
    _supersedePreparedWindow();

    _memoryCache.setActiveKeys(_protectedImageKeys({
      for (var h = 0; h < horizontalTileCount; h++)
        for (var v = 0; v < verticalTileCount; v++)
          _key(zoom, leftColumnTilesLngIndex + h, topRowTilesLatIndex + v),
    }));
    _renderTiles.clear();
    _visibleKeys.clear();

    // Build the render list and collect the work to schedule. Jobs carry
    // the current generation and a priority class so the scheduler can
    // keep visible tiles ahead of padding/preloads.
    final pending = <_LoadJob>[];
    final bytePreload = <_LoadJob>[];

    for (var hIndex = 0; hIndex < horizontalTileCount; hIndex++) {
      final tileLngIndex = leftColumnTilesLngIndex + hIndex;
      final isPaddingH =
          hIndex < tilePadding || hIndex >= tilePadding + visibleHCount;
      for (var vIndex = 0; vIndex < verticalTileCount; vIndex++) {
        final tileLatIndex = topRowTilesLatIndex + vIndex;
        final isPaddingV =
            vIndex < tilePadding || vIndex >= tilePadding + visibleVCount;
        final isPadding = isPaddingH || isPaddingV;
        final key = _key(zoom, tileLngIndex, tileLatIndex);

        if (!isPadding && _isValidWorld(zoom, tileLatIndex)) {
          _visibleKeys.add(key);
        }

        // Synchronous memory-cache hit → no flicker.
        final fullImage = _memoryCache.get(key);
        final cached = fullImage ??
            (adaptiveResolution ? _memoryCache.get(_previewKey(key)) : null);
        if (cached != null) {
          _renderTiles.add(Tile(cached, key, tileLatIndex, tileLngIndex,
              isPreview: adaptiveResolution && fullImage == null));
          // Promotion path for pre-rendered (speculative) images: the
          // view arranges the label preparation the speculative decode
          // deliberately skipped. Only strict-viewport tiles need it —
          // padding tiles have no labels painted. The payload reaches
          // the runtime from the byte cache first, then from the
          // persistent disk cache: if both parsed data and memory bytes
          // were evicted, the retained image is otherwise labelless
          // despite valid disk bytes.
          if (!isPadding && onTileServedFromCache != null) {
            final resourceKey = _resourceKey(zoom, tileLngIndex, tileLatIndex);
            var payload = _byteCache[resourceKey];
            payload ??= cachedTileBytes(resourceKey);
            onTileServedFromCache!(zoom, tileLngIndex, tileLatIndex, payload);
          }
          continue;
        }

        _renderTiles.add(Tile(null, key, tileLatIndex, tileLngIndex));
        // Squared distance from center (no sqrt needed for ordering).
        final dx = tileLngIndex - centerTileLng;
        final dy = tileLatIndex - centerTileLat;
        final dist = dx * dx + dy * dy;

        final job = _LoadJob(
          key: key,
          resourceKey: _resourceKey(zoom, tileLngIndex, tileLatIndex),
          z: zoom,
          x: tileLngIndex,
          y: tileLatIndex,
          generation: _generation,
          jobClass: isPadding ? _JobClass.padding : _JobClass.visible,
          distance: dist,
          byteOnly: isPadding && byteOnlyPadding,
        );

        if (job.byteOnly) {
          // Off-screen padding ring in vector mode: fetch bytes only,
          // do not decode. Decoded later when the tile scrolls into view.
          bytePreload.add(job);
        } else {
          pending.add(job);
        }
      }
    }

    final currentKeys = _renderTiles.map((tile) => tile.index).toSet();
    _loadFailures.removeWhere((key, _) => !currentKeys.contains(key));

    // Drop queued jobs that are no longer on screen (stale after a pan or
    // zoom), then enqueue the current work and drain in priority order.
    _pruneStaleQueue();
    _prunePresentQueue();
    for (final job in pending) {
      _enqueueJob(job);
    }
    for (final job in bytePreload) {
      _enqueueJob(job);
    }

    _gridRevision++;

    _pumpLoadQueue();

    // Debounce adjacent zoom pre-loading — only after user stops panning.
    if (preloadAdjacentZoom) {
      _scheduleAdjacentZoomPreloadDebounced();
    }
    return true;
  }

  // ── Async tile loading (generation-aware priority scheduler) ────────

  /// Orders queued jobs: newest generation first, then visible > padding
  /// > adjacent zoom, then nearest to the viewport center.
  static int _compareJobs(_LoadJob a, _LoadJob b) {
    if (a.generation != b.generation) {
      return b.generation.compareTo(a.generation);
    }
    final cls = a.jobClass.index.compareTo(b.jobClass.index);
    if (cls != 0) return cls;
    if (a.gesture != b.gesture) return a.gesture ? -1 : 1;
    return a.distance.compareTo(b.distance);
  }

  /// Adds [job] to the priority queue unless it is already in flight,
  /// invalid, or backed off after a failure.
  ///
  /// If the same key is already queued, the job is upgraded in place when
  /// the new one has higher priority (newer generation, more visible class,
  /// or closer to center). That promotes a padding tile that became visible
  /// instead of leaving it with its stale generation and priority.
  void _enqueueJob(_LoadJob job) {
    if (_disposed) return;
    if (job.jobClass == _JobClass.refinement && _motionActive) return;
    if (!_isValidWorld(job.z, job.y)) return;
    // Record the newest descriptor even when the job is already in flight so
    // a pending retry timer can pick up the promoted priority.
    _registerLatestJob(job);
    if (_loadFailures[job.key]?.isRetryable == false) return;
    if (_inFlight.contains(job.key)) return;
    // Byte-only work is already done once its bytes are cached; re-enqueueing
    // it would trigger a redundant network request after a pan.
    if (job.byteOnly &&
        (_byteCache.containsKey(job.resourceKey) ||
            _memoryCache.containsKey(job.key))) {
      _removeQueued(job.key);
      return;
    }
    final failedUntil = _failedUntil[job.key];
    if (failedUntil != null) {
      if (DateTime.now().isBefore(failedUntil)) {
        if (job.jobClass == _JobClass.speculative &&
            !_visibleKeys.contains(job.key)) {
          // Speculative work never waits out a failure backoff while its
          // tile is still offscreen: drop it and release its relevance
          // key instead of pinning the tile.
          _speculativeKeys.remove(job.key);
          return;
        }
        // Retry after the backoff even if an unchanged grid never calls
        // [calculate] again.
        _scheduleRetry(job, failedUntil.difference(DateTime.now()));
        return;
      }
      _failedUntil.remove(job.key);
    }

    final existingIndex = _queueIndex(job.key);
    if (existingIndex != -1) {
      final existing = _loadQueue[existingIndex];
      if (_compareJobs(job, existing) < 0) {
        _loadQueue[existingIndex] = job;
      }
      return;
    }
    _queued.add(job.key);
    _loadQueue.add(job);
  }

  /// Keeps [_jobsByKey] pointing at the highest-priority descriptor seen for
  /// a key. Retries read this map so they never replay stale metadata.
  void _registerLatestJob(_LoadJob job) {
    final existing = _jobsByKey[job.key];
    if (existing == null || _compareJobs(job, existing) < 0) {
      _jobsByKey[job.key] = job;
    }
  }

  /// Removes [key] from the pending queue, if present.
  void _removeQueued(String key) {
    if (!_queued.remove(key)) return;
    _loadQueue.removeWhere((job) => job.key == key);
  }

  int _queueIndex(String key) => _loadQueue.indexWhere((job) => job.key == key);

  /// Removes queued jobs that no longer belong to the current camera
  /// generation.
  ///
  /// Non-background jobs are dropped when their tile leaves the render set.
  /// Adjacent-zoom preloads normally target off-screen tiles, but a new
  /// generation drops them: a camera move must not keep launching more
  /// background jobs from the previous generation.
  void _pruneStaleQueue() {
    if (_loadQueue.isEmpty) return;
    _loadQueue.removeWhere((job) {
      if (job.jobClass == _JobClass.adjacentZoom) {
        if (job.generation != _generation) {
          _queued.remove(job.key);
          _jobsByKey.remove(job.key);
          return true;
        }
        return false;
      }
      final relevant = _renderIndex(job.key) != -1 ||
          _speculativeOffGridLive(job) ||
          _preparedOffGridLive(job);
      if (!relevant) {
        _queued.remove(job.key);
        _jobsByKey.remove(job.key);
        if (job.jobClass == _JobClass.speculative) {
          _speculativeKeys.remove(job.key);
        }
      }
      return !relevant;
    });
  }

  /// Whether a foreground job is required to complete the current viewport: a
  /// visible slot, or a padding slot that decodes (raster mode). Background
  /// jobs (vector byte-only padding, adjacent-zoom preloads and speculative
  /// preparation) are preloads that may wait.
  static bool _isForeground(_LoadJob job) =>
      job.jobClass == _JobClass.visible ||
      job.jobClass == _JobClass.refinement ||
      (job.jobClass == _JobClass.padding && !job.byteOnly);

  /// Whether an off-grid speculative job may still run its resource or
  /// presentation stage. Deep-ring (ring ≥ 2) tiles have no render-set
  /// slot; their work stays live only while the camera generation that
  /// admitted them has not revoked the key. Revocation therefore also
  /// drains deep work at these gates instead of just relevance checks.
  bool _speculativeOffGridLive(_LoadJob job) =>
      job.jobClass == _JobClass.speculative &&
      _speculativeKeys.contains(job.key);

  /// Same for prepared-window jobs (plan 13 Phase E): deliberately
  /// off-grid, live while their admitted key has not been superseded by
  /// a camera generation change.
  bool _preparedOffGridLive(_LoadJob job) =>
      job.jobClass == _JobClass.preparedZoom &&
      _preparedKeys.contains(job.key);

  /// Cancels every admitted speculative job at a camera change. Queued
  /// load and presentation entries are dropped (in-flight key released),
  /// so only decodes already inside the runtime remain and they abort at
  /// their next relevance gate because their keys were just cleared.
  void _revokeSpeculativeWork() {
    if (_speculativeKeys.isEmpty) {
      _trace('revoke: nothing admitted');
      return;
    }
    var queued = 0;
    var presentingQueued = 0;
    _loadQueue.removeWhere((job) {
      if (job.jobClass != _JobClass.speculative) return false;
      queued++;
      _queued.remove(job.key);
      _jobsByKey.remove(job.key);
      return true;
    });
    _presentQueue.removeWhere((entry) {
      final job = entry.job;
      if (job.jobClass != _JobClass.speculative) return false;
      presentingQueued++;
      _inFlight.remove(job.key);
      return true;
    });
    _trace('revoke: dropped queued=$queued presenting=$presentingQueued '
        'inflight=${_speculativeKeys.length}');
    _speculativeKeys.clear();
  }

  /// Drops every prepared-window key at a camera generation change and
  /// cancels its queued-but-unfinished work. In-flight jobs finish
  /// normally: their imagery is valid at its zoom either way and simply
  /// lands in the rendered cache for a possible reversal. Images already
  /// prepared stay in the cache (bounded by its own budget) — that is
  /// requirement 4's retention side. Promotion is counted here, at the
  /// only moment a prepared zoom level can become visible: an integer
  /// grid switch.
  void _supersedePreparedWindow() {
    if (_preparedKeys.isEmpty) return;
    // Visibility is judged against the NEW grid: supersede runs inside
    // the membership-change branch of [calculate], before the view's
    // visible-key set is refreshed. The strict viewport of the rebuilt
    // grid is derivable from the already-updated camera fields.
    final strictH = horizontalTileCount - 2 * tilePadding;
    final strictV = verticalTileCount - 2 * tilePadding;
    final newVisible = <String>{
      for (var h = 0; h < strictH; h++)
        for (var v = 0; v < strictV; v++)
          _key(zoom, leftColumnTilesLngIndex + tilePadding + h,
              topRowTilesLatIndex + tilePadding + v),
    };
    var promoted = 0;
    var cancelled = 0;
    var presentingQueued = 0;
    for (final key in _preparedKeys) {
      if (_hasRenderedImage(key)) {
        if (newVisible.contains(key)) promoted++;
        // Imaged but never visible: retained in the cache for reversals.
      } else {
        cancelled++;
      }
    }
    _loadQueue.removeWhere((job) {
      if (job.jobClass != _JobClass.preparedZoom) return false;
      if (_hasRenderedImage(job.key)) return false;
      cancelled++;
      _queued.remove(job.key);
      _jobsByKey.remove(job.key);
      return true;
    });
    _presentQueue.removeWhere((entry) {
      final job = entry.job;
      if (job.jobClass != _JobClass.preparedZoom) return false;
      presentingQueued++;
      _inFlight.remove(job.key);
      return true;
    });
    _preparedStats['promoted'] = _preparedStats['promoted']! + promoted;
    _preparedStats['cancelled'] = _preparedStats['cancelled']! + cancelled;
    _preparedKeys.clear();
    _preparedAdmitted = 0;
    _preparedGeneration = _generation;
    _trace('prepared: supersede promoted=$promoted cancelled=$cancelled '
        'presentingQueued=$presentingQueued');
  }

  /// Whether the prepared window may admit right now: enabled, quiet
  /// foreground (no queued or active foreground downloads or
  /// presentations), and per-generation budget remaining. Mirrors the
  /// speculative admission gates.
  bool get _preparedWindowMayAdmit {
    if (!preparedZoomWindow || _disposed) return false;
    if (preparedWindowDepth < 1) return false;
    if (_preparedSuspended) {
      return false; // memory pressure: stay suspended until the camera moves
    }
    if (_preparedGeneration != _generation) {
      // A generation the supersede hook missed (membership unchanged —
      // e.g. a sub-tile pan): keep counting against the old budget only
      // until the next integer switch; the caps below still bound work.
      _preparedGeneration = _generation;
      _preparedAdmitted = 0;
    }
    if (_preparedAdmitted >= maxPreparedPerGeneration) return false;
    if (_loadQueue.any(_isForeground) || _activeForegroundLoads > 0) {
      return false;
    }
    if (_presentQueue.any((entry) => _isForeground(entry.job)) ||
        _activePresentEntries.any((entry) => _isForeground(entry.job))) {
      return false;
    }
    return true;
  }

  /// Admits prepared zoom window jobs (plan 13 Phase E): the predicted
  /// viewport at zoom ±1 (then ±2, shells in order) prepared as full
  /// drawable images on the background lane. A later zoom reveals them
  /// through the synchronous rendered-cache-hit path.
  ///
  /// Target bounds come from the screen dimensions and the
  /// focal-preserving camera projection — the screen shows `width / 256`
  /// tiles of the target level, and the projected camera center is
  /// `C' = F·2^dz − (F − C)·zoomScale` (the geographic point under the
  /// fingers keeps its screen offset). Longitude wraps across the
  /// antimeridian and deduplicates by canonical key; latitude clips at
  /// the poles. Candidates rank by shell, direction sign, then distance
  /// from the predicted center — the budget buys central tiles first.
  ///
  /// Runs on every queue pump, mirroring speculative admission: job
  /// completions and grid rebuilds are exactly the moments the foreground
  /// may have settled. Caps: outstanding prepared jobs
  /// ([maxConcurrentPrepared]), admitted per camera generation
  /// ([maxPreparedPerGeneration]), and the shared byte-cache share gate.
  void _admitPreparedZoomWork() {
    if (!_preparedWindowMayAdmit) return;
    final depth = preparedWindowDepth.clamp(1, 2);

    // Screen extent in target-level tiles: a tile of an integer zoom is
    // 256 logical px, so the screen always shows width/256 by height/256
    // tiles; +1 is the bounded surface pad (mirrors the retained scale).
    final halfW = width / 512 + 1;
    final halfH = height / 512 + 1;

    // Projection inputs, all in the capture zoom's tile units. The
    // focal-preserving projection keeps the screen offset pixel-fixed:
    // the offset in target-level tile units stays (F − C)·capturedScale
    // (a tile of any integer zoom is 256 px), while the focal point's
    // coordinates grow by 2^(target − captureZoom):
    // C' = F·growth − (F − C)·capturedScale. Without a capture (first
    // pass, or invalidated by a pan) focal == center and captureScale is
    // 1, reducing to the live center scaled by 2^(target − zoom).
    final captureZoom = _preparedCaptureZoom;
    final captureScale = _preparedZoomScale ?? 1.0;
    final focalLng = _preparedFocalLng ?? centerTileLng;
    final focalLat = _preparedFocalLat ?? centerTileLat;
    final capCenterLng = _preparedCenterLng ?? centerTileLng;
    final capCenterLat = _preparedCenterLat ?? centerTileLat;

    double predictedLngFor(int zTarget) {
      final growth =
          math.pow(2, (zTarget - (captureZoom ?? zoom)).toDouble());
      return focalLng * growth - (focalLng - capCenterLng) * captureScale;
    }

    double predictedLatFor(int zTarget) {
      final growth =
          math.pow(2, (zTarget - (captureZoom ?? zoom)).toDouble());
      return focalLat * growth - (focalLat - capCenterLat) * captureScale;
    }

    final preferredSign = _zoomDirection < 0 ? -1 : 1;
    final candidates = <({_LoadJob job, int level, int signRank})>[];
    final seen = <String>{};
    var shallowerCandidates = false;
    for (var level = 1; level <= depth; level++) {
      for (final dz in [preferredSign * level, -preferredSign * level]) {
        final z = zoom + dz;
        if (z < 0 || z > 19) continue;
        final predictedLng = predictedLngFor(z);
        final predictedLat = predictedLatFor(z);
        final world = 1 << z;
        final minX = (predictedLng - halfW).floor();
        final maxX = (predictedLng + halfW).floor();
        final minY = (predictedLat - halfH).floor().clamp(0, world - 1);
        final maxY = (predictedLat + halfH).floor().clamp(0, world - 1);
        for (var y = minY; y <= maxY; y++) {
          for (var x = minX; x <= maxX; x++) {
            // Longitude wraps (antimeridian-crossing viewports keep their
            // far-side coverage); latitude clipped above.
            final wx = ((x % world) + world) % world;
            final key = _key(z, wx, y);
            if (!seen.add(key)) continue;
            if (_memoryCache.containsKey(key) ||
                _inFlight.contains(key) ||
                _queued.contains(key) ||
                _preparedKeys.contains(key)) {
              continue;
            }
            // Distance from the unwrapped x: the raw position is the
            // rect-relative one, so wrapped tiles rank by their true
            // proximity instead of appearing a world away.
            final dx = x + 0.5 - predictedLng;
            final dy = y + 0.5 - predictedLat;
            candidates.add((
              job: _LoadJob(
                key: key,
                resourceKey: _resourceKey(z, wx, y),
                z: z,
                x: wx,
                y: y,
                generation: _generation,
                jobClass: _JobClass.preparedZoom,
                distance: dx * dx + dy * dy,
                byteOnly: false,
              ),
              level: level,
              signRank: (dz > 0) == (preferredSign > 0) ? 0 : 1,
            ));
          }
        }
      }
      // Shell discipline: the next level out only admits once this level
      // has no unresolved candidates (they clear as their images land or
      // their keys are dropped, so later pumps expand the shell).
      if (candidates.isNotEmpty && level < depth) {
        shallowerCandidates = true;
      }
      if (shallowerCandidates) break;
    }
    if (candidates.isEmpty) return;

    // Rank before spending the budget: shell, direction sign, then
    // distance — row-scan order would exhaust the budget on a far edge.
    candidates.sort((a, b) {
      if (a.level != b.level) return a.level.compareTo(b.level);
      if (a.signRank != b.signRank) return a.signRank.compareTo(b.signRank);
      return a.job.distance.compareTo(b.job.distance);
    });

    var outstanding = 0;
    for (final job in _loadQueue) {
      if (job.jobClass == _JobClass.preparedZoom) outstanding++;
    }
    outstanding += _preparedKeys
        .where((key) => _inFlight.contains(key) || _queued.contains(key))
        .length;
    final byteBudget = (maxByteCacheBytes * _preloadByteShare).round();
    for (final c in candidates) {
      final job = c.job;
      if (outstanding >= maxConcurrentPrepared) break;
      if (_preparedAdmitted >= maxPreparedPerGeneration) break;
      if (_byteCacheSize >= byteBudget) break;
      if (_failedUntil.containsKey(job.key)) {
        continue; // under failure backoff: not this pass
      }
      _preparedKeys.add(job.key);
      _preparedAdmitted++;
      _preparedStats['admitted'] = _preparedStats['admitted']! + 1;
      _trace('prepared: admit ${job.key} outstanding=$outstanding');
      _enqueueJob(job);
      outstanding++;
    }
  }

  /// Admits idle-time speculative preparation jobs (plan 06): the nearest
  /// ring of vector padding tiles whose bytes are already cached get a
  /// full decode so their rendered image waits in the rendered cache and a
  /// later reveal promotes via a synchronous cache hit.
  ///
  /// Requires a quiet foreground — no queued or active foreground
  /// downloads and no queued or active foreground presentations — plus a
  /// per-camera-generation budget ([maxSpeculativePrepares]). Candidates
  /// skip tiles whose bytes are not cached yet (they may still be fetching
  /// as byte-only preloads), tiles with a finished image, and work already
  /// queued, in flight, speculatively admitted or under failure backoff.
  void _admitSpeculativeWork() {
    if (!speculativePrepare || !byteOnlyPadding || _disposed) {
      return;
    }
    if (_speculativeSuspended) {
      return;
    }
    if (_speculativeAdmitted >= maxSpeculativePrepares) {
      return;
    }
    if (_loadQueue.any(_isForeground) || _activeForegroundLoads > 0) {
      return;
    }
    if (_presentQueue.any((entry) => _isForeground(entry.job)) ||
        _activePresentEntries.any((entry) => _isForeground(entry.job))) {
      return;
    }

    final candidates = <_LoadJob>[];
    final ringByKey = <String, int>{};
    // A shallow-ring tile still waiting for its byte-only preload: while
    // any exists, deeper rings are deferred (admission expands shell by
    // shell even across pumps — see the byte check in the scan).
    var ring1Pending = false;
    // Ring distance is measured from the strict-viewport rect (Chebyshev
    // ring distance 1 — sides and corners included). Depth 1 keeps the
    // shipped behavior exactly: only tiles of the nearest outline, and
    // only ones whose bytes are already cached. Depth ≥ 2 extends the
    // scan beyond the padded grid; those tiles' bytes are fetched by the
    // admitted job itself on the background lane (never on the visible
    // path), still bounded by the per-generation budget.
    final depth = speculativeRingDepth < 1 ? 1 : speculativeRingDepth;
    final zoomWorld = 1 << zoom;
    final visibleLeftLng = leftColumnTilesLngIndex + tilePadding;
    final visibleTopLat = topRowTilesLatIndex + tilePadding;
    final visibleRightLng = visibleLeftLng + _visibleHorizontalCount - 1;
    final visibleBottomLat = visibleTopLat + _visibleVerticalCount - 1;
    final scanMinX = visibleLeftLng - depth;
    final scanMaxX = visibleRightLng + depth;
    final scanMinY = visibleTopLat - depth;
    final scanMaxY = visibleBottomLat + depth;
    for (var x = scanMinX; x <= scanMaxX; x++) {
      // Deep-ring scans reach past the world edge; a wrapped duplicate
      // would admit the same content twice. The grid-based ring-1 slots
      // are clipped by the grid itself.
      if (x < 0 || x >= zoomWorld) continue;
      final xRing = x < visibleLeftLng
          ? visibleLeftLng - x
          : (x > visibleRightLng ? x - visibleRightLng : 0);
      for (var y = scanMinY; y <= scanMaxY; y++) {
        final yRing = y < visibleTopLat
            ? visibleTopLat - y
            : (y > visibleBottomLat ? y - visibleBottomLat : 0);
        final ring = xRing > yRing ? xRing : yRing;
        if (ring == 0 || ring > depth) continue;
        if (!_isValidWorld(zoom, y)) continue;
        final key = _key(zoom, x, y);
        if (_visibleKeys.contains(key)) continue;
        if (_memoryCache.containsKey(key)) continue;
        if (_loadFailures[key]?.isRetryable == false) continue;
        if (_failedUntil[key] != null) {
          // Backoff: a scheduled retry may still resolve this shallow
          // tile this generation, so deeper rings keep waiting behind it.
          if (ring < 2) ring1Pending = true;
          continue;
        }
        final resource = _resourceKey(zoom, x, y);
        // Ring-1 tiles are bytes-only preloads of the padded grid: their
        // bytes arrive with the grid rebuild, so admission only ever
        // decodes them. Deep tiles have no preload job — the admitted job
        // fetches the bytes itself.
        if (_byteCache[resource] == null && ring < 2) {
          ring1Pending = true;
          continue;
        }
        if (_speculativeKeys.contains(key)) continue;
        if (_inFlight.contains(key) || _queued.contains(key)) {
          // Unsettled shallow work of any stage (a byte-only preload
          // finishing, a presentation landing) keeps the deeper rings
          // deferred — the microtask gap between its bytes arriving and
          // its job's in-flight release must not hand the budget to a
          // deep tile. Admitted speculative keys are filtered above;
          // settled tiles were filtered by the image check.
          if (ring < 2) ring1Pending = true;
          continue;
        }
        final dx = x - centerTileLng;
        final dy = y - centerTileLat;
        ringByKey[key] = ring;
        candidates.add(_LoadJob(
          key: key,
          resourceKey: resource,
          z: zoom,
          x: x,
          y: y,
          generation: _generation,
          jobClass: _JobClass.speculative,
          distance: dx * dx + dy * dy,
          byteOnly: false,
        ));
      }
    }
    if (candidates.isEmpty) {
      _trace('admit: no candidates (bytes pending?)');
      return;
    }
    if (ring1Pending) {
      _trace('admit: shallow ring pending, deep deferred');
      candidates.removeWhere((job) => (ringByKey[job.key] ?? 1) > 1);
      if (candidates.isEmpty) return;
    }
    // Admission expands shell by shell: every ring-1 tile outranks any
    // deeper tile even when the deeper edge is metrically closer than a
    // ring-1 corner. Ties break by key so the order never depends on
    // List.sort's instability.
    candidates.sort((a, b) {
      final r = (ringByKey[a.key] ?? 0).compareTo(ringByKey[b.key] ?? 0);
      if (r != 0) return r;
      final d = a.distance.compareTo(b.distance);
      if (d != 0) return d;
      return a.key.compareTo(b.key);
    });
    final admittedNames = <String>[];
    for (final job in candidates) {
      if (_speculativeAdmitted >= maxSpeculativePrepares) break;
      _speculativeAdmitted++;
      _speculativeKeys.add(job.key);
      admittedNames.add(job.key);
      _enqueueJob(job);
    }
    _trace('admit: ${admittedNames.length}/$maxSpeculativePrepares '
        '${admittedNames.take(3)}');
  }

  /// Starts queued jobs, most important first.
  ///
  /// Foreground jobs are bounded by [maxConcurrentVisibleLoads]; the rest
  /// stay queued so a newer generation can take the next freed slot instead
  /// of sitting behind dozens of older requests. Background preloads only
  /// run when no foreground download/presentation is queued or active, and are bounded by
  /// [backgroundLoadLimit].
  void _pumpLoadQueue() {
    if (_disposed) return;
    _queuePreviewUpgrades();
    // Speculative admission runs on every pump: job completions and grid
    // rebuilds are exactly the moments the foreground may have settled.
    _admitSpeculativeWork();
    _admitPreparedZoomWork();
    if (_loadQueue.isEmpty) {
      if (cancelStaleLoads) _cancelStaleForWire();
      return;
    }
    _loadQueue.sort(_compareJobs);

    final foregroundPending = _loadQueue.any(_isForeground);
    final presentationPending =
        _presentQueue.any((entry) => _isForeground(entry.job)) ||
            _activePresentEntries.any((entry) => _isForeground(entry.job));
    final backgroundBlocked =
        foregroundPending || _activeForegroundLoads > 0 || presentationPending;
    var foregroundSlots = visibleLoadLimit - _activeForegroundLoads;

    // Visible tiles are waiting for a slot: hand the slots (and the link) of
    // requests the camera has left back to them.
    if (cancelStaleLoads && foregroundPending && foregroundSlots <= 0) {
      _cancelStaleLoads(_loadQueue.where(_isForeground).length);
    }

    final keep = <_LoadJob>[];
    for (final job in _loadQueue) {
      if (_isForeground(job)) {
        if (foregroundSlots > 0) {
          foregroundSlots--;
          _queued.remove(job.key);
          _activeForegroundLoads++;
          unawaited(_runJob(job, foreground: true));
        } else {
          keep.add(job);
        }
      } else if ((backgroundBlocked && !job.gesture) ||
          _activeBackgroundLoads >= backgroundLoadLimit) {
        keep.add(job);
      } else {
        _queued.remove(job.key);
        _activeBackgroundLoads++;
        unawaited(_runJob(job, foreground: false));
      }
    }
    _loadQueue
      ..clear()
      ..addAll(keep);
    // After the lanes are filled: what the link carries now includes the
    // requests this pass just started.
    if (cancelStaleLoads) _cancelStaleForWire();
  }

  Future<void> _runJob(_LoadJob job, {required bool foreground}) async {
    var presenting = false;
    final permit = _LanePermit(job, foreground, _fetchClock.elapsedMicroseconds);
    _permits.add(permit);
    try {
      if (_disposed) return;
      _inFlight.add(job.key);
      // Resource stage only: acquire bytes (disk/network) or cache a
      // bytes-only preload. The decode runs later on the presentation lane,
      // so this permit frees as soon as the bytes exist.
      presenting = await _acquireBytes(job);
    } finally {
      // Keep the key in flight while a presentation is outstanding so a
      // duplicate resource job is not started for the same slot.
      if (!presenting) _inFlight.remove(job.key);
      _permits.remove(permit);
      if (foreground) {
        if (_activeForegroundLoads > 0) _activeForegroundLoads--;
      } else {
        if (_activeBackgroundLoads > 0) _activeBackgroundLoads--;
      }
      if (!_disposed) _pumpLoadQueue();
    }
  }

  /// Whether [error] is the scheduler aborting a request it no longer wants.
  /// Such a job is dropped quietly: no failure record, no backoff retry, no
  /// error callback. The tile is requested again by the next admission pass if
  /// the camera comes back to it.
  bool _isSchedulerCancel(Object error) =>
      error is TileLoadException &&
      error.kind == TileFailureKind.cancelled &&
      !_disposed;

  /// Whether the camera no longer wants what [job] is loading: its tile left
  /// the render set and no speculative or prepared relevance holds it.
  /// Adjacent-zoom loads are off-grid by design and never stale this way.
  bool _isStaleInFlight(_LoadJob job) =>
      job.jobClass != _JobClass.adjacentZoom &&
      !_speculativeOffGridLive(job) &&
      !_preparedOffGridLive(job) &&
      _renderIndex(job.key) == -1;

  /// Returns the link to the viewport: while visible tiles load, requests
  /// nobody wants any more are aborted once the link carries more of them
  /// than its bandwidth-delay width. Below that width an idle request costs
  /// the visible ones nothing, so it is left to finish (the camera may come
  /// back to it); above it every extra request takes its share of the wire.
  /// Needs a measured width, so it never acts on fixed lanes or before the
  /// first fetches have finished.
  void _cancelStaleForWire() {
    final budget = laneBudget;
    if (budget == null || !budget.hasEstimate) return;
    if (_activeForegroundLoads == 0 && !_loadQueue.any(_isForeground)) return;
    final excess = _liveFetchCount() - budget.totalWidth;
    if (excess > 0) _cancelStaleLoads(excess);
  }

  /// Network requests in flight that the scheduler has not already aborted.
  int _liveFetchCount() {
    final aborted = <String>{};
    for (final permit in _permits) {
      if (permit.cancelled) aborted.add(permit.job.resourceKey);
    }
    return _resourceHandles.length - aborted.length;
  }

  /// Aborts up to [wanted] network requests nobody wants any more, youngest
  /// first (least downloaded, so least wasted). A request is only aborted when
  /// every job waiting on its resource has been unwanted for [cancelStaleGrace]
  /// (siblings and promoted preloads share one download, and a tile the camera
  /// returns to inside the grace period keeps its progress).
  void _cancelStaleLoads(int wanted) {
    if (wanted <= 0 || _permits.isEmpty) return;
    final now = _fetchClock.elapsedMicroseconds;
    final graceUs = cancelStaleGrace.inMicroseconds;
    int? nextDueUs;
    final live = <String>{};
    final stale = <_LanePermit>[];
    for (final permit in _permits) {
      final resource = permit.job.resourceKey;
      if (permit.cancelled || !_resourceHandles.containsKey(resource)) continue;
      if (!_isStaleInFlight(permit.job)) {
        permit.staleSinceUs = null;
        live.add(resource);
        continue;
      }
      final dueUs = (permit.staleSinceUs ??= now) + graceUs;
      if (now >= dueUs) {
        stale.add(permit);
      } else {
        // Unwanted, but not for long enough: keeps its resource alive.
        live.add(resource);
        if (nextDueUs == null || dueUs < nextDueUs) nextDueUs = dueUs;
      }
    }
    if (nextDueUs != null && _staleTimer == null) {
      _staleTimer = Timer(Duration(microseconds: nextDueUs - now), () {
        _staleTimer = null;
        if (!_disposed) _pumpLoadQueue();
      });
    }
    stale.sort((a, b) => b.startedUs.compareTo(a.startedUs));
    final aborted = <String>{};
    for (final permit in stale) {
      if (aborted.length >= wanted) break;
      final resource = permit.job.resourceKey;
      if (live.contains(resource)) continue;
      if (aborted.add(resource)) _resourceHandles[resource]?.cancel();
    }
    if (aborted.isEmpty) return;
    for (final permit in stale) {
      if (aborted.contains(permit.job.resourceKey)) permit.cancelled = true;
    }
    _trace('cancel-stale: ${aborted.length} of ${stale.length} stale');
  }

  /// Records a failure and schedules a retry after [failureBackoff] so a
  /// retry no longer depends on a grid-rebuilding `calculate()`.
  void _markFailed(_LoadJob job, [Object? error]) {
    if (_disposed) return;
    final failure = error == null
        ? _loadFailures[job.key] ??
            const TileLoadException(
                TileFailureKind.decode, 'Unable to render map tile')
        : TileLoadException.from(error);
    _loadFailures[job.key] = failure;
    if (_visibleKeys.contains(job.key) && !_hasRenderedImage(job.key)) {
      onTileError?.call(
          MapTileFailure(zoom: job.z, x: job.x, y: job.y, error: failure));
      _scheduleTileNotification();
    }
    if (!failure.isRetryable) return;
    final until = DateTime.now().add(failureBackoff);
    _failedUntil[job.key] = until;
    _scheduleRetry(job, failureBackoff);
  }

  void _scheduleRetry(_LoadJob job, Duration delay) {
    if (_disposed || _retryTimers.containsKey(job.key)) return;
    final wait = delay.isNegative ? Duration.zero : delay;
    _retryTimers[job.key] = Timer(wait, () {
      _retryTimers.remove(job.key);
      if (_disposed) return;
      _failedUntil.remove(job.key);
      _loadFailures.remove(job.key);
      if (_visibleKeys.contains(job.key)) _scheduleTileNotification();
      // Retry with the newest descriptor for this key, not the one captured
      // when the failure was scheduled — a padding preload may have been
      // promoted to a visible foreground decode in the meantime.
      final latest = _jobsByKey[job.key] ?? job;
      if (!_shouldRetry(latest)) return;
      _enqueueJob(latest);
      _pumpLoadQueue();
    });
  }

  /// Whether a failed [job] is still worth retrying.
  bool _shouldRetry(_LoadJob job) {
    if (_inFlight.contains(job.key) || _queued.contains(job.key)) return false;
    if (_memoryCache.containsKey(job.key)) return false;
    if (job.byteOnly && _byteCache.containsKey(job.resourceKey)) return false;
    // Speculative failures are not retried while their tile is still
    // offscreen: the work was opportunistic, and idle-time admission
    // re-covers the tile naturally if its bytes survive and it is still a
    // nearest-ring candidate. A speculative failure on a tile that became
    // visible meanwhile retries under the foreground rules.
    if (job.jobClass == _JobClass.speculative &&
        !_visibleKeys.contains(job.key)) {
      return false;
    }
    if (job.jobClass != _JobClass.adjacentZoom && _renderIndex(job.key) == -1) {
      return false;
    }
    return true;
  }

  /// Resource stage: resolves compressed bytes for [job] into the byte
  /// cache without decoding, then hands off to the presentation lane.
  ///
  /// Returns `true` when a presentation was scheduled (the caller keeps the
  /// key in flight), `false` when the resource is complete, failed, or no
  /// longer needed.
  Future<bool> _acquireBytes(_LoadJob job) async {
    if (_disposed) return false;
    // The tile may have scrolled off screen between queueing and starting.
    // Adjacent-zoom preloads target tiles outside the render set on
    // purpose, so they bypass this check; speculative and prepared-window
    // jobs are deliberately off-grid too — their relevance keys keep them
    // alive while admitted.
    if (job.jobClass != _JobClass.adjacentZoom &&
        !_speculativeOffGridLive(job) &&
        !_preparedOffGridLive(job) &&
        _renderIndex(job.key) == -1) {
      return false;
    }

    if (job.byteOnly) {
      return _acquireBytesOnly(job);
    }

    // Source bytes live under the shared resource key; the rendered image is
    // still published per logical slot by `_complete`.
    final resource = job.resourceKey;

    // 1. Join an existing payload-versioned recovery. Even after the shared
    //    fetch settles, stale siblings holding the rejected bytes continue to
    //    see this state and can neither refetch nor invalidate the replacement.
    final corrupt = _corruptResources[resource];
    if (corrupt != null) {
      try {
        final recovered = corrupt.replacementBytes ??
            await _recoverCorruptResource(job, corrupt);
        if (_disposed) return false;
        return _schedulePresentation(
          job,
          bytes: recovered,
          origin: _ByteOrigin.network,
          diskKey: _legacyDiskKeys[resource],
        );
      } catch (error) {
        _markFailed(job, error);
        return false;
      }
    }

    // 2. Byte cache hit — hand straight to the presentation lane, preserving
    //    any legacy provenance discovered by an earlier aborted attempt.
    final cachedBytes = _byteCache[resource];
    if (cachedBytes != null) {
      return _schedulePresentation(
        job,
        bytes: cachedBytes,
        origin: _ByteOrigin.cached,
        diskKey: _legacyDiskKeys[resource],
      );
    }

    // 3. Disk cache — canonical resource key first, then the legacy logical
    //    slot key written by older versions. A legacy record is rewritten
    //    under the canonical key after a successful decode.
    var diskKey = resource;
    Uint8List? bytes;
    try {
      bytes = cachedTileBytes(diskKey);
      if (bytes == null) {
        final legacy = _key(job.z, job.x, job.y);
        if (legacy != resource) {
          diskKey = legacy;
          bytes = cachedTileBytes(diskKey);
        }
      }
    } catch (_) {
      bytes = null;
    }
    if (_disposed) return false;
    if (bytes != null) {
      if (bytes.isEmpty) {
        await _deleteStored(diskKey);
      } else {
        _ensureBytesCached(resource, bytes);
        final legacyKey = diskKey == resource ? null : diskKey;
        if (legacyKey != null) _legacyDiskKeys[resource] = legacyKey;
        return _schedulePresentation(
          job,
          bytes: bytes,
          origin: _ByteOrigin.cached,
          diskKey: legacyKey,
        );
      }
    }

    // 4. Network.
    return _fetchNetwork(job);
  }

  /// Fetches bytes from the network into the byte cache and schedules a
  /// presentation. Bytes are not persisted until a presentation confirms
  /// they decode, so a malformed download never reaches disk.
  Future<bool> _fetchNetwork(_LoadJob job) async {
    final resource = job.resourceKey;
    late final Uint8List bytes;
    try {
      bytes = await _fetchResource(job);
    } catch (error) {
      if (!_isSchedulerCancel(error)) _markFailed(job, error);
      return false;
    }
    if (_disposed) return false;
    _ensureBytesCached(resource, bytes);
    return _schedulePresentation(
      job,
      bytes: bytes,
      origin: _ByteOrigin.network,
    );
  }

  /// Returns the one recovery fetch for [state]. The completed replacement is
  /// retained until every presentation of [state.rejectedBytes] has drained.
  Future<Uint8List> _recoverCorruptResource(
    _LoadJob job,
    _CorruptResourceState state,
  ) {
    final existing = state.recovery;
    if (existing != null) return existing;

    late final Future<Uint8List> future;
    future = _fetchResource(job).then((bytes) {
      if (!_disposed && identical(_corruptResources[job.resourceKey], state)) {
        state.replacementBytes = bytes;
        _storeInByteCache(job.resourceKey, bytes);
      }
      return bytes;
    }, onError: (Object error, StackTrace stack) {
      if (identical(state.recovery, future)) state.recovery = null;
      Error.throwWithStackTrace(error, stack);
    });
    state.recovery = future;
    return future;
  }

  /// Resource stage for a bytes-only preload. Off-screen bytes are cached
  /// (and persisted) without a decode; a tile that scrolled into view while
  /// preloading is handed to the presentation lane instead.
  Future<bool> _acquireBytesOnly(_LoadJob job) async {
    final resource = job.resourceKey;
    final cached = _byteCache[resource];
    if (cached != null) {
      if (!isTileRelevant(job.z, job.x, job.y)) return false;
      return _schedulePresentation(
        _promote(job),
        bytes: cached,
        origin: _ByteOrigin.cached,
      );
    }

    Uint8List? diskBytes;
    try {
      diskBytes = cachedTileBytes(resource);
    } catch (_) {
      diskBytes = null;
    }

    late final Uint8List bytes;
    final _ByteOrigin origin;
    if (diskBytes != null && diskBytes.isNotEmpty) {
      bytes = diskBytes;
      origin = _ByteOrigin.cached;
    } else {
      try {
        bytes = await _fetchResource(job);
      } catch (error) {
        if (!_isSchedulerCancel(error)) _markFailed(job, error);
        return false;
      }
      if (_disposed) return false;
      origin = _ByteOrigin.network;
    }
    _ensureBytesCached(resource, bytes);

    // Still off-screen: cache the bytes without spending a decode.
    if (!isTileRelevant(job.z, job.x, job.y)) {
      unawaited(_persistResource(job, bytes));
      return false;
    }

    // The tile scrolled into view while preloading: present it.
    return _schedulePresentation(
      _promote(job),
      bytes: bytes,
      origin: origin,
    );
  }

  /// Promotes a bytes-only preload to the foreground decode descriptor used
  /// when the tile becomes visible.
  _LoadJob _promote(_LoadJob job) {
    final foreground = _foregroundJob(job);
    _registerLatestJob(foreground);
    return foreground;
  }

  /// Queues [job] for the bounded presentation lane. Assumes its bytes are
  /// already in the byte cache.
  bool _schedulePresentation(
    _LoadJob job, {
    required Uint8List bytes,
    required _ByteOrigin origin,
    String? diskKey,
  }) {
    if (_disposed) return false;
    // A resource that finished after the camera moved keeps its bytes but
    // must not occupy the newest presentation queue. Speculative and
    // prepared-window jobs are deliberately off-grid: their relevance
    // keys keep them presenting into the rendered cache.
    if (job.jobClass != _JobClass.adjacentZoom &&
        !_speculativeOffGridLive(job) &&
        !_preparedOffGridLive(job) &&
        _renderIndex(job.key) == -1) {
      return false;
    }
    _presentQueue.add(
      _PresentJob(
        job: job,
        bytes: bytes,
        payloadId: _payloadVersion(bytes),
        origin: origin,
        diskKey: diskKey,
        queuedAtUs: VectorSpanLog.nowUs(),
      ),
    );
    _pumpPresentations();
    return true;
  }

  /// Starts queued presentations, newest/highest-priority first. The lane is
  /// bounded by [maxConcurrentPresentations] so decode CPU cannot flood the
  /// UI isolate.
  void _pumpPresentations() {
    if (_disposed) return;
    if (_presentQueue.isEmpty) return;
    _presentQueue.sort((a, b) => _compareJobs(a.job, b.job));
    while (_activePresentations < maxConcurrentPresentations &&
        _presentQueue.isNotEmpty) {
      final entry = _presentQueue.removeAt(0);
      final job = entry.job;
      if (job.jobClass != _JobClass.adjacentZoom &&
          !_speculativeOffGridLive(job) &&
          !_preparedOffGridLive(job) &&
          _renderIndex(job.key) == -1) {
        _inFlight.remove(job.key);
        continue;
      }
      _activePresentations++;
      unawaited(_runPresentation(entry));
    }
  }

  Future<void> _runPresentation(_PresentJob entry) async {
    var refetch = false;
    _activePresentEntries.add(entry);
    // The presentation lane is a bounded queue in front of every decode —
    // attempts only start measuring `queueWait` (the runtime gate) once
    // their job got through here, so this stretch is otherwise invisible.
    // Span-log only (wraps a queue, not work), keyed by the logical tile:
    // no attempt id exists manager-side.
    if (VectorSpanLog.enabled) {
      final job = entry.job;
      VectorSpanLog.record(
        'presentationQueueWait',
        '${job.z}/${job.x}/${job.y}',
        entry.queuedAtUs,
        VectorSpanLog.nowUs() - entry.queuedAtUs,
      );
    }
    try {
      refetch = await _present(entry);
    } finally {
      _activePresentEntries.remove(entry);
      if (_activePresentations > 0) _activePresentations--;
      _inFlight.remove(entry.job.key);
      if (entry.job.jobClass == _JobClass.speculative) {
        // Terminal state for this speculative job: release the relevance
        // extension regardless of outcome.
        _speculativeKeys.remove(entry.job.key);
      }
      if (!_disposed) {
        if (refetch) _enqueueJob(_promote(entry.job));
        _retireCorruptStateIfDrained(entry.job.resourceKey);
        _pumpPresentations();
        _pumpLoadQueue();
      }
    }
  }

  /// Decodes and publishes one presentation.
  ///
  /// Returns `true` when the bytes were cached/disk bytes found to be
  /// malformed and a single network refetch should be forced.
  Future<bool> _present(_PresentJob entry) async {
    if (_disposed) return false;
    final job = entry.job;
    final resource = job.resourceKey;
    final outcome = await _tryDecode(job, entry.bytes);
    switch (outcome) {
      case _DecodeOutcome.ok:
        // Canonical persistence is part of migration's commit point. Delete a
        // legacy entry only after that exact write succeeds.
        final persisted = await _persistResource(job, entry.bytes);
        final legacyKey = entry.diskKey ?? _legacyDiskKeys[resource];
        if (persisted && legacyKey != null) {
          await _deleteStored(legacyKey);
          if (_legacyDiskKeys[resource] == legacyKey) {
            _legacyDiskKeys.remove(resource);
          }
        }
        final recovery = _corruptResources[resource];
        if (recovery != null &&
            !identical(entry.payloadId, recovery.rejectedPayloadId)) {
          recovery
            ..replacementBytes = entry.bytes
            ..replacementAccepted = true;
        }
        return false;
      case _DecodeOutcome.aborted:
        return false;
      case _DecodeOutcome.error:
        _markFailed(job);
        return false;
      case _DecodeOutcome.corrupt:
        var recovery = _corruptResources[resource];
        if (recovery == null) {
          recovery = _CorruptResourceState(
            rejectedPayloadId: entry.payloadId,
            rejectedBytes: entry.bytes,
          );
          _corruptResources[resource] = recovery;
        } else if (!identical(
          entry.payloadId,
          recovery.rejectedPayloadId,
        )) {
          // Only the known replacement may advance the recovery generation.
          // An unrelated stale sibling must never replace current state.
          if (identical(entry.bytes, recovery.replacementBytes)) {
            recovery
              ..rejectedPayloadId = entry.payloadId
              ..rejectedBytes = entry.bytes
              ..replacementBytes = null
              ..replacementAccepted = false
              ..recovery = null
              ..persistentInvalidated = false;
          } else {
            return false;
          }
        }

        if (identical(_byteCache[resource], entry.bytes)) {
          _removeFromByteCache(resource);
        }
        if (!recovery.persistentInvalidated) {
          recovery.persistentInvalidated = true;
          await _deleteStored(resource);
          final legacyKey = entry.diskKey ?? _legacyDiskKeys[resource];
          if (legacyKey != null) await _deleteStored(legacyKey);
        }

        if (entry.origin == _ByteOrigin.network) {
          // The recovery response itself was malformed. Back off before a new
          // shared recovery generation; siblings of this payload only join.
          _markFailed(job);
          return false;
        }
        // A speculative job never escalates to a foreground refetch while
        // its tile is still offscreen: recovery work is not worth idle
        // demand. But if the tile became visible while the decode ran,
        // its foreground request was deduplicated against this job — it
        // is this job's recovery that must run or the visible tile is
        // stranded on the fallback, so decide by current visibility.
        if (job.jobClass == _JobClass.speculative &&
            !_visibleKeys.contains(job.key)) {
          return false;
        }
        return true;
    }
  }

  /// Drops queued presentations whose tiles left the newest demand set,
  /// releasing their in-flight keys. Downloaded bytes are retained.
  void _prunePresentQueue() {
    if (_presentQueue.isEmpty) return;
    _presentQueue.removeWhere((entry) {
      final job = entry.job;
      final stale = job.jobClass == _JobClass.adjacentZoom
          ? job.generation != _generation
          : _renderIndex(job.key) == -1 && !_speculativeOffGridLive(job);
      if (stale) {
        _inFlight.remove(job.key);
        if (job.jobClass == _JobClass.speculative) {
          _speculativeKeys.remove(job.key);
        }
      }
      return stale;
    });
  }

  Object _payloadVersion(Uint8List bytes) =>
      _payloadVersions[bytes] ??= Object();

  void _retireCorruptStateIfDrained(String resource) {
    final state = _corruptResources[resource];
    if (state == null || !state.replacementAccepted) return;
    final rejectedStillQueued = _presentQueue.any((entry) =>
        entry.job.resourceKey == resource &&
        identical(entry.payloadId, state.rejectedPayloadId));
    final rejectedStillActive = _activePresentEntries.any((entry) =>
        entry.job.resourceKey == resource &&
        identical(entry.payloadId, state.rejectedPayloadId));
    if (!rejectedStillQueued && !rejectedStillActive) {
      _corruptResources.remove(resource);
    }
  }

  Future<void> _deleteStored(String key) async {
    // Allow a later successful fetch to re-persist this resource.
    try {
      await deleteStoredTile(key);
    } catch (_) {
      // Best-effort: a failed delete must not block the network retry.
    }
  }

  /// Decodes [bytes] and publishes the tile when it is still relevant.
  ///
  /// Outcome classification:
  /// - [TileDecodeAborted] → [aborted]: stale work; keep the bytes, no
  ///   backoff.
  /// - [TilePayloadException] → [corrupt]: these bytes can never render;
  ///   callers invalidate the cache/disk entry and recover from the network.
  /// - Any other exception → [error]: the decoder failed for a reason that
  ///   says nothing about the payload (style/render/runtime). The bytes are
  ///   kept and retried rather than deleted and refetched.
  Future<_DecodeOutcome> _tryDecode(_LoadJob job, Uint8List bytes) async {
    if (_disposed) return _DecodeOutcome.aborted;
    // Cheap pre-gate: never even enter the decoder for a tile that is no
    // longer relevant (e.g. a stale raster tile that left the render set, or
    // a visible vector tile that moved into the bytes-only padding ring).
    if (!isTileRelevant(job.z, job.x, job.y)) {
      return _DecodeOutcome.aborted;
    }
    try {
      final scheduler = workScheduler;
      // Only pace decodes that do not schedule themselves: a decoder that
      // submits its own image work through the same scheduler (vector
      // runtimes) must not be nested inside another image-lane reservation,
      // or every slot ends up held by a decode waiting for a slot.
      // Speculative and prepared-window jobs decode through the variant
      // decoder (skips label preparation for offscreen tiles) when one is
      // wired; otherwise the regular decoder serves all classes.
      final decode = job.jobClass == _JobClass.speculative ||
              job.jobClass == _JobClass.preparedZoom
          ? (speculativeDecoder ?? _decoder)
          : _decoder;
      final image = scheduler != null && !decoderOwnsImageScheduling
          ? await scheduler.image(
              () => decode(bytes, job.z, job.x, job.y),
              priority: () => tileDecodePriority(job.z, job.x, job.y),
              isRelevant: () =>
                  !_disposed && isTileRelevant(job.z, job.x, job.y),
            )
          : await decode(bytes, job.z, job.x, job.y);
      // Finished image to publication decision (publish into the grid /
      // dispose-drop). Span closes right before the outcome is returned.
      // Attempt-less: the `publish` marker claims the decode attempt.
      final publishStartUs = VectorSpanLog.nowUs();
      final tileId = '${job.z}/${job.x}/${job.y}';
      void closePublishSpan() {
        if (VectorSpanLog.enabled) {
          VectorSpanLog.record('publishWait', tileId, publishStartUs,
              VectorSpanLog.nowUs() - publishStartUs);
        }
      }

      if (_disposed) {
        image.dispose();
        closePublishSpan();
        return _DecodeOutcome.aborted;
      }
      // The camera may have moved while decoding. In vector mode padding is
      // not decode-relevant, so a former visible tile that moved into the
      // padding ring must not publish an image or repaint.
      if (!isTileRelevant(job.z, job.x, job.y)) {
        image.dispose();
        closePublishSpan();
        return _DecodeOutcome.aborted;
      }
      _complete(
          job,
          Tile(image, job.key, job.y, job.x,
              isPreview: adaptiveResolution &&
                  image.width == 128 &&
                  image.height == 128));
      closePublishSpan();
      return _DecodeOutcome.ok;
    } on TileDecodeAborted {
      // Stale work stopped itself before parse/render/toImage. Keep any
      // bytes already fetched; this is not a failure.
      return _DecodeOutcome.aborted;
    } on TilePayloadException catch (error) {
      _loadFailures[job.key] =
          TileLoadException.from(error, fallback: TileFailureKind.decode);
      return _DecodeOutcome.corrupt;
    } catch (error) {
      _loadFailures[job.key] =
          TileLoadException.from(error, fallback: TileFailureKind.decode);
      return _DecodeOutcome.error;
    }
  }

  /// Stores [bytes] under [resource] only when it is not already present, so
  /// a resource shared by many logical slots produces one memory insertion.
  void _ensureBytesCached(String resource, Uint8List bytes) {
    if (_byteCache.containsKey(resource)) return;
    _storeInByteCache(resource, bytes);
  }

  /// Commits one persistent write per resource. Concurrent callers share the
  /// exact write future so compatibility migration never deletes a legacy
  /// record before the canonical write has actually succeeded.
  Future<bool> _persistResource(_LoadJob job, Uint8List bytes) {
    final resource = job.resourceKey;
    // Consult the cache itself: entries may have expired, been evicted, or
    // been cleared since an earlier presentation. Reading a valid disk tile
    // must not rewrite its timestamp and extend its absolute lifetime.
    if (hasStoredTile(resource)) {
      return Future.value(true);
    }
    final inFlight = _resourceWrites[resource];
    if (inFlight != null) return inFlight;

    late final Future<bool> write;
    write = (() async {
      try {
        await storeTile(
          resource,
          Tile(null, resource, job.y, job.x),
          bytes,
        );
        if (_disposed || !hasStoredTile(resource)) return false;
        return true;
      } catch (_) {
        return false;
      } finally {
        if (identical(_resourceWrites[resource], write)) {
          _resourceWrites.remove(resource);
        }
      }
    })();
    _resourceWrites[resource] = write;
    return write;
  }

  /// Fetches the shared source bytes for [job], deduplicating concurrent
  /// requests for the same resource. Over-zoom siblings and wrapped-X
  /// duplicates await one in-flight future instead of downloading once per
  /// logical slot; the first caller supplies the coordinates the fetcher
  /// resolves. The download is wrapped in the `fetch` span (tile + canonical
  /// resource id) so native HttpIsolate downloads are attributed exactly
  /// like the fetcher-closure path; joining siblings await the shared
  /// future without their own span.
  Future<Uint8List> _fetchResource(_LoadJob job) {
    final resource = job.resourceKey;
    final existing = _resourceFetches[resource];
    if (existing != null) return existing;

    // Forward through a completer so the raw fetch future always has an
    // error handler attached; a shared failure is then delivered only to
    // the logical slots that await this resource.
    final completer = Completer<Uint8List>();
    _resourceFetches[resource] = completer.future;
    final handle = HttpFetchHandle();
    _resourceHandles[resource] = handle;
    final budget = laneBudget;
    final startedUs = _fetchClock.elapsedMicroseconds;
    budget?.fetchStarted(startedUs);
    if (debugSpeculativeTrace != null) {
      _trace('fetch-start $resource ${job.jobClass.name} '
          '${_traceWanted(job)} t=$startedUs');
    }
    Duration? firstByte;
    VectorTrace.async(
            'fetch',
            () => _fetchBytes(job.z, job.x, job.y,
                handle: handle, onFirstByte: (value) => firstByte = value),
            tile: '${job.z}/${job.x}/${job.y}',
            source: resource)
        .then(
      (bytes) {
        _resourceHandles.remove(resource);
        budget?.fetchFinished(_fetchClock.elapsedMicroseconds,
            bytes: bytes.length, firstByteUs: firstByte?.inMicroseconds);
        if (debugSpeculativeTrace != null) {
          _trace('fetch-done $resource ${_traceWanted(job)} '
              'bytes=${bytes.length} t=${_fetchClock.elapsedMicroseconds}');
        }
        // Publish the bytes to the shared memory cache *before* clearing the
        // in-flight entry. A slot enqueued while the first logical decoder is
        // still running then reads these bytes instead of starting a
        // duplicate request.
        if (!_disposed) _storeInByteCache(resource, bytes);
        _resourceFetches.remove(resource);
        if (!completer.isCompleted) completer.complete(bytes);
      },
      onError: (Object error, StackTrace stack) {
        _resourceHandles.remove(resource);
        budget?.fetchAbandoned();
        if (debugSpeculativeTrace != null) {
          _trace('fetch-end $resource ${_traceWanted(job)} '
              '${_isSchedulerCancel(error) ? 'cancelled' : 'failed'} '
              't=${_fetchClock.elapsedMicroseconds}');
        }
        // Drop the in-flight entry so a retry can refetch.
        _resourceFetches.remove(resource);
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    return completer.future;
  }

  /// Debug label for how much the camera wants [job]'s tile right now:
  /// `visible` (strict viewport), `ring` (padding ring), `live` (speculative,
  /// prepared or adjacent-zoom work that is deliberately off-grid) or `off`
  /// (nobody wants it: the camera left).
  String _traceWanted(_LoadJob job) {
    if (_visibleKeys.contains(job.key)) return 'visible';
    if (_renderIndex(job.key) != -1) return 'ring';
    if (job.jobClass == _JobClass.adjacentZoom ||
        _speculativeOffGridLive(job) ||
        _preparedOffGridLive(job)) {
      return 'live';
    }
    return 'off';
  }

  /// Converts a bytes-only preload descriptor into the foreground decode
  /// descriptor used when the tile becomes visible.
  static _LoadJob _foregroundJob(_LoadJob job) => _LoadJob(
        key: job.key,
        resourceKey: job.resourceKey,
        z: job.z,
        x: job.x,
        y: job.y,
        generation: job.generation,
        jobClass: _JobClass.visible,
        distance: job.distance,
        byteOnly: false,
      );

  Future<Uint8List> _fetchThroughWorker(
    String url,
    int z,
    int x,
    int y,
    HttpFetchHandle? handle,
    void Function(Duration firstByte)? onFirstByte,
  ) async {
    if (!_httpIsolate.isReady) {
      final waited = Stopwatch()..start();
      try {
        await _httpIsolate.spawn();
        if (debugSpeculativeTrace != null) {
          _trace('fetch-worker-wait ${waited.elapsedMilliseconds}ms');
        }
      } catch (_) {
        // The worker failed to start: behave as if it never existed.
        return _fetcher(z, x, y);
      }
    }
    final result = await _httpIsolate.fetchUrlTimed(url,
        requestTimeout: requestTimeout, handle: handle);
    onFirstByte?.call(result.firstByte);
    return result.bytes;
  }

  /// Downloads [url] through an injected [TileHttpTransport]. Cancellation
  /// and first-byte timing are the transport's contract (`tile_transport.dart`).
  Future<Uint8List> _fetchThroughTransport(
    String url,
    TileHttpTransport transport,
    HttpFetchHandle? handle,
    void Function(Duration firstByte)? onFirstByte,
  ) async {
    final result = await transport.fetch(url,
        requestTimeout: requestTimeout, handle: handle);
    onFirstByte?.call(result.firstByte);
    return result.bytes;
  }

  /// Starts one network request. [handle] aborts it where the transport can
  /// (the HTTP worker and the Dio fetcher; a custom fetcher cannot).
  /// [onFirstByte] receives the response-header latency where it is measured
  /// (the HTTP worker only).
  Future<Uint8List> _fetchBytes(
    int z,
    int x,
    int y, {
    HttpFetchHandle? handle,
    void Function(Duration firstByte)? onFirstByte,
  }) {
    Future<Uint8List> fetch;
    try {
      final transport = this.transport;
      if (transport != null && _urlBuilder != null) {
        // An injected transport (e.g. HTTP/2 via Cronet) replaces the worker
        // for tile downloads. It reports first-byte timing like the worker,
        // so the lane budget keeps measuring the link.
        fetch = _fetchThroughTransport(
            _urlBuilder(z, x, y), transport, handle, onFirstByte);
      } else if ((_httpIsolate.isReady || _httpIsolate.isStarting) &&
          _urlBuilder != null) {
        // Use persistent HTTP isolate (native) — reuses TCP connections. A
        // request that arrives while it is still spawning waits for it: the
        // first wave of a cold start would otherwise take the fallback fetcher
        // (other connections, no first-byte timing for the lane budget).
        fetch = _fetchThroughWorker(
            _urlBuilder(z, x, y), z, x, y, handle, onFirstByte);
      } else if (identical(_fetcher, osmTileFetcher)) {
        fetch = downloadTileBytes(tileUrl(z, x, y),
            requestTimeout: requestTimeout,
            requestSession: _networkCancel,
            handle: handle);
      } else {
        fetch = _fetcher(z, x, y);
      }
    } catch (error) {
      return Future.error(TileLoadException.from(error));
    }
    final pending = _PendingFetch();
    pending.handle = handle;
    void release() {
      pending.timer.cancel();
      _pendingFetches.remove(pending);
    }

    pending.timer = Timer(requestTimeout, () {
      if (!pending.result.isCompleted) {
        pending.result.completeError(const TileLoadException(
            TileFailureKind.timeout, 'Map request timed out'));
      }
      release();
    });
    _pendingFetches.add(pending);
    fetch.then((bytes) {
      if (!pending.result.isCompleted) pending.result.complete(bytes);
      release();
    }, onError: (Object error, StackTrace stack) {
      if (!pending.result.isCompleted) {
        pending.result.completeError(TileLoadException.from(error), stack);
      }
      release();
    });
    return pending.result.future;
  }

  /// Publishes a decoded tile into the grid. Marks the publication in the
  /// span log (`publish`) with the logical tile — the end of the fetch →
  /// parse → record → image critical path — only when the image actually
  /// becomes visible in the render set (a tile that left the viewport, or
  /// one whose slot already holds an image, publishes nothing).
  void _complete(_LoadJob job, Tile tile) {
    final key = job.key;
    _loadFailures.remove(key);
    _failedUntil.remove(key);
    _retryTimers.remove(key)?.cancel();
    _inFlight.remove(key);
    _jobsByKey.remove(key);
    if (_disposed || tile.sourceTile == null) return;

    final readyFull = tile.isPreview ? _memoryCache.get(key) : null;
    final ui.Image image;
    final bool preview;
    if (tile.isPreview && readyFull != null) {
      tile.sourceTile!.dispose();
      image = readyFull;
      preview = false;
    } else {
      image = _memoryCache.put(
          tile.isPreview ? _previewKey(key) : key, tile.sourceTile!);
      preview = tile.isPreview;
    }

    // Speculative completion for a still-offscreen tile: the image now
    // waits in the rendered cache for a synchronous promotion when the
    // tile scrolls into view. Updating the render set, bumping the
    // revision or notifying listeners here would rebuild the map for an
    // invisible tile and pollute viewport-publication markers, so the
    // offscreen case stops after the cache insert. A speculative decode
    // that finishes after its tile became visible publishes normally.
    if (job.jobClass == _JobClass.speculative && !_visibleKeys.contains(key)) {
      if (VectorSpanLog.enabled) {
        VectorSpanLog.mark('specPublish',
            tile: '${job.z}/${job.x}/${job.y}',
            attempt:
                VectorSpanLog.claimDecodeAttempt('${job.z}/${job.x}/${job.y}'));
      }
      return;
    }

    final i = _renderIndex(key);
    if (i == -1) return;
    if (_renderTiles[i].sourceTile != null &&
        !(_renderTiles[i].isPreview && !preview)) {
      return;
    }

    _renderTiles[i] = Tile(image, key, job.y, job.x, isPreview: preview);
    if (adaptiveResolution) {
      _memoryCache
          .setActiveKeys(_protectedImageKeys(_renderTiles.map((t) => t.index)));
    }
    _contentRevision++;
    final tileId = '${job.z}/${job.x}/${job.y}';
    VectorSpanLog.mark('publish',
        tile: tileId, attempt: VectorSpanLog.claimDecodeAttempt(tileId));
    _scheduleTileNotification();
  }

  /// Coalesces tile-completion notifications to one callback per frame.
  ///
  /// Completion still updates [_renderTiles] and [revision] synchronously so
  /// an unrelated rebuild sees the new tile; only the listener callback is
  /// deferred, so progressive arrivals cannot trigger a full map rebuild and
  /// label collision pass per tile.
  void _scheduleTileNotification() {
    if (_disposed || onTilesChanged == null) return;
    if (_tileNotificationScheduled) return;
    _tileNotificationScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _tileNotificationScheduled = false;
      if (_disposed) return;
      onTilesChanged?.call();
    });
  }

  // ── Adjacent zoom pre-loading (debounced, bytes-only) ───────────────

  /// Re-arms the prepared-window admission timer after any camera change.
  /// The debounce matches the preload's so both idle paths fire together;
  /// the admission itself re-checks the quiet-foreground gates.
  void _schedulePreparedIdleAdmission() {
    if (!preparedZoomWindow || _disposed) return;
    _preparedIdleTimer?.cancel();
    if (preloadDebounce == Duration.zero) {
      _admitPreparedZoomWork();
      _pumpLoadQueue();
      return;
    }
    _preparedIdleTimer = Timer(preloadDebounce, () {
      if (!_disposed) _pumpLoadQueue(); // admits at its head
    });
  }

  /// Schedules adjacent zoom pre-loading with a debounce timer.
  /// Only fires after the user stops panning for [preloadDebounce].
  void _scheduleAdjacentZoomPreloadDebounced() {
    // If debounce is zero, run immediately (useful for tests).
    if (preloadDebounce == Duration.zero) {
      _checkAndPreload();
      return;
    }

    _preloadTimer?.cancel();

    final cx = centerTileLng.floor();
    final cy = centerTileLat.floor();
    if (_lastPreloadedZoom == zoom &&
        _lastPreloadCenterX == cx &&
        _lastPreloadCenterY == cy &&
        !_preloadPending) {
      return;
    }

    _preloadTimer = Timer(preloadDebounce, () {
      if (!_disposed) _runAdjacentZoomPreload();
    });
  }

  /// Check if center has moved; if so, run preload immediately.
  void _checkAndPreload() {
    final cx = centerTileLng.floor();
    final cy = centerTileLat.floor();
    if (_lastPreloadedZoom == zoom &&
        _lastPreloadCenterX == cx &&
        _lastPreloadCenterY == cy) {
      return;
    }
    _runAdjacentZoomPreload();
  }

  /// Actually runs the pre-loading. Called only after the debounce timer
  /// fires (user has stopped panning), and again by the continuation timer
  /// while candidates remain.
  ///
  /// Candidates are every tile covering the visible area at `zoom ± k`
  /// (k = 1…[preloadZoomDepth]), ordered nearest zoom level first and then
  /// nearest the viewport center, so a capped pass preloads what the next
  /// zoom gesture needs first. At most [maxConcurrentPreloads] preload jobs
  /// are outstanding (queued or in flight) at once, and the pass stops
  /// admitting work once preloaded bytes use more than
  /// [_preloadByteShare] of the byte cache so it cannot evict the tiles of
  /// the zoom level being viewed.
  void _runAdjacentZoomPreload() {
    if (_disposed) return;
    _lastPreloadedZoom = zoom;
    _lastPreloadCenterX = centerTileLng.floor();
    _lastPreloadCenterY = centerTileLat.floor();
    _preloadPending = false;
    final depth = preloadZoomDepth;
    if (depth <= 0) return;

    // Visible area (before padding).
    final visibleLeftLng = leftColumnTilesLngIndex + tilePadding;
    final visibleTopLat = topRowTilesLatIndex + tilePadding;
    final visibleHCount = (horizontalTileCount - 2 * tilePadding).clamp(0, 100);
    final visibleVCount = (verticalTileCount - 2 * tilePadding).clamp(0, 100);

    final candidates = <_PreloadCandidate>[];
    final seen = <String>{};
    for (var k = 1; k <= depth; k++) {
      for (final dz in [k, -k]) {
        final z = zoom + dz;
        if (z < 0 || z > 19) continue;
        // Zoom-in: one visible tile covers 2^dz × 2^dz tiles at the target
        // zoom. Zoom-out: several visible tiles share one target tile.
        final tileMultiplier = dz > 0 ? (1 << dz) : 1;
        for (var h = 0; h < visibleHCount; h++) {
          for (var v = 0; v < visibleVCount; v++) {
            final lngIndex = visibleLeftLng + h;
            final latIndex = visibleTopLat + v;
            final lng = tileX2Lng(lngIndex.toDouble(), zoom);
            final lat = tileY2Lat(latIndex.toDouble(), zoom);
            final otherX = lon2TileX(lng, z).floor();
            final otherY = lat2TileY(lat, z).floor();
            final dx = lngIndex + 0.5 - centerTileLng;
            final dy = latIndex + 0.5 - centerTileLat;
            final distance = dx * dx + dy * dy;
            for (var ox = 0; ox < tileMultiplier; ox++) {
              for (var oy = 0; oy < tileMultiplier; oy++) {
                final tx = otherX + ox;
                final ty = otherY + oy;
                if (ty < 0 || ty >= (1 << z)) continue;
                final key = _key(z, tx, ty);
                if (!seen.add(key)) continue;
                candidates.add(_PreloadCandidate(
                    key: key, z: z, x: tx, y: ty, dz: k, distance: distance));
              }
            }
          }
        }
      }
    }
    candidates.sort((a, b) {
      final level = a.dz.compareTo(b.dz);
      return level != 0 ? level : a.distance.compareTo(b.distance);
    });

    var outstanding = 0;
    for (final c in candidates) {
      if (_inFlight.contains(c.key) || _queued.contains(c.key)) outstanding++;
    }
    final byteBudget = (maxByteCacheBytes * _preloadByteShare).round();
    var remaining = false;
    for (final c in candidates) {
      // Skip if already cached, in-flight, or queued. The memory cache is
      // per slot; source bytes are per resource.
      if (_memoryCache.containsKey(c.key)) continue;
      if (_byteCache.containsKey(_resourceKey(c.z, c.x, c.y))) continue;
      if (_inFlight.contains(c.key) || _queued.contains(c.key)) continue;
      if (outstanding >= maxConcurrentPreloads ||
          _byteCacheSize >= byteBudget) {
        remaining = true;
        break;
      }
      _preloadTile(c.key, c.z, c.x, c.y);
      outstanding++;
    }

    _pumpLoadQueue();

    if (remaining &&
        _byteCacheSize < byteBudget &&
        preloadDebounce != Duration.zero) {
      // The lane is full, not exhausted: look again as it drains. Camera
      // changes cancel this timer (and re-evaluate from the new view).
      _preloadPending = true;
      _preloadTimer?.cancel();
      _preloadTimer = Timer(const Duration(milliseconds: 750), () {
        if (!_disposed) _runAdjacentZoomPreload();
      });
    }
  }

  /// Share of [maxByteCacheBytes] adjacent-zoom preloading may fill.
  static const double _preloadByteShare = 0.6;

  /// Enqueues a background, bytes-only preload for an adjacent-zoom tile.
  ///
  /// Preloads never decode and never notify [onTilesChanged] — they only
  /// populate the byte/disk cache so a later zoom decodes instantly. The
  /// scheduler gives preloads the lowest priority and holds them back
  /// while any visible work is queued or active.
  void _preloadTile(String key, int z, int x, int y) {
    _enqueueJob(_LoadJob(
      key: key,
      resourceKey: _resourceKey(z, x, y),
      z: z,
      x: x,
      y: y,
      generation: _generation,
      jobClass: _JobClass.adjacentZoom,
      distance: 0,
      byteOnly: true,
    ));
  }

  // ── Relevance helpers ───────────────────────────────────────────────

  /// Whether [y] is a real world row at [z]. Off-world padding rows can
  /// never load and must never block readiness or be scheduled.
  bool _isValidWorld(int z, int y) => y >= 0 && y < (1 << z);

  int _renderIndex(String key) =>
      _renderTiles.indexWhere((t) => t.index == key);

  void _removeFromByteCache(String key) {
    final old = _byteCache.remove(key);
    if (old != null) _byteCacheSize -= old.length;
  }

  // ── Byte cache management ───────────────────────────────────────────

  void _storeInByteCache(String key, Uint8List bytes) {
    final old = _byteCache.remove(key);
    if (old != null) _byteCacheSize -= old.length;

    _byteCache[key] = bytes;
    _byteCacheSize += bytes.length;
    _trimByteCache();
  }

  void _trimByteCache() {
    while (_byteCacheSize > maxByteCacheBytes && _byteCache.isNotEmpty) {
      final oldestKey = _byteCache.keys.first;
      final oldestBytes = _byteCache.remove(oldestKey);
      if (oldestBytes != null) _byteCacheSize -= oldestBytes.length;
      _byteCacheEvictions++;
    }
  }

  // ── Helpers ─────────────────────────────────────────────────────────

  /// Namespaced slot key — the rendered-image identity (`z/x/y`, or
  /// `style/z/x/y` in vector mode). Each logical slot keeps its own image
  /// because over-zoom children render different sub-rects.
  String _key(int z, int x, int y) =>
      cacheNamespace.isEmpty ? '$z/$x/$y' : '$cacheNamespace/$z/$x/$y';

  /// The grid's rendered-image cache key for [z]/[x]/[y]. Exposed so the
  /// zoom-fallback coverage can address retained imagery at neighbouring
  /// zooms with the exact convention the grid populates.
  String renderTileKey(int z, int x, int y) => _key(z, x, y);

  /// Retrieves a retained rendered image, refreshing its LRU position so
  /// imagery actively serving as zoom fallback stays warm.
  ui.Image? retainedImage(String key) =>
      _memoryCache.get(key) ??
      (adaptiveResolution ? _memoryCache.get(_previewKey(key)) : null);

  /// Protects rendered images keyed by [keys] until the returned callback
  /// runs. Regions of the zoom-fallback coverage pin only the images
  /// their cells actually draw.
  VoidCallback pinRenderedImages(Iterable<String> keys) =>
      _memoryCache.pin(adaptiveResolution
          ? {
              for (final key in keys) ...[key, _previewKey(key)]
            }
          : keys);

  /// Canonical source identity of the logical tile at [z]/[x]/[y].
  ///
  /// Source bytes (network, byte cache, disk) are keyed by this instead of
  /// the slot key so wrapped-X duplicates and over-zoom siblings share one
  /// download and one stored record. It is prefixed with [cacheNamespace]
  /// so a source record never leaks across styles.
  String _resourceKey(int z, int x, int y) {
    final String raw;
    final builder = _resourceKeyBuilder;
    if (builder != null) {
      // Vector sources provide an opaque source-id + resolved coordinate.
      raw = builder(z, x, y);
    } else if (_urlBuilder != null) {
      // Never persist the raw URL: a query string can carry an API token.
      // A digest of the credential-free URL keeps the resource identity
      // public while still invalidating when scheme/host/path changes.
      raw = _digestUrl(_urlBuilder(z, x, y));
    } else {
      // Opaque coordinate identity: wraps X so antimeridian duplicates share,
      // without encoding any URL.
      raw = '$z/${_wrapX(z, x)}/$y';
    }
    return cacheNamespace.isEmpty ? raw : '$cacheNamespace|$raw';
  }

  /// Exposes the canonical resource key for tests.
  @visibleForTesting
  String resourceKeyFor(int z, int x, int y) => _resourceKey(z, x, y);

  static int _wrapX(int z, int x) {
    final n = 1 << z;
    return ((x % n) + n) % n;
  }

  static String _digestUrl(String url) => digestPublicUrl(url);

  static String tileKey(int z, int x, int y) => '$z/$x/$y';

  /// Raster default decoder: the bytes are an encoded image. A codec failure
  /// means the payload is malformed, so it is reported as
  /// [TilePayloadException] for the caller to invalidate and refetch.
  static Future<ui.Image> _decodeRasterTile(
    Uint8List bytes,
    int z,
    int x,
    int y,
  ) async {
    try {
      return await Tile.decodeImage(bytes);
    } catch (error) {
      throw TilePayloadException('$error');
    }
  }
}

/// Result of attempting to decode a job's bytes.
enum _DecodeOutcome {
  /// Decoded and published.
  ok,

  /// The tile went stale before publishing. Bytes are valid and retained.
  aborted,

  /// The decoder reported [TilePayloadException]: these bytes are malformed
  /// and must be invalidated and refetched.
  corrupt,

  /// The decoder threw for a reason unrelated to the payload
  /// (style/render/runtime). Keep the bytes and retry after backoff.
  error,
}

/// Priority class for a scheduled load. Lower index wins within the same
/// camera generation.
enum _JobClass {
  /// Strict-viewport tile that must decode to be displayed.
  visible,

  /// Visible preview upgrade. Missing foreground imagery always wins.
  refinement,

  /// Off-screen padding ring (decoded in raster mode, bytes-only in
  /// vector mode).
  padding,

  /// Adjacent zoom level preload (bytes only).
  adjacentZoom,

  /// Prepared zoom window (plan 13 Phase E): full-pipeline preparation —
  /// bytes, decode and image — of a predicted next viewport at zoom ±1,
  /// expanding toward ±2 within budgets. Admission requires a quiet
  /// foreground; the job travels the background lane and never outranks
  /// demand. A prepared image promotes through the ordinary
  /// rendered-cache-hit path when its zoom becomes visible.
  preparedZoom,

  /// Idle-time full-pipeline preparation of a vector tile: ring-1 works
  /// on an already bytes-cached padding tile; deep-ring (ring ≥ 2, plan-06
  /// revision arm) fetches the bytes itself. Never outranks foreground
  /// work: admission requires a quiet foreground, and it travels the
  /// background lane.
  speculative,
}

/// A unit of tile loading work. Carries the camera [generation] that
/// requested it and the [jobClass]/[distance] used for priority ordering.
class _LoadJob {
  /// Logical slot key — rendered-image identity.
  final String key;

  /// Canonical source identity shared with sibling slots.
  final String resourceKey;

  final int z;
  final int x;
  final int y;
  final int generation;
  final _JobClass jobClass;

  /// Squared distance from the viewport center (ordering only).
  final double distance;

  /// When `true`, only source bytes are fetched — no decode.
  final bool byteOnly;

  /// Gesture prefetch (bytes of the next zoom level, admitted while a zoom
  /// gesture is moving): runs on the background lane even while foreground
  /// work is queued or active, and outranks idle preloads.
  final bool gesture;

  const _LoadJob({
    required this.key,
    required this.resourceKey,
    required this.z,
    required this.x,
    required this.y,
    required this.generation,
    required this.jobClass,
    required this.distance,
    required this.byteOnly,
    this.gesture = false,
  });
}

/// A lane slot held by a resource-stage job, so a request the camera has left
/// can be found and aborted.
class _LanePermit {
  _LanePermit(this.job, this.foreground, this.startedUs);

  final _LoadJob job;
  final bool foreground;

  /// When the job took its slot, in [TileManager._fetchClock] microseconds.
  final int startedUs;

  /// Set once its request was aborted by the scheduler.
  bool cancelled = false;

  /// When the scheduler first saw its tile unwanted (fetch clock microseconds),
  /// or null while the tile is wanted.
  int? staleSinceUs;
}

/// Where presentation bytes came from. Only matters for corruption
/// recovery: cached/disk bytes are invalidated and refetched once, while a
/// malformed network response backs off rather than looping.
enum _ByteOrigin { cached, network }

/// A job whose bytes are already in the byte cache and which is waiting for
/// the bounded presentation lane to decode and publish it.
class _PresentJob {
  final _LoadJob job;

  /// Compressed bytes to decode. Already present in the byte cache; held
  /// here so the presentation never re-reads a mutated cache entry.
  final Uint8List bytes;

  /// Identity of the byte payload, shared by every sibling presentation.
  final Object payloadId;

  final _ByteOrigin origin;

  /// Persistent key the bytes were read from when they came from disk. When
  /// it differs from the canonical resource key the entry is a compatible
  /// legacy record that is migrated after a successful decode.
  final String? diskKey;

  /// Span-log timestamp of when this job was queued for the presentation
  /// lane; `_runPresentation` closes the `presentationQueueWait` span
  /// over it (asset-lane wait that no other stage currently sees).
  final int queuedAtUs;

  _PresentJob({
    required this.job,
    required this.bytes,
    required this.payloadId,
    required this.origin,
    this.diskKey,
    required this.queuedAtUs,
  });
}

/// Recovery state for one rejected source payload. [recovery] and its settled
/// [replacementBytes] are shared by every logical over-zoom/wrapped sibling.
class _CorruptResourceState {
  Object rejectedPayloadId;
  Uint8List rejectedBytes;
  Future<Uint8List>? recovery;
  Uint8List? replacementBytes;
  bool replacementAccepted = false;
  bool persistentInvalidated = false;

  _CorruptResourceState({
    required this.rejectedPayloadId,
    required this.rejectedBytes,
  });
}

/// One adjacent-zoom preload candidate (see `_runAdjacentZoomPreload`).
class _PreloadCandidate {
  final String key;
  final int z;
  final int x;
  final int y;

  /// Zoom distance from the current level (1 = nearest).
  final int dz;

  /// Squared distance of the originating visible tile from the center.
  final double distance;

  const _PreloadCandidate({
    required this.key,
    required this.z,
    required this.x,
    required this.y,
    required this.dz,
    required this.distance,
  });
}
