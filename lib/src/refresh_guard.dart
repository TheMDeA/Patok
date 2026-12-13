/// Serializes an async refresh so overlapping runs can't race on the
/// same map source/layer ids.
///
/// The failure it prevents: a refresh removes a source, spends seconds
/// rendering a PDF page, then re-adds the source — while a second refresh
/// does the same thing. The second run's `addImageSource` then throws
/// `CannotAddSourceException: Source ... already exists`.
///
/// A call made while a run is in flight returns the same future and
/// marks the state stale, so the loop re-runs once afterwards and the
/// latest state wins. Callers awaiting the future always see the final
/// (post re-run) state.
class RefreshGuard {
  Future<void>? _future;
  bool _stale = false;
  Future<void> Function()? _nextBody;

  /// Runs [body], or joins the in-flight run and schedules [body] to run
  /// next.
  Future<void> run(Future<void> Function() body) {
    if (_future != null) {
      _stale = true;
      _nextBody = body;
      return _future!;
    }
    _nextBody = body;
    final f = _loop();
    _future = f;
    return f;
  }

  Future<void> _loop() async {
    try {
      while (true) {
        _stale = false;
        final body = _nextBody!;
        await body();
        if (!_stale) break;
      }
    } finally {
      _future = null;
      _nextBody = null;
    }
  }
}

/// Runs heterogeneous async tasks strictly one after another in FIFO order
/// without coalescing or dropping distinct operations.
class SerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() task) {
    final next = _tail.then((_) => task());
    _tail = next.then((_) {}, onError: (_) {});
    return next;
  }
}

