import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/actions.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('zuraffa_ci_action_mirror_');
    Directory(p.join(root.path, '.github/actions/x'))
        .createSync(recursive: true);
  });

  tearDown(() => root.deleteSync(recursive: true));

  void writeAction(String name, String contents) {
    File(p.join(root.path, '.github/actions/x', name))
        .writeAsStringSync(contents);
  }

  CompositeAction? load() =>
      loadCompositeAction(root.path, './.github/actions/x');

  group('action file resolution', () {
    test(
      'action.yaml (the long extension) is found when action.yml is absent',
      () {
        writeAction('action.yaml', '''
name: x
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

        final action = load();

        expect(action, isNotNull);
        expect(action!.steps.single.run, 'echo hi');
      },
    );

    test('action.yml wins when both extensions are present', () {
      writeAction('action.yml', '''
name: yml
runs:
  using: composite
  steps:
    - run: echo from-yml
      shell: bash
''');
      writeAction('action.yaml', '''
name: yaml
runs:
  using: composite
  steps:
    - run: echo from-yaml
      shell: bash
''');

      expect(load()!.steps.single.run, 'echo from-yml');
    });

    test('a missing action directory is a config error naming the path', () {
      expect(
        () => loadCompositeAction(root.path, './.github/actions/nope'),
        throwsA(
          isA<CiConfigError>().having(
            (error) => error.message,
            'message',
            startsWith('local action not found: ./.github/actions/nope ('),
          ),
        ),
      );
    });

    test('a directory with neither action file is a config error', () {
      expect(load, throwsA(isA<CiConfigError>()));
    });

    test('a non-map action document is a config error', () {
      writeAction('action.yml', '- just\n- a list\n');

      expect(
        load,
        throwsA(
          isA<CiConfigError>().having(
            (error) => error.message,
            'message',
            'local action is not a YAML map: ./.github/actions/x',
          ),
        ),
      );
    });

    test('the loaded directory is the normalised absolute action path', () {
      writeAction('action.yml', _composite);

      final action = load()!;

      expect(
        action.directory,
        p.normalize(p.join(root.path, '.github/actions/x')),
      );
      expect(p.isAbsolute(action.directory), isTrue);
    });
  });

  group('composite detection', () {
    test('using: node is not composite and loads as null', () {
      writeAction(
        'action.yml',
        'name: x\nruns:\n  using: node\n  main: i.js\n',
      );

      expect(load(), isNull);
    });

    test('using: docker is not composite and loads as null', () {
      writeAction(
        'action.yml',
        'name: x\nruns:\n  using: docker\n  image: alpine\n',
      );

      expect(load(), isNull);
    });

    test('a missing using key loads as null', () {
      writeAction('action.yml', 'name: x\nruns:\n  main: i.js\n');

      expect(load(), isNull);
    });

    test('using: composite is case-sensitive', () {
      writeAction('action.yml', 'name: x\nruns:\n  using: Composite\n');

      expect(load(), isNull);
    });
  });

  group('inputs', () {
    test('an absent inputs node yields an empty map', () {
      writeAction('action.yml', _composite);

      expect(load()!.inputs, isEmpty);
    });

    test('a default is read per input', () {
      writeAction('action.yml', '''
name: x
inputs:
  who:
    default: world
  count:
    default: 3
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, <String, String>{'who': 'world', 'count': '3'});
    });

    test('an input without a default reads as the empty string', () {
      writeAction('action.yml', '''
name: x
inputs:
  who:
    description: no default here
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, <String, String>{'who': ''});
    });

    test('a non-string default is stringified', () {
      writeAction('action.yml', '''
name: x
inputs:
  count:
    default: 3
  flag:
    default: true
  ratio:
    default: 1.5
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, <String, String>{
        'count': '3',
        'flag': 'true',
        'ratio': '1.5',
      });
    });

    test('a scalar input node reads as the empty string', () {
      writeAction('action.yml', '''
name: x
inputs:
  who: just a string
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, <String, String>{'who': ''});
    });

    test('a null default reads as the empty string', () {
      writeAction('action.yml', '''
name: x
inputs:
  who:
    default:
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, <String, String>{'who': ''});
    });

    test('an inputs node that is not a map is ignored', () {
      writeAction('action.yml', '''
name: x
inputs:
  - who
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.inputs, isEmpty);
    });
  });

  group('outputs', () {
    test('every declared value is read', () {
      writeAction('action.yml', r'''
name: x
outputs:
  greeted:
    value: ${{steps.emit.outputs.value}}
  count:
    value: 3
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.outputs, <String, String>{
        'greeted': r'${{steps.emit.outputs.value}}',
        'count': '3',
      });
    });

    test('an entry whose value is null is skipped', () {
      writeAction('action.yml', '''
name: x
outputs:
  absent:
    value:
  present:
    value: fine
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.outputs, <String, String>{'present': 'fine'});
    });

    test('an outputs node that is not a map is ignored', () {
      writeAction('action.yml', '''
name: x
outputs:
  - greeted
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''');

      expect(load()!.outputs, isEmpty);
    });

    test('an absent outputs node yields an empty map', () {
      writeAction('action.yml', _composite);

      expect(load()!.outputs, isEmpty);
    });
  });

  group('steps', () {
    test('steps are parsed exactly like a workflow step list', () {
      writeAction('action.yml', '''
name: x
runs:
  using: composite
  steps:
    - name: greet
      id: emit
      shell: bash
      working-directory: sub
      if: \${{ runner.os == 'Linux' }}
      run: |
        echo one
        echo two
      env:
        WHO: world
    - uses: ./.github/actions/inner
      with:
        who: world
''');

      final action = load()!;

      expect(action.steps, hasLength(2));
      final first = action.steps.first;
      expect(first.name, 'greet');
      expect(first.id, 'emit');
      expect(first.shell, 'bash');
      expect(first.workingDirectory, 'sub');
      expect(first.ifCondition, r"${{ runner.os == 'Linux' }}");
      // A `run: |` block keeps its trailing newline, like GitHub's own.
      expect(first.run, 'echo one\necho two\n');
      expect(first.env, <String, String>{'WHO': 'world'});
      final second = action.steps.last;
      expect(second.uses, './.github/actions/inner');
      expect(second.withInputs, <String, String>{'who': 'world'});
    });

    test('an absent steps node yields no steps', () {
      writeAction('action.yml', 'name: x\nruns:\n  using: composite\n');

      expect(load()!.steps, isEmpty);
    });

    test('a null steps node yields no steps', () {
      writeAction(
        'action.yml',
        'name: x\nruns:\n  using: composite\n  steps:\n',
      );

      expect(load()!.steps, isEmpty);
    });
  });
}

const String _composite = '''
name: x
runs:
  using: composite
  steps:
    - run: echo hi
      shell: bash
''';
