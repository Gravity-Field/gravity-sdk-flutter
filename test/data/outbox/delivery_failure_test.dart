import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/src/data/outbox/delivery_failure.dart';

final t0 = DateTime.utc(2026, 11, 20, 12);
final _options = RequestOptions(path: 'https://example.test/event');

DioException dioStatus(
  int status, {
  String? retryAfter,
  List<String>? retryAfterValues,
}) => DioException(
  requestOptions: _options,
  type: DioExceptionType.badResponse,
  response: Response<void>(
    requestOptions: _options,
    statusCode: status,
    headers: Headers.fromMap({
      if (retryAfter != null) 'retry-after': [retryAfter],
      'retry-after': ?retryAfterValues,
    }),
  ),
);

DioException dioType(DioExceptionType type, {Object? error}) =>
    DioException(requestOptions: _options, type: type, error: error);

void main() {
  const network = DeliveryFailureKind.network;
  const server = DeliveryFailureKind.server;
  const retryAfter = DeliveryFailureKind.retryAfter;
  const configuration = DeliveryFailureKind.configuration;
  const rejected = DeliveryFailureKind.rejected;
  const local = DeliveryFailureKind.local;

  test('statuses map to kinds', () {
    for (final (status, kind) in [
      (408, server),
      (429, server),
      (500, server),
      (503, server),
      (599, server),
      (401, configuration),
      (403, configuration),
      (404, configuration),
      (407, configuration),
      (300, configuration),
      (301, configuration),
      (302, configuration),
      (307, configuration),
      (308, configuration),
      (399, configuration),
      (400, rejected),
      (413, rejected),
      (422, rejected),
      (409, rejected),
      (499, network),
    ]) {
      final failure = classifyDeliveryFailure(dioStatus(status), now: t0);
      expect(failure.kind, kind, reason: '$status');
      expect(failure.status, status, reason: '$status');
      expect(failure.retryAfter, isNull, reason: '$status');
      expect(failure.isTls, isFalse, reason: '$status');
    }
  });

  test('network errors and TLS', () {
    for (final error in <Object>[
      const SocketException('offline'),
      dioType(DioExceptionType.connectionError),
      dioType(DioExceptionType.connectionTimeout),
      dioType(DioExceptionType.sendTimeout),
      dioType(DioExceptionType.receiveTimeout),
      dioType(DioExceptionType.unknown, error: const SocketException('reset')),
      dioType(DioExceptionType.unknown, error: const HttpException('closed')),
    ]) {
      final failure = classifyDeliveryFailure(error, now: t0);
      expect(failure.kind, network, reason: '$error');
      expect(failure.isTls, isFalse, reason: '$error');
      expect(failure.status, isNull, reason: '$error');
    }
    for (final error in <Object>[
      dioType(DioExceptionType.badCertificate),
      dioType(DioExceptionType.unknown, error: const HandshakeException('x')),
      dioType(DioExceptionType.connectionError, error: const TlsException('x')),
      const HandshakeException('direct'),
    ]) {
      final failure = classifyDeliveryFailure(error, now: t0);
      expect(failure.kind, network, reason: '$error');
      expect(failure.isTls, isTrue, reason: '$error');
    }
  });

  test('local exceptions', () {
    for (final error in <Object>[
      StateError('x'),
      TypeError(),
      const FormatException('x'),
      dioType(DioExceptionType.cancel),
      dioType(DioExceptionType.unknown, error: const FormatException('x')),
      dioType(DioExceptionType.unknown),
      dioType(DioExceptionType.badResponse),
    ]) {
      final failure = classifyDeliveryFailure(error, now: t0);
      expect(failure.kind, local, reason: '$error');
      expect(failure.isTls, isFalse, reason: '$error');
    }
  });

  test('Retry-After in seconds is clamped to [1 s, 1 h]', () {
    expect(parseRetryAfter('120', t0), const Duration(seconds: 120));
    expect(parseRetryAfter(' 120 ', t0), const Duration(seconds: 120));
    expect(parseRetryAfter('0', t0), const Duration(seconds: 1));
    expect(parseRetryAfter('7200', t0), const Duration(hours: 1));
    expect(parseRetryAfter('99999999999999999999999', t0), maxRetryAfter);
  });

  test('Retry-After as an HTTP date', () {
    expect(
      parseRetryAfter(HttpDate.format(t0.add(const Duration(seconds: 30))), t0),
      const Duration(seconds: 30),
    );
    expect(
      parseRetryAfter(HttpDate.format(t0.add(const Duration(hours: 3))), t0),
      maxRetryAfter,
    );
    expect(
      parseRetryAfter(
        HttpDate.format(t0.add(const Duration(seconds: 1))),
        t0.add(const Duration(milliseconds: 600)),
      ),
      minRetryAfter,
    );
  });

  test('unusable Retry-After yields null', () {
    for (final h in <String?>[
      null,
      '',
      '  ',
      'soon',
      '-5',
      '+5',
      '1.5',
      '12abc',
      HttpDate.format(t0.subtract(const Duration(minutes: 1))),
      HttpDate.format(t0),
    ]) {
      expect(parseRetryAfter(h, t0), isNull, reason: '$h');
    }
  });

  test('unusable Retry-After falls back to a server failure', () {
    for (final h in [
      'soon',
      '-5',
      HttpDate.format(t0.subtract(const Duration(minutes: 1))),
      '',
    ]) {
      for (final status in [429, 503]) {
        final failure = classifyDeliveryFailure(
          dioStatus(status, retryAfter: h),
          now: t0,
        );
        expect(failure.kind, server, reason: '$status $h');
        expect(failure.retryAfter, isNull, reason: '$status $h');
      }
    }
  });

  test('429 and 503 with Retry-After pause for that long', () {
    for (final status in [429, 503]) {
      final failure = classifyDeliveryFailure(
        dioStatus(status, retryAfter: '90'),
        now: t0,
      );
      expect(failure.kind, retryAfter, reason: '$status');
      expect(failure.status, status);
      expect(failure.retryAfter, const Duration(seconds: 90));
    }
    expect(
      classifyDeliveryFailure(
        dioStatus(429, retryAfter: '7200'),
        now: t0,
      ).retryAfter,
      maxRetryAfter,
    );
    expect(
      classifyDeliveryFailure(
        dioStatus(
          503,
          retryAfter: HttpDate.format(t0.add(const Duration(seconds: 45))),
        ),
        now: t0,
      ).retryAfter,
      const Duration(seconds: 45),
    );
  });

  test('several Retry-After values: the first usable one wins', () {
    final failure = classifyDeliveryFailure(
      dioStatus(429, retryAfterValues: ['5', '10']),
      now: t0,
    );
    expect(failure.kind, retryAfter);
    expect(failure.retryAfter, const Duration(seconds: 5));
    expect(
      classifyDeliveryFailure(
        dioStatus(503, retryAfterValues: ['junk', '7']),
        now: t0,
      ).retryAfter,
      const Duration(seconds: 7),
    );
  });

  test('several unusable Retry-After values fall back to a server failure', () {
    final failure = classifyDeliveryFailure(
      dioStatus(429, retryAfterValues: ['junk', 'junk']),
      now: t0,
    );
    expect(failure.kind, server);
    expect(failure.retryAfter, isNull);
  });

  test('a 2xx status reported as badResponse is local', () {
    final failure = classifyDeliveryFailure(dioStatus(200), now: t0);
    expect(failure.kind, local);
    expect(failure.status, 200);
  });

  test('Retry-After on another status is ignored', () {
    for (final (status, kind) in [
      (500, server),
      (502, server),
      (408, server),
      (401, configuration),
      (301, configuration),
      (400, rejected),
    ]) {
      final failure = classifyDeliveryFailure(
        dioStatus(status, retryAfter: '90'),
        now: t0,
      );
      expect(failure.kind, kind, reason: '$status');
      expect(failure.retryAfter, isNull, reason: '$status');
    }
  });
}
