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
    });

    test('throws helpful error when no Messages tab is open', () async {
      server.includeMessagesTab = false;
      expect(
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

    test('checkDomHealth reports CDP backend and selector counts', () async {
      final report = await client.checkDomHealth();
      expect(report.ok, isTrue);
      expect(report.backendUsed, MessagesBackend.cdp);
      expect(report.selectorCounts['mws-conversation-list-item'], 3);
    });

    test(
      'readThread preserves unread state and switches read threads',
      () async {
        final blocked = await client.readThread('Acme Dental');
        expect(blocked.skippedOpenToPreserveUnread, isTrue);
        expect(blocked.backendUsed, MessagesBackend.cdp);
        expect(blocked.messages.single.text, unreadConv.snippet);

        final read = await client.readThread('Alex and Sam');
        expect(read.skippedOpenToPreserveUnread, isFalse);
        expect(read.backendUsed, MessagesBackend.cdp);
        expect(read.restoredActiveHref, '/web/conversations/thread-active');
        expect(read.messages.single.text, 'bumped to noon');
      },
    );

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

      final live = await client.sendMessage('Alex and Sam', 'STOP');
      expect(live.sent, isTrue);
      expect(live.backendUsed, MessagesBackend.cdp);
      expect(live.restoredActiveHref, '/web/conversations/thread-active');
      expect(server.mouseEvents.map((e) => e['type']), [
        'mouseMoved',
        'mousePressed',
        'mouseReleased',
      ]);
      expect(server.mouseEvents.first['x'], 420.5);
      expect(server.mouseEvents.first['y'], 610.0);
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
  });
}

final class _FakeCdpServer {
  final HttpServer _httpServer;
  final List<Map<String, Object?>> conversationsJson;
  final mouseEvents = <Map<String, Object?>>[];
  bool includeMessagesTab = true;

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
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((raw) {
        if (raw is! String) return;
        final msg = jsonDecode(raw) as Map<String, Object?>;
        final id = msg['id'] as int;
        final method = msg['method'] as String;
        final params = msg['params'] as Map<String, Object?>? ?? const {};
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
    if (expr == 'window.__gmessagesHax.checkDomHealth()') {
      return {
        'ok': true,
        'selectorCounts': {'mws-conversation-list-item': 3},
        'missingRequiredSelectors': <String>[],
      };
    }
    if (expr == 'window.__gmessagesHax.readMessages()') {
      return [
        {
          'id': 'm1',
          'text': 'bumped to noon',
          'ariaLabel': 'You said: bumped to noon',
          'isOutgoing': true,
        },
      ];
    }
    if (expr == 'location.pathname') {
      return '/web/conversations/thread-active';
    }
    if (expr.contains('return "ok"')) return 'ok';
    if (expr.contains('return "TYPED"')) return 'TYPED';
    if (expr.contains('NO_SEND_BUTTON')) {
      return {'status': 'READY', 'x': 420.5, 'y': 610.0};
    }
    if (expr.contains('return "OPENED"')) return 'OPENED';
    if (expr.contains('return "CLICKED"')) return 'CLICKED';
    if (expr.contains('return "BLOCKED"')) return 'BLOCKED';
    return null;
  }

  Future<void> close() => _httpServer.close(force: true);
}
