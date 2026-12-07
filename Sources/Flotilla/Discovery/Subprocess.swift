import Darwin
import Foundation

enum Subprocess {
    /// One deadline covers both stdout and process exit, including children that keep stdout open.
    static func run(_ binary: String, _ arguments: [String], timeout: TimeInterval = 3) -> String? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + max(0, timeout)
        do {
            try process.run()
        } catch {
            return nil
        }
        try? pipe.fileHandleForWriting.close()
        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + .milliseconds(50))
                }
            }
        }

        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard !Task.isCancelled, now < deadline.uptimeNanoseconds else { return nil }
            let remainingMs = min((deadline.uptimeNanoseconds - now) / 1_000_000 + 1, 50)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = poll(&descriptor, 1, Int32(remainingMs))
            if ready < 0, errno == EINTR { continue }
            if ready == 0 { continue }
            guard ready > 0 else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                return nil
            }
            output.append(contentsOf: buffer.prefix(count))
        }
        while exited.wait(timeout: min(.now() + .milliseconds(50), deadline)) == .timedOut {
            guard !Task.isCancelled, DispatchTime.now() < deadline else { return nil }
        }
        guard !Task.isCancelled, process.terminationStatus == 0 else { return nil }
        return String(data: output, encoding: .utf8)
    }
}
