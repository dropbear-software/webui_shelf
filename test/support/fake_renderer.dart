import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:microsoft_webui/microsoft_webui.dart';
// ignore: implementation_imports
import 'package:microsoft_webui/src/state.dart' show prepareRenderStateUtf8;
import 'package:webui_shelf/src/streaming.dart'
    show WebUIStreamSessionHandle, WebUIStreamSessionOpener;

/// Recorded buffered `renderBytes` call on [FakeWebUIRenderer].
final class RecordedRenderCall {
  /// Creates a [RecordedRenderCall].
  const RecordedRenderCall({required this.stateJson, required this.options});

  /// Decoded UTF-8 JSON string passed to `renderBytes`.
  final String stateJson;

  /// Per-request [RenderOptions] forwarded to `renderBytes`.
  final RenderOptions options;
}

/// Recorded `renderPartialBytes` call on [FakeWebUIRenderer].
final class RecordedPartialCall {
  /// Creates a [RecordedPartialCall].
  const RecordedPartialCall({
    required this.stateJson,
    required this.entryId,
    required this.requestPath,
    required this.inventoryHex,
  });

  /// Decoded UTF-8 JSON string passed to `renderPartialBytes`.
  final String stateJson;

  /// Target HTML entry document identifier.
  final String entryId;

  /// Target request pathname.
  final String requestPath;

  /// Client inventory hex bitmask.
  final String inventoryHex;
}

/// Recorded `renderComponentTemplatesBytes` call on [FakeWebUIRenderer].
final class RecordedTemplatesCall {
  /// Creates a [RecordedTemplatesCall].
  const RecordedTemplatesCall({
    required this.componentTags,
    required this.inventoryHex,
  });

  /// Requested custom-element tag list.
  final List<String> componentTags;

  /// Client inventory hex bitmask.
  final String inventoryHex;
}

/// Deterministic in-memory [WebUIRenderer] double for unit tests.
final class FakeWebUIRenderer implements WebUIRenderer {
  /// Creates a [FakeWebUIRenderer] with optional scripted [boundaries].
  FakeWebUIRenderer({
    this.plugin = const HydrationPlugin.webui(),
    List<BoundaryDescriptor>? boundaries,
  }) : scriptedBoundaries =
           boundaries ??
           const <BoundaryDescriptor>[
             BoundaryDescriptor(
               instanceId: 1,
               declarationId: 0,
               owner: 'stream-page',
               name: 'summary',
               key: NoBoundaryKey(),
             ),
           ];

  @override
  final HydrationPlugin plugin;

  /// Scripted `<boundary>` descriptors emitted sequentially during streaming.
  List<BoundaryDescriptor> scriptedBoundaries;

  /// Optional exception thrown when `streamBytes` is invoked inside `onListen`.
  Object? throwOnStreamBytesInit;

  /// Optional exception thrown when resuming a specific `instanceId` in
  /// [streamBytes] or [FakeStreamingSession.resume].
  Map<int, Object> throwOnResumeByInstanceId = <int, Object>{};

  /// Optional exception thrown when calling [FakeStreamingSession.update].
  Object? throwOnSessionUpdate;

  /// Optional exception thrown when calling [FakeStreamingSession.start].
  Object? throwOnSessionStart;

  /// Recorded buffered `renderBytes` calls.
  final List<RecordedRenderCall> renderCalls = <RecordedRenderCall>[];

  /// Recorded `renderPartialBytes` calls.
  final List<RecordedPartialCall> partialCalls = <RecordedPartialCall>[];

  /// Recorded `renderComponentTemplatesBytes` calls.
  final List<RecordedTemplatesCall> templatesCalls = <RecordedTemplatesCall>[];

  /// Total number of streaming sessions opened (`onListen` invocations).
  int openStreamCalls = 0;

  /// Number of currently open streaming sessions not yet closed/cancelled.
  int activeOpenSessions = 0;

  /// All [FakeStreamingSession] instances created by [sessionOpener].
  final List<FakeStreamingSession> createdSessions = <FakeStreamingSession>[];

  bool _isClosed = false;

  @override
  bool get isClosed => _isClosed;

  /// Returns a [WebUIStreamSessionOpener] wired to this fake renderer's
  /// counters and scripted boundaries for `createWebUIDeliveryForTesting`.
  WebUIStreamSessionOpener get sessionOpener => (RenderOptions options) {
    if (_isClosed) {
      throw StateError('WebUIRenderer is closed.');
    }
    openStreamCalls++;
    activeOpenSessions++;
    final session = FakeStreamingSession(
      owner: this,
      options: options,
      boundaries: List<BoundaryDescriptor>.of(scriptedBoundaries),
    );
    createdSessions.add(session);
    return session;
  };

  @override
  List<String> readTokens() {
    _ensureOpen();
    return const <String>['--brand-primary'];
  }

  @override
  Uint8List renderBytes(
    RenderState state, {
    RenderOptions options = const RenderOptions(),
  }) {
    _ensureOpen();
    final stateJson = _decodeStateJson(state);
    renderCalls.add(RecordedRenderCall(stateJson: stateJson, options: options));
    final nonceAttr = options.nonce == null ? '' : ' nonce="${options.nonce}"';
    final html =
        '<!doctype html><html><head>'
        '<script id="webui-data" type="application/json"$nonceAttr>'
        '$stateJson</script></head>'
        '<body data-entry="${options.entryId}" '
        'data-path="${options.requestPath}">ok</body></html>';
    return utf8.encode(html);
  }

  @override
  String renderHtml(
    RenderState state, {
    RenderOptions options = const RenderOptions(),
  }) => utf8.decode(renderBytes(state, options: options));

  @override
  Uint8List renderPartialBytes(
    RenderState state, {
    String entryId = 'index.html',
    required String requestPath,
    String inventoryHex = '',
  }) {
    _ensureOpen();
    final stateJson = _decodeStateJson(state);
    partialCalls.add(
      RecordedPartialCall(
        stateJson: stateJson,
        entryId: entryId,
        requestPath: requestPath,
        inventoryHex: inventoryHex,
      ),
    );
    final payload = <String, Object?>{
      'state': jsonDecode(stateJson),
      'templates': const <String, String>{},
      'componentStyles': const <String, String>{},
      'inventory': inventoryHex.isEmpty ? '01' : inventoryHex,
      'path': requestPath,
      'chain': <String>[requestPath],
    };
    return utf8.encode(jsonEncode(payload));
  }

  @override
  Uint8List renderComponentTemplatesBytes(
    List<String> componentTags, {
    String inventoryHex = '',
  }) {
    _ensureOpen();
    templatesCalls.add(
      RecordedTemplatesCall(
        componentTags: List<String>.unmodifiable(componentTags),
        inventoryHex: inventoryHex,
      ),
    );
    final payload = <String, Object?>{
      'templates': <String, String>{
        for (final tag in componentTags) tag: '<template id="$tag"></template>',
      },
      'inventory': inventoryHex.isEmpty ? '03' : inventoryHex,
    };
    return utf8.encode(jsonEncode(payload));
  }

  @override
  WebUIStreamingSession openStream({
    RenderOptions options = const RenderOptions(),
  }) {
    throw UnsupportedError(
      'WebUIStreamingSession is a final native class; use sessionOpener via '
      'createWebUIDeliveryForTesting for Tier 2 unit tests.',
    );
  }

  @override
  Stream<Uint8List> streamBytes(
    RenderState initialState, {
    RenderOptions options = const RenderOptions(),
    required BoundaryResolver onBoundary,
  }) {
    _ensureOpen();
    final initError = throwOnStreamBytesInit;
    if (initError != null) {
      if (initError is Error) {
        throw initError;
      }
      throw initError;
    }

    late final StreamController<Uint8List> controller;
    Completer<void>? resumeCompleter;
    final cancelCompleter = Completer<void>();
    var isCancelled = false;
    var sessionOpened = false;

    void closeSessionAccounting() {
      if (sessionOpened) {
        sessionOpened = false;
        activeOpenSessions--;
      }
    }

    Future<void> waitIfPaused() async {
      while (!isCancelled && resumeCompleter != null) {
        await resumeCompleter!.future;
      }
    }

    Future<bool> emit(String chunk) async {
      if (isCancelled) {
        return false;
      }
      controller.add(utf8.encode(chunk));
      final yieldCompleter = Completer<void>();
      Timer.run(yieldCompleter.complete);
      await yieldCompleter.future;
      return !isCancelled;
    }

    Future<void> pump() async {
      try {
        _ensureOpen();
        await waitIfPaused();
        if (isCancelled) {
          return;
        }
        openStreamCalls++;
        activeOpenSessions++;
        sessionOpened = true;

        final initJson = _decodeStateJson(initialState);
        final nonceAttr = options.nonce == null
            ? ''
            : ' nonce="${options.nonce}"';
        if (!await emit(
          '<!doctype html><html><head><meta name="webui-nonce"$nonceAttr></head>'
          '<body data-path="${options.requestPath}" data-init=\'$initJson\'>',
        )) {
          return;
        }

        final boundaries = List<BoundaryDescriptor>.of(scriptedBoundaries);
        for (final boundary in boundaries) {
          await waitIfPaused();
          if (isCancelled) {
            return;
          }

          final outcome = onBoundary(boundary);
          final RenderState resolved;
          if (outcome is RenderState) {
            resolved = outcome;
          } else {
            final winner = await Future.any<Object?>(<Future<Object?>>[
              outcome,
              cancelCompleter.future.then((_) => null),
            ]);
            if (isCancelled || winner == null) {
              outcome.ignore();
              return;
            }
            resolved = winner as RenderState;
          }

          await waitIfPaused();
          if (isCancelled) {
            return;
          }

          final injectedError = throwOnResumeByInstanceId[boundary.instanceId];
          if (injectedError != null) {
            throw injectedError;
          }

          final boundaryJson = _decodeStateJson(resolved);
          if (!await emit(
            '<div data-boundary="${boundary.name}" '
            'data-id="${boundary.instanceId}">$boundaryJson</div>',
          )) {
            return;
          }
        }

        await waitIfPaused();
        if (isCancelled) {
          return;
        }
        await emit('</body></html><!-- [1,4,0,{}] -->');
      } catch (error, stackTrace) {
        closeSessionAccounting();
        if (!isCancelled) {
          controller.addError(error, stackTrace);
        }
      } finally {
        closeSessionAccounting();
        if (!cancelCompleter.isCompleted) {
          cancelCompleter.complete();
        }
        if (!isCancelled) {
          await controller.close();
        } else if (!controller.isClosed) {
          unawaited(controller.close());
        }
      }
    }

    controller = StreamController<Uint8List>(
      onListen: () {
        unawaited(pump());
      },
      onPause: () {
        resumeCompleter ??= Completer<void>();
      },
      onResume: () {
        final pending = resumeCompleter;
        resumeCompleter = null;
        if (pending != null && !pending.isCompleted) {
          pending.complete();
        }
      },
      onCancel: () {
        isCancelled = true;
        closeSessionAccounting();
        if (!cancelCompleter.isCompleted) {
          cancelCompleter.complete();
        }
        final pending = resumeCompleter;
        resumeCompleter = null;
        if (pending != null && !pending.isCompleted) {
          pending.complete();
        }
      },
    );

    return controller.stream;
  }

  @override
  void close() {
    _isClosed = true;
  }

  void _ensureOpen() {
    if (_isClosed) {
      throw StateError('WebUIRenderer is closed.');
    }
  }
}

/// Deterministic in-memory [WebUIStreamSessionHandle] double mimicking Rust
/// `SessionCore` state transitions (`start`, `resume`, `update`, `advance`,
/// `close`, and 128-updatable-occurrence enforcement).
final class FakeStreamingSession implements WebUIStreamSessionHandle {
  /// Creates a [FakeStreamingSession].
  FakeStreamingSession({
    required this.owner,
    required this.options,
    required this.boundaries,
  });

  /// Parent [FakeWebUIRenderer] tracking open session counts.
  final FakeWebUIRenderer owner;

  /// Render options passed when opening this session.
  final RenderOptions options;

  /// Scripted boundaries traversed by this session.
  final List<BoundaryDescriptor> boundaries;
  final Set<int> _updatableIds = <int>{};

  /// Recorded `(instanceId, mode)` tuples passed to [resume].
  final List<(int, BoundaryMode)> resumeCalls = <(int, BoundaryMode)>[];

  /// Recorded `(instanceId, patchJson)` tuples passed to [update].
  final List<(int, String)> updateCalls = <(int, String)>[];

  bool _isClosed = false;
  bool _started = false;
  bool _done = false;
  bool _failed = false;
  bool _awaitingAdvance = false;
  int _nextIndex = 0;
  BoundaryDescriptor? _currentPending;

  @override
  bool get isClosed => _isClosed;

  @override
  WebUIStreamingStep start(RenderState initialState) {
    _checkUsable('start');
    if (_started) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_start',
        message: 'session already started',
      );
    }
    _started = true;
    final startError = owner.throwOnSessionStart;
    if (startError != null) {
      _failed = true;
      throw startError;
    }

    final initJson = _decodeStateJson(initialState);
    final nonceAttr = options.nonce == null ? '' : ' nonce="${options.nonce}"';
    if (boundaries.isEmpty) {
      _done = true;
      return WebUIStreamingStep(
        bytes: utf8.encode(
          '<!doctype html><html><head><meta name="webui-nonce"$nonceAttr></head>'
          '<body data-init=\'$initJson\'></body></html><!-- [0,4,0,{}] -->',
        ),
        done: true,
      );
    }

    final first = boundaries[_nextIndex++];
    _currentPending = first;
    return WebUIStreamingStep(
      bytes: utf8.encode(
        '<!doctype html><html><head><meta name="webui-nonce"$nonceAttr></head>'
        '<body data-path="${options.requestPath}" data-init=\'$initJson\'>',
      ),
      done: false,
      boundary: first,
    );
  }

  @override
  WebUIStreamingStep resume(
    int boundaryInstanceId,
    RenderState state, {
    BoundaryMode mode = BoundaryMode.finalMode,
  }) {
    _checkUsable('resume');
    final pending = _currentPending;
    if (!_started ||
        _done ||
        _awaitingAdvance ||
        pending == null ||
        pending.instanceId != boundaryInstanceId) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_resume',
        message: 'invalid resume state or boundary instance id',
      );
    }

    final injected = owner.throwOnResumeByInstanceId[boundaryInstanceId];
    if (injected != null) {
      _failed = true;
      throw injected;
    }

    if (mode == BoundaryMode.updatable) {
      if (_updatableIds.length >= 128) {
        throw const WebUIException(
          operation: 'webui_streaming_session_resume',
          message: 'maximum 128 updatable boundary occurrences exceeded',
        );
      }
      _updatableIds.add(boundaryInstanceId);
    }

    final stateJson = _decodeStateJson(state);
    resumeCalls.add((boundaryInstanceId, mode));
    _currentPending = null;
    _awaitingAdvance = true;

    return WebUIStreamingStep(
      bytes: utf8.encode(
        '<div data-boundary="${pending.name}" '
        'data-id="$boundaryInstanceId" '
        'data-mode="${mode.name}">$stateJson</div>',
      ),
      done: false,
    );
  }

  @override
  WebUIStreamingStep advance() {
    _checkUsable('advance');
    if (!_started || _done || !_awaitingAdvance || _currentPending != null) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_advance',
        message: 'session is not awaiting advance',
      );
    }
    _awaitingAdvance = false;

    if (_nextIndex < boundaries.length) {
      final next = boundaries[_nextIndex++];
      _currentPending = next;
      return WebUIStreamingStep(
        bytes: utf8.encode('<!-- next:${next.name} -->'),
        done: false,
        boundary: next,
      );
    }

    _done = true;
    return WebUIStreamingStep(
      bytes: utf8.encode('</body></html><!-- [99,4,0,{}] -->'),
      done: true,
    );
  }

  @override
  Uint8List update(int boundaryInstanceId, RenderState state) {
    _checkUsable('update');
    if (_done) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'the streaming response has already completed',
      );
    }
    if (!_updatableIds.contains(boundaryInstanceId)) {
      _failed = true;
      throw const WebUIException(
        operation: 'webui_streaming_session_update',
        message: 'boundary instance is not updatable',
      );
    }
    final injected = owner.throwOnSessionUpdate;
    if (injected != null) {
      _failed = true;
      throw injected;
    }

    final patchJson = _decodeStateJson(state);
    updateCalls.add((boundaryInstanceId, patchJson));
    return utf8.encode(
      '<script type="webui/patch" data-target="$boundaryInstanceId">'
      '$patchJson</script>',
    );
  }

  @override
  void close() {
    if (_isClosed) {
      return;
    }
    _isClosed = true;
    owner.activeOpenSessions--;
  }

  void _checkUsable(String op) {
    if (_isClosed) {
      throw StateError('FakeStreamingSession is closed ($op).');
    }
    if (_failed) {
      throw WebUIException(
        operation: 'webui_streaming_session_$op',
        message: 'streaming session previously failed',
      );
    }
  }
}

String _decodeStateJson(RenderState state) {
  final prepared = prepareRenderStateUtf8(state);
  if (prepared.validateNulOnCopy && prepared.bytes.contains(0)) {
    throw ArgumentError.value(
      prepared.bytes,
      'utf8Json',
      'Must not contain interior NUL bytes.',
    );
  }
  return utf8.decode(prepared.bytes);
}
