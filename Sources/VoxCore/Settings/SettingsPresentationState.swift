/// Window presentation decisions kept independent of AppKit and audio resources.
public struct SettingsPresentationState: Sendable {
  private var phase = SessionPhase.idle
  private var pendingShow = false

  public init() {}

  public mutating func requestShow() -> Bool {
    guard phase != .finishing else {
      pendingShow = true
      return false
    }
    return true
  }

  public mutating func transition(to phase: SessionPhase) -> Bool {
    self.phase = phase
    guard phase == .idle, pendingShow else { return false }
    pendingShow = false
    return true
  }

  public func shouldFocusHudAfterClosing(textEntryEnabled: Bool) -> Bool {
    textEntryEnabled && (phase == .starting || phase == .recording)
  }
}
