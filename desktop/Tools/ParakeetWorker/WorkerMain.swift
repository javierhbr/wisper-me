import Foundation
import Darwin

@main
struct WisprParakeetWorkerMain {
    static func main() async {
        do {
            let writer = try NativeProtocolWriter()
            let pid = getpid()
            if getpgrp() != pid {
                guard setsid() >= 0 else { throw NativeWorkerFailure("The native worker could not establish its owned process group.") }
            }
            guard getpgrp() == pid else { throw NativeWorkerFailure("The native worker process group is invalid.") }
            try writer.send(["event": "ready", "pid": Int(pid), "process_group": Int(getpgrp())])
            let environment = ProcessInfo.processInfo.environment
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("wisprM")
            let directory = URL(fileURLWithPath: environment["WISPRM_COREML_MODELS_DIR"]
                ?? support.appendingPathComponent("Models").appendingPathComponent(NativeParakeetModels.cacheFolderName).path)
            let ffmpeg = URL(fileURLWithPath: environment["WISPRM_FFMPEG"] ?? support.appendingPathComponent("runtime/bin/ffmpeg").path)
            let recognizer = NativeParakeetRecognizer(directory: directory, ffmpeg: ffmpeg)
            var buffer = NativeRequestBuffer()
            var eof = false
            while true {
                if let line = buffer.nextLine(atEOF: eof) {
                    if line.allSatisfy({ [UInt8(9), 13, 32].contains($0) }) { continue }
                    var id = "invalid"
                    do {
                        // Recover a valid correlation ID even when another request field is malformed.
                        if let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                           let candidate = value["id"] as? String, candidate.utf8.count <= 128 { id = candidate }
                        let request = try NativeWorkerRequest.decode(line)
                        if request["op"] as? String == "quit" { break }
                        id = request["id"] as? String ?? id
                        switch request["op"] as? String {
                        case "ping":
                            try writer.send(["id": id, "ok": true])
                        case "prepare":
                            let requestID = id
                            let allowDownload = try NativeWorkerRequest.allowDownload(request["allow_download"])
                            try await recognizer.prepare(engine: request["engine"] as? String ?? "",
                                model: request["model"] as? String ?? "", allowDownload: allowDownload, progress: { message in
                                    try? writer.send(["id": requestID, "event": "progress", "message": message])
                                })
                            try writer.send(["id": id, "ok": true, "engine": "Parakeet", "model": NativeWorkerRequest.modelID])
                        case "transcribe":
                            guard let audio = request["audio"] as? String else { throw NativeWorkerFailure("Choose an existing local audio file.") }
                            let language = try NativeWorkerRequest.language(request["language"])
                            let text = try await recognizer.transcribe(audio: audio, language: language)
                            try writer.send(["id": id, "ok": true, "text": text, "language": language])
                        default:
                            throw NativeWorkerFailure("The native worker received an unsupported operation.")
                        }
                    } catch {
                        // Model/decoder errors never log the request, transcript, or audio path.
                        try writer.send(["id": id, "ok": false, "error": safeMessage(error)])
                    }
                } else if eof {
                    break
                } else {
                    // FileHandle.read(upToCount:) may wait for the requested count
                    // on a persistent pipe. One POSIX read returns available bytes.
                    var bytes = [UInt8](repeating: 0, count: 8_192)
                    let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw NativeWorkerFailure("The native worker could not read its request input.") }
                    eof = count == 0
                    try buffer.append(Data(bytes.prefix(count)))
                }
            }
            await recognizer.unload()
        } catch {
            // Fatal protocol failures are deliberately generic; the parent detects worker exit.
            try? FileHandle.standardError.write(contentsOf: Data("The native speech worker stopped.\n".utf8))
            exit(1)
        }
    }

    private static func safeMessage(_ error: Error) -> String {
        if let failure = error as? NativeWorkerFailure { return failure.message }
        if error is CancellationError { return "Local processing was cancelled." }
        return "Native Parakeet processing failed. Check the cached model and local audio decoder, then load the model again."
    }
}
