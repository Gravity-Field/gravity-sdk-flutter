import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef RecordedRequest = ({String path, String? authorization, Map<String, dynamic> body});

/// A loopback server recording `(path, authorization, body)` of every
/// request (an empty body as `{}`). It answers `/event` with [status] and everything else with 200,
/// always with an empty campaign list.
class RecordingServer {
  RecordingServer._(this._server) {
    _server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
      recorded.add((
        path: request.uri.path,
        authorization: request.headers.value(HttpHeaders.authorizationHeader),
        body: body,
      ));
      if (request.uri.path == '/visit') await holdVisit?.future;
      request.response.statusCode = request.uri.path == '/event' ? status : 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'user': {'uid': 'server-uid', 'ses': 'server-ses'},
        'campaigns': <Object>[],
        'data': <Object>[],
      }));
      await request.response.close();
    });
  }

  static Future<RecordingServer> bind() async =>
      RecordingServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final List<RecordedRequest> recorded = [];
  int status = 200;

  /// While set and not completed, `/visit` gets no answer.
  Completer<void>? holdVisit;

  String get url => 'http://127.0.0.1:${_server.port}';

  Iterable<RecordedRequest> get events => recorded.where((r) => r.path == '/event');

  Future<void> close() => _server.close(force: true);
}

/// A loopback port nothing listens on.
Future<int> deadLoopbackPort() async {
  final placeholder = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = placeholder.port;
  await placeholder.close(force: true);
  return port;
}
