part of 'train_plan.dart';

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

/// The `packages/*` directories of [repo] that carry a pubspec.
List<String> _memberDirectories(String repo, TrainFs fs) {
  final packages = p.join(repo, 'packages');
  return <String>[
    for (final name in fs.listDirectory(packages))
      if (fs.fileExists(p.join(packages, name, 'pubspec.yaml')))
        p.join(packages, name),
  ];
}

/// The publishable package at [directory], unless it is `publish_to: none` or
/// carries no name.
Iterable<TrainPackage> _packageAt(String directory, TrainFs fs) sync* {
  final spec = p.join(directory, 'pubspec.yaml');
  if (!fs.fileExists(spec)) {
    return;
  }
  final content = fs.readFile(spec);
  if (RegExp(r'^publish_to:\s*none\s*$', multiLine: true).hasMatch(content)) {
    return;
  }
  final name = _pubspecValue(content, 'name');
  if (name == null) {
    return;
  }
  yield TrainPackage(
    name: name,
    directory: directory,
    version: _pubspecValue(content, 'version'),
  );
}

/// The `version` of a repo: the head package's version.
ReleaseKind _releaseKind(
  String directory,
  List<TrainPackage> packages,
  TrainFs fs,
) {
  final publish = p.join(directory, 'scripts', 'publish.sh');
  if (fs.isExecutable(publish) &&
      fs.fileExists(publish) &&
      fs.readFile(publish).contains('--skip')) {
    return ReleaseKind.publishScript;
  }
  final release = p.join(directory, 'scripts', 'release.sh');
  if (fs.isExecutable(release) &&
      fs.fileExists(release) &&
      fs.readFile(release).contains('<environment>')) {
    return ReleaseKind.releaseScript;
  }
  if (packages.length > 1) {
    return ReleaseKind.workspace;
  }
  if (packages.length == 1) {
    return ReleaseKind.pub;
  }
  return ReleaseKind.none;
}

/// One `key: value` line of a pubspec, without a full YAML parse: the train
/// rewrites single lines and must not reformat the rest of the file.
String? _pubspecValue(String content, String key) {
  final match = RegExp(
    '^$key:[ \t]*(\\S+)[ \t]*\$',
    multiLine: true,
  ).firstMatch(content);
  return match?.group(1);
}
