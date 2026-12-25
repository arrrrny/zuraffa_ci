part of '../train_plan.dart';

/// The filesystem facts the plan needs, and nothing more.
abstract class TrainFs {
  /// Whether a file exists at [path].
  bool fileExists(String path);

  /// Whether a directory exists at [path].
  bool directoryExists(String path);

  /// The contents of the file at [path]; throws when it is absent.
  String readFile(String path);

  /// Whether [path] is an executable file.
  bool isExecutable(String path);

  /// The entry names of [directory], absent when it does not exist.
  List<String> listDirectory(String directory);
}

/// The real filesystem.
class LocalTrainFs implements TrainFs {
  const LocalTrainFs();

  @override
  bool fileExists(String path) => File(path).existsSync();

  @override
  bool directoryExists(String path) => Directory(path).existsSync();

  @override
  String readFile(String path) => File(path).readAsStringSync();

  @override
  bool isExecutable(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      return false;
    }
    final mode = file.statSync().mode;
    // Any of the user/group/other execute bits.
    return mode & 0x49 != 0;
  }

  @override
  List<String> listDirectory(String directory) {
    final dir = Directory(directory);
    if (!dir.existsSync()) {
      return const <String>[];
    }
    return dir.listSync().map((entity) => p.basename(entity.path)).toList()
      ..sort();
  }
}
