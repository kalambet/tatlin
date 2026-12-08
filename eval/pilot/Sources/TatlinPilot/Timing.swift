import FluidAudio
import Foundation
import TatlinKit

struct TimedDecode: Codable {
  let text: String
  let tokens: [TokenTiming]
  let words: [Word]
  let issues: [String]
}

func assemble(_ result: ASRResult, clipDuration: Double) -> TimedDecode {
  let tokens = result.tokenTimings ?? []
  var pieces: [[TokenTiming]] = []
  for token in tokens where !token.token.isEmpty {
    if pieces.isEmpty || token.token.first?.isWhitespace == true {
      pieces.append([])
    }
    pieces[pieces.count - 1].append(token)
  }
  var issues: [String] = []
  var words: [Word] = []
  for group in pieces {
    let surface = group.map(\.token).joined().trimmingCharacters(in: .whitespaces)
    guard !surface.isEmpty else { continue }
    let lexical = group.filter { $0.token.contains { $0.isLetter || $0.isNumber } }
    guard let first = lexical.first, let last = lexical.last else {
      if !words.isEmpty { words[words.count - 1].text += surface }
      continue
    }
    if lexical.contains(where: {
      !$0.startTime.isFinite || !$0.endTime.isFinite || $0.startTime < 0
        || $0.endTime < $0.startTime || $0.endTime > clipDuration
    }) || last.endTime <= first.startTime || first.startTime < (words.last?.start ?? 0) {
      issues.append("invalid bounds for word \(words.count)")
    }
    words.append(Word(text: surface, start: first.startTime, end: last.endTime))
  }
  func compact(_ text: String) -> String { text.filter { !$0.isWhitespace } }
  if compact(words.map(\.text).joined()) != compact(result.text) {
    issues.append("token surfaces differ from decoded text")
  }
  return TimedDecode(text: result.text, tokens: tokens, words: words, issues: issues)
}

struct LabeledWord: Codable {
  var text: String
  var speaker: String
  var start: Double?
  var end: Double?
}

func checkAssembly() throws {
  func piece(_ text: String, _ start: Double, _ end: Double) -> TokenTiming {
    TokenTiming(token: text, tokenId: 1, startTime: start, endTime: end, confidence: 1)
  }
  let raw = ASRResult(
    text: "Ёлка jetzt.", confidence: 1, duration: 0, processingTime: 0,
    tokenTimings: [
      piece(" Ёл", 0.1, 0.2), piece("ка", 0.2, 0.3),
      piece(" jetzt", 0.4, 0.6), piece(".", 0.7, 0.8),
    ])
  let output = assemble(raw, clipDuration: 1)
  guard output.issues.isEmpty, output.words.map(\.text) == ["Ёлка", "jetzt."],
    output.words.map(\.end) == [0.3, 0.6],
    !assemble(raw, clipDuration: 0.5).issues.isEmpty
  else {
    throw PilotError("Lexical timing assembly regression")
  }
}

func replay(_ words: [Word], turns: Diarization, coarse: Bool) -> [LabeledWord] {
  var groups: [[Word]] = []
  var group: [Word] = []
  for word in words {
    group.append(word)
    let tail = word.text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'»”)]"))
    if !coarse || tail.last.map({ ".!?…".contains($0) }) == true {
      groups.append(group)
      group = []
    }
  }
  if !group.isEmpty { groups.append(group) }
  return groups.flatMap { group -> [LabeledWord] in
    guard let first = group.first, let end = group.map(\.end).max() else { return [] }
    let span = Word(
      text: group.map(\.text).joined(separator: " "),
      start: first.start, end: end)
    let transcript = Transcript(segments: [
      TranscriptSegment(text: span.text, start: span.start, end: span.end, words: [span])
    ])
    let speaker = WordAligner.align(transcript: transcript, diarization: turns).words[0].speaker
    return group.map {
      LabeledWord(
        text: $0.text, speaker: speaker,
        start: coarse ? nil : $0.start, end: coarse ? nil : $0.end)
    }
  }
}
