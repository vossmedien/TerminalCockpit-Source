import CodexAPI
import CodexAppServerProtocol

extension AppServerSessionSource: CodexModelCatalogReading {
    public func readModels(includeHidden: Bool) async throws -> [CodexModelOption] {
        let client = try await appServerConnection()
        var cursor: String?
        var result: [CodexModelOption] = []
        repeat {
            let page = try await client.listModels(cursor: cursor, limit: 100, includeHidden: includeHidden)
            result += page.data.map(modelOption)
            cursor = page.nextCursor
        } while cursor != nil
        return result
    }
}

private extension AppServerSessionSource {
    func modelOption(_ descriptor: ModelDescriptor) -> CodexModelOption {
        CodexModelOption(
            id: descriptor.id,
            model: descriptor.model,
            displayName: descriptor.displayName,
            description: descriptor.description,
            hidden: descriptor.hidden,
            isDefault: descriptor.isDefault,
            defaultReasoningEffort: descriptor.defaultReasoningEffort,
            reasoningOptions: descriptor.supportedReasoningEfforts.map {
                CodexReasoningOption(effort: $0.reasoningEffort, description: $0.description)
            },
            availabilityMessage: descriptor.availabilityNux?.message,
            upgrade: upgrade(descriptor),
        )
    }

    func upgrade(_ descriptor: ModelDescriptor) -> CodexModelUpgrade? {
        if let info = descriptor.upgradeInfo {
            return CodexModelUpgrade(
                model: info.model,
                copy: info.upgradeCopy,
                migrationMarkdown: info.migrationMarkdown,
                link: info.modelLink,
            )
        }
        guard let model = descriptor.upgrade else { return nil }
        return CodexModelUpgrade(model: model, copy: nil, migrationMarkdown: nil, link: nil)
    }
}
