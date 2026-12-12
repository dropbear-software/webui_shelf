import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('tool/stage_local_sdk.dart', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('webui_shelf_stage_sdk_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'stages schema-1 sdk.json and regular SDK files without hooks_runner',
      () async {
        final fakeRepo = Directory(p.join(tempDir.path, 'fake_webui'))
          ..createSync(recursive: true);
        final outSdk = p.join(tempDir.path, 'staged_sdk');

        final (expectedOs, expectedArch, expectedTarget, expectedLibc, dylib) =
            _expectedHostMetadata();

        File(p.join(fakeRepo.path, 'dart', 'lib', 'src', 'version.dart'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(
            "const String webuiSdkVersion = '3.5.1-hotfix.2';\n",
          );
        File(
            p.join(
              fakeRepo.path,
              'crates',
              'webui-ffi',
              'include',
              'webui_ffi.h',
            ),
          )
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('/* webui_ffi.h */\n');
        File(p.join(fakeRepo.path, 'LICENSE'))
            .writeAsStringSync('MIT License\n');
        File(p.join(fakeRepo.path, 'target', 'release', dylib))
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(<int>[0x7f, 0x45, 0x4c, 0x46, 0x01, 0x02]);
        if (Platform.isWindows) {
          File(p.join(fakeRepo.path, 'target', 'release', 'webui_ffi.dll.lib'))
              .writeAsBytesSync(<int>[0xde, 0xad, 0xbe, 0xef]);
        }

        // Pre-populate stale file in outSdk to verify clean replacement.
        File(p.join(outSdk, 'stale.txt'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('stale');

        final result = await Process.run(Platform.resolvedExecutable, <String>[
          '--packages=tool/empty_package_config.json',
          'tool/stage_local_sdk.dart',
          fakeRepo.path,
          '--out',
          outSdk,
        ], workingDirectory: Directory.current.path);

        expect(
          result.exitCode,
          equals(0),
          reason: 'stderr: ${result.stderr}\nstdout: ${result.stdout}',
        );
        expect(File(p.join(outSdk, 'stale.txt')).existsSync(), isFalse);

        final sdkJsonFile = File(p.join(outSdk, 'sdk.json'));
        expect(sdkJsonFile.existsSync(), isTrue);

        final decoded =
            jsonDecode(sdkJsonFile.readAsStringSync()) as Map<String, Object?>;
        expect(decoded['schemaVersion'], equals(1));
        expect(decoded['version'], equals('3.5.1-hotfix.2'));
        expect(decoded['os'], equals(expectedOs));
        expect(decoded['arch'], equals(expectedArch));
        expect(decoded['target'], equals(expectedTarget));
        expect(decoded['libc'], equals(expectedLibc));

        final files = decoded['files'] as Map<String, Object?>;
        final expectedCount = Platform.isWindows ? 4 : 3;
        expect(files.length, equals(expectedCount));
        expect(files.containsKey('include/webui_ffi.h'), isTrue);
        expect(files.containsKey('lib/$dylib'), isTrue);
        expect(files.containsKey('LICENSE'), isTrue);
        if (Platform.isWindows) {
          expect(files.containsKey('lib/webui_ffi.dll.lib'), isTrue);
        }

        final hexPattern = RegExp(r'^[0-9a-f]{64}$');
        for (final entry in files.entries) {
          expect(entry.value, isA<String>());
          expect(hexPattern.hasMatch(entry.value! as String), isTrue);
          final stagedFile = File(
            p.joinAll(<String>[outSdk, ...entry.key.split('/')]),
          );
          expect(stagedFile.existsSync(), isTrue);
        }
      },
    );

    test(
      'fails with non-zero exit code when required artifact is missing',
      () async {
        final fakeRepo = Directory(p.join(tempDir.path, 'incomplete_webui'))
          ..createSync(recursive: true);
        final outSdk = p.join(tempDir.path, 'failed_sdk');

        File(p.join(fakeRepo.path, 'dart', 'lib', 'src', 'version.dart'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync("const String webuiSdkVersion = '3.5.1';\n");
        File(p.join(fakeRepo.path, 'LICENSE')).writeAsStringSync('MIT\n');

        final result = await Process.run(Platform.resolvedExecutable, <String>[
          '--packages=tool/empty_package_config.json',
          'tool/stage_local_sdk.dart',
          fakeRepo.path,
          '--out',
          outSdk,
        ], workingDirectory: Directory.current.path);

        expect(result.exitCode, isNot(equals(0)));
        expect('${result.stderr}', contains('Missing required WebUI'));
        expect(Directory(outSdk).existsSync(), isFalse);
      },
    );

    test('rejects symlinked source artifact and invalid --profile', () async {
      final (_, _, _, _, dylib) = _expectedHostMetadata();
      final fakeRepo = Directory(p.join(tempDir.path, 'symlink_webui'))
        ..createSync(recursive: true);
      final outSdk = p.join(tempDir.path, 'symlink_sdk');

      File(p.join(fakeRepo.path, 'dart', 'lib', 'src', 'version.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync("const String webuiSdkVersion = '3.5.1';\n");
      File(
          p.join(
            fakeRepo.path,
            'crates',
            'webui-ffi',
            'include',
            'webui_ffi.h',
          ),
        )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('/* header */\n');
      final realLicense = File(p.join(tempDir.path, 'external_license'))
        ..writeAsStringSync('MIT\n');
      Link(p.join(fakeRepo.path, 'LICENSE')).createSync(realLicense.path);
      File(p.join(fakeRepo.path, 'target', 'release', dylib))
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(<int>[1, 2, 3]);

      final symlinkResult = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          '--packages=tool/empty_package_config.json',
          'tool/stage_local_sdk.dart',
          fakeRepo.path,
          '--out',
          outSdk,
        ],
        workingDirectory: Directory.current.path,
      );
      expect(symlinkResult.exitCode, isNot(equals(0)));
      expect('${symlinkResult.stderr}', contains('Expected a regular file'));

      final badProfileResult = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          '--packages=tool/empty_package_config.json',
          'tool/stage_local_sdk.dart',
          fakeRepo.path,
          '--profile',
          '../evil',
        ],
        workingDirectory: Directory.current.path,
      );
      expect(badProfileResult.exitCode, equals(2));
    });
  });
}

(String, String, String, String?, String) _expectedHostMetadata() =>
    switch (Abi.current()) {
      Abi.linuxX64 => (
        'linux',
        'x64',
        'x86_64-unknown-linux-gnu',
        'gnu',
        'libwebui_ffi.so',
      ),
      Abi.linuxArm64 => (
        'linux',
        'arm64',
        'aarch64-unknown-linux-gnu',
        'gnu',
        'libwebui_ffi.so',
      ),
      Abi.macosArm64 => (
        'darwin',
        'arm64',
        'aarch64-apple-darwin',
        null,
        'libwebui_ffi.dylib',
      ),
      Abi.macosX64 => (
        'darwin',
        'x64',
        'x86_64-apple-darwin',
        null,
        'libwebui_ffi.dylib',
      ),
      Abi.windowsX64 => (
        'win32',
        'x64',
        'x86_64-pc-windows-msvc',
        null,
        'webui_ffi.dll',
      ),
      Abi.windowsArm64 => (
        'win32',
        'arm64',
        'aarch64-pc-windows-msvc',
        null,
        'webui_ffi.dll',
      ),
      final abi => throw UnsupportedError('Unsupported test ABI: $abi'),
    };
