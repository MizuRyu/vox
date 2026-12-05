// ホットキー。自前 CGEventTap（Sources/VoxM0FactCheck の events サブコマンドで
// 動作確認済みの断片を土台にする）。
// トグルのキーは設定画面と起動引数で変更できる（直起動の既定 ⌘⇧Space）。esc は HUD 表示中だけ拾う。
// 長押しのキー（ADR-037）は flagsChanged で見る。修飾キーの出来事は飲まずに前面アプリへ渡す。
//
// 設定保存後は同じ event tap の照合キーを更新する。録音中は次回から反映する。

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import VoxCore

/// `CGEvent` を隔離越しに渡すための箱。
private struct EventBox: @unchecked Sendable {
  let event: CGEvent
}

enum HotkeyEvent {
  case toggle(atMilliseconds: Double)
  case escape(atMilliseconds: Double)
  /// M3。コマンドパレット（既定 ⌃P）。
  case palette(atMilliseconds: Double)
  /// ADR-037。長押しのキーを閾値まで押し続けた / 離した。
  case holdBegan(atMilliseconds: Double)
  case holdEnded(atMilliseconds: Double)
}

/// tap のコールバックで決められる分だけ。時刻を付けて出来事にするのは呼び出し側（tap の外）。
enum HotkeyDecision {
  /// 前面アプリにそのまま渡す。
  case pass
  /// 飲むが何も起こさない（キーリピート）。
  case consume
  case toggle
  case palette
  case escape
}

enum HotkeyError: Error, CustomStringConvertible {
  case tapCreationFailed
  case invalidChord(String)

  var description: String {
    switch self {
    case .tapCreationFailed: "CGEventTap を作成できなかった"
    case .invalidChord(let spec): "ショートカットの指定を解釈できない: \(spec)"
    }
  }
}

typealias KeyChord = HotkeyBinding

extension HotkeyBinding {
  func matches(keyCode: Int64, flags: CGEventFlags) -> Bool {
    self.keyCode == keyCode
      && flags.contains(.maskCommand) == command
      && flags.contains(.maskShift) == shift
      && flags.contains(.maskControl) == control
      && flags.contains(.maskAlternate) == option
  }
}

@MainActor
final class HotkeyMonitor {
  private static let escapeKeyCode: Int64 = 53
  /// NX_SYSDEFINED。Swift の `CGEventType` に名前が無い。
  private static let systemDefinedType: UInt32 = 14
  /// NX_SUBTYPE_AUX_CONTROL_BUTTONS。NX_SYSDEFINED のうち音量・明るさなどの特殊キー。
  private static let auxControlButtonsSubtype: Int16 = 8

  /// トグルのキー。MainActor 上で更新でき、tap の再登録は不要。
  var toggleChord: KeyChord = .commandShiftSpace
  /// パレットのキー。同上。
  var paletteChord: KeyChord = .controlP
  /// 押している間だけ録音するショートカット。nil は使わない。開始前の判定待ちは変更で捨て、開始済みの回は元のキーで離せる。
  var hold: HoldShortcut? {
    didSet { if hold != oldValue, !holdGesture.isHolding { holdGesture.interrupt() } }
  }
  private var holdKey: HoldKey? {
    if case .modifier(let key) = hold { return key }
    return nil
  }
  /// 押下を受けた組み合わせ。離すまで同じキーの入力を飲む（修飾キーを先に離しても文字を打たせない）。
  /// 押している間に設定が変わっても、離したことと Esc の照合はこの組み合わせで見る。
  private var heldChord: HotkeyBinding?
  /// その押下で録音を始めたか。始めた回だけ、離したときに確定へ回す。
  private var chordBegan = false
  /// 組み合わせのキーは離したが、修飾キーはまだ押している。修飾キーも離した時点で確定する
  /// （⌃・⇧・⌥ を押したままだと貼り付けが打ち切られ、⌘・fn を押したままだと Enter が見送られるため）。
  private var chordKeyReleased = false
  /// 押下を受けたキー。録音の開始で設定を読み直してキーが変わっても、離したことはこのキーで見る。
  private var pressedHoldKey: HoldKey?
  private var holdGesture = HoldGesture()
  /// 長押しで録音を始めてよいか。待機中だけ true。押下時と閾値の時点の両方で見る。
  var wantsHold: () -> Bool = { false }
  /// 進行中の録音が長押しで始めた回か。押したままの Esc をその回の破棄にだけ使う。
  var holdOwnsRecording: () -> Bool = { false }

  /// tap コールバックから同期的に呼ぶ。重い処理はしないこと（イベント配送が遅れる）。
  var onEvent: ((HotkeyEvent) -> Void)?
  /// esc を飲むかどうか。HUD 表示中だけ true。
  var wantsEscape: () -> Bool = { false }
  /// パレットキーを飲むかどうか。録音中だけ true（HUD 非表示時は素通し。指示書）。
  var wantsPalette: () -> Bool = { false }

  var isSuspended: () -> Bool = { false }
  /// tap 無効化時にコールバック外で非同期検証し、再有効化してよいか返す。未設定なら許可。
  var verifyTapReenable: (() async -> Bool)?
  /// tap 再有効化を整合性ロックの同一区間内で実行するゲート。false なら再有効化を拒否する。
  var performTapEnable: ((() -> Void) -> Bool)?
  /// 再有効化を拒否して tap を止めた通知。権限表示の更新や長押し録音の終了に使う。
  var onTapReenableBlocked: (() -> Void)?

  /// tap が稼働中か。無効化通知を受けて復旧検証中の間は稼働中とみなさない。
  var isRunning: Bool { tap != nil && tapRecoveryTask == nil }
  private var tap: CFMachPort?
  /// tap の生成・停止ごとに進め、古い再有効化タスクの結果を捨てる。
  private var tapGeneration: UInt64 = 0
  /// tap の生成・停止・無効化通知ごとに進め、停止や無効化より前に積まれた未配送イベントを捨てる。
  private var eventEmissionGeneration: UInt64 = 0
  private var tapRecoveryTask: Task<Void, Never>?
  /// 長押しの判定待ちを、修飾キー + クリック・スクロール（複数選択、⌘ スクロールでの拡大など）で捨てるための受け身の監視。
  /// tap に入れないのは、クリックの配送を main thread の処理に待たせないため。global は他アプリ宛て、
  /// local は Vox 自身の画面宛てのクリックを受ける。
  private var mouseMonitors: [Any] = []
  private var source: CFRunLoopSource?
  private var runLoop: CFRunLoop?

  func start() throws {
    guard tap == nil else { return }
    let mask = CGEventMask(
      1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue
        | 1 << CGEventType.flagsChanged.rawValue | 1 << Self.systemDefinedType)
    let callback: CGEventTapCallBack = { _, type, event, userInfo in
      guard let userInfo else { return Unmanaged.passUnretained(event) }
      let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
      // `CGEvent` は Sendable ではない。隔離を越えて渡すだけで、渡した先でしか触らない。
      let box = EventBox(event: event)
      // tap のソースは main run loop に付けているので、このコールバックは main thread で走る。
      let consume = MainActor.assumeIsolated { monitor.handle(type: type, event: box.event) }
      return consume ? nil : Unmanaged.passUnretained(event)
    }

    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: callback,
        userInfo: Unmanaged.passUnretained(self).toOpaque()
      )
    else {
      throw HotkeyError.tapCreationFailed
    }
    self.tap = tap
    tapGeneration &+= 1
    eventEmissionGeneration &+= 1
    tapRecoveryTask?.cancel()
    tapRecoveryTask = nil

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    let runLoop = CFRunLoopGetCurrent()
    self.source = source
    self.runLoop = runLoop
    CFRunLoopAddSource(runLoop, source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    let pointerInputs: NSEvent.EventTypeMask = [
      .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify
    ]
    let global = NSEvent.addGlobalMonitorForEvents(matching: pointerInputs) { [weak self] event in
      self?.pointerInput(event)
    }
    let local = NSEvent.addLocalMonitorForEvents(matching: pointerInputs) { [weak self] event in
      self?.pointerInput(event)
      return event
    }
    mouseMonitors = [global, local].compactMap { $0 }
    voxLog(
      "hotkey toggle=\(toggleChord) key_code=\(toggleChord.keyCode) "
        + "palette=\(paletteChord) palette_key_code=\(paletteChord.keyCode) "
        + "hold=\(hold?.spec ?? "-")")
  }

  func stop() {
    tapGeneration &+= 1
    eventEmissionGeneration &+= 1
    tapRecoveryTask?.cancel()
    tapRecoveryTask = nil
    // 止めた後は解放が届かないので、判定待ちを残さない（残るとタイマーだけで録音が始まる）。
    holdGesture = HoldGesture()
    pressedHoldKey = nil
    heldChord = nil
    chordBegan = false
    chordKeyReleased = false
    mouseMonitors.forEach(NSEvent.removeMonitor)
    mouseMonitors = []
    guard let tap else { return }
    CGEvent.tapEnable(tap: tap, enable: false)
    if let source, let runLoop {
      CFRunLoopRemoveSource(runLoop, source, .commonModes)
      CFRunLoopSourceInvalidate(source)
    }
    CFMachPortInvalidate(tap)
    source = nil
    runLoop = nil
    self.tap = nil
  }

  /// 戻り値 true でイベントを飲む（前面アプリに渡さない）。
  private func handle(type: CGEventType, event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      handleTapDisabledSignal(type: type)
      return false
    }
    // 解放は設定画面が前にあっても取りこぼさない。押下の受け付けは handleFlagsChanged が止める。
    if type == .flagsChanged {
      handleFlagsChanged(
        keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags.rawValue,
        at: Self.milliseconds(of: event))
      return false
    }
    // Vox 自身が送った ⌘V・Return は判定に回さない（同じ組み合わせを登録していても貼り付けを止めない）。
    if Self.isSynthetic(event) { return false }
    if swallowHeldChordKey(type: type, event: event) { return true }
    if type.rawValue == Self.systemDefinedType {
      // fn + 音量キーなどの組み合わせ。入力機器の設定変更の通知などほかの種類では捨てない。出来事はそのまま渡す。
      if NSEvent(cgEvent: event)?.subtype.rawValue == Self.auxControlButtonsSubtype { holdGesture.interrupt() }
      return false
    }
    guard type == .keyDown, !isSuspended() else { return false }
    if let consumed = handleChordKeyDown(event) { return consumed }
    holdGesture.interrupt()

    let now = voxNowMilliseconds()
    let hotkeyEvent: HotkeyEvent
    switch decide(event) {
    case .pass: return false
    case .consume: return true
    case .toggle:
      voxLog("hotkey toggle_pressed at_ms=\(now)")
      hotkeyEvent = .toggle(atMilliseconds: now)
    case .palette:
      voxLog("hotkey palette_pressed at_ms=\(now)")
      hotkeyEvent = .palette(atMilliseconds: now)
    case .escape:
      hotkeyEvent = .escape(atMilliseconds: now)
    }
    // 録音の開始は AX で挿入先を捕まえる。tap の中で呼ぶと前面アプリが応答するまで
    // キーボード全体の配送が止まるので、次のホップに逃がす（A-2）。
    emit(hotkeyEvent)
    return true
  }

  /// tap 無効化通知を同期的に受け、判定待ちと未配送イベントを無効化してから非同期復旧へ渡す。
  func handleTapDisabledSignal(type: CGEventType) {
    eventEmissionGeneration &+= 1
    holdGesture.interrupt()
    scheduleTapRecovery(type: type)
  }

  /// tap コールバック内では I/O・権限照会・ログ出力を行わず即復帰し、非同期で最新状態を検証する。
  private func scheduleTapRecovery(type: CGEventType) {
    guard tapRecoveryTask == nil else { return }
    let generation = tapGeneration
    tapRecoveryTask = Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.recoverTapDisabled(type: type, generation: generation)
    }
  }

  /// tap 無効化後の復旧判定。最新の整合性と権限が通った同じ世代の tap だけ再有効化する。
  @discardableResult
  func recoverTapDisabled(type: CGEventType, generation: UInt64? = nil) async -> Bool {
    let expectedGeneration = generation ?? tapGeneration
    defer {
      if tapGeneration == expectedGeneration { tapRecoveryTask = nil }
    }
    let allowed = if let verifyTapReenable { await verifyTapReenable() } else { true }
    guard !Task.isCancelled, tapGeneration == expectedGeneration else { return false }
    guard allowed else {
      blockTapReenable(type: type)
      return false
    }
    let enabled = performTapEnable?({
      if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }) ?? {
      if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
      return true
    }()
    guard enabled else {
      blockTapReenable(type: type)
      return false
    }
    recoverAfterTapDisabled()
    return true
  }

  private func blockTapReenable(type: CGEventType) {
    voxLog("hotkey tap_reenable_blocked type=\(type.rawValue)")
    stop()
    onTapReenableBlocked?()
  }

  /// 止まっている間の出来事は届かない。押し続けていたかは分からないので開始前の判定待ちは捨て、
  /// 開始済みの回は実際のキーの状態で離したかを確かめ直す。離した時刻は分からないので、
  /// 話した本文を失わない確定の側に倒す。離した後から再開までの発話も本文に入りうる。
  private func recoverAfterTapDisabled() {
    holdGesture.interrupt()
    if let pressedHoldKey,
      !pressedHoldKey.isPressed(flags: CGEventSource.flagsState(.combinedSessionState).rawValue) {
      releaseHold(at: voxNowMilliseconds())
    }
    if let heldChord,
      chordKeyReleased
        || !CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(heldChord.keyCode)) {
      chordKeyReleased = true
      releaseChordIfDone(at: voxNowMilliseconds())
    }
  }

  /// 押したままの修飾で何にも一致しない Esc だけ、長押しのキーの修飾を除いて照合し直す（押したまま破棄できる）。
  /// 先に元の修飾で照合するのは、右⌘を `⌘⇧Space` などの⌘として使えるようにするため。
  private func decide(_ event: CGEvent) -> HotkeyDecision {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let check = { (flags: CGEventFlags) in
      Self.decide(
        keyCode: keyCode, flags: flags,
        isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        toggle: self.toggleChord, palette: self.paletteChord, wantsPalette: self.wantsPalette(),
        wantsEscape: self.wantsEscape())
    }
    let decision = check(event.flags)
    guard decision == .pass, keyCode == Self.escapeKeyCode, holdOwnsRecording(),
      let stripped = holdStrippedFlags(event.flags)
    else { return decision }
    // 照合し直して採るのは破棄だけ。`ctrl+escape` などのトグルを、設定外の組み合わせで発火させない。
    return check(stripped) == .escape ? .escape : decision
  }

  /// 長押しで録音している間、押し続けているキーの分の修飾を除いた値。録音していなければ nil。
  private func holdStrippedFlags(_ flags: CGEventFlags) -> CGEventFlags? {
    if holdGesture.isHolding, let pressedHoldKey {
      return CGEventFlags(rawValue: pressedHoldKey.strippingOwnModifier(from: flags.rawValue))
    }
    guard chordBegan, let chord = heldChord else { return nil }
    var stripped = flags
    if chord.command { stripped.remove(.maskCommand) }
    if chord.shift { stripped.remove(.maskShift) }
    if chord.control { stripped.remove(.maskControl) }
    if chord.option { stripped.remove(.maskAlternate) }
    return stripped
  }

  /// 組み合わせの押下。Vox 専用のキーなので閾値を待たずに始め、離すまで同じキーを飲む。nil は関係しない打鍵。
  /// キーリピートからは追跡を始めない（先に押した文字キーに修飾キーを足した回の keyUp を奪わない）。
  private func handleChordKeyDown(_ event: CGEvent) -> Bool? {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    guard heldChord == nil, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
      let chord = hold?.chord, chord.matches(keyCode: keyCode, flags: event.flags)
    else { return nil }
    heldChord = chord
    chordKeyReleased = false
    // トグルで始めた録音の途中などは、飲むだけで何も起こさない（前面アプリに文字を打たせない）。
    guard wantsHold() else { return true }
    // 前の長押しの解放で、この録音を確定させない。
    holdGesture = HoldGesture()
    chordBegan = true
    let at = Self.milliseconds(of: event)
    voxLog("hotkey hold_began at_ms=\(at) kind=chord")
    emit(.holdBegan(atMilliseconds: at))
    return true
  }

  /// 組み合わせの修飾キーと fn（`fn` + `F8` で押す配列）を離した時点で確定する。出来事のフラグではなく
  /// ハードウェアの状態で見る。F キーの出来事には fn を押していなくても fn のフラグが付き、貼り付け後の
  /// Enter もハードウェアの状態で修飾キーを見るため。
  /// ハードウェアの状態への反映が出来事より遅れた回のため、離されていなければ 50ms 後に 1 回だけ見直す。
  private func releaseChordIfDone(at: Double, retry: Bool = true) {
    guard let heldChord else { return }
    var watched: CGEventFlags = [.maskSecondaryFn]
    if heldChord.command { watched.insert(.maskCommand) }
    if heldChord.shift { watched.insert(.maskShift) }
    if heldChord.control { watched.insert(.maskControl) }
    if heldChord.option { watched.insert(.maskAlternate) }
    guard CGEventSource.flagsState(.hidSystemState).isDisjoint(with: watched) else {
      guard retry else { return }
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(50))
        guard self.heldChord == heldChord, self.chordKeyReleased else { return }
        self.releaseChordIfDone(at: at, retry: false)
      }
      return
    }
    releaseChord(at: at)
  }

  private func releaseChord(at: Double) {
    heldChord = nil
    chordKeyReleased = false
    guard chordBegan else { return }
    chordBegan = false
    voxLog("hotkey hold_released at_ms=\(at) kind=chord")
    emit(.holdEnded(atMilliseconds: at))
  }

  static func isSynthetic(_ event: CGEvent) -> Bool {
    event.getIntegerValueField(.eventSourceUserData) == Injector.syntheticEventUserData
  }

  /// 出来事が起きた時刻（`systemUptime` と同じ基準）。tap の処理が遅れても、録音の開始時刻と比べられる。
  private static func milliseconds(of event: CGEvent) -> Double {
    NSEvent(cgEvent: event).map { $0.timestamp * 1_000 } ?? voxNowMilliseconds()
  }

  /// 押し続けている組み合わせのキーは、設定画面が前にあっても飲み続け、解放を取りこぼさない。
  /// キーを離した後（修飾キーの解放待ち）の押し直しは、同じ組み合わせなら押し続けとみなし、
  /// それ以外は通常の打鍵としてほかのショートカットに渡す。
  private func swallowHeldChordKey(type: CGEventType, event: CGEvent) -> Bool {
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    guard let heldChord, type == .keyDown || type == .keyUp, keyCode == heldChord.keyCode else { return false }
    if chordKeyReleased, !(type == .keyDown && heldChord.matches(keyCode: keyCode, flags: event.flags)) {
      return false
    }
    chordKeyReleased = type == .keyUp
    if chordKeyReleased { releaseChordIfDone(at: Self.milliseconds(of: event)) }
    return true
  }

  /// ほかの修飾キーの変化は組み合わせの途中とみなす。
  private func handleFlagsChanged(keyCode: Int64, flags: UInt64, at: Double) {
    if chordKeyReleased { releaseChordIfDone(at: at) }
    if let pressedHoldKey {
      // ほかの修飾キーの出来事でも離したかを確かめる。認証画面などで解放だけが届かなかった回を終える。
      if !pressedHoldKey.isPressed(flags: flags) {
        releaseHold(at: at)
      } else if keyCode != pressedHoldKey.keyCode {
        holdGesture.interrupt()
      }
      return
    }
    guard let holdKey, keyCode == holdKey.keyCode, holdKey.isPressedAlone(flags: flags), canBeginHold()
    else { return }
    pressHold(holdKey, at: at)
  }

  /// 押下で判定を始め、閾値の時刻にもう一度見る。閾値の間に離した・組み合わせた回は `.none` になる。
  private func pressHold(_ key: HoldKey, at: Double) {
    pressedHoldKey = key
    holdGesture.press(at: at)
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(Int(HoldGesture.thresholdMilliseconds)))
      // 待つ間に設定画面が前に出た・別の経路で録音が始まった・ドラッグ中の回は始めない。
      guard self.canBeginHold() else {
        self.holdGesture.interrupt()
        return
      }
      let at = voxNowMilliseconds()
      guard self.holdGesture.check(at: at) == .begin else { return }
      // 前の組み合わせの解放で、この録音を確定させない。
      self.chordBegan = false
      voxLog("hotkey hold_began at_ms=\(at)")
      self.emit(.holdBegan(atMilliseconds: at))
    }
  }

  private nonisolated func pointerInput(_ event: NSEvent) {
    guard Self.isUserPointerInput(event) else { return }
    let at = event.timestamp * 1_000
    Task { @MainActor in self.holdGesture.interrupt(occurredAt: at) }
  }

  /// 指を離した後の慣性スクロールと、移動量のない終了の通知は利用者の操作ではないので、組み合わせとみなさない。
  nonisolated static func isUserPointerInput(_ event: NSEvent) -> Bool {
    // momentumPhase・scrollingDelta はスクロール以外で読むと AppKit が例外を投げる。種類を先に見る。
    guard event.type == .scrollWheel else { return true }
    let moved = event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0
    return event.momentumPhase.isEmpty && moved
  }

  /// マウスボタンを押している間は修飾キー + ドラッグ（⌥ で複製など）とみなす。
  /// クリックの監視が閾値の判定より遅れて届いた回も、ボタンが押されたままならここで止まる。
  private func canBeginHold() -> Bool {
    !isSuspended() && wantsHold() && NSEvent.pressedMouseButtons == 0
  }

  private func releaseHold(at: Double) {
    pressedHoldKey = nil
    guard holdGesture.release() == .end else { return }
    voxLog("hotkey hold_released at_ms=\(at)")
    emit(.holdEnded(atMilliseconds: at))
  }

  func emit(_ event: HotkeyEvent) {
    // すでに開始済みの長押し録音を終わらせる解放通知は、tap 無効化・停止時にも破棄しない。
    if case .holdEnded = event {
      Task { @MainActor [weak self] in self?.onEvent?(event) }
      return
    }
    let generation = eventEmissionGeneration
    Task { @MainActor [weak self] in
      guard let self, self.eventEmissionGeneration == generation else { return }
      self.onEvent?(event)
    }
  }

  /// 飲むかどうかと、何を起こすか。AX にもアプリ状態にも触らない（tap の中で決める分）。
  /// キーリピートは飲むだけで出来事にしない。長押しで開始直後の確定に入らないため（A-4）。
  static func decide(
    keyCode: Int64, flags: CGEventFlags, isAutorepeat: Bool,
    toggle: KeyChord, palette: KeyChord, wantsPalette: Bool, wantsEscape: Bool
  ) -> HotkeyDecision {
    if toggle.matches(keyCode: keyCode, flags: flags) {
      return isAutorepeat ? .consume : .toggle
    }
    if palette.matches(keyCode: keyCode, flags: flags), wantsPalette {
      return isAutorepeat ? .consume : .palette
    }
    if keyCode == Self.escapeKeyCode, !flags.contains(.maskCommand), !flags.contains(.maskShift),
      !flags.contains(.maskControl), !flags.contains(.maskAlternate), wantsEscape {
      return isAutorepeat ? .consume : .escape
    }
    // Tab は飲まない。HUD が key window なのでテキストビューにそのまま渡る（R14 改訂）。
    return .pass
  }
}

/// 起動オプションから渡す設定。Launch/Startup.swift が `application.run()` の前に設定する。
enum VoxConfig {
  /// Opt-in metadata diagnostics. Never retains audio samples or recognized text.
  @MainActor static var audioDiagnosticsEnabled = false
  /// Finder launch must not treat its incidental cwd (often `/`) as a repository.
  nonisolated(unsafe) static var allowCurrentDirectoryFallback = true
  nonisolated(unsafe) static var toggleChord: KeyChord = .commandShiftSpace
  /// M3 コマンドパレットのキー (--palette-key)。
  nonisolated(unsafe) static var paletteChord: KeyChord = .controlP
  /// パレットの検索対象が特定できないときのフォールバック先 (--repo、複数指定可)。
  nonisolated(unsafe) static var fallbackRepositories: [String] = []
  /// 確定テキストの全文を stderr に出す。発話内容は私的なので既定はオフ (--log-text で有効)。
  nonisolated(unsafe) static var logFinalText = false
  /// R18 フィラー除去 (--no-filler-removal で無効)。
  nonisolated(unsafe) static var fillerRemovalEnabled = true
  /// T13 `@` の打鍵でパレットを開く (--no-sigil-trigger で無効。⌃P だけになる)。
  nonisolated(unsafe) static var sigilTriggerEnabled = true
  /// R14 のテキスト入力の割り込み (--no-edit-mode で無効)。
  /// 無効にすると HUD を key window にしないので、キーは前面アプリに流れる（M1 の挙動）。
  nonisolated(unsafe) static var textEntryEnabled = true
}
