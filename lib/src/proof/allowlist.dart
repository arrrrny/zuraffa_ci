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
  ///
  /// [now] pins the reference instant (default [DateTime.now]) so callers can
  /// test expiry deterministically. An entry whose `expires` is not a valid
  /// `YYYY-MM-DD` date, or is in the past, is a finding: the allowlist is
  /// invalid, naming the entry and its expiry.
  static ProofAllowlist read(String root, {DateTime? now}) {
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
    final reference = _dateOnly(now ?? DateTime.now());
    final problems = <String>[];
    entries.forEach((path, entry) {
      if (entry is! Map<Object?, Object?>) {
        problems.add('entry "$path" is not an object');
        return;
      }
      final missing = <String>[];
      String? expiresRaw;
      for (final field in requiredFields) {
        final value = entry[field];
        if (value is String && value.trim().isNotEmpty) {
          if (field == 'expires') expiresRaw = value.trim();
          continue;
        }
        missing.add(field);
      }
      if (missing.isNotEmpty) {
        problems.add('entry "$path" is missing ${missing.join(', ')}');
        return;
      }
      final expires = _parseIsoDate(expiresRaw!);
      if (expires == null) {
        problems.add(
          'entry "$path" has an invalid expires date "$expiresRaw" (expected YYYY-MM-DD)',
        );
      } else if (expires.isBefore(reference)) {
        problems.add('entry "$path" expired on "$expiresRaw"');
      }
    });
    if (problems.isEmpty) return const ProofAllowlist(valid: true);
    return ProofAllowlist(valid: false, error: problems.join('; '));
  }

  /// Parses a strict `YYYY-MM-DD` calendar date, or null when malformed or
  /// impossible (e.g. `2020-02-30`, which `DateTime` would otherwise
  /// normalize into March).
  static DateTime? _parseIsoDate(String value) {
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value);
    if (match == null) return null;
    final year = int.parse(match[1]!);
    final month = int.parse(match[2]!);
    final day = int.parse(match[3]!);
    final parsed = DateTime(year, month, day);
    if (parsed.year != year || parsed.month != month || parsed.day != day) {
      return null;
    }
    return parsed;
  }

  /// The calendar date of [instant] (local), for expiry comparison.
  static DateTime _dateOnly(DateTime instant) =>
      DateTime(instant.year, instant.month, instant.day);
}
