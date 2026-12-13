import Foundation
import CoreML
import FluidAudio

/// SDK callbacks can repeat the same fraction thousands of times across asset reads.
final class NativeDownloadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let minimumInterval: TimeInterval
    private var lastPercent: Int?
    private var lastEmission: TimeInterval?

    init(minimumInterval: TimeInterval = 0.1) { self.minimumInterval = max(0, minimumInterval) }

    func update(_ fraction: Double, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int? {
        guard fraction.isFinite, now.isFinite else { return nil }
        let percent = Int(min(1, max(0, fraction)) * 100)
        lock.lock(); defer { lock.unlock() }
        guard percent != lastPercent else { return nil }
        guard percent == 100 || lastEmission == nil || now - lastEmission! >= minimumInterval else { return nil }
        lastPercent = percent
        lastEmission = now
        return percent
    }
}

enum NativeParakeetModels {
    static let cacheFolderName = AsrModels.defaultCacheDirectory(for: .v3).lastPathComponent
    static let componentNames = [ModelNames.ASR.preprocessorFile, ParakeetEncoderPrecision.int8.encoderFileName,
                                 ModelNames.ASR.decoderFile, ModelNames.ASR.jointV3File, ModelNames.ASR.vocabularyFile]

    /// The SDK's modelsExist resolves a canonical sibling folder, rather than the
    /// exact URL supplied. Our local loader must validate the folder it will read.
    static func isComplete(at folder: URL) -> Bool {
        let manager = FileManager.default
        let modelsPresent = componentNames.dropLast().allSatisfy { name in
            var directory: ObjCBool = false
            return manager.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &directory)
                && directory.boolValue
        }
        let vocabularyURL = folder.appendingPathComponent(ModelNames.ASR.vocabularyFile)
        guard modelsPresent,
              let values = try? vocabularyURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return false }
        return size > 0 && size <= 8_000_000
    }

    static func vocabulary(from folder: URL) throws -> [Int: String] {
        let url = folder.appendingPathComponent(ModelNames.ASR.vocabularyFile)
        let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= 8_000_000 else { throw NativeWorkerFailure("The cached Parakeet vocabulary has an invalid size.") }
        let entries = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        var vocabulary: [Int: String] = [:]
        for (key, value) in entries {
            guard let id = Int(key), id >= 0, String(id) == key else {
                throw NativeWorkerFailure("The cached Parakeet vocabulary contains an invalid token.")
            }
            vocabulary[id] = value
        }
        guard (0..<AsrModelVersion.v3.blankId).allSatisfy({ vocabulary[$0] != nil }) else {
            throw NativeWorkerFailure("The cached Parakeet vocabulary is incomplete.")
        }
        return vocabulary
    }

    /// Cache-only loading avoids the SDK's synchronous repair path, exactly as on iPhone.
    static func load(from folder: URL, progress: @escaping @Sendable (String) -> Void) async throws -> AsrModels {
        guard isComplete(at: folder) else {
            throw NativeWorkerFailure("The cached Parakeet model is incomplete. Load it again in Models.")
        }
        let vocabulary = try vocabulary(from: folder)
        let configuration = AsrModels.defaultConfiguration()
        func component(_ name: String, units: MLComputeUnits) async throws -> MLModel {
            try Task.checkCancellation()
            let config = MLModelConfiguration()
            config.computeUnits = units
            let model = try await MLModel.load(contentsOf: folder.appendingPathComponent(name), configuration: config)
            try Task.checkCancellation()
            return model
        }
        progress("Loading Parakeet preprocessor…")
        let preprocessor = try await component(ModelNames.ASR.preprocessorFile, units: .cpuOnly)
        progress("Loading quantized Parakeet encoder…")
        let encoder = try await component(ParakeetEncoderPrecision.int8.encoderFileName, units: configuration.computeUnits)
        progress("Loading Parakeet decoder…")
        let decoder = try await component(ModelNames.ASR.decoderFile, units: configuration.computeUnits)
        progress("Loading Parakeet v3 joint decoder…")
        let joint = try await component(ModelNames.ASR.jointV3File, units: configuration.computeUnits)
        return AsrModels(encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
                         configuration: configuration, vocabulary: vocabulary, version: .v3)
    }
}

actor NativeParakeetRecognizer {
    private var manager: AsrManager?
    private let directory: URL
    private let ffmpeg: URL

    init(directory: URL, ffmpeg: URL) {
        self.directory = directory
        self.ffmpeg = ffmpeg
    }

    func prepare(engine: String, model: String, allowDownload: Bool = true,
                 progress: @escaping @Sendable (String) -> Void) async throws {
        guard engine == "Parakeet", model == NativeWorkerRequest.modelID else {
            throw NativeWorkerFailure("Choose the quantized Core ML Parakeet v3 preset for the native worker.")
        }
        await manager?.cleanup()
        manager = nil
        try Task.checkCancellation()
        if !NativeParakeetModels.isComplete(at: directory) {
            guard allowDownload else {
                throw NativeWorkerFailure("The cached quantized Parakeet model is missing or incomplete. Load it in Models to download it.")
            }
            guard directory.lastPathComponent == NativeParakeetModels.cacheFolderName else {
                throw NativeWorkerFailure("The native model download folder must be named \(NativeParakeetModels.cacheFolderName).")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            progress("Downloading quantized Parakeet v3…")
            let downloadProgress = NativeDownloadProgress()
            let downloaded = try await AsrModels.download(to: directory, version: .v3, encoderPrecision: .int8,
                progressHandler: { value in
                    if let percent = downloadProgress.update(value.fractionCompleted) {
                        progress("Downloading quantized Parakeet v3… \(percent)%")
                    }
                })
            guard downloaded.standardizedFileURL == directory.standardizedFileURL else {
                throw NativeWorkerFailure("The native model download returned an unexpected folder.")
            }
        }
        try Task.checkCancellation()
        let models = try await NativeParakeetModels.load(from: directory, progress: progress)
        let next = AsrManager(config: .default)
        try await next.loadModels(models)
        try Task.checkCancellation()
        manager = next
    }

    func transcribe(audio: String, language: String) async throws -> String {
        guard let manager else { throw NativeWorkerFailure("Load the selected speech model first.") }
        let url = try NativeAudioDecoder.validateAudio(audio)
        let decoder = try NativeAudioDecoder(audio: url, executable: ffmpeg)
        defer { decoder.close() }
        var previousTail: [Float] = []
        var text = ""
        while let chunk = try decoder.next() {
            try Task.checkCancellation()
            let samples = previousTail + chunk
            previousTail = Array(chunk.suffix(16_000))
            var state = try TdtDecoderState()
            let result = try await manager.transcribe(samples, decoderState: &state)
            try Task.checkCancellation()
            text = NativeWorkerRequest.merge(text, result.text)
            guard text.count <= 200_000 else { throw NativeWorkerFailure("The transcript exceeded its safe size limit.") }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func unload() async {
        await manager?.cleanup()
        manager = nil
    }
}
