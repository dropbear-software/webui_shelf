import 'package:microsoft_webui/microsoft_webui.dart' show BoundaryDescriptor;

/// Callback invoked when a progressive HTML stream encounters a notable
/// post-header outcome after `HTTP 200 OK` headers have been committed.
typedef WebUIStreamDiagnosticCallback = void Function(
  WebUIStreamDiagnostic diagnostic,
);

/// Post-header streaming outcome emitted by `WebUIDelivery.streamHtml`.
///
/// Standard Shelf response middleware observes `HTTP 200 OK` immediately when a
/// streaming response returns, before deferred `<boundary>` rendering begins.
/// Subtypes of [WebUIStreamDiagnostic] report post-header fallbacks, protocol
/// cap downgrades, write-stall evictions, client disconnects, and mid-stream
/// truncations out of band.
sealed class WebUIStreamDiagnostic {
  /// Creates a [WebUIStreamDiagnostic] for [entryId] and [requestPath].
  const WebUIStreamDiagnostic({
    required this.entryId,
    required this.requestPath,
  });

  /// Compiled HTML entry document inside `protocol.bin`.
  final String entryId;

  /// Normalized request pathname passed to `libwebui_ffi`.
  final String requestPath;
}

/// Indicates that a `<boundary>` resolver failed or timed out and was recovered
/// using a fallback `RenderState` in final mode.
final class WebUIBoundaryFallbackDiagnostic extends WebUIStreamDiagnostic {
  /// Creates a [WebUIBoundaryFallbackDiagnostic] recording [boundary] fallback
  /// recovery after [error].
  const WebUIBoundaryFallbackDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.boundary,
    required this.error,
    required this.stackTrace,
  });

  /// Suspended `<boundary>` slot recovered by the fallback callback.
  final BoundaryDescriptor boundary;

  /// Error or `TimeoutException` thrown while resolving [boundary].
  final Object error;

  /// Stack trace associated with [error].
  final StackTrace stackTrace;
}

/// Indicates that an updatable `<boundary>` (`BoundaryResolution.updatable` or
/// `BoundaryResolution.updatableCurrent`) exceeded WebUI's per-session
/// updatable limit ([cap], `128`) and was automatically committed in final mode.
final class WebUIUpdatableCapDowngradedDiagnostic
    extends WebUIStreamDiagnostic {
  /// Creates a [WebUIUpdatableCapDowngradedDiagnostic] for [boundary].
  const WebUIUpdatableCapDowngradedDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.boundary,
    this.cap = 128,
  });

  /// Suspended `<boundary>` occurrence downgraded to final mode.
  final BoundaryDescriptor boundary;

  /// Protocol maximum number of updatable `<boundary>` occurrences (`128`).
  final int cap;
}

/// Indicates that a downstream consumer paused stream delivery for longer than
/// [maxPauseDuration] and the session was aborted to reclaim server resources.
final class WebUIWriteStallTimeoutDiagnostic extends WebUIStreamDiagnostic {
  /// Creates a [WebUIWriteStallTimeoutDiagnostic] for [maxPauseDuration].
  const WebUIWriteStallTimeoutDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.maxPauseDuration,
  });

  /// Maximum tolerated pause duration before evicting the stalled stream.
  final Duration maxPauseDuration;
}

/// Indicates that the HTTP client cancelled or closed the response stream
/// before WebUI emitted its terminal completion record.
final class WebUIClientDisconnectedDiagnostic extends WebUIStreamDiagnostic {
  /// Creates a [WebUIClientDisconnectedDiagnostic].
  const WebUIClientDisconnectedDiagnostic({
    required super.entryId,
    required super.requestPath,
  });
}

/// Indicates that an unrecovered error occurred after `HTTP 200 OK` headers
/// flushed, closing the response stream cleanly at the last semantic boundary.
final class WebUIFatalTruncationDiagnostic extends WebUIStreamDiagnostic {
  /// Creates a [WebUIFatalTruncationDiagnostic] capturing [error] and
  /// [stackTrace].
  const WebUIFatalTruncationDiagnostic({
    required super.entryId,
    required super.requestPath,
    required this.error,
    required this.stackTrace,
  });

  /// Unrecovered exception or premature-completion error that aborted the
  /// stream.
  final Object error;

  /// Stack trace associated with [error].
  final StackTrace stackTrace;
}
