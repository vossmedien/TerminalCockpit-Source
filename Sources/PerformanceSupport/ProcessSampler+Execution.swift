import Darwin
import Foundation

extension ProcessSampler {
    struct ProcessOutput {
        let output: Data
        let samplerPID: Int32
    }

    static func processOutput() throws -> ProcessOutput {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard Darwin.pipe(&descriptors) == 0 else { throw ProcessSampleError.psFailed }
        let readDescriptor = descriptors[0]
        let writeDescriptor = descriptors[1]
        let processIdentifier = try spawnPS(
            readDescriptor: readDescriptor,
            writeDescriptor: writeDescriptor,
        )

        let data: Data
        do {
            data = try readAll(from: readDescriptor)
        } catch {
            Darwin.close(readDescriptor)
            _ = try? waitForSuccessfulExit(processIdentifier)
            throw error
        }
        Darwin.close(readDescriptor)
        try waitForSuccessfulExit(processIdentifier)
        return ProcessOutput(output: data, samplerPID: processIdentifier)
    }

    static func spawnPS(readDescriptor: Int32, writeDescriptor: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            Darwin.close(readDescriptor)
            Darwin.close(writeDescriptor)
            throw ProcessSampleError.psFailed
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_adddup2(&actions, writeDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, readDescriptor) == 0,
              posix_spawn_file_actions_addclose(&actions, writeDescriptor) == 0
        else {
            Darwin.close(readDescriptor)
            Darwin.close(writeDescriptor)
            throw ProcessSampleError.psFailed
        }

        let values = ["/bin/ps", "-axo", "pid=,ppid=,%cpu=,rss="]
        var arguments: [UnsafeMutablePointer<CChar>?] = values.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { release(arguments + environment) }
        var processIdentifier = pid_t()
        let spawnStatus = arguments.withUnsafeMutableBufferPointer { argumentBuffer in
            environment.withUnsafeMutableBufferPointer { environmentBuffer in
                posix_spawn(
                    &processIdentifier,
                    values[0],
                    &actions,
                    nil,
                    argumentBuffer.baseAddress,
                    environmentBuffer.baseAddress,
                )
            }
        }
        Darwin.close(writeDescriptor)
        guard spawnStatus == 0 else {
            Darwin.close(readDescriptor)
            throw ProcessSampleError.psFailed
        }
        return processIdentifier
    }

    static func release(_ pointers: [UnsafeMutablePointer<CChar>?]) {
        for case let pointer? in pointers {
            Darwin.free(UnsafeMutableRawPointer(pointer))
        }
    }

    static func readAll(from readDescriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(readDescriptor, $0.baseAddress, $0.count)
            }
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                return data
            } else if errno != EINTR {
                throw ProcessSampleError.incompleteEvidence
            }
        }
    }

    static func waitForSuccessfulExit(_ processIdentifier: pid_t) throws {
        var waitStatus = Int32()
        guard waitpid(processIdentifier, &waitStatus, 0) == processIdentifier, waitStatus == 0 else {
            throw ProcessSampleError.psFailed
        }
    }
}
