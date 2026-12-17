import Foundation
import MLX

/// `VectaMLX --parakeet-speech <model directory> [event file]`, request JSON on stdin.
///
/// Recognizes a whole recording with NVIDIA Parakeet TDT 0.6B v3 in bounded windows
/// and writes the exact same resumable speech checkpoint used by GigaAM and Whisper,
/// so SpeakerKit diarization, voice profiles, summaries and API work identically.
enum ParakeetSpeech {
    static func run() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3, arguments[1] == "--parakeet-speech" else { throw GigaAMSpeech.Failure.invalidInput }
        let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let events = arguments.count > 3 && !arguments[3].isEmpty ? URL(fileURLWithPath: arguments[3]) : nil
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count < 64_000,
              let input = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              input["mode"] as? String == "parakeet_speech",
              let audioPath = input["audio"] as? String, let checkpointPath = input["checkpoint"] as? String,
              let digest = input["digest"] as? String, digest.count == 64,
              let version = (input["checkpoint_version"] as? NSNumber)?.intValue,
              let policy = input["decoding_policy"] as? String,
              let chunk = (input["chunk_seconds"] as? NSNumber)?.doubleValue,
              let overlap = (input["overlap_seconds"] as? NSNumber)?.doubleValue else {
            throw GigaAMSpeech.Failure.invalidInput
        }
        let outputLanguage = input["output_language"] as? String
        let audio = URL(fileURLWithPath: audioPath)
        let checkpointURL = URL(fileURLWithPath: checkpointPath)
        let values = try audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw GigaAMSpeech.Failure.invalidInput }
        let total = try GigaAMSpeech.duration(audio)
        let windows = try GigaAMSpeech.windows(duration: total, chunk: chunk, overlap: overlap)

        func privateWrite(_ bytes: Data, _ url: URL) throws {
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        func event(_ phase: String, _ done: Int, _ count: Int, _ load: Double? = nil) {
            guard let events else { return }
            var value: [String: Any] = ["phase": phase, "completed": done, "total": count, "generatedTokens": 0]
            if let load { value["modelLoadSeconds"] = load }
            if let bytes = try? JSONSerialization.data(withJSONObject: value) { try? privateWrite(bytes, events) }
        }

        var completed = 0
        var seconds = 0.0
        var words: [GigaAMSpeech.GlobalWord] = []
        var unaligned: [GigaAMSpeech.UnalignedWord] = []
        let checkpointValues = try? checkpointURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        if checkpointValues?.isRegularFile == true, checkpointValues?.isSymbolicLink != true, (checkpointValues?.fileSize ?? 0) < 32_000_000,
           let saved = try? JSONDecoder().decode(GigaAMSpeech.Checkpoint.self, from: Data(contentsOf: checkpointURL)),
           saved.digest == digest, saved.duration == total, saved.version == version,
           saved.decodingPolicy == policy, saved.outputLanguage == outputLanguage,
           (0...windows.count).contains(saved.completed), saved.seconds.isFinite, saved.seconds >= 0 {
            completed = saved.completed; seconds = saved.seconds; words = saved.words; unaligned = saved.unaligned
        }

        if completed < windows.count {
            Memory.cacheLimit = 128 * 1024 * 1024
            Memory.memoryLimit = min(4 * 1024 * 1024 * 1024, Int(Double(ProcessInfo.processInfo.physicalMemory) * 0.5))
            event("loading", 0, windows.count)
            let loadStart = Date()
            let model = try ParakeetModel(directory: directory)
            let load = Date().timeIntervalSince(loadStart)
            event("recognition", completed, windows.count, load)
            for window in windows.dropFirst(completed) {
                try Task.checkCancellation()
                let (recognized, length, elapsed): ([ParakeetWord], Double, Double) = try autoreleasepool {
                    let samples = try GigaAMSpeech.readWindow(audio, start: window.start, end: window.end)
                    let started = Date()
                    let recognizedWords = try model.transcribe(samples)
                    let dt = Date().timeIntervalSince(started)
                    return (recognizedWords, Double(samples.count) / 16000, dt)
                }
                seconds += elapsed
                for word in recognized {
                    guard word.start.isFinite, word.end.isFinite, word.start >= 0, word.end >= word.start, word.start < length else {
                        unaligned.append(GigaAMSpeech.UnalignedWord(chunk: window.index, start: word.start.isFinite ? word.start : -1, end: word.end.isFinite ? word.end : -1, text: word.text))
                        continue
                    }
                    let a = window.start + word.start
                    let b = min(window.end, min(total, window.start + word.end))
                    guard (a + b) / 2 >= window.coreStart, (a + b) / 2 < window.coreEnd, b >= a else { continue }
                    words.append(GigaAMSpeech.GlobalWord(
                        start: a, end: b, text: word.text, chunk: window.index, globalID: nil, candidates: [],
                        uncertainty: "global diarization pending", matchConfidence: nil, userConfirmation: nil
                    ))
                }
                completed = window.index + 1
                try privateWrite(JSONEncoder().encode(GigaAMSpeech.Checkpoint(
                    version: version, digest: digest, duration: total, completed: completed,
                    seconds: seconds, words: words, unaligned: unaligned,
                    outputLanguage: outputLanguage, decodingPolicy: policy
                )), checkpointURL)
                event("recognition", completed, windows.count, load)
                Memory.clearCache()
            }
        } else {
            event("recognition", completed, windows.count)
        }
        let summary: [String: Any] = ["engine": "parakeet", "windows": windows.count, "words": words.count, "seconds": seconds]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: summary))
    }
}
