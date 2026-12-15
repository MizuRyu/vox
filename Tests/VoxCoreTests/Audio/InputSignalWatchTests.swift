// 受信機の接続表示が残ったまま入力が全ゼロになり、やがて止まる事象の再現。
// 機器の一覧と既定入力は固定のまま、バッファの到着と中身だけを合成する。

import Testing
import VoxCore

@Suite("Audio: 受信機だけ残る無音")
struct InputSignalWatchTests {
  /// 48kHz・512フレームの AUHAL が渡す間隔に近い。
  private let period = 10.0
  private let voice = 0.05
  /// 16bit の1LSB。静かな部屋で A/D 変換の雑音だけが残る機器に相当する。
  private let quietRoom = 1.0 / 32_768

  private struct Phase {
    let until: Double
    let level: Double?  // nil はバッファが届かない
  }

  /// 各時刻の判定を返す。判定は HUD の更新と同じく、バッファの合間にも読む。
  private func run(_ phases: [Phase], since start: Double = 0) -> [(Double, InputSignal)] {
    var watch = InputSignalWatch()
    var states: [(Double, InputSignal)] = []
    var now = start
    for phase in phases {
      while now < phase.until {
        if let level = phase.level { watch.accept(level: level, atMilliseconds: now) }
        states.append((now, watch.state(atMilliseconds: now, since: start)))
        now += period
      }
    }
    return states
  }

  private func firstTime(of signal: InputSignal, in states: [(Double, InputSignal)], after: Double) -> Double? {
    states.first { $0.0 >= after && $0.1 == signal }?.0
  }

  @Test("音声→全ゼロ→途絶→復帰を、それぞれ2秒以内の遅れで見分ける")
  func receiverSequence() {
    let states = run([
      Phase(until: 3_000, level: voice),
      Phase(until: 8_000, level: 0),
      Phase(until: 11_000, level: nil),
      Phase(until: 12_000, level: voice)
    ])
    #expect(!states.contains { $0.0 < 3_000 && $0.1 != .flowing }, "音声のある間に警告した")
    #expect(!states.contains { $0.0 < 4_990 && $0.1 != .flowing }, "全ゼロが2秒続く前に警告した")
    #expect(firstTime(of: .digitalSilence, in: states, after: 3_000) == 4_990, "全ゼロの検出が2秒より遅い")
    #expect(firstTime(of: .stalled, in: states, after: 8_000) == 9_990, "途絶の検出が2秒より遅い")
    #expect(states.first { $0.0 == 11_000 }?.1 == .flowing, "音声が戻っても警告を消さなかった")
  }

  @Test("静かな部屋の雑音と、話の間の2秒未満の全ゼロでは警告しない")
  func ordinarySilenceIsNotWarned() {
    let quiet = run([Phase(until: 10_000, level: quietRoom)])
    #expect(quiet.allSatisfy { $0.1 == .flowing }, "A/D の雑音だけの無音を全ゼロとみなした")

    let gated = run([
      Phase(until: 1_000, level: voice), Phase(until: 2_900, level: 0),
      Phase(until: 3_500, level: voice), Phase(until: 5_400, level: 0)
    ])
    #expect(gated.allSatisfy { $0.1 == .flowing }, "ノイズゲートの短い全ゼロで警告した")
  }

  @Test("送信機が録音前から切れていても、録音中になってから2秒で警告する")
  func silentFromTheStart() {
    let states = run([Phase(until: 3_000, level: 0)], since: 500)
    #expect(firstTime(of: .digitalSilence, in: states, after: 0) == 2_500, "録音開始時からの全ゼロを見逃した")

    let never = run([Phase(until: 3_000, level: nil)], since: 500)
    #expect(firstTime(of: .stalled, in: never, after: 0) == 2_500, "一度もバッファが届かない回を見逃した")
  }

  @Test("録音中になる前に届いた音は起点にしない")
  func buffersBeforeTheStartAreIgnored() {
    var watch = InputSignalWatch()
    watch.accept(level: voice, atMilliseconds: 0)
    #expect(watch.state(atMilliseconds: 2_100, since: 1_000) == .flowing, "録音前の音で起点を前に倒した")
    #expect(watch.state(atMilliseconds: 3_000, since: 1_000) == .stalled)
  }

  @Test("壊れた値（NaN）は音として数えない")
  func invalidLevelsAreSilence() {
    var watch = InputSignalWatch()
    for time in stride(from: 0.0, through: 2_000, by: period) { watch.accept(level: .nan, atMilliseconds: time) }
    #expect(watch.state(atMilliseconds: 2_000, since: 0) == .digitalSilence)
  }

  @Test("録音開始時の自動選択は、受信機が一覧に残っていれば受信機を選ぶ")
  func receiverIsSelectedAtStart() throws {
    let builtIn = MicrophoneDevice(id: 1, name: "Synthetic Built-in", transport: .builtIn)
    for transport in [AudioTransport.usb, .bluetooth] {
      let receiver = MicrophoneDevice(id: 4, name: "Synthetic Receiver", transport: transport)
      let selected = try MicrophoneInput.automatic.resolve(
        devices: [receiver, builtIn], defaultDeviceID: 4, output: .init(transport: .builtIn, isRunning: false))
      #expect(selected == receiver, "受信機が残っているのに別のマイクを選んだ transport=\(transport)")
    }
  }
}
