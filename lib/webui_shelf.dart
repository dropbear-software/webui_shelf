/// Shelf HTTP delivery, client-router partial negotiation, CSP3 nonce
/// middleware, and progressive `<boundary>` HTML streaming for Microsoft WebUI.
library;

export 'package:microsoft_webui/microsoft_webui.dart'
    show
        BoundaryDescriptor,
        BoundaryKey,
        HydrationPlugin,
        NoBoundaryKey,
        NumberBoundaryKey,
        RenderState,
        StringBoundaryKey,
        WebUIDocumentInjection,
        WebUIException,
        WebUIRenderer,
        webuiSdkVersion;

export 'src/asset_policy.dart' show isImmutableWebUIAsset;
export 'src/concurrency.dart' show WebUIStreamLimiter;
export 'src/csp.dart'
    show
        WebUICspConfig,
        generateWebUICspNonce,
        validateWebUICspNonce,
        webuiCspMiddleware,
        webuiCspNonceOf,
        withWebUICspNonce;
export 'src/delivery.dart' show WebUIDelivery;
export 'src/diagnostics.dart'
    show
        WebUIBoundaryFallbackDiagnostic,
        WebUIClientDisconnectedDiagnostic,
        WebUIFatalTruncationDiagnostic,
        WebUIStreamDiagnostic,
        WebUIStreamDiagnosticCallback,
        WebUIUpdatableCapDowngradedDiagnostic,
        WebUIWriteStallTimeoutDiagnostic;
export 'src/headers.dart'
    show
        mergeVaryHeader,
        webuiBuildHeader,
        webuiDeliveryRequestHeaders,
        webuiHtmlContentType,
        webuiImmutableCacheControl,
        webuiInventoryHeader,
        webuiJsonContentType,
        webuiNoStoreCacheControl,
        webuiRevalidateCacheControl,
        webuiStyleInventoryHeader;
export 'src/negotiation.dart' show acceptsWebUIPartial;
export 'src/streaming.dart'
    show
        BoundaryResolution,
        DeferBoundaryResolution,
        DeferCurrentBoundaryResolution,
        InlineBoundaryResolution,
        InlineCurrentBoundaryResolution,
        UpdatableBoundaryResolution,
        UpdatableCurrentBoundaryResolution,
        WebUIBoundaryFallback,
        WebUIBoundaryHandler;
