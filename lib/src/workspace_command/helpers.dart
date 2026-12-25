part of '../workspace_command.dart';

/// Whether [segments] names a runnable node in the parsed scripts.yaml: a
/// leaf command (string or list) or a map carrying `(command):`.
bool _isScriptTask(Object? node, List<String> segments) {
  var current = node;
  for (final segment in segments) {
    if (current is! Map) return false;
    current = current[segment];
    if (current == null) return false;
  }
  if (current is String || current is List) return true;
  return current is Map && current.containsKey('(command)');
}

YamlMap? _readPubspec(String path) {
  final file = File(path);
  if (!file.existsSync()) return null;
  try {
    final doc = loadYaml(file.readAsStringSync());
    return doc is YamlMap ? doc : null;
  } on YamlException {
    return null;
  } on FileSystemException {
    return null;
  }
}

Map<String, String> _dependencyNames(Object? value) {
  if (value is! YamlMap) return const <String, String>{};
  return <String, String>{
    for (final entry in value.entries)
      if (entry.key is String) entry.key as String: '${entry.value}',
  };
}
