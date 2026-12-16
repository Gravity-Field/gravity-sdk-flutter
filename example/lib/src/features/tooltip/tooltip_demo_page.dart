import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gravity_sdk/gravity_sdk.dart';

/// Local /choose and tracking endpoints exercise the real SDK pipeline.
class TooltipDemoBackend {
  HttpServer? _server;
  String? _previousProxy;
  int _sequence = 0;
  late Map<String, dynamic> _fixture;
  String activeCase = 'edges';
  Future<void> start() async {
    _fixture =
        jsonDecode(await rootBundle.loadString('assets/tooltip-demo.json'))
            as Map<String, dynamic>;
    _previousProxy = GravitySDK.instance.proxyUrl;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    GravitySDK.instance.proxyUrl = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final input = body.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(body) as Map<String, dynamic>;
      final user = input['user'] ?? {'uid': 'tooltip-local', 'ses': 'local'};
      final response = <String, dynamic>{'user': user, 'data': <Object>[]};
      if (request.uri.path == '/choose') {
        final selectors = (input['data'] as List? ?? [])
            .whereType<Map<String, dynamic>>()
            .map((d) => d['selector'])
            .whereType<String>();
        for (final selector in selectors) {
          final campaign =
              jsonDecode(jsonEncode(_fixture['campaign']))
                  as Map<String, dynamic>;
          campaign['selector'] = selector;
          final payload =
              (campaign['payload'] as List).first as Map<String, dynamic>;
          payload['campaignId'] = 'local-$selector-${++_sequence}';
          final content =
              (payload['contents'] as List).first as Map<String, dynamic>;
          content['contentId'] = payload['campaignId'];
          final variables = content['variables'] as Map<String, dynamic>;
          final settings =
              _fixture['cases'][activeCase] as Map<String, dynamic>;
          variables['tooltipConfig'] =
              settings['tooltipConfig'] ?? <String, dynamic>{};
          variables['positioning'] =
              settings['positioning'] ??
              {
                'direction': 'bottom',
                'alignment': 'center',
                'offset': 8,
                'allowFlip': true,
              };
          variables['elements'][0]['text'] =
              settings['text'] ??
              'Local tooltip: $selector. Tap this body to close.';
          for (final event in content['events'] as List) {
            event['urls'] = [
              'http://127.0.0.1:${server.port}/track/${event['type']}',
            ];
          }
          (response['data'] as List).add(campaign);
        }
      }
      debugPrint(
        'Tooltip demo ${request.method} ${request.uri.path} -> 200 (${(response['data'] as List).length} campaigns)',
      );
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(response));
      await request.response.close();
    });
  }

  void stop() {
    GravitySDK.instance.proxyUrl = _previousProxy;
    _server?.close(force: true);
  }
}

class TooltipDemoPage extends StatefulWidget {
  const TooltipDemoPage({super.key});
  @override
  State<TooltipDemoPage> createState() => _TooltipDemoPageState();
}

class _TooltipDemoPageState extends State<TooltipDemoPage> {
  final _backend = TooltipDemoBackend();
  String _case = 'edges';
  bool _ready = false, _rtl = false, _removed = false;
  String? _error;
  final _scroll = ScrollController();
  static const _cases = {
    'edges': 'D1–D3: four screen edges',
    'long': 'D3: long text / inner scroll',
    'scroll': 'D4–D5: scroll anchor out and back',
    'remove': 'D5–D8: remove / reattach anchor',
    'rotate': 'D4: rotate device / keyboard',
    'duplicates': 'D11: duplicates + queued selector',
    'backdrop': 'D6–D9: backdrop + Back / Escape',
    'body': 'D6: body / outside tap + auto close',
    'rtl': 'D10: RTL start alignment',
    'lock': 'D13: defer request until unlock',
  };

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      await _backend.start();
      if (mounted) setState(() => _ready = true);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  Future<void> _show(String selector, BuildContext anchorContext) async {
    _backend.activeCase = _case;
    await GravitySDK.instance.fetchAnchorContent(
      context: anchorContext,
      selector: selector,
      pageContext: const PageContext(
        type: ContextType.other,
        data: [],
        location: 'tooltip-local-demo',
      ),
    );
  }

  Widget _anchor(String selector, String label) => GravityAnchor(
    key: ValueKey('$_case-$label'),
    selector: selector,
    builder: (context, ready) => OutlinedButton(
      key: ValueKey('demo-anchor-$label'),
      onPressed: _ready ? () => _show(selector, context) : null,
      child: Text(label),
    ),
  );

  @override
  void dispose() {
    _scroll.dispose();
    _backend.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: _rtl ? TextDirection.rtl : TextDirection.ltr,
    child: Scaffold(
      appBar: AppBar(title: const Text('Tooltip & anchors')),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DropdownButton<String>(
                isExpanded: true,
                value: _case,
                items: _cases.entries
                    .map(
                      (e) =>
                          DropdownMenuItem(value: e.key, child: Text(e.value)),
                    )
                    .toList(),
                onChanged: (value) => setState(() {
                  _case = value!;
                  _removed = false;
                }),
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: SwitchListTile(
                    title: const Text('RTL'),
                    value: _rtl,
                    onChanged: (value) => setState(() => _rtl = value),
                  ),
                ),
                Expanded(
                  child: SwitchListTile(
                    title: const Text('Lock'),
                    value: GravitySDK.instance.isPresentationLocked,
                    onChanged: (value) => setState(() {
                      if (value) {
                        GravitySDK.instance.lockPresentation();
                      } else {
                        GravitySDK.instance.unlockPresentation();
                      }
                    }),
                  ),
                ),
              ],
            ),
            Text(
              _error ??
                  (_ready
                      ? 'Bundled JSON · loopback only · tap an anchor'
                      : 'Starting local backend…'),
            ),
            if (_case == 'remove')
              TextButton(
                onPressed: () => setState(() => _removed = !_removed),
                child: Text(_removed ? 'Reattach anchor' : 'Remove anchor'),
              ),
            if (_case == 'rotate')
              const Padding(
                padding: EdgeInsets.all(16),
                child: TextField(
                  decoration: InputDecoration(
                    labelText: 'Open keyboard; rotate the simulator',
                  ),
                ),
              ),
            Expanded(
              child: _case == 'scroll'
                  ? ListView(
                      controller: _scroll,
                      children: [
                        const ListTile(
                          title: Text(
                            'Open the anchor, then scroll it offscreen and back within 10 s.',
                          ),
                        ),
                        _anchor('local-scroll', 'Scrolling anchor'),
                        for (var i = 0; i < 35; i++)
                          ListTile(title: Text('Scroll row $i')),
                      ],
                    )
                  : Stack(
                      children: [
                        if (_case == 'edges') ...[
                          Align(
                            alignment: Alignment.topLeft,
                            child: _anchor('local-top', 'Top / left edge'),
                          ),
                          Align(
                            alignment: Alignment.topRight,
                            child: _anchor('local-right', 'Right edge'),
                          ),
                          Align(
                            alignment: Alignment.bottomLeft,
                            child: _anchor('local-left', 'Left edge'),
                          ),
                          Align(
                            alignment: Alignment.bottomRight,
                            child: _anchor('local-bottom', 'Bottom edge'),
                          ),
                        ] else if (_case == 'duplicates')
                          Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _anchor(
                                  'local-duplicate',
                                  'Duplicate selector · first',
                                ),
                                _anchor(
                                  'local-duplicate',
                                  'Duplicate selector · second',
                                ),
                                _anchor(
                                  'local-queued',
                                  'Second selector · queue it',
                                ),
                                const Text(
                                  'Both duplicates target the first visible anchor.\nClose its body to reveal the queued selector.',
                                  textAlign: TextAlign.center,
                                ),
                              ],
                            ),
                          )
                        else if (!_removed)
                          Center(
                            child: _anchor('local-$_case', _cases[_case]!),
                          ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    ),
  );
}
