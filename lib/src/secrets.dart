/// Resolves the secrets a local run can supply and masks them in output.
library;

import 'dart:convert';

/// The environment variable prefix that carries one secret:
/// `LOCAL_CI_SECRET_GH_TOKEN` is the secret `GH_TOKEN`.
const String localCiSecretPrefix = 'LOCAL_CI_SECRET_';

/// The environment variable that carries a whole map of secrets, as JSON.
const String localCiSecretsVariable = 'LOCAL_CI_SECRETS';

/// Reads the secrets this run holds from [environment].
///
/// `LOCAL_CI_SECRETS` is a JSON object of name -> value, and every
/// `LOCAL_CI_SECRET_<NAME>` variable is one secret. The prefixed variables win,
/// because they are the more specific spelling. A malformed or non-object JSON
/// map throws [FormatException] — the CLI turns that into a usage error, so a
/// typo fails closed with a `--> fix:` hint instead of silently resolving every
/// secret to the empty string.
Map<String, String> resolveSecrets(Map<String, String> environment) {
  final secrets = <String, String>{};
  final encoded = environment[localCiSecretsVariable];
  if (encoded != null && encoded.trim().isNotEmpty) {
    Object? decoded;
    try {
      decoded = jsonDecode(encoded);
    } on FormatException catch (error) {
      throw FormatException(
        'LOCAL_CI_SECRETS is not a JSON object of name -> value: '
        '${error.message}',
      );
    }
    if (decoded is! Map) {
      throw FormatException(
        'LOCAL_CI_SECRETS is not a JSON object of name -> value: '
        'decoded to a ${decoded.runtimeType}, not a JSON object',
      );
    }
    for (final entry in decoded.entries) {
      secrets[entry.key.toString()] = entry.value.toString();
    }
  }
  for (final entry in environment.entries) {
    if (entry.key.startsWith(localCiSecretPrefix) &&
        entry.key.length > localCiSecretPrefix.length) {
      secrets[entry.key.substring(localCiSecretPrefix.length)] = entry.value;
    }
  }
  return secrets;
}

/// [environment] without the variables that carry secrets.
///
/// A step subprocess inherits the runner's environment, so handing it the
/// parent environment verbatim would leak every `LOCAL_CI_SECRET_*` and
/// `LOCAL_CI_SECRETS` value into workflows that never asked for them.
Map<String, String> withoutLocalCiSecrets(Map<String, String> environment) {
  return <String, String>{
    for (final entry in environment.entries)
      if (!entry.key.startsWith(localCiSecretPrefix) &&
          entry.key != localCiSecretsVariable)
        entry.key: entry.value,
  };
}

/// Redacts secret values from text before it is printed or stored.
///
/// A secret leaks in more shapes than the one that was written: a command may
/// echo it raw, a tool may print it base64-encoded, a URL may carry it
/// percent-encoded, and a multi-line key may be printed one line at a time. All
/// four are masked. A single value shorter than four characters is not masked
/// at all: hiding every `a` would make the output useless without protecting
/// anything. Each line of a multi-line value holds to the same four-character
/// trimmed floor, so short trailing fragments (`MI`, `ab`) do not mask ordinary
/// text while the full value's raw/base64/URL shapes still cover the key.
class SecretMasker {
  SecretMasker(Iterable<String> secrets) : _needles = _build(secrets);

  final List<String> _needles;

  /// True when there is at least one value worth masking.
  bool get hasSecrets => _needles.isNotEmpty;

  /// The representations that will be masked, longest first. Exposed so a
  /// caller can report what it protects without printing a value.
  List<String> get needles => List<String>.unmodifiable(_needles);

  /// Replaces every active secret representation in [input] with `***`.
  String mask(String input) {
    if (_needles.isEmpty || input.isEmpty) return input;
    var masked = input;
    for (final needle in _needles) {
      masked = masked.replaceAll(needle, '***');
    }
    return masked;
  }

  /// The shapes [value] can leak in: raw, base64, URL-encoded, and each
  /// non-empty line of a multi-line value.
  static List<String> representations(String value) {
    if (value.isEmpty) return const <String>[];
    final shapes = <String>{
      value,
      base64.encode(utf8.encode(value)),
      Uri.encodeComponent(value),
      for (final line in value.split(RegExp(r'\r?\n')))
        if (line.trim().isNotEmpty) line,
    };
    return shapes.toList();
  }

  static List<String> _build(Iterable<String> secrets) {
    final needles = <String>{};
    for (final secret in secrets) {
      // The floor is on the secret itself, not on one encoding of it: a
      // 3-char secret has a 4-char base64 shape, and masking that would hide
      // unrelated text while still not protecting the raw value.
      if (secret.trim().length >= 4) {
        // ...and each generated needle holds to the same floor: one short line
        // of a multi-line key (`MI`, `ab`, `---`) would otherwise mask every
        // occurrence of that substring. The full value's raw/base64/URL shapes
        // still cover the meaningful lines.
        needles.addAll(
          representations(secret).where((shape) => shape.trim().length >= 4),
        );
      }
      // A multi-line secret is printed one line at a time, so each line is a
      // shape it can leak in. Line needles hold to the same floor: a PEM key's
      // last base64 line can be 2-4 chars (`MI`, `ab==`), which cannot
      // reconstruct the key but would mask every occurrence of that substring
      // in unrelated output (`about` -> `***out`). The full value's
      // raw/base64/URL shapes still cover the meaningful lines.
      if (secret.contains('\n')) {
        for (final line in secret.split(RegExp(r'\r?\n'))) {
          if (line.trim().length >= 4) needles.add(line);
        }
      }
    }
    final ordered = needles.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    return ordered;
  }
}
