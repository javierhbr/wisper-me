import Foundation
import XCTest
import FluidAudio
import Darwin
@testable import WisprParakeetWorker

final class NativeProtocolTests: XCTestCase {
    func testHelperRepliesBeforePersistentInputPipeCloses() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = root.appendingPathComponent(".build/debug/WisprParakeetWorker")
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }
        var replies = NativeRequestBuffer()
        func receive() throws -> [String: Any] {
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while true {
                if let line = replies.nextLine() {
                    return try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw NativeWorkerFailure("The helper did not reply while its input pipe remained open.") }
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
                let available = poll(&descriptor, 1, Int32(max(1, remaining * 1_000)))
                if available < 0, errno == EINTR { continue }
                guard available > 0 else { throw NativeWorkerFailure("The helper reply timed out while its input pipe remained open.") }
                var bytes = [UInt8](repeating: 0, count: 8_192)
                let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeWorkerFailure("The helper stopped before replying.") }
                try replies.append(Data(bytes.prefix(count)))
            }
        }
        XCTAssertEqual(try receive()["event"] as? String, "ready")
        try input.fileHandleForWriting.write(contentsOf: Data(#"{"id":"open-pipe","op":"ping"}"#.utf8) + Data([10]))
        let reply = try receive()
        XCTAssertEqual(reply["id"] as? String, "open-pipe")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        // Only after the reply has arrived do we send quit and close the input.
        try input.fileHandleForWriting.write(contentsOf: Data(#"{"op":"quit"}"#.utf8) + Data([10]))
        try input.fileHandleForWriting.close()
    }

    func testHelperEstablishesOwnedGroupAndEmitsOnlyCorrelatedJSON() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let executable = root.appendingPathComponent(".build/debug/WisprParakeetWorker")
        let process = Process(), input = Pipe(), output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        let requests = [
            #"{"id":"ping","op":"ping"}"#,
            #"{"id":"wrong-model","op":"prepare","engine":"Parakeet","model":"legacy-model"}"#,
            #"{"id":"not-ready","op":"transcribe","audio":"/unused.wav","language":"en"}"#,
            #"{"op":"quit"}"#
        ].joined(separator: "\n") + "\n"
        try input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
        try input.fileHandleForWriting.close()
        if finished.wait(timeout: .now() + 5) == .timedOut {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            XCTFail("The native worker did not finish its model-free protocol check")
            return
        }
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        let replies = try data.split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        XCTAssertEqual(replies.count, 4)
        let ready = try XCTUnwrap(replies.first)
        XCTAssertEqual(ready["event"] as? String, "ready")
        XCTAssertEqual(ready["pid"] as? Int, Int(process.processIdentifier))
        XCTAssertEqual(ready["process_group"] as? Int, Int(process.processIdentifier))
        let terminals = Dictionary(uniqueKeysWithValues: replies.dropFirst().map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(terminals["ping"]?["ok"] as? Bool, true)
        XCTAssertEqual(terminals["wrong-model"]?["ok"] as? Bool, false)
        XCTAssertEqual(terminals["not-ready"]?["ok"] as? Bool, false)
    }

    func testFragmentedRequestsAndFinalLineWithoutNewline() throws {
        var buffer = NativeRequestBuffer(maximumBytes: 16)
        try buffer.append(Data("{\"op\":".utf8))
        XCTAssertNil(buffer.nextLine())
        try buffer.append(Data("\"quit\"}\n{}".utf8))
        XCTAssertEqual(buffer.nextLine(), Data(#"{"op":"quit"}"#.utf8))
        XCTAssertNil(buffer.nextLine())
        XCTAssertEqual(buffer.nextLine(atEOF: true), Data("{}".utf8))
        XCTAssertNil(buffer.nextLine(atEOF: true))
    }

    func testEveryRequestLineIsBounded() throws {
        var buffer = NativeRequestBuffer(maximumBytes: 4)
        try buffer.append(Data("1234\na\n".utf8))
        XCTAssertEqual(buffer.nextLine(), Data("1234".utf8))
        XCTAssertThrowsError(try buffer.append(Data("12345".utf8)))
    }

    func testProtocolRequiresOperationAndBoundedCorrelationID() throws {
        XCTAssertNoThrow(try NativeWorkerRequest.decode(Data(#"{"op":"quit"}"#.utf8)))
        XCTAssertNoThrow(try NativeWorkerRequest.decode(Data(#"{"op":"ping","id":"fixture"}"#.utf8)))
        for input in ["[]", #"{"id":"fixture"}"#, #"{"op":"prepare"}"#, #"{"op":"ping","id":12}"#] {
            XCTAssertThrowsError(try NativeWorkerRequest.decode(Data(input.utf8)))
        }
        XCTAssertThrowsError(try NativeWorkerRequest.decode(try JSONSerialization.data(withJSONObject: ["op": "ping", "id": String(repeating: "x", count: 129)])))
        XCTAssertEqual(try NativeWorkerRequest.language("en-US"), "en-US")
        XCTAssertEqual(try NativeWorkerRequest.language(nil), "auto")
        XCTAssertThrowsError(try NativeWorkerRequest.language("en; command"))
        XCTAssertThrowsError(try NativeWorkerRequest.language(12))
    }

    func testMergeRemovesOnlyMultiwordOverlap() {
        XCTAssertEqual(NativeWorkerRequest.merge("Hello, TEAM.", "hello team, bring two apples."), "Hello, TEAM. bring two apples.")
        XCTAssertEqual(NativeWorkerRequest.merge("I said yes", "yes please"), "I said yes yes please")
        XCTAssertEqual(NativeWorkerRequest.merge("One two", "One two"), "One two")
        XCTAssertEqual(NativeWorkerRequest.merge("", " Hello. "), "Hello.")
        XCTAssertEqual(NativeWorkerRequest.merge("Hello.", " "), "Hello.")
    }

    func testNativePresetRequiresTheV3Int8Components() {
        XCTAssertEqual(NativeParakeetModels.componentNames,
                       ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc", "parakeet_vocab.json"])
        XCTAssertEqual(NativeWorkerRequest.modelID, "FluidInference/parakeet-tdt-0.6b-v3-coreml")
        XCTAssertEqual(NativeParakeetModels.cacheFolderName, "parakeet-tdt-0.6b-v3")
    }

    func testAllowDownloadDefaultsOnAndRequiresAnActualJSONBoolean() throws {
        XCTAssertTrue(try NativeWorkerRequest.allowDownload(nil))
        XCTAssertTrue(try NativeWorkerRequest.allowDownload(true))
        XCTAssertFalse(try NativeWorkerRequest.allowDownload(false))
        for json in ["0", "1", "\"false\"", "null", "[]", "{}"] {
            let value = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
            XCTAssertThrowsError(try NativeWorkerRequest.allowDownload(value))
        }
    }

    func testOfflineMissingCacheDoesNotCreateDirectoryOrDownload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-missing-native-" + UUID().uuidString)
        let recognizer = NativeParakeetRecognizer(directory: directory, ffmpeg: URL(fileURLWithPath: "/unused"))
        do {
            try await recognizer.prepare(engine: "Parakeet", model: NativeWorkerRequest.modelID,
                                         allowDownload: false, progress: { _ in XCTFail("Offline cache misses must not begin downloading") })
            XCTFail("A missing cache must fail without downloading")
        } catch { XCTAssertTrue(error.localizedDescription.contains("missing or incomplete")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testMissingNoncanonicalDownloadDirectoryFailsBeforeCreatingIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-noncanonical-" + UUID().uuidString)
        let recognizer = NativeParakeetRecognizer(directory: directory, ffmpeg: URL(fileURLWithPath: "/unused"))
        do {
            try await recognizer.prepare(engine: "Parakeet", model: NativeWorkerRequest.modelID, progress: { _ in
                XCTFail("An invalid download directory must fail before downloading")
            })
            XCTFail("A noncanonical destination must not silently download to a sibling")
        } catch { XCTAssertTrue(error.localizedDescription.contains("must be named")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testLocalCompletenessDoesNotInspectTheSDKsCanonicalSibling() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-local-native-" + UUID().uuidString)
        let canonical = root.appendingPathComponent(NativeParakeetModels.cacheFolderName)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in NativeParakeetModels.componentNames.dropLast() {
            try FileManager.default.createDirectory(at: canonical.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: canonical.appendingPathComponent("parakeet_vocab.json"))
        XCTAssertTrue(NativeParakeetModels.isComplete(at: canonical))
        XCTAssertFalse(NativeParakeetModels.isComplete(at: root.appendingPathComponent("different-directory")))
    }

    func testVocabularyValidatesCanonicalAndCompleteTokenIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-vocabulary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("parakeet_vocab.json")
        for invalid in [["00": "token"], ["-1": "token"], ["0": "token"]] {
            try JSONSerialization.data(withJSONObject: invalid).write(to: url)
            XCTAssertThrowsError(try NativeParakeetModels.vocabulary(from: root))
        }
        let complete = Dictionary(uniqueKeysWithValues: (0..<AsrModelVersion.v3.blankId).map { (String($0), "token\($0)") })
        try JSONSerialization.data(withJSONObject: complete).write(to: url)
        XCTAssertEqual(try NativeParakeetModels.vocabulary(from: root).count, AsrModelVersion.v3.blankId)
    }
}
