part of '../manifest_check.dart';

void _checkVersionLockstep(String root, List<ManifestViolation> violations) {
  final members = WorkspaceCommand(root: root, emit: (_) {}).discover();
  if (members.isEmpty) return;

  // One read per member pubspec: the lockstep, constraint and version
  // checks below all consume these documents.
  final docs = <String, YamlMap?>{};
  final versions = <String, List<String>>{};
  for (final member in members) {
    final doc = _readYaml(File(p.join(member.directory, 'pubspec.yaml')));
    docs[member.path] = doc;
    final version = doc?['version'];
    if (version is String) {
      versions.putIfAbsent(version, () => <String>[]).add(member.name);
    }
  }

  if (versions.length > 1) {
    final expected = _expectedVersion(members, docs, versions);
    // Attribute each conflict to the member that carries it: the root
    // pubspec may be the reference version and none of the problem.
    for (final member in members) {
      final version = docs[member.path]?['version'];
      if (version is! String || version == expected) continue;
      violations.add(
        ManifestViolation(
          path: _pubspecPath(root, member),
          message:
              "workspace member '${member.name}' is at version "
              "'$version', out of lockstep with '$expected'",
        ),
      );
    }
  }

  final byName = <String, String>{};
  for (final member in members) {
    final version = docs[member.path]?['version'];
    if (version is! String) continue;
    try {
      Version.parse(version);
      byName[member.name] = version;
    } on FormatException {
      // An unparseable version is not a constraint target.
    }
  }
  for (final member in members) {
    final doc = docs[member.path];
    if (doc == null) continue;
    for (final section in <String>['dependencies', 'dev_dependencies']) {
      final dependencies = doc[section];
      if (dependencies is! YamlMap) continue;
      for (final entry in dependencies.entries) {
        final name = entry.key;
        final value = entry.value;
        final resolved = name is String ? byName[name] : null;
        if (resolved == null || value is! String) continue;
        final VersionConstraint constraint;
        try {
          constraint = VersionConstraint.parse(value);
        } on FormatException {
          violations.add(
            ManifestViolation(
              path: member.path,
              message:
                  "unparseable constraint '$value' on internal "
                  "dependency '$name'",
            ),
          );
          continue;
        }
        if (!constraint.allows(Version.parse(resolved))) {
          violations.add(
            ManifestViolation(
              path: member.path,
              message:
                  "internal constraint '$name: $value' excludes "
                  "$name $resolved",
            ),
          );
        }
      }
    }
  }
}

String _expectedVersion(
  List<WorkspacePackage> members,
  Map<String, YamlMap?> docs,
  Map<String, List<String>> versions,
) {
  for (final member in members) {
    if (member.path != '.') continue;
    final version = docs[member.path]?['version'];
    if (version is String) return version;
  }
  String? expected;
  var most = 0;
  for (final entry in versions.entries) {
    if (entry.value.length > most) {
      expected = entry.key;
      most = entry.value.length;
    }
  }
  return expected!;
}

String _pubspecPath(String root, WorkspacePackage member) =>
    p.relative(p.join(member.directory, 'pubspec.yaml'), from: root);
