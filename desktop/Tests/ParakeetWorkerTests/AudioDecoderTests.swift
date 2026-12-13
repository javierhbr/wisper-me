import Foundation
import Darwin
import XCTest
@testable import WisprParakeetWorker

final class NativeAudioDecoderTests: XCTestCase {
    private func fixture(script: String, limits: NativeAudioLimits = .init()) throws -> (NativeAudioDecoder, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-native-decoder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let audio = root.appendingPathComponent("fixture.wav")
        try Data([0]).write(to: audio)
        let program = root.appendingPathComponent("decoder.py")
        try script.write(to: program, atomically: true, encoding: .utf8)
        let decoder = try NativeAudioDecoder(audio: audio, executable: URL(fileURLWithPath: "/usr/bin/python3"),
                                             prefixArguments: [program.path], limits: limits)
        addTeardownBlock { decoder.close() }
        return (decoder, root)
    }

    func testPCMIsStreamedIntoBoundedWindows() throws {
        var limits = NativeAudioLimits()
        limits.chunkSamples = 4
        limits.maximumSamples = 12
        let (decoder, _) = try fixture(script: "import sys,struct\nsys.stdout.buffer.write(struct.pack('<10f', *range(10)))\n", limits: limits)
        XCTAssertEqual(try decoder.next(), [0, 1, 2, 3])
        XCTAssertEqual(try decoder.next(), [4, 5, 6, 7])
        XCTAssertEqual(try decoder.next(), [8, 9])
        XCTAssertNil(try decoder.next())
    }

    func testDecoderInheritsTheWorkersProcessGroup() throws {
        let (decoder, _) = try fixture(script: "import os,sys,struct\nsys.stdout.buffer.write(struct.pack('<f', os.getpgrp()))\n")
        XCTAssertEqual(try decoder.next(), [Float(getpgrp())])
        XCTAssertNil(try decoder.next())
    }

    func testOversizedAndNonFiniteAudioAreRejected() throws {
        var limits = NativeAudioLimits()
        limits.chunkSamples = 4
        limits.maximumSamples = 4
        let (tooLong, _) = try fixture(script: "import sys,struct\nsys.stdout.buffer.write(struct.pack('<5f', *range(5)))\n", limits: limits)
        XCTAssertEqual(try tooLong.next(), [0, 1, 2, 3])
        XCTAssertThrowsError(try tooLong.next())
        let (notFinite, _) = try fixture(script: "import sys,struct\nsys.stdout.buffer.write(struct.pack('<f', float('nan')))\n")
        XCTAssertThrowsError(try notFinite.next())
    }

    func testMalformedEmptyAndFailedDecodingAreRejected() throws {
        for script in ["import sys\nsys.stdout.buffer.write(b'abc')\n", "", "raise SystemExit(2)\n"] {
            let (decoder, _) = try fixture(script: script)
            XCTAssertThrowsError(try decoder.next())
        }
    }

    func testStalledDecoderTimesOutAndIsReaped() throws {
        var limits = NativeAudioLimits()
        limits.readTimeout = 0.3
        limits.decodeBudget = 0.5
        let (decoder, root) = try fixture(script: "import os,time,pathlib,signal\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\npathlib.Path(__file__).with_name('pid').write_text(str(os.getpid()))\ntime.sleep(30)\n", limits: limits)
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try decoder.next())
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
        let pid = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8)))
        XCTAssertEqual(Darwin.kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testOnlyExistingSupportedRegularAudioIsAccepted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wisprm-native-input-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let unsupported = root.appendingPathComponent("fixture.txt")
        try Data([0]).write(to: unsupported)
        XCTAssertThrowsError(try NativeAudioDecoder.validateAudio(unsupported.path))
        XCTAssertThrowsError(try NativeAudioDecoder.validateAudio(root.path))
        XCTAssertThrowsError(try NativeAudioDecoder.validateAudio("https://example.invalid/audio.wav"))
        let audio = root.appendingPathComponent("fixture.caf")
        try Data([0]).write(to: audio)
        XCTAssertEqual(try NativeAudioDecoder.validateAudio(audio.path), audio)
    }
}
