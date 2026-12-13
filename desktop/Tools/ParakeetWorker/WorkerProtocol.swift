import Foundation
import Darwin
import WisprCore
import CoreFoundation

struct NativeWorkerFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Retains the original stdout exclusively for protocol messages; SDK diagnostics use stderr.
final class NativeProtocolWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()

    init(redirectStandardOutput: Bool = true) throws {
        let descriptor = dup(STDOUT_FILENO)
        guard descriptor >= 0 else { throw NativeWorkerFailure("The native worker could not open its protocol output.") }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        if redirectStandardOutput, dup2(STDERR_FILENO, STDOUT_FILENO) < 0 {
            throw NativeWorkerFailure("The native worker could not isolate its protocol output.")
        }
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    func send(_ value: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard data.count <= 1_048_576 else { throw NativeWorkerFailure("The native worker response exceeded its message limit.") }
        data.append(10)
        lock.lock(); defer { lock.unlock() }
        try handle.write(contentsOf: data)
    }
}

/// Bounded JSON-line input, including a final line without a newline at EOF.
struct NativeRequestBuffer {
    private var buffer = Data()
    let maximumBytes: Int

    init(maximumBytes: Int = 65_536) { self.maximumBytes = maximumBytes }

    mutating func append(_ chunk: Data) throws {
        buffer.append(chunk)
        try validatePendingLines()
    }

    mutating func nextLine(atEOF: Bool = false) -> Data? {
        if let end = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: 0..<end)
            buffer.removeSubrange(0...end)
            return line
        }
        if atEOF, !buffer.isEmpty {
            let line = buffer
            buffer.removeAll()
            return line
        }
        return nil
    }

    private func validatePendingLines() throws {
        var length = 0
        for byte in buffer {
            if byte == 10 { length = 0 }
            else {
                length += 1
                guard length <= maximumBytes else { throw NativeWorkerFailure("The native worker request exceeded its message limit.") }
            }
        }
    }
}

enum NativeWorkerRequest {
    static let modelID = SpeechEngine.coreMLParakeetModel

    static func decode(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let operation = value["op"] as? String, !operation.isEmpty else {
            throw NativeWorkerFailure("The native worker received an invalid request.")
        }
        if operation != "quit" {
            guard let id = value["id"] as? String, !id.isEmpty, id.utf8.count <= 128 else {
                throw NativeWorkerFailure("The native worker received an invalid request identifier.")
            }
        }
        return value
    }

    static func language(_ value: Any?) throws -> String {
        let language: String
        if value == nil { language = "auto" }
        else if let selected = value as? String { language = selected }
        else { throw NativeWorkerFailure("Choose a supported language code or auto.") }
        guard language.range(of: #"^[A-Za-z-]{2,16}$"#, options: .regularExpression) != nil else {
            throw NativeWorkerFailure("Choose a supported language code or auto.")
        }
        return language
    }

    static func allowDownload(_ value: Any?) throws -> Bool {
        guard let value else { return true }
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let flag = value as? Bool else {
            throw NativeWorkerFailure("The allow_download option must be a Boolean.")
        }
        return flag
    }

    static func merge(_ previous: String, _ current: String) -> String {
        let previous = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if previous.isEmpty { return current }
        if current.isEmpty { return previous }
        let left = previous.split(whereSeparator: \.isWhitespace).map(String.init)
        let right = current.split(whereSeparator: \.isWhitespace).map(String.init)
        func normalized(_ token: String) -> String {
            token.replacingOccurrences(of: #"[^\p{L}\p{N}_]+"#, with: "", options: .regularExpression).lowercased()
        }
        let maximum = min(24, left.count, right.count)
        if maximum >= 2 {
            for length in stride(from: maximum, through: 2, by: -1) {
                let suffix = left.suffix(length).map(normalized)
                let prefix = right.prefix(length).map(normalized)
                if suffix.allSatisfy({ !$0.isEmpty }), suffix == prefix {
                    let remainder = right.dropFirst(length).joined(separator: " ")
                    return previous + (remainder.isEmpty ? "" : " " + remainder)
                }
            }
        }
        return previous + " " + current
    }
}
