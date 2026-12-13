import XCTest
@testable import WisprCore

final class TranscriptSyncStateTests: XCTestCase {
    private func entry(_ number: Int) -> SyncedTranscript {
        .init(id: UUID(), date: Date(timeIntervalSince1970: Double(number)), text: "Transcript \(number)", model: "Parakeet")
    }
    func testExistingIDsMigrateOnceAndDeduplicateAcrossDevices() {
        let value = entry(1)
        var a = TranscriptSyncState(); a.insert(value)
        a.merge(value, systemFields: Data([1])); a.insert(value)
        XCTAssertEqual(a.history, [value]); XCTAssertFalse(a.hasPendingChanges)
    }
    func testOfflineDeleteSurvivesIncomingOldRecordAndRestart() throws {
        let value = entry(1)
        var a = TranscriptSyncState(); a.insert(value); a.remove(value.id)
        a = try JSONDecoder().decode(TranscriptSyncState.self, from: JSONEncoder().encode(a))
        a.merge(value, systemFields: Data([2]))
        XCTAssertTrue(a.history.isEmpty)
        XCTAssertTrue(a.rows[value.id.uuidString]!.dirty)
    }
    func testServerDeletionWinsOverPendingUpload() {
        let value = entry(1)
        var a = TranscriptSyncState(); a.insert(value); a.serverDeleted(value.id.uuidString)
        a.insert(value) // A stale host archive must not resurrect the deleted ID.
        XCTAssertTrue(a.history.isEmpty); XCTAssertFalse(a.hasPendingChanges)
        a.merge(value, systemFields: nil) // A stale in-flight fetch must not revive it either.
        XCTAssertTrue(a.history.isEmpty); XCTAssertTrue(a.hasPendingChanges)
    }
    func testClearFromOtherDeviceAlsoRemovesPreviouslyUnseenOfflineHistory() {
        var a = TranscriptSyncState()
        a.mergeClear(Date(timeIntervalSince1970: 100), systemFields: nil)
        a.insert(entry(10)); a.merge(entry(20), systemFields: nil); a.insert(entry(101))
        XCTAssertEqual(a.history.map(\.date), [Date(timeIntervalSince1970: 101)])
        XCTAssertTrue(a.hasPendingChanges)
    }
    func testOlderClearCannotOverrideNewerOfflineClear() {
        var a = TranscriptSyncState(); a.clear(now: Date(timeIntervalSince1970: 100))
        a.mergeClear(Date(timeIntervalSince1970: 50), systemFields: Data([3]))
        XCTAssertEqual(a.clearedThrough, Date(timeIntervalSince1970: 100)); XCTAssertTrue(a.clearDirty)
    }
    func testRetentionKeepsSameNewestThirtyRegardlessOfArrivalOrder() {
        var a = TranscriptSyncState()
        let values = (1...40).map(entry)
        for value in values.reversed() { a.merge(value, systemFields: nil) }
        a.prune()
        XCTAssertEqual(a.history, Array(values.reversed().prefix(30)))
        XCTAssertEqual(a.rows.values.filter { $0.transcript == nil && $0.dirty }.count, 10)
    }
    func testInvalidAndOversizedRecordsNeverEnterHistory() {
        var a = TranscriptSyncState()
        a.insert(.init(id: UUID(), date: Date(), text: "", model: "x"))
        a.merge(.init(id: UUID(), date: Date(), text: String(repeating: "x", count: 800_001), model: "x"), systemFields: nil)
        XCTAssertTrue(a.rows.isEmpty)
    }
}
