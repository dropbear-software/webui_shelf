import 'dart:io';

/// Compiles `example/web` into `example/dist/protocol.bin` with the `webui` CLI
/// and bundles `example/web/index.ts` and `example/web/streaming.ts` into
/// `example/dist/public/` with `esbuild --splitting` so both entries share one
/// `@microsoft/webui-framework` module graph.
///
/// Run via:
/// ```sh
/// dart --packages=tool/empty_package_config.json tool/build_example.dart
/// ```
void main(List<String> args) {
  var outDir = 'example/dist';
  var devMode = false;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'Usage: dart --packages=tool/empty_package_config.json '
        'tool/build_example.dart [--out <dir>] [--dev]',
      );
      return;
    } else if (arg == '--dev') {
      devMode = true;
    } else if (arg == '--out' && i + 1 < args.length) {
      outDir = args[++i];
    } else if (arg.startsWith('--out=')) {
      outDir = arg.substring('--out='.length);
    } else {
      stderr.writeln('Unknown argument: $arg');
      exitCode = 2;
      return;
    }
  }

  final webuiCli = _locateWebUICli();
  if (webuiCli == null) {
    stderr.writeln(
      'Could not locate the `webui` CLI. Add `webui` to PATH, set WEBUI_CLI, '
      'or build ../webui (`cargo build --release -p microsoft-webui-cli`).',
    );
    exitCode = 1;
    return;
  }

  final sep = Platform.pathSeparator;
  final protocolPath = '$outDir${sep}protocol.bin';
  final publicDir = '$outDir${sep}public';
  final existingOut = Directory(outDir);
  if (existingOut.existsSync()) {
    existingOut.deleteSync(recursive: true);
  }
  Directory(publicDir).createSync(recursive: true);

  final protocolBuild = Process.runSync(webuiCli, <String>[
    'build',
    'example/web',
    '--out',
    protocolPath,
    '--plugin',
    'webui',
    '--css',
    'style',
  ]);
  if (protocolBuild.exitCode != 0) {
    stderr.write(protocolBuild.stdout);
    stderr.write(protocolBuild.stderr);
    exitCode = protocolBuild.exitCode;
    return;
  }
  stdout.write(protocolBuild.stdout);

  final esbuildArgs = <String>[
    'example/web/index.ts',
    'example/web/streaming.ts',
    'example/web/transitions.css',
    '--bundle',
    '--splitting',
    '--format=esm',
    '--target=es2022',
    '--define:__WEBUI_DEV__=$devMode',
    '--tsconfig-raw={"compilerOptions":{"experimentalDecorators":true,"useDefineForClassFields":false}}',
    ..._localWebUIAliases(),
    '--outdir=$publicDir',
  ];

  final esbuildResult = _runEsbuild(esbuildArgs);
  if (esbuildResult.exitCode != 0) {
    stderr.writeln('Failed to bundle example/web entries with esbuild:');
    stderr.write(esbuildResult.stdout);
    stderr.write(esbuildResult.stderr);
    exitCode = esbuildResult.exitCode;
    return;
  }

  stdout.writeln(
    'Bundled browser entries (index.js + streaming.js) -> $publicDir',
  );
}

String? _locateWebUICli() {
  final envCli = Platform.environment['WEBUI_CLI'];
  if (envCli != null && envCli.trim().isNotEmpty) {
    return envCli;
  }
  final exe = Platform.isWindows ? 'webui.exe' : 'webui';
  final sep = Platform.pathSeparator;
  final sibling = File('..${sep}webui${sep}target${sep}release$sep$exe');
  if (sibling.existsSync()) {
    return sibling.path;
  }
  try {
    final probe = Process.runSync(exe, const <String>['--version']);
    if (probe.exitCode == 0) {
      return exe;
    }
  } on ProcessException {
    // Fall through.
  }
  return null;
}

List<String> _localWebUIAliases() {
  final sep = Platform.pathSeparator;
  final packagesDir = Directory('..${sep}webui${sep}packages');
  if (!packagesDir.existsSync()) {
    return const <String>[];
  }
  final fwSrc = '${packagesDir.path}${sep}webui-framework${sep}src';
  final dlvSrc = '${packagesDir.path}${sep}webui-delivery${sep}src';
  return <String>[
    '--alias:@microsoft/webui-framework=$fwSrc${sep}index.ts',
    '--alias:@microsoft/webui-framework/runtime.js=$fwSrc${sep}runtime.ts',
    '--alias:@microsoft/webui-framework/streaming.js=$fwSrc${sep}streaming-entry.ts',
    '--alias:@microsoft/webui-delivery/router.js=$dlvSrc${sep}router.ts',
    '--alias:@microsoft/webui-delivery/resources.js=$dlvSrc${sep}resources-entry.ts',
  ];
}

ProcessResult _runEsbuild(List<String> esbuildArgs) {
  final directExe = Platform.isWindows ? 'esbuild.cmd' : 'esbuild';
  try {
    return Process.runSync(directExe, esbuildArgs);
  } on ProcessException {
    final npxExe = Platform.isWindows ? 'npx.cmd' : 'npx';
    return Process.runSync(npxExe, <String>[
      '--yes',
      'esbuild',
      ...esbuildArgs,
    ]);
  }
}
