import Foundation

extension InstructionSnapshotBuilder {
    func reconcile(
        projectRoot: URL,
        workingDirectory: URL,
        globalRoot: URL?,
        discovery: Discovery,
        verification: InstructionRuntimeVerification?,
        now: Date,
    ) -> InstructionSnapshot {
        let loadedKeys = Set(verification?.loadedPaths.map(pathKey) ?? [])
        var matchedLoadedKeys = Set<String>()
        var sources = discovery.sources.map { file in
            let key = pathKey(file.url.path)
            let loaded = loadedKeys.contains(key)
            if loaded {
                matchedLoadedKeys.insert(key)
            }
            return InstructionSource(
                path: file.url.path,
                displayPath: displayPath(for: file.url, projectRoot: projectRoot, globalRoot: globalRoot),
                scope: file.scope,
                state: state(for: file, key: key, loaded: loaded, verification: verification),
                signature: file.signature,
            )
        }
        if let verification {
            for path in verification.loadedPaths where !matchedLoadedKeys.contains(pathKey(path)) {
                let url = URL(fileURLWithPath: path)
                let currentSignature = signature(url)
                sources.append(InstructionSource(
                    path: path,
                    displayPath: displayPath(for: url, projectRoot: projectRoot, globalRoot: globalRoot),
                    scope: scope(for: url, projectRoot: projectRoot, globalRoot: globalRoot),
                    state: currentSignature == nil ? .loadedSourceUnavailable : .loadedRuntimeOnly,
                    signature: currentSignature,
                ))
            }
        }
        sources.sort { ($0.scope.rawValue, $0.displayPath) < ($1.scope.rawValue, $1.displayPath) }
        return InstructionSnapshot(
            projectRoot: projectRoot.path,
            workingDirectory: workingDirectory.path,
            globalRoot: globalRoot?.path,
            sources: sources,
            verification: verification,
            refreshedAt: now,
            watchedDirectories: discovery.watchedDirectories,
        )
    }

    func state(
        for file: DiscoveredFile,
        key: String,
        loaded: Bool,
        verification: InstructionRuntimeVerification?,
    ) -> InstructionSourceState {
        guard let verification else {
            return file.shadowed ? .shadowed : .detected
        }
        if loaded {
            if let baseline = verification.signatures[key], baseline != file.signature {
                return .changedAfterLoad
            }
            return .loaded
        }
        if file.expected {
            return .expectedNotLoaded
        }
        return file.shadowed ? .shadowed : .detected
    }

    func makeVerification(
        paths: [String],
        discovered: [DiscoveredFile],
        at date: Date,
    ) -> InstructionRuntimeVerification {
        let uniquePaths = unique(paths.map { normalizedPath(URL(fileURLWithPath: $0)) })
        var signatures: [String: InstructionFileSignature] = [:]
        for path in uniquePaths {
            if let value = signature(URL(fileURLWithPath: path)) {
                signatures[pathKey(path)] = value
            }
        }
        for file in discovered where uniquePaths.contains(where: { pathKey($0) == pathKey(file.url.path) }) {
            signatures[pathKey(file.url.path)] = file.signature
        }
        return InstructionRuntimeVerification(loadedPaths: uniquePaths, signatures: signatures, verifiedAt: date)
    }
}
