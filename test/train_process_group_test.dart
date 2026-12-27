import 'package:test/test.dart';
import 'package:zuraffa_ci/src/train_runner.dart';

/// Unit tests for the process-group argv decision in `lib/src/train/io.dart`.
/// The decision is pure (`buildGroupCommand`), so the fallback and the
/// Windows path are forced directly — no PATH or Platform hacking needed.
void main() {
  group('buildGroupCommand', () {
    test(
      'forces the python3 fallback when setsid is absent and python3 exists',
      () {
        final group = buildGroupCommand(
          hasSetsid: false,
          isWindows: false,
          python3: 'python3',
          executable: 'bash',
          arguments: <String>['-c', 'echo hi'],
        );
        expect(group, isNotNull);
        expect(group!.command[0], 'python3');
        expect(group.command[1], '-c');
        expect(group.command[2], contains('setpgid'));
        expect(group.command[3], 'bash');
        expect(group.command.sublist(4), <String>['-c', 'echo hi']);
        expect(group.killGroup, isTrue);
      },
    );

    test(
      'returns null (ungrouped, killGroup false) when no helper is available',
      () {
        final group = buildGroupCommand(
          hasSetsid: false,
          isWindows: false,
          python3: null,
          executable: 'bash',
          arguments: <String>['-c', 'echo hi'],
        );
        expect(group, isNull);
      },
    );

    test('prefers setsid when it is present', () {
      final group = buildGroupCommand(
        hasSetsid: true,
        isWindows: false,
        python3: 'python3',
        executable: 'bash',
        arguments: <String>['-c', 'echo hi'],
      );
      expect(group, isNotNull);
      expect(group!.command[0], 'setsid');
      expect(group.command[1], 'bash');
      expect(group.killGroup, isTrue);
    });

    test('Windows never wraps in the python3 helper: runs ungrouped (killGroup false)', () {
      final group = buildGroupCommand(
        hasSetsid: false,
        isWindows: true,
        python3: 'python3',
        executable: 'bash',
        arguments: <String>['-c', 'echo hi'],
      );
      expect(
        group,
        isNull,
      ); // no helper on Windows → ungrouped, killGroup false
    });
  });
}
