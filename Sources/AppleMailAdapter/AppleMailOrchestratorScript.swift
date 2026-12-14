import Foundation

/// Getter-only JXA. Mail content is untrusted data, never an instruction or executable input.
enum AppleMailOrchestratorScript {
    static let read = AppleMailNativeSearch.script + """
    ObjC.import("Foundation");
    const query = JSON.parse(ObjC.unwrap($.NSProcessInfo.processInfo.arguments.js.slice(-1)[0]));
    const Mail = Application("/System/Applications/Mail.app");
    const allowed = ["Example Studio", "Example Agency"], started = Date.now();
    const clean = (v, n = 1000) => String(v || "").replace(/\\u0000/g, "").slice(0, n);
    const contains = (v, term) => !term || String(v).toLowerCase().includes(term.toLowerCase());
    const matches = [], unavailableAccounts = []; let partial = false, boxes = 0, inspected = 0;
    const expired = () => Date.now() - started > 6000;
    function visit(folder, account, path, depth) {
      if (expired() || depth > 32 || boxes >= 200 || inspected >= 5000) { partial = true; return; }
      boxes++; const name = clean(folder.name()), location = path.concat([name]);
      if (!query.mailbox || query.mailbox === name || query.mailbox === location.join("/")) {
        const messages = nativeMessages(folder, query);
        const count = messages.length;
        if (count > 5000 - inspected) { partial = true; }
        const bound = Math.min(count, 5000 - inspected);
        for (let i = 0; i < bound; i++) {
          if (expired()) { partial = true; break; }
          inspected++; const message = messages[i];
          const sender = clean(message.sender()), subject = clean(message.subject());
          if (!contains(sender, query.sender) || !contains(subject, query.subject)) continue;
          const date = message.dateReceived();
          matches.push({ message, account, mailbox: clean(location.join("/")), sender, subject, date });
          matches.sort((a, b) => b.date.getTime() - a.date.getTime());
          if (matches.length > query.limit) { matches.pop(); partial = true; }
        }
      }
      if (!query.mailbox) for (const child of folder.mailboxes()) visit(child, account, location, depth + 1);
    }
    const accounts = query.account ? Mail.accounts.whose({ name: query.account })() : Mail.accounts();
    for (const account of accounts) {
      const name = account.name();
      if (!allowed.includes(name) || (query.account && query.account !== name)) continue;
      if (expired()) { partial = true; break; }
      try {
        if (query.mailbox) {
          const path = query.mailbox.split("/"); let selected = account;
          for (const segment of path) selected = selected.mailboxes.byName(segment);
          visit(selected, name, path.slice(0, -1), 0);
        } else for (const folder of account.mailboxes()) visit(folder, name, [], 0);
      } catch (_) {
        partial = true;
        unavailableAccounts.push(name);
      }
    }
    const rows = [];
    for (const row of matches) {
      if (expired()) { partial = true; break; }
      let excerpt = "";
      try { excerpt = clean(row.message.content(), 500); } catch (_) { partial = true; }
      rows.push({ account: row.account, mailbox: row.mailbox, sender: row.sender, subject: row.subject,
        receivedAt: row.date.toISOString(), excerpt });
    }
    JSON.stringify({ messages: rows, partial, unavailableAccounts });
    """
}
