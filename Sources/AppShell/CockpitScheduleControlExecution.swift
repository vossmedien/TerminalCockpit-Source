import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SchedulingFeature

extension CockpitRootView {
    func scheduledAgentReadiness(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledReadiness {
        do { try await requireScheduledSessionContext(action, executable: true) }
        catch ScheduleControlError
            .unavailable { return .wait("Der ursprüngliche Goalzustand ist nicht ausführbar bestätigt.") }
        catch { return .reject(Self.scheduledContextRejection(error, otherwise: "nicht mehr aktuell")) }
        return await scheduledReadiness(action, run)
    }

    func scheduledAgentNativeAuthorization(
        _ action: ScheduledAction,
        _ run: ScheduledRun,
        _ receipt: NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness {
        do { try await requireScheduledSessionContext(action, executable: true) }
        catch ScheduleControlError
            .unavailable { return .wait("Der ursprüngliche Goalzustand ist nicht ausführbar bestätigt.") }
        catch { return .reject(Self.scheduledContextRejection(error, otherwise: "nicht mehr aktuell")) }
        let readiness = await scheduledNativeAuthorization(action, run, receipt)
        do { try await requireScheduledSessionContext(action, executable: true) }
        catch ScheduleControlError
            .unavailable { return .wait("Der ursprüngliche Goalzustand ist nicht ausführbar bestätigt.") }
        catch { return .reject(Self.scheduledContextRejection(error, otherwise: "inzwischen geändert")) }
        return readiness
    }

    static func scheduledContextRejection(_ error: any Error, otherwise: String) -> String {
        guard error is ScheduledGoalBindingChanged else {
            return "Die ursprüngliche Session-/Goal-/CWD-Bindung ist \(otherwise)."
        }
        return """
        Das gebundene Goal der Zielsession wurde nach der Planung beendet oder geändert; der Lauf weckt \
        die Session nicht. Plan mit dem aktuellen Goalzustand neu binden (cockpit_schedule_update).
        """
    }
}
