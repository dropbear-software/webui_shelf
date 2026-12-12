import 'dart:async';
import 'dart:typed_data';

import 'package:microsoft_webui/microsoft_webui.dart'
    show
        BoundaryDescriptor,
        BoundaryMode,
        BoundaryResolver,
        RenderOptions,
        RenderState,
        WebUIRenderer,
        WebUIStreamingSession,
        WebUIStreamingStep;
import 'package:shelf/shelf.dart';

import 'concurrency.dart';
import 'csp.dart';
import 'diagnostics.dart';
import 'headers.dart';
import 'negotiation.dart';

const int _maxUpdatableBoundariesCap = 128;

/// Fallback callback invoked when a `<boundary>` resolver in `streamHtml`
/// throws an error or exceeds `resolveTimeout`.
///
/// The returned [RenderState] is committed in `BoundaryMode.finalMode`.
typedef WebUIBoundaryFallback = RenderState Function(
  BoundaryDescriptor boundary,
  Object error,
  StackTrace stackTrace,
);

/// Package-internal interface wrapping [WebUIStreamingSession] so unit tests
/// can inject deterministic session fakes despite [WebUIStreamingSession] being
/// a `final class`.
abstract interface class WebUIStreamSessionHandle {
  /// Whether [close] has been invoked on this session handle.
  bool get isClosed;

  /// Renders initial HTML using [initialState] up to the first `<boundary>`
  /// occurrence or terminal completion.
  WebUIStreamingStep start(RenderState initialState);

  /// Commits pending [boundaryInstanceId] with [state] in [mode].
  WebUIStreamingStep resume(
    int boundaryInstanceId,
    RenderState state, {
    BoundaryMode mode = BoundaryMode.finalMode,
  });

  /// Advances rendering after [resume] to the next `<boundary>` occurrence or
  /// terminal completion.
  WebUIStreamingStep advance();

  /// Emits an incremental UTF-8 HTML patch for an updatable
  /// [boundaryInstanceId].
  Uint8List update(int boundaryInstanceId, RenderState state);

  /// Releases the underlying native streaming session idempotently.
  void close();
}

/// Package-internal factory opening a [WebUIStreamSessionHandle] for [options].
typedef WebUIStreamSessionOpener = WebUIStreamSessionHandle Function(
  RenderOptions options,
);

/// Creates the production [WebUIStreamSessionOpener] backed by
/// [WebUIRenderer.openStream].
WebUIStreamSessionOpener defaultSessionOpenerFor(WebUIRenderer renderer) =>
    (options) =>
        _NativeStreamSessionAdapter(renderer.openStream(options: options));

final class _NativeStreamSessionAdapter implements WebUIStreamSessionHandle {
  _NativeStreamSessionAdapter(this._session);

  final WebUIStreamingSession _session;

  @override
  bool get isClosed => _session.isClosed;

  @override
  WebUIStreamingStep start(RenderState initialState) =>
      _session.start(initialState);

  @override
  WebUIStreamingStep resume(
    int boundaryInstanceId,
    RenderState state, {
    BoundaryMode mode = BoundaryMode.finalMode,
  }) => _session.resume(boundaryInstanceId, state, mode: mode);

  @override
  WebUIStreamingStep advance() => _session.advance();

  @override
  Uint8List update(int boundaryInstanceId, RenderState state) =>
      _session.update(boundaryInstanceId, state);

  @override
  void close() => _session.close();
}

/// Single-driver session controller passed to `WebUIDelivery.streamSession` for
/// driving progressive `<boundary>` rendering and live updatable slots safely.
///
/// Encapsulates chunk flushing, event-queue yielding, pause backpressure,
/// automatic 129th-updatable-boundary downgrade to final mode, and native
/// session teardown so callers never manipulate raw native session handles.
final class WebUIShelfStreamController {
  WebUIShelfStreamController._({
    required this.request,
    required this._session,
    required this._entryId,
    required this._requestPath,
    required this._waitIfPaused,
    required this._emitChunk,
    required this._checkCancelled,
    required this._cancelledFuture,
    required this._emitDiagnostic,
    required this._onFatalError,
  });

  /// Incoming Shelf HTTP [Request] being streamed.
  final Request request;

  final WebUIStreamSessionHandle _session;
  final String _entryId;
  final String _requestPath;
  final Future<void> Function() _waitIfPaused;
  final Future<bool> Function(Uint8List bytes) _emitChunk;
  final bool Function() _checkCancelled;
  final Future<void> _cancelledFuture;
  final void Function(WebUIStreamDiagnostic diagnostic) _emitDiagnostic;
  final void Function(Object error, StackTrace stackTrace) _onFatalError;
  final _AsyncTurnLock _lock = _AsyncTurnLock();
  final List<WebUIUpdatableSlot> _issuedSlots = <WebUIUpdatableSlot>[];

  BoundaryDescriptor? _pendingBoundary;
  bool _isDone = false;
  int _committedUpdatableCount = 0;

  /// Whether the client disconnected or the stream was evicted due to a
  /// write-stall pause timeout.
  bool get isCancelled => _checkCancelled();

  /// Completes when [isCancelled] becomes `true`.
  Future<void> get cancelled => _cancelledFuture;

  /// Whether WebUI has emitted the closing HTML tail and terminal record.
  bool get isDone => _isDone;

  /// Currently suspended `<boundary>` occurrence awaiting [resumeFinal] or
  /// [resumeUpdatable], or `null` when no boundary is pending.
  BoundaryDescriptor? get pendingBoundary => _pendingBoundary;

  /// Number of `<boundary>` occurrences committed in updatable mode during this
  /// session (`0..128`).
  int get committedUpdatableCount => _committedUpdatableCount;

  /// Commits [pendingBoundary] with [state] in final mode, flushes its HTML
  /// chunk, and advances to the next suspended `<boundary>` or terminal
  /// completion.
  ///
  /// Returns the next [BoundaryDescriptor], or `null` when [isDone] becomes
  /// `true`.
  Future<BoundaryDescriptor?> resumeFinal(RenderState state) =>
      _lock.synchronized(() async {
        if (isCancelled) {
          throw const _StreamAbortedSignal();
        }
        if (_isDone) {
          throw StateError('Streaming session has already completed.');
        }
        final boundary = _pendingBoundary;
        if (boundary == null) {
          throw StateError(
            'No pending <boundary> awaiting resume; call advance() first.',
          );
        }

        await _waitIfPaused();
        if (isCancelled) {
          throw const _StreamAbortedSignal();
        }

        _pendingBoundary = null;
        final WebUIStreamingStep resumedStep;
        try {
          resumedStep = _session.resume(
            boundary.instanceId,
            state,
            mode: BoundaryMode.finalMode,
          );
        } catch (error, stackTrace) {
          _onFatalError(error, stackTrace);
          rethrow;
        }

        if (resumedStep.done) {
          _markDoneAndDeactivateAllSlots();
        }
        if (!await _emitChunk(resumedStep.bytes)) {
          throw const _StreamAbortedSignal();
        }
        if (_isDone) {
          return null;
        }

        await _waitIfPaused();
        if (isCancelled) {
          throw const _StreamAbortedSignal();
        }

        final WebUIStreamingStep nextStep;
        try {
          nextStep = _session.advance();
        } catch (error, stackTrace) {
          _onFatalError(error, stackTrace);
          rethrow;
        }

        _pendingBoundary = nextStep.boundary;
        if (nextStep.done) {
          _markDoneAndDeactivateAllSlots();
        }
        if (!await _emitChunk(nextStep.bytes)) {
          throw const _StreamAbortedSignal();
        }
        return _pendingBoundary;
      });

  /// Commits [pendingBoundary] with [initialState] in updatable mode and
  /// flushes its initial HTML chunk without advancing.
  ///
  /// Returns a live [WebUIUpdatableSlot] for pushing out-of-band updates before
  /// or across subsequent boundaries. When [committedUpdatableCount] has
  /// already reached WebUI's 128-updatable-boundary protocol cap, automatically
  /// commits [initialState] in final mode, emits
  /// [WebUIUpdatableCapDowngradedDiagnostic], and returns `null`.
  ///
  /// Never calls [advance] internally even when downgrading at the 128 cap;
  /// callers always invoke `await controller.advance()` to proceed to the next
  /// boundary or terminal completion.
  Future<WebUIUpdatableSlot?> resumeUpdatable(RenderState initialState) =>
      _lock.synchronized(() async {
        if (isCancelled) {
          throw const _StreamAbortedSignal();
        }
        if (_isDone) {
          throw StateError('Streaming session has already completed.');
        }
        final boundary = _pendingBoundary;
        if (boundary == null) {
          throw StateError(
            'No pending <boundary> awaiting resume; call advance() first.',
          );
        }

        await _waitIfPaused();
        if (isCancelled) {
          throw const _StreamAbortedSignal();
        }

        _pendingBoundary = null;

        if (_committedUpdatableCount >= _maxUpdatableBoundariesCap) {
          final WebUIStreamingStep downgradedStep;
          try {
            downgradedStep = _session.resume(
              boundary.instanceId,
              initialState,
              mode: BoundaryMode.finalMode,
            );
          } catch (error, stackTrace) {
            _onFatalError(error, stackTrace);
            rethrow;
          }

          if (downgradedStep.done) {
            _markDoneAndDeactivateAllSlots();
          }
          _emitDiagnostic(
            WebUIUpdatableCapDowngradedDiagnostic(
              entryId: _entryId,
              requestPath: _requestPath,
              boundary: boundary,
              cap: _maxUpdatableBoundariesCap,
            ),
          );
          if (!await _emitChunk(downgradedStep.bytes)) {
            throw const _StreamAbortedSignal();
          }
          return null;
        }

        final WebUIStreamingStep resumedStep;
        try {
          resumedStep = _session.resume(
            boundary.instanceId,
            initialState,
            mode: BoundaryMode.updatable,
          );
        } catch (error, stackTrace) {
          _onFatalError(error, stackTrace);
          rethrow;
        }

        _committedUpdatableCount++;
        final slot = WebUIUpdatableSlot._(descriptor: boundary, owner: this);
        _issuedSlots.add(slot);

        if (resumedStep.done) {
          _markDoneAndDeactivateAllSlots();
        }
        if (!await _emitChunk(resumedStep.bytes)) {
          throw const _StreamAbortedSignal();
        }
        return slot;
      });

  /// Advances rendering after [resumeUpdatable] to the next suspended
  /// `<boundary>` occurrence or terminal document completion.
  ///
  /// Returns the next [BoundaryDescriptor], or `null` when [isDone] becomes
  /// `true`.
  Future<BoundaryDescriptor?> advance() => _lock.synchronized(() async {
    if (isCancelled) {
      throw const _StreamAbortedSignal();
    }
    if (_isDone) {
      return null;
    }
    if (_pendingBoundary != null) {
      throw StateError(
        'Cannot advance() while pendingBoundary is unresolved; call '
        'resumeFinal() or resumeUpdatable() first.',
      );
    }

    await _waitIfPaused();
    if (isCancelled) {
      throw const _StreamAbortedSignal();
    }

    final WebUIStreamingStep nextStep;
    try {
      nextStep = _session.advance();
    } catch (error, stackTrace) {
      _onFatalError(error, stackTrace);
      rethrow;
    }

    _pendingBoundary = nextStep.boundary;
    if (nextStep.done) {
      _markDoneAndDeactivateAllSlots();
    }
    if (!await _emitChunk(nextStep.bytes)) {
      throw const _StreamAbortedSignal();
    }
    return _pendingBoundary;
  });

  Future<bool> _updateSlot(WebUIUpdatableSlot slot, RenderState patch) {
    if (!slot._isActive || _isDone || isCancelled) {
      return Future<bool>.value(false);
    }
    return _lock.synchronized(() async {
      if (!slot._isActive || _isDone || isCancelled) {
        return false;
      }
      await _waitIfPaused();
      if (!slot._isActive || _isDone || isCancelled) {
        return false;
      }

      final Uint8List patchBytes;
      try {
        patchBytes = _session.update(slot.descriptor.instanceId, patch);
      } catch (error, stackTrace) {
        _onFatalError(error, stackTrace);
        rethrow;
      }

      return _emitChunk(patchBytes);
    });
  }

  void _applyInitialStep(WebUIStreamingStep initialStep) {
    _pendingBoundary = initialStep.boundary;
    if (initialStep.done) {
      _markDoneAndDeactivateAllSlots();
    }
  }

  void _markDoneAndDeactivateAllSlots() {
    _isDone = true;
    _deactivateAllSlots();
  }

  void _deactivateAllSlots() {
    for (final slot in _issuedSlots) {
      slot._isActive = false;
    }
  }
}

/// Handle representing a `<boundary>` occurrence committed in updatable mode by
/// [WebUIShelfStreamController.resumeUpdatable].
final class WebUIUpdatableSlot {
  WebUIUpdatableSlot._({required this.descriptor, required this._owner});

  /// Metadata identifying the committed `<boundary>` occurrence.
  final BoundaryDescriptor descriptor;

  final WebUIShelfStreamController _owner;
  bool _isActive = true;

  /// Whether this slot remains open for live [update] patches.
  ///
  /// Becomes `false` automatically when the parent stream completes, aborts, or
  /// disconnects.
  bool get isActive => _isActive && !_owner.isDone && !_owner.isCancelled;

  /// Emits and flushes an incremental UTF-8 HTML [patch] for this `<boundary>`.
  ///
  /// Returns `false` (performing zero FFI calls) when [isActive] is `false`,
  /// [WebUIShelfStreamController.isDone] is `true`, or the client has
  /// disconnected. Returns `true` once [patch] has been committed and flushed.
  Future<bool> update(RenderState patch) => _owner._updateSlot(this, patch);
}

/// Executes preflight validation and builds a Tier 1 `BoundaryMode.finalMode`
/// progressive streaming Shelf [Response].
Response buildStreamHtmlResponse({
  required WebUIRenderer renderer,
  required Request request,
  required RenderState initialState,
  required BoundaryResolver onBoundary,
  required Duration? resolveTimeout,
  required WebUIBoundaryFallback? onBoundaryFallback,
  required Duration? maxPauseDuration,
  required Duration defaultMaxPauseDuration,
  required String defaultEntryId,
  required String? basePath,
  required String defaultCacheControl,
  required WebUIStreamDiagnosticCallback? onStreamDiagnostic,
  required String? entryId,
  required String? requestPath,
  required String? nonce,
  required String? cacheControl,
  required Map<String, String>? headers,
}) {
  if (resolveTimeout != null && resolveTimeout <= Duration.zero) {
    throw ArgumentError.value(
      resolveTimeout,
      'resolveTimeout',
      'Must be greater than Duration.zero.',
    );
  }

  final preflight = _runStreamingPreflight(
    renderer: renderer,
    request: request,
    maxPauseDuration: maxPauseDuration,
    defaultMaxPauseDuration: defaultMaxPauseDuration,
    defaultEntryId: defaultEntryId,
    basePath: basePath,
    defaultCacheControl: defaultCacheControl,
    entryId: entryId,
    requestPath: requestPath,
    nonce: nonce,
    cacheControl: cacheControl,
    headers: headers,
  );
  final shortCircuit = preflight.shortCircuitResponse;
  if (shortCircuit != null) {
    return shortCircuit;
  }

  final capturedZone = Zone.current;
  final streamDoneCompleter = Completer<void>();
  final abortCompleter = Completer<void>();
  final effectiveEntryId = preflight.entryId!;
  final resolvedPath = preflight.resolvedPath!;
  final renderOptions = preflight.renderOptions!;
  final effectiveMaxPause = preflight.effectiveMaxPause!;

  StreamSubscription<Uint8List>? upstreamSub;
  Timer? pauseTimer;
  var isClientCancelled = false;
  var isWriteStallAborted = false;
  var isCompletedNormally = false;
  var terminalDiagnosticEmitted = false;
  late final StreamController<List<int>> controller;

  void emitDiagnostic(WebUIStreamDiagnostic diagnostic) {
    if (onStreamDiagnostic == null) {
      return;
    }
    capturedZone.run(() {
      onStreamDiagnostic(diagnostic);
    });
  }

  void emitTerminalDiagnosticOnce(WebUIStreamDiagnostic diagnostic) {
    if (terminalDiagnosticEmitted) {
      return;
    }
    terminalDiagnosticEmitted = true;
    emitDiagnostic(diagnostic);
  }

  void completeStreamDone() {
    if (!streamDoneCompleter.isCompleted) {
      streamDoneCompleter.complete();
    }
  }

  FutureOr<RenderState> resolveBoundaryInZone(BoundaryDescriptor boundary) =>
      capturedZone.run(() async {
        if (isClientCancelled || isWriteStallAborted) {
          throw const _StreamAbortedSignal();
        }
        try {
          final outcome = onBoundary(boundary);
          if (outcome is RenderState) {
            return outcome;
          }
          return await _raceWithTimeoutAndAbort<RenderState>(
            outcome,
            timeout: resolveTimeout,
            abortFuture: abortCompleter.future,
          );
        } on _StreamAbortedSignal {
          rethrow;
        } catch (error, stackTrace) {
          if (isClientCancelled || isWriteStallAborted) {
            throw const _StreamAbortedSignal();
          }
          if (onBoundaryFallback == null) {
            Error.throwWithStackTrace(error, stackTrace);
          }
          final fallbackState = onBoundaryFallback(boundary, error, stackTrace);
          emitDiagnostic(
            WebUIBoundaryFallbackDiagnostic(
              entryId: effectiveEntryId,
              requestPath: resolvedPath,
              boundary: boundary,
              error: error,
              stackTrace: stackTrace,
            ),
          );
          return fallbackState;
        }
      });

  controller = StreamController<List<int>>(
    onListen: () {
      capturedZone.run(() {
        final Stream<Uint8List> rawStream;
        try {
          rawStream = renderer.streamBytes(
            initialState,
            options: renderOptions,
            onBoundary: resolveBoundaryInZone,
          );
        } catch (error, stackTrace) {
          emitTerminalDiagnosticOnce(
            WebUIFatalTruncationDiagnostic(
              entryId: effectiveEntryId,
              requestPath: resolvedPath,
              error: error,
              stackTrace: stackTrace,
            ),
          );
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
          completeStreamDone();
          return;
        }

        upstreamSub = rawStream.listen(
          (chunk) {
            if (!isClientCancelled &&
                !isWriteStallAborted &&
                !controller.isClosed &&
                chunk.isNotEmpty) {
              controller.add(chunk);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            pauseTimer?.cancel();
            pauseTimer = null;
            if (!abortCompleter.isCompleted) {
              abortCompleter.complete();
            }
            final cancelFuture = upstreamSub?.cancel();
            upstreamSub = null;
            if (cancelFuture != null) {
              unawaited(cancelFuture);
            }
            if (error is! _StreamAbortedSignal &&
                !isClientCancelled &&
                !isWriteStallAborted) {
              emitTerminalDiagnosticOnce(
                WebUIFatalTruncationDiagnostic(
                  entryId: effectiveEntryId,
                  requestPath: resolvedPath,
                  error: error,
                  stackTrace: stackTrace,
                ),
              );
            }
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
            completeStreamDone();
          },
          onDone: () async {
            isCompletedNormally = true;
            pauseTimer?.cancel();
            pauseTimer = null;
            upstreamSub = null;
            if (!abortCompleter.isCompleted) {
              abortCompleter.complete();
            }
            if (!isClientCancelled &&
                !isWriteStallAborted &&
                !controller.isClosed) {
              await controller.close();
            } else if (!controller.isClosed) {
              unawaited(controller.close());
            }
            completeStreamDone();
          },
          cancelOnError: true,
        );
      });
    },
    onPause: () {
      upstreamSub?.pause();
      pauseTimer ??= capturedZone.run(
        () => Timer(effectiveMaxPause, () {
          pauseTimer = null;
          if (isClientCancelled || isCompletedNormally || isWriteStallAborted) {
            return;
          }
          isWriteStallAborted = true;
          if (!abortCompleter.isCompleted) {
            abortCompleter.complete();
          }
          final cancelFuture = upstreamSub?.cancel();
          upstreamSub = null;
          if (cancelFuture != null) {
            unawaited(cancelFuture);
          }
          emitTerminalDiagnosticOnce(
            WebUIWriteStallTimeoutDiagnostic(
              entryId: effectiveEntryId,
              requestPath: resolvedPath,
              maxPauseDuration: effectiveMaxPause,
            ),
          );
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
          completeStreamDone();
        }),
      );
    },
    onResume: () {
      pauseTimer?.cancel();
      pauseTimer = null;
      if (!isClientCancelled && !isWriteStallAborted) {
        upstreamSub?.resume();
      }
    },
    onCancel: () {
      pauseTimer?.cancel();
      pauseTimer = null;
      if (!isCompletedNormally && !isWriteStallAborted && !isClientCancelled) {
        isClientCancelled = true;
        emitTerminalDiagnosticOnce(
          WebUIClientDisconnectedDiagnostic(
            entryId: effectiveEntryId,
            requestPath: resolvedPath,
          ),
        );
      } else {
        isClientCancelled = true;
      }
      if (!abortCompleter.isCompleted) {
        abortCompleter.complete();
      }
      final cancelFuture = upstreamSub?.cancel();
      upstreamSub = null;
      completeStreamDone();
      return cancelFuture;
    },
  );

  return Response.ok(
    controller.stream,
    headers: preflight.responseHeaders!,
    context: <String, Object>{
      shelfIoBufferOutputContextKey: false,
      webuiStreamDoneContextKey: streamDoneCompleter.future,
    },
  );
}

/// Executes preflight validation and builds a Tier 2 `BoundaryMode.updatable`
/// progressive streaming Shelf [Response] driven by [drive].
Response buildStreamSessionResponse({
  required WebUIRenderer renderer,
  required WebUIStreamSessionOpener sessionOpener,
  required Request request,
  required RenderState initialState,
  required Future<void> Function(WebUIShelfStreamController controller) drive,
  required Duration? maxPauseDuration,
  required Duration defaultMaxPauseDuration,
  required String defaultEntryId,
  required String? basePath,
  required String defaultCacheControl,
  required WebUIStreamDiagnosticCallback? onStreamDiagnostic,
  required String? entryId,
  required String? requestPath,
  required String? nonce,
  required String? cacheControl,
  required Map<String, String>? headers,
}) {
  final preflight = _runStreamingPreflight(
    renderer: renderer,
    request: request,
    maxPauseDuration: maxPauseDuration,
    defaultMaxPauseDuration: defaultMaxPauseDuration,
    defaultEntryId: defaultEntryId,
    basePath: basePath,
    defaultCacheControl: defaultCacheControl,
    entryId: entryId,
    requestPath: requestPath,
    nonce: nonce,
    cacheControl: cacheControl,
    headers: headers,
  );
  final shortCircuit = preflight.shortCircuitResponse;
  if (shortCircuit != null) {
    return shortCircuit;
  }

  final capturedZone = Zone.current;
  final streamDoneCompleter = Completer<void>();
  final cancelledCompleter = Completer<void>();
  final effectiveEntryId = preflight.entryId!;
  final resolvedPath = preflight.resolvedPath!;
  final renderOptions = preflight.renderOptions!;
  final effectiveMaxPause = preflight.effectiveMaxPause!;

  WebUIStreamSessionHandle? session;
  WebUIShelfStreamController? shelfController;
  Completer<void>? resumeCompleter;
  Timer? pauseTimer;
  var isClientCancelled = false;
  var isWriteStallAborted = false;
  var isCompletedNormally = false;
  var hasFatalError = false;
  var terminalDiagnosticEmitted = false;
  late final StreamController<List<int>> controller;

  bool isAborted() => isClientCancelled || isWriteStallAborted;

  void emitDiagnostic(WebUIStreamDiagnostic diagnostic) {
    if (onStreamDiagnostic == null) {
      return;
    }
    capturedZone.run(() {
      onStreamDiagnostic(diagnostic);
    });
  }

  void emitTerminalDiagnosticOnce(WebUIStreamDiagnostic diagnostic) {
    if (terminalDiagnosticEmitted) {
      return;
    }
    terminalDiagnosticEmitted = true;
    emitDiagnostic(diagnostic);
  }

  void completeStreamDone() {
    if (!streamDoneCompleter.isCompleted) {
      streamDoneCompleter.complete();
    }
  }

  void wakePausedWaiters() {
    final pending = resumeCompleter;
    resumeCompleter = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete();
    }
  }

  void recordFatalError(Object error, StackTrace stackTrace) {
    hasFatalError = true;
    shelfController?._deactivateAllSlots();
    session?.close();
    if (!isAborted()) {
      emitTerminalDiagnosticOnce(
        WebUIFatalTruncationDiagnostic(
          entryId: effectiveEntryId,
          requestPath: resolvedPath,
          error: error,
          stackTrace: stackTrace,
        ),
      );
    }
  }

  Future<void> waitIfPaused() async {
    while (!isAborted() && !hasFatalError && resumeCompleter != null) {
      await resumeCompleter!.future;
    }
  }

  Future<bool> emitChunk(Uint8List bytes) async {
    if (isAborted() || hasFatalError || controller.isClosed) {
      return false;
    }
    if (bytes.isNotEmpty) {
      controller.add(bytes);
      await _yieldToEventQueue();
    }
    return !isAborted() && !hasFatalError;
  }

  Future<void> pump() async {
    try {
      if (renderer.isClosed) {
        throw StateError('WebUIRenderer is closed.');
      }
      await waitIfPaused();
      if (isAborted()) {
        return;
      }

      final activeSession = sessionOpener(renderOptions);
      session = activeSession;

      final activeController = WebUIShelfStreamController._(
        request: request,
        session: activeSession,
        entryId: effectiveEntryId,
        requestPath: resolvedPath,
        waitIfPaused: waitIfPaused,
        emitChunk: emitChunk,
        checkCancelled: isAborted,
        cancelledFuture: cancelledCompleter.future,
        emitDiagnostic: emitDiagnostic,
        onFatalError: recordFatalError,
      );
      shelfController = activeController;

      final firstStep = activeSession.start(initialState);
      activeController._applyInitialStep(firstStep);
      if (!await emitChunk(firstStep.bytes)) {
        return;
      }

      await drive(activeController);

      if (!activeController.isDone && !isAborted() && !hasFatalError) {
        recordFatalError(
          StateError(
            'streamSession drive callback completed before the WebUI streaming '
            'session reached terminal completion (isDone == false).',
          ),
          StackTrace.current,
        );
        return;
      }
      if (!hasFatalError && !isAborted()) {
        isCompletedNormally = true;
      }
    } on _StreamAbortedSignal {
      // Unwound cleanly after client disconnect or write-stall timeout.
    } catch (error, stackTrace) {
      recordFatalError(error, stackTrace);
    } finally {
      pauseTimer?.cancel();
      pauseTimer = null;
      shelfController?._deactivateAllSlots();
      session?.close();
      if (!isAborted() && !hasFatalError && !controller.isClosed) {
        await controller.close();
      } else if (!controller.isClosed) {
        unawaited(controller.close());
      }
      completeStreamDone();
    }
  }

  controller = StreamController<List<int>>(
    onListen: () {
      capturedZone.run(() {
        unawaited(pump());
      });
    },
    onPause: () {
      resumeCompleter ??= Completer<void>();
      pauseTimer ??= capturedZone.run(
        () => Timer(effectiveMaxPause, () {
          pauseTimer = null;
          if (isAborted() || isCompletedNormally || hasFatalError) {
            return;
          }
          isWriteStallAborted = true;
          shelfController?._deactivateAllSlots();
          session?.close();
          if (!cancelledCompleter.isCompleted) {
            cancelledCompleter.complete();
          }
          wakePausedWaiters();
          emitTerminalDiagnosticOnce(
            WebUIWriteStallTimeoutDiagnostic(
              entryId: effectiveEntryId,
              requestPath: resolvedPath,
              maxPauseDuration: effectiveMaxPause,
            ),
          );
          if (!controller.isClosed) {
            unawaited(controller.close());
          }
          completeStreamDone();
        }),
      );
    },
    onResume: () {
      pauseTimer?.cancel();
      pauseTimer = null;
      wakePausedWaiters();
    },
    onCancel: () {
      pauseTimer?.cancel();
      pauseTimer = null;
      if (!isCompletedNormally &&
          !isWriteStallAborted &&
          !hasFatalError &&
          !isClientCancelled) {
        isClientCancelled = true;
        emitTerminalDiagnosticOnce(
          WebUIClientDisconnectedDiagnostic(
            entryId: effectiveEntryId,
            requestPath: resolvedPath,
          ),
        );
      } else {
        isClientCancelled = true;
      }
      shelfController?._deactivateAllSlots();
      session?.close();
      if (!cancelledCompleter.isCompleted) {
        cancelledCompleter.complete();
      }
      wakePausedWaiters();
      completeStreamDone();
    },
  );

  return Response.ok(
    controller.stream,
    headers: preflight.responseHeaders!,
    context: <String, Object>{
      shelfIoBufferOutputContextKey: false,
      webuiStreamDoneContextKey: streamDoneCompleter.future,
    },
  );
}

/// Validates and synchronizes an explicit [explicitNonce] against any active
/// [webuiCspMiddleware] nonce on [request].
String? resolveEffectiveHtmlNonce(Request request, {String? explicitNonce}) {
  if (explicitNonce != null) {
    validateWebUICspNonce(explicitNonce);
    if (hasWebUICspNonceContext(request)) {
      final contextNonce = webuiCspNonceOf(request);
      if (contextNonce != explicitNonce) {
        throw ArgumentError.value(
          explicitNonce,
          'nonce',
          'Explicit nonce conflicts with active CSP nonce in request.context.',
        );
      }
    }
    return explicitNonce;
  }
  return webuiCspNonceOf(request);
}

final class _StreamingPreflightResult {
  const _StreamingPreflightResult.shortCircuit(this.shortCircuitResponse)
    : entryId = null,
      resolvedPath = null,
      renderOptions = null,
      responseHeaders = null,
      effectiveMaxPause = null;

  const _StreamingPreflightResult.ready({
    required String this.entryId,
    required String this.resolvedPath,
    required RenderOptions this.renderOptions,
    required Map<String, String> this.responseHeaders,
    required Duration this.effectiveMaxPause,
  }) : shortCircuitResponse = null;

  final Response? shortCircuitResponse;
  final String? entryId;
  final String? resolvedPath;
  final RenderOptions? renderOptions;
  final Map<String, String>? responseHeaders;
  final Duration? effectiveMaxPause;
}

_StreamingPreflightResult _runStreamingPreflight({
  required WebUIRenderer renderer,
  required Request request,
  required Duration? maxPauseDuration,
  required Duration defaultMaxPauseDuration,
  required String defaultEntryId,
  required String? basePath,
  required String defaultCacheControl,
  required String? entryId,
  required String? requestPath,
  required String? nonce,
  required String? cacheControl,
  required Map<String, String>? headers,
}) {
  if (renderer.isClosed) {
    throw StateError('WebUIRenderer is closed.');
  }
  final effectiveEntryId = entryId ?? defaultEntryId;
  validateEntryId(effectiveEntryId, 'entryId');

  if (maxPauseDuration != null && maxPauseDuration <= Duration.zero) {
    throw ArgumentError.value(
      maxPauseDuration,
      'maxPauseDuration',
      'Must be greater than Duration.zero.',
    );
  }
  if (nonce != null) {
    validateWebUICspNonce(nonce);
  }

  final resolvedPath = resolveRequestPath(
    request,
    overridePath: requestPath,
    basePath: basePath,
  );

  if (request.method != 'GET' && request.method != 'HEAD') {
    return _StreamingPreflightResult.shortCircuit(
      Response(
        405,
        body: 'Method Not Allowed',
        headers: const <String, String>{
          'Allow': 'GET, HEAD',
          'Content-Type': 'text/plain; charset=utf-8',
          'Cache-Control': webuiNoStoreCacheControl,
          'X-Content-Type-Options': 'nosniff',
        },
      ),
    );
  }

  if (resolvedPath == null) {
    return _StreamingPreflightResult.shortCircuit(
      Response(
        404,
        body: Uint8List(0),
        headers: const <String, String>{
          'Content-Length': '0',
          'Cache-Control': webuiNoStoreCacheControl,
          'X-Content-Type-Options': 'nosniff',
        },
      ),
    );
  }

  if (acceptsWebUIPartial(request.headers['accept'])) {
    final shortCircuitHeaders = mergeResponseHeaders(
      callerHeaders: headers,
      contentType: webuiHtmlContentType,
      contentLength: 0,
      explicitCacheControl: webuiNoStoreCacheControl,
      defaultCacheControl: defaultCacheControl,
      requiredVaryTokens: const <String>['Accept'],
      extraFixedHeaders: const <String, String>{'X-Accel-Buffering': 'no'},
    );
    return _StreamingPreflightResult.shortCircuit(
      Response.ok(Uint8List(0), headers: shortCircuitHeaders),
    );
  }

  final effectiveNonce = resolveEffectiveHtmlNonce(
    request,
    explicitNonce: nonce,
  );
  final responseHeaders = mergeResponseHeaders(
    callerHeaders: headers,
    contentType: webuiHtmlContentType,
    contentLength: null,
    explicitCacheControl: cacheControl,
    defaultCacheControl: defaultCacheControl,
    requiredVaryTokens: const <String>['Accept'],
    extraFixedHeaders: const <String, String>{'X-Accel-Buffering': 'no'},
  );

  if (request.method == 'HEAD') {
    return _StreamingPreflightResult.shortCircuit(
      Response.ok(const Stream<List<int>>.empty(), headers: responseHeaders),
    );
  }

  return _StreamingPreflightResult.ready(
    entryId: effectiveEntryId,
    resolvedPath: resolvedPath,
    renderOptions: RenderOptions(
      entryId: effectiveEntryId,
      requestPath: resolvedPath,
      nonce: effectiveNonce,
    ),
    responseHeaders: responseHeaders,
    effectiveMaxPause: maxPauseDuration ?? defaultMaxPauseDuration,
  );
}

final class _StreamAbortedSignal implements Exception {
  const _StreamAbortedSignal();
}

final class _AsyncTurnLock {
  Future<void> _tail = Future<void>.value();

  Future<T> synchronized<T>(Future<T> Function() action) {
    final previous = _tail;
    final gate = Completer<void>();
    _tail = gate.future;
    return previous.then((_) => action()).whenComplete(() {
      if (!gate.isCompleted) {
        gate.complete();
      }
    });
  }
}

Future<T> _raceWithTimeoutAndAbort<T>(
  Future<T> work, {
  required Duration? timeout,
  required Future<void> abortFuture,
}) {
  final completer = Completer<T>();
  Timer? timer;

  void finishWithValue(T value) {
    timer?.cancel();
    if (!completer.isCompleted) {
      completer.complete(value);
    }
  }

  void finishWithError(Object error, StackTrace stackTrace) {
    timer?.cancel();
    if (!completer.isCompleted) {
      completer.completeError(error, stackTrace);
    }
  }

  work.then(finishWithValue, onError: finishWithError);

  if (timeout != null) {
    timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException(
            'Boundary resolution exceeded resolveTimeout ($timeout).',
            timeout,
          ),
          StackTrace.current,
        );
      }
    });
  }

  abortFuture.whenComplete(() {
    timer?.cancel();
    if (!completer.isCompleted) {
      completer.completeError(const _StreamAbortedSignal(), StackTrace.empty);
    }
  });

  return completer.future;
}

Future<void> _yieldToEventQueue() {
  final completer = Completer<void>();
  Timer.run(completer.complete);
  return completer.future;
}
