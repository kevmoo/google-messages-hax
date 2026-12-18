// Copyright 2026 Kevin Moore. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dom_helpers.dart';
import 'messages_client.dart';
import 'models.dart';

/// Default local Chrome DevTools Protocol endpoint.
final defaultCdpUrl = Uri.parse('http://127.0.0.1:9222');

/// Chrome DevTools Protocol (`--remote-debugging-port`) client that automates
/// the Google Messages web app on Linux, macOS, and Windows.
final class CdpMessagesClient implements MessagesClient {
  final Uri cdpUrl;
  final Duration _stepDelay;

  CdpMessagesClient({
    Uri? cdpUrl,
    Duration stepDelay = const Duration(milliseconds: 350),
  }) : cdpUrl = cdpUrl ?? defaultCdpUrl,
       _stepDelay = stepDelay;

  @override
  Future<List<ConversationSummary>> listConversations({
    int loadMorePages = 0,
  }) => _withSession((session) async {
    for (var i = 0; i < loadMorePages; i++) {
      final clicked = await session.evaluateString(_clickLoadMoreJs);
      if (clicked != 'clicked') break;
      await _sleep(3);
    }
    if (loadMorePages > 0) {
      await session.evaluate(
        'document.querySelector("mws-conversation-list-item")'
        '?.scrollIntoView({block: "start"})',
      );
    }
    final list = await session.evaluateList(
      'window.__gmessagesHax.listConversations()',
    );
    return [
      for (final item in list)
        ConversationSummary.fromJson(item as Map<String, Object?>),
    ];
  });

  @override
  Future<ThreadReadResult> readActiveThread({int scrollUpPages = 0}) =>
      _withSession((session) async {
        await _scrollActiveMessagesUp(session, scrollUpPages);
        final map = await session.evaluateMap(_readActiveThreadJs);
        return parseThreadReadJson(map, MessagesBackend.cdp);
      });

  @override
  Future<ThreadReadResult> readThread(
    String queryOrId, {
    int scrollUpPages = 0,
    int loadMorePages = 0,
    bool allowMarkRead = false,
  }) async {
    final conversations = await listConversations(loadMorePages: loadMorePages);
    final target = requireSingleMatch(conversations, queryOrId);
    final active = findActiveConversation(conversations);
    final blockReason = checkUnreadSafety(
      target: target,
      activeConversation: active,
      allowMarkRead: allowMarkRead,
    );
    if (blockReason != null) {
      return buildSnippetOnlyResult(target, blockReason, MessagesBackend.cdp);
    }
    if (target.isActive || (active != null && target.id == active.id)) {
      return readActiveThread(scrollUpPages: scrollUpPages);
    }
    return _switchAndRead(
      target: target,
      restoreHref: active?.href,
      scrollUpPages: scrollUpPages,
      allowMarkRead: allowMarkRead,
    );
  }

  Future<ThreadReadResult> _switchAndRead({
    required ConversationSummary target,
    required String? restoreHref,
    required int scrollUpPages,
    required bool allowMarkRead,
  }) => _withSession((session) async {
    var messages = const <Object?>[];
    String? restoredActiveHref;
    try {
      final status = await session.evaluateString(
        _clickConversationJs(target.href, allowMarkRead: allowMarkRead),
      );
      if (status != 'ok') {
        throw MessagesClientException(
          'Refused or failed to switch to thread ($status).',
        );
      }
      await _sleep(2);
      await _scrollActiveMessagesUp(session, scrollUpPages);
      messages = await session.evaluateList(
        'window.__gmessagesHax.readMessages()',
      );
    } finally {
      restoredActiveHref = await _restoreActiveThread(session, restoreHref);
    }
    return parseThreadReadJson(
      {'messages': messages, 'restoredActiveHref': restoredActiveHref},
      MessagesBackend.cdp,
      fallbackConversation: target,
    );
  });

  @override
  Future<List<SpamConversationSummary>> listSpamAndBlocked({
    int scrollPages = 3,
  }) => _withSession((session) async {
    try {
      await _openSpamDialog(session);
      await _scrollSpamRows(session, scrollPages);
      final list = await session.evaluateList(
        'window.__gmessagesHax.listSpam()',
      );
      return [
        for (final item in list)
          SpamConversationSummary.fromJson(item as Map<String, Object?>),
      ];
    } finally {
      await session.evaluate(_closeSpamDialogJs);
    }
  });

  @override
  Future<SendMessageResult> sendMessage(
    String queryOrId,
    String text, {
    int loadMorePages = 0,
    bool allowMarkRead = false,
    bool dryRun = false,
  }) async {
    final trimmedText = text.trim();
    if (trimmedText.isEmpty) {
      throw const MessagesClientException('Message text must not be empty.');
    }
    final conversations = await listConversations(loadMorePages: loadMorePages);
    final target = requireSingleMatch(conversations, queryOrId);
    final active = findActiveConversation(conversations);
    final blockReason = checkUnreadSafety(
      target: target,
      activeConversation: active,
      allowMarkRead: allowMarkRead,
    );
    if (blockReason != null) {
      throw MessagesClientException(blockReason);
    }
    if (dryRun) {
      return SendMessageResult(
        conversation: target,
        text: trimmedText,
        dryRun: true,
        sent: false,
        backendUsed: MessagesBackend.cdp,
      );
    }
    return _executeSendAndRestore(
      target: target,
      active: active,
      text: trimmedText,
      allowMarkRead: allowMarkRead,
    );
  }

  Future<SendMessageResult> _executeSendAndRestore({
    required ConversationSummary target,
    required ConversationSummary? active,
    required String text,
    required bool allowMarkRead,
  }) => _withSession((session) async {
    final restoreHref =
        (active != null && !active.isUnread && active.href != target.href)
        ? active.href
        : null;
    String? restored;
    try {
      await _prepareComposeBox(
        session,
        target: target,
        text: text,
        allowMarkRead: allowMarkRead,
      );
      await _dispatchTrustedSendClick(session, target.name);
    } finally {
      restored = await _restoreActiveThread(session, restoreHref);
    }
    return SendMessageResult(
      conversation: target,
      text: text,
      dryRun: false,
      sent: true,
      restoredActiveHref: restored,
      backendUsed: MessagesBackend.cdp,
    );
  });

  Future<void> _prepareComposeBox(
    _CdpSession session, {
    required ConversationSummary target,
    required String text,
    required bool allowMarkRead,
  }) async {
    final switched = await session.evaluateString(
      _clickConversationJs(target.href, allowMarkRead: allowMarkRead),
    );
    if (switched != 'ok') {
      throw MessagesClientException(
        'Failed to prepare message in "${target.name}" ($switched).',
      );
    }
    await _sleep(2);
    final typed = await session.evaluateString(_typeMessageJs(text));
    if (typed != 'TYPED') {
      throw MessagesClientException(
        'Failed to prepare message in "${target.name}" ($typed).',
      );
    }
    await _sleep(1);
  }

  Future<void> _dispatchTrustedSendClick(
    _CdpSession session,
    String targetName,
  ) async {
    final btn = await session.evaluateMap(_locateSendButtonJs);
    final status = btn['status'] as String? ?? 'UNKNOWN';
    if (status != 'READY') {
      throw MessagesClientException(
        'Failed to click Send button in "$targetName" ($status).',
      );
    }
    final x = (btn['x'] as num).toDouble();
    final y = (btn['y'] as num).toDouble();
    await session.send('Input.dispatchMouseEvent', {
      'type': 'mouseMoved',
      'x': x,
      'y': y,
    });
    await session.send('Input.dispatchMouseEvent', {
      'type': 'mousePressed',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
    await session.send('Input.dispatchMouseEvent', {
      'type': 'mouseReleased',
      'x': x,
      'y': y,
      'button': 'left',
      'clickCount': 1,
    });
    await _sleep(1);
  }

  @override
  Future<List<ArchiveConversationResult>> archiveConversations(
    List<String> queriesOrIds, {
    int loadMorePages = 0,
    bool dryRun = false,
  }) async {
    if (queriesOrIds.isEmpty) return const [];
    final conversations = await listConversations(loadMorePages: loadMorePages);
    final targets = [
      for (final q in queriesOrIds) requireSingleMatch(conversations, q),
    ];
    if (dryRun) {
      return [
        for (final t in targets)
          ArchiveConversationResult(
            conversation: t,
            dryRun: true,
            archived: false,
            backendUsed: MessagesBackend.cdp,
          ),
      ];
    }
    return _withSession((session) async {
      final results = <ArchiveConversationResult>[];
      for (final t in targets) {
        final archived = await _archiveOne(session, t.href);
        results.add(
          ArchiveConversationResult(
            conversation: t,
            dryRun: false,
            archived: archived,
            backendUsed: MessagesBackend.cdp,
          ),
        );
      }
      return results;
    });
  }

  Future<bool> _archiveOne(_CdpSession session, String href) async {
    final opened = await session.evaluateString(_openRowMenuJs(href));
    if (opened != 'OPENED') return false;
    await _sleep(1);
    final clicked = await session.evaluateString(
      _clickMenuItemExactJs('Archive'),
    );
    await _sleep(1);
    return clicked == 'CLICKED';
  }

  @override
  Future<List<BlockConversationResult>> blockConversations(
    List<String> queriesOrIds, {
    bool reportSpam = true,
    int loadMorePages = 0,
    bool dryRun = false,
  }) async {
    if (queriesOrIds.isEmpty) return const [];
    final conversations = await listConversations(loadMorePages: loadMorePages);
    final targets = [
      for (final q in queriesOrIds) requireSingleMatch(conversations, q),
    ];
    if (dryRun) {
      return [
        for (final t in targets)
          BlockConversationResult(
            conversation: t,
            dryRun: true,
            blocked: false,
            reportedSpam: reportSpam,
            backendUsed: MessagesBackend.cdp,
          ),
      ];
    }
    return _withSession((session) async {
      final results = <BlockConversationResult>[];
      for (final t in targets) {
        final blocked = await _blockOne(
          session,
          t.href,
          reportSpam: reportSpam,
        );
        results.add(
          BlockConversationResult(
            conversation: t,
            dryRun: false,
            blocked: blocked,
            reportedSpam: reportSpam,
            backendUsed: MessagesBackend.cdp,
          ),
        );
      }
      return results;
    });
  }

  Future<bool> _blockOne(
    _CdpSession session,
    String href, {
    required bool reportSpam,
  }) async {
    final opened = await session.evaluateString(_openRowMenuJs(href));
    if (opened != 'OPENED') return false;
    await _sleep(1);
    final dialogOpened = await session.evaluateString(
      _clickMenuItemContainingJs('Block'),
    );
    if (dialogOpened != 'CLICKED') return false;
    await _sleep(1);
    final confirmed = await session.evaluateString(
      _confirmBlockDialogJs(reportSpam: reportSpam),
    );
    await _sleep(1);
    return confirmed == 'BLOCKED';
  }

  @override
  Future<ConversationSummary> setConversationUnread(
    String queryOrId, {
    required bool unread,
    int loadMorePages = 0,
    bool dryRun = false,
  }) async {
    final conversations = await listConversations(loadMorePages: loadMorePages);
    final target = requireSingleMatch(conversations, queryOrId);
    if (dryRun || target.isUnread == unread) {
      return target;
    }
    final label = unread ? 'Mark as unread' : 'Mark as read';
    final status = await _withSession((session) async {
      final opened = await session.evaluateString(_openRowMenuJs(target.href));
      if (opened != 'OPENED') return opened;
      await _sleep(1);
      return session.evaluateString(_clickMenuItemExactJs(label));
    });
    if (status != 'CLICKED') {
      throw MessagesClientException(
        'Failed to mark "${target.name}" as '
        '${unread ? "unread" : "read"} ($status).',
      );
    }
    return ConversationSummary(
      id: target.id,
      href: target.href,
      name: target.name,
      snippet: target.snippet,
      timestamp: target.timestamp,
      timestampLabel: target.timestampLabel,
      isUnread: unread,
      isPinned: target.isPinned,
      isMuted: target.isMuted,
      isActive: target.isActive,
    );
  }

  @override
  Future<DomHealthReport> checkDomHealth() => _withSession((session) async {
    final map = await session.evaluateMap(
      'window.__gmessagesHax.checkDomHealth()',
    );
    return DomHealthReport.fromJson(map, backendUsed: MessagesBackend.cdp);
  });

  Future<void> _scrollActiveMessagesUp(
    _CdpSession session,
    int scrollUpPages,
  ) async {
    for (var i = 0; i < scrollUpPages; i++) {
      await session.evaluate(_scrollMessagesUpJs);
      await _sleep(3);
    }
  }

  Future<String?> _restoreActiveThread(
    _CdpSession session,
    String? restoreHref,
  ) async {
    if (restoreHref == null || restoreHref.isEmpty) return null;
    await session.evaluate(_restoreThreadJs(restoreHref));
    await _sleep(1);
    return session.evaluateString('location.pathname');
  }

  Future<void> _openSpamDialog(_CdpSession session) async {
    await session.evaluate(_openHeaderMenuJs);
    await _sleep(1);
    await session.evaluate(_clickSpamNavJs);
    for (var w = 0; w < 12; w++) {
      await _sleep(1);
      final count = await session.evaluateInt(
        'document.querySelectorAll("[data-e2e-spam-and-blocked-conversation]")'
        '.length',
      );
      if (count > 0) return;
    }
  }

  Future<void> _scrollSpamRows(_CdpSession session, int scrollPages) async {
    for (var i = 0; i < scrollPages; i++) {
      final prev = await session.evaluateInt(
        'document.querySelectorAll("[data-e2e-spam-and-blocked-conversation]")'
        '.length',
      );
      await session.evaluate(_scrollLastSpamRowJs);
      await _sleep(2);
      final next = await session.evaluateInt(
        'document.querySelectorAll("[data-e2e-spam-and-blocked-conversation]")'
        '.length',
      );
      if (next == prev && next > 0) return;
    }
  }

  Future<void> _sleep(int units) async {
    if (_stepDelay == Duration.zero) return;
    await Future<void>.delayed(_stepDelay * units);
  }

  Future<T> _withSession<T>(Future<T> Function(_CdpSession session) fn) async {
    final wsUrl = await _discoverMessagesTabWsUrl();
    final session = await _CdpSession.connect(wsUrl);
    try {
      await session.evaluate(domHelpersJs);
      return await fn(session);
    } finally {
      await session.close();
    }
  }

  Future<String> _discoverMessagesTabWsUrl() async {
    final listUri = cdpUrl.resolve('/json/list');
    final client = HttpClient();
    try {
      final request = await client.getUrl(listUri);
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        throw MessagesClientException(
          'CDP discovery at $listUri returned HTTP ${response.statusCode}.',
        );
      }
      final body = await utf8.decodeStream(response);
      final targets = jsonDecode(body) as List<Object?>;
      return _extractMessagesWsUrl(targets, cdpUrl);
    } on SocketException catch (e) {
      throw MessagesClientException(
        'Could not connect to Chrome DevTools Protocol at $cdpUrl '
        '(${e.message}). Launch Chrome with --remote-debugging-port=9222 '
        'and a dedicated --user-data-dir.',
      );
    } finally {
      client.close(force: true);
    }
  }
}

String _extractMessagesWsUrl(List<Object?> targets, Uri cdpUrl) {
  for (final raw in targets) {
    final target = raw as Map<String, Object?>;
    final type = target['type'] as String? ?? '';
    final url = target['url'] as String? ?? '';
    final wsUrl = target['webSocketDebuggerUrl'] as String? ?? '';
    if (type == 'page' &&
        url.contains('messages.google.com/web') &&
        wsUrl.isNotEmpty) {
      return wsUrl;
    }
  }
  throw MessagesClientException(
    'No open Google Messages (messages.google.com/web) tab or PWA window '
    'found via CDP at $cdpUrl.',
  );
}

final class _CdpSession {
  final WebSocket _socket;
  late final StreamSubscription<Object?> _subscription;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  var _nextId = 1;

  _CdpSession._(this._socket) {
    _subscription = _socket.listen(
      _onMessage,
      onError: _failAll,
      onDone: () => _failAll(
        const MessagesClientException('CDP WebSocket closed unexpectedly.'),
      ),
    );
  }

  static Future<_CdpSession> connect(String wsUrl) async {
    final socket = await WebSocket.connect(wsUrl);
    return _CdpSession._(socket);
  }

  Future<Map<String, Object?>> send(
    String method, [
    Map<String, Object?>? params,
  ]) {
    final id = _nextId++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    _socket.add(jsonEncode({'id': id, 'method': method, 'params': ?params}));
    return completer.future;
  }

  Future<Object?> evaluate(String expression) async {
    final result = await send('Runtime.evaluate', {
      'expression': expression,
      'returnByValue': true,
    });
    final exceptionDetails = result['exceptionDetails'];
    if (exceptionDetails != null) {
      throw MessagesClientException('CDP JS error: $exceptionDetails');
    }
    final remoteObj = result['result'] as Map<String, Object?>?;
    return remoteObj?['value'];
  }

  Future<String> evaluateString(String expression) async =>
      (await evaluate(expression)) as String? ?? '';

  Future<int> evaluateInt(String expression) async =>
      ((await evaluate(expression)) as num?)?.toInt() ?? 0;

  Future<List<Object?>> evaluateList(String expression) async =>
      (await evaluate(expression)) as List<Object?>? ?? const [];

  Future<Map<String, Object?>> evaluateMap(String expression) async =>
      (await evaluate(expression)) as Map<String, Object?>? ?? const {};

  void _onMessage(Object? raw) {
    if (raw is! String) return;
    final decoded = jsonDecode(raw) as Map<String, Object?>;
    final id = decoded['id'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null) return;
    final error = decoded['error'];
    if (error != null) {
      completer.completeError(MessagesClientException('CDP error: $error'));
      return;
    }
    completer.complete(decoded['result'] as Map<String, Object?>? ?? const {});
  }

  void _failAll(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
    _pending.clear();
  }

  Future<void> close() async {
    await _subscription.cancel();
    await _socket.close();
  }
}

const _clickLoadMoreJs = '''
(() => {
  const btn = document.querySelector("button.load-more, [data-e2e-load-more-conversations]");
  if (!btn) return "none";
  btn.scrollIntoView({block: "end"});
  btn.click();
  return "clicked";
})()
''';

const _scrollMessagesUpJs = '''
(() => {
  const s = document.querySelector("mws-messages-list mws-bottom-anchored");
  if (s) { s.scrollTop = 0; s.dispatchEvent(new Event("scroll")); }
})()
''';

const _readActiveThreadJs = '''
(() => {
  const convs = window.__gmessagesHax.listConversations();
  const active = convs.find(c => c.isActive) || null;
  const messages = window.__gmessagesHax.readMessages();
  return {conversation: active, messages};
})()
''';

const _openHeaderMenuJs = '''
(() => {
  if (!document.querySelector("mw-spam-and-blocked-conversations")) {
    if (!document.querySelector("mw-nav-drawer nav")) {
      document.querySelector("button[data-e2e-branded-header-menu-button]")?.click();
    }
  }
})()
''';

const _clickSpamNavJs = '''
(() => {
  if (!document.querySelector("mw-spam-and-blocked-conversations")) {
    document.querySelector("button[data-e2e-nav-item=SPAM]")?.click();
  }
})()
''';

const _scrollLastSpamRowJs = '''
(() => {
  const rows = document.querySelectorAll("[data-e2e-spam-and-blocked-conversation]");
  if (rows.length) rows[rows.length - 1].scrollIntoView({block: "end"});
})()
''';

const _closeSpamDialogJs = '''
document.querySelector("mat-dialog-actions button[aria-label=Done]")?.click()
''';

const _locateSendButtonJs = '''
(() => {
  const btns = Array.from(document.querySelectorAll("mw-message-send-button button"));
  if (btns.length === 0) return {status: "NO_SEND_BUTTON"};
  const visible = btns.find(b => {
    const r = b.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  }) || btns[btns.length - 1];
  if (visible.disabled) return {status: "SEND_BUTTON_DISABLED"};
  visible.scrollIntoView({block: "center"});
  const r = visible.getBoundingClientRect();
  if (r.width <= 0 || r.height <= 0) return {status: "SEND_BUTTON_HIDDEN"};
  return {status: "READY", x: r.left + r.width / 2, y: r.top + r.height / 2};
})()
''';

String _clickConversationJs(String targetHref, {required bool allowMarkRead}) =>
    '''
(() => {
  const a = document.querySelector('a[href="' + ${jsonEncode(targetHref)} + '"]');
  if (!a) return "not_found";
  if (!${jsonEncode(allowMarkRead)} && a.getAttribute("data-e2e-is-unread") === "true") {
    return "unread_abort";
  }
  a.click();
  return "ok";
})()
''';

String _typeMessageJs(String text) {
  final textJson = jsonEncode(text);
  return '''
(() => {
  const box = document.querySelector('div[contenteditable="true"][data-e2e-message-input-box]');
  if (!box) return "NO_COMPOSE_BOX";
  box.focus();
  box.textContent = $textJson;
  box.dispatchEvent(new InputEvent("input", {bubbles: true, data: $textJson, inputType: "insertText"}));
  return "TYPED";
})()
''';
}

String _restoreThreadJs(String restoreHref) =>
    '''
(() => {
  const a = document.querySelector('a[href="' + ${jsonEncode(restoreHref)} + '"]');
  if (a && a.getAttribute("data-e2e-is-unread") !== "true") {
    a.click();
  }
  const first = document.querySelector("mws-conversation-list-item");
  if (first) first.scrollIntoView({block: "start"});
})()
''';

String _openRowMenuJs(String href) =>
    '''
(() => {
  const a = document.querySelector('a[href="' + ${jsonEncode(href)} + '"]');
  if (!a) return "NOT_FOUND";
  a.scrollIntoView({block: "nearest"});
  const item = a.closest("mws-conversation-list-item");
  const btn = item ? item.querySelector("button.menu-button") : null;
  if (!btn) return "NO_MENU_BTN";
  btn.click();
  return "OPENED";
})()
''';

String _clickMenuItemExactJs(String label) =>
    '''
(() => {
  const item = Array.from(document.querySelectorAll("[role=menuitem], .mat-mdc-menu-item"))
    .find(el => (el.innerText || "").trim() === ${jsonEncode(label)});
  if (!item) return "NO_MENU_ITEM";
  item.click();
  return "CLICKED";
})()
''';

String _clickMenuItemContainingJs(String needle) =>
    '''
(() => {
  const item = Array.from(document.querySelectorAll("[role=menuitem], .mat-mdc-menu-item"))
    .find(el => (el.innerText || "").includes(${jsonEncode(needle)}));
  if (!item) return "NO_MENU_ITEM";
  item.click();
  return "CLICKED";
})()
''';

String _confirmBlockDialogJs({required bool reportSpam}) =>
    '''
(() => {
  const dlg = document.querySelector("mat-dialog-container, [role=dialog]");
  if (!dlg) return "NO_DIALOG";
  const cb = dlg.querySelector("input[type=checkbox]");
  if (cb && Boolean(cb.checked) !== ${jsonEncode(reportSpam)}) {
    cb.click();
  }
  const okBtn = dlg.querySelector("button[aria-label=OK], button.primary-button");
  if (!okBtn) return "NO_OK_BTN";
  okBtn.click();
  return "BLOCKED";
})()
''';
