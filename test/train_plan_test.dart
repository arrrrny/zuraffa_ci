/// Tests for `train_plan.dart` — discovery, release kinds and the version plan.
///
/// The plan is pure: every filesystem fact arrives through [TrainFs], so the
/// tests below describe a fleet in memory and never touch the disk.
library;

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/train_plan.dart';

/// A filesystem answered from a map of path → contents.
class FakeFs implements TrainFs {
  FakeFs(
    this.files, {
    this.executables = const <String>{},
    this.dirs = const <String>{},
  });

  final Map<String, String> files;
  final Set<String> executables;
  final Set<String> dirs;

  @override
  bool fileExists(String path) => files.containsKey(path);

  @override
  bool directoryExists(String path) =>
      dirs.contains(path) || files.keys.any((key) => key.startsWith('$path/'));

  @override
  String readFile(String path) {
    final content = files[path];
    if (content == null) {
      throw StateError('no such file: $path');
    }
    return content;
  }

  @override
  bool isExecutable(String path) => executables.contains(path);

  @override
  List<String> listDirectory(String dir) {
    final names = <String>{};
    for (final key in files.keys) {
      if (!key.startsWith('$dir/')) continue;
      final rest = key.substring(dir.length + 1);
      final cut = rest.indexOf('/');
      names.add(cut < 0 ? rest : rest.substring(0, cut));
    }
    return names.toList()..sort();
  }
}

void main() {
  group('U11 discovery', () {
    test('finds a root-pubspec repo and a packages/*-only repo', () {
      final fs = FakeFs(
        <String, String>{
          '/ws/zuraffa_core/.git/HEAD': 'ref: refs/heads/master\n',
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/ws/zuraffa_core/scripts/publish.sh': '#!/bin/bash\n# --skip\n',
          '/ws/zuraffa_wasm/.git/HEAD': 'ref: refs/heads/master\n',
          '/ws/zuraffa_wasm/packages/zuraffa_wasm/pubspec.yaml':
              'name: zuraffa_wasm\nversion: 0.1.0\n',
        },
        executables: <String>{'/ws/zuraffa_core/scripts/publish.sh'},
      );

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(plan.stops.map((stop) => stop.repo), <String>[
        'zuraffa_core',
        'zuraffa_wasm',
      ]);
      final wasm = plan.stops.last;
      expect(wasm.packages.single.name, 'zuraffa_wasm');
      expect(wasm.packages.single.version, '0.1.0');
      expect(wasm.kind, ReleaseKind.pub);
    });

    test('orders by dependency tier, then by name', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa/pubspec.yaml': 'name: zuraffa\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_core/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_ui/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_ui/pubspec.yaml':
            'name: zuraffa_ui\nversion: 8.0.0-dev.50\n',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(plan.stops.map((stop) => stop.repo), <String>[
        'zuraffa_core',
        'zuraffa',
        'zuraffa_ui',
      ]);
    });

    test('a dependent in the same tier goes after what it needs', () {
      // Both are tier 5, and the dependent sorts first by name: publishing it
      // first cannot resolve, so the edge has to win over the name.
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_purchase/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_purchase/pubspec.yaml': '''
name: zuraffa_purchase_macos
version: 8.0.0-dev.51
dependencies:
  zuraffa_subscriptions: ^8.0.0-dev.51
''',
        '/ws/zuraffa_subscriptions/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_subscriptions/pubspec.yaml':
            'name: zuraffa_subscriptions\nversion: 8.0.0-dev.51\n',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(plan.stops.map((stop) => stop.repo), <String>[
        'zuraffa_subscriptions',
        'zuraffa_purchase',
      ]);
    });

    test('a cycle inside a tier still orders every stop', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_auth/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_auth/pubspec.yaml': '''
name: zuraffa_auth
version: 8.0.0-dev.51
dependencies:
  zuraffa_graphql: ^8.0.0-dev.51
''',
        '/ws/zuraffa_graphql/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_graphql/pubspec.yaml': '''
name: zuraffa_graphql
version: 8.0.0-dev.51
dependencies:
  zuraffa_auth: ^8.0.0-dev.51
''',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(plan.stops.map((stop) => stop.repo).toSet(), <String>{
        'zuraffa_auth',
        'zuraffa_graphql',
      });
      expect(plan.stops, hasLength(2));
    });

    test(
      'leaves out the private, own-line and scratch names, with the reason',
      () {
        final fs = FakeFs(<String, String>{
          '/ws/zorphy/pubspec.yaml': 'name: zorphy\nversion: 3.9.5\n',
          '/ws/zuraffa_browser/pubspec.yaml':
              'name: zuraffa_browser\nversion: 2.0.0\n',
          '/ws/zuraffa_core-pr7/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/ws/zuraffa_core/.git/HEAD': 'ref: refs/heads/master\n',
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
        });

        final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

        expect(plan.stops.map((stop) => stop.repo), <String>['zuraffa_core']);
        expect(
          plan.left.map((entry) => entry.repo),
          containsAll(<String>[
            'zorphy',
            'zuraffa_browser',
            'zuraffa_core-pr7',
          ]),
        );
        final zorphy = plan.left.firstWhere((entry) => entry.repo == 'zorphy');
        expect(zorphy.reason, contains('3.9.x'));
      },
    );

    test(
      'a second checkout of the same repo is reported, not silently dropped',
      () {
        final fs = FakeFs(<String, String>{
          '/ws/zuraffa_core/.git/HEAD': 'ref\n',
          '/ws/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
          '/releases/zuraffa_core/.git/HEAD': 'ref\n',
          '/releases/zuraffa_core/pubspec.yaml':
              'name: zuraffa_core\nversion: 8.0.0-dev.49\n',
        });

        final plan = TrainPlan.discover(
          roots: <String>['/ws', '/releases'],
          fs: fs,
        );

        expect(plan.stops, hasLength(1));
        expect(plan.stops.single.directory, '/ws/zuraffa_core');
        expect(plan.left.single.reason, contains('duplicate'));
        expect(plan.left.single.reason, contains('/ws/zuraffa_core'));
      },
    );

    test('a directory without a .git is not a repo', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: 8.0.0-dev.50\n',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(plan.stops, isEmpty);
      expect(plan.left.single.reason, contains('not a git checkout'));
    });
  });

  group('U12 release kind', () {
    TrainStop single(
      String repoName,
      Map<String, String> extra, {
      Set<String>? executables,
    }) {
      final root = '/ws/$repoName';
      final fs = FakeFs(<String, String>{
        '$root/.git/HEAD': 'ref\n',
        '$root/pubspec.yaml': 'name: $repoName\nversion: 8.0.0-dev.50\n',
        for (final entry in extra.entries) '$root/${entry.key}': entry.value,
      }, executables: executables ?? const <String>{});
      return TrainPlan.discover(roots: <String>['/ws'], fs: fs).stops.single;
    }

    test('a guarded publish script', () {
      final stop = single(
        'zuraffa_core',
        <String, String>{
          'scripts/publish.sh': '#!/bin/bash\n# honours --skip\n',
        },
        executables: <String>{'/ws/zuraffa_core/scripts/publish.sh'},
      );

      expect(stop.kind, ReleaseKind.publishScript);
    });

    test('a release script that takes an environment', () {
      final stop = single(
        'zuraffa_auth',
        <String, String>{
          'scripts/release.sh':
              '#!/bin/bash\nusage: release.sh <environment>\n',
        },
        executables: <String>{'/ws/zuraffa_auth/scripts/release.sh'},
      );

      expect(stop.kind, ReleaseKind.releaseScript);
    });

    test('a workspace is a repo with more than one publishable member', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_tesseract/.git/HEAD': 'ref\n',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml':
            'name: zuraffa_tesseract\nversion: 8.0.0-dev.49\n',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract_download/pubspec.yaml':
            'name: zuraffa_tesseract_download\nversion: 8.0.0-dev.49\n',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract_example/pubspec.yaml':
            'name: zuraffa_tesseract_example\nversion: 8.0.0-dev.49\n'
            'publish_to: none\n',
      });

      final stop = TrainPlan.discover(
        roots: <String>['/ws'],
        fs: fs,
      ).stops.single;

      expect(stop.kind, ReleaseKind.workspace);
      expect(stop.packages.map((package) => package.name), <String>[
        'zuraffa_tesseract',
        'zuraffa_tesseract_download',
      ]);
    });

    test('a repo with no publishable package and no script is none', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_demo/.git/HEAD': 'ref\n',
        '/ws/zuraffa_demo/pubspec.yaml':
            'name: zuraffa_demo\nversion: 0.0.1\npublish_to: none\n',
      });

      final stop = TrainPlan.discover(
        roots: <String>['/ws'],
        fs: fs,
      ).stops.single;

      expect(stop.kind, ReleaseKind.none);
      expect(stop.packages, isEmpty);
    });
  });

  group('U13 version plan', () {
    TrainPlan fleet({String version = '8.0.0-dev.50'}) => TrainPlan.discover(
      roots: <String>['/ws'],
      fs: FakeFs(<String, String>{
        for (final repo in <String>[
          'zuraffa_core',
          'zuraffa_ui',
          'zuraffa_wasm',
          'zuraffa_widgets',
          'zuraffa_tesseract',
        ])
          '/ws/$repo/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_core/pubspec.yaml':
            'name: zuraffa_core\nversion: $version\n',
        '/ws/zuraffa_ui/pubspec.yaml': 'name: zuraffa_ui\nversion: $version\n',
        '/ws/zuraffa_wasm/packages/zuraffa_wasm/pubspec.yaml':
            'name: zuraffa_wasm\nversion: $version\n',
        '/ws/zuraffa_widgets/pubspec.yaml':
            'name: zuraffa_widgets\nversion: 2.4.1\n',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml':
            'name: zuraffa_tesseract\nversion: $version\n',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract_ffi/pubspec.yaml':
            'name: zuraffa_tesseract_ffi\nversion: $version\n',
      }),
    );

    test('bumps the 8.0.0 line and leaves an own-line package alone', () {
      final targets = planVersions(fleet(), fleetVersion: '8.0.0-dev.51');

      String? targetOf(String repo) =>
          targets.firstWhere((target) => target.stop.repo == repo).version;

      expect(targetOf('zuraffa_core'), '8.0.0-dev.51');
      expect(targetOf('zuraffa_ui'), '8.0.0-dev.51');
      expect(targetOf('zuraffa_widgets'), isNull);
      final widgets = targets.firstWhere(
        (target) => target.stop.repo == 'zuraffa_widgets',
      );
      expect(widgets.reason, contains('own line'));
    });

    test('honours --version-for over the fleet target', () {
      final targets = planVersions(
        fleet(),
        fleetVersion: '8.0.0-dev.51',
        versionFor: <String, String>{'zuraffa_widgets': '2.5.0'},
      );

      final widgets = targets.firstWhere(
        (target) => target.stop.repo == 'zuraffa_widgets',
      );
      expect(widgets.version, '2.5.0');
      expect(widgets.reason, contains('--version-for'));
    });

    test(
      'a workspace member with no root version still takes the fleet target',
      () {
        final targets = planVersions(fleet(), fleetVersion: '8.0.0-dev.51');

        final tesseract = targets.firstWhere(
          (target) => target.stop.repo == 'zuraffa_tesseract',
        );
        expect(tesseract.version, '8.0.0-dev.51');
      },
    );

    test('no fleet target means no bump at all', () {
      final targets = planVersions(fleet());

      expect(targets.every((target) => target.version == null), isTrue);
    });
  });

  group('U14 federated bump', () {
    test('moves every member and the members constraints on each other', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_tesseract/.git/HEAD': 'ref: refs/heads/master\n',
        '/ws/zuraffa_tesseract/pubspec.yaml': '''
name: workspace_root
publish_to: none
environment:
  sdk: ^3.8.0
''',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract/pubspec.yaml': '''
name: zuraffa_tesseract
version: 8.0.0-dev.49
dependencies:
  zuraffa_tesseract_ffi: ^8.0.0-dev.49
''',
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract/lib/src/version.dart':
            "const String version = '8.0.0-dev.49';\n",
        '/ws/zuraffa_tesseract/packages/zuraffa_tesseract_ffi/pubspec.yaml': '''
name: zuraffa_tesseract_ffi
version: 8.0.0-dev.49
dependencies:
  zuraffa_tesseract: ^8.0.0-dev.49
''',
      });

      final stop = TrainPlan.discover(
        roots: <String>['/ws'],
        fs: fs,
      ).stops.single;
      final rewrites = versionRewrites(
        stop: stop,
        version: '8.0.0-dev.50',
        fs: fs,
        otherPaths: <String>[
          '/ws/zuraffa_tesseract/packages/zuraffa_tesseract/lib/src/version.dart',
        ],
      );

      expect(
        rewrites[p.join(
          '/ws/zuraffa_tesseract/packages',
          'zuraffa_tesseract',
          'pubspec.yaml',
        )],
        contains('version: 8.0.0-dev.50'),
      );
      expect(
        rewrites[p.join(
          '/ws/zuraffa_tesseract/packages',
          'zuraffa_tesseract',
          'pubspec.yaml',
        )],
        contains('zuraffa_tesseract_ffi: ^8.0.0-dev.50'),
      );
      expect(
        rewrites[p.join(
          '/ws/zuraffa_tesseract/packages',
          'zuraffa_tesseract_ffi',
          'pubspec.yaml',
        )],
        contains('zuraffa_tesseract: ^8.0.0-dev.50'),
      );
      expect(
        rewrites[p.join(
          '/ws/zuraffa_tesseract/packages',
          'zuraffa_tesseract',
          'lib/src/version.dart',
        )],
        contains("version = '8.0.0-dev.50'"),
      );
    });

    test(
      'leaves a foreign constraint, and a caret range on another package',
      () {
        final fs = FakeFs(<String, String>{
          '/ws/zuraffa/.git/HEAD': 'ref: refs/heads/master\n',
          '/ws/zuraffa/pubspec.yaml': '''
name: zuraffa
version: 8.0.0-dev.49
dependencies:
  zuraffa_core: ^8.0.0-dev.49
  http: ^1.2.0
''',
        });

        final stop = TrainPlan.discover(
          roots: <String>['/ws'],
          fs: fs,
        ).stops.single;
        final rewrites = versionRewrites(
          stop: stop,
          version: '8.0.0-dev.50',
          fs: fs,
        );

        final content = rewrites[p.join('/ws/zuraffa', 'pubspec.yaml')]!;
        expect(content, contains('version: 8.0.0-dev.50'));
        // A single-package repo only rewrites its dependencies on its own name;
        // the fleet-wide constraint bump is the job of the repo that owns them.
        expect(content, contains('zuraffa_core: ^8.0.0-dev.49'));
        expect(content, contains('http: ^1.2.0'));
      },
    );
  });

  group('U15 worktree and YAML parsing edges', () {
    test(
      'a git worktree (a .git file, not a directory) is discovered as a stop',
      () {
        final fs = FakeFs(<String, String>{
          // In a worktree `.git` is a regular file pointing at the common dir,
          // not a directory — the old guard rejected every checkout like this.
          '/ws/zuraffa_wt/.git': 'gitdir: /main/zuraffa_wt/.git/worktrees/wt\n',
          '/ws/zuraffa_wt/pubspec.yaml':
              'name: zuraffa_wt\nversion: 8.0.0-dev.50\n',
        });

        final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

        expect(plan.stops.map((stop) => stop.repo), <String>['zuraffa_wt']);
        expect(plan.stops.single.version, '8.0.0-dev.50');
        expect(plan.left, isEmpty);
      },
    );

    test('_orderWithinTiers honors a 4-space-indented dep and a dev_dependencies edge', () {
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_zzz/.git/HEAD': 'ref\n',
        '/ws/zuraffa_zzz/pubspec.yaml':
            'name: zuraffa_zzz\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_aaa/.git/HEAD': 'ref\n',
        // 4-space indentation: the old 2-space-only hand parser missed this edge.
        '/ws/zuraffa_aaa/pubspec.yaml': '''
name: zuraffa_aaa
version: 8.0.0-dev.50
dependencies:
    zuraffa_zzz: ^8.0.0-dev.50
''',
        '/ws/zuraffa_www/.git/HEAD': 'ref\n',
        '/ws/zuraffa_www/pubspec.yaml':
            'name: zuraffa_www\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_mmm/.git/HEAD': 'ref\n',
        // dev_dependencies, which the old hand parser never read at all.
        '/ws/zuraffa_mmm/pubspec.yaml': '''
name: zuraffa_mmm
version: 8.0.0-dev.50
dev_dependencies:
  zuraffa_www: ^8.0.0-dev.50
''',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);
      final order = plan.stops.map((stop) => stop.repo).toList();

      expect(
        order,
        containsAll(<String>[
          'zuraffa_zzz',
          'zuraffa_aaa',
          'zuraffa_www',
          'zuraffa_mmm',
        ]),
      );
      // aaa depends on zzz through the 4-space-indented dependency...
      expect(
        order.indexOf('zuraffa_zzz'),
        lessThan(order.indexOf('zuraffa_aaa')),
      );
      // ...and mmm depends on www through dev_dependencies.
      expect(
        order.indexOf('zuraffa_www'),
        lessThan(order.indexOf('zuraffa_mmm')),
      );
    });

    test('a quoted version scalar parses without its quotes', () {
      for (final quoted in <String>['"1.2.3"', "'1.2.3'"]) {
        final fs = FakeFs(<String, String>{
          '/ws/zuraffa_qt/.git/HEAD': 'ref\n',
          '/ws/zuraffa_qt/pubspec.yaml': 'name: zuraffa_qt\nversion: $quoted\n',
        });

        final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

        expect(
          plan.stops.single.version,
          '1.2.3',
          reason: 'version: $quoted should parse as 1.2.3',
        );
      }
      // An unquoted single-character value is returned as-is: the
      // quote-stripping guard must not touch it.
      final fs1 = FakeFs(<String, String>{
        '/ws/zuraffa_qt1/.git/HEAD': 'ref\n',
        '/ws/zuraffa_qt1/pubspec.yaml': 'name: zuraffa_qt1\nversion: 1\n',
      });
      expect(
        TrainPlan.discover(
          roots: <String>['/ws'],
          fs: fs1,
        ).stops.single.version,
        '1',
      );
    });

    test(
      'versionRewrites scopes caret rewrites to the dependency sections',
      () {
        final fs = FakeFs(<String, String>{
          '/ws/zuraffa_ws/.git/HEAD': 'ref\n',
          '/ws/zuraffa_ws/pubspec.yaml': '''
name: zuraffa_ws
publish_to: none

# workspace root
dependencies:
  pkg_a: ^1.0.0
  pkg_b: 1.0.0
  http: ^1.2.0
dev_dependencies:
  pkg_b: ^1.0.0
dependency_overrides:
  pkg_a: ^1.0.0
executables:
  pkg_a: ^1.0.0
custom_section:
  pkg_a: ^1.0.0
''',
          '/ws/zuraffa_ws/packages/pkg_a/pubspec.yaml':
              'name: pkg_a\nversion: 1.0.0',
          '/ws/zuraffa_ws/packages/pkg_b/pubspec.yaml':
              'name: pkg_b\nversion: 1.0.0\n',
        });

        final stop = TrainPlan.discover(
          roots: <String>['/ws'],
          fs: fs,
        ).stops.single;
        final rewrites = versionRewrites(stop: stop, version: '2.0.0', fs: fs);

        expect(
          rewrites[p.join('/ws/zuraffa_ws', 'pubspec.yaml')],
          '''
name: zuraffa_ws
publish_to: none

# workspace root
dependencies:
  pkg_a: ^2.0.0
  pkg_b: 1.0.0
  http: ^1.2.0
dev_dependencies:
  pkg_b: ^2.0.0
dependency_overrides:
  pkg_a: ^2.0.0
executables:
  pkg_a: ^1.0.0
custom_section:
  pkg_a: ^1.0.0
''',
          reason:
              'only caret constraints inside dependencies/dev_dependencies/'
              'dependency_overrides are rewritten; executables/custom sections '
              'and the non-caret pkg_b constraint are left untouched',
        );

        // A pubspec with no trailing newline keeps none: the rewrite preserves
        // the file's exact trailing newline instead of adding or stripping one.
        expect(
          rewrites[p.join('/ws/zuraffa_ws/packages', 'pkg_a', 'pubspec.yaml')],
          'name: pkg_a\nversion: 2.0.0',
          reason: 'trailing newline preserved (none in the input)',
        );
      },
    );

    test('an unusable pubspec yields no dependencies instead of throwing', () {
      // (a) invalid YAML in the dependencies block -> loadYaml throws YamlException
      // (b) valid YAML but a non-map root (literal block scalar) -> returns {}
      // (c) a dependencies section that is not a mapping -> skipped, not a throw
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_bad_yaml/.git/HEAD': 'ref\n',
        '/ws/zuraffa_bad_yaml/pubspec.yaml':
            'name: zuraffa_bad_yaml\nversion: 8.0.0-dev.50\n'
            'dependencies: [unclosed\n',
        '/ws/zuraffa_nomap/.git/HEAD': 'ref\n',
        '/ws/zuraffa_nomap/pubspec.yaml':
            '|\nname: zuraffa_nomap\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_bad_section/.git/HEAD': 'ref\n',
        '/ws/zuraffa_bad_section/pubspec.yaml':
            'name: zuraffa_bad_section\nversion: 8.0.0-dev.50\n'
            'dependencies: notamap\n',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);

      expect(
        plan.stops.map((stop) => stop.repo),
        containsAll(<String>[
          'zuraffa_bad_yaml',
          'zuraffa_nomap',
          'zuraffa_bad_section',
        ]),
      );
      for (final stop in plan.stops) {
        expect(stop.packages, isNotEmpty, reason: stop.repo);
      }
    });

    test('a non-string dependency key is skipped, not crashed on', () {
      // The int key `123` must be ignored; the string key still orders the edge.
      final fs = FakeFs(<String, String>{
        '/ws/zuraffa_anchor/.git/HEAD': 'ref\n',
        '/ws/zuraffa_anchor/pubspec.yaml':
            'name: zuraffa_anchor\nversion: 8.0.0-dev.50\n',
        '/ws/zuraffa_nokey/.git/HEAD': 'ref\n',
        '/ws/zuraffa_nokey/pubspec.yaml': '''
name: zuraffa_nokey
version: 8.0.0-dev.50
dependencies:
  123: ^1.0.0
  zuraffa_anchor: ^1.0.0
''',
      });

      final plan = TrainPlan.discover(roots: <String>['/ws'], fs: fs);
      final order = plan.stops.map((stop) => stop.repo).toList();

      expect(order, containsAll(<String>['zuraffa_anchor', 'zuraffa_nokey']));
      // The string key counted; the int key did not crash the parse.
      expect(
        order.indexOf('zuraffa_anchor'),
        lessThan(order.indexOf('zuraffa_nokey')),
      );
    });
  });
}
