import Foundation

/// Shared wire format. IDs survive migration from either app's local history.
public struct SyncedTranscript: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let text: String
    public let model: String
    public init(id: UUID, date: Date, text: String, model: String) {
        self.id = id; self.date = date; self.text = text; self.model = model
    }
    var isValid: Bool {
        !text.isEmpty && text.utf8.count <= 800_000 && model.utf8.count <= 1_024
            && date.timeIntervalSince1970.isFinite
            && ((try? JSONEncoder().encode(self).count) ?? Int.max) <= 900_000
    }
}

/// Durable outbox plus server metadata. A missing row is never inferred to be a deletion.
/// Only explicit deletes, clear-history, and the shared retention policy enqueue deletes.
struct TranscriptSyncState: Codable {
    struct Row: Codable {
        var transcript: SyncedTranscript?
        var systemFields: Data?
        var dirty: Bool
    }
    var account: String?
    var engineState: Data?
    var rows: [String: Row] = [:]
    var clearedThrough = Date.distantPast
    var clearSystemFields: Data?
    var clearDirty = false

    var history: [SyncedTranscript] {
        rows.values.compactMap(\.transcript).filter { $0.date > clearedThrough }.sorted {
            $0.date == $1.date ? $0.id.uuidString > $1.id.uuidString : $0.date > $1.date
        }
    }
    var hasPendingChanges: Bool { clearDirty || rows.values.contains { $0.dirty } }

    mutating func insert(_ entry: SyncedTranscript) {
        guard entry.isValid, entry.date > clearedThrough, rows[entry.id.uuidString] == nil else { return }
        rows[entry.id.uuidString] = Row(transcript: entry, dirty: true)
    }
    mutating func remove(_ id: UUID) {
        let key = id.uuidString
        guard var row = rows[key] else { return }
        row.transcript = nil; row.dirty = true; rows[key] = row
    }
    mutating func clear(now: Date) {
        clearedThrough = max(clearedThrough, now); clearDirty = true
        removeClearedEntries()
    }
    mutating func mergeClear(_ date: Date, systemFields: Data?) {
        let localWasNewer = clearedThrough > date
        clearedThrough = max(clearedThrough, date)
        clearSystemFields = systemFields; clearDirty = localWasNewer
        removeClearedEntries()
    }
    private mutating func removeClearedEntries() {
        for (key, var row) in rows where row.transcript.map({ $0.date <= clearedThrough }) == true {
            row.transcript = nil; row.dirty = true; rows[key] = row
        }
    }
    mutating func merge(_ entry: SyncedTranscript, systemFields: Data?) {
        guard entry.isValid else { return }
        let key = entry.id.uuidString
        // An in-flight fetch cannot undo an offline deletion or an offline clear.
        if (rows[key] != nil && rows[key]?.transcript == nil) || entry.date <= clearedThrough {
            rows[key] = Row(transcript: nil, systemFields: systemFields, dirty: true)
        } else {
            rows[key] = Row(transcript: entry, systemFields: systemFields, dirty: false)
        }
    }
    mutating func serverDeleted(_ key: String) {
        guard UUID(uuidString: key) != nil else { return }
        // Keep a small durable tombstone: re-enabling sync must not reimport a
        // stale copy from a host archive whose last write failed.
        rows[key] = Row(transcript: nil, dirty: false)
    }
    mutating func prune() {
        var bytes = 0
        for (index, entry) in history.enumerated() {
            bytes += ((try? JSONEncoder().encode(entry).count) ?? 2_000_000) + 512
            if index >= 30 || bytes > 1_800_000 { remove(entry.id) }
        }
    }
}
