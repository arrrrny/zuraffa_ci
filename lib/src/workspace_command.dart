/// The `zci workspace` subcommand: multi-package discovery and local runs.
library;

import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'glob.dart';
import 'process.dart';
import 'progress.dart';

part 'workspace_command/model.dart';
part 'workspace_command/helpers.dart';
part 'workspace_command/command.dart';
