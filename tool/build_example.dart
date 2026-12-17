import 'dart:io';

/// Compiles `example/web` into `<outDir>/protocol.bin` with the `webui` CLI,
/// typechecks `example/web` with `tsc --noEmit`, and bundles
/// `example/web/index.ts`, `example/web/islands.ts`,
/// `example/web/streaming.ts`, and `example/web/transitions.css` into
/// `<outDir>/public/` with `esbuild --splitting` so all entries share one
/// `@microsoft/webui-framework` module graph.
///
/// Run via:
/// ```sh
/// cd example/web && npm install && cd ../..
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

  final sep = Platform.pathSeparator;
  final nodeModulesDir = Directory('example${sep}web${sep}node_modules');
  if (!nodeModulesDir.existsSync()) {
    stderr.writeln(
      'Frontend dependencies not found at ${nodeModulesDir.path}.\n'
      'Install npm packages first:\n'
      '  cd example/web && npm install',
    );
    exitCode = 1;
    return;
  }

  final webuiCli = _locateWebUICli();
  if (webuiCli == null) {
    exitCode = 1;
    return;
  }

  final tscCli = _locateNodeBin('tsc');
  if (tscCli == null) {
    stderr.writeln(
      'Could not locate `tsc`. Run `cd example/web && npm install` first.',
    );
    exitCode = 1;
    return;
  }

  final esbuildCli = _locateNodeBin('esbuild');
  if (esbuildCli == null) {
    stderr.writeln(
      'Could not locate `esbuild`. Run `cd example/web && npm install` first.',
    );
    exitCode = 1;
    return;
  }

  final existingOut = Directory(outDir);
  if (existingOut.existsSync()) {
    existingOut.deleteSync(recursive: true);
  }
  final protocolPath = '$outDir${sep}protocol.bin';
  final publicDir = '$outDir${sep}public';
  Directory(publicDir).createSync(recursive: true);

  final protocolBuild = _runExecutable(webuiCli, <String>[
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

  final tscCheck = _runExecutable(tscCli, const <String>[
    '--noEmit',
    '-p',
    'example/web/tsconfig.json',
  ]);
  if (tscCheck.exitCode != 0) {
    stderr.writeln('TypeScript typecheck (`tsc --noEmit`) failed:');
    stderr.write(tscCheck.stdout);
    stderr.write(tscCheck.stderr);
    exitCode = tscCheck.exitCode;
    return;
  }

  final esbuildArgs = <String>[
    'example/web/index.ts',
    'example/web/islands.ts',
    'example/web/streaming.ts',
    'example/web/transitions.css',
    '--bundle',
    '--splitting',
    '--format=esm',
    '--target=es2022',
    '--define:__WEBUI_DEV__=$devMode',
    '--tsconfig=example/web/tsconfig.json',
    '--outdir=$publicDir',
  ];

  final esbuildResult = _runExecutable(esbuildCli, esbuildArgs);
  if (esbuildResult.exitCode != 0) {
    stderr.writeln('Failed to bundle example/web entries with esbuild:');
    stderr.write(esbuildResult.stdout);
    stderr.write(esbuildResult.stderr);
    exitCode = esbuildResult.exitCode;
    return;
  }

  stdout.writeln(
    'Bundled browser entries (index.js + islands.js + streaming.js) -> $publicDir',
  );
}

String? _locateWebUICli() {
  final envCli = Platform.environment['WEBUI_CLI'];
  if (envCli != null && envCli.trim().isNotEmpty) {
    if (File(envCli).existsSync()) {
      return envCli;
    }
    stderr.writeln('WEBUI_CLI points to a missing executable: $envCli');
    return null;
  }

  final localWebUI = _locateNodeBin('webui');
  if (localWebUI != null) {
    return localWebUI;
  }

  final pathExe = Platform.isWindows ? 'webui.exe' : 'webui';
  try {
    final probe = Process.runSync(pathExe, const <String>[
      '--help',
    ], runInShell: Platform.isWindows);
    if (probe.exitCode == 0) {
      return pathExe;
    }
  } on ProcessException {
    // Fall through.
  }

  stderr.writeln(
    'Could not locate the `webui` CLI. Run `cd example/web && npm install`, '
    'set WEBUI_CLI, or add `webui` to PATH.',
  );
  return null;
}

String? _locateNodeBin(String name) {
  final sep = Platform.pathSeparator;
  final binName = Platform.isWindows ? '$name.cmd' : name;
  final localBin = File(
    'example${sep}web${sep}node_modules$sep.bin$sep$binName',
  );
  if (localBin.existsSync()) {
    return localBin.path;
  }

  try {
    final probeFlag = name == 'webui' ? '--help' : '--version';
    final probe = Process.runSync(binName, <String>[
      probeFlag,
    ], runInShell: Platform.isWindows);
    if (probe.exitCode == 0) {
      return binName;
    }
  } on ProcessException {
    // Not on PATH.
  }
  return null;
}

ProcessResult _runExecutable(String executable, List<String> args) =>
    Process.runSync(
      executable,
      args,
      runInShell:
          Platform.isWindows && executable.toLowerCase().endsWith('.cmd'),
    );
