part of '../train_plan.dart';

/// Sorts [stops] by tier, and inside a tier by what depends on what.
///
/// A tier is not an order: `zuraffa_purchase_macos` runtime-depends on
/// `zuraffa_subscriptions`, and both sit in tier 5. Sorting that tier
/// alphabetically publishes the dependent first, which cannot resolve — its
/// constraint names a version nothing serves yet — and the train reports a
/// repo red for a publish that is only waiting its turn. Within a tier the
/// edge wins; name order breaks the remaining ties, so the order stays
/// deterministic.
List<TrainStop> _orderWithinTiers(List<TrainStop> stops, TrainFs fs) {
  final owner = <String, String>{
    for (final stop in stops)
      for (final package in stop.packages) package.name: stop.repo,
  };
  final deps = <String, Set<String>>{};
  for (final stop in stops) {
    final needs = <String>{};
    for (final package in stop.packages) {
      final spec = p.join(package.directory, 'pubspec.yaml');
      if (!fs.fileExists(spec)) continue;
      for (final dep in _declaredDependencies(fs.readFile(spec))) {
        final owner_ = owner[dep];
        if (owner_ != null && owner_ != stop.repo) needs.add(owner_);
      }
    }
    deps[stop.repo] = needs;
  }

  final byTier = <int, List<TrainStop>>{};
  for (final stop in stops) {
    byTier.putIfAbsent(stop.tier, () => <TrainStop>[]).add(stop);
  }

  final ordered = <TrainStop>[];
  for (final tier in byTier.keys.toList()..sort()) {
    final tierStops = byTier[tier]!..sort((a, b) => a.repo.compareTo(b.repo));
    final placed = <String>{};
    final queue = <TrainStop>[];
    // Repeatedly take the stops whose same-tier dependencies are already
    // placed. A cycle (or a shared mutual dependency) falls back to name order
    // for what is left, so this can never drop a stop.
    while (queue.length < tierStops.length) {
      var progressed = false;
      for (final stop in tierStops) {
        if (placed.contains(stop.repo)) continue;
        final needs = deps[stop.repo] ?? const <String>{};
        final blocked = needs.any(
          (dep) =>
              !placed.contains(dep) &&
              tierStops.any((candidate) => candidate.repo == dep),
        );
        if (blocked) continue;
        placed.add(stop.repo);
        queue.add(stop);
        progressed = true;
      }
      if (!progressed) {
        for (final stop in tierStops) {
          if (placed.contains(stop.repo)) continue;
          placed.add(stop.repo);
          queue.add(stop);
        }
      }
    }
    ordered.addAll(queue);
  }
  return ordered;
}

/// The package names a pubspec declares under `dependencies`.
Set<String> _declaredDependencies(String pubspec) {
  final names = <String>{};
  var inside = false;
  for (final line in const LineSplitter().convert(pubspec)) {
    if (RegExp(r'^dependencies:').hasMatch(line)) {
      inside = true;
      continue;
    }
    if (RegExp(r'^\S').hasMatch(line)) {
      inside = false;
      continue;
    }
    if (!inside) continue;
    final match = RegExp(r'^\s{2}([a-z0-9_]+):').firstMatch(line);
    if (match != null) names.add(match.group(1)!);
  }
  return names;
}

/// The dependency tier of [repo]: 1 is published first.
int tierOf(String repo) {
  const tiers = <int, List<String>>{
    1: <String>['zuraffa_core'],
    2: <String>['zuraffa_codegen', 'zuraffa_ci', 'zuraffa_mutation_gate'],
    3: <String>['zuraffa'],
    4: <String>['zuraffa_flutter', 'zuraffa_ui'],
    5: <String>[
      'zuraffa_graphql',
      'zuraffa_vendure',
      'zuraffa_storage',
      'zuraffa_session',
      'zuraffa_permissions',
      'zuraffa_notifications',
      'zuraffa_intents',
      'zuraffa_observability',
      'zuraffa_purchase',
      'zuraffa_subscriptions',
      'zuraffa_auth',
      'zuraffa_markdown',
      'zuraffa_minio',
      'zuraffa_tui',
      'zuraffa_messaging',
    ],
    6: <String>[
      'zuraffa_wasm',
      'zuraffa_ffi',
      'zuraffa_tesseract',
      'zuraffa_ocr',
      'zuraffa_inappwebview',
      'zuraffa_webview',
      'zuraffa_file_picker',
      'zuraffa_commerce',
      'zuraffa_agent',
      'zuraffa_dashboard',
      'zuraffa_html_to_markdown_ffi',
      'zuraffa_code_editor',
      'zuraffa_widgets',
    ],
  };
  for (final entry in tiers.entries) {
    if (entry.value.contains(repo)) {
      return entry.key;
    }
  }
  return 7;
}

/// A scratch checkout of a repo — `foo-pr7`, `foo-master`, `foo-shard2`,
/// `foo-fix3` — never a release candidate.
bool isScratchCheckout(String repo) =>
    RegExp(r'-(pr\d+|master|shard\d*|fix\d+)$').hasMatch(repo);

/// Why [repo] is out of the train, or null when it is in it.
String? exclusionReason(String repo) {
  final declared = trainExclusions[repo];
  if (declared != null) {
    return declared;
  }
  if (isScratchCheckout(repo)) {
    return 'scratch checkout, not a release candidate';
  }
  return null;
}

/// A discovery result: the stops, in publish order, and the candidates left out.
class TrainPlan {
  const TrainPlan({required this.stops, required this.left});

  /// The stops, in dependency order.
  final List<TrainStop> stops;

  /// The candidates that were left out, sorted by repo.
  final List<TrainLeft> left;

  /// Discovers the fleet under [roots].
  ///
  /// A candidate is a git checkout whose directory name starts `zuraffa` or
  /// `zorphy` and which carries either a root pubspec or `packages/*/pubspec.yaml`.
  static TrainPlan discover({
    required List<String> roots,
    required TrainFs fs,
  }) {
    final stops = <TrainStop>[];
    final left = <TrainLeft>[];
    final seen = <String>{};
    final kept = <String, String>{};

    for (final root in roots) {
      for (final name in fs.listDirectory(root)) {
        if (!name.startsWith('zuraffa') && !name.startsWith('zorphy')) {
          continue;
        }
        final directory = p.join(root, name);
        if (!seen.add(name)) {
          final first = kept[name];
          if (first != null) {
            left.add(
              TrainLeft(
                repo: name,
                reason:
                    'duplicate checkout at $directory '
                    '(already training $first)',
              ),
            );
          }
          continue;
        }
        final reason = exclusionReason(name);
        if (reason != null) {
          left.add(TrainLeft(repo: name, reason: reason));
          continue;
        }
        if (!fs.directoryExists(directory)) {
          continue;
        }
        final hasRootPubspec = fs.fileExists(p.join(directory, 'pubspec.yaml'));
        final members = _memberDirectories(directory, fs);
        if (!hasRootPubspec && members.isEmpty) {
          continue;
        }
        if (!fs.directoryExists(p.join(directory, '.git'))) {
          left.add(TrainLeft(repo: name, reason: 'not a git checkout'));
          continue;
        }
        final packages = <TrainPackage>[
          if (hasRootPubspec) ..._packageAt(directory, fs),
          for (final member in members) ..._packageAt(member, fs),
        ];
        stops.add(
          TrainStop(
            repo: name,
            directory: directory,
            tier: tierOf(name),
            kind: _releaseKind(directory, packages, fs),
            packages: packages,
          ),
        );
        kept[name] = directory;
      }
    }

    final ordered = _orderWithinTiers(stops, fs);
    stops
      ..clear()
      ..addAll(ordered);
    left.sort((a, b) => a.repo.compareTo(b.repo));
    return TrainPlan(stops: stops, left: left);
  }

  /// The stops selected by `--only`, a list of names or name prefixes.
  List<TrainStop> selected({List<String> only = const <String>[]}) {
    if (only.isEmpty) {
      return stops;
    }
    return stops
        .where(
          (stop) => only.any(
            (want) => stop.repo == want || stop.repo.startsWith(want),
          ),
        )
        .toList();
  }
}
