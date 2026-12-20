// Copyright 2026 Kevin Moore. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:google_messages_hax/google_messages_hax.dart';
import 'package:test/test.dart';

void main() {
  const activeReadConv = ConversationSummary(
    id: 'thread-active',
    href: '/web/conversations/thread-active',
    name: '(555) 010-1234',
    snippet: 'You: sounds good',
    timestamp: '2:10 PM',
    isUnread: false,
    isActive: true,
  );

  const unreadConv = ConversationSummary(
    id: 'thread-unread',
    href: '/web/conversations/thread-unread',
    name: 'Acme Dental',
    snippet: 'Good morning, we have appointments available Tuesday at 9 am.',
    timestamp: '10:15 AM',
    isUnread: true,
    isActive: false,
  );

  const otherReadConv = ConversationSummary(
    id: 'thread-202',
    href: '/web/conversations/thread-202',
    name: 'Alex and Sam',
    snippet: 'You: bumped to noon',
    timestamp: '1:33 PM',
    isUnread: false,
    isActive: false,
  );

  final conversationsJson = [
    activeReadConv.toJson(),
    unreadConv.toJson(),
    otherReadConv.toJson(),
  ];

  group('CdpMessagesClient', () {
    late _FakeCdpServer server;
    late CdpMessagesClient client;

    setUp(() async {
      server = await _FakeCdpServer.start(conversationsJson: conversationsJson);
      client = CdpMessagesClient(
        cdpUrl: server.httpUri,
        stepDelay: Duration.zero,
      );
    });

    tearDown(() => server.close());

    test('discovers Messages tab and lists conversations', () async {
      final list = await client.listConversations();
      expect(list.map((c) => c.id), [
        'thread-active',
        'thread-unread',
        'thread-202',
      ]);
      expect(server.sessionCount, 1);
    });

    test('validates scheme and handles HTTP/discovery errors', () async {
      final badScheme = CdpMessagesClient(
        cdpUrl: Uri.parse('ws://127.0.0.1:9222'),
        stepDelay: Duration.zero,
      );
      await expectLater(
        badScheme.listConversations,
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('http or https'),
          ),
        ),
      );

      server.listStatusCode = HttpStatus.internalServerError;
      await expectLater(
        client.listConversations,
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('HTTP 500'),
          ),
        ),
      );

      server
        ..listStatusCode = HttpStatus.ok
        ..rawListBody = '<html>not json</html>';
      await expectLater(
        client.listConversations,
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('invalid JSON'),
          ),
        ),
      );

      server
        ..rawListBody = null
        ..includeMessagesTab = false;
      await expectLater(
        client.listConversations,
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('No open Google Messages'),
          ),
        ),
      );
    });

    test('checkDomHealth, readActiveThread, and listSpamAndBlocked', () async {
      final report = await client.checkDomHealth();
      expect(report.ok, isTrue);
      expect(report.backendUsed, MessagesBackend.cdp);
      expect(report.selectorCounts['mws-conversation-list-item'], 3);

      final active = await client.readActiveThread();
      expect(active.conversation?.id, 'thread-active');
      expect(active.messages.single.text, 'bumped to noon');

      final spam = await client.listSpamAndBlocked(scrollPages: 1);
      expect(spam.single.name, '+1 555-0199');
      expect(spam.single.isBlocked, isTrue);
      expect(server.spamDialogClosed, isTrue);
    });

    test('readThread preserves unread state and switches read threads in one '
        'session', () async {
      final blocked = await client.readThread('Acme Dental');
      expect(blocked.skippedOpenToPreserveUnread, isTrue);
      expect(blocked.backendUsed, MessagesBackend.cdp);
      expect(blocked.messages.single.text, unreadConv.snippet);

      server.sessionCount = 0;
      final read = await client.readThread('Alex and Sam');
      expect(read.skippedOpenToPreserveUnread, isFalse);
      expect(read.backendUsed, MessagesBackend.cdp);
      expect(read.restoredActiveHref, '/web/conversations/thread-active');
      expect(read.messages.single.text, 'bumped to noon');
      expect(server.sessionCount, 1);
    });

    test('sendMessage blocks unread, supports dryRun, and dispatches trusted '
        'mouse events', () async {
      await expectLater(
        () => client.sendMessage('Acme Dental', 'STOP'),
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('UNREAD'),
          ),
        ),
      );

      final dry = await client.sendMessage(
        'Alex and Sam',
        'STOP',
        dryRun: true,
      );
      expect(dry.dryRun, isTrue);
      expect(dry.sent, isFalse);
      expect(dry.backendUsed, MessagesBackend.cdp);
      expect(server.mouseEvents, isEmpty);

      server.sessionCount = 0;
      final live = await client.sendMessage('Alex and Sam', 'STOP');
      expect(live.sent, isTrue);
      expect(live.backendUsed, MessagesBackend.cdp);
      expect(live.restoredActiveHref, '/web/conversations/thread-active');
      expect(server.sessionCount, 1);
      expect(server.mouseEvents.map((e) => e['type']), [
        'mouseMoved',
        'mousePressed',
        'mouseReleased',
      ]);
      expect(server.mouseEvents.first['x'], 420.5);
      expect(server.mouseEvents.first['y'], 610.0);
    });

    test('WebSocket close mid-command does not hang in finally', () async {
      server.closeSocketOnExpr = 'window.__gmessagesHax.readMessages()';
      await expectLater(
        () => client.readThread('Alex and Sam'),
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('closed'),
          ),
        ),
      );
    });

    test('sendMessage still succeeds if finally restore fails', () async {
      server.failOnExpr = 'location.pathname';
      final res = await client.sendMessage('Alex and Sam', 'STOP');
      expect(res.sent, isTrue);
      expect(res.restoredActiveHref, isNull);
    });

    test(
      'archive, block, and setConversationUnread mutate via sidebar',
      () async {
        final archived = await client.archiveConversations(['Alex and Sam']);
        expect(archived.single.archived, isTrue);
        expect(archived.single.backendUsed, MessagesBackend.cdp);

        final blocked = await client.blockConversations(['Acme Dental']);
        expect(blocked.single.blocked, isTrue);
        expect(blocked.single.backendUsed, MessagesBackend.cdp);

        final updated = await client.setConversationUnread(
          'Alex and Sam',
          unread: true,
        );
        expect(updated.isUnread, isTrue);
      },
    );

    test(
      'detects inactive_elsewhere modal and supports claimSession',
      () async {
        server.sessionState = 'inactive_elsewhere';
        await expectLater(
          client.listConversations,
          throwsA(
            isA<MessagesClientException>().having(
              (e) => e.message,
              'message',
              contains('--claim-session'),
            ),
          ),
        );

        final report = await client.checkDomHealth();
        expect(report.ok, isFalse);
        expect(report.sessionIssue, contains('--claim-session'));

        final claimingClient = CdpMessagesClient(
          cdpUrl: server.httpUri,
          claimSession: true,
          stepDelay: Duration.zero,
        );
        final list = await claimingClient.listConversations();
        expect(list, hasLength(3));
        expect(server.sessionState, 'active');
      },
    );

    test('fails fast when phone_unreachable banner is active', () async {
      server.sessionState = 'phone_unreachable';
      await expectLater(
        client.listConversations,
        throwsA(
          isA<MessagesClientException>().having(
            (e) => e.message,
            'message',
            contains('Trying to reach your phone'),
          ),
        ),
      );
    });

    test(
      'mark-read falls back to opening thread when menu lacks Mark as read',
      () async {
        server.omitMarkAsReadMenuItem = true;
        final updated = await client.setConversationUnread(
          'Acme Dental',
          unread: false,
        );
        expect(updated.id, 'thread-unread');
        expect(updated.isUnread, isFalse);
        expect(server.markedReadViaOpen, isTrue);
      },
    );
  });
}

final class _FakeCdpServer {
  final HttpServer _httpServer;
  final List<Map<String, Object?>> conversationsJson;
  final mouseEvents = <Map<String, Object?>>[];
  bool includeMessagesTab = true;
  int listStatusCode = HttpStatus.ok;
  String? rawListBody;
  String? closeSocketOnExpr;
  String? failOnExpr;
  int sessionCount = 0;
  bool spamDialogClosed = false;
  String sessionState = 'active';
  bool omitMarkAsReadMenuItem = false;
  bool markedReadViaOpen = false;
  String _currentPath = '/web/conversations/thread-active';

  _FakeCdpServer._(this._httpServer, this.conversationsJson) {
    _httpServer.listen(_handleRequest);
  }

  Uri get httpUri => Uri.parse('http://127.0.0.1:${_httpServer.port}');

  static Future<_FakeCdpServer> start({
    required List<Map<String, Object?>> conversationsJson,
  }) async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _FakeCdpServer._(httpServer, conversationsJson);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (request.uri.path == '/json/list') {
      request.response.statusCode = listStatusCode;
      if (rawListBody != null) {
        request.response.write(rawListBody);
        await request.response.close();
        return;
      }
      final targets = [
        {
          'type': 'page',
          'url': 'https://example.com/',
          'webSocketDebuggerUrl': 'ws://127.0.0.1:${_httpServer.port}/ws/other',
        },
        if (includeMessagesTab)
          {
            'type': 'page',
            'url': 'https://messages.google.com/web/conversations',
            'webSocketDebuggerUrl':
                'ws://127.0.0.1:${_httpServer.port}/ws/messages',
          },
      ];
      request.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(targets));
      await request.response.close();
      return;
    }

    if (request.uri.path == '/ws/messages') {
      sessionCount++;
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((raw) {
        if (raw is! String) return;
        final msg = jsonDecode(raw) as Map<String, Object?>;
        final id = msg['id'] as int;
        final method = msg['method'] as String;
        final params = msg['params'] as Map<String, Object?>? ?? const {};
        if (method == 'Runtime.evaluate') {
          final expr = params['expression'] as String? ?? '';
          if (closeSocketOnExpr != null && expr.contains(closeSocketOnExpr!)) {
            socket.close();
            return;
          }
          if (failOnExpr != null && expr.contains(failOnExpr!)) {
            socket.add(
              jsonEncode({
                'id': id,
                'error': {'code': -32000, 'message': 'Injected CDP failure'},
              }),
            );
            return;
          }
        }
        socket.add(
          jsonEncode({'id': id, 'result': _handleCdpCall(method, params)}),
        );
      });
      return;
    }

    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Map<String, Object?> _handleCdpCall(
    String method,
    Map<String, Object?> params,
  ) {
    if (method == 'Input.dispatchMouseEvent') {
      mouseEvents.add(params);
      return const {};
    }
    if (method == 'Runtime.evaluate') {
      final expr = params['expression'] as String? ?? '';
      return {
        'result': {'type': 'object', 'value': _evaluateExpression(expr)},
      };
    }
    return const {};
  }

  Object? _evaluateExpression(String expr) {
    if (expr.contains('window.__gmessagesHax =')) return null;
    if (expr == 'window.__gmessagesHax.listConversations()') {
      return conversationsJson;
    }
    if (expr == 'window.__gmessagesHax.getSessionState()') {
      return {'state': sessionState, 'detail': '', 'hasClaimButton': true};
    }
    if (expr == 'window.__gmessagesHax.claimSession()') {
      sessionState = 'active';
      return 'CLICKED';
    }
    if (expr ==
        'document.querySelectorAll("mws-conversation-list-item").length') {
      return 3;
    }
    if (expr == 'window.__gmessagesHax.checkDomHealth()') {
      final issue = sessionState == 'active'
          ? null
          : 'Google Messages is active in another tab or browser '
                '("Use here" modal is open; pass --claim-session to '
                'take over).';
      return {
        'ok': issue == null,
        'selectorCounts': {'mws-conversation-list-item': 3},
        'missingRequiredSelectors': <String>[],
        'sessionIssue': issue,
      };
    }
    if (expr == 'window.__gmessagesHax.readMessages()') {
      return _sampleMessages;
    }
    if (expr.contains('const active = convs.find')) {
      return {
        'conversation': conversationsJson.first,
        'messages': _sampleMessages,
      };
    }
    if (expr == 'window.__gmessagesHax.listSpam()') {
      return [
        {
          'name': '+1 555-0199',
          'snippet': 'Claim prize at scam.example',
          'timestamp': 'Yesterday',
          'actionLabel': 'Unblock',
          'urls': ['scam.example'],
        },
      ];
    }
    if (expr.contains('data-e2e-spam-and-blocked-conversation') &&
        expr.endsWith('.length')) {
      return 1;
    }
    if (expr.contains('mat-dialog-actions button[aria-label=Done]')) {
      spamDialogClosed = true;
      return null;
    }
    if (expr == 'location.pathname') {
      return _currentPath;
    }
    if (expr.contains('return "ok"')) {
      final match = RegExp('"(/web/conversations/[^"]+)"').firstMatch(expr);
      if (match != null) {
        _currentPath = match.group(1)!;
        if (_currentPath.endsWith('thread-unread')) {
          markedReadViaOpen = true;
        }
      }
      return 'ok';
    }
    if (expr.contains('getAttribute("data-e2e-is-unread") || "false"')) {
      return markedReadViaOpen ? 'false' : 'true';
    }
    if (expr.contains('data-e2e-is-unread') &&
        expr.contains('scrollIntoView')) {
      final match = RegExp('"(/web/conversations/[^"]+)"').firstMatch(expr);
      if (match != null) _currentPath = match.group(1)!;
      return null;
    }
    if (expr.contains('return "TYPED"')) return 'TYPED';
    if (expr.contains('NO_SEND_BUTTON')) {
      return {'status': 'READY', 'x': 420.5, 'y': 610.0};
    }
    if (expr.contains('return "OPENED"')) return 'OPENED';
    if (expr.contains('return "CLICKED"')) {
      if (omitMarkAsReadMenuItem && expr.contains('"Mark as read"')) {
        return 'NO_MENU_ITEM';
      }
      return 'CLICKED';
    }
    if (expr.contains('return "BLOCKED"')) return 'BLOCKED';
    return null;
  }

  static const _sampleMessages = [
    {
      'id': 'm1',
      'text': 'bumped to noon',
      'ariaLabel': 'You said: bumped to noon',
      'isOutgoing': true,
    },
  ];

  Future<void> close() => _httpServer.close(force: true);
}
