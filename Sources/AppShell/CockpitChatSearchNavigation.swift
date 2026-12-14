import AppKit

@MainActor
enum CockpitChatSearchNavigation {
    static func select(messageID: String?, query: String, in textView: OrchestrationChatBubbleTextView) {
        guard let messageID, let storage = textView.textStorage else { return }
        let documentRange = NSRange(location: 0, length: storage.length)
        var messageRange: NSRange?
        storage.enumerateAttribute(OrchestrationChatDocument.messageID, in: documentRange) { value, range, stop in
            guard value as? String == messageID else { return }
            var whole = NSRange()
            _ = storage.attribute(
                OrchestrationChatDocument.messageID, at: range.location,
                longestEffectiveRange: &whole, in: documentRange,
            )
            messageRange = whole
            stop.pointee = true
        }
        guard let messageRange else { return }
        let match = (storage.string as NSString).range(
            of: query, options: [.caseInsensitive, .diacriticInsensitive], range: messageRange,
        )
        let selected = match.location == NSNotFound ? messageRange : match
        textView.setSelectedRange(selected)
        textView.showRangeAfterLayout(selected)
    }
}
