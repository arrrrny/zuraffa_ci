/// The pure half of `zci train`: what the fleet contains, how each repo
/// publishes, and what version each one is asked to reach.
///
/// Nothing here touches the disk on its own — every fact arrives through
/// [TrainFs] — so the fleet can be described in a test without a checkout, and
/// the version plan can be printed before a single file is written.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

part 'train_plan/fs.dart';
part 'train_plan/models.dart';
part 'train_plan/discovery.dart';
part 'train_plan/versions.dart';
