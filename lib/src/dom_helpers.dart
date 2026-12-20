// Copyright 2026 Kevin Moore. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'messages_client.dart';
import 'models.dart';

/// In-page DOM helper library injected into the Google Messages web app by
/// both the JXA and CDP backends.
const domHelpersJs = r'''
window.__gmessagesHax = {
  listConversations() {
    const items = [...document.querySelectorAll("mws-conversation-list-item")];
    return items.map(item => {
      const a = item.querySelector("a[data-e2e-conversation]");
      const href = a ? (a.getAttribute("href") || "") : "";
      const id = href.split("/").filter(Boolean).pop() || "";
      const name = (item.querySelector("[data-e2e-conversation-name]")?.textContent || "").trim();
      const snippet = (item.querySelector("[data-e2e-conversation-snippet]")?.textContent || "").trim();
      const tsEl = item.querySelector("mws-relative-timestamp div[aria-label], mws-relative-timestamp");
      const timestamp = (tsEl?.textContent || "").trim();
      const timestampLabel = tsEl?.getAttribute("aria-label") || "";
      const isUnread = a?.getAttribute("data-e2e-is-unread") === "true" ||
          item.querySelector(".unread") !== null;
      const isPinned = a?.getAttribute("data-e2e-is-pinned") === "true";
      const isMuted = a?.getAttribute("data-e2e-is-muted") === "true";
      const isActive = Boolean(
        a && (a.classList.contains("selected") || a.getAttribute("aria-selected") === "true")
      );
      return {id, href, name, snippet, timestamp, timestampLabel, isUnread, isPinned, isMuted, isActive};
    });
  },
  readMessages() {
    const wrappers = [...document.querySelectorAll("mws-message-wrapper")];
    return wrappers.map(w => {
      const id = w.getAttribute("msg-id") ||
          w.querySelector("[data-e2e-message-id]")?.getAttribute("data-e2e-message-id") || "";
      const isOutgoing = w.getAttribute("is-outgoing") === "true";
      const isUnread = w.getAttribute("is-unread") === "true";
      const isRcs = w.querySelector("[data-e2e-message-rcs]")?.getAttribute("data-e2e-message-rcs") === "true";
      const focusEl = w.querySelector(".msg-focus-element");
      const ariaLabel = focusEl?.getAttribute("aria-label") || "";
      const textEl = w.querySelector("mws-text-message-part, .text-msg");
      const text = (textEl?.textContent || "").trim() || ariaLabel;
      const tsEl = w.querySelector("mws-relative-timestamp, .msg-timestamp");
      const timestamp = (tsEl?.textContent || "").trim();
      return {id, text, ariaLabel, timestamp, isOutgoing, isUnread, isRcs};
    }).filter(m => m.text.length > 0 || m.ariaLabel.length > 0);
  },
  listSpam() {
    const rows = [...document.querySelectorAll("[data-e2e-spam-and-blocked-conversation]")];
    const urlRegex = /(?:https?:\/\/)?(?:[a-zA-Z0-9-]+\.)+[a-zA-Z]{2,}(?:\/[^\s"<>)]*)?/g;
    return rows.map(r => {
      const name = (r.querySelector("[data-e2e-spam-and-blocked-conversation-name]")?.textContent || "").trim();
      const snippet = (r.querySelector(".conv-snippet")?.textContent || "").trim();
      const timestamp = (r.querySelector(".conv-timestamp")?.textContent || "").trim();
      const actionLabel = (r.querySelector("[data-e2e-unblock-unspam-button]")?.textContent || "").trim();
      const urls = (snippet.match(urlRegex) || []).filter(u => !/^[0-9.]+$/.test(u));
      return {name, snippet, timestamp, actionLabel, urls};
    });
  },
  getSessionState() {
    const dialogs = [...document.querySelectorAll("mat-dialog-container, [role=dialog]")];
    for (const d of dialogs) {
      const text = (d.innerText || "").trim();
      if (text.includes("Use Google Messages for web here") ||
          text.includes("open in more than one tab or browser")) {
        const btn = d.querySelector("button[data-e2e-action-button-confirm], button[aria-label='Use here']");
        return {state: "inactive_elsewhere", detail: text, hasClaimButton: Boolean(btn)};
      }
    }
    const banners = [...document.querySelectorAll("mw-banner, [role=alert], .banner, mws-connection-banner")];
    for (const b of banners) {
      const text = (b.innerText || "").trim();
      if (text.includes("Trying to reach your phone")) {
        return {state: "phone_unreachable", detail: text, hasClaimButton: false};
      }
    }
    return {state: "active", detail: "", hasClaimButton: false};
  },
  claimSession() {
    const dialogs = [...document.querySelectorAll("mat-dialog-container, [role=dialog]")];
    for (const d of dialogs) {
      const text = (d.innerText || "").trim();
      if (text.includes("Use Google Messages for web here") ||
          text.includes("open in more than one tab or browser")) {
        const btn = d.querySelector("button[data-e2e-action-button-confirm], button[aria-label='Use here']");
        if (!btn) return "NO_CLAIM_BTN";
        btn.click();
        return "CLICKED";
      }
    }
    return "NO_DIALOG";
  },
  checkDomHealth() {
    const required = [
      "mws-conversation-list-item",
      "a[data-e2e-conversation]",
      "[data-e2e-conversation-name]",
      "[data-e2e-conversation-snippet]",
      "mws-conversation-list-item button.menu-button",
      "button[data-e2e-branded-header-menu-button]"
    ];
    const optionalActiveThread = [
      "mws-message-wrapper",
      "div[contenteditable='true'][data-e2e-message-input-box]",
      "mw-message-send-button button"
    ];
    const selectorCounts = {};
    const missingRequiredSelectors = [];
    for (const sel of required) {
      const count = document.querySelectorAll(sel).length;
      selectorCounts[sel] = count;
      if (count === 0) missingRequiredSelectors.push(sel);
    }
    for (const sel of optionalActiveThread) {
      selectorCounts[sel] = document.querySelectorAll(sel).length;
    }
    const session = this.getSessionState();
    const sessionIssue = session.state === "active"
      ? null
      : (session.state === "inactive_elsewhere"
        ? "Google Messages is active in another tab or browser (\"Use here\" modal is open; pass --claim-session to take over)."
        : "Google Messages cannot reach your phone (\"Trying to reach your phone\" banner is active).");
    return {
      ok: missingRequiredSelectors.length === 0 && sessionIssue === null,
      selectorCounts,
      missingRequiredSelectors,
      sessionIssue
    };
  }
};
''';

ConversationSummary requireSingleMatch(
  List<ConversationSummary> conversations,
  String queryOrId,
) {
  final matches = findMatchingConversations(conversations, queryOrId);
  if (matches.isEmpty) {
    throw MessagesClientException(
      'No conversation matching "$queryOrId" in ${conversations.length} '
      'loaded conversations.',
    );
  }
  return matches.first;
}

ConversationSummary? findActiveConversation(
  Iterable<ConversationSummary> conversations,
) {
  for (final c in conversations) {
    if (c.isActive) return c;
  }
  return null;
}

ThreadReadResult buildSnippetOnlyResult(
  ConversationSummary target,
  String reason,
  MessagesBackend backend,
) => ThreadReadResult(
  conversation: target,
  messages: [
    if (target.snippet.isNotEmpty)
      ThreadMessage(
        id: 'snippet-${target.id}',
        text: target.snippet,
        ariaLabel: '${target.name}: ${target.snippet}',
        timestamp: target.timestamp,
        isOutgoing: target.snippet.startsWith('You: '),
        isUnread: target.isUnread,
      ),
  ],
  skippedOpenToPreserveUnread: true,
  skippedReason: reason,
  backendUsed: backend,
);

ThreadReadResult parseThreadReadJson(
  Map<String, Object?> map,
  MessagesBackend backend, {
  ConversationSummary? fallbackConversation,
}) {
  final convJson = map['conversation'] as Map<String, Object?>?;
  final msgsJson = map['messages'] as List<Object?>? ?? const [];
  return ThreadReadResult(
    conversation: convJson != null
        ? ConversationSummary.fromJson(convJson)
        : fallbackConversation,
    messages: [
      for (final m in msgsJson)
        ThreadMessage.fromJson(m as Map<String, Object?>),
    ],
    restoredActiveHref: map['restoredActiveHref'] as String?,
    backendUsed: backend,
  );
}
