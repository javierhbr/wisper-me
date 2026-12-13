import XCTest
@testable import WisprCore

@MainActor final class TranscriptSyncTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        suite = "wispr-sync-test." + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }
    private var file: URL { root.appendingPathComponent("sync.json") }
    private func entry() -> SyncedTranscript {
        .init(id: UUID(), date: Date(), text: "Saved offline", model: "Parakeet")
    }
    func testOffByDefaultNeverCreatesSyncFilesOrPublishesHistory() throws {
        let sync = TranscriptSync(file: file, defaults: defaults, available: true)
        sync.onHistoryChange = { _ in XCTFail("No history may be uploaded or published without opt-in") }
        sync.add(entry()); try sync.clear(); sync.syncNow()
        XCTAssertFalse(sync.enabled); XCTAssertFalse(sync.isSyncing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    func testUnsignedBuildCannotEnableCloudKit() {
        let sync = TranscriptSync(file: file, defaults: defaults, available: false)
        sync.setEnabled(true, importing: [entry()])
        XCTAssertFalse(sync.enabled); XCTAssertFalse(sync.isSyncing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    func testOutboxAndDeletionSurviveRelaunchWithoutNetwork() throws {
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let value = entry()
        let first = TranscriptSync(file: file, defaults: defaults, available: false)
        first.add(value)
        var state = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
        XCTAssertEqual(state.history, [value]); XCTAssertTrue(state.hasPendingChanges)
        let second = TranscriptSync(file: file, defaults: defaults, available: false)
        try second.remove(value.id)
        state = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
        XCTAssertTrue(state.history.isEmpty); XCTAssertTrue(state.rows[value.id.uuidString]!.dirty)
    }
    func testTurningSyncOffKeepsCloudOutboxAndLocalHistory() throws {
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let sync = TranscriptSync(file: file, defaults: defaults, available: false)
        let value = entry(); sync.add(value); sync.setEnabled(false)
        let state = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
        XCTAssertEqual(state.history, [value]); XCTAssertEqual(state.clearedThrough, .distantPast)
    }
    func testTurningHistoryOffRemovesOnlyLocalSyncCache() throws {
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let sync = TranscriptSync(file: file, defaults: defaults, available: false)
        sync.add(entry()); try sync.stopSavingHistory(removingLocalHistory: {})
        XCTAssertFalse(sync.enabled); XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    func testCorruptCacheIsNotOverwrittenOrUploaded() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bad = Data("broken cache".utf8); try bad.write(to: file)
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let sync = TranscriptSync(file: file, defaults: defaults, available: false)
        sync.add(entry()); sync.syncNow()
        XCTAssertEqual(try Data(contentsOf: file), bad); XCTAssertFalse(sync.isSyncing)
    }
    func testWriteFailureDoesNotPublishUnsavedRemoteHistory() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: file)
        let child = file.appendingPathComponent("invalid-child")
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let sync = TranscriptSync(file: child, defaults: defaults, available: false)
        sync.onHistoryChange = { _ in XCTFail("Unsaved data must not replace local history") }
        sync.add(entry())
        XCTAssertEqual(sync.status, "Sync needs attention")
    }
    func testAccountSwitchRemainsBoundToPreviousAccountAcrossRelaunch() throws {
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        let value = entry()
        var state = TranscriptSyncState(); state.account = "account-A"; state.insert(value)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file)
        let first = TranscriptSync(file: file, defaults: defaults, available: false)
        XCTAssertFalse(first.acceptsAccount("account-B")); XCTAssertFalse(first.enabled)
        let second = TranscriptSync(file: file, defaults: defaults, available: false)
        XCTAssertFalse(second.acceptsAccount("account-B"))
        XCTAssertTrue(second.acceptsAccount("account-A"))
        let saved = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.account, "account-A"); XCTAssertEqual(saved.history, [value])
    }
    func testFailedHostDeletionCannotDiscardPreviousAccountBinding() throws {
        defaults.set(true, forKey: "transcriptSync.enabled.v1")
        var state = TranscriptSyncState(); state.account = "account-A"; state.insert(entry())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file)
        let sync = TranscriptSync(file: file, defaults: defaults, available: false)
        XCTAssertThrowsError(try sync.stopSavingHistory { throw CocoaError(.fileWriteNoPermission) })
        XCTAssertFalse(sync.enabled)
        let reloaded = TranscriptSync(file: file, defaults: defaults, available: false)
        XCTAssertFalse(reloaded.acceptsAccount("account-B"))
        XCTAssertTrue(reloaded.acceptsAccount("account-A"))
        XCTAssertEqual(try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file)).history, state.history)
    }
    func testFailedClearAndRemoveLeaveHostAndJournalConsistentOnRelaunch() throws {
        for clearAll in [true, false] {
            defaults.set(true, forKey: "transcriptSync.enabled.v1")
            let sync = TranscriptSync(file: file, defaults: defaults, available: false)
            let value = entry(); sync.add(value)
            let backup = root.appendingPathComponent("backup.json")
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            var host = [value]
            sync.onHistoryChange = { host = $0 }
            XCTAssertThrowsError(try clearAll ? sync.clear() : sync.remove(value.id))
            XCTAssertEqual(host, [value]) // The host must not commit a failed deletion.
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
            let reloaded = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
            XCTAssertTrue(reloaded.history.contains(value))
            try FileManager.default.removeItem(at: file)
        }
    }
}
