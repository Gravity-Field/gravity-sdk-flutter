import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:gravity_sdk/src/utils/in_app_presentation_gate.dart';
import 'package:gravity_sdk/src/utils/identity_version.dart';
import '../support/loopback_http_overrides.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravity_sdk/gravity_sdk.dart';
import 'package:gravity_sdk/src/data/api/api.dart';
import 'package:gravity_sdk/src/data/prefs/prefs.dart';
import 'package:gravity_sdk/src/data/session/session_manager.dart';
import 'package:gravity_sdk/src/models/internal/device.dart';
import 'package:gravity_sdk/src/repos/gravity_repo.dart';
import 'package:gravity_sdk/src/utils/device_utils.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late HttpServer server;
  var includeNullUser = false;
  var anchorContent = false;
  Completer<void>? responseGate;
  final requests = <Map<String, dynamic>>[];
  const context = PageContext(
    type: ContextType.other,
    data: [],
    location: '/optional-user',
  );

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = LoopbackHttpOverrides();
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'optional-user',
      packageName: 'test.optional.user',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    DeviceUtils.instance.debugDevice = const Device(
      userAgent: 'test',
      id: 'test',
    );
    Api.retryDelays = const [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body =
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>;
      requests.add(body);
      if (responseGate != null) await responseGate!.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          if (includeNullUser) 'user': null,
          if (request.uri.path == '/choose')
            'data': [
              {
                'selector': 'slot',
                'payload': [
                  {
                    'campaignId': 'content',
                    'experienceId': 'exp',
                    'variationId': 'var',
                    'decisionId': 'decision',
                    'contents': anchorContent
                        ? [
                            {
                              'contentId': 'anchor-content',
                              'contentType': 'native',
                              'deliveryMethod': 'modal',
                              'variables': {
                                'frameUI': {'container': {}},
                                'elements': [
                                  {
                                    'type': 'text',
                                    'text': 'Anchor body',
                                    'style': {},
                                  },
                                ],
                              },
                            },
                          ]
                        : [],
                  },
                ],
              },
            ]
          else
            'campaigns': [
              {'campaignId': 'content', 'trigger': 'test'},
            ],
        }),
      );
      await request.response.close();
    });
    await GravitySDK.instance.initialize(apiKey: 'local', section: 'local');
    GravitySDK.instance.setOptions(proxyUrl: 'http://127.0.0.1:${server.port}');
  });

  setUp(() async {
    SessionManager.instance.resetIdentityQueueForTests();
    await SessionManager.instance.resetSession();
    GravitySDK.instance.user = null;
    requests.clear();
    responseGate = null;
    anchorContent = false;
  });
  tearDown(() {
    if (responseGate != null && !responseGate!.isCompleted) {
      responseGate!.complete();
    }
    GravitySDK.instance.user = null;
  });
  tearDownAll(() => server.close(force: true));

  Future<void> fetch(String endpoint) async {
    final repo = GravityRepo.instance;
    if (endpoint == 'choose') {
      final response = await repo.getContentBySelector(
        selector: 'slot',
        pageContext: context,
        options: const Options(),
        contentSetting: const ContentSettings(),
      );
      expect(
        response.user.toJson(),
        SessionManager.instance.getCachedUser()?.toJson() ??
            <String, dynamic>{},
      );
      expect(response.data.single.payload.single.campaignId, 'content');
    } else {
      final response = endpoint == 'visit'
          ? await repo.visit(pageContext: context, options: const Options())
          : await repo.event(
              events: [CustomEvent(type: 'test', name: 'test')],
              pageContext: context,
              options: const Options(),
            );
      expect(
        response.user.toJson(),
        SessionManager.instance.getCachedUser()?.toJson() ??
            <String, dynamic>{},
      );
      expect(response.campaigns.single.campaignId, 'content');
    }
  }

  for (final endpoint in ['visit', 'event', 'choose']) {
    for (final explicitNull in [false, true]) {
      for (final existingSession in [false, true]) {
        test(
          '$endpoint user ${explicitNull ? 'null' : 'absent'} preserves ${existingSession ? 'existing' : 'anonymous'} session',
          () async {
            includeNullUser = explicitNull;
            final session = SessionManager.instance;
            if (existingSession) {
              await session.saveUser(
                null,
                const User(uid: 'original', ses: 'session'),
                session.generation,
              );
            }
            await fetch(endpoint).timeout(const Duration(seconds: 3));
            expect(session.userId, existingSession ? 'original' : isNull);
            expect(session.sessionId, existingSession ? 'session' : isNull);
            // An absent user must release initialization ownership as well as
            // leave identity unchanged; a following request cannot stay parked.
            await fetch(endpoint).timeout(const Duration(seconds: 3));
            expect(requests, hasLength(2));
            expect(session.userId, existingSession ? 'original' : isNull);
            expect(session.sessionId, existingSession ? 'session' : isNull);
            for (final body in requests) {
              expect(
                body['user'],
                existingSession
                    ? containsPair('uid', 'original')
                    : isNot(contains('uid')),
              );
            }
          },
        );
      }
    }
  }
  for (final endpoint in ['visit', 'event', 'choose', 'choose-batch']) {
    for (final explicitNull in [false, true]) {
      for (final existingSession in [false, true]) {
        test(
          '$endpoint missing server user never adopts a concurrent custom session null=$explicitNull warm=$existingSession',
          () async {
            includeNullUser = explicitNull;
            final sdk = GravitySDK.instance;
            final repo = GravityRepo.instance;
            final session = SessionManager.instance;
            if (existingSession) {
              await session.saveUser(
                null,
                const User(uid: 'original', ses: 'original-session'),
                session.generation,
              );
            }
            responseGate = Completer<void>();
            Future<void> request() async {
              if (endpoint == 'visit') {
                await repo.visit(
                  pageContext: context,
                  options: const Options(),
                );
              } else if (endpoint == 'event') {
                await repo.event(
                  events: [CustomEvent(type: 'test', name: 'race')],
                  pageContext: context,
                  options: const Options(),
                );
              } else if (endpoint == 'choose') {
                await repo.getContentBySelector(
                  selector: 'slot',
                  pageContext: context,
                  options: const Options(),
                  contentSetting: const ContentSettings(),
                );
              } else {
                await Future.wait([
                  for (final selector in ['slot', 'second'])
                    repo.getContentBySelector(
                      selector: selector,
                      pageContext: context,
                      options: const Options(),
                      contentSetting: const ContentSettings(),
                    ),
                ]);
              }
            }

            final pending = request();
            final deadline = DateTime.now().add(const Duration(seconds: 3));
            while (requests.isEmpty) {
              if (DateTime.now().isAfter(deadline)) {
                fail('request never reached server');
              }
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            sdk.setUser('custom-x', 'custom-session');
            responseGate!.complete();
            await pending;
            expect(
              session.sessionId,
              existingSession ? 'original-session' : isNull,
              reason:
                  'missing user is not a server echo of the current custom user',
            );
            expect(session.userId, existingSession ? 'original' : isNull);
            sdk.user = null;
            responseGate = null;
            await repo.visit(pageContext: context, options: const Options());
            expect(
              requests.last['user'],
              isNot(containsPair('ses', 'custom-session')),
            );
            expect(
              session.sessionId,
              existingSession ? 'original-session' : isNull,
            );
          },
        );
      }
    }
  }

  for (final explicitNull in [false, true]) {
    test(
      'deferred event returns only server identity null=$explicitNull',
      () async {
        includeNullUser = explicitNull;
        final session = SessionManager.instance;
        await session.saveUser(
          null,
          const User(uid: 'original', ses: 'session'),
          session.generation,
        );
        final response = await Api().postDeferredEvent({
          'data': [],
          'user': {},
        });
        expect(
          response,
          isNull,
          reason: 'a cached identity is not a server echo',
        );
        expect(session.userId, 'original');
        expect(session.sessionId, 'session');
      },
    );
    for (final bySelector in [false, true]) {
      test(
        'detailed choose without identity selector=$bySelector null=$explicitNull',
        () async {
          includeNullUser = explicitNull;
          final repo = GravityRepo.instance;
          final response = bySelector
              ? await repo.getContentBySelectorWithDetails(
                  selector: 'slot',
                  pageContext: context,
                  options: const Options(),
                  contentSetting: const ContentSettings(),
                )
              : await repo.getContentByCampaignIdWithDetails(
                  campaignId: 'content',
                  pageContext: context,
                  options: const Options(),
                  contentSetting: const ContentSettings(),
                );
          expect(
            response.data.data.single.payload.single.campaignId,
            'content',
          );
          expect(SessionManager.instance.userId, isNull);
          expect(SessionManager.instance.sessionId, isNull);
        },
      );
    }
  }

  for (final storedOnly in [false, true]) {
    testWidgets(
      'anchor response without user keeps the session impression scope storedOnly=$storedOnly',
      (tester) async {
        final session = SessionManager.instance;
        final uid = storedOnly ? 'stored-original' : 'original';
        await tester.runAsync(
          () async {
            if (storedOnly) {
              await Prefs.instance.setUserId(uid);
              session.noteObservedUserId(uid, session.generation);
              expect(session.getCachedUser(), isNull);
              return;
            }
            await session.saveUser(
              null,
              const User(uid: 'original', ses: 'session'),
              session.generation,
            );
          },
        );
        anchorContent = true;
        late BuildContext host;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                host = context;
                return const Scaffold();
              },
            ),
          ),
        );
        await tester.runAsync(
          () => GravitySDK.instance.fetchAnchorContent(
            context: host,
            selector: 'slot',
            pageContext: context,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Anchor body'), findsOneWidget);
        expect(requests.last['user'], containsPair('uid', uid));
        final scope = GravityRepo.impressionScope(
          GravitySDK.instance.section,
          session.getCachedUser() ?? session.observedUser,
        );
        final gate = InAppPresentationGate.instance;
        final request = gate.currentRequest(IdentityVersion.current);
        expect(
          gate.reserve(scope, 'content', request),
          isNull,
          reason: 'anchor already owns the current session scope',
        );
        Navigator.of(host).pop();
        await tester.pumpAndSettle();
      },
    );
  }
}
