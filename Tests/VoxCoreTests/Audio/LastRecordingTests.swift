import Foundation
import Testing
import VoxCore

@Test("再認識用の音声は60秒まで保持し、超過後は末尾も残さない")
func replayAudioLimit() throws {
  var audio = ReplayAudio()
  #expect(audio.pcm == nil)
  let second = Data(repeating: 1, count: 32_000)
  for _ in 0..<60 { audio.append(second) }
  #expect(audio.pcm?.count == 1_920_000)
  audio.append(Data([0, 0]))
  audio.append(second)
  let recording = LastRecording(text: "編集後", engine: .haas, audio: audio)
  #expect(recording.text == "編集後")
  #expect(recording.pcm == nil && recording.alternatives.isEmpty)
}

@Test("再認識が成功したときだけ本文と候補を更新し、音声は維持する", arguments: SpeechEngine.allCases)
func replayAlternatives(engine: SpeechEngine) throws {
  var audio = ReplayAudio()
  audio.append(Data([1, 2]))
  audio.append(Data([3, 4]))
  let original = LastRecording(text: "初回", engine: engine, audio: audio)
  #expect(original.alternatives == SpeechEngine.allCases.filter { $0 != engine })
  let next = try #require(original.alternatives.first)
  #expect(original.replacing(text: "空", engine: engine) == nil)
  #expect(original.replacing(text: " \n", engine: next) == nil)
  let updated = try #require(original.replacing(text: "再認識", engine: next))
  #expect(updated.text == "再認識" && updated.engine == next)
  #expect(updated.pcm == Data([1, 2, 3, 4]))
  #expect(updated.alternatives.contains(engine) && !updated.alternatives.contains(next))
}
