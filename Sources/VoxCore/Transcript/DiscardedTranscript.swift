import Foundation

public struct DiscardedTranscript: Sendable {
  public private(set) var text: String?

  public init() {}

  public mutating func remember(_ text: String) {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    self.text = text
  }
}
