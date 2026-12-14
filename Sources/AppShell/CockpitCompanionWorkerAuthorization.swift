import CompanionAPI
import CoreDomain

extension CockpitCompanionExecution {
    /// Thread-safe parts of the existing authority for the native Git process boundary.
    var authorizeStorage: @Sendable () throws -> Void {
        let permit = permit
        let validateAccess = validateAccess
        let lifetime = lifetime
        return {
            switch lifetime {
            case .wire: try permit.validate()
            case .admitted: try permit.validateAfterAdmission()
            }
            try validateAccess()
        }
    }

    /// The original source stays captured by stillCurrent; the child has its own journal target.
    var workerExecution: CockpitCompanionExecution {
        .init(
            permit: permit,
            requiredLevel: requiredLevel,
            target: nil,
            validateAccess: validateAccess,
            lifetime: lifetime,
            stillCurrent: stillCurrent,
            validateNativeBinding: validateNativeBinding,
        )
    }
}

extension CockpitRootView {
    func companionStorageAuthorization(
        stop: CockpitGlobalStopPermit?, mayStop: Bool,
    ) -> @Sendable () throws -> Void {
        let access = CockpitCompanion.shared.accessValidator()
        let stopCheck = CockpitGlobalStopPolicy.shared.storageAuthorization(stop)
        return {
            try access()
            if !mayStop {
                try stopCheck()
            }
        }
    }

    func bindCompanionWorkerExecution(
        _ execution: CockpitCompanionExecution?, receipt: NativeInstructionReceipt,
    ) throws {
        guard let execution else {
            try requireCompanionInstructionExecution(receipt)
            return
        }
        try execution.require()
        guard receipt.authorizationScope == CockpitCompanionQueuedInstructions.workerScope,
              receipt.authorizationID == receipt.intentID, receipt.launchPlan?.handoffID == receipt.intentID else {
            throw CompanionEnvelopeFailure.invalidIdentity
        }
        try CockpitCompanionExecutionRegistry.bind(execution.workerExecution, to: receipt.intentID)
    }
}
