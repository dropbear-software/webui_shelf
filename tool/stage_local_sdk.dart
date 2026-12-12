import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

final RegExp _versionPattern = RegExp(
  r"const\s+String\s+webuiSdkVersion\s*=\s*'([^']+)'",
);
final RegExp _sha256HexPattern = RegExp(r'^[0-9a-f]{64}$');

/// Stages a locally built `microsoft/webui` Rust checkout into `.webui/sdk`
/// without invoking Dart's `hooks_runner`.
///
/// Run via:
/// ```sh
/// dart --packages=tool/empty_package_config.json tool/stage_local_sdk.dart ../webui
/// ```
void main(List<String> args) {
  final parsed = _parseArgs(args);
  if (parsed == null) {
    return;
  }

  final platform = _detectHostPlatform();
  if (platform == null) {
    stderr.writeln(
      'Unsupported host ABI ${Abi.current()} on ${Platform.operatingSystem}.',
    );
    exitCode = 1;
    return;
  }

  final repoDir = Directory(parsed.repoPath);
  if (!repoDir.existsSync()) {
    stderr.writeln('WebUI repository directory not found: ${parsed.repoPath}');
    exitCode = 1;
    return;
  }

  final versionFilePath = _joinPath(<String>[
    repoDir.path,
    'dart',
    'lib',
    'src',
    'version.dart',
  ]);
  final version = _extractSdkVersion(versionFilePath);
  if (version == null) {
    exitCode = 1;
    return;
  }

  final copyPlan = <({String sourcePath, List<String> relativeDest})>[
    (
      sourcePath: _joinPath(<String>[
        repoDir.path,
        'crates',
        'webui-ffi',
        'include',
        'webui_ffi.h',
      ]),
      relativeDest: const <String>['include', 'webui_ffi.h'],
    ),
    (
      sourcePath: _joinPath(<String>[
        repoDir.path,
        'target',
        parsed.profile,
        platform.dylibName,
      ]),
      relativeDest: <String>['lib', platform.dylibName],
    ),
    (
      sourcePath: _joinPath(<String>[repoDir.path, 'LICENSE']),
      relativeDest: const <String>['LICENSE'],
    ),
    if (platform.os == 'win32')
      (
        sourcePath: _joinPath(<String>[
          repoDir.path,
          'target',
          parsed.profile,
          'webui_ffi.dll.lib',
        ]),
        relativeDest: const <String>['lib', 'webui_ffi.dll.lib'],
      ),
  ];

  for (final item in copyPlan) {
    final entityType = FileSystemEntity.typeSync(
      item.sourcePath,
      followLinks: false,
    );
    if (entityType == FileSystemEntityType.notFound) {
      stderr.writeln(
        'Missing required WebUI build artifact: ${item.sourcePath}\n'
        'Build upstream artifacts first via: '
        'cargo build --release -p microsoft-webui-ffi',
      );
      exitCode = 1;
      return;
    }
    if (entityType != FileSystemEntityType.file) {
      stderr.writeln(
        'Expected a regular file (not symlink or directory): '
        '${item.sourcePath}',
      );
      exitCode = 1;
      return;
    }
  }

  final outPath = parsed.outDir;
  final existingOutType = FileSystemEntity.typeSync(
    outPath,
    followLinks: false,
  );
  if (existingOutType != FileSystemEntityType.notFound) {
    if (existingOutType == FileSystemEntityType.directory) {
      Directory(outPath).deleteSync(recursive: true);
    } else {
      File(outPath).deleteSync();
    }
  }

  Directory(_joinPath(<String>[outPath, 'include']))
      .createSync(recursive: true);
  Directory(_joinPath(<String>[outPath, 'lib'])).createSync(recursive: true);

  final filesNode = <String, String>{};
  for (final item in copyPlan) {
    final destPath = _joinPath(<String>[outPath, ...item.relativeDest]);
    File(item.sourcePath).copySync(destPath);
    final digest = _computeSha256Hex(destPath);
    if (digest == null) {
      exitCode = 1;
      return;
    }
    final posixRelative = item.relativeDest.join('/');
    filesNode[posixRelative] = digest;
  }

  final metadata = <String, Object?>{
    'schemaVersion': 1,
    'version': version,
    'target': platform.target,
    'os': platform.os,
    'arch': platform.arch,
    'libc': platform.libc,
    'files': filesNode,
  };

  final jsonPayload =
      '${const JsonEncoder.withIndent('  ').convert(metadata)}\n';
  final tempMetadataPath = _joinPath(<String>[outPath, '.sdk.json.tmp.$pid']);
  final finalMetadataPath = _joinPath(<String>[outPath, 'sdk.json']);
  File(tempMetadataPath).writeAsStringSync(jsonPayload);
  File(tempMetadataPath).renameSync(finalMetadataPath);

  stdout.writeln(
    'Staged WebUI SDK $version (${platform.target}) into $outPath',
  );
}

final class _ParsedArgs {
  const _ParsedArgs({
    required this.repoPath,
    required this.outDir,
    required this.profile,
  });

  final String repoPath;
  final String outDir;
  final String profile;
}

final class _HostPlatform {
  const _HostPlatform({
    required this.os,
    required this.arch,
    required this.target,
    required this.libc,
    required this.dylibName,
  });

  final String os;
  final String arch;
  final String target;
  final String? libc;
  final String dylibName;
}

_ParsedArgs? _parseArgs(List<String> args) {
  String? repoPath;
  var outDir = _joinPath(const <String>['.webui', 'sdk']);
  var profile = 'release';

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') {
      _printUsage(stdout);
      return null;
    } else if (arg == '--out') {
      if (i + 1 >= args.length || args[i + 1].isEmpty) {
        stderr.writeln('Missing value after --out.');
        _printUsage(stderr);
        exitCode = 2;
        return null;
      }
      outDir = args[++i];
    } else if (arg.startsWith('--out=')) {
      final value = arg.substring('--out='.length);
      if (value.isEmpty) {
        stderr.writeln('Missing value in --out=.');
        exitCode = 2;
        return null;
      }
      outDir = value;
    } else if (arg == '--profile') {
      if (i + 1 >= args.length) {
        stderr.writeln('Missing value after --profile.');
        _printUsage(stderr);
        exitCode = 2;
        return null;
      }
      profile = args[++i];
    } else if (arg.startsWith('--profile=')) {
      profile = arg.substring('--profile='.length);
    } else if (arg.startsWith('-')) {
      stderr.writeln('Unknown option: $arg');
      _printUsage(stderr);
      exitCode = 2;
      return null;
    } else if (repoPath == null) {
      repoPath = arg;
    } else {
      stderr.writeln('Unexpected extra positional argument: $arg');
      _printUsage(stderr);
      exitCode = 2;
      return null;
    }
  }

  if (repoPath == null || repoPath.trim().isEmpty) {
    stderr.writeln('Missing required <webui_repo> path.');
    _printUsage(stderr);
    exitCode = 2;
    return null;
  }

  if (profile != 'release' && profile != 'debug') {
    stderr.writeln('Invalid --profile "$profile" (expected release or debug).');
    exitCode = 2;
    return null;
  }

  return _ParsedArgs(repoPath: repoPath, outDir: outDir, profile: profile);
}

void _printUsage(Stdout sink) {
  sink.writeln(
    'Usage: dart --packages=tool/empty_package_config.json '
    'tool/stage_local_sdk.dart <webui_repo> '
    '[--out <dir>] [--profile <release|debug>]',
  );
}

_HostPlatform? _detectHostPlatform() => switch (Abi.current()) {
  Abi.linuxX64 => const _HostPlatform(
    os: 'linux',
    arch: 'x64',
    target: 'x86_64-unknown-linux-gnu',
    libc: 'gnu',
    dylibName: 'libwebui_ffi.so',
  ),
  Abi.linuxArm64 => const _HostPlatform(
    os: 'linux',
    arch: 'arm64',
    target: 'aarch64-unknown-linux-gnu',
    libc: 'gnu',
    dylibName: 'libwebui_ffi.so',
  ),
  Abi.macosArm64 => const _HostPlatform(
    os: 'darwin',
    arch: 'arm64',
    target: 'aarch64-apple-darwin',
    libc: null,
    dylibName: 'libwebui_ffi.dylib',
  ),
  Abi.macosX64 => const _HostPlatform(
    os: 'darwin',
    arch: 'x64',
    target: 'x86_64-apple-darwin',
    libc: null,
    dylibName: 'libwebui_ffi.dylib',
  ),
  Abi.windowsX64 => const _HostPlatform(
    os: 'win32',
    arch: 'x64',
    target: 'x86_64-pc-windows-msvc',
    libc: null,
    dylibName: 'webui_ffi.dll',
  ),
  Abi.windowsArm64 => const _HostPlatform(
    os: 'win32',
    arch: 'arm64',
    target: 'aarch64-pc-windows-msvc',
    libc: null,
    dylibName: 'webui_ffi.dll',
  ),
  _ => null,
};

String? _extractSdkVersion(String versionFilePath) {
  final fileType = FileSystemEntity.typeSync(
    versionFilePath,
    followLinks: false,
  );
  if (fileType != FileSystemEntityType.file) {
    stderr.writeln(
      'Missing regular version file in WebUI checkout: $versionFilePath',
    );
    return null;
  }
  final contents = File(versionFilePath).readAsStringSync();
  final match = _versionPattern.firstMatch(contents);
  final version = match?.group(1);
  if (version == null || version.isEmpty) {
    stderr.writeln('Could not parse webuiSdkVersion from $versionFilePath.');
    return null;
  }
  return version;
}

String? _computeSha256Hex(String filePath) {
  final ProcessResult result;
  if (Platform.isLinux) {
    result = Process.runSync('sha256sum', <String>[filePath]);
  } else if (Platform.isMacOS) {
    result = Process.runSync('shasum', <String>['-a', '256', filePath]);
  } else if (Platform.isWindows) {
    result = Process.runSync('certutil', <String>[
      '-hashfile',
      filePath,
      'SHA256',
    ]);
  } else {
    stderr.writeln(
      'Unsupported operating system for SHA-256 staging: '
      '${Platform.operatingSystem}',
    );
    return null;
  }

  if (result.exitCode != 0) {
    stderr.writeln(
      'SHA-256 command failed for $filePath (exit ${result.exitCode}): '
      '${result.stderr}',
    );
    return null;
  }

  final rawOutput = '${result.stdout}';
  String? candidate;
  if (Platform.isWindows) {
    for (final rawLine in const LineSplitter().convert(rawOutput)) {
      final line = rawLine.trim();
      if (line.isEmpty ||
          line.contains(':') ||
          line.toLowerCase().contains('certutil')) {
        continue;
      }
      final compact = line.replaceAll(' ', '').toLowerCase();
      if (_sha256HexPattern.hasMatch(compact)) {
        candidate = compact;
        break;
      }
    }
  } else {
    final trimmed = rawOutput.trimLeft();
    final whitespaceIndex = trimmed.indexOf(RegExp(r'\s'));
    final token = whitespaceIndex == -1
        ? trimmed
        : trimmed.substring(0, whitespaceIndex);
    candidate = token.toLowerCase();
  }

  if (candidate == null || !_sha256HexPattern.hasMatch(candidate)) {
    stderr.writeln(
      'Failed to parse 64-character SHA-256 digest for $filePath from output: '
      '$rawOutput',
    );
    return null;
  }
  return candidate;
}

String _joinPath(List<String> segments) {
  final sep = Platform.pathSeparator;
  final buffer = StringBuffer();
  for (var i = 0; i < segments.length; i++) {
    final part = segments[i];
    if (part.isEmpty) {
      continue;
    }
    if (buffer.isNotEmpty) {
      final current = buffer.toString();
      if (!current.endsWith('/') && !current.endsWith(r'\')) {
        buffer.write(sep);
      }
    }
    buffer.write(part);
  }
  return buffer.toString();
}
