import Foundation

enum AppleMailScripts {
    private static let common = """
    ObjC.import("Foundation");
    const Mail = Application("/System/Applications/Mail.app");
    const localAccountID = "apple-mail-local", maxAccounts = 200, maxMailboxes = 5000;
    const maxDepth = 64, maxMessages = 50000;
    const clean = (value, limit = 1000) => String(value || "").replace(/\\u0000/g, "").slice(0, limit);
    const mailboxID = (accountID, path) => accountID + "\\u001F" + path.join("\\u001F");
    const coverage = () => ({ issues: new Set(), issue(name) { this.issues.add(name); } });
    function folderAccountID(folder) {
      try { return clean(folder.account().id(), 500) || localAccountID; } catch (_) { return localAccountID; }
    }
    function append(folder, accountID, parent, depth, rows, seen, report) {
      if (depth >= maxDepth) { report.issue("hierarchyTruncated"); return; }
      if (rows.length >= maxMailboxes) { report.issue("mailboxEnumerationTruncated"); return; }
      let name; try { name = clean(folder.name()); } catch (_) { report.issue("unreadableMailbox"); return; }
      const path = parent.concat([name]), id = mailboxID(accountID, path);
      if (!seen.has(id)) { seen.add(id); rows.push({ folder, accountID, mailboxID: id, name, path }); }
      let children; try { children = folder.mailboxes(); } catch (_) { report.issue("unreadableMailbox"); return; }
      for (const child of children) append(child, accountID, path, depth + 1, rows, seen, report);
    }
    function source(report, selection = {}) {
      let listed;
      try {
        if (selection.accountID && selection.accountID !== localAccountID) {
          const ids = Mail.accounts.id();
          if (ids.length > maxAccounts) report.issue("accountEnumerationTruncated");
          listed = ids.slice(0, maxAccounts).includes(selection.accountID)
            ? [Mail.accounts.byId(selection.accountID)] : [];
        } else listed = Mail.accounts();
      } catch (_) { report.issue("unreadableAccount"); listed = []; }
      if (listed.length > maxAccounts) {
        report.issue("accountEnumerationTruncated"); listed = listed.slice(0, maxAccounts);
      }
      const accounts = [], rows = [], seen = new Set();
      for (const account of listed) {
        let id, name, boxes;
        try {
          id = clean(account.id(), 500);
          if (selection.accountID && selection.accountID !== id) continue;
          name = clean(account.name());
          accounts.push({ id, name });
          if (selection.mailboxID) {
            const path = selection.mailboxID.split("\\u001F");
            if (path.shift() !== id || !path.length || path.length > maxDepth) continue;
            let folder = account;
            for (const segment of path) {
              folder = folder.mailboxes.byName(segment);
              if (clean(folder.name()) !== segment) throw new Error("Mailbox changed");
            }
            rows.push({ folder, accountID: id, mailboxID: selection.mailboxID, name: path.slice(-1)[0], path });
            continue;
          }
          boxes = account.mailboxes();
        }
        catch (_) { report.issue("unreadableAccount"); continue; }
        for (const box of boxes) append(box, id, [], 0, rows, seen, report);
      }
      let local = [];
      if (!selection.accountID || selection.accountID === localAccountID) {
        try { local = Mail.mailboxes(); } catch (_) { report.issue("unreadableMailbox"); }
      }
      for (const box of local) if (folderAccountID(box) === localAccountID) {
        append(box, localAccountID, [], 0, rows, seen, report);
      }
      if (rows.some(row => row.accountID === localAccountID)) accounts.push({ id: localAccountID, name: "On My Mac" });
      return { accounts, rows };
    }
    """

    static let discover = common + """
    const report = coverage(), listed = source(report);
    const boxes = listed.rows.map(row => ({
      id: row.mailboxID, accountID: row.accountID, name: row.name, path: row.path
    }));
    JSON.stringify({ accounts: listed.accounts, mailboxes: boxes });
    """

    static let search = common + AppleMailNativeSearch.script + """
    const query = JSON.parse(ObjC.unwrap($.NSProcessInfo.processInfo.arguments.js.slice(-1)[0]));
    const limit = Math.min(Math.max(Number(query.resultLimit || 20), 1), 100);
    const contains = (value, term) => !term || String(value || "").toLowerCase().includes(String(term).toLowerCase());
    function metadata(message, location) {
      const received = message.dateReceived();
      return { id: clean(message.id(), 500), accountID: location.accountID, mailboxID: location.mailboxID,
        messageID: clean(message.messageId(), 1000) || null,
        sender: clean(message.sender()), subject: clean(message.subject()),
        receivedAt: received ? received.getTime() / 1000 : null, headers: {}, body: null,
        contentAvailability: "metadataOnly", bodyIsTruncated: false, attachments: [] };
    }
    const report = coverage(), listed = source(report, query), known = listed.accounts.map(account => account.id);
    if (query.accountID && !known.includes(query.accountID) && report.issues.size === 0) {
      JSON.stringify({ messages: [], unsupportedAccount: true, completeness: "complete", coverageIssues: [] });
    } else {
      const matches = []; let inspected = 0, matchCount = 0, newest = null, newestCount = 0;
      locations: for (const location of listed.rows) {
        if (inspected >= maxMessages) { report.issue("messageEnumerationTruncated"); break locations; }
        if (query.accountID && query.accountID !== location.accountID) continue;
        if (query.mailboxID && query.mailboxID !== location.mailboxID) continue;
        const messages = location.folder.messages;
        let ids, dates, senders, subjects, count;
        try {
          const filtered = nativeMessages(location.folder, query);
          // Cap individual getters at 32 matches; broader queries retain stable bulk reads.
          const selected = filtered && filtered.length <= 32 ? filtered : null;
          count = selected ? selected.length : messages.length;
          if (!Number.isInteger(count) || count < 0) throw new Error("Invalid count");
          if (count > maxMessages - inspected) { report.issue("messageEnumerationTruncated"); continue; }
          ids = selected ? selected.map(row => row.id()) : messages.id();
          dates = selected ? selected.map(row => row.dateReceived()) : messages.dateReceived();
          senders = selected ? selected.map(row => row.sender()) : messages.sender();
          subjects = selected ? selected.map(row => row.subject()) : messages.subject();
          const after = selected ? selected.map(row => row.id()) : messages.id();
          if (![ids, dates, senders, subjects, after].every(values => Array.isArray(values) && values.length === count)
              || new Set(ids).size !== count || ids.some((id, index) => id !== after[index])) {
            throw new Error("Mailbox changed during read");
          }
        } catch (_) { report.issue("unreadableMailbox"); continue; }
        inspected += count;
        for (let index = 0; index < count; index++) {
          const id = ids[index], received = dates[index], sender = senders[index], subject = subjects[index];
          if (!Number.isInteger(id) || id <= 0 || typeof sender !== "string" || typeof subject !== "string"
              || (received !== null && received !== undefined && !(received instanceof Date))) {
            report.issue("unreadableMailbox"); continue;
          }
          const seconds = received ? received.getTime() / 1000 : null;
          if (!contains(sender, query.sender) || !contains(subject, query.subject)) continue;
          if (query.receivedAfter != null && (seconds === null || seconds < query.receivedAfter)) continue;
          if (query.receivedBefore != null && (seconds === null || seconds > query.receivedBefore)) continue;
          matchCount += 1; if (seconds === null) report.issue("missingReceivedDate");
          if (seconds !== null && (newest === null || seconds > newest)) { newest = seconds; newestCount = 1; }
          else if (seconds !== null && seconds === newest) newestCount += 1;
          const row = { id: clean(id, 500), sender: clean(sender), subject: clean(subject), receivedAt: seconds };
          matches.push({ row, location });
          matches.sort((left, right) => (right.row.receivedAt || 0) - (left.row.receivedAt || 0)
            || left.location.mailboxID.localeCompare(right.location.mailboxID) || left.row.id.localeCompare(right.row.id));
          if (matches.length > limit) matches.pop();
        }
      }
      const resolved = [];
      for (const candidate of matches) {
        try {
          const row = metadata(candidate.location.folder.messages.byId(Number(candidate.row.id)), candidate.location);
          if (["id", "sender", "subject", "receivedAt"].some(key => row[key] !== candidate.row[key])) {
            throw new Error("Message changed during read");
          }
          resolved.push(row);
        } catch (_) { report.issue("unreadableMailbox"); }
      }
      if (matchCount > limit) report.issue("resultLimitReached");
      if (newestCount > 1) report.issue("latestTie");
      const issues = Array.from(report.issues).sort();
      JSON.stringify({ messages: resolved, unsupportedAccount: false,
        completeness: issues.length === 0 ? "complete" : "partial", coverageIssues: issues });
    }
    """

    static let message = common + """
    const reference = JSON.parse(ObjC.unwrap($.NSProcessInfo.processInfo.arguments.js.slice(-1)[0]));
    function headers(message) {
      const result = {}; const all = clean(message.allHeaders(), 12000);
      for (const line of all.split(/\\r?\\n/)) {
        const match = line.match(/^(From|To|Cc|Reply-To|Message-ID):\\s*(.*)$/i);
        if (match && Object.keys(result).length < 8) result[match[1]] = clean(match[2], 1000);
      }
      return result;
    }
    function attachment(row) {
      return { id: clean(row.id(), 500), name: clean(row.name()), mimeType: null, byteCount: null,
        availability: row.downloaded() ? "available" : "notDownloaded" };
    }
    function snapshot(message, location) {
      const content = message.content();
      const text = content === null || content === undefined ? null : clean(content, 32001);
      const received = message.dateReceived();
      return { id: clean(message.id(), 500), accountID: location.accountID, mailboxID: location.mailboxID,
        messageID: clean(message.messageId(), 1000) || null,
        sender: clean(message.sender()), subject: clean(message.subject()),
        receivedAt: received ? received.getTime() / 1000 : null, headers: headers(message),
        body: text === null ? null : text.slice(0, 32000),
        contentAvailability: text === null ? "unavailable" : "available",
        bodyIsTruncated: text !== null && text.length > 32000,
        attachments: message.mailAttachments().slice(0, 32).map(attachment) };
    }
    var found = null; const report = coverage(), listed = source(report, reference);
    for (const location of listed.rows) {
      if (found || location.accountID !== reference.accountID || location.mailboxID !== reference.mailboxID) continue;
      const id = Number(reference.id);
      if (!Number.isSafeInteger(id) || id <= 0 || String(id) !== reference.id) continue;
      try {
        const mail = location.folder.messages.byId(id);
        if (clean(mail.id(), 500) === reference.id) found = snapshot(mail, location);
      } catch (_) { report.issue("unreadableMailbox"); }
    }
    JSON.stringify({ messages: found ? [found] : [], unsupportedAccount: false });
    """
}
