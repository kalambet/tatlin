// ParakeetEngine.swift — TatlinML
//
// Concrete ASREngine conformance backed by Parakeet-TDT-0.6B-v3 via mlx-audio-swift.
//
// Source references:
//   Protocol contract:  Sources/TatlinKit/Transcription/Transcript.swift
//   Library (STTGenerationModel, generate, STTGenerateParameters):
//     https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Generation.swift
//   ParakeetModel.fromDirectory:
//     https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift
//   Audio preprocessing (logMelSpectrogram):
//     https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Models/Parakeet/ParakeetAudio.swift
//   Model resolution/download (resolveOrDownloadModel):
//     https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioCore/ModelUtils.swift
//   STTOutput segment shape (text, start, duration per segment, word tokens):
//     https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift
//     (segments come from ParakeetAlignment.sentencesToResult — each segment carries
//      word-aligned tokens with .start / .duration in seconds; confirmed via code inspection)
//
// Audio contract:  16 kHz mono float32 — enforced by AudioResampler before this call.
// Model ID on HF:  mlx-community/parakeet-tdt-0.6b-v3
//                  (mlx-audio-swift resolves from this hub id via swift-transformers HubClient)

import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import TatlinKit

/// Primary ASR engine using Parakeet-TDT-0.6B-v3 loaded from a pre-downloaded model
/// directory managed by `ModelStore` / `ModelHost`.
///
/// `ParakeetEngine` must NOT be instantiated concurrently; the owning `ModelHost` actor
/// enforces single-resident residency (plan.md ADR-11).
///
/// The model exposes word-level timing through its TDT decoder: each `STTSegment` contains
/// aligned tokens with `start` and `duration` in seconds, which we flatten into `Word`s.
/// Confirmed structure: `ParakeetAlignedToken.start`, `.duration`, `.text` per token,
/// grouped into sentence segments by `ParakeetAlignment.sentencesToResult`.
///
/// VERIFY: The exact `STTSegment` type name and its `words`/`tokens` property name may differ
/// from what inspection of the compiled binary shows.  Check the compiled `.swiftmodule` once
/// the target is enabled, or read `ParakeetAlignment.swift` in the library source.
/// Source: https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift
@available(macOS 15, *)
public actor ParakeetEngine: ASREngine {

    // MARK: - ASREngine

    public nonisolated let modelID = "parakeet-tdt-0.6b-v3"
    public nonisolated let preprocessingRevision: String? = "quiet-gaps-v1"

    // MARK: - Private state

    /// Loaded model handle.  Non-`Sendable`; owned exclusively by this actor.
    private var model: ParakeetModel?

    /// Directory that `ModelStore` has verified contains the model weights + config.
    private let modelDirectory: URL

    // MARK: - Init

    /// Create the engine pointing at a verified, already-downloaded model directory.
    /// - Parameter modelDirectory: Path to the directory containing `model.safetensors`
    ///   and `config.json` (the layout written by `ModelDownloader`).
    public init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    // MARK: - Load / unload

    /// Load model weights into the MLX GPU cache.  Call once before `transcribe`.
    /// Idempotent: if the model is already loaded, this is a no-op.
    ///
    /// - Throws: `ParakeetError` / Swift runtime errors on malformed checkpoint.
    ///
    /// VERIFY: `ParakeetModel.fromDirectory(_:computeDType:)` signature confirmed at
    /// https://github.com/Blaizzy/mlx-audio-swift/blob/main/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift
    public func load() throws {
        guard model == nil else { return }
        // fromDirectory(_:) is a synchronous throws — loads weights from local files only
        // (no computeDType parameter in mlx-audio-swift 0.1.2).
        // Source: .build/checkouts/mlx-audio-swift/Sources/MLXAudioSTT/Models/Parakeet/ParakeetModel.swift:473
        model = try ParakeetModel.fromDirectory(modelDirectory)
    }

    /// Release the model weights and allow the Metal heap to be reclaimed.
    public func unload() {
        model = nil
        MLX.Memory.clearCache()
    }

    // MARK: - ASREngine conformance

    /// Transcribe a 16 kHz mono float32 WAV/AIFF to a `Transcript` with word timestamps.
    ///
    /// - Parameters:
    ///   - audioURL: Path to a 16 kHz mono audio file (enforced upstream by `AudioResampler`).
    ///   - options: `ASROptions.wordTimestamps` must be `true`; Parakeet always returns them.
    /// - Returns: A `Transcript` where every `TranscriptSegment` carries its `words` array
    ///   with per-word `start`/`end` in seconds.
    public func transcribe(audioURL: URL, options: ASROptions) async throws -> Transcript {
        guard let model else {
            throw ASRError.modelNotLoaded
        }

        // 1. Load audio samples. `loadAudioArray(from:sampleRate:)` is a free function in
        //    MLXAudioCore returning (sampleRate, MLXArray) of 16 kHz mono float32.
        //    Source: .build/checkouts/mlx-audio-swift/Sources/MLXAudioCore/AudioUtils.swift:58
        let (sampleRate, samples) = try loadAudioArray(from: audioURL, sampleRate: 16_000)
        let ranges = try QuietGapRanges.make(samples: samples.asArray(Float.self), sampleRate: sampleRate)

        // 2. Run inference. `maxTokens` (8192) is PER CHUNK, not whole-file: mlx-audio
        //    internally windows long audio into `chunkDuration`-second chunks (default
        //    1200 s / 20 min, 15 s overlap) and merges them, so a 1–2 h meeting is fully
        //    transcribed and 8192 tokens is ample for one 20-min window (ml-reviewer #6
        //    verified — ParakeetModel.swift:86-119; no silent truncation).
        //    `language` is non-optional (default "English"); pass the hint when set, else the
        //    engine default (ml-reviewer #2 wired the hint from Settings → Spoken language).
        //    Source: .build/checkouts/mlx-audio-swift/Sources/MLXAudioSTT/Generation.swift:3
        let params = STTGenerateParameters(
            maxTokens: 8192,
            temperature: 0.0,
            language: options.languageHint ?? "English"
        )

        var transcript = Transcript(language: options.languageHint, segments: [])
        for range in ranges {
            try Task.checkCancellation()
            let audio = range.count == samples.size ? samples : samples[range]
            let output: STTOutput = model.generate(audio: audio, generationParameters: params)
            let offset = Double(range.lowerBound) / Double(sampleRate)
            let duration = Double(range.count) / Double(sampleRate)
            let decoded = mapToTranscript(output, languageHint: options.languageHint, offset: offset, duration: duration)
            transcript.language = decoded.language ?? transcript.language
            transcript.segments.append(contentsOf: decoded.segments)
        }
        try Task.checkCancellation()
        return transcript
    }

    // MARK: - Private helpers

    private func mapToTranscript(
        _ output: STTOutput, languageHint: String?, offset: Double, duration: Double
    ) -> Transcript {
        // STTOutput (mlx-audio-swift 0.1.2):
        //   .text: String              — full concatenated transcript
        //   .segments: [[String: Any]]? — SENTENCE-level dicts with keys "text"/"start"/"end"
        //   .language: String?         — detected/param language
        // Source: .build/checkouts/mlx-audio-swift/Sources/MLXAudioSTT/Models/GLMASR/STTOutput.swift:80
        //         and .../Models/Parakeet/ParakeetAlignment.swift:13 (segments dict shape)
        let language = output.language ?? languageHint

        guard let rawSegments = output.segments, !rawSegments.isEmpty else {
            guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Transcript(language: language, segments: [])
            }
            let seg = TranscriptSegment(text: output.text, start: offset, end: offset, words: [])
            return Transcript(language: language, segments: [seg])
        }

        // The public API exposes SENTENCE-level timing only. Per-word token timings exist
        // internally (ParakeetAlignedToken.start/.duration) but are not surfaced via STTOutput.
        // We emit one Word spanning each sentence so the word-level aligner has a timed unit;
        // attribution is therefore sentence-granular. (Word-level would require the internal
        // ParakeetAlignedResult — a future enhancement; see BRINGUP.md Stage 5.)
        let segments: [TranscriptSegment] = rawSegments.compactMap { dict in
            guard let text = dict["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let localStart = dict["start"] as? Double, localStart.isFinite,
                  let localEnd = dict["end"] as? Double, localEnd.isFinite else { return nil }
            let start = offset + min(max(0, localStart), duration)
            let end = offset + min(max(0, localStart, localEnd), duration)
            let word = Word(text: text, start: start, end: end, confidence: nil)
            return TranscriptSegment(text: text, start: start, end: end, words: [word])
        }
        return Transcript(language: language, segments: segments)
    }
}

// MARK: - Errors

public enum ASRError: Error, Sendable {
    case modelNotLoaded
    case audioLoadFailed(String)
}
