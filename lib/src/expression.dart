/// Expansion of the `${{ ... }}` expressions a workflow uses, limited to the
/// contexts a local run can actually supply.
///
/// Anything else raises [UnsupportedExpression] instead of expanding to an
/// empty string: a step that silently loses its base ref or matrix value would
/// report a verdict about a command nobody wrote.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'glob.dart';
import 'model.dart';
import 'sha256.dart';

part 'expression/context.dart';
part 'expression/condition.dart';
