// 長押しで録音するキーの照合と、押下の長さによる判定（ADR-037）。

import Foundation
import Testing
import VoxCore

@Suite("Settings: 押している間だけ録音")
struct HoldKeyTests {
  // CGEventFlags の値（修飾キー / デバイス依存ビット）。
  private let command: UInt64 = 0x10_0000
  private let option: UInt64 = 0x8_0000
  private let shift: UInt64 = 0x2_0000
  private let secondaryFn: UInt64 = 0x80_0000
  private let leftCommand: UInt64 = 0x08
  private let rightCommand: UInt64 = 0x10
  private let leftOption: UInt64 = 0x20
  private let rightOption: UInt64 = 0x40
  private let control: UInt64 = 0x4_0000
  private let leftControl: UInt64 = 0x01
  private let rightControl: UInt64 = 0x2000

  @Test("right command alone is a hold, left command or a chord is not")
  func rightCommandAlone() {
    let key = HoldKey.rightCommand
    #expect(key.isPressedAlone(flags: command | rightCommand))
    #expect(!key.isPressed(flags: command | leftCommand), "left command matched")
    #expect(!key.isPressedAlone(flags: command | rightCommand | leftCommand), "both commands")
    #expect(!key.isPressedAlone(flags: command | rightCommand | shift), "chord with shift")
  }

  @Test("right option and fn are matched by their own bits")
  func rightOptionAndFunction() {
    #expect(HoldKey.rightOption.isPressedAlone(flags: option | rightOption))
    #expect(!HoldKey.rightOption.isPressed(flags: option | leftOption), "left option matched")
    #expect(HoldKey.function.isPressedAlone(flags: secondaryFn))
    #expect(!HoldKey.function.isPressedAlone(flags: secondaryFn | command | leftCommand))
  }

  @Test("while holding, shortcuts are matched without the hold key's own modifier")
  func strippingOwnModifier() {
    #expect(HoldKey.rightCommand.strippingOwnModifier(from: command | rightCommand) == 0)
    #expect(HoldKey.rightOption.strippingOwnModifier(from: option | rightOption | command) == command)
    #expect(HoldKey.function.strippingOwnModifier(from: secondaryFn | shift) == shift)
    #expect(
      HoldKey.rightCommand.strippingOwnModifier(from: command | rightCommand | leftCommand)
        == command | leftCommand, "left command was dropped")
  }

  @Test("left and right control are told apart, and a chord with control is not a hold")
  func controlKeys() {
    #expect(HoldKey.leftControl.isPressedAlone(flags: control | leftControl))
    #expect(!HoldKey.leftControl.isPressed(flags: control | rightControl), "right control matched left")
    #expect(HoldKey.rightControl.isPressedAlone(flags: control | rightControl))
    #expect(!HoldKey.leftControl.isPressedAlone(flags: control | leftControl | shift), "chord with shift")
    #expect(HoldKey.leftControl.strippingOwnModifier(from: control | leftControl) == 0)
  }

  @Test("holding past the threshold begins and releasing ends")
  func holdBeginsAndReleaseEnds() {
    var gesture = HoldGesture()
    gesture.press(at: 1_000)
    #expect(gesture.check(at: 1_000 + HoldGesture.thresholdMilliseconds - 1) == .none)
    #expect(!gesture.isHolding)
    #expect(gesture.check(at: 1_000 + HoldGesture.thresholdMilliseconds) == .begin)
    #expect(gesture.isHolding)
    #expect(gesture.check(at: 2_000) == .none, "began twice")
    #expect(gesture.release() == .end)
    #expect(gesture.release() == .none, "ended twice")
  }

  @Test("a short tap or a chord before the threshold never records")
  func shortTapAndChordAreIgnored() {
    var tap = HoldGesture()
    tap.press(at: 0)
    #expect(tap.release() == .none)
    #expect(tap.check(at: 1_000) == .none, "stale check began after release")

    var chord = HoldGesture()
    chord.press(at: 0)
    chord.interrupt()
    #expect(chord.check(at: 1_000) == .none)
    #expect(chord.release() == .none)
  }

  @Test("a click that happened before the press does not cancel it")
  func earlierClickDoesNotCancel() {
    var gesture = HoldGesture()
    gesture.press(at: 1_000)
    gesture.interrupt(occurredAt: 990)
    #expect(gesture.check(at: 1_000 + HoldGesture.thresholdMilliseconds) == .begin)

    var clicked = HoldGesture()
    clicked.press(at: 1_000)
    clicked.interrupt(occurredAt: 1_100)
    #expect(clicked.check(at: 1_000 + HoldGesture.thresholdMilliseconds) == .none)
  }

  @Test("typing while recording keeps the hold")
  func typingAfterBeginKeepsHold() {
    var gesture = HoldGesture()
    gesture.press(at: 0)
    _ = gesture.check(at: HoldGesture.thresholdMilliseconds)
    gesture.interrupt()
    #expect(gesture.release() == .end)
  }

  @Test("a stale check from an earlier press does not begin a newer press early")
  func staleCheckDoesNotBeginNewPress() {
    var gesture = HoldGesture()
    gesture.press(at: 0)
    _ = gesture.release()
    gesture.press(at: 200)
    #expect(gesture.check(at: HoldGesture.thresholdMilliseconds) == .none)
    #expect(gesture.check(at: 200 + HoldGesture.thresholdMilliseconds) == .begin)
  }

  @Test("hold_key reads modifier names saved by earlier versions and chords, and rejects the rest")
  func holdKeyDecoding() throws {
    let missing = try JSONDecoder().decode(
      HotkeySettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(try missing.resolved(defaults: .standard).hold == nil, "hold enabled by default")
    let saved = try JSONDecoder().decode(
      HotkeySettings.self, from: Data("{\"schema_version\":1,\"hold_key\":\"right_cmd\"}".utf8))
    #expect(try saved.resolved(defaults: .standard).hold == .modifier(.rightCommand))
    let chord = try HotkeySettings(holdKey: "opt+space").resolved(defaults: .standard)
    #expect(chord.hold == .chord(try HotkeyBinding.parse("opt+space")))
    #expect(try HotkeySettings(holdKey: "f8").resolved(defaults: .standard).hold?.label == "F8")
    for value in ["caps", "a", "space", "shift+a", "ctrl+escape"] {
      #expect(throws: (any Error).self, "\(value) を受理した") {
        _ = try HotkeySettings(holdKey: value).resolved(defaults: .standard)
      }
    }
  }

  @Test("a hold chord cannot reuse the recording or file search key")
  func holdChordMustBeUnique() {
    #expect(throws: HotkeySettingsError.self) {
      _ = try HotkeySettings(holdKey: "cmd+shift+space").resolved(defaults: .standard)
    }
    #expect(throws: HotkeySettingsError.self) {
      _ = try HotkeySettings(toggleKey: "ctrl+k", holdKey: "ctrl+p").resolved(defaults: .standard)
    }
  }

  @Test("every modifier key is found by its key code and told apart from the other side")
  func everyModifierKey() {
    #expect(HoldKey.allCases.count == 9)
    for key in HoldKey.allCases {
      #expect(HoldKey(keyCode: key.keyCode) == key, "\(key) の key code が重なる")
    }
    #expect(HoldKey(keyCode: 0) == nil)
    #expect(HoldKey.leftCommand.isPressedAlone(flags: command | leftCommand))
    #expect(!HoldKey.leftCommand.isPressed(flags: command | rightCommand))
    #expect(HoldKey.leftShift.isPressedAlone(flags: shift | 0x02))
    #expect(!HoldKey.rightShift.isPressedAlone(flags: shift | 0x04 | 0x02), "both shifts")
    #expect(HoldKey.leftOption.strippingOwnModifier(from: option | leftOption | shift) == shift)
  }

  @Test("hold_key round-trips and is omitted when unused")
  func holdKeyEncoding() throws {
    let encoded = try JSONEncoder().encode(HotkeySettings(holdKey: "fn"))
    #expect(String(bytes: encoded, encoding: .utf8)?.contains("\"hold_key\":\"fn\"") == true)
    let decoded = try JSONDecoder().decode(HotkeySettings.self, from: encoded)
    #expect(decoded.holdKey == "fn")
    let unused = try JSONEncoder().encode(HotkeySettings())
    #expect(String(bytes: unused, encoding: .utf8)?.contains("hold_key") == false)
  }
}
