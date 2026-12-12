/// Filesystem static-asset Shelf handler for Microsoft WebUI compiled `dist`
/// directories, enforcing server-artifact blocking and WebUI cache policies.
library;

export 'src/io/static_handler.dart' show createWebUIStaticHandler;
