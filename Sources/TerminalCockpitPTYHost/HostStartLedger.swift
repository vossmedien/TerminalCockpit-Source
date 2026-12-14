import Foundation
import TerminalHostProtocol

/// Accessed only by HostServer's existing event loop, including all socket clients.
final class HostStartLedger {
    struct Entry {
        var ticket: HostStartTicket
        var changedAt: Date
    }

    let generation = UUID()
    let limits: HostStartLimits
    private var entries: [UUID: Entry] = [:]
    private var queue: [UUID] = []
    private let memoryChecksEnabled: () -> Bool

    var hasOutstandingStarts: Bool {
        entries.values.contains { ![.finished, .cancelled].contains($0.ticket.state) }
    }

    init(limits: HostStartLimits = HostStartLimits(), memoryChecksEnabled: @escaping () -> Bool = { true }) {
        self.limits = limits
        self.memoryChecksEnabled = memoryChecksEnabled
    }

    func reserve(
        _ request: HostStartRequest,
        resources: HostResourceSnapshot,
        now: Date = Date(),
    ) throws -> HostStartTicket {
        if let entry = entries[request.requestID] {
            guard entry.ticket.request == request else { throw AdmissionError.identityChanged }
            return entry.ticket
        }
        // Tombstones outlive initial request validity, so a delayed duplicate cannot respawn.
        guard !request.binding.isEmpty, request.binding.utf8.count <= 1024,
              (-5 ... 300).contains(now.timeIntervalSince(request.createdAt))
        else { throw AdmissionError.invalidRequest }
        guard entries.count < 4096, queue.count < limits.pendingStarts else { throw AdmissionError.queueFull }
        let ticket = HostStartTicket(request: request, hostGeneration: generation, state: .waiting)
        entries[request.requestID] = Entry(ticket: ticket, changedAt: now)
        queue.append(request.requestID)
        advance(resources: resources, now: now)
        guard let current = entries[request.requestID] else { throw AdmissionError.invalidRequest }
        return current.ticket
    }

    func status(_ ticket: HostStartTicket) throws -> HostStartTicket {
        try entry(for: ticket).ticket
    }

    func begin(
        _ ticket: HostStartTicket,
        resources: HostResourceSnapshot,
        now: Date = Date(),
    ) throws -> HostStartTicket {
        var entry = try entry(for: ticket)
        guard entry.ticket.state == .reserved else {
            if entry.ticket.state == .starting {
                entry.ticket.state = .unknown
                entry.ticket.reason = "begin already consumed; reconcile the original spawn"
                entries[ticket.request.requestID] = entry
            }
            return try status(ticket)
        }
        if now.timeIntervalSince(entry.changedAt) > limits.reservationSeconds {
            entry.ticket.state = .cancelled
            entry.ticket.reason = "reservation expired before begin"
        } else if let reason = blockingReason(
            for: entry.ticket.request.intent,
            resources: resources,
            active: activeStarts(excluding: ticket.token),
            now: now,
        ) {
            entry.ticket.state = .waiting
            entry.ticket.reason = reason
            queue.append(ticket.request.requestID)
        } else {
            entry.ticket.state = .starting
            entry.ticket.reason = nil
        }
        entry.changedAt = now
        entries[ticket.request.requestID] = entry
        return entry.ticket
    }

    func finish(_ ticket: HostStartTicket, cancel: Bool, now: Date = Date()) throws -> HostStartTicket {
        var entry = try entry(for: ticket)
        if [.finished, .cancelled].contains(entry.ticket.state) {
            return entry.ticket
        }
        if cancel, [.starting, .unknown].contains(entry.ticket.state) {
            entry.ticket.state = .unknown
            entry.ticket.reason = "spawn outcome needs reconciliation before releasing capacity"
        } else {
            entry.ticket.state = cancel ? .cancelled : .finished
            entry.ticket.reason = nil
        }
        entry.changedAt = now
        entries[ticket.request.requestID] = entry
        queue.removeAll { $0 == ticket.request.requestID }
        return entry.ticket
    }

    func advance(resources: HostResourceSnapshot, now: Date = Date()) {
        for (id, var entry) in entries {
            let age = now.timeIntervalSince(entry.changedAt)
            if entry.ticket.state == .reserved, age > limits.reservationSeconds {
                entry.ticket.state = .cancelled
                entry.ticket.reason = "reservation expired before begin"
                entry.changedAt = now
                entries[id] = entry
            } else if [.finished, .cancelled].contains(entry.ticket.state), age > 600 {
                entries[id] = nil
            }
        }
        var active = activeStarts()
        for id in queue {
            guard var entry = entries[id], entry.ticket.state == .waiting else { continue }
            entry.ticket.reason = blockingReason(
                for: entry.ticket.request.intent,
                resources: resources,
                active: active,
                now: now,
            )
            if entry.ticket.reason == nil {
                entry.ticket.state = .reserved
                entry.changedAt = now
                active += 1
            }
            entries[id] = entry
        }
        queue.removeAll { entries[$0]?.ticket.state != .waiting }
    }

    private func entry(for ticket: HostStartTicket) throws -> Entry {
        guard ticket.hostGeneration == generation,
              let entry = entries[ticket.request.requestID],
              entry.ticket.token == ticket.token, entry.ticket.request == ticket.request
        else { throw AdmissionError.identityChanged }
        return entry
    }

    private func blockingReason(
        for intent: HostStartIntent, resources: HostResourceSnapshot,
        active: Int, now: Date,
    ) -> String? {
        // Disabling RAM admission preserves the queue, original identities and concurrent-start limit.
        guard memoryChecksEnabled() else {
            return active < limits.concurrentStarts ? nil : "concurrent startup limit"
        }
        guard resources.isFresh(at: now),
              resources.pressure != .unknown else { return "host pressure unknown or stale" }
        if resources.pressure == .critical {
            return "critical memory pressure"
        }
        if resources.pressure == .warning,
           intent == .automatic {
            return "automatic starts paused during memory warning"
        }
        let maximum = resources.pressure == .warning ? 1 : limits.concurrentStarts
        guard active < maximum else { return "concurrent startup limit" }
        guard let available = resources.availableMemoryBytes else { return "available memory unknown" }
        let budget = limits.memoryPerStartBytes.multipliedReportingOverflow(by: UInt64(active + 1))
        let required = budget.partialValue.addingReportingOverflow(limits.memoryReserveBytes)
        guard !budget.overflow, !required.overflow,
              available >= required.partialValue else { return "insufficient memory headroom" }
        return nil
    }

    private func activeStarts(excluding token: UUID? = nil) -> Int {
        entries.values.filter {
            $0.ticket.token != token && [.reserved, .starting, .unknown].contains($0.ticket.state)
        }.count
    }
}

enum AdmissionError: String, Error {
    case identityChanged = "start reservation identity changed or host restarted"
    case invalidRequest = "invalid or expired start request"
    case queueFull = "bounded start queue full"
}
