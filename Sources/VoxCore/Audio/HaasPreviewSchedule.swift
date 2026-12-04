public struct HaasPreviewSchedule: Sendable {
  private var lastStartMilliseconds: Double

  public init(startMilliseconds: Double) {
    lastStartMilliseconds = startMilliseconds
  }

  public mutating func beginUpdate(at milliseconds: Double, hasPreview: Bool, force: Bool = false) -> Bool {
    let interval = hasPreview ? 500.0 : 200.0
    guard force || milliseconds - lastStartMilliseconds >= interval else { return false }
    lastStartMilliseconds = milliseconds
    return true
  }

  /// 推論が更新周期以上かかったときは完了時刻を起点にし、間断ない連続推論を防ぐ。
  public mutating func finishUpdate(at milliseconds: Double, hasPreview: Bool) {
    let interval = hasPreview ? 500.0 : 200.0
    if milliseconds - lastStartMilliseconds >= interval {
      lastStartMilliseconds = milliseconds
    }
  }
}
