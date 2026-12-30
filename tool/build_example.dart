import 'dart:convert';
import 'dart:io';

/// Compiles `example/web` into `<outDir>/protocol.bin` (plus AOT client
/// modules) with the `webui` CLI, typechecks `example/web` with
/// `tsc --noEmit`, and bundles `example/web/index.ts`,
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
  var hasCustomOut = false;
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
      hasCustomOut = true;
    } else if (arg.startsWith('--out=')) {
      outDir = arg.substring('--out='.length);
      hasCustomOut = true;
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

  Directory? tempModulesDir;
  try {
    final String modulesOutPath;
    final String tsconfigPath;
    if (hasCustomOut) {
      final cacheRoot = Directory(
        'example${sep}web${sep}node_modules$sep.cache',
      )..createSync(recursive: true);
      final allocatedTempDir = cacheRoot.createTempSync('webui_aot_');
      tempModulesDir = allocatedTempDir;
      modulesOutPath = allocatedTempDir.path;
      tsconfigPath = '${allocatedTempDir.path}${sep}tsconfig.build.json';
      File(tsconfigPath).writeAsStringSync(
        '${jsonEncode(<String, Object?>{
          'extends': '../../../tsconfig.json',
          'compilerOptions': <String, Object?>{
            'paths': <String, List<String>>{
              '#webui/aot/*': <String>['./aot/*'],
            },
          },
          'include': <String>['../../../*.ts', '../../../**/*.ts'],
        })}\n',
      );
    } else {
      final defaultModulesDir = Directory('example${sep}web$sep.webui');
      if (defaultModulesDir.existsSync()) {
        defaultModulesDir.deleteSync(recursive: true);
      }
      defaultModulesDir.createSync(recursive: true);
      modulesOutPath = 'example/web/.webui';
      tsconfigPath = 'example/web/tsconfig.json';
    }

    final protocolBuild = _runExecutable(webuiCli, <String>[
      'build',
      'example/web',
      '--out',
      protocolPath,
      '--modules-out',
      modulesOutPath,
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

    final tscCheck = _runExecutable(tscCli, <String>[
      '--noEmit',
      '-p',
      tsconfigPath,
    ]);
    if (tscCheck.exitCode != 0) {
      stderr.writeln('TypeScript typecheck (`tsc --noEmit`) failed:');
      stderr.write(tscCheck.stdout);
      stderr.write(tscCheck.stderr);
      exitCode = tscCheck.exitCode;
      return;
    }

    final aotAliasDir = _toEsbuildAliasDir('$modulesOutPath${sep}aot');
    final esbuildArgs = <String>[
      'example/web/index.ts',
      'example/web/streaming.ts',
      'example/web/transitions.css',
      '--bundle',
      '--splitting',
      '--format=esm',
      '--target=es2022',
      '--alias:#webui/aot=$aotAliasDir',
      '--define:__WEBUI_DEV__=$devMode',
      '--tsconfig=$tsconfigPath',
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
      'Bundled browser entries (index.js + streaming.js) -> $publicDir',
    );
  } finally {
    if (tempModulesDir != null && tempModulesDir.existsSync()) {
      try {
        tempModulesDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort temporary directory cleanup.
      }
    }
  }
}

String _toEsbuildAliasDir(String dirPath) {
  var posix = dirPath.replaceAll(r'\', '/');
  while (posix.endsWith('/') && posix.length > 1) {
    posix = posix.substring(0, posix.length - 1);
  }
  while (posix.startsWith('./')) {
    posix = posix.substring(2);
  }
  if (posix.startsWith('/') ||
      RegExp(r'^[A-Za-z]:/').hasMatch(posix) ||
      posix.startsWith('../')) {
    return posix;
  }
  return './$posix';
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
