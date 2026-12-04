import Foundation

/// 押している間だけ録音するキー（ADR-037、⌃ は ADR-038）。単独で押しても文字を打たない修飾キーに限る。
public enum HoldKey: String, Codable, CaseIterable, Sendable {
  case function = "fn"
  case rightCommand = "right_cmd"
  case rightOption = "right_opt"
  case leftControl = "left_ctrl"
  case rightControl = "right_ctrl"

  /// flagsChanged の仮想キーコード（kVK_Function / kVK_RightCommand / kVK_RightOption / kVK_Control / kVK_RightControl）。
  public var keyCode: Int64 {
    switch self {
    case .function: 63
    case .rightCommand: 54
    case .rightOption: 61
    case .leftControl: 59
    case .rightControl: 62
    }
  }

  public var label: String {
    switch self {
    case .function: "fn"
    case .rightCommand: "右⌘"
    case .rightOption: "右⌥"
    case .leftControl: "左⌃"
    case .rightControl: "右⌃"
    }
  }

  // CGEventFlags の値。VoxCore は CoreGraphics を import しないので数値で持つ。
  private static let shift: UInt64 = 0x2_0000
  private static let control: UInt64 = 0x4_0000
  private static let option: UInt64 = 0x8_0000
  private static let command: UInt64 = 0x10_0000
  private static let secondaryFn: UInt64 = 0x80_0000
  // 左右を区別するデバイス依存ビット（IOLLEvent.h の NX_DEVICE*KEYMASK）。
  private static let leftCommandDevice: UInt64 = 0x08
  private static let rightCommandDevice: UInt64 = 0x10
  private static let leftOptionDevice: UInt64 = 0x20
  private static let rightOptionDevice: UInt64 = 0x40
  private static let leftControlDevice: UInt64 = 0x01
  private static let rightControlDevice: UInt64 = 0x2000

  public func isPressed(flags: UInt64) -> Bool {
    flags & pressedMask != 0
  }

  /// ほかの修飾キー（左右の反対側を含む）を押していない。組み合わせの途中は録音に使わない。
  public func isPressedAlone(flags: UInt64) -> Bool {
    let others = Self.shift | Self.control | Self.option | Self.command | Self.secondaryFn
    return isPressed(flags: flags) && flags & (others & ~ownModifier) == 0
      && flags & oppositeSide == 0
  }

  /// このキーの分の修飾を除く。反対側の同じ修飾キーも押されていれば、修飾そのものは残す。
  public func strippingOwnModifier(from flags: UInt64) -> UInt64 {
    let withoutKey = flags & ~pressedMask
    return withoutKey & oppositeSide != 0 ? withoutKey : withoutKey & ~ownModifier
  }

  private var pressedMask: UInt64 {
    switch self {
    case .function: Self.secondaryFn
    case .rightCommand: Self.rightCommandDevice
    case .rightOption: Self.rightOptionDevice
    case .leftControl: Self.leftControlDevice
    case .rightControl: Self.rightControlDevice
    }
  }

  private var ownModifier: UInt64 {
    switch self {
    case .function: Self.secondaryFn
    case .rightCommand: Self.command
    case .rightOption: Self.option
    case .leftControl, .rightControl: Self.control
    }
  }

  private var oppositeSide: UInt64 {
    switch self {
    case .function: 0
    case .rightCommand: Self.leftCommandDevice
    case .rightOption: Self.leftOptionDevice
    case .leftControl: Self.rightControlDevice
    case .rightControl: Self.leftControlDevice
    }
  }
}

/// 長押しの判定。押してすぐ離した、またはほかのキーと組み合わせた回は録音にしない（ADR-037）。
public struct HoldGesture: Sendable {
  /// これより短い押下は修飾キーとしての通常の利用とみなす。
  public static let thresholdMilliseconds = 300.0

  public enum Action: Equatable, Sendable {
    case none
    case begin
    case end
  }

  private enum Phase: Equatable {
    case idle
    case pending(since: Double)
    case holding
  }

  private var phase = Phase.idle
  public var isHolding: Bool { phase == .holding }

  public init() {}

  public mutating func press(at now: Double) {
    phase = .pending(since: now)
  }

  /// 押し始めてから閾値を過ぎたかを見る。押し続けている間に一度だけ `.begin` を返す。
  public mutating func check(at now: Double) -> Action {
    guard case .pending(let since) = phase, now - since >= Self.thresholdMilliseconds else {
      return .none
    }
    phase = .holding
    return .begin
  }

  /// 閾値の前にほかのキーが押された。録音中の打鍵は止めない。
  public mutating func interrupt() {
    if case .pending = phase { phase = .idle }
  }

  /// 押下より前に起きた出来事（通知が遅れて届いたクリック）では捨てない。
  public mutating func interrupt(occurredAt time: Double) {
    if case .pending(let since) = phase, time >= since { phase = .idle }
  }

  public mutating func release() -> Action {
    defer { phase = .idle }
    return phase == .holding ? .end : .none
  }
}
