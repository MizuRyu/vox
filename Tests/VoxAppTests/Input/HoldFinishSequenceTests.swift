// 押している間だけ録音するキーから確定・Enter までを通しで数える。
// 合成した CGEvent を本物の HotkeyMonitor に渡し（OS には送らない）、出来事を VoxController と同じ
// RecordingKeyRoute で振り分ける。確定は InsertionCoordinator と Injector と同じ順に、本番の判定
// （ActivationPolicy → InjectionOrchestrator → AutoEnterGate）を模擬デスクトップの上で走らせる。
// 前面化・AX・キー送出だけを模擬に置き換え、マイクと HUD は使わない。

import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
private final class SimulatedSession {
  static let targetApp: Int32 = 100
  static let otherApp: Int32 = 200

  var phase = SessionPhase.idle
  var finishesOnRelease = false
  var listeningSince: Double?
  var autoEnterCancelled = false
  /// 録音中になるまでの時間（モデルとマイクの準備）。
  var startDelay = Duration.zero
  /// 利用者が物理的に押している修飾キー。
  var heldFlags = CGEventFlags()
  /// 模擬デスクトップ。前面のアプリと、アプリごとにフォーカスしている要素。
  var frontmost = targetApp
  var focus: [Int32: UInt64] = [targetApp: 1, otherApp: 7]
  /// 前面に戻す要求に応じるか（応じなければ R16 の前面化が期限切れになる）。
  var activatable = true
  /// 届いた出来事の数。実機では解放が押下の数十ms後に来るので、押下が届いてから解放を送る。
  private(set) var events = 0
  private(set) var begins = 0
  private(set) var finishes = 0
  private(set) var discards = 0
  private(set) var cancels = 0
  private(set) var activations = 0
  private(set) var pastes = 0
  private(set) var enters = 0
  /// 貼り付け前に止まった理由（前面化の期限切れ・入力先の変化・修飾キーの解放待ち）。
  private(set) var rejections: [String] = []
  private(set) var results: [AutoEnterResult] = []
  private var captured: InjectionTarget?
  private var task: Task<Void, Never>?

  private static let before = TextInsertionSnapshot(value: "", selection: NSRange(location: 0, length: 0))
  private static let pasted = TextInsertionSnapshot(value: "合成の本文", selection: NSRange(location: 5, length: 0))

  /// `Injector.currentSafetyTarget` と同じく、貼り付け先が前面でなければ別の入力先とみなす。
  private var current: InjectionTarget {
    guard let original = captured, frontmost == original.processID else {
      return InjectionTarget(processID: -1, focusedElement: .unknown)
    }
    return InjectionTarget(processID: frontmost, focusedElement: focus[frontmost].map { .known($0) } ?? .unknown)
  }

  private func held(_ mask: CGEventFlags) -> Bool { !heldFlags.isDisjoint(with: mask) }

  func handle(_ event: HotkeyEvent) {
    events += 1
    let (key, at): (RecordingKeyEvent, Double) =
      switch event {
      case .toggle(let at): (.toggle, at)
      case .holdBegan(let at): (.holdBegan, at)
      case .holdEnded(let at): (.holdEnded, at)
      case .escape(let at): (.escape, at)
      }
    let action = RecordingKeyRoute.action(
      for: key, at: at, phase: phase, finishesOnRelease: finishesOnRelease, listeningSince: listeningSince)
    switch action {
    case .begin(let onRelease): begin(finishesOnRelease: onRelease)
    case .finish: finish()
    case .cancelStart:
      cancels += 1
      abandon()
    case .discard:
      discards += 1
      abandon()
    case .cancelAutoEnter: autoEnterCancelled = true
    case .ignore: break
    }
  }

  /// R16。貼り付け先は録音を始めた時点の前面アプリと、その入力欄。
  private func begin(finishesOnRelease: Bool) {
    begins += 1
    phase = .starting
    self.finishesOnRelease = finishesOnRelease
    captured = InjectionTarget(processID: frontmost, focusedElement: focus[frontmost].map { .known($0) } ?? .unknown)
    task = Task { [startDelay] in
      try? await Task.sleep(for: startDelay)
      guard !Task.isCancelled, phase == .starting else { return }
      phase = .recording
      listeningSince = voxNowMilliseconds()
    }
  }

  private func finish() {
    finishes += 1
    phase = .finishing
    guard let original = captured else { return }
    task = Task {
      defer { reset() }
      guard await activateTargetIfNeeded(original) else { return }
      guard await paste(original) else { return }
      results.append(await autoEnter(original))
    }
  }

  /// `InsertionCoordinator.activateTargetIfNeeded` と同じ判定と期限。
  private func activateTargetIfNeeded(_ original: InjectionTarget) async -> Bool {
    guard ActivationPolicy.needsActivation(frontmostProcessID: frontmost, targetProcessID: original.processID)
    else { return true }
    activations += 1
    let start = voxNowMilliseconds()
    if activatable { frontmost = original.processID }
    var becameFrontmost = false
    while voxNowMilliseconds() < start + ActivationPolicy.timeoutMilliseconds {
      try? await Task.sleep(for: .milliseconds(Int(ActivationPolicy.pollIntervalMilliseconds)))
      if frontmost == original.processID {
        becameFrontmost = true
        break
      }
    }
    let outcome = ActivationPolicy.outcome(
      becameFrontmost: becameFrontmost, elapsedMilliseconds: voxNowMilliseconds() - start)
    if let error = outcome.error { rejections.append(error) }
    return outcome.error == nil
  }

  /// `Injector.insert` の貼り付け前の検査。⌃⇧⌥ の解放を上限まで待ってから入力先を確かめ直す。
  private func paste(_ original: InjectionTarget) async -> Bool {
    let result = await InjectionOrchestrator.run(
      original: original, currentTarget: { current },
      modifiersHeld: { held(Injector.pasteModifierMask) }, isCancelled: { false },
      waitForModifierRelease: {
        let deadline = voxNowMilliseconds() + Injector.modifierReleaseTimeoutMilliseconds
        while held(Injector.pasteModifierMask), voxNowMilliseconds() < deadline {
          try? await Task.sleep(for: .milliseconds(5))
        }
      },
      prepareToPost: {}, postEvent: { pastes += 1 })
    if case .rejected(let reason) = result {
      rejections.append(reason?.rawValue ?? "cancelled")
      return false
    }
    return true
  }

  /// `Injector.decideAutoEnter` と同じく、⌘ も含む修飾キーの解放を期限まで待って Enter を判定する。
  private func autoEnter(_ original: InjectionTarget) async -> AutoEnterResult {
    await AutoEnterGate.run(
      enabled: true, sendWhenUnverified: false,
      plan: AutoEnterPlan(before: Self.before, insertedText: Self.pasted.value),
      original: original, pastePostedAt: VoxMonotonicClock.nowSeconds(),
      probes: AutoEnterProbes(
        currentTarget: { self.current },
        modifiersHeld: { self.held(Injector.returnModifierMask) },
        isCancelled: { self.autoEnterCancelled }, clipboardOwned: { true },
        readback: { Self.pasted }, sameWindow: { true },
        postReturn: {
          self.enters += 1
          return true
        },
        now: { VoxMonotonicClock.nowSeconds() },
        wait: { try? await Task.sleep(for: .milliseconds(20)) }))
  }

  private func abandon() {
    task?.cancel()
    reset()
  }

  private func reset() {
    phase = .idle
    finishesOnRelease = false
    listeningSince = nil
    autoEnterCancelled = false
    captured = nil
  }
}

@MainActor
@Suite("Input: 長押しから確定までの通し", .serialized)
struct HoldFinishSequenceTests {
  private static let space: Int64 = 49
  private static let tab: Int64 = 48
  private static let escape: Int64 = 53
  private static let leftShift: Int64 = 56
  private static let rightCommand: Int64 = 54
  private static let leftOption: Int64 = 58
  /// 右⌘を押しているときのフラグ（⌘ + NX_DEVICERCMDKEYMASK）。
  private static let rightCommandDown = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
  /// 右⌘に左⇧を足したフラグ（⌘⇧Space を押す途中）。
  private static let rightCommandShiftDown = CGEventFlags(
    rawValue: rightCommandDown.rawValue | CGEventFlags.maskShift.rawValue | 0x02)

  private let session = SimulatedSession()
  private let monitor = HotkeyMonitor()

  init() {
    let session = session
    monitor.toggleChord = .commandShiftSpace
    monitor.wantsHold = { session.phase == .idle }
    monitor.holdOwnsRecording = { session.finishesOnRelease }
    monitor.wantsEscape = { session.phase != .idle }
    monitor.modifierState = { session.heldFlags }
    monitor.pressedMouseButtons = { 0 }
    monitor.onEvent = { session.handle($0) }
  }

  /// OS へは送らない。時刻は実機の出来事と同じく起動からの経過時間にする（録音の開始時刻と比べるため）。
  private func event(_ code: Int64, down: Bool = true, flags: CGEventFlags) -> CGEvent {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
    event.flags = flags
    event.timestamp = CGEventTimestamp(VoxMonotonicClock.nowSeconds() * 1_000_000_000)
    return event
  }

  private func flags(_ code: Int64, _ flags: CGEventFlags) {
    session.heldFlags = flags
    let event = event(code, flags: flags)
    event.type = .flagsChanged
    _ = monitor.handle(type: .flagsChanged, event: event)
  }

  private func key(_ code: Int64, down: Bool) {
    _ = monitor.handle(type: down ? .keyDown : .keyUp, event: event(code, down: down, flags: session.heldFlags))
  }

  private func tap(_ code: Int64) {
    key(code, down: true)
    key(code, down: false)
  }

  private func wait(_ milliseconds: Int) async {
    try? await Task.sleep(for: .milliseconds(milliseconds))
  }

  /// 出来事は Task で届くので、時間ではなく状態で待つ（初回の実行は遅い）。
  private func until(_ condition: () -> Bool) async {
    for _ in 0..<300 where !condition() { await wait(10) }
  }

  /// 確定の Enter 判定が終わって待機に戻るまで待つ。
  private func settle() async {
    await until { session.phase == .idle }
    await wait(20)
  }

  /// 右⌘を閾値より長く押し、録音の開始が届くまで待つ。
  private func holdRightCommand() async {
    let begins = session.begins
    flags(Self.rightCommand, Self.rightCommandDown)
    await until { session.begins > begins }
  }

  private func releaseAll(_ code: Int64) {
    flags(code, [])
  }

  private func expectCounts(
    begins: Int, finishes: Int, enters: Int, _ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(session.begins == begins, "開始 \(comment)", sourceLocation: sourceLocation)
    #expect(session.finishes == finishes, "確定 \(comment)", sourceLocation: sourceLocation)
    #expect(session.enters == enters, "Enter \(comment)", sourceLocation: sourceLocation)
    #expect(session.enters <= session.finishes, "確定より多く Enter を要求した", sourceLocation: sourceLocation)
  }

  @Test("修飾キーを押して離すと、1回開始して1回確定し、Enterを1回だけ押す")
  func modifierHoldAndRelease() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "押して離す")
    #expect(session.results == [.posted])
  }

  @Test("押している間に録音キーで確定し、後から離しても二重に確定せず、Enterは離すまで待って1回")
  func toggleWhileHolding() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    flags(Self.leftShift, Self.rightCommandShiftDown)
    tap(Self.space)
    await until { session.finishes == 1 }
    flags(Self.leftShift, Self.rightCommandDown)
    await until { session.pastes == 1 }
    await wait(200)
    #expect(session.enters == 0, "右⌘を押したまま Enter を押した")
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "押したまま録音キー→遅れて解放")
    #expect(session.results == [.posted])
  }

  @Test("押したまま録音キーで確定し、⇧は離して右⌘だけをEnterの待ち時間より長く押すと、貼り付けてEnterは押さない")
  func releaseTooLate() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    flags(Self.leftShift, Self.rightCommandShiftDown)
    tap(Self.space)
    await until { session.finishes == 1 }
    flags(Self.leftShift, Self.rightCommandDown)
    await wait(1_700)
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 0, "右⌘の解放が待ち時間より遅い")
    #expect(session.pastes == 1, "⌘を押したままでも貼り付けは待たない")
    #expect(session.results == [.modifiersHeld])
  }

  @Test("⇧を貼り付けの待ち時間より長く押したままだと、貼り付けずEnterも押さない")
  func shiftHeldBlocksPaste() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    flags(Self.leftShift, Self.rightCommandShiftDown)
    tap(Self.space)
    await until { session.phase == .idle }
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 0, "⇧を押したまま")
    #expect(session.pastes == 0)
    #expect(session.rejections == [InjectionRejection.modifiersHeld.rawValue])
  }

  /// R16 の帰結。長押し中に別のアプリへ移っても、離した時点で録音を始めたアプリを前面に戻し、
  /// 入力欄が同じなら貼り付けて Enter を押す。止めるべきかは仕様の判断待ち。
  @Test("押している間に⌘Tabで別のアプリへ移ると、離した時点で元のアプリへ戻して貼り付け、Enterを押す")
  func commandTabWhileHolding() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    tap(Self.tab)
    session.frontmost = SimulatedSession.otherApp
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "⌘Tabで別のアプリへ移る")
    #expect(session.activations == 1, "元のアプリを前面に戻していない")
    #expect(session.frontmost == SimulatedSession.targetApp)
    #expect(session.results == [.posted])
  }

  @Test("元のアプリを前面に戻せなければ、貼り付けずEnterも押さない")
  func activationFailsAfterCommandTab() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    tap(Self.tab)
    session.frontmost = SimulatedSession.otherApp
    session.activatable = false
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 0, "前面化の期限切れ")
    #expect(session.pastes == 0)
    #expect(session.rejections == [ActivationPolicy.timeoutError])
  }

  @Test("同じアプリの中で入力欄が変わると、貼り付けずEnterも押さない")
  func focusChangesWithinTheTargetApp() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    session.focus[SimulatedSession.targetApp] = 2
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 0, "入力欄が変わる")
    #expect(session.pastes == 0)
    #expect(session.rejections == [InjectionRejection.focusedElementChanged.rawValue])
  }

  @Test("マウスのボタンを押している間は、修飾キーを押し続けても録音を始めない")
  func mouseButtonBlocksHold() async {
    monitor.hold = .modifier(.rightCommand)
    monitor.pressedMouseButtons = { 1 }
    flags(Self.rightCommand, Self.rightCommandDown)
    await wait(Int(HoldGesture.thresholdMilliseconds) + 120)
    releaseAll(Self.rightCommand)
    await wait(30)
    expectCounts(begins: 0, finishes: 0, enters: 0, "ドラッグ中の長押し")
  }

  @Test("押したままのEscは破棄で、その後の解放で確定しない")
  func escapeWhileHolding() async {
    monitor.hold = .modifier(.rightCommand)
    await holdRightCommand()
    await until { session.phase == .recording }
    tap(Self.escape)
    await until { session.discards == 1 }
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 0, enters: 0, "押したままEsc")
    #expect(session.discards == 1)
  }

  @Test("マイクが聞き始める前に離した回は取り消し、確定しない")
  func releaseBeforeListening() async {
    monitor.hold = .modifier(.rightCommand)
    session.startDelay = .milliseconds(500)
    await holdRightCommand()
    #expect(session.phase == .starting)
    releaseAll(Self.rightCommand)
    await settle()
    expectCounts(begins: 1, finishes: 0, enters: 0, "準備中に解放")
    #expect(session.cancels == 1)
  }

  @Test("組み合わせのキーを先に離し修飾キーの解放が遅れても、修飾キーを離した時点で1回だけ確定する")
  func chordReleasedLate() async throws {
    monitor.hold = .chord(try HotkeyBinding.parse("opt+space"))
    flags(Self.leftOption, [.maskAlternate])
    key(Self.space, down: true)
    await until { session.phase == .recording }
    #expect(session.phase == .recording, "組み合わせを押しても録音が始まらなかった")
    key(Self.space, down: false)
    await wait(150)
    #expect(session.finishes == 0, "修飾キーを押したまま確定した（貼り付けが打ち切られる）")
    releaseAll(Self.leftOption)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "組み合わせ→修飾キーの解放遅れ")
  }

  @Test("録音キーで始めた録音中に長押しのキーを押して離しても、録音の終わり方は変わらない")
  func holdDuringToggleRecording() async {
    monitor.hold = .modifier(.rightCommand)
    flags(Self.leftShift, [.maskCommand, .maskShift])
    tap(Self.space)
    releaseAll(Self.leftShift)
    await until { session.phase == .recording }
    #expect(session.phase == .recording)
    flags(Self.rightCommand, Self.rightCommandDown)
    await wait(Int(HoldGesture.thresholdMilliseconds) + 80)
    releaseAll(Self.rightCommand)
    await wait(50)
    #expect(session.finishes == 0, "トグルの録音を長押しの解放で確定した")
    flags(Self.leftShift, [.maskCommand, .maskShift])
    tap(Self.space)
    releaseAll(Self.leftShift)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "トグル録音中の長押し")
  }

  @Test("準備中の録音キーは無視し、録音中の1回だけで確定する")
  func repeatedTogglesWhileStarting() async {
    session.startDelay = .milliseconds(200)
    flags(Self.leftShift, [.maskCommand, .maskShift])
    tap(Self.space)
    await wait(20)
    tap(Self.space)
    await until { session.phase == .recording }
    tap(Self.space)
    releaseAll(Self.leftShift)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "準備中の連打")
  }

  @Test("確定中にもう一度録音キーを押しても、二重に確定せずEnterも1回")
  func toggleAgainWhileFinishing() async {
    flags(Self.leftShift, [.maskCommand, .maskShift])
    tap(Self.space)
    await until { session.phase == .recording }
    tap(Self.space)
    await until { session.phase == .finishing }
    flags(Self.leftShift, [.maskCommand])
    await until { session.pastes == 1 }
    #expect(session.phase == .finishing, "⌘を押したままの確定が Enter を待っていない")
    flags(Self.leftShift, [.maskCommand, .maskShift])
    tap(Self.space)
    await until { session.events == 3 }
    releaseAll(Self.leftShift)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "確定中の録音キー")
  }

  @Test("組み合わせと録音キーが修飾キーを共有し、押したまま録音キーで確定しても解放で二重に確定しない")
  func chordSharingModifiersWithToggle() async throws {
    monitor.hold = .chord(try HotkeyBinding.parse("cmd+shift+k"))
    let kKey: Int64 = 40
    flags(Self.leftShift, [.maskCommand, .maskShift])
    key(kKey, down: true)
    await until { session.phase == .recording }
    key(kKey, down: false)
    tap(Self.space)
    await until { session.finishes == 1 }
    #expect(session.finishes == 1, "押したままの録音キーで確定しなかった")
    releaseAll(Self.leftShift)
    await settle()
    expectCounts(begins: 1, finishes: 1, enters: 1, "組み合わせの解放待ち中の録音キー")
  }
}
