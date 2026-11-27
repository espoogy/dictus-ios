// DictusApp/Audio/TranscribeAudioIntent.swift
// Self-hosted fork: a Shortcuts action that turns an audio file into text, on the iPhone.
import AppIntents
import AVFoundation
import Foundation

/// "Transcribe with Dictus": input an audio file, output its text.
///
/// Typical shortcut: Record Audio -> Transcribe with Dictus -> Copy to Clipboard.
///
/// WHY no app switch: `openAppWhenRun = false` makes iOS run `perform()` in the Dictus
/// process in the background. The recording is done by the Shortcuts app (it is in the
/// foreground while it records), so Dictus never needs the microphone. Starting the mic
/// from the background is what iOS forbids, and is why the keyboard has to jump.
struct TranscribeAudioIntent: AppIntent {
    static var title: LocalizedStringResource = "Transcribe with Dictus"
    static var description = IntentDescription(
        "Turns a recording into text with your Dictus model. It runs on this iPhone. Nothing is sent anywhere."
    )
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Audio", supportedTypeIdentifiers: ["public.audio"])
    var audio: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Transcribe \(\.$audio) with Dictus")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let samples = try ExternalAudio.samples16kMono(from: audio)
        guard samples.count >= 16000 / 4 else { throw ExternalTranscriptionError.tooShort }
        let text = try await DictationCoordinator.shared.transcribeExternalAudio(samples)
        return .result(value: text)
    }
}

enum ExternalTranscriptionError: Error, CustomLocalizedStringResourceConvertible {
    case unreadableAudio
    case tooShort
    case busy

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unreadableAudio: return "Dictus cannot read this audio file."
        case .tooShort: return "The recording is too short."
        case .busy: return "Dictus is busy with a dictation. Try again in a moment."
        }
    }
}

/// Reads an audio file into the format every Dictus engine takes: 16 kHz, mono, Float32.
enum ExternalAudio {
    static func samples16kMono(from file: IntentFile) throws -> [Float] {
        // Prefer the file on disk. Without one, write the data to a temporary file,
        // because AVAudioFile reads only from a URL.
        if let url = file.fileURL {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return try samples16kMono(from: url)
        }
        let ext = file.filename.split(separator: ".").last.map(String.init) ?? "m4a"
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        try file.data.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try samples16kMono(from: temp)
    }

    static func samples16kMono(from url: URL) throws -> [Float] {
        guard let input = try? AVAudioFile(forReading: url) else {
            throw ExternalTranscriptionError.unreadableAudio
        }
        let sourceFormat = input.processingFormat
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw ExternalTranscriptionError.unreadableAudio
        }

        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(input.length) * 16000 / sourceFormat.sampleRate) + 16000)
        let chunk: AVAudioFrameCount = 16384
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunk),
              let outBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: AVAudioFrameCount(Double(chunk) * 16000 / sourceFormat.sampleRate) + 1024
              ) else {
            throw ExternalTranscriptionError.unreadableAudio
        }

        var reachedEnd = false
        while true {
            outBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, inputStatus in
                if reachedEnd {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: inBuffer, frameCount: chunk)
                } catch {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if inBuffer.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return inBuffer
            }
            if status == .error { throw ExternalTranscriptionError.unreadableAudio }
            if let channel = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
            }
            if status == .endOfStream { break }
        }
        return samples
    }
}
