import Testing
import VoxCore

@Suite("Resident: 録音キーの振り分け")
struct RecordingKeyRouteTests {
  private let phases: [SessionPhase] = [.idle, .starting, .recording, .finishing]

  private func action(
    _ event: RecordingKeyEvent, _ phase: SessionPhase, at time: Double = 1_000,
    finishesOnRelease: Bool = false, listeningSince: Double? = nil
  ) -> RecordingKeyAction {
    RecordingKeyRoute.action(
      for: event, at: time, phase: phase, finishesOnRelease: finishesOnRelease, listeningSince: listeningSince)
  }

  @Test("トグル・長押し・Escは段階ごとに1つの操作になる")
  func table() {
    let expected: [(RecordingKeyEvent, [RecordingKeyAction])] = [
      (.toggle, [.begin(finishesOnRelease: false), .ignore, .finish, .ignore]),
      (.holdBegan, [.begin(finishesOnRelease: true), .ignore, .ignore, .ignore]),
      (.escape, [.ignore, .cancelStart, .discard, .cancelAutoEnter])
    ]
    for (event, actions) in expected {
      for (phase, wanted) in zip(phases, actions) {
        #expect(action(event, phase) == wanted, "event=\(event) phase=\(phase)")
      }
    }
  }

  @Test("離したら、聞き始めた後なら確定し、前なら取り消す。長押しで始めていない録音は変えない")
  func release() {
    #expect(action(.holdEnded, .recording, at: 2_000, finishesOnRelease: true, listeningSince: 1_500) == .finish)
    #expect(action(.holdEnded, .recording, at: 1_500, finishesOnRelease: true, listeningSince: 1_500) == .finish)
    #expect(
      action(.holdEnded, .recording, at: 1_400, finishesOnRelease: true, listeningSince: 1_500) == .discard,
      "聞き始める前の押下の解放で空の本文を確定した")
    #expect(action(.holdEnded, .starting, finishesOnRelease: true) == .cancelStart)
    for phase in phases {
      #expect(
        action(.holdEnded, phase, at: 2_000, listeningSince: 1_500) == .ignore,
        "トグルで始めた録音を解放で終えた phase=\(phase)")
    }
    for phase in [SessionPhase.idle, .finishing] {
      #expect(
        action(.holdEnded, phase, at: 2_000, finishesOnRelease: true, listeningSince: 1_500) == .ignore,
        "確定中・待機中の解放で操作した phase=\(phase)")
    }
  }

  @Test("確定は録音中からだけ選ぶ。どの出来事も確定中の録音を二度確定しない")
  func finishOnlyFromRecording() {
    let events: [RecordingKeyEvent] = [.toggle, .holdBegan, .holdEnded, .escape]
    for event in events {
      for phase in phases {
        for finishesOnRelease in [false, true] {
          for since in [nil, 0.0, 5_000.0] {
            let result = action(event, phase, finishesOnRelease: finishesOnRelease, listeningSince: since)
            if result == .finish {
              #expect(phase == .recording, "event=\(event) phase=\(phase) で確定した")
            }
          }
        }
      }
    }
  }
}
