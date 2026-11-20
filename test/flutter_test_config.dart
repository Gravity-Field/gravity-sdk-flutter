import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:gravity_sdk/src/data/outbox/outbox_dispatcher.dart';
import 'package:gravity_sdk/src/utils/logger.dart';

import 'support/always_outbox_owner.dart';
import 'support/loopback_http_overrides.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // Payload tests use sendOverride. Inherited observer-only tests must not
  // contact the live reporting service either.
  ErrorReporter.disableNetworkForTests = true;
  HttpOverrides.global = LoopbackHttpOverrides();
  // Each dispatcher a test builds drains as the only engine would; the
  // process-wide owner is covered by outbox_owner_test.dart.
  OutboxDispatcher.ownerFactory = AlwaysOutboxOwner.new;
  // SDK log lines would drown the test output. Tests read them from the
  // logger's stream or history, which stay on.
  LoggerManager.consoleLogsEnabled = false;
  // Every test starts as a fresh launch: no report type has been sent yet.
  setUp(ErrorReporter.instance.resetLaunchFingerprintsForTests);
  // Nor has any report counted against the per-minute limit.
  setUp(ErrorReporter.instance.resetRateLimitForTests);
  await testMain();
}
