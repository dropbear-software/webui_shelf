import 'dart:async';

import 'package:shelf/shelf.dart';

import 'headers.dart';
import 'negotiation.dart';

/// Shelf `Response.context` key disabling `shelf_io` user-space output
/// buffering on progressive streaming responses.
const String shelfIoBufferOutputContextKey = 'shelf.io.buffer_output';

/// Package-internal `Response.context` key carrying a `Future<void>` that
/// completes as soon as the streaming driver terminates (including pause-stall
/// evictions while downstream consumers remain paused).
const String webuiStreamDoneContextKey = 'webui_shelf.stream_done';

/// Isolate-local Shelf concurrency limiter shedding excess progressive HTML
/// streams with `503 Service Unavailable`.
///
/// Only unbuffered `200 OK` streaming `GET` responses
/// (`response.contentLength == null` and
/// `response.context['shelf.io.buffer_output'] == false`) hold active slots
/// after returning from the downstream handler. Buffered SSR HTML, JSON
/// partials, `/_webui/templates`, `HEAD` requests, and static asset responses
/// release their reservation immediately without stream wrapping.
final class WebUIStreamLimiter {
  /// Creates an isolate-local [WebUIStreamLimiter] enforcing
  /// [maxConcurrentStreams].
  ///
  /// If an outer Shelf middleware discards a streaming `Response` without
  /// subscribing to `response.read()`, [unsubscribedReservationExpiry] reclaims
  /// the reserved slot automatically and marks the reservation fail-closed.
  /// When [retryAfterSeconds] is non-`null`, `503` responses include a
  /// `Retry-After` header.
  WebUIStreamLimiter({
    this.maxConcurrentStreams = 64,
    this.unsubscribedReservationExpiry = const Duration(seconds: 5),
    this.retryAfterSeconds,
  }) {
    if (maxConcurrentStreams < 1) {
      throw ArgumentError.value(
        maxConcurrentStreams,
        'maxConcurrentStreams',
        'Must be at least 1.',
      );
    }
    if (unsubscribedReservationExpiry <= Duration.zero) {
      throw ArgumentError.value(
        unsubscribedReservationExpiry,
        'unsubscribedReservationExpiry',
        'Must be greater than Duration.zero.',
      );
    }
    final retry = retryAfterSeconds;
    if (retry != null && retry < 1) {
      throw ArgumentError.value(
        retry,
        'retryAfterSeconds',
        'Must be at least 1 when provided.',
      );
    }
  }

  /// Maximum concurrent progressive HTML streams permitted on this isolate.
  final int maxConcurrentStreams;

  /// Deadline before reclaiming a slot from a streaming `Response` whose body
  /// was never listened to by outer middleware.
  final Duration unsubscribedReservationExpiry;

  /// Optional `Retry-After` header value (in seconds) emitted on `503`
  /// responses.
  final int? retryAfterSeconds;

  int _activeStreams = 0;
  int _peakActiveStreams = 0;
  int _rejected503Count = 0;

  /// Current number of active or reserved progressive streams on this isolate.
  int get activeStreams => _activeStreams;

  /// High-water mark of simultaneous [activeStreams] observed on this isolate.
  int get peakActiveStreams => _peakActiveStreams;

  /// Total number of `GET` requests shed with `503 Service Unavailable`.
  int get rejected503Count => _rejected503Count;

  /// Shelf [Middleware] enforcing [maxConcurrentStreams] across wrapped routes.
  Middleware get middleware => (Handler innerHandler) {
    return (Request request) async {
      if (request.method != 'GET') {
        return innerHandler(request);
      }

      if (_activeStreams >= maxConcurrentStreams) {
        _rejected503Count++;
        return _buildServiceUnavailableResponse(request);
      }

      _activeStreams++;
      if (_activeStreams > _peakActiveStreams) {
        _peakActiveStreams = _activeStreams;
      }

      var released = false;
      void releaseOnce() {
        if (released) {
          return;
        }
        released = true;
        _activeStreams--;
      }

      final Response response;
      try {
        response = await innerHandler(request);
      } catch (_) {
        releaseOnce();
        rethrow;
      }

      final isUnbufferedStream =
          response.statusCode == 200 &&
          response.contentLength == null &&
          response.context[shelfIoBufferOutputContextKey] == false;
      if (!isUnbufferedStream) {
        releaseOnce();
        return response;
      }

      final upstream = response.read();
      var isReservationExpired = false;
      StreamSubscription<List<int>>? upstreamSubscription;
      Timer? expiryTimer;
      late final StreamController<List<int>> forwardingController;

      forwardingController = StreamController<List<int>>(
        onListen: () {
          expiryTimer?.cancel();
          expiryTimer = null;
          if (isReservationExpired) {
            unawaited(forwardingController.close());
            return;
          }
          upstreamSubscription = upstream.listen(
            (chunk) {
              if (!forwardingController.isClosed) {
                forwardingController.add(chunk);
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              upstreamSubscription = null;
              releaseOnce();
              if (!forwardingController.isClosed) {
                forwardingController.addError(error, stackTrace);
                unawaited(forwardingController.close());
              }
            },
            onDone: () {
              upstreamSubscription = null;
              releaseOnce();
              if (!forwardingController.isClosed) {
                unawaited(forwardingController.close());
              }
            },
            cancelOnError: false,
          );
        },
        onPause: () {
          upstreamSubscription?.pause();
        },
        onResume: () {
          upstreamSubscription?.resume();
        },
        onCancel: () {
          expiryTimer?.cancel();
          expiryTimer = null;
          releaseOnce();
          final cancelFuture = upstreamSubscription?.cancel();
          upstreamSubscription = null;
          return cancelFuture;
        },
      );

      expiryTimer = Timer(unsubscribedReservationExpiry, () {
        expiryTimer = null;
        isReservationExpired = true;
        releaseOnce();
      });

      final streamDone = response.context[webuiStreamDoneContextKey];
      if (streamDone is Future<void>) {
        unawaited(
          streamDone.whenComplete(() {
            expiryTimer?.cancel();
            expiryTimer = null;
            releaseOnce();
            final cancelFuture = upstreamSubscription?.cancel();
            upstreamSubscription = null;
            if (cancelFuture != null) {
              unawaited(cancelFuture);
            }
            if (!forwardingController.isClosed) {
              unawaited(forwardingController.close());
            }
          }),
        );
      }

      return response.change(body: forwardingController.stream);
    };
  };

  Response _buildServiceUnavailableResponse(Request request) {
    final isPartial = acceptsWebUIPartial(request.headers['accept']);
    final retry = retryAfterSeconds;
    final headers = <String, String>{
      'Content-Type': isPartial
          ? webuiJsonContentType
          : 'text/plain; charset=utf-8',
      'Cache-Control': webuiNoStoreCacheControl,
      'X-Content-Type-Options': 'nosniff',
      'Vary': 'Accept',
      if (retry != null) 'Retry-After': '$retry',
    };
    final body = isPartial
        ? '{"error":"service unavailable"}'
        : 'Service Unavailable';
    return Response(503, body: body, headers: headers);
  }
}
