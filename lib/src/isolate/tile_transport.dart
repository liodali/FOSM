import 'dart:async';

import 'package:fosm/src/api/map_load_state.dart';
import 'package:fosm/src/isolate/http_fetch.dart';

/// A replacement for the native HTTP worker's tile downloads, for
/// measurement runs and alternative transports.
///
/// The native worker ([HttpIsolate]) speaks HTTP/1.1 over `dart:io`, opens
/// one connection per concurrent request and pre-opens them with
/// [HttpIsolate.warmUp]. Multiplexed transports (HTTP/2 via Cronet,
/// NSURLSession) differ — one connection serves every request — so they
/// cannot reuse the worker's internals; they implement this instead and the
/// application passes them via `MapView(tileTransport:)`.
///
/// Implementations must:
/// - return the body with [HttpFetchResult.firstByte] set to the time to the
///   response *headers* — that is the lane budget's latency sample, and a
///   transport that omits it silently degrades the adaptive lanes to their
///   initial width;
/// - honor [HttpFetchHandle] cancellation (stop the download so it stops
///   using bandwidth);
/// - throw [TileLoadException] (never leak transport-specific errors);
/// - keep per-host connection state themselves (no per-request setup cost
///   after the first request to a host).
class TileHttpTransport {
  const TileHttpTransport({required this.fetch, this.warmUp});

  /// Downloads [url]. Called concurrently — a first wave issues as many
  /// calls at once as the lane is wide; multiplex the calls or pool
  /// connections behind them.
  final Future<HttpFetchResult> Function(
    String url, {
    required Duration requestTimeout,
    HttpFetchHandle? handle,
  }) fetch;

  /// Best effort: open the transport's connection(s) to the source host
  /// ahead of the first tile request. Called when the style names its first
  /// source URL, before the TileJSON answers. For a multiplexed transport
  /// one request to the host root is enough; a failure is ignored — tile
  /// requests connect for themselves.
  final void Function(String sourceUrl)? warmUp;
}

/// Runs [body] with [timeout], converting an overrun into a timeout
/// [TileLoadException]. Shared by transport implementations so the
/// deadline semantics match the native worker's.
Future<T> transportTimeout<T>(Future<T> future, Duration requestTimeout) =>
    future.timeout(requestTimeout, onTimeout: () {
      throw const TileLoadException(
          TileFailureKind.timeout, 'Map request timed out');
    });

/// Never allow an unhandled error from a fire-and-forget warm-up.
Future<void> ignoreTransportErrors(Future<void> future) async {
  try {
    await future;
  } catch (_) {}
}