import CodexAPI
import Foundation
import InstructionFeature

extension SessionCommandCoordinator {
    func launchInstructionSnapshot(
        threadID: String?,
        workingDirectory: URL,
        commander: any CodexSessionCommanding,
        runtimePaths: [String]?,
        retainedInstructions: InstructionSnapshot? = nil,
    ) async -> InstructionSnapshot {
        // Configuration-only resume preserves provenance without starting a probe thread.
        if let retainedInstructions {
            return retainedInstructions
        }
        guard let threadID else {
            return instructionBuilder.make(
                projectRoot: instructionBuilder.projectRoot(for: workingDirectory),
                workingDirectory: workingDirectory,
                globalRoot: commander.runtime.environment["CODEX_HOME"].map {
                    URL(fileURLWithPath: $0, isDirectory: true)
                },
            )
        }
        return await instructionSnapshot(
            threadID: threadID,
            workingDirectory: workingDirectory,
            commander: commander,
            runtimePaths: runtimePaths,
        )
    }

    func instructionSnapshot(
        threadID: String,
        workingDirectory: URL,
        commander: any CodexSessionCommanding,
        runtimePaths: [String]?,
    ) async -> InstructionSnapshot {
        let paths: [String]? = if let runtimePaths {
            runtimePaths
        } else {
            try? await commander.instructionSources(
                threadID: threadID,
                workingDirectory: workingDirectory,
            )
        }
        let globalRoot = commander.runtime.environment["CODEX_HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        return instructionBuilder.make(
            projectRoot: instructionBuilder.projectRoot(for: workingDirectory),
            workingDirectory: workingDirectory,
            globalRoot: globalRoot,
            runtimePaths: paths,
        )
    }
}
