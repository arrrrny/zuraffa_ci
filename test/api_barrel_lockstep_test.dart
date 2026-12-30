// Regression test for issue #333: the fleet-release (`train_*`), `status*`,
// `sweep_progress`, and `command_progress` subsystems must be reachable
// through the primary barrel `package:zuraffa_ci/zuraffa_ci.dart`, and api.txt
// must match the barrel exactly.
//
// `barrelTypes` references every class/enum through the barrel, so a missing
// export fails this file's compilation. The parsed `zuraffaCiExports()`
// asserts the brief's `containsAll` shape over the `show` lists (covering
// functions/getters and typedefs too). The typedefs are types, not values, so
// they get compile-time proof via type-annotated locals. The lockstep test
// re-runs the analyzer-backed api.txt comparison.

import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/api_summary/api_summary.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// Every class/enum the six root libraries expose, referenced through the
/// barrel (analyzer-derived via api_summary JSON). 26 classes + 6 enums.
final barrelTypes = <Type>[
  // train_plan.dart
  TrainFs,
  LocalTrainFs,
  TrainLeft,
  TrainPackage,
  TrainPlan,
  TrainStop,
  TrainTarget,
  ReleaseKind,
  // train_runner.dart
  HostedTrainRegistry,
  LocalTrainIo,
  PublishAttempt,
  TrainIo,
  TrainRecord,
  TrainRegistry,
  TrainRunner,
  TrainSummary,
  StopOutcome,
  // sweep_progress.dart
  ShardProgress,
  SweepProgress,
  SweepTotals,
  ShardState,
  // release_audit.dart
  ReleaseAudit,
  ReleaseFinding,
  ReleaseVerdict,
  // status.dart
  OperationStatus,
  ProcessSample,
  StatusProbe,
  OperationVerdict,
  // command_progress.dart
  CommandCounter,
  LocalRunHandle,
  RunHandle,
  CommandProfile,
];

/// The symbol names the primary barrel exports, collected from its `show`
/// lists (multi-line aware).
Set<String> zuraffaCiExports() {
  final src = File('lib/zuraffa_ci.dart').readAsStringSync();
  final names = <String>{};
  final exportRe = RegExp(r"export\s+'[^']+'\s*show\s+([^;]+);", dotAll: true);
  for (final m in exportRe.allMatches(src)) {
    for (final token in m[1]!.split(',')) {
      final name = token.trim();
      if (name.isNotEmpty) names.add(name);
    }
  }
  return names;
}

void main() {
  test(
    'issue #333: the primary barrel exports every new public declaration',
    () {
      // Compile-time: barrelTypes references every class/enum through the
      // barrel; a missing export fails compilation above.
      expect(barrelTypes, isNotEmpty);

      // Brief shape: every new symbol — classes, enums, functions/getters and
      // typedefs — appears in a barrel `show` list.
      expect(
        zuraffaCiExports(),
        containsAll([
          // train_plan.dart
          'LocalTrainFs',
          'TrainFs',
          'TrainLeft',
          'TrainPackage',
          'TrainPlan',
          'TrainStop',
          'TrainTarget',
          'ReleaseKind',
          'trainExclusions',
          'exclusionReason',
          'isScratchCheckout',
          'planVersions',
          'tierOf',
          'versionRewrites',
          // train_runner.dart
          'HostedTrainRegistry',
          'LocalTrainIo',
          'PublishAttempt',
          'TrainIo',
          'TrainRecord',
          'TrainRegistry',
          'TrainRunner',
          'TrainSummary',
          'StopOutcome',
          'alreadyExistsSince',
          'buildGroupCommand',
          'runTrainCommand',
          'Pause',
          // sweep_progress.dart
          'ShardProgress',
          'SweepProgress',
          'SweepTotals',
          'ShardState',
          'parseEta',
          'runSweepProgressCommand',
          'sweepRunnerAlive',
          // release_audit.dart
          'ReleaseAudit',
          'ReleaseFinding',
          'ReleaseVerdict',
          'isMemberPubspec',
          'pubspecField',
          'registryLabel',
          'splitPrefixes',
          'unpublishable',
          'GitStep',
          // status.dart
          'OperationStatus',
          'ProcessSample',
          'StatusProbe',
          'OperationVerdict',
          'isProgressEventDocument',
          'normalizeStatusDocument',
          'parseCpuTime',
          'parseElapsed',
          'parseProcessTable',
          'processTreeCpuTime',
          'renderSeconds',
          'renderStatusDocument',
          'sampleProcessTreeCpu',
          // command_progress.dart
          'CommandCounter',
          'LocalRunHandle',
          'RunHandle',
          'CommandProfile',
          'describeLog',
          'profileFor',
          'readStatusFile',
          'runCommand',
          'spawnLocal',
          'SpawnFn',
        ]),
      );
    },
  );

  test('issue #333: the typedefs are exported through the barrel', () {
    // Compile-time: a typedef is a type, not a value; these annotations fail
    // to compile unless Pause/GitStep/SpawnFn are exported from the barrel.
    Pause? pauseFn;
    GitStep? gitStepFn;
    SpawnFn? spawnFn;
    expect(pauseFn, isNull);
    expect(gitStepFn, isNull);
    expect(spawnFn, isNull);
  });

  test('issue #333: api.txt matches the primary barrel (lockstep)', () async {
    await expectApiSummaryClean(
      packagePath: Directory.current.path,
      goldenFilePath: 'api.txt',
    );
  });
}
