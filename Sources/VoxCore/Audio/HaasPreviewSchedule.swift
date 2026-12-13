public struct HaasPreviewSchedule: Sendable {
  private var lastStartMilliseconds: Double
  private var speechEnded = false

  public init(startMilliseconds: Double) {
    lastStartMilliseconds = startMilliseconds
  }

  public mutating func beginUpdate(at milliseconds: Double, hasPreview: Bool, force: Bool = false) -> Bool {
    guard force || milliseconds - lastStartMilliseconds >= interval(hasPreview: hasPreview) else { return false }
    lastStartMilliseconds = milliseconds
    return true
  }

  /// 推論が更新周期以上かかったときは完了時刻を起点にし、間断ない連続推論を防ぐ。
  public mutating func finishUpdate(at milliseconds: Double, hasPreview: Bool, speechEnded: Bool = false) {
    self.speechEnded = speechEnded
    if milliseconds - lastStartMilliseconds >= interval(hasPreview: hasPreview) {
      lastStartMilliseconds = milliseconds
    }
  }

  private func interval(hasPreview: Bool) -> Double {
    hasPreview && !speechEnded ? 500 : 200
  }
}
