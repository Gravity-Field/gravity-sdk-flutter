import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_entry.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_store.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/utils/clock.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/always_outbox_owner.dart';

class _FailingPrefs extends Prefs {
  _FailingPrefs() : super.forTesting();

  Object? readError;
  Object? writeError;
  Object? deleteError;

  @override
  Future<Map<String, String?>> readOutboxEntries() async {
    if (readError case final error?) throw error;
    return super.readOutboxEntries();
  }

  @override
  Future<void> writeOutboxEntry(String key, String json) async {
    if (writeError case final error?) throw error;
    return super.writeOutboxEntry(key, json);
  }

  @override
  Future<void> removeOutboxEntry(String key) async {
    if (deleteError case final error?) throw error;
    return super.removeOutboxEntry(key);
  }
}

class _FailingOwner extends AlwaysOutboxOwner {
  @override
  Future<bool> acquire() async => throw StateError('owner unavailable');
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('dispatcher or report did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  final originalLifecycle = OutboxDispatcher.lifecycleObserverEnabled;
  final reports = <({String section, Map<String, dynamic> payload})>[];
  late _FailingPrefs prefs;
  late OutboxStore store;

  OutboxDispatcher dispatcher({bool failOwner = false}) => OutboxDispatcher(
    store: store,
    sender: (_) async {},
    settings: () => const OfflineQueueSettings(),
    owner: failOwner ? _FailingOwner() : AlwaysOutboxOwner(),
  );

  OutboxEntry entry(String id) => OutboxEntry(
    id: id,
    kind: OutboxKind.event,
    createdAt: Clock.now(),
    body: {'id': id},
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = _FailingPrefs();
    store = OutboxStore(prefs: prefs);
    reports.clear();
    OutboxDispatcher.lifecycleObserverEnabled = false;
    ErrorReporter.observer = (section, payload) => reports.add((section: section, payload: payload));
    ErrorReporter.sendOverride = (_) {};
    await SessionManager.instance.restoreUserId('store-error-user');
  });

  tearDown(() {
    OutboxDispatcher.lifecycleObserverEnabled = originalLifecycle;
    ErrorReporter.observer = null;
    ErrorReporter.sendOverride = null;
  });

  test(
    'write failures share a type across phases and error descriptions',
    () async {
      final d = dispatcher();
      await d.start();
      prefs.writeError = StateError('disk full');
      expect(await d.reserve(entry('first')), isFalse);
      prefs.writeError = StateError('storage locked');
      expect(await d.enqueue(entry('second')), isFalse);

      expect(
        reports,
        hasLength(1),
        reason: 'one delivered report covers both writes',
      );
      expect(reports.single.section, 'OutboxStore.write');
      expect(
        reports.single.payload['message'],
        'Event queue storage unavailable: write StateError',
      );
      expect(reports.single.payload['level'], 'error');
      expect(reports.single.payload['extra'], {
        'phase': 'reserve',
        'description': 'Bad state: disk full',
      });
    },
  );

  test(
    'a retried write report keeps its type and carries the new phase and description',
    () async {
      final d = dispatcher();
      await d.start();
      ErrorReporter.sendOverride = (_) => Future<void>.error(StateError('sentry unavailable'));
      prefs.writeError = StateError('disk full');
      expect(await d.reserve(entry('first')), isFalse);
      await _until(() => ErrorReporter.instance.inFlightForTests == 0);

      ErrorReporter.sendOverride = (_) {};
      prefs.writeError = StateError('storage locked');
      expect(await d.enqueue(entry('second')), isFalse);
      expect(await d.reserve(entry('third')), isFalse);

      expect(reports, hasLength(2));
      for (final report in reports) {
        expect(report.section, 'OutboxStore.write');
        expect(
          report.payload['message'],
          'Event queue storage unavailable: write StateError',
        );
      }
      expect(reports.last.payload['extra'], {
        'phase': 'enqueue',
        'description': 'Bad state: storage locked',
      });
    },
  );

  for (final phase in ['complete', 'discard', 'clear', 'after_delivery']) {
    test('a failed $phase deletion is a warning with its own phase', () async {
      final d = dispatcher();
      await d.start();
      expect(await d.reserve(entry('event')), isTrue);
      prefs.deleteError = StateError('delete refused');

      switch (phase) {
        case 'complete':
          await d.complete('event');
        case 'discard':
          await d.discard('event');
        case 'clear':
          await expectLater(d.clear(), throwsStateError);
        case 'after_delivery':
          await d.release('event');
          await _until(() => !d.isDraining);
      }

      expect(reports, hasLength(1));
      expect(reports.single.section, 'OutboxStore.delete');
      expect(
        reports.single.payload['message'],
        'Event queue storage unavailable: delete StateError',
      );
      expect(reports.single.payload['level'], 'warning');
      expect(reports.single.payload['extra'], {
        'phase': phase,
        'description': 'Bad state: delete refused',
        if (phase != 'clear') 'reason': phase == 'discard' ? 'rejected' : 'delivered',
      });
    });
  }

  test('start and later load failures share the load type', () async {
    prefs.readError = StateError('preferences unavailable');
    final d = dispatcher();
    await d.start();
    expect(await d.load(), isFalse);

    expect(reports, hasLength(1));
    expect(reports.single.section, 'OutboxStore.load');
    expect(
      reports.single.payload['message'],
      'Event queue storage unavailable: load StateError',
    );
    expect(reports.single.payload['level'], 'warning');
    expect(reports.single.payload['extra'], {
      'phase': 'start',
      'description': 'Bad state: preferences unavailable',
    });
  });

  test('owner failures keep their separate warning type', () async {
    await dispatcher(failOwner: true).start();
    expect(reports, hasLength(1));
    expect(reports.single.section, 'OutboxStore.owner');
    expect(
      reports.single.payload['message'],
      'Event queue storage unavailable: owner StateError',
    );
    expect(reports.single.payload['level'], 'warning');
    expect(reports.single.payload['extra'], {
      'phase': 'owner',
      'description': 'Bad state: owner unavailable',
    });
  });

  test('a flush read failure is a load warning with the flush phase', () async {
    prefs.readError = StateError('preferences unavailable');
    final d = dispatcher();
    await d.start();
    reports.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();

    await d.flush();

    expect(reports, hasLength(1));
    expect(reports.single.section, 'OutboxStore.load');
    expect(reports.single.payload['message'], 'Event queue storage unavailable: load StateError');
    expect(reports.single.payload['level'], 'warning');
    expect(reports.single.payload['extra'], {
      'phase': 'flush',
      'description': 'Bad state: preferences unavailable',
    });
  });

  test('a flush sync failure stays a write error after a successful load', () async {
    final d = dispatcher();
    await d.start();
    final e = entry('reserved');
    expect(await d.reserve(e), isTrue);
    prefs.writeError = StateError('disk full');
    await d.update(e.copyWith(attempts: 1));
    reports.clear();
    ErrorReporter.instance.resetLaunchFingerprintsForTests();

    await d.flush();

    expect(reports, hasLength(1));
    expect(reports.single.section, 'OutboxStore.write');
    expect(reports.single.payload['message'], 'Event queue storage unavailable: write StateError');
    expect(reports.single.payload['level'], 'error');
    expect(reports.single.payload['extra'], {'phase': 'flush', 'description': 'Bad state: disk full'});
  });
}
