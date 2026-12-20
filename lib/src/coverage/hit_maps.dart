part of 'command.dart';

/// Keeps only the raw VM hit-map entries that name a script in the measured
/// library, before `coverage:format_coverage` reads them.
///
/// `--report-on` filters at lcov emission, after `HitMap.parseFiles` has
/// already read, resolved and merged every dependency's hit map. The formatter
/// also receives a one-package config, so `Resolver.create` cannot enumerate
/// unrelated dependencies. Rewriting the raw JSON first leaves the formatter
/// only this package's library; every measured entry (the folded bootstrap's
/// included) reaches it unchanged.
void _keepMeasuredHitMaps({
  required String root,
  required String libRelative,
  required String package,
  required Directory coverage,
}) {
  if (!coverage.existsSync()) return;
  final givenLib = _slashes(p.normalize(p.absolute(p.join(root, libRelative))));
  final resolvedLib = _canonical(p.join(root, libRelative));
  for (final file
      in coverage
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.vm.json'))) {
    final String text;
    try {
      text = file.readAsStringSync();
    } on FileSystemException {
      continue;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      continue;
    }
    if (decoded is! Map) continue;
    final entries = decoded['coverage'];
    if (entries is! List) continue;
    decoded['coverage'] = <Object?>[
      for (final entry in entries)
        if (_measuresScript(
          entry,
          package: package,
          givenLib: givenLib,
          resolvedLib: resolvedLib,
        ))
          entry,
    ];
    file.writeAsStringSync(jsonEncode(decoded));
  }
}

/// Whether a raw hit-map [entry] names a script in the measured library: this
/// package's own `package:` URIs, or a `file:` URI under the library through
/// the given path or its symlink-resolved spelling.
bool _measuresScript(
  Object? entry, {
  required String package,
  required String givenLib,
  required String resolvedLib,
}) {
  if (entry is! Map) return false;
  final source = entry['source'];
  if (source is! String) return false;
  final uri = Uri.tryParse(source);
  if (uri == null) return false;
  if (uri.scheme == 'package') return uri.path.startsWith('$package/');
  if (uri.scheme != 'file') return false;
  final path = _slashes(p.normalize(p.fromUri(uri)));
  return p.isWithin(givenLib, path) || p.isWithin(resolvedLib, path);
}
