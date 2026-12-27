// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:analyzer/dart/element/element.dart';

import 'api_declaration.dart';
import 'meta_facet.dart';

extension ApiLibraryExtension on ApiLibrary {
  bool get isExperimental => facets.any(
    (f) =>
        f is MetaContractFacet &&
        f.contracts.contains(MetaContract.experimental),
  );
}

extension ElementExtension on Element {
  /// Returns the appropriate name for describing the element in `api.txt`.
  ///
  /// The name is the same as [name], but with `=` appended for setters.
  String get apiName {
    var apiName = name!;
    if (this is SetterElement) {
      apiName += '=';
    }
    return apiName;
  }
}

extension FormalParameterElementExtension on FormalParameterElement {
  bool get isDeprecated =>
      // TODO(paulberry): add this to the analyzer public API
      metadata.hasDeprecated;
}

extension IterableIterableExtension on Iterable<Iterable<Object?>> {
  /// Forms a list containing [prefix], followed by the elements of `this`
  /// (separated by [separator]), followed by [suffix].
  ///
  /// Each element of `this` is also an iterable; these elements are added to
  /// the resulting list using `.addAll`, so one level of iterable nesting is
  /// removed.
  List<Object?> separatedBy({
    String separator = ', ',
    String prefix = '',
    String suffix = '',
  }) {
    final result = <Object?>[prefix];
    var first = true;
    for (final item in this) {
      if (first) {
        first = false;
      } else {
        result.add(separator);
      }
      result.addAll(item);
    }
    result.add(suffix);
    return result;
  }
}

extension UriExtension on Uri {
  String? get packageName => switch (this) {
    Uri(scheme: 'package', pathSegments: [final pkg, ...]) => pkg,
    _ => null,
  };

  bool isIn(String packageName) => this.packageName == packageName;

  bool isInPublicLibOf(String packageName) => switch (this) {
    Uri(scheme: 'package', pathSegments: [final pkg, final topDir, ...]) =>
      pkg == packageName && topDir != 'src',
    _ => false,
  };

  bool isPrimaryPublicLibOf(String packageName) => switch (this) {
    Uri(scheme: 'package', pathSegments: [final pkg, final file]) =>
      pkg == packageName && file == '$packageName.dart',
    _ => false,
  };
}

/// Whether [uri] is an SDK or framework library whose inherited members are
/// implementation details rather than a package's own API: any `dart:` library
/// (dart:core, dart:ui, dart:collection, dart:async, ...) or the Flutter
/// framework (`package:flutter/...`). Members inherited from these libraries
/// must not be flattened into an API golden (issue #250); a package's own
/// classes and its non-framework dependencies are still flattened (#238).
bool isFrameworkApiLibrary(Uri uri) {
  if (uri.scheme == 'dart') return true;
  if (uri.scheme == 'package') {
    final segments = uri.pathSegments;
    return segments.isNotEmpty && segments.first == 'flutter';
  }
  return false;
}
