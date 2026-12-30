import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/src/api_declaration.dart';
import 'package:zuraffa_ci/api_summary/src/api_type.dart';
import 'package:zuraffa_ci/api_summary/src/extensions.dart';
import 'package:zuraffa_ci/api_summary/src/json_utils.dart';
import 'package:zuraffa_ci/api_summary/src/member_sorting.dart';
import 'package:zuraffa_ci/api_summary/src/meta_facet.dart';
import 'package:zuraffa_ci/api_summary/src/node.dart';
import 'package:zuraffa_ci/api_summary/src/uri_sorting.dart';

ApiLibrary _lib(String uri, {bool experimental = false}) => ApiLibrary(
  uri: uri,
  isPublicEntryPoint: !uri.contains('/src/'),
  classes: const [],
  enums: const [],
  mixins: const [],
  extensions: const [],
  extensionTypes: const [],
  functions: const [],
  typeAliases: const [],
  facets: experimental
      ? [
          MetaContractFacet([MetaContract.experimental]),
        ]
      : const [],
);

void main() {
  group('json_utils', () {
    test('parseList, parseStringList, and parseTypeParameters handle present and absent keys', () {
      expect(parseList<int>({}, 'items', (m) => m['v'] as int), isEmpty);
      expect(
        parseList<int>(
          {
            'items': [
              {'v': 1},
              {'v': 2},
            ],
          },
          'items',
          (m) => m['v'] as int,
        ),
        [1, 2],
      );

      expect(parseStringList({}, 'tags'), isEmpty);
      expect(
        parseStringList({
          'tags': ['a', 'b'],
        }, 'tags'),
        ['a', 'b'],
      );

      expect(parseTypeParameters({}, 'tp'), isEmpty);
      expect(parseTypeParameters({'tp': 'not-a-map'}, 'tp'), isEmpty);
      final parsed = parseTypeParameters({
        'tp': {
          'T': null,
          'U': {'kind': 'dynamic'},
        },
      }, 'tp');
      expect(parsed.keys, ['T', 'U']);
      expect(parsed['T'], isNull);
      expect(parsed['U'], isA<ApiDynamicType>());
    });
  });

  group('extensions', () {
    test('UriExtension categorizes package, public, and primary libraries', () {
      final primary = Uri.parse('package:foo/foo.dart');
      final otherPublic = Uri.parse('package:foo/bar.dart');
      final internal = Uri.parse('package:foo/src/impl.dart');
      final external = Uri.parse('package:other/other.dart');
      final dartCore = Uri.parse('dart:core');

      expect(primary.packageName, 'foo');
      expect(dartCore.packageName, isNull);

      expect(primary.isIn('foo'), isTrue);
      expect(external.isIn('foo'), isFalse);

      expect(primary.isInPublicLibOf('foo'), isTrue);
      expect(otherPublic.isInPublicLibOf('foo'), isTrue);
      expect(internal.isInPublicLibOf('foo'), isFalse);
      expect(external.isInPublicLibOf('foo'), isFalse);

      expect(primary.isPrimaryPublicLibOf('foo'), isTrue);
      expect(otherPublic.isPrimaryPublicLibOf('foo'), isFalse);
      expect(internal.isPrimaryPublicLibOf('foo'), isFalse);
    });

    test(
      'isFrameworkApiLibrary distinguishes dart:/flutter from app packages',
      () {
        expect(isFrameworkApiLibrary(Uri.parse('dart:core')), isTrue);
        expect(isFrameworkApiLibrary(Uri.parse('dart:ui')), isTrue);
        expect(
          isFrameworkApiLibrary(Uri.parse('package:flutter/widgets.dart')),
          isTrue,
        );
        expect(
          isFrameworkApiLibrary(
            Uri.parse('package:flutter_test/flutter_test.dart'),
          ),
          isFalse,
        );
        expect(
          isFrameworkApiLibrary(Uri.parse('package:my_app/my_app.dart')),
          isFalse,
        );
        expect(isFrameworkApiLibrary(Uri.parse('file:///tmp/a.dart')), isFalse);
      },
    );

    test('IterableIterableExtension.separatedBy joins with prefix, separator, and suffix', () {
      final joined = [
        ['a', 1],
        ['b', 2],
        ['c'],
      ].separatedBy(separator: ' | ', prefix: '[', suffix: ']');
      expect(joined, ['[', 'a', 1, ' | ', 'b', 2, ' | ', 'c', ']']);

      expect(<List<Object?>>[].separatedBy(prefix: '(', suffix: ')'), [
        '(',
        ')',
      ]);
    });

    test(
      'ApiLibrary.isExperimental reflects MetaContract.experimental only',
      () {
        expect(_lib('package:foo/a.dart').isExperimental, isFalse);
        expect(
          _lib('package:foo/a.dart', experimental: true).isExperimental,
          isTrue,
        );
        final nonExp = ApiLibrary(
          uri: 'package:foo/b.dart',
          isPublicEntryPoint: true,
          classes: const [],
          enums: const [],
          mixins: const [],
          extensions: const [],
          extensionTypes: const [],
          functions: const [],
          typeAliases: const [],
          facets: [
            MetaContractFacet([MetaContract.immutable]),
          ],
        );
        expect(nonExp.isExperimental, isFalse);
      },
    );
  });

  group('uri_sorting', () {
    test(
      'sorts primary, stable public, experimental, src, then external URIs',
      () {
        final input = [
          _lib('dart:core'),
          _lib('package:other/other.dart'),
          _lib('package:foo/src/z.dart'),
          _lib('package:foo/src/a.dart'),
          _lib('package:foo/exp.dart', experimental: true),
          _lib('package:foo/zeta.dart'),
          _lib('package:foo/alpha.dart'),
          _lib('package:foo/foo.dart'),
        ];

        final sorted = input.sortedByUri('foo').map((l) => l.uri).toList();
        expect(sorted, [
          'package:foo/foo.dart',
          'package:foo/alpha.dart',
          'package:foo/zeta.dart',
          'package:foo/exp.dart',
          'package:foo/src/a.dart',
          'package:foo/src/z.dart',
          'dart:core',
          'package:other/other.dart',
        ]);
      },
    );

    test(
      'experimental primary entry point sorts as experimental, not primary',
      () {
        final expPrimary = UriSortKey(
          Uri.parse('package:foo/foo.dart'),
          'foo',
          isExperimental: true,
        );
        final stableOther = UriSortKey(
          Uri.parse('package:foo/other.dart'),
          'foo',
        );
        expect(stableOther.compareTo(expPrimary), lessThan(0));
      },
    );
  });

  group('member_sorting', () {
    ApiParameter param(String name, {bool isNamed = false}) => ApiParameter(
      name: name,
      type: const ApiDynamicType(),
      isRequired: !isNamed,
      isNamed: isNamed,
      isOptionalPositional: false,
      isDeprecated: false,
    );

    test('canonicalizeParameters preserves positional order and sorts named alphabetically', () {
      expect(canonicalizeParameters(const []), isEmpty);
      final result = canonicalizeParameters([
        param('zPos'),
        param('bNamed', isNamed: true),
        param('aPos'),
        param('aNamed', isNamed: true),
      ]);
      expect(result.map((p) => p.name).toList(), [
        'zPos',
        'aPos',
        'aNamed',
        'bNamed',
      ]);
    });

    test('MemberSortKey orders static before instance, unnamed constructor first, getter before setter', () {
      final staticCtorDefault = MemberSortKey.fromDeclaration(
        ApiExecutable(
          name: 'new',
          kind: ApiExecutableKind.constructor,
          typeParameters: const {},
          returnType: const ApiVoidType(),
          parameters: const [],
          isStatic: false,
        ),
      );
      final staticCtorNamed = MemberSortKey.fromDeclaration(
        ApiExecutable(
          name: 'fromJson',
          kind: ApiExecutableKind.constructor,
          typeParameters: const {},
          returnType: const ApiVoidType(),
          parameters: const [],
          isStatic: false,
        ),
      );
      final instanceGetter = MemberSortKey.fromDeclaration(
        ApiExecutable(
          name: 'value',
          kind: ApiExecutableKind.getter,
          typeParameters: const {},
          returnType: const ApiDynamicType(),
          parameters: const [],
          isStatic: false,
        ),
        isInstance: true,
      );
      final instanceSetter = MemberSortKey.fromDeclaration(
        ApiExecutable(
          name: 'value=',
          kind: ApiExecutableKind.setter,
          typeParameters: const {},
          returnType: const ApiVoidType(),
          parameters: const [],
          isStatic: false,
        ),
        isInstance: true,
      );
      final staticGetter = MemberSortKey.fromDeclaration(
        ApiExecutable(
          name: 'value',
          kind: ApiExecutableKind.getter,
          typeParameters: const {},
          returnType: const ApiDynamicType(),
          parameters: const [],
          isStatic: true,
        ),
        isInstance: true,
      );

      final keys = [
        instanceSetter,
        instanceGetter,
        staticCtorNamed,
        staticGetter,
        staticCtorDefault,
      ]..sort();

      expect(keys, [
        staticCtorDefault,
        staticCtorNamed,
        staticGetter,
        instanceGetter,
        instanceSetter,
      ]);
      expect(staticCtorDefault.compareTo(staticCtorDefault), 0);
      expect(staticCtorNamed.compareTo(staticCtorDefault), greaterThan(0));
      expect(instanceSetter.name, 'value');
      expect(instanceSetter.isSetter, isTrue);
    });
  });

  group('node', () {
    test(
      'printNodes sorts siblings and indents nested children by two spaces',
      () {
        final childB = Node<String>()..text.addAll(['child', '-b']);
        final childA = Node<String>()..text.add('child-a');
        final parent = Node<String>()
          ..text.add('root')
          ..childNodes.addAll([('b', childB), ('a', childA)]);

        final sink = StringBuffer();
        printNodes(sink, [('1', parent)]);

        expect(
          sink.toString(),
          'root\n'
          '  child-a\n'
          '  child-b\n',
        );
      },
    );
  });

  group('api_type JSON round-trip', () {
    test('round-trips every ApiType variant and rejects unknown kind', () {
      final types = <ApiType>[
        const ApiDynamicType(),
        const ApiVoidType(),
        ApiTypeParameterType(name: 'T', isNullable: true),
        ApiInterfaceType(
          name: 'List',
          libraryUri: 'dart:core',
          typeArguments: [const ApiDynamicType()],
          isNullable: true,
        ),
        ApiRecordType(
          positionalFields: [const ApiDynamicType()],
          namedFields: [
            ApiRecordNamedField(name: 'z', type: const ApiVoidType()),
            ApiRecordNamedField(name: 'a', type: const ApiDynamicType()),
          ],
          isNullable: true,
        ),
        ApiFunctionType(
          returnType: const ApiVoidType(),
          typeParameters: {'T': null, 'U': const ApiDynamicType()},
          parameters: [
            ApiParameter(
              name: 'b',
              type: const ApiDynamicType(),
              isRequired: false,
              isNamed: true,
              isOptionalPositional: false,
              isDeprecated: true,
              defaultValue: '1',
            ),
            ApiParameter(
              name: 'a',
              type: const ApiDynamicType(),
              isRequired: true,
              isNamed: true,
              isOptionalPositional: false,
              isDeprecated: false,
            ),
          ],
          isNullable: true,
        ),
      ];

      for (final t in types) {
        final json = t.toJson();
        final roundTripped = ApiType.fromJson(json);
        expect(roundTripped.toJson(), json);
      }

      expect(
        () => ApiType.fromJson({'kind': 'bogus'}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
