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
}
