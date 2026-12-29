/// Undo-work registered for a run, executed when the run is aborted.
library;

import 'dart:async';
import 'dart:io';

/// A process-wide registry of cleanup callbacks plus the SIGINT/SIGTERM
/// handlers that run them.
///
/// A normal exit unwinds `finally` blocks, but a signal terminates the process
/// without unwinding anything: detached `git worktree` checkouts, their
/// `.git/worktrees` metadata, temp directories and step process groups would
/// outlive the abort. The handler runs the registered callbacks newest first
/// (a worktree is removed before the temp directory that holds it), then exits
/// with the conventional `128 + signal number`.
///
/// A callback may be asynchronous - aborting a step polls for its process
/// group to exit without blocking the isolate - so [runCleanup] awaits each
/// one in turn before the process is allowed to exit.
class CleanupRegistry {
  CleanupRegistry();

  /// The registry the CLI entry points share.
  static final CleanupRegistry instance = CleanupRegistry();

  final List<FutureOr<void> Function()> _callbacks =
      <FutureOr<void> Function()>[];
  StreamSubscription<ProcessSignal>? _sigint;
  StreamSubscription<ProcessSignal>? _sigterm;

  /// Held while an [abort] runs its cleanup, so a second signal during that
  /// await returns instead of calling `onAbort`/`exit` before cleanup finishes.
  bool _aborting = false;

  /// Registers [callback]. A duplicate registration is ignored, so a caller
  /// may register the same closure on more than one path safely.
  void register(FutureOr<void> Function() callback) {
    if (!_callbacks.contains(callback)) _callbacks.add(callback);
  }

  /// Removes [callback]; a no-op when it was never registered.
  void unregister(FutureOr<void> Function() callback) =>
      _callbacks.remove(callback);

  /// True while at least one callback is registered.
  bool get hasCallbacks => _callbacks.isNotEmpty;

  /// Runs every callback, newest first, then clears the list.
  ///
  /// One failing callback never stops the rest: a locked directory must not
  /// keep a worktree registered behind it. Each callback is awaited, so an
  /// asynchronous abort (waiting out a TERM grace) finishes before the caller
  /// exits the process.
  Future<void> runCleanup() async {
    final pending = _callbacks.reversed.toList();
    _callbacks.clear();
    for (final callback in pending) {
      try {
        await callback();
      } on Object {
        // Keep cleaning: the next callback may undo what this one could not.
      }
    }
  }

  /// Installs the SIGINT/SIGTERM handlers once (a second call is a no-op).
  ///
  /// [onAbort] receives the exit code (130 for SIGINT, 143 for SIGTERM); the
  /// default exits the process. Tests pass their own to observe the handler.
  void installSignalHandlers({void Function(int code)? onAbort}) {
    if (_sigint != null) return;
    Future<void> abort(int code) async {
      if (_aborting) return;
      _aborting = true;
      await runCleanup();
      await disposeSignalHandlers();
      if (onAbort != null) {
        onAbort(code);
      } else {
        exit(code);
      }
    }

    _sigint = ProcessSignal.sigint.watch().listen((_) => unawaited(abort(130)));
    // Windows cannot watch SIGTERM: `watch()` throws a SignalException there,
    // so SIGINT is the only abort that platform can observe.
    if (!Platform.isWindows) {
      try {
        _sigterm = ProcessSignal.sigterm.watch().listen(
          (_) => unawaited(abort(143)),
        );
      } on SignalException {
        _sigterm = null;
      }
    }
  }

  /// Cancels the handlers, restoring the default signal behaviour.
  Future<void> disposeSignalHandlers() async {
    await _sigint?.cancel();
    _sigint = null;
    await _sigterm?.cancel();
    _sigterm = null;
    _aborting = false;
  }
}
