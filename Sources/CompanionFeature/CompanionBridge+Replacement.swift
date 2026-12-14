import Foundation

public extension CompanionBridge {
    /// Retire the old environment without revoking a newly confirmed peer. Never reused afterward.
    func retireForReplacement() {
        isDisconnecting = true
        connectionGeneration = UUID()
        mirrorLedger.removeAll(from: defaults)
        commandJobs.values.forEach { $0.cancel() }
        voiceJobs.values.forEach { $0.cancel() }
        commandFlushJob?.cancel()
        voiceFlushJob?.cancel()
        commandJobs.removeAll()
        voiceJobs.removeAll()
        commandDetails.removeAll()
        commandReceipts.removeAll()
        fileReplies.removeAll()
        waitingCommands.removeAll()
        commandFlushRequested = false
        voiceFlushRequested = false
    }
}
