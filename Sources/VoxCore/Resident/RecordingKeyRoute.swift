// 録音キーの出来事を、録音の段階に応じた操作へ振り分ける。
// 同じ録音を二度確定しないことは、確定を `.recording` からだけ選ぶことで保つ。

/// 録音キーで起きた出来事。ほかのアプリからの確定（ADR-022）はトグルとして渡す。
public enum RecordingKeyEvent: Equatable, Sendable {
  case toggle
  /// ADR-037。押している間だけ録音するキーを押し続けた / 離した。
  case holdBegan
  case holdEnded
  case escape
}

public enum RecordingKeyAction: Equatable, Sendable {
  case begin(finishesOnRelease: Bool)
  case finish
  case cancelStart
  case discard
  case cancelAutoEnter
  case ignore
}

public enum RecordingKeyRoute {
  /// `finishesOnRelease` と `listeningSince` は進行中の録音の値（録音がなければ false と nil）。
  public static func action(
    for event: RecordingKeyEvent, at time: Double, phase: SessionPhase,
    finishesOnRelease: Bool, listeningSince: Double?
  ) -> RecordingKeyAction {
    switch event {
    case .toggle: toggle(phase: phase)
    case .holdBegan:
      // トグルで始めた録音の途中で押しても、その録音の終わり方は変えない。
      phase == .idle ? .begin(finishesOnRelease: true) : .ignore
    case .holdEnded:
      release(at: time, phase: phase, finishesOnRelease: finishesOnRelease, listeningSince: listeningSince)
    case .escape: escape(phase: phase)
    }
  }

  private static func toggle(phase: SessionPhase) -> RecordingKeyAction {
    switch phase {
    case .idle: .begin(finishesOnRelease: false)
    case .recording: .finish
    case .starting, .finishing: .ignore
    }
  }

  /// マイクが聞き始める前に離した回は、確定しても本文が空なので取り消す。処理の順ではなく時刻で決める。
  private static func release(
    at time: Double, phase: SessionPhase, finishesOnRelease: Bool, listeningSince: Double?
  ) -> RecordingKeyAction {
    guard finishesOnRelease, phase == .starting || phase == .recording else { return .ignore }
    if let listeningSince, time >= listeningSince { return toggle(phase: phase) }
    return escape(phase: phase)
  }

  private static func escape(phase: SessionPhase) -> RecordingKeyAction {
    switch phase {
    case .starting: .cancelStart
    // esc は破棄 1 回のみ（R14 改訂で「編集モードを抜ける」は廃止）。
    case .recording: .discard
    case .finishing: .cancelAutoEnter
    case .idle: .ignore
    }
  }
}
