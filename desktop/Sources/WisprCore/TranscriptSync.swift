import CloudKit
import Combine
import Foundation

/// One private CloudKit zone shared by the iPhone and Mac apps. No audio is uploaded.
/// Sync runs on foreground entry, local changes, and an explicit refresh; the outbox
/// is durable while offline. CloudKit is never constructed until the user opts in.
@MainActor public final class TranscriptSync: ObservableObject, CKSyncEngineDelegate {
    public static let containerIdentifier = "iCloud.com.javierhbr.wisprm"
    private static let zoneID = CKRecordZone.ID(zoneName: "Transcripts")
    private static let clearName = "history-clear"
    @Published public private(set) var enabled: Bool
    @Published public private(set) var status = "Sync off"
    @Published public private(set) var detail = ""
    @Published public private(set) var isSyncing = false
    public var onHistoryChange: (([SyncedTranscript]) throws -> Void)?
    public let available: Bool
    private let file: URL
    private let defaults: UserDefaults
    private var document = TranscriptSyncState()
    private var engine: CKSyncEngine?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var refreshAgain = false
    private var readFailed = false
    private var cycleError = false

    public init(file: URL, defaults: UserDefaults = .standard, available: Bool? = nil) {
        self.file = file; self.defaults = defaults
        #if targetEnvironment(simulator)
        self.available = available ?? false
        #else
        self.available = available ?? (Bundle.main.object(forInfoDictionaryKey: "WisprCloudKitEnabled") as? Bool == true)
        #endif
        enabled = defaults.bool(forKey: "transcriptSync.enabled.v1")
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 8_000_000 else { throw CocoaError(.fileReadTooLarge) }
                document = try JSONDecoder().decode(TranscriptSyncState.self, from: Data(contentsOf: file))
            }
        } catch { readFailed = true; detail = "The local sync cache could not be read. Local history was kept." }
        if enabled { status = "Waiting to sync" }
        if !self.available { detail = "iCloud sync requires a build signed with the shared iCloud container." }
    }

    public func setEnabled(_ value: Bool, importing history: [SyncedTranscript] = []) {
        guard !value || available else { return }
        enabled = value; defaults.set(value, forKey: "transcriptSync.enabled.v1")
        if !value {
            generation = UUID(); task?.cancel(); task = nil; isSyncing = false
            let oldEngine = engine; engine = nil
            Task { await oldEngine?.cancelOperations() }
            status = "Sync off"
            detail = available ? "Saved iCloud transcripts remain in your account." : "iCloud sync requires a build signed with the shared iCloud container."
            return
        }
        guard !readFailed else { status = "Sync needs attention"; return }
        // Re-enabling after an account switch requires this explicit opt-in.
        update { state in history.forEach { state.insert($0) }; state.prune() }
        syncNow()
    }

    /// The account binding may only be removed AFTER the host's local copies.
    /// Otherwise a failed host deletion could later export old-account history.
    public func stopSavingHistory(removingLocalHistory: () throws -> Void) throws {
        setEnabled(false)
        try removingLocalHistory()
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        document = TranscriptSyncState(); readFailed = false
    }

    public func add(_ entry: SyncedTranscript) {
        guard enabled else { return }
        guard entry.isValid else {
            status = "Sync needs attention"; detail = "This transcript is too large for iCloud. The local copy was kept."
            return
        }
        update { $0.insert(entry); $0.prune() }; syncNow()
    }
    public func remove(_ id: UUID) throws {
        guard enabled else { return }
        try deleteDurably { $0.remove(id) }
    }
    public func clear() throws {
        guard enabled else { return }
        try deleteDurably { $0.clear(now: Date()) }
    }
    private func deleteDurably(_ change: (inout TranscriptSyncState) -> Void) throws {
        guard !readFailed else { throw CocoaError(.fileWriteUnknown) }
        let previous = document
        change(&document)
        do { try persist() }
        catch { document = previous; storageFailed(); throw error }
        do { try publish() }
        catch { storageFailed(); throw error }
        syncNow()
    }

    public func syncNow() {
        guard enabled, available, !readFailed else { return }
        if task != nil { refreshAgain = true; return }
        let token = generation
        task = Task { [weak self] in
            guard let self else { return }
            self.isSyncing = true; self.status = "Syncing…"; self.detail = ""; self.cycleError = false
            defer {
                if self.generation == token {
                    self.task = nil; self.isSyncing = false
                    if self.refreshAgain { self.refreshAgain = false; self.syncNow() }
                }
            }
            do {
                // Flush durable state before any network operations.
                try self.persist()
                let container = CKContainer(identifier: Self.containerIdentifier)
                guard try await container.accountStatus() == .available else {
                    throw SyncFailure.signIn
                }
                let account = try await container.userRecordID().recordName
                guard self.isCurrent(token) else { return }
                guard self.acceptsAccount(account) else { return }
                self.document.account = account; try self.persist()
                if self.engine == nil {
                    let serialization = try self.document.engineState.map {
                        try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
                    }
                    var configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                        stateSerialization: serialization, delegate: self)
                    // Foreground sync needs no push entitlement or background polling.
                    configuration.automaticallySync = false
                    self.engine = CKSyncEngine(configuration)
                }
                guard let engine = self.engine else { return }
                // Fetch first: remote deletions win over stale local copies.
                try await engine.fetchChanges()
                guard self.isCurrent(token), self.engine === engine else { return }
                self.document.prune(); try self.persist(); try self.publish()
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                self.enqueuePending(on: engine)
                try await engine.sendChanges()
                guard self.isCurrent(token), self.engine === engine else { return }
                if !self.cycleError && !self.readFailed {
                    self.status = self.document.hasPendingChanges ? "Waiting to sync" : "Synced"
                    self.detail = self.document.hasPendingChanges ? "Changes are saved locally. Tap Sync now to retry." : "Your saved transcripts are up to date."
                }
            } catch {
                guard self.isCurrent(token), !self.readFailed else { return }
                self.status = "Waiting to sync"; self.detail = Self.message(for: error)
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool { enabled && generation == token && !Task.isCancelled }
    private func update(_ change: (inout TranscriptSyncState) -> Void) {
        guard !readFailed else { return }
        change(&document)
        do { try persist(); try publish() }
        catch { storageFailed() }
    }
    private func persist() throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(document)
        guard data.count <= 8_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var url = file; var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
        #endif
    }
    private func publish() throws { try onHistoryChange?(document.history) }
    private func storageFailed() {
        // Do not advance a change token after a failed local write: next start refetches.
        document.engineState = nil; readFailed = true; cycleError = true
        let oldEngine = engine; engine = nil
        Task { await oldEngine?.cancelOperations() }
        status = "Sync needs attention"; detail = "Local sync storage could not be saved. Your transcript was kept locally."
    }
    func acceptsAccount(_ account: String) -> Bool {
        guard document.account == nil || document.account == account else {
            accountChanged(); return false
        }
        return true
    }
    private func accountChanged() {
        setEnabled(false)
        // Preserve the prior account binding and outbox. Re-enabling cannot export
        // that account's transcripts into a different account, even after restart.
        status = "Sync paused"
        detail = "Your iCloud account changed. Sign back into the previous account, or turn local history off to remove its local copies before syncing with another account."
    }
    private func enqueuePending(on engine: CKSyncEngine) {
        if engine.state.pendingRecordZoneChanges.isEmpty && !document.hasPendingChanges { return }
        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        for (key, row) in document.rows where row.dirty {
            let id = CKRecord.ID(recordName: key, zoneID: Self.zoneID)
            engine.state.remove(pendingRecordZoneChanges: [.saveRecord(id), .deleteRecord(id)])
            changes.append(row.transcript == nil ? .deleteRecord(id) : .saveRecord(id))
        }
        if document.clearDirty { changes.append(.saveRecord(CKRecord.ID(recordName: Self.clearName, zoneID: Self.zoneID))) }
        engine.state.add(pendingRecordZoneChanges: changes)
    }

    nonisolated public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await receive(event, from: syncEngine)
    }
    private func receive(_ event: CKSyncEngine.Event, from source: CKSyncEngine) {
        guard enabled, engine === source, !readFailed else { return }
        do {
            switch event {
            case .stateUpdate(let update):
                document.engineState = try JSONEncoder().encode(update.stateSerialization)
            case .accountChange(let change):
                switch change.changeType {
                case .signIn: break
                case .signOut, .switchAccounts: accountChanged(); return
                @unknown default: accountChanged(); return
                }
            case .fetchedRecordZoneChanges(let changes):
                for modification in changes.modifications where modification.record.recordID.zoneID == Self.zoneID {
                    try merge(modification.record)
                }
                for deletion in changes.deletions where deletion.recordID.zoneID == Self.zoneID {
                    document.serverDeleted(deletion.recordID.recordName)
                    source.state.remove(pendingRecordZoneChanges: [.saveRecord(deletion.recordID), .deleteRecord(deletion.recordID)])
                }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == Self.zoneID }) {
                    // A deleted cloud zone must not be recreated from stale local history.
                    document.rows = [:]; document.engineState = nil
                    source.state.remove(pendingRecordZoneChanges: source.state.pendingRecordZoneChanges)
                }
            case .sentRecordZoneChanges(let changes):
                for record in changes.savedRecords {
                    let key = record.recordID.recordName
                    if key == Self.clearName {
                        if let date = record.encryptedValues["clearedThrough"] as? Date {
                            document.mergeClear(date, systemFields: try Self.fields(record))
                        }
                    } else if var row = document.rows[key], let sent = try Self.transcript(record), row.transcript == sent {
                        row.systemFields = try Self.fields(record); row.dirty = false; document.rows[key] = row
                    }
                }
                for id in changes.deletedRecordIDs where document.rows[id.recordName]?.transcript == nil {
                    document.serverDeleted(id.recordName)
                }
                for failure in changes.failedRecordSaves {
                    switch failure.error.code {
                    case .serverRecordChanged:
                        if let record = failure.error.serverRecord { try merge(record) }
                    case .unknownItem:
                        // Deletion wins, including when another device cleared this record.
                        if failure.record.recordID.recordName != Self.clearName {
                            document.serverDeleted(failure.record.recordID.recordName)
                        } else { document.clearSystemFields = nil }
                    case .zoneNotFound:
                        source.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                        document.rows[failure.record.recordID.recordName]?.systemFields = nil
                        cycleError = true; status = "Waiting to sync"; detail = Self.message(for: failure.error)
                    default: cycleError = true; status = "Waiting to sync"; detail = Self.message(for: failure.error)
                    }
                }
                for (id, error) in changes.failedRecordDeletes {
                    if error.code == .unknownItem { document.serverDeleted(id.recordName) }
                    else { cycleError = true; status = "Waiting to sync"; detail = Self.message(for: error) }
                }
                enqueuePending(on: source)
            case .sentDatabaseChanges(let changes):
                if let failure = changes.failedZoneSaves.first {
                    cycleError = true; status = "Waiting to sync"; detail = Self.message(for: failure.error)
                }
            case .didFetchRecordZoneChanges(let changes):
                if let error = changes.error {
                    cycleError = true; status = "Waiting to sync"; detail = Self.message(for: error)
                }
            default: break
            }
            document.prune()
            try persist()
            // The host archive is saved before CKSyncEngine persists the next change token.
            try publish()
        } catch { storageFailed() }
    }

    private func merge(_ record: CKRecord) throws {
        if record.recordID.recordName == Self.clearName {
            if let date = record.encryptedValues["clearedThrough"] as? Date {
                document.mergeClear(date, systemFields: try Self.fields(record))
            }
        } else if let entry = try Self.transcript(record) {
            document.merge(entry, systemFields: try Self.fields(record))
        }
    }
    private static func transcript(_ record: CKRecord) throws -> SyncedTranscript? {
        guard record.recordType == "Transcript", let data = record.encryptedValues["payload"] as? Data,
              data.count <= 900_000 else { return nil }
        let entry = try JSONDecoder().decode(SyncedTranscript.self, from: data)
        guard entry.isValid, entry.id.uuidString == record.recordID.recordName else { return nil }
        return entry
    }
    private static func fields(_ record: CKRecord) throws -> Data {
        let encoder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: encoder); encoder.finishEncoding(); return encoder.encodedData
    }
    private static func record(id: CKRecord.ID, fields: Data?, type: String) throws -> CKRecord {
        if let fields {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: fields); decoder.requiresSecureCoding = true
            defer { decoder.finishDecoding() }
            if let record = CKRecord(coder: decoder), record.recordID == id { return record }
        }
        return CKRecord(recordType: type, recordID: id)
    }
    nonisolated public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        await batch(context, from: syncEngine)
    }
    private func batch(_ context: CKSyncEngine.SendChangesContext, from source: CKSyncEngine) -> CKSyncEngine.RecordZoneChangeBatch? {
        guard enabled, engine === source, !readFailed else { return nil }
        var saves: [CKRecord] = []; var deletes: [CKRecord.ID] = []
        do {
            for change in source.state.pendingRecordZoneChanges.filter({ context.options.scope.contains($0) }).prefix(50) {
                switch change {
                case .saveRecord(let id):
                    if id.recordName == Self.clearName {
                        let record = try Self.record(id: id, fields: document.clearSystemFields, type: "HistoryReset")
                        record.encryptedValues["clearedThrough"] = document.clearedThrough as CKRecordValue
                        saves.append(record)
                    } else if let row = document.rows[id.recordName], let entry = row.transcript {
                        let record = try Self.record(id: id, fields: row.systemFields, type: "Transcript")
                        record.encryptedValues["payload"] = try JSONEncoder().encode(entry) as CKRecordValue
                        saves.append(record)
                    } else { source.state.remove(pendingRecordZoneChanges: [change]) }
                case .deleteRecord(let id): deletes.append(id)
                @unknown default: break
                }
            }
            return saves.isEmpty && deletes.isEmpty ? nil : .init(recordsToSave: saves, recordIDsToDelete: deletes)
        } catch { storageFailed(); return nil }
    }
    private enum SyncFailure: Error { case signIn }
    private static func message(for error: Error) -> String {
        if error is SyncFailure { return "Sign in to iCloud in system Settings, then tap Sync now." }
        guard let cloud = error as? CKError else { return "Sync could not finish. Changes are saved locally; tap Sync now to retry." }
        switch cloud.code {
        case .notAuthenticated: return "Sign in to iCloud in system Settings, then tap Sync now."
        case .networkFailure, .networkUnavailable: return "Offline. Changes are saved locally and will sync when you reopen the app."
        case .quotaExceeded: return "Your iCloud storage is full. Changes are saved locally."
        case .badContainer, .missingEntitlement, .permissionFailure: return "This build needs the shared iCloud container and a valid provisioning profile."
        default: return "iCloud is temporarily unavailable. Changes are saved locally; tap Sync now to retry."
        }
    }
}
