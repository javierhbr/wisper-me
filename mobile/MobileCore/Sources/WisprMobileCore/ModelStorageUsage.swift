import Foundation

public struct ModelStorageUsage: Equatable, Sendable {
    public let fileBytes: Int64
    public let diskBytes: Int64

    public static let zero = ModelStorageUsage(fileBytes: 0, diskBytes: 0)

    /// Includes hidden download metadata and compiled model files, without following symlinks.
    /// Allocated file space can differ from the logical size of sparse or compressed files.
    public static func measure(_ directory: URL) throws -> ModelStorageUsage {
        let root = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard root.isDirectory == true, root.isSymbolicLink != true else {
            throw MobileFailure.message("The model folder is not a directory.")
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                       .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        var enumerationError: Error?
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: [], errorHandler: { _, error in enumerationError = error; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var fileBytes: Int64 = 0, diskBytes: Int64 = 0, count = 0
        for case let file as URL in files {
            try Task.checkCancellation()
            count += 1
            guard count <= 25_000 else { throw MobileFailure.message("The model folder contains too many files.") }
            let values = try file.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            fileBytes += Int64(size)
            diskBytes += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? size)
        }
        if let enumerationError { throw enumerationError }
        try Task.checkCancellation()
        return ModelStorageUsage(fileBytes: fileBytes, diskBytes: diskBytes)
    }
}
