import Foundation

/// 16 kHz、モノラル、Int16。欠落した音声を録音全体として再認識しない。
package struct ReplayAudio: Sendable {
  package static let maximumBytes = 60 * HaasAudioWindow.sampleRate * MemoryLayout<Int16>.size
  private var data: Data? = Data()
  package var isDiscarded: Bool { data == nil }
  package var pcm: Data? { data?.isEmpty == false ? data : nil }

  package init() {}

  package mutating func append(_ bytes: some Collection<UInt8>) {
    guard let count = data?.count else { return }
    guard bytes.count.isMultiple(of: 2), bytes.count <= Self.maximumBytes - count else {
      discard()
      return
    }
    data?.append(contentsOf: bytes)
  }

  package mutating func discard() { data = nil }
}

package struct LastRecording: Sendable {
  package private(set) var text: String
  package private(set) var engine: SpeechEngine
  package let pcm: Data?

  package init(text: String, engine: SpeechEngine, audio: ReplayAudio) {
    self.text = text
    self.engine = engine
    pcm = audio.pcm
  }

  package var alternatives: [SpeechEngine] {
    pcm == nil ? [] : SpeechEngine.allCases.filter { $0 != engine }
  }

  package func replacing(text: String, engine: SpeechEngine) -> Self? {
    guard alternatives.contains(engine), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    var next = self
    next.text = text
    next.engine = engine
    return next
  }
}
