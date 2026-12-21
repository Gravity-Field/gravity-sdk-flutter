import '../data/error_reporting/error_reporter.dart';

/// Counts changes of the user the SDK acts for: a new custom user, a reset,
/// a restored uid. Content loaded for one user must not be shown to the next,
/// so whoever loads it notes [current] before the request and compares after.
class IdentityVersion {
  IdentityVersion._();

  static int _current = 0;

  static int get current => _current;

  // An identical initialize or a new session of the same user still retires
  // pending modal work, but does not change the owner of inline content.
  static int _inlineCurrent = 0;
  static int get inlineCurrent => _inlineCurrent;

  static final _listeners = <void Function()>{};
  static void addListener(void Function() listener) => _listeners.add(listener);
  static void removeListener(void Function() listener) =>
      _listeners.remove(listener);
  static void bump({bool reloadInline = true}) {
    _current++;
    if (reloadInline) _inlineCurrent++;
    for (final listener in List.of(_listeners)) {
      try {
        listener();
      } catch (_) {
        // A failing owner must not prevent the others from retiring content.
        try {
          ErrorReporter.instance.report(message: 'Identity listener failed', level: 'warning', section: 'IdentityVersion.bump');
        } catch (_) {}
      }
    }
  }
}
