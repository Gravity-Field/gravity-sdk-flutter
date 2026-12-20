import 'package:flutter/foundation.dart' show internal;
import 'dart:async';

import '../internal/campaign_content.dart';
import 'campaign.dart';

/// Asynchronously prepares content before SDK-owned in-app presentation.
///
/// A null result, handler error, or expired deadline skips this candidate.
/// Dart cannot cancel a host Future; late values and errors are consumed.
class InAppPreparation {
  const InAppPreparation({
    this.timeout = const Duration(seconds: 5),
    required this.handler,
  });

  final Duration timeout;
  final Future<CampaignContent?> Function(CampaignContent, Campaign) handler;

  /// Runs the handler once, bounded by [timeout] and the SDK invalidation signal.
  @internal
  Future<CampaignContent?> prepare(
    CampaignContent content,
    Campaign campaign, {
    Future<void>? invalidated,
  }) {
    if (timeout <= Duration.zero || timeout > const Duration(hours: 1)) {
      return Future.value(null);
    }
    final elapsed = Stopwatch()..start();
    final result = Completer<CampaignContent?>();
    final deadline = Timer(timeout, () {
      if (!result.isCompleted) result.complete(null);
    });
    void finish(CampaignContent? value) {
      if (result.isCompleted) return;
      deadline.cancel();
      result.complete(
        elapsed.elapsed >= timeout || value == null
            ? null
            : value,
      );
    }

    if (invalidated != null) {
      unawaited(
        invalidated.then(
          (_) => finish(null),
          onError: (Object _, StackTrace _) => finish(null),
        ),
      );
    }
    unawaited(
      Future<CampaignContent?>.sync(
        () => handler(content, campaign),
      ).then(finish, onError: (Object _, StackTrace _) => finish(null)),
    );
    return result.future;
  }
}
