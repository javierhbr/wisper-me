import Foundation
import XCTest
@testable import WisprMobileCore

final class ModelStorageUsageTests: XCTestCase {
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testCountsNestedModelsAndHiddenDownloadFiles() throws {
        let root = try directory()
        let nested = root.appendingPathComponent("Encoder.mlmodelc")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8_192).write(to: nested.appendingPathComponent("weights.bin"))
        try Data(repeating: 2, count: 73).write(to: root.appendingPathComponent(".download-metadata"))
        let usage = try ModelStorageUsage.measure(root)
        XCTAssertEqual(usage.fileBytes, 8_265)
        XCTAssertGreaterThan(usage.diskBytes, 0)
    }

    func testSparseModelReportsAllocatedDiskSpaceRatherThanLogicalSize() throws {
        let root = try directory()
        let file = root.appendingPathComponent("weights.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 32 * 1024 * 1024)
        try handle.close()
        let values = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        let allocated = try XCTUnwrap(values.totalFileAllocatedSize ?? values.fileAllocatedSize)
        let usage = try ModelStorageUsage.measure(root)
        XCTAssertEqual(usage.fileBytes, 32 * 1024 * 1024)
        XCTAssertEqual(usage.diskBytes, Int64(allocated))
    }

    func testDoesNotFollowSymlinksOutsideModelDirectory() throws {
        let root = try directory()
        let outside = try directory()
        try Data(repeating: 1, count: 4_096).write(to: outside.appendingPathComponent("private.bin"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        XCTAssertEqual(try ModelStorageUsage.measure(root), .zero)
    }

    func testMissingFolderIsNotReportedAsZeroStorage() throws {
        let root = try directory()
        XCTAssertEqual(try ModelStorageUsage.measure(root), .zero)
        XCTAssertThrowsError(try ModelStorageUsage.measure(root.appendingPathComponent("missing")))
    }

    func testCancelledMeasurementStopsWithoutReturningPartialSize() async throws {
        let root = try directory()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try ModelStorageUsage.measure(root)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled scan must not publish a partial size")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
