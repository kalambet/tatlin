import Foundation
import MLXLLM
import MLXLMCommon
import TatlinKit
import TatlinML

struct NoteFixture: Codable {
  var transcript: String
  var roster: [String]
  var language: String
  var priorContext: String?
}
struct PromptTurn: Codable {
  let role: String
  let content: String
}
struct Attempt: Codable {
  let messages: [PromptTurn]
  let answer: String
  let problems: [String]
  let stop: String
  let tokens: Int?
}
struct NoteResult: Codable {
  let attempts: [Attempt]
  let selected: Int
  let notes: MeetingNotes
}
func notes(_ file: URL, model: URL, candidate: Bool, out: URL) async throws {
  let fixture = try read(NoteFixture.self, file)
  let language = SummaryPrompt.OutputLanguage.pinned(fixture.language)
  let messages = SummaryPrompt.map(
    transcriptBody: fixture.transcript,
    roster: fixture.roster.map { Attendee(name: $0) }, language: language,
    series: fixture.priorContext)
  let params = LLMParameters()
  let baseline = QwenSummarizer(modelDirectory: model)
  let clock = Date()
  let container: ModelContainer?
  if candidate {
    container = try await LLMModelFactory.shared.loadContainer(
      configuration: ModelConfiguration(directory: model))
  } else {
    try await baseline.load()
    container = nil
  }
  try save(Date().timeIntervalSince(clock), out, "load-seconds")
  let started = Date()
  func attempt(_ turns: [LLMMessage]) async throws -> Attempt {
    var answer = ""
    var stop = "unknown"
    var tokens: Int?
    if let container {
      let system = turns.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
      let user = turns.filter { $0.role != .system }.map(\.content).joined(separator: "\n\n")
      let rendered = try await container.prepare(
        input: UserInput(
          chat: [.system(system), .user(user)], additionalContext: ["enable_thinking": false]))
      let prefix = await container.decode(tokens: rendered.text.tokens.asArray(Int.self))
      guard prefix.suffix(128).contains("</think>") else {
        throw PilotError("Candidate template did not close its thinking block before generation")
      }
      let session = ChatSession(
        container, instructions: system,
        generateParameters: GenerateParameters(
          maxTokens: params.maxTokens,
          temperature: Float(params.temperature), topP: Float(params.topP)),
        additionalContext: ["enable_thinking": false])
      for try await part in session.streamDetails(to: user, images: [], videos: []) {
        switch part {
        case .chunk(let text): answer += text
        case .info(let info):
          stop = String(describing: info.stopReason)
          tokens = info.generationTokenCount
        case .toolCall: throw PilotError("Unexpected tool call in meeting notes")
        }
      }
    } else {
      answer = try await baseline.complete(messages: turns, parameters: params)
    }
    return Attempt(
      messages: turns.map { PromptTurn(role: $0.role.rawValue, content: $0.content) },
      answer: answer, problems: NotesParser.validate(answer), stop: stop, tokens: tokens)
  }
  var attempts = [try await attempt(messages)]
  if !attempts[0].problems.isEmpty {
    attempts.append(
      try await attempt(
        SummaryPrompt.repair(
          previousOutput: attempts[0].answer,
          problems: attempts[0].problems, language: language)))
  }
  let selected = attempts.last?.problems.isEmpty == true ? attempts.count - 1 : 0
  try save(Date().timeIntervalSince(started), out, "inference-seconds")
  try save(
    NoteResult(
      attempts: attempts, selected: selected,
      notes: NotesParser.parse(attempts[selected].answer, language: fixture.language)), out, "notes"
  )
  await baseline.unload()
}
