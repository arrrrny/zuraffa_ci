/// The `zci status` subcommand: is the step alive, how far along, how long.
///
/// An agent driving a long gate used to answer that by shelling out to `ps` and
/// counting bytes in a buffered log, once per turn:
///
///   "Log hasn't grown in 28s. Checking whether the test process is still making
///    progress (CPU/children), not hung."
///   "Gate still in the test-compile phase (2m20s in, CPU advancing, 0 failures)."
///
/// Those three questions — alive, how far, how long — have one honest answer
/// each, and the distinction that matters is not "silent" but *silent while
/// consuming CPU*: a compiling or long-running child writes nothing for minutes
/// and is perfectly healthy. Hence `alive-quiet` is a verdict of its own, and
/// only `suspected-hang` means "silent and no CPU".
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';

part 'status/document.dart';
part 'status/probe.dart';
part 'status/process.dart';
