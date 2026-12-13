import Foundation
import Darwin
import WisprCore

struct NativeAudioLimits {
    var maximumSamples = 600 * 16_000
    var chunkSamples = 29 * 16_000
    var readTimeout: TimeInterval = 15
    var decodeBudget: TimeInterval = 60
}

/// Foundation Process creates a new group on macOS. Explicit spawning keeps ffmpeg
/// in the helper's group so the app's group cancellation also stops the decoder.
private final class NativeDecoderProcess {
    let output: FileHandle
    let identifier: pid_t
    private var status: Int32?

    init(executable: URL, arguments: [String]) throws {
        let pipe = Pipe()
        output = pipe.fileHandleForReading
        let null = Darwin.open("/dev/null", O_RDWR)
        guard null >= 0 else { throw NativeWorkerFailure("The local audio decoder could not start.") }
        defer { Darwin.close(null) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw NativeWorkerFailure("The local audio decoder could not start.")
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw NativeWorkerFailure("The local audio decoder could not start.")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, getpgrp()) == 0,
              posix_spawn_file_actions_adddup2(&actions, null, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, null, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, output.fileDescriptor) == 0 else {
            throw NativeWorkerFailure("The local audio decoder could not start.")
        }
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.map { strdup($0.key + "=" + $0.value) } + [nil]
        defer {
            for value in argv { free(value) }
            for value in environment { free(value) }
        }
        var child: pid_t = 0
        let result = argv.withUnsafeBufferPointer { arguments in
            environment.withUnsafeBufferPointer { environment in
                executable.path.withCString { path in
                    posix_spawn(&child, path, &actions, &attributes,
                                UnsafeMutablePointer(mutating: arguments.baseAddress!),
                                UnsafeMutablePointer(mutating: environment.baseAddress!))
                }
            }
        }
        try? pipe.fileHandleForWriting.close()
        guard result == 0 else {
            try? output.close()
            throw NativeWorkerFailure("The local audio decoder could not start.")
        }
        identifier = child
    }

    var isRunning: Bool {
        if status != nil { return false }
        var value: Int32 = 0
        let result = waitpid(identifier, &value, WNOHANG)
        if result == identifier { status = value; return false }
        if result < 0, errno == ECHILD { status = -1; return false }
        return true
    }

    var succeeded: Bool { !isRunning && status == 0 }

    func stopAndReap() {
        guard isRunning else { return }
        _ = Darwin.kill(identifier, SIGTERM)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.3
        while isRunning, ProcessInfo.processInfo.systemUptime < deadline { usleep(5_000) }
        if isRunning { _ = Darwin.kill(identifier, SIGKILL) }
        if status == nil {
            var value: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(identifier, &value, 0) } while result < 0 && errno == EINTR
            status = result == identifier ? value : -1
        }
    }
}

/// Keeps ffmpeg in the worker's owned process group and never materializes the complete recording.
final class NativeAudioDecoder {
    private let process: NativeDecoderProcess
    private let output: FileHandle
    private let limits: NativeAudioLimits
    private var remainingBudget: TimeInterval
    private var buffer = Data()
    private var decodedBytes = 0
    private var reachedEOF = false
    private var closed = false

    static func validateAudio(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), path.utf8.count <= 4_096 else {
            throw NativeWorkerFailure("Choose an existing local audio file.")
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true,
              AudioImportPolicy.accepts(fileExtension: url.pathExtension, bytes: Int64(values.fileSize ?? -1)) else {
            throw NativeWorkerFailure("Choose a supported audio file of at most 100 MiB.")
        }
        return url
    }

    init(audio: URL, executable: URL, prefixArguments: [String] = [], limits: NativeAudioLimits = .init()) throws {
        guard limits.maximumSamples > 0, limits.maximumSamples <= 600 * 16_000,
              limits.chunkSamples > 0, limits.chunkSamples <= 29 * 16_000,
              limits.readTimeout > 0, limits.decodeBudget > 0 else {
            throw NativeWorkerFailure("The native audio decoder limits are invalid.")
        }
        _ = try Self.validateAudio(audio.path)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw NativeWorkerFailure("The local audio decoder is unavailable. Reinstall the runtime in Models.")
        }
        self.limits = limits
        remainingBudget = limits.decodeBudget
        let arguments = prefixArguments + [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-max_alloc", "67108864",
            "-protocol_whitelist", "file,pipe", "-threads", "2", "-i", audio.path,
            "-vn", "-sn", "-dn", "-t", String(Double(limits.maximumSamples) / 16_000 + 1),
            "-ac", "1", "-ar", "16000", "-f", "f32le", "pipe:1"
        ]
        process = try NativeDecoderProcess(executable: executable, arguments: arguments)
        output = process.output
    }

    func next() throws -> [Float]? {
        let started = ProcessInfo.processInfo.systemUptime
        defer { remainingBudget -= ProcessInfo.processInfo.systemUptime - started }
        do {
            try Task.checkCancellation()
            let windowBytes = limits.chunkSamples * 4
            while buffer.count < windowBytes, !reachedEOF {
                let spent = ProcessInfo.processInfo.systemUptime - started
                let budget = remainingBudget - spent
                guard budget > 0 else { throw NativeWorkerFailure("The local audio decoder timed out.") }
                var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
                let timeout = min(limits.readTimeout, budget)
                let status = poll(&descriptor, 1, Int32(min(Double(Int32.max), max(1, timeout * 1_000))))
                if status < 0, errno == EINTR { continue }
                guard status > 0, descriptor.revents & Int16(POLLNVAL | POLLERR) == 0 else {
                    throw NativeWorkerFailure(status == 0 ? "The local audio decoder timed out." : "The local audio decoder failed.")
                }
                var bytes = [UInt8](repeating: 0, count: min(65_536, windowBytes - buffer.count))
                let count = Darwin.read(output.fileDescriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw NativeWorkerFailure("The local audio decoder failed.") }
                if count == 0 {
                    reachedEOF = true
                    try awaitExit(budget: min(2, max(0.01, budget)))
                    guard decodedBytes > 0, buffer.count % 4 == 0 else {
                        throw NativeWorkerFailure("The audio file contains no complete PCM samples.")
                    }
                } else {
                    decodedBytes += count
                    guard decodedBytes <= limits.maximumSamples * 4 else {
                        throw NativeWorkerFailure("Decoded audio exceeds the ten-minute limit.")
                    }
                    buffer.append(contentsOf: bytes.prefix(count))
                }
            }
            if buffer.isEmpty { return nil }
            let count = min(buffer.count, windowBytes)
            let data = buffer.prefix(count)
            let samples: [Float] = try data.withUnsafeBytes { bytes in
                try stride(from: 0, to: count, by: 4).map { offset in
                    let value = Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                    guard value.isFinite else { throw NativeWorkerFailure("The audio decoder returned non-finite samples.") }
                    return value
                }
            }
            buffer.removeFirst(count)
            return samples
        } catch {
            close()
            throw error
        }
    }

    private func awaitExit(budget: TimeInterval) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + budget
        while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline { usleep(5_000) }
        guard !process.isRunning else { throw NativeWorkerFailure("The local audio decoder did not finish.") }
        guard process.succeeded else { throw NativeWorkerFailure("The local audio file could not be decoded.") }
    }

    func close() {
        guard !closed else { return }
        closed = true
        try? output.close()
        process.stopAndReap()
    }

    deinit { close() }
}
