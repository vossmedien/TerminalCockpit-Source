import Darwin
import Foundation
import OSLog

/// Kernel event loop over the listener socket, client connections, PTY masters and child PIDs.
final class HostEventLoop {
    typealias KernelEvent = Darwin.kevent
    struct FilterInterest: OptionSet {
        let rawValue: UInt8
        static let read = FilterInterest(rawValue: 1 << 0)
        static let write = FilterInterest(rawValue: 1 << 1)
    }

    struct DescriptorEntry {
        let descriptor: Int32
        let token: ObjectIdentifier
        let interest: FilterInterest
    }

    struct DescriptorEvent {
        var readable = false
        var writable = false
        var eof = false
        var error = false
    }

    struct EventBatch {
        var listenerReadable = false
        var connectionEvents: [Int32: DescriptorEvent] = [:]
        var terminalEvents: [Int32: DescriptorEvent] = [:]
        var exitedPIDs: [pid_t] = []

        mutating func reset() {
            listenerReadable = false
            connectionEvents.removeAll(keepingCapacity: true)
            terminalEvents.removeAll(keepingCapacity: true)
            exitedPIDs.removeAll(keepingCapacity: true)
        }
    }

    struct Registration {
        let token: ObjectIdentifier
        var interest: FilterInterest
    }

    let kqueueDescriptor: Int32
    let listener: Int32
    var registeredConnections: [Int32: Registration] = [:]
    var registeredTerminals: [Int32: Registration] = [:]
    var watchedProcesses: Set<pid_t> = []
    var pendingChanges: [KernelEvent] = []
    var receiptBuffer: [KernelEvent] = Array(repeating: .init(), count: 64)
    var eventBuffer: [KernelEvent] = Array(repeating: .init(), count: 256)
    var batch = EventBatch()

    init(listener: Int32) throws {
        let descriptor = kqueue()
        guard descriptor >= 0 else {
            throw HostSessionError.system("kqueue", errno)
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        kqueueDescriptor = descriptor
        self.listener = listener
        do {
            try registerListener()
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    deinit {
        Darwin.close(kqueueDescriptor)
    }

    /// Arms `EVFILT_PROC` `NOTE_EXIT` immediately; returns `false` on `ESRCH` (already exited).
    func watchProcessExit(pid: pid_t) -> Bool {
        var change = KernelEvent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ONESHOT | EV_RECEIPT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil,
        )
        var receipt = KernelEvent()
        while true {
            let count = kevent(kqueueDescriptor, &change, 1, &receipt, 1, nil)
            if count < 0, errno == EINTR {
                continue
            }
            guard count == 1 else {
                HostServer.logger.error("kevent EVFILT_PROC failed pid \(pid, privacy: .public) errno \(errno)")
                return false
            }
            if receipt.data == 0 {
                watchedProcesses.insert(pid)
                return true
            }
            if receipt.data != Int(ESRCH) {
                HostServer.logger.error("EVFILT_PROC receipt error \(receipt.data, privacy: .public)")
            }
            return false
        }
    }

    func forgetProcess(_ pid: pid_t) {
        guard watchedProcesses.remove(pid) != nil else { return }
        pendingChanges.append(KernelEvent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_DELETE | EV_RECEIPT),
            fflags: 0,
            data: 0,
            udata: nil,
        ))
    }

    func forgetConnection(_ descriptor: Int32) {
        registeredConnections.removeValue(forKey: descriptor)
    }

    func forgetTerminal(_ descriptor: Int32) {
        registeredTerminals.removeValue(forKey: descriptor)
    }

    func syncConnections(_ entries: [DescriptorEntry]) {
        syncDescriptors(entries, state: &registeredConnections)
    }

    func syncTerminals(_ entries: [DescriptorEntry]) {
        syncDescriptors(entries, state: &registeredTerminals)
    }

    func wait(timeout: timespec?) -> EventBatch {
        applyPendingChanges()
        batch.reset()
        let count = waitForEvents(timeout: timeout)
        guard count > 0 else { return batch }
        for index in 0 ..< count {
            collect(eventBuffer[index])
        }
        if count == eventBuffer.count, eventBuffer.count < 4096 {
            eventBuffer.append(contentsOf: repeatElement(KernelEvent(), count: eventBuffer.count))
        }
        return batch
    }
}
