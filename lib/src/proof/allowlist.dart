/// The per-repo proof allowlist: `.zfa/proof_allowlist.json`.
///
/// An entry is `<path> -> {reason, issue, expires}` and buys a bounded
/// migration window. An entry missing any of the three is itself a finding:
/// it exempts nothing, so the proof job fails on it rather than silently
/// trusting an unproven exemption — the same discipline `mutation-scope-
/// exempt.txt` applies to the mutation scope. An absent allowlist is valid
/// (vacuous): a repo with nothing to exempt carries no file.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Reads and validates `<root>/.zfa/proof_allowlist.json`.
class ProofAllowlist {
  /// Creates a verdict; [valid] false carries [error].
  const ProofAllowlist({required this.valid, this.error});

  /// Whether the allowlist (or its absence) is well-formed.
  final bool valid;

  /// Why the allowlist is invalid, when it is.
  final String? error;

  /// The allowlist path, relative to the repo root (matches zuper's app audit).
  static const String allowlistPath = '.zfa/proof_allowlist.json';

  /// The three fields every entry must carry.
  static const List<String> requiredFields = <String>[
    'reason',
    'issue',
    'expires',
  ];

  /// Reads the allowlist under [root]; absent means valid (vacuous).
  static ProofAllowlist read(String root) {
    final file = File(p.join(root, allowlistPath));
    if (!file.existsSync()) return const ProofAllowlist(valid: true);
    final Object? decoded;
    try {
      decoded = jsonDecode(file.readAsStringSync());
    } on FormatException catch (error) {
      return ProofAllowlist(valid: false, error: 'is not valid JSON: $error');
    }
    if (decoded is! Map<Object?, Object?>) {
      return const ProofAllowlist(
        valid: false,
        error: 'must be a JSON object with an "entries" map',
      );
    }
    final entries = decoded['entries'];
    if (entries is! Map<Object?, Object?>) {
      return const ProofAllowlist(
        valid: false,
        error: 'must be a JSON object with an "entries" map',
      );
    }
    final problems = <String>[];
    entries.forEach((path, entry) {
      if (entry is! Map<Object?, Object?>) {
        problems.add('entry "$path" is not an object');
        return;
      }
      final missing = <String>[];
      for (final field in requiredFields) {
        final value = entry[field];
        if (value is String && value.trim().isNotEmpty) continue;
        missing.add(field);
      }
      if (missing.isNotEmpty) {
        problems.add('entry "$path" is missing ${missing.join(', ')}');
      }
    });
    if (problems.isEmpty) return const ProofAllowlist(valid: true);
    return ProofAllowlist(valid: false, error: problems.join('; '));
  }
}
