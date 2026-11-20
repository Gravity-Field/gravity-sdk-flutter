import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:flutter/foundation.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/error_reporting/error_reporter.dart';
import 'package:ua_client_hints/ua_client_hints.dart';
import 'package:uuid/v4.dart';

import '../data/prefs/prefs.dart';
import '../models/internal/device.dart';

class DeviceUtils {
  DeviceUtils._();

  static final DeviceUtils instance = DeviceUtils._();

  String? userAgentCache;
  String? deviceIdCache;

  /// Bypasses the platform channels (ua_client_hints, ATT, prefs) in tests.
  @visibleForTesting
  Device? debugDevice;

  Future<Device> getDevice() async {
    final override = debugDevice;
    if (override != null) {
      return override;
    }
    try {
      final userAgent = await _getUserAgent();
      final deviceId = await getDeviceId();
      final status = await AppTrackingTransparency.trackingAuthorizationStatus;
      final permission = GravitySDK.instance.notificationPermissionStatus;

      return Device(
        userAgent: userAgent,
        id: deviceId,
        tracking: status.name,
        permission: permission.name,
      );
    } catch (e, stackTrace) {
      ErrorReporter.instance.report(
        message: ErrorReporter.messageForError(e),
        level: 'error',
        section: 'DeviceUtils.getDevice',
        stacktrace: stackTrace.toString(),
        tags: {'category': 'device'},
        cause: e,
      );
      rethrow;
    }
  }

  Future<String> _getUserAgent() async {
    if (userAgentCache != null) {
      return userAgentCache!;
    }
    final ua = await userAgent();
    userAgentCache = ua;
    return ua;
  }

  Future<String>? _deviceIdInFlight;

  /// The same persistent identity used by requests and cold-start error reports.
  Future<String> getDeviceId() {
    if (deviceIdCache != null && deviceIdCache!.isNotEmpty) {
      return Future.value(deviceIdCache);
    }
    // Single-flight: concurrent first calls must not mint two ids.
    return _deviceIdInFlight ??= _loadDeviceId();
  }

  Future<String> _loadDeviceId() async {
    try {
      String? deviceId = await Prefs.instance.getDeviceId();
      if (deviceId == null || deviceId.isEmpty) {
        deviceId = UuidV4().generate();
        await Prefs.instance.setDeviceId(deviceId);
      }
      deviceIdCache = deviceId;
      return deviceId;
    } catch (_) {
      // Never cache a rejected future — the next call must retry.
      _deviceIdInFlight = null;
      rethrow;
    }
  }
}
