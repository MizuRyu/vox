import Foundation

/// 押している間だけ録音する修飾キー（ADR-037 / 038 / 039）。単独で押しても文字を打たないキーに限る。
public enum HoldKey: String, Codable, CaseIterable, Sendable {
  case function = "fn"
  case leftCommand = "left_cmd"
  case rightCommand = "right_cmd"
  case leftOption = "left_opt"
  case rightOption = "right_opt"
  case leftControl = "left_ctrl"
  case rightControl = "right_ctrl"
  case leftShift = "left_shift"
  case rightShift = "right_shift"

  // CGEventFlags の値。VoxCore は CoreGraphics を import しないので数値で持つ。
  private static let shift: UInt64 = 0x2_0000
  private static let control: UInt64 = 0x4_0000
  private static let option: UInt64 = 0x8_0000
  private static let command: UInt64 = 0x10_0000
  private static let secondaryFn: UInt64 = 0x80_0000

  /// flagsChanged の仮想キーコード（kVK_*）、表記、押下を示すデバイス依存ビット（IOLLEvent.h の
  /// NX_DEVICE*KEYMASK）、修飾のフラグ、反対側のデバイス依存ビット。
  private struct Spec {
    let keyCode: Int64
    let label: String
    let pressed: UInt64
    let modifier: UInt64
    let opposite: UInt64
  }

  private var spec: Spec {
    switch self {
    case .function: Spec(keyCode: 63, label: "fn", pressed: Self.secondaryFn, modifier: Self.secondaryFn, opposite: 0)
    case .leftCommand: Spec(keyCode: 55, label: "左⌘", pressed: 0x08, modifier: Self.command, opposite: 0x10)
    case .rightCommand: Spec(keyCode: 54, label: "右⌘", pressed: 0x10, modifier: Self.command, opposite: 0x08)
    case .leftOption: Spec(keyCode: 58, label: "左⌥", pressed: 0x20, modifier: Self.option, opposite: 0x40)
    case .rightOption: Spec(keyCode: 61, label: "右⌥", pressed: 0x40, modifier: Self.option, opposite: 0x20)
    case .leftControl: Spec(keyCode: 59, label: "左⌃", pressed: 0x01, modifier: Self.control, opposite: 0x2000)
    case .rightControl: Spec(keyCode: 62, label: "右⌃", pressed: 0x2000, modifier: Self.control, opposite: 0x01)
    case .leftShift: Spec(keyCode: 56, label: "左⇧", pressed: 0x02, modifier: Self.shift, opposite: 0x04)
    case .rightShift: Spec(keyCode: 60, label: "右⇧", pressed: 0x04, modifier: Self.shift, opposite: 0x02)
    }
  }

  public var keyCode: Int64 { spec.keyCode }
  public var label: String { spec.label }

  /// 設定画面で単独で押して離された修飾キー。
  public init?(keyCode: Int64) {
    guard let key = Self.allCases.first(where: { $0.keyCode == keyCode }) else { return nil }
    self = key
  }

  public func isPressed(flags: UInt64) -> Bool {
    flags & spec.pressed != 0
  }

  /// ほかの修飾キー（左右の反対側を含む）を押していない。組み合わせの途中は録音に使わない。
  public func isPressedAlone(flags: UInt64) -> Bool {
    let others = Self.shift | Self.control | Self.option | Self.command | Self.secondaryFn
    return isPressed(flags: flags) && flags & (others & ~spec.modifier) == 0
      && flags & spec.opposite == 0
  }

  /// このキーの分の修飾を除く。反対側の同じ修飾キーも押されていれば、修飾そのものは残す。
  public func strippingOwnModifier(from flags: UInt64) -> UInt64 {
    let withoutKey = flags & ~spec.pressed
    return withoutKey & spec.opposite != 0 ? withoutKey : withoutKey & ~spec.modifier
  }
}

/// 押している間だけ録音するショートカット（ADR-039）。修飾キー単独か、録音キーと同じ規則の組み合わせ。
public enum HoldShortcut: Equatable, Sendable {
  private static let escapeKeyCode: Int64 = 53

  /// 修飾キー単独。ふだんの組み合わせ操作と区別するため、閾値まで押し続けてから始める。
  case modifier(HoldKey)
  /// 修飾キー + キー、または F1〜F12 単独。Vox 専用なので押した時点で始め、離すまでそのキーを飲む。
  case chord(HotkeyBinding)

  /// `left_ctrl` のような修飾キー名、または `opt+space` のような組み合わせ。
  public static func parse(_ value: String) throws -> Self {
    if let key = HoldKey(rawValue: value.lowercased()) { return .modifier(key) }
    let binding = try HotkeyBinding.parse(value)
    try binding.validateForSettings()
    // 押している間の Esc は録音の破棄なので、Esc を含む組み合わせとは区別できない。
    guard binding.keyCode != Self.escapeKeyCode else { throw HotkeySettingsError.invalidShortcut(value) }
    return .chord(binding)
  }

  public var spec: String {
    switch self {
    case .modifier(let key): key.rawValue
    case .chord(let binding): binding.spec
    }
  }

  public var label: String {
    switch self {
    case .modifier(let key): key.label
    case .chord(let binding): binding.label
    }
  }

  public var chord: HotkeyBinding? {
    if case .chord(let binding) = self { return binding }
    return nil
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
