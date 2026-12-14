import Foundation

/// Materialize the native filtered collection once; repeated JXA specifier reads rescan Mail.
enum AppleMailNativeSearch {
    static let script = """
    function nativeMessages(folder, query) {
      const criteria = [];
      if (query.sender) criteria.push({ sender: { _contains: query.sender } });
      if (query.subject) criteria.push({ subject: { _contains: query.subject } });
      if (query.receivedAfter !== null && query.receivedAfter !== undefined) {
        criteria.push({ dateReceived: { _greaterThanEquals: new Date(query.receivedAfter * 1000) } });
      }
      if (query.receivedBefore !== null && query.receivedBefore !== undefined) {
        criteria.push({ dateReceived: { _lessThanEquals: new Date(query.receivedBefore * 1000) } });
      }
      if (!criteria.length) return null;
      const predicate = criteria.length === 1 ? criteria[0] : { _and: criteria };
      return folder.messages.whose(predicate, { ignoring: "case" })();
    }
    """
}
