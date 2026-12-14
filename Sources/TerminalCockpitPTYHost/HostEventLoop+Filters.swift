import Darwin
import Foundation
import OSLog

extension HostEventLoop {
    func registerListener() throws {
        var change = KernelEvent(
            ident: UInt(listener),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_RECEIPT),
            fflags: 0,
            data: 0,
            udata: nil,
        )
        var receipt = KernelEvent()
        let count = kevent(kqueueDescriptor, &change, 1, &receipt, 1, nil)
        guard count == 1 else {
            throw HostSessionError.system("kevent", errno)
        }
        if receipt.data != 0 {
            throw HostSessionError.system("kevent", Int32(receipt.data))
        }
    }

    func syncDescriptors(
        _ entries: [DescriptorEntry],
        state: inout [Int32: Registration],
    ) {
        var active = Set<Int32>(minimumCapacity: entries.count)
        for entry in entries {
            active.insert(entry.descriptor)
            let previous: FilterInterest = if let existing = state[entry.descriptor], existing.token == entry.token {
                existing.interest
            } else {
                []
            }
            if previous != entry.interest {
                appendFilterDiff(descriptor: entry.descriptor, from: previous, to: entry.interest)
            }
            state[entry.descriptor] = Registration(token: entry.token, interest: entry.interest)
        }
        // Closed descriptors lose kernel knotes on close(fd); drop stale tracking without EV_DELETE.
        for descriptor in state.keys where !active.contains(descriptor) {
            state.removeValue(forKey: descriptor)
        }
    }

    func appendFilterDiff(descriptor: Int32, from previous: FilterInterest, to next: FilterInterest) {
        appendSingleFilterDiff(
            descriptor: descriptor,
            filter: Int16(EVFILT_READ),
            wasEnabled: previous.contains(.read),
            isEnabled: next.contains(.read),
        )
        appendSingleFilterDiff(
            descriptor: descriptor,
            filter: Int16(EVFILT_WRITE),
            wasEnabled: previous.contains(.write),
            isEnabled: next.contains(.write),
        )
    }

    func appendSingleFilterDiff(
        descriptor: Int32,
        filter: Int16,
        wasEnabled: Bool,
        isEnabled: Bool,
    ) {
        guard wasEnabled != isEnabled else { return }
        let flags = isEnabled
            ? UInt16(EV_ADD | EV_ENABLE | EV_RECEIPT)
            : UInt16(EV_DELETE | EV_RECEIPT)
        pendingChanges.append(KernelEvent(
            ident: UInt(descriptor),
            filter: filter,
            flags: flags,
            fflags: 0,
            data: 0,
            udata: nil,
        ))
    }

    func applyPendingChanges() {
        guard !pendingChanges.isEmpty else { return }
        let changeCount = pendingChanges.count
        if receiptBuffer.count < changeCount {
            receiptBuffer = Array(repeating: KernelEvent(), count: changeCount)
        }
        while true {
            let result = kevent(
                kqueueDescriptor,
                pendingChanges,
                Int32(changeCount),
                &receiptBuffer,
                Int32(changeCount),
                nil,
            )
            if result < 0, errno == EINTR {
                continue
            }
            if result < 0 {
                HostServer.logger.error("kevent changelist failed errno \(errno)")
            }
            break
        }
        pendingChanges.removeAll(keepingCapacity: true)
    }

    func waitForEvents(timeout: timespec?) -> Int {
        let capacity = Int32(eventBuffer.count)
        while true {
            let count: Int32 = if var mutableTimeout = timeout {
                withUnsafePointer(to: &mutableTimeout) { pointer in
                    kevent(kqueueDescriptor, nil, 0, &eventBuffer, capacity, pointer)
                }
            } else {
                kevent(kqueueDescriptor, nil, 0, &eventBuffer, capacity, nil)
            }
            if count < 0, errno == EINTR {
                continue
            }
            if count < 0 {
                HostServer.logger.error("kevent wait failed errno \(errno)")
                return 0
            }
            return Int(count)
        }
    }

    func collect(_ event: KernelEvent) {
        if event.filter == Int16(EVFILT_PROC) {
            let pid = pid_t(event.ident)
            watchedProcesses.remove(pid)
            if (event.fflags & UInt32(NOTE_EXIT)) != 0 {
                batch.exitedPIDs.append(pid)
            }
            return
        }
        let descriptor = Int32(event.ident)
        if descriptor == listener, event.filter == Int16(EVFILT_READ) {
            batch.listenerReadable = true
            return
        }
        if registeredConnections[descriptor] != nil {
            merge(event, into: &batch.connectionEvents[descriptor, default: DescriptorEvent()])
        } else if registeredTerminals[descriptor] != nil {
            merge(event, into: &batch.terminalEvents[descriptor, default: DescriptorEvent()])
        }
    }

    func merge(_ event: KernelEvent, into target: inout DescriptorEvent) {
        if (event.flags & UInt16(EV_ERROR)) != 0 {
            target.error = true
        }
        if (event.flags & UInt16(EV_EOF)) != 0 {
            target.eof = true
        }
        if event.filter == Int16(EVFILT_READ) {
            target.readable = true
        } else if event.filter == Int16(EVFILT_WRITE) {
            target.writable = true
        }
    }
}
