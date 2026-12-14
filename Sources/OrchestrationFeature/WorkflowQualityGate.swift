import CoreDomain

/// The acceptance gate. Pure value logic: it reads the existing workflow metadata and never
/// changes a source document, starts a session or accepts on behalf of the user.
enum WorkflowQualityGate {
    static func profile(for task: OrchestrationTask) -> WorkflowQualityProfile {
        let metadata = task.workflow
        return .init(
            risk: metadata?.risk,
            kind: metadata?.kind ?? .code,
            securityRelevant: metadata?.isSecurityRelevant ?? false,
            visibleChange: metadata?.isVisibleChange ?? false,
        )
    }

    static func blockers(
        task: OrchestrationTask, criteria: [WorkflowCriterionProjection], contractRevision: String,
    ) -> [WorkflowAcceptanceBlocker] {
        let profile = profile(for: task)
        let metadata = task.workflow
        let criteriaRequired = profile.requiresCriteria(hasCriteria: !criteria.isEmpty)
        var blockers: [WorkflowAcceptanceBlocker] = []
        if criteriaRequired {
            if criteria.isEmpty {
                blockers.append(.criteriaMissing)
            } else {
                let open = criteria.count { $0.status != .passed }
                if open > 0 {
                    blockers.append(.criteriaOpen(open))
                }
            }
        }
        blockers += stageBlockers(
            profile: profile, metadata: metadata, contractRevision: contractRevision,
        )
        if !criteriaRequired {
            guard let acceptance = metadata?.acceptance else {
                blockers.append(.manualAcceptanceMissing)
                return blockers
            }
            if acceptance.contractRevision != contractRevision {
                blockers.append(.manualAcceptanceStale)
            }
        }
        return blockers
    }

    static func stageBlockers(
        profile: WorkflowQualityProfile, metadata: WorkflowTaskMetadata?, contractRevision: String,
    ) -> [WorkflowAcceptanceBlocker] {
        var blockers: [WorkflowAcceptanceBlocker] = []
        for stage in profile.requiredStages {
            let matching = (metadata?.evidence ?? []).filter { $0.stage == stage }
            guard !matching.isEmpty else {
                blockers.append(.stageMissing(stage))
                continue
            }
            let current = matching.filter { isCurrent($0, contractRevision: contractRevision) }
            guard !current.isEmpty else {
                blockers.append(.stageStale(stage))
                continue
            }
            if stage == .codeReview, profile.requiresIndependentReview,
               !current.contains(where: { $0.attestation?.independent == true }) {
                blockers.append(.reviewNotIndependent)
            }
        }
        return blockers
    }

    /// The same current-revision rule the evidence view shows: a document revision or the
    /// computed contract digest both bind the current contract.
    static func isCurrent(_ evidence: WorkflowStageEvidence, contractRevision: String) -> Bool {
        evidence.revision == contractRevision
    }

    static func phase(
        task: OrchestrationTask,
        packages: [OrchestrationWorkPackage], blockers: [WorkflowAcceptanceBlocker],
    ) -> WorkflowTaskPhase {
        if task.isArchived {
            return .archived
        }
        if task.workflow?.decision?.isEmpty == false || task.snapshot.asksUser() {
            return .decision
        }
        if blockers.isEmpty {
            return .accepted
        }
        if let report = task.workflow?.reportedStatus {
            return reportedPhase(report)
        }
        if task.snapshot.isFresh, task.snapshot.blocker != nil {
            return .waiting
        }
        if task.snapshot.isFresh, task.snapshot.status == .working {
            return .working
        }
        if task.snapshot.status == .completed || packages.contains(where: {
            [.resultSubmitted, .integrated, .verified].contains($0.status)
        }) {
            return .acceptance
        }
        return .open
    }

    private static func reportedPhase(_ status: WorkflowReportedStatus) -> WorkflowTaskPhase {
        switch status {
        case .open: .open
        case .working: .working
        case .waiting: .waiting
        case .acceptance: .acceptance
        }
    }
}
