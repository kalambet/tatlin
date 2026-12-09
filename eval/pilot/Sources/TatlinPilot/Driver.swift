import AVFoundation
import FluidAudio
import Foundation
import TatlinKit
import TatlinML

func read<T: Decodable>(_ type: T.Type, _ file: URL) throws -> T {
  try JSONDecoder().decode(type, from: Data(contentsOf: file))
}
func save<T: Encodable>(_ value: T, _ out: URL, _ name: String) throws {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
  try encoder.encode(value).write(to: out.appendingPathComponent(name + ".json"), options: .atomic)
}
struct PilotError: LocalizedError {
  var errorDescription: String?
  init(_ message: String) { errorDescription = message }
}
@main struct Driver {
  static func main() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    if args == ["check-assembly"] {
      try checkAssembly()
      return
    }
    guard args.count == 4 else {
      throw PilotError(
        "usage: TatlinPilot mlx|coreml|turns|replay|baseline|candidate INPUT MODEL-OR-TURNS NEW-OUTPUT"
      )
    }
    let source = URL(fileURLWithPath: args[1])
    let model = URL(fileURLWithPath: args[2])
    let out = URL(fileURLWithPath: args[3])
    try FileManager.default.createDirectory(
      at: out, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    DownloadUtils.enforceOffline = true
    let start = Date()
    switch args[0] {
    case "mlx":
      let engine = ParakeetEngine(modelDirectory: model)
      try await engine.load()
      try save(Date().timeIntervalSince(start), out, "load-seconds")
      let infer = Date()
      let result = try await engine.transcribe(audioURL: source, options: ASROptions())
      try save(Date().timeIntervalSince(infer), out, "inference-seconds")
      try save(result, out, "transcript")
      await engine.unload()
    case "coreml":
      let manager = AsrManager()
      let models = try await AsrModels.load(from: model, version: .v3, encoderPrecision: .int8)
      try await manager.loadModels(models)
      var state = try TdtDecoderState(decoderLayers: AsrModelVersion.v3.decoderLayers)
      try save(Date().timeIntervalSince(start), out, "load-seconds")
      let infer = Date()
      let decode = try await manager.transcribe(source, decoderState: &state, language: nil)
      try save(Date().timeIntervalSince(infer), out, "inference-seconds")
      let audio = try AVAudioFile(forReading: source)
      let duration = Double(audio.length) / audio.processingFormat.sampleRate
      try save(assemble(decode, clipDuration: duration), out, "decode")
    case "turns":
      let engine = FluidDiarizer(modelDirectory: model)
      try await engine.load()
      try save(Date().timeIntervalSince(start), out, "load-seconds")
      let infer = Date()
      let turns = try await engine.diarize(audioURL: source)
      try save(Date().timeIntervalSince(infer), out, "inference-seconds")
      try save(Diarization(turns: turns.turns), out, "turns")
      await engine.unload()
    case "replay":
      let turns = try read(Diarization.self, model)
      let decode = try read(TimedDecode.self, source.appendingPathComponent("coreml/decode.json"))
      let mlx = try read(Transcript.self, source.appendingPathComponent("mlx/transcript.json"))
      let spans = WordAligner.align(transcript: mlx, diarization: turns)
      try save(
        spans.words.flatMap { span in
          span.word.text.split(whereSeparator: \.isWhitespace).map {
            LabeledWord(text: String($0), speaker: span.speaker, start: nil, end: nil)
          }
        }, out, "a1")
      if decode.issues.isEmpty {
        try save(replay(decode.words, turns: turns, coarse: false), out, "a2")
        try save(replay(decode.words, turns: turns, coarse: true), out, "a3")
      }
    case "baseline", "candidate":
      try await notes(source, model: model, candidate: args[0] == "candidate", out: out)
    default: throw PilotError("unknown workload")
    }
  }
}
