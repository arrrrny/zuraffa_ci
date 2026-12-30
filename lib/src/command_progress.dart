/// `zci run` — wrap any command and leave one document an agent can poll.
///
/// The shape exists because a runner agent backgrounding `dart test` has
/// nothing to read: the suite writes its counters with `\r`, so a log tail
/// shows nothing until a line ends, and no process says whether the run is
/// working or hung. This command streams the output *as it arrives*, parses the
/// counters the commands in this fleet actually print, and replaces one JSON
/// document at every update — the same field names `zci status --json` uses, so
/// a reader that knows one surface knows both.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'cleanup.dart';
import 'process_group.dart';
import 'status.dart';

part 'command_progress/command_runner.dart';
part 'command_progress/profiles_and_counter.dart';
