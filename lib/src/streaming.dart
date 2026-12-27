import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:microsoft_webui/microsoft_webui.dart'
    show
        BoundaryDescriptor,
        BoundaryMode,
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

/// Resolves each `<boundary>` discovered during `WebUIDelivery.streamHtml`.
///
/// Avoid `await`ing slow futures inside an `async` handler before returning
/// [BoundaryResolution.defer] or [BoundaryResolution.updatable]; pass the
/// unawaited [Future] directly so shell flushing is not stalled.
typedef WebUIBoundaryHandler = FutureOr<BoundaryResolution> Function(
  BoundaryDescriptor boundary,
);

/// Fallback callback invoked when a `<boundary>` pre-commit resolution in
/// `WebUIDelivery.streamHtml` throws an error or exceeds `resolveTimeout`.
///
/// The returned [RenderState] is committed in `BoundaryMode.finalMode`.
typedef WebUIBoundaryFallback = RenderState Function(
  BoundaryDescriptor boundary,
  Object error,
  StackTrace stackTrace,
);

/// Declarative per-`<boundary>` resolution strategy returned by
/// [WebUIBoundaryHandler] in `WebUIDelivery.streamHtml`.
sealed class BoundaryResolution {
  /// Base const constructor for [BoundaryResolution] subtypes.
  const BoundaryResolution();

  /// Commits [state] inline at the current HTML cursor in
  /// `BoundaryMode.finalMode` with zero `<template for>` or placeholder
  /// overhead.
  const factory BoundaryResolution.inline(FutureOr<RenderState> state) =
      InlineBoundaryResolution;

  /// Commits the boundary inline at the current HTML cursor against the
  /// session's retained state (`resumeCurrent`, `BoundaryMode.finalMode`).
  const factory BoundaryResolution.inlineCurrent() =
      InlineCurrentBoundaryResolution;

  /// Defers a Document TreeScope (Light DOM) boundary
  /// (`boundary.deferrable == true` — entry documents, Light-DOM components,
  /// and routed `<outlet />` descendants) out of order via `session.advance()`,
  /// flushing `<fallback>` (or `<?marker>`) and the remaining document shell
  /// immediately, then commits [state] as a `<template for="wb{id}">` patch at
  /// `body_end` in completion order.
  ///
  /// Requires a [Future] of [RenderState] so accidental `defer(await load())`
  /// calls fail at compile time; use [BoundaryResolution.inline] for
  /// synchronous data. Automatically falls back to inline resolution at the
  /// cursor for ShadowRoot-enclosed boundaries
  /// (`boundary.deferrable == false`).
  const factory BoundaryResolution.defer(Future<RenderState> state) =
      DeferBoundaryResolution;

  /// Defers a Document TreeScope (Light DOM) boundary
  /// (`boundary.deferrable == true` — entry documents, Light-DOM components,
  /// and routed `<outlet />` descendants) out of order and commits against
  /// retained session state (`resumeCurrent`) at `body_end` once optional
  /// [ready] completes.
  ///
  /// Automatically falls back to awaiting [ready] inline at the cursor for
  /// ShadowRoot-enclosed boundaries (`boundary.deferrable == false`).
  const factory BoundaryResolution.deferCurrent([Future<void>? ready]) =
      DeferCurrentBoundaryResolution;

  /// Commits [initialState] in `BoundaryMode.updatable` (downgrading to
  /// `BoundaryMode.finalMode` at WebUI's 128-updatable-boundary cap) and
  /// streams each event from [updates] via `session.update`.
  ///
  /// When [defer] is `true` (the default) and `boundary.deferrable` is `true`,
  /// parks the boundary during shell traversal so the full document shell and
  /// trailing `<script>` tags flush immediately and sibling updatable streams
  /// multiplex concurrently at `body_end`. When `boundary.deferrable` is
  /// `false` or [defer] is `false`, commits inline at the cursor and drains
  /// [updates] before advancing.
  const factory BoundaryResolution.updatable(
    FutureOr<RenderState> initialState, {
    required Stream<RenderState> updates,
    bool defer,
  }) = UpdatableBoundaryResolution;

  /// Commits initial HTML in `BoundaryMode.updatable` against the session's
  /// retained state via `resumeCurrent` after optional [ready], then streams
  /// each event from [updates] via `session.update`.
  ///
  /// Follows the same [defer] (`true` by default) and `boundary.deferrable`
  /// rules as [BoundaryResolution.updatable].
  const factory BoundaryResolution.updatableCurrent({
    required Stream<RenderState> updates,
    Future<void>? ready,
    bool defer,
  }) = UpdatableCurrentBoundaryResolution;
}

/// Resolves a `<boundary>` inline at the HTML cursor with an explicit [state].
final class InlineBoundaryResolution extends BoundaryResolution {
  /// Creates an [InlineBoundaryResolution] committing [state] in final mode.
  const InlineBoundaryResolution(this.state);

  /// Synchronous or asynchronous [RenderState] committed at the live cursor.
  final FutureOr<RenderState> state;
}

/// Resolves a `<boundary>` inline at the HTML cursor against retained session
/// state (`resumeCurrent`).
final class InlineCurrentBoundaryResolution extends BoundaryResolution {
  /// Creates an [InlineCurrentBoundaryResolution].
  const InlineCurrentBoundaryResolution();
}

/// Defers a Document TreeScope (Light DOM) `<boundary>` out of order and
/// commits [state] as a `<template for="wb{id}">` patch at `body_end`.
final class DeferBoundaryResolution extends BoundaryResolution {
  /// Creates a [DeferBoundaryResolution] wrapping an eager [state] future.
  const DeferBoundaryResolution(this.state);

  /// Asynchronous [RenderState] committed in completion order at `body_end`.
  final Future<RenderState> state;
}

/// Defers a Document TreeScope (Light DOM) `<boundary>` out of order and
/// commits against retained session state (`resumeCurrent`) at `body_end` after
/// [ready].
final class DeferCurrentBoundaryResolution extends BoundaryResolution {
  /// Creates a [DeferCurrentBoundaryResolution] with an optional [ready] gate.
  const DeferCurrentBoundaryResolution([this.ready]);

  /// Optional prerequisite signal awaited before calling `resumeCurrent`.
  final Future<void>? ready;
}

/// Commits [initialState] in updatable mode and streams subsequent patches from
/// [updates].
final class UpdatableBoundaryResolution extends BoundaryResolution {
  /// Creates an [UpdatableBoundaryResolution] for [initialState] and [updates].
  const UpdatableBoundaryResolution(
    this.initialState, {
    required this.updates,
    this.defer = true,
  });

  /// Initial [RenderState] committed when opening the updatable boundary.
  final FutureOr<RenderState> initialState;

  /// Cold single-subscription stream of incremental `session.update` patches.
  final Stream<RenderState> updates;

  /// Whether to defer commitment and [updates] multiplexing until `body_end`
  /// when `boundary.deferrable` is `true`.
  final bool defer;
}

/// Commits initial HTML against retained session state (`resumeCurrent`) in
/// updatable mode after optional [ready] and streams patches from [updates].
final class UpdatableCurrentBoundaryResolution extends BoundaryResolution {
  /// Creates an [UpdatableCurrentBoundaryResolution] for [updates].
  const UpdatableCurrentBoundaryResolution({
    required this.updates,
    this.ready,
    this.defer = true,
  });

  /// Cold single-subscription stream of incremental `session.update` patches.
  final Stream<RenderState> updates;

  /// Optional prerequisite signal awaited before calling `resumeCurrent`.
  final Future<void>? ready;

  /// Whether to defer commitment and [updates] multiplexing until `body_end`
  /// when `boundary.deferrable` is `true`.
  final bool defer;
}

/// Package-internal interface wrapping [WebUIStreamingSession] so unit tests
/// can inject deterministic session fakes despite [WebUIStreamingSession] being
/// a `final class`.
abstract interface class WebUIStreamSessionHandle {
  /// Whether [close] has been invoked on this session handle.
  bool get isClosed;

  /// Number of deferred `<boundary>` occurrences still awaiting [resume] or
  /// [resumeCurrent].
  int get deferredCount;

  /// Renders initial HTML using [initialState] up to the first `<boundary>`
  /// occurrence or terminal completion.
  WebUIStreamingStep start(RenderState initialState);

  /// Commits pending or deferred [boundaryInstanceId] with [state] in [mode].
  WebUIStreamingStep resume(
    int boundaryInstanceId,
    RenderState state, {
    BoundaryMode mode = BoundaryMode.finalMode,
  });

  /// Commits pending or deferred [boundaryInstanceId] against retained session
  /// state in [mode].
  WebUIStreamingStep resumeCurrent(
    int boundaryInstanceId, {
    BoundaryMode mode = BoundaryMode.finalMode,
  });

  /// Advances past a committed boundary, defers a pending deferrable boundary,
  /// or emits the terminal record once all deferred boundaries have resumed.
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
  int get deferredCount => _session.deferredCount;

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
  WebUIStreamingStep resumeCurrent(
    int boundaryInstanceId, {
    BoundaryMode mode = BoundaryMode.finalMode,
  }) => _session.resumeCurrent(boundaryInstanceId, mode: mode);

  @override
  WebUIStreamingStep advance() => _session.advance();

  @override
  Uint8List update(int boundaryInstanceId, RenderState state) =>
      _session.update(boundaryInstanceId, state);

  @override
  void close() => _session.close();
}

final class _ResolvedCommit {
  const _ResolvedCommit.withState(this.state, {this.updates})
    : useCurrent = false;

  const _ResolvedCommit.current({this.updates})
    : state = null,
      useCurrent = true;

  final RenderState? state;
  final bool useCurrent;
  final Stream<RenderState>? updates;
}

final class _ReadyDeferredItem {
  const _ReadyDeferredItem(this.boundary, this.commit);

  final BoundaryDescriptor boundary;
  final _ResolvedCommit commit;
}

final class _ActiveUpdatesHandle {
  final Completer<void> done = Completer<void>();
  StreamSubscription<RenderState>? _subscription;
  bool _pausedByController = false;

  void listen(
    Stream<RenderState> updates, {
    required void Function(RenderState patch) onData,
    required void Function(Object error, StackTrace stackTrace) onError,
    required void Function() onDone,
    required bool Function() isControllerPaused,
  }) {
    _subscription = updates.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: true,
    );
    if (isControllerPaused() && !_pausedByController && _subscription != null) {
      _pausedByController = true;
      _subscription!.pause();
    }
  }

  void pauseForTurn(
    Future<void> turnFuture, {
    required void Function(Future<void> turn) onBeforeAttach,
  }) {
    if (_subscription != null) {
      _subscription!.pause(turnFuture);
    } else {
      onBeforeAttach(turnFuture);
    }
  }

  void pauseForController() {
    if (!_pausedByController && _subscription != null) {
      _pausedByController = true;
      _subscription!.pause();
    }
  }

  void resumeFromController() {
    if (_pausedByController) {
      _pausedByController = false;
      _subscription?.resume();
    }
  }

  void detachCompleted() {
    _subscription = null;
    _pausedByController = false;
    completeDone();
  }

  void completeDone() {
    if (!done.isCompleted) {
      done.complete();
    }
  }

  Future<void>? cancel() {
    final cancelFuture = _subscription?.cancel();
    _subscription = null;
    _pausedByController = false;
    completeDone();
    return cancelFuture;
  }
}

/// Executes preflight validation and builds a unified two-phase progressive
/// streaming Shelf [Response] driven by [onBoundary] and [BoundaryResolution].
Response buildStreamHtmlResponse({
  required WebUIRenderer renderer,
  required WebUIStreamSessionOpener sessionOpener,
  required Request request,
  required RenderState initialState,
  required WebUIBoundaryHandler onBoundary,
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

  final lock = _AsyncTurnLock();
  final readyDeferred = Queue<_ReadyDeferredItem>();
  final activeUpdateHandles = <_ActiveUpdatesHandle>{};

  WebUIStreamSessionHandle? session;
  Completer<void>? resumeCompleter;
  Completer<void>? phase2Signal;
  Timer? pauseTimer;
  var committedUpdatableCount = 0;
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

  void notifyPhase2() {
    final pending = phase2Signal;
    phase2Signal = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete();
    }
  }

  Future<void>? cancelAllUpdateHandles() {
    if (activeUpdateHandles.isEmpty) {
      return null;
    }
    final snapshot = activeUpdateHandles.toList(growable: false);
    activeUpdateHandles.clear();
    final futures = <Future<void>>[];
    for (final handle in snapshot) {
      final cancelFuture = handle.cancel();
      if (cancelFuture != null) {
        futures.add(cancelFuture);
      }
    }
    if (futures.isEmpty) {
      return null;
    }
    return futures.length == 1 ? futures.single : Future.wait(futures);
  }

  void triggerFatalAbort(Object error, StackTrace stackTrace) {
    if (hasFatalError) {
      return;
    }
    hasFatalError = true;
    pauseTimer?.cancel();
    pauseTimer = null;
    if (!abortCompleter.isCompleted) {
      abortCompleter.complete();
    }
    final cancelFuture = cancelAllUpdateHandles();
    if (cancelFuture != null) {
      unawaited(cancelFuture);
    }
    session?.close();
    wakePausedWaiters();
    notifyPhase2();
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
    if (!controller.isClosed) {
      unawaited(controller.close());
    }
    completeStreamDone();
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

  Duration? remainingBudget(Stopwatch? watch) {
    if (resolveTimeout == null || watch == null) {
      return null;
    }
    final remaining = resolveTimeout - watch.elapsed;
    return remaining <= Duration.zero ? Duration.zero : remaining;
  }

  RenderState? recoverPreCommitFailure(
    BoundaryDescriptor boundary,
    Object error,
    StackTrace stackTrace,
  ) {
    if (isAborted() || hasFatalError) {
      return null;
    }
    if (onBoundaryFallback == null) {
      triggerFatalAbort(error, stackTrace);
      return null;
    }
    final RenderState fallbackState;
    try {
      fallbackState = capturedZone.run(
        () => onBoundaryFallback(boundary, error, stackTrace),
      );
    } catch (fallbackError, fallbackStack) {
      triggerFatalAbort(fallbackError, fallbackStack);
      return null;
    }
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

  Future<_ResolvedCommit?> settleResolutionPreCommit(
    BoundaryDescriptor boundary,
    BoundaryResolution resolution,
    Stopwatch? watch,
  ) async {
    try {
      switch (resolution) {
        case InlineBoundaryResolution(:final state):
          final resolved = state is RenderState
              ? state
              : await _raceWithTimeoutAndAbort<RenderState>(
                  state,
                  timeout: remainingBudget(watch),
                  abortFuture: abortCompleter.future,
                );
          return _ResolvedCommit.withState(resolved);

        case InlineCurrentBoundaryResolution():
          return const _ResolvedCommit.current();

        case DeferBoundaryResolution(:final state):
          final resolved = await _raceWithTimeoutAndAbort<RenderState>(
            state,
            timeout: remainingBudget(watch),
            abortFuture: abortCompleter.future,
          );
          return _ResolvedCommit.withState(resolved);

        case DeferCurrentBoundaryResolution(:final ready):
          if (ready != null) {
            await _raceWithTimeoutAndAbort<void>(
              ready,
              timeout: remainingBudget(watch),
              abortFuture: abortCompleter.future,
            );
          }
          return const _ResolvedCommit.current();

        case UpdatableBoundaryResolution(:final initialState, :final updates):
          final resolved = initialState is RenderState
              ? initialState
              : await _raceWithTimeoutAndAbort<RenderState>(
                  initialState,
                  timeout: remainingBudget(watch),
                  abortFuture: abortCompleter.future,
                );
          return _ResolvedCommit.withState(resolved, updates: updates);

        case UpdatableCurrentBoundaryResolution(:final updates, :final ready):
          if (ready != null) {
            await _raceWithTimeoutAndAbort<void>(
              ready,
              timeout: remainingBudget(watch),
              abortFuture: abortCompleter.future,
            );
          }
          return _ResolvedCommit.current(updates: updates);
      }
    } on _StreamAbortedSignal {
      return null;
    } catch (error, stackTrace) {
      final fallback = recoverPreCommitFailure(boundary, error, stackTrace);
      if (fallback == null) {
        return null;
      }
      return _ResolvedCommit.withState(fallback);
    }
  }

  void attachUpdatesSubscription(
    WebUIStreamSessionHandle activeSession,
    int instanceId,
    Stream<RenderState> updates,
    _ActiveUpdatesHandle handle,
  ) {
    if (isAborted() || hasFatalError || !activeUpdateHandles.contains(handle)) {
      activeUpdateHandles.remove(handle);
      handle.completeDone();
      return;
    }

    capturedZone.run(() {
      Future<void>? syncInitialTurn;
      try {
        handle.listen(
          updates,
          onData: (patch) {
            if (isAborted() || hasFatalError) {
              return;
            }
            final turnFuture = lock.synchronized(() async {
              if (isAborted() || hasFatalError || activeSession.isClosed) {
                return;
              }
              await waitIfPaused();
              if (isAborted() || hasFatalError || activeSession.isClosed) {
                return;
              }
              final Uint8List patchBytes;
              try {
                patchBytes = activeSession.update(instanceId, patch);
              } catch (error, stackTrace) {
                triggerFatalAbort(error, stackTrace);
                return;
              }
              await emitChunk(patchBytes);
            });
            handle.pauseForTurn(
              turnFuture,
              onBeforeAttach: (turn) {
                syncInitialTurn = turn;
              },
            );
          },
          onError: (Object error, StackTrace stackTrace) {
            activeUpdateHandles.remove(handle);
            handle.detachCompleted();
            triggerFatalAbort(error, stackTrace);
          },
          onDone: () {
            unawaited(
              lock.synchronized(() async {
                activeUpdateHandles.remove(handle);
                handle.detachCompleted();
                notifyPhase2();
              }),
            );
          },
          isControllerPaused: () => resumeCompleter != null,
        );
        if (syncInitialTurn != null) {
          handle.pauseForTurn(syncInitialTurn!, onBeforeAttach: (_) {});
        }
      } catch (error, stackTrace) {
        activeUpdateHandles.remove(handle);
        handle.detachCompleted();
        triggerFatalAbort(error, stackTrace);
      }
    });
  }

  Future<({bool ok, bool stepDone, _ActiveUpdatesHandle? updatesHandle})>
  commitBoundaryLocked(
    WebUIStreamSessionHandle activeSession,
    BoundaryDescriptor boundary,
    _ResolvedCommit commit,
  ) => lock.synchronized(() async {
    if (isAborted() || hasFatalError || activeSession.isClosed) {
      return (ok: false, stepDone: false, updatesHandle: null);
    }
    await waitIfPaused();
    if (isAborted() || hasFatalError || activeSession.isClosed) {
      return (ok: false, stepDone: false, updatesHandle: null);
    }

    var mode = BoundaryMode.finalMode;
    var downgradedAtCap = false;
    if (commit.updates != null) {
      if (committedUpdatableCount < _maxUpdatableBoundariesCap) {
        mode = BoundaryMode.updatable;
      } else {
        downgradedAtCap = true;
      }
    }

    final WebUIStreamingStep resumedStep;
    try {
      resumedStep = commit.useCurrent
          ? activeSession.resumeCurrent(boundary.instanceId, mode: mode)
          : activeSession.resume(
              boundary.instanceId,
              commit.state!,
              mode: mode,
            );
    } catch (error, stackTrace) {
      triggerFatalAbort(error, stackTrace);
      return (ok: false, stepDone: false, updatesHandle: null);
    }

    if (mode == BoundaryMode.updatable) {
      committedUpdatableCount++;
    } else if (downgradedAtCap) {
      emitDiagnostic(
        WebUIUpdatableCapDowngradedDiagnostic(
          entryId: effectiveEntryId,
          requestPath: resolvedPath,
          boundary: boundary,
          cap: _maxUpdatableBoundariesCap,
        ),
      );
    }

    _ActiveUpdatesHandle? handle;
    if (mode == BoundaryMode.updatable && commit.updates != null) {
      handle = _ActiveUpdatesHandle();
      activeUpdateHandles.add(handle);
      attachUpdatesSubscription(
        activeSession,
        boundary.instanceId,
        commit.updates!,
        handle,
      );
      if (hasFatalError || isAborted()) {
        return (ok: false, stepDone: false, updatesHandle: null);
      }
    }

    if (!await emitChunk(resumedStep.bytes)) {
      if (handle != null) {
        final cancelFuture = handle.cancel();
        activeUpdateHandles.remove(handle);
        if (cancelFuture != null) {
          unawaited(cancelFuture);
        }
      }
      return (ok: false, stepDone: false, updatesHandle: null);
    }

    return (ok: true, stepDone: resumedStep.done, updatesHandle: handle);
  });

  Future<WebUIStreamingStep?> advanceCursorLocked(
    WebUIStreamSessionHandle activeSession,
  ) => lock.synchronized(() async {
    if (isAborted() || hasFatalError || activeSession.isClosed) {
      return null;
    }
    await waitIfPaused();
    if (isAborted() || hasFatalError || activeSession.isClosed) {
      return null;
    }

    final WebUIStreamingStep nextStep;
    try {
      nextStep = activeSession.advance();
    } catch (error, stackTrace) {
      triggerFatalAbort(error, stackTrace);
      return null;
    }

    if (!await emitChunk(nextStep.bytes)) {
      return null;
    }
    return nextStep;
  });

  Future<void> pump() async {
    try {
      if (renderer.isClosed) {
        throw StateError('WebUIRenderer is closed.');
      }
      await waitIfPaused();
      if (isAborted() || hasFatalError) {
        return;
      }

      final activeSession = sessionOpener(renderOptions);
      session = activeSession;

      var step = activeSession.start(initialState);
      if (!await emitChunk(step.bytes)) {
        return;
      }

      // Phase 1: Walk document shell cursor across discovered boundaries.
      while (step.boundary != null) {
        final boundary = step.boundary!;
        await waitIfPaused();
        if (isAborted() || hasFatalError) {
          return;
        }

        final watch = resolveTimeout == null ? null : (Stopwatch()..start());
        BoundaryResolution resolution;
        try {
          final rawOutcome = onBoundary(boundary);
          if (rawOutcome is BoundaryResolution) {
            resolution = rawOutcome;
          } else {
            resolution = await _raceWithTimeoutAndAbort<BoundaryResolution>(
              rawOutcome,
              timeout: remainingBudget(watch),
              abortFuture: abortCompleter.future,
              onLateValue: _ignoreResolutionFutures,
            );
          }
        } on _StreamAbortedSignal {
          return;
        } catch (error, stackTrace) {
          final fallback = recoverPreCommitFailure(boundary, error, stackTrace);
          if (fallback == null) {
            return;
          }
          resolution = InlineBoundaryResolution(fallback);
        }

        if (isAborted() || hasFatalError) {
          _ignoreResolutionFutures(resolution);
          return;
        }

        final shouldDefer =
            boundary.deferrable &&
            switch (resolution) {
              InlineBoundaryResolution() ||
              InlineCurrentBoundaryResolution() => false,
              DeferBoundaryResolution() ||
              DeferCurrentBoundaryResolution() => true,
              UpdatableBoundaryResolution(:final defer) => defer,
              UpdatableCurrentBoundaryResolution(:final defer) => defer,
            };

        if (!shouldDefer) {
          final commit = await settleResolutionPreCommit(
            boundary,
            resolution,
            watch,
          );
          if (commit == null || isAborted() || hasFatalError) {
            return;
          }

          final committed = await commitBoundaryLocked(
            activeSession,
            boundary,
            commit,
          );
          if (!committed.ok) {
            return;
          }

          final inlineHandle = committed.updatesHandle;
          if (inlineHandle != null) {
            await inlineHandle.done.future;
            if (isAborted() || hasFatalError) {
              return;
            }
          }

          if (committed.stepDone) {
            step = WebUIStreamingStep(bytes: Uint8List(0), done: true);
            break;
          }

          final nextStep = await advanceCursorLocked(activeSession);
          if (nextStep == null) {
            return;
          }
          step = nextStep;
        } else {
          // Attach completion/error capture and remaining resolveTimeout budget
          // immediately before calling session.advance().
          unawaited(
            settleResolutionPreCommit(boundary, resolution, watch).then((
              commit,
            ) {
              if (commit == null || isAborted() || hasFatalError) {
                return;
              }
              readyDeferred.add(_ReadyDeferredItem(boundary, commit));
              notifyPhase2();
            }),
          );

          final nextStep = await advanceCursorLocked(activeSession);
          if (nextStep == null) {
            return;
          }
          step = nextStep;
        }
      }

      if (isAborted() || hasFatalError) {
        return;
      }

      // Zero-boundary or all-inline templates finish Phase 1 with done == true.
      if (step.done) {
        isCompletedNormally = true;
        return;
      }

      // Phase 2 (at_body_end): Commit deferred boundaries in completion order
      // and multiplex concurrent `updates` streams until all work completes.
      while (!isAborted() && !hasFatalError) {
        while (readyDeferred.isNotEmpty && !isAborted() && !hasFatalError) {
          final item = readyDeferred.removeFirst();
          final committed = await commitBoundaryLocked(
            activeSession,
            item.boundary,
            item.commit,
          );
          if (!committed.ok) {
            return;
          }
        }

        if (isAborted() || hasFatalError) {
          return;
        }

        final waiter = await lock.synchronized(() async {
          if (isAborted() || hasFatalError || activeSession.isClosed) {
            return null;
          }
          if (readyDeferred.isNotEmpty) {
            return Completer<void>()..complete();
          }
          if (activeSession.deferredCount > 0 ||
              activeUpdateHandles.isNotEmpty) {
            final nextSignal = Completer<void>();
            phase2Signal = nextSignal;
            return nextSignal;
          }

          await waitIfPaused();
          if (isAborted() || hasFatalError || activeSession.isClosed) {
            return null;
          }
          final WebUIStreamingStep terminalStep;
          try {
            terminalStep = activeSession.advance();
          } catch (error, stackTrace) {
            triggerFatalAbort(error, stackTrace);
            return null;
          }
          if (!await emitChunk(terminalStep.bytes)) {
            return null;
          }
          isCompletedNormally = true;
          return null;
        });

        if (waiter == null) {
          return;
        }
        await waiter.future;
      }
    } on _StreamAbortedSignal {
      // Unwound cleanly after client disconnect or write-stall timeout.
    } catch (error, stackTrace) {
      triggerFatalAbort(error, stackTrace);
    } finally {
      if (!abortCompleter.isCompleted) {
        abortCompleter.complete();
      }
      final cancelFuture = cancelAllUpdateHandles();
      if (cancelFuture != null) {
        unawaited(cancelFuture);
      }
      session?.close();
      notifyPhase2();
      if (!isAborted() && !hasFatalError && !controller.isClosed) {
        await Future.any<void>(<Future<void>>[
          controller.close(),
          streamDoneCompleter.future,
        ]);
      } else if (!controller.isClosed) {
        unawaited(controller.close());
      }
      pauseTimer?.cancel();
      pauseTimer = null;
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
      if (isAborted() || hasFatalError || streamDoneCompleter.isCompleted) {
        return;
      }
      resumeCompleter ??= Completer<void>();
      for (final handle in activeUpdateHandles) {
        handle.pauseForController();
      }
      pauseTimer ??= capturedZone.run(
        () => Timer(effectiveMaxPause, () {
          pauseTimer = null;
          if (isAborted() || hasFatalError || streamDoneCompleter.isCompleted) {
            return;
          }
          isWriteStallAborted = true;
          if (!abortCompleter.isCompleted) {
            abortCompleter.complete();
          }
          final cancelFuture = cancelAllUpdateHandles();
          if (cancelFuture != null) {
            unawaited(cancelFuture);
          }
          session?.close();
          wakePausedWaiters();
          notifyPhase2();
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
      if (!isAborted() && !hasFatalError) {
        for (final handle in activeUpdateHandles) {
          handle.resumeFromController();
        }
      }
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
      if (!abortCompleter.isCompleted) {
        abortCompleter.complete();
      }
      final cancelFuture = cancelAllUpdateHandles();
      session?.close();
      wakePausedWaiters();
      notifyPhase2();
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

void _ignoreResolutionFutures(BoundaryResolution resolution) {
  switch (resolution) {
    case InlineBoundaryResolution(:final state):
      if (state is Future<RenderState>) {
        state.ignore();
      }
    case InlineCurrentBoundaryResolution():
      break;
    case DeferBoundaryResolution(:final state):
      state.ignore();
    case DeferCurrentBoundaryResolution(:final ready):
      ready?.ignore();
    case UpdatableBoundaryResolution(:final initialState):
      if (initialState is Future<RenderState>) {
        initialState.ignore();
      }
    case UpdatableCurrentBoundaryResolution(:final ready):
      ready?.ignore();
  }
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
  void Function(T value)? onLateValue,
}) {
  // Null out `pending` upon first settlement so the listener retained on
  // `abortFuture` for the remainder of the stream does not pin earlier
  // boundaries' `Completer`s or resolved `RenderState` payloads in memory.
  Completer<T>? pending = Completer<T>();
  final resultFuture = pending.future;
  Timer? timer;

  void finishWithValue(T value) {
    timer?.cancel();
    timer = null;
    final active = pending;
    if (active != null) {
      pending = null;
      active.complete(value);
    } else {
      onLateValue?.call(value);
    }
  }

  void finishWithError(Object error, StackTrace stackTrace) {
    timer?.cancel();
    timer = null;
    final active = pending;
    if (active != null) {
      pending = null;
      active.completeError(error, stackTrace);
    }
  }

  work.then(finishWithValue, onError: finishWithError);

  if (timeout != null) {
    timer = Timer(timeout, () {
      timer = null;
      final active = pending;
      if (active != null) {
        pending = null;
        active.completeError(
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
    timer = null;
    final active = pending;
    if (active != null) {
      pending = null;
      active.completeError(const _StreamAbortedSignal(), StackTrace.empty);
    }
  });

  return resultFuture;
}

Future<void> _yieldToEventQueue() {
  final completer = Completer<void>();
  Timer.run(completer.complete);
  return completer.future;
}
