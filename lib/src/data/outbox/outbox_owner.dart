import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';

/// Decides which engine of the process drains the offline queue (row 24).
///
/// Every FlutterEngine runs its own isolate with its own SDK, but they all
/// share one SharedPreferences file. Each may write entries; only the owner
/// sends them, so no entry goes out twice.
abstract interface class OutboxOwner {
  /// Whether this isolate drains the queue now.
  bool get isOwner;

  /// Whether another live engine of the process was seen: it answered a
  /// ping, handed the queue over or asked for it.
  bool get hasPeers;

  /// Claims the queue unless a live owner holds it. Idempotent: an owner
  /// stays one. Completes with [isOwner].
  Future<bool> acquire();

  /// Gives the queue up, so another engine can take it.
  void release();

  /// Called on the owner when another engine asks for the queue: that engine
  /// may have written entries this one has not seen. Answering false hands the
  /// queue over to it (this one cannot drain right now).
  set onPeer(bool Function()? callback);
}

/// [OutboxOwner] over the process-wide [IsolateNameServer]: the owner is the
/// isolate whose port is registered under [portName].
///
/// A port that stays registered after its isolate died (an engine destroyed,
/// a hot restart) is found by a ping without an answer within [pingTimeout]
/// and taken over. Where there is no name server (web), every engine is its
/// own owner, as before; any other failure reaches the caller.
class IsolateOutboxOwner implements OutboxOwner {
  IsolateOutboxOwner({this.portName = defaultPortName, this.pingTimeout = const Duration(milliseconds: 500)});

  static const String defaultPortName = 'ai.gravityfield.gravity_sdk.outbox_owner';

  final String portName;
  final Duration pingTimeout;

  /// Registrations tried in one [acquire] before it gives up for now: each
  /// round lost means another engine registered in between, and that one
  /// owns the queue.
  @visibleForTesting
  static const int maxRounds = 3;

  /// The messages of the protocol: `[pingMessage, replyPort]` asks the
  /// holder, which answers [pongMessage] (it keeps the queue) or
  /// [freeMessage] (it just gave it up); `[takenMessage]` tells a holder
  /// that did not answer in time that its name was taken over.
  @visibleForTesting
  static const String pingMessage = 'gravity_outbox_owner.ping';
  @visibleForTesting
  static const String pongMessage = 'gravity_outbox_owner.pong';
  @visibleForTesting
  static const String freeMessage = 'gravity_outbox_owner.free';
  @visibleForTesting
  static const String takenMessage = 'gravity_outbox_owner.taken';

  ReceivePort? _port;
  bool _unsupported = false;

  @override
  bool hasPeers = false;
  Future<bool>? _acquiring;

  @override
  bool Function()? onPeer;

  @override
  bool get isOwner => _unsupported || _port != null;

  @override
  Future<bool> acquire() => _acquiring ??= _acquire().whenComplete(() => _acquiring = null);

  Future<bool> _acquire() async {
    if (_unsupported) return true;
    try {
      return await _claim();
    } on UnsupportedError {
      // No name server (or no isolate ports) here: drain as the only engine
      // rather than never. UnimplementedError, the web's answer, is one too.
      _close();
      _unsupported = true;
      return true;
    }
  }

  Future<bool> _claim() async {
    final own = _port;
    if (own != null) {
      if (IsolateNameServer.lookupPortByName(portName) == own.sendPort) return true;
      // Another engine took the name over, taking this one for dead.
      _close();
    }
    for (var round = 0; round < maxRounds; round++) {
      final port = ReceivePort();
      var held = false;
      try {
        if (IsolateNameServer.registerPortWithName(port.sendPort, portName)) {
          _hold(port);
          held = true;
          return true;
        }
      } finally {
        if (!held) port.close();
      }
      final holder = IsolateNameServer.lookupPortByName(portName);
      if (holder == null) continue;
      switch (await _pingHolder(holder)) {
        case pongMessage:
          hasPeers = true;
          return false;
        case freeMessage:
          hasPeers = true;
          continue;
        default:
          // No answer: its isolate is gone. Remove the name only if it is
          // still that port, and tell it, in case it was just slow.
          if (IsolateNameServer.lookupPortByName(portName) == holder) {
            IsolateNameServer.removePortNameMapping(portName);
            holder.send(const [takenMessage]);
          }
      }
    }
    return false;
  }

  /// The holder's answer, or null when it gave none in [pingTimeout].
  Future<Object?> _pingHolder(SendPort holder) async {
    final reply = ReceivePort();
    try {
      holder.send([pingMessage, reply.sendPort]);
      return await reply.first.timeout(pingTimeout, onTimeout: () => null);
    } finally {
      reply.close();
    }
  }

  void _hold(ReceivePort port) {
    _port = port;
    port.listen((message) {
      if (message is! List || message.isEmpty || !identical(_port, port)) return;
      switch (message.first) {
        case pingMessage when message.length > 1 && message[1] is SendPort:
          hasPeers = true;
          var keep = true;
          try {
            keep = onPeer?.call() ?? true;
          } catch (_) {
            // The owner stays the owner; the asking engine waits for it.
          }
          if (!keep) release();
          (message[1] as SendPort).send(keep ? pongMessage : freeMessage);
        case takenMessage:
          if (IsolateNameServer.lookupPortByName(portName) != port.sendPort) _close();
      }
    });
  }

  @override
  void release() {
    final port = _port;
    if (port == null) return;
    try {
      if (IsolateNameServer.lookupPortByName(portName) == port.sendPort) {
        IsolateNameServer.removePortNameMapping(portName);
      }
    } on UnsupportedError {
      // Nothing registered where there is no name server.
    }
    _close();
  }

  void _close() {
    _port?.close();
    _port = null;
  }
}
