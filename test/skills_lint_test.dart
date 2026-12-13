import 'dart:io';

import 'package:skills_lint/skills_lint.dart';
import 'package:test/test.dart';

void main() {
  test('bundled package skills pass skills_lint and archive checks', () async {
    final config = await ConfigParser.loadConfig();
    expect(
      config.parsingErrors,
      isEmpty,
      reason: 'Fix the skills_lint.yaml errors listed in this failure.',
    );
    expect(
      config.directoryConfigs,
      isNotEmpty,
      reason: 'skills_lint.yaml must list at least one skills directory.',
    );

    final passed = await validateSkills(config: config);
    expect(
      passed,
      isTrue,
      reason: 'skills_lint found errors. Its findings are printed above.',
    );

    // While `publish_to: none` is active (pre-pub.dev), verify directly that
    // neither `.pubignore` nor `.gitignore` excludes `skills/`.
    expect(File('.pubignore').existsSync(), isFalse);
    final gitignoreLines = File('.gitignore')
        .readAsLinesSync()
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'));
    for (final pattern in gitignoreLines) {
      expect(
        pattern == 'skills' ||
            pattern == 'skills/' ||
            pattern == '/skills' ||
            pattern == '/skills/',
        isFalse,
        reason: '.gitignore must not exclude skills/: found "$pattern".',
      );
    }

    for (final expectedSkill in const <String>[
      'webui-shelf-setup',
      'webui-shelf-ui-authoring',
      'webui-shelf-routing-and-csp',
      'webui-shelf-streaming',
    ]) {
      expect(
        File('skills/$expectedSkill/SKILL.md').existsSync(),
        isTrue,
        reason: 'Missing skills/$expectedSkill/SKILL.md.',
      );
    }
  });
}
