// 録音中に入力デバイスが変わって engine が止まったときの通知の門と、その後の分岐。

/// 構成変更の通知は同じ録音に何度も届き、前の録音の分が遅れて届くこともある。
/// 世代が今の録音と一致する最初の 1 回だけ通す。
public struct CaptureInterruption: Sendable {
  private var delivered: RecognitionGeneration?

  public init() {}

  public mutating func decide(
    generation: RecognitionGeneration, current: RecognitionGeneration?
  ) -> Bool {
    guard generation == current, delivered != generation else { return false }
    delivered = generation
    return true
  }
}

/// 録音中にデバイスが変わって engine が止まったときの分岐。
public enum CaptureInterruptionOutcome: Equatable, Sendable {
  /// 録音中。表示中の本文を挿入経路へ渡す。
  case insert(String)
  /// 録音中だが画面にも何も残っていない。貼り付けずに閉じる。
  case giveUp
  /// 準備中。開始を諦める。
  case abortStart
  /// 確定中と待機中は、走っている挿入を邪魔しない。
  case ignore

  public static func decide(
    phase: SettingsPresentationState.Phase, head: String, tentative: String, tail: String
  ) -> Self {
    switch phase {
    case .recording:
      if case .insert(let text) = FinalizeFallback.decide(
        head: head, tentative: tentative, tail: tail) {
        return .insert(text)
      }
      return .giveUp
    case .starting: return .abortStart
    case .finishing, .idle: return .ignore
    }
  }
}
