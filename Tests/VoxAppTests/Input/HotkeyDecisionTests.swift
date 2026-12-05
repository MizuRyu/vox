// A-2 / A-4。tap のコールバックで決める分だけを取り出した判定。
// 何を飲むか、何を起こすかを、AX にもアプリ状態にも触らずに確かめる。

import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Suite("Input: ホットキーの判定")
struct HotkeyDecisionTests {
  private func decide(
    keyCode: Int64, flags: CGEventFlags = [], isAutorepeat: Bool = false,
    wantsPalette: Bool = true, wantsEscape: Bool = true
  ) -> HotkeyDecision {
    HotkeyMonitor.decide(
      keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat, toggle: .commandShiftSpace,
      palette: .controlP, wantsPalette: wantsPalette, wantsEscape: wantsEscape)
  }

  @Test("トグル・パレット・esc はそれぞれの出来事になる")
  func matchedKeysBecomeEvents() {
    #expect(
      decide(
        keyCode: HotkeyBinding.commandShiftSpace.keyCode, flags: [.maskCommand, .maskShift])
        == .toggle, "トグルの打鍵が出来事にならない")
    #expect(
      decide(keyCode: HotkeyBinding.controlP.keyCode, flags: [.maskControl]) == .palette,
      "パレットの打鍵が出来事にならない")
    #expect(decide(keyCode: 53) == .escape, "esc が出来事にならない")
  }

  @Test("飲まないと決めた回は素通しする")
  func unmatchedKeysPassThrough() {
    #expect(decide(keyCode: 0) == .pass, "無関係のキーを飲んだ")
    #expect(
      decide(keyCode: HotkeyBinding.controlP.keyCode, flags: [.maskControl], wantsPalette: false)
        == .pass, "録音していないのにパレットのキーを飲んだ")
    #expect(decide(keyCode: 53, wantsEscape: false) == .pass, "HUD が無いのに esc を飲んだ")
    #expect(decide(keyCode: 53, flags: [.maskCommand]) == .pass, "⌘esc を esc として扱った")
  }

  @Test("キーリピートは飲むが出来事にしない（長押しで開始直後に確定しない）")
  func autorepeatIsIgnored() {
    for (keyCode, flags) in [
      (HotkeyBinding.commandShiftSpace.keyCode, CGEventFlags([.maskCommand, .maskShift])),
      (HotkeyBinding.controlP.keyCode, CGEventFlags([.maskControl])),
      (53, CGEventFlags())
    ] {
      #expect(
        decide(keyCode: keyCode, flags: flags, isAutorepeat: true) == .consume,
        "キーリピートを出来事にした key_code=\(keyCode)")
    }
  }

  @Test("クリックはスクロール用の値を読まずに組み合わせとみなし、移動量のないスクロールは除く")
  func pointerInputsAreClassifiedWithoutScrollOnlyFields() throws {
    let click = try #require(
      NSEvent.mouseEvent(
        with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    #expect(HotkeyMonitor.isUserPointerInput(click), "クリックを組み合わせとみなさなかった")

    let scroll = try #require(
      CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 5, wheel2: 0, wheel3: 0)
        .flatMap(NSEvent.init(cgEvent:)))
    #expect(HotkeyMonitor.isUserPointerInput(scroll), "移動したスクロールを組み合わせとみなさなかった")

    let still = try #require(
      CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0)
        .flatMap(NSEvent.init(cgEvent:)))
    #expect(!HotkeyMonitor.isUserPointerInput(still), "移動量のないスクロールで判定待ちを捨てた")
  }

  @Test("Vox が送る ⌘V は目印で見分け、同じ組み合わせの打鍵とは区別する")
  func syntheticPasteIsRecognized() throws {
    let source = try #require(CGEventSource(stateID: .privateState))
    source.userData = Injector.syntheticEventUserData
    let synthetic = try #require(CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true))
    #expect(HotkeyMonitor.isSynthetic(synthetic), "Vox の貼り付けを利用者の打鍵として扱った")
    let typed = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true))
    #expect(!HotkeyMonitor.isSynthetic(typed), "利用者の打鍵を Vox の貼り付けとして扱った")
  }

  @Test("tap 無効化時に非同期検証が false なら再有効化せず通知し、世代変更時は古い結果を捨てる")
  func tapDisableRespectsReenableGuard() async {
    let monitor = HotkeyMonitor()
    var blockedCount = 0
    monitor.verifyTapReenable = { false }
    monitor.onTapReenableBlocked = { blockedCount += 1 }

    let reenabled = await monitor.recoverTapDisabled(type: .tapDisabledByTimeout)
    #expect(!reenabled, "検証が false なのに再有効化を許可した")
    #expect(blockedCount == 1, "再有効化拒否の通知が届かなかった")

    monitor.verifyTapReenable = { true }
    let allowed = await monitor.recoverTapDisabled(type: .tapDisabledByTimeout)
    #expect(allowed, "検証が true なのに再有効化を止めた")
    #expect(blockedCount == 1, "再有効化許可時に拒否通知が出た")

    // 検証中に stop() が走って世代が変わった場合は、古い許可結果を無視する。
    monitor.verifyTapReenable = {
      monitor.stop()
      return true
    }
    let staleAllowed = await monitor.recoverTapDisabled(type: .tapDisabledByTimeout)
    #expect(!staleAllowed, "世代が変わった後の古い検証結果で再有効化した")
    #expect(blockedCount == 1)

    // 検証は通過しても直列化ゲート（performTapEnable）が false を返したら再有効化を拒否して通知する。
    monitor.verifyTapReenable = { true }
    monitor.performTapEnable = { _ in false }
    let gateBlocked = await monitor.recoverTapDisabled(type: .tapDisabledByTimeout)
    #expect(!gateBlocked, "直列化ゲートが false なのに再有効化を許可した")
    #expect(blockedCount == 2)
  }

  @Test("tap 無効化通知より前に投入された開始イベントは破棄し、解放イベントは配送する")
  func tapDisableDropsPendingQueuedEvents() async {
    let monitor = HotkeyMonitor()
    var delivered: [HotkeyEvent] = []
    monitor.onEvent = { delivered.append($0) }
    monitor.verifyTapReenable = { false }

    monitor.emit(.holdBegan(atMilliseconds: 100))
    monitor.emit(.holdEnded(atMilliseconds: 200))
    monitor.handleTapDisabledSignal(type: .tapDisabledByTimeout)
    try? await Task.sleep(for: .milliseconds(30))
    #expect(delivered.count == 1, "解放イベントだけが届くはず")
    if case .holdEnded(let at) = delivered.first {
      #expect(at == 200)
    } else {
      Issue.record("holdBegan が破棄されていないか、holdEnded が失われた")
    }
  }
}
