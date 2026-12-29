part of '../manifest_check.dart';

void _checkRegistryLaw(
  String root,
  List<_ManifestPackage> packages,
  List<ManifestViolation> violations,
  Set<String> pubZuzuDevPackages,
) {
  final zuzuHosted = <String>{
    for (final name in pubZuzuDevPackages)
      if (!ManifestCheck.isDualHostAllowed(name)) name,
  };
  for (final package in packages) {
    final name = package.name;
    if (name != null &&
        _publishHost(package.doc) == ManifestCheck.pubZuzuDevHost &&
        !ManifestCheck.isDualHostAllowed(name)) {
      zuzuHosted.add(name);
    }
  }

  for (final package in packages) {
    final name = package.name;
    if (name == null) continue;
    final publishHost = _publishHost(package.doc);
    final publishesToZuzu = publishHost == ManifestCheck.pubZuzuDevHost;
    if (ManifestCheck.isPubDevExclusive(name) &&
        publishesToZuzu &&
        !ManifestCheck.isDualHostAllowed(name)) {
      violations.add(
        ManifestViolation(
          path: package.path,
          message:
              "registry rule 'dual-host-drift': pub.dev-only package "
              "'$name' must not declare publish_to: ${ManifestCheck.pubZuzuDevHost}",
        ),
      );
    } else if (!publishesToZuzu && zuzuHosted.contains(name)) {
      // A pub.dev-only name on the catalogue is the drift itself; asking it
      // to declare publish_to would contradict the rule above.
      final pubDevOnly =
          ManifestCheck.isPubDevExclusive(name) &&
          !ManifestCheck.isDualHostAllowed(name);
      violations.add(
        ManifestViolation(
          path: package.path,
          message: pubDevOnly
              ? "registry rule 'dual-host-drift': pub.dev-only package "
                    "'$name' must not exist on ${ManifestCheck.pubZuzuDevHost}"
              : "registry rule 'dual-host-drift': package '$name' exists "
                    'on pub.zuzu.dev but this pubspec does not declare '
                    'publish_to: ${ManifestCheck.pubZuzuDevHost}',
        ),
      );
    }

    final isPubDevPackage =
        publishHost == null || publishHost == ManifestCheck.pubDevHost;
    for (final document in _documents(root, package)) {
      for (final section in _dependencySections) {
        final entries = document.doc[section];
        if (entries is! YamlMap) continue;
        for (final entry in entries.entries) {
          final dependency = entry.key;
          if (dependency is! String) continue;
          if (ManifestCheck.isPubDevExclusive(dependency) &&
              !ManifestCheck.isDualHostAllowed(dependency)) {
            if (section == 'dependency_overrides') {
              violations.add(
                ManifestViolation(
                  path: document.path,
                  message:
                      "registry rule "
                      "'zuzu-override-of-pubdev-package': "
                      "dependency_overrides must not target pub.dev-only "
                      "package '$dependency'",
                ),
              );
            } else if (_hostedUrl(entry.value) ==
                ManifestCheck.pubZuzuDevHost) {
              violations.add(
                ManifestViolation(
                  path: document.path,
                  message:
                      "registry rule "
                      "'zuzu-override-of-pubdev-package': pub.dev-only "
                      "package '$dependency' is hosted on ${ManifestCheck.pubZuzuDevHost}",
                ),
              );
            }
          }
          if (isPubDevPackage &&
              zuzuHosted.contains(dependency) &&
              _resolvesThroughRegistry(entry.value)) {
            violations.add(
              ManifestViolation(
                path: document.path,
                message:
                    "registry rule 'reverse-registry-leakage': pub.dev "
                    "package '$name' depends on '$dependency', which is "
                    'hosted on ${ManifestCheck.pubZuzuDevHost}',
              ),
            );
          }
        }
      }
    }
  }
}

Iterable<_ManifestDocument> _documents(
  String root,
  _ManifestPackage package,
) sync* {
  yield _ManifestDocument(package.path, package.doc);
  final overrides = _committedOverrides(package.directory);
  if (overrides == null) return;
  final doc = _readYaml(overrides);
  if (doc == null) return;
  yield _ManifestDocument(p.relative(overrides.path, from: root), doc);
}

Set<String>? _registry(String root, String path) {
  final file = File(p.isAbsolute(path) ? path : p.join(root, path));
  final doc = _readYamlValue(file);
  final entries = doc is YamlMap
      ? (doc['pub_zuzu_dev'] ?? doc['packages'])
      : doc;
  if (entries is! YamlList) return null;
  final names = <String>{};
  for (final entry in entries) {
    if (entry is! String) return null;
    names.add(entry);
  }
  return names;
}

Future<({Set<String> hosted, List<String> unreachable})> _probeZuzuRegistry(
  http.Client client,
  Duration timeout,
  List<_ManifestPackage> packages,
) async {
  final candidates = <String>{
    for (final package in packages)
      if (package.name != null) package.name!,
  }.toList();
  final results = await Future.wait(
    candidates.map((name) => _isOnZuzuDev(client, timeout, name)),
  );
  final hosted = <String>{};
  final unreachable = <String>[];
  for (var i = 0; i < candidates.length; i++) {
    final result = results[i];
    if (result == true) {
      hosted.add(candidates[i]);
    } else if (result == null) {
      unreachable.add(candidates[i]);
    }
  }
  return (hosted: hosted, unreachable: unreachable);
}

Future<bool?> _isOnZuzuDev(
  http.Client client,
  Duration timeout,
  String name,
) async {
  try {
    final response = await client
        .get(Uri.parse('${ManifestCheck.pubZuzuDevHost}/api/packages/$name'))
        .timeout(timeout);
    if (response.statusCode == 200) return true;
    if (response.statusCode == 404) return false;
    // Any other status (429, 5xx, ...) is unknown, not absent: the caller
    // must fail closed rather than treat the package as not hosted.
    return null;
  } on Exception {
    // Timeout, transport error, etc. — unknown, not absent.
    return null;
  }
}

bool _resolvesThroughRegistry(Object? entry) {
  // A bare `foo:` in YAML is null; pub resolves it as `foo: any` from the
  // default registry, so it resolves through the registry like any other
  // version constraint.
  if (entry == null || entry is String) return true;
  if (entry is! YamlMap) return false;
  if (entry.containsKey('path') ||
      entry.containsKey('git') ||
      entry.containsKey('sdk')) {
    return false;
  }
  return entry.containsKey('hosted') || entry.containsKey('version');
}

String? _hostedUrl(Object? entry) {
  if (entry is! YamlMap) return null;
  final hosted = entry['hosted'];
  if (hosted is String) return _normalizeHost(hosted);
  if (hosted is YamlMap && hosted['url'] is String) {
    return _normalizeHost(hosted['url'] as String);
  }
  return null;
}

String? _publishHost(YamlMap doc) {
  final value = doc['publish_to'];
  return value is String ? _normalizeHost(value) : null;
}

String _normalizeHost(String host) => host.replaceFirst(RegExp(r'/+$'), '');

const List<String> _dependencySections = <String>[
  'dependencies',
  'dev_dependencies',
  'dependency_overrides',
];
