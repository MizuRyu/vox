// 受信機の接続が残ったまま音が届かない状態の判定。
// 送信機の電源が切れても受信機は一覧・既定入力・DeviceIsAlive に残り、構成変更も通知されない。
// 録音中のバッファの到着と中身だけから見分ける。

/// 録音中の入力の状態。
public enum InputSignal: Equatable, Sendable {
  case flowing
  /// バッファは届くが中身が全ゼロ。空気の無音でも A/D 変換の雑音が残るので、0 が続くのは信号が無いとき。
  case digitalSilence
  /// バッファが届かない。
  case stalled

  public var logLabel: String {
    switch self {
    case .flowing: "flowing"
    case .digitalSilence: "digital_silence"
    case .stalled: "stalled"
    }
  }
}

public struct InputSignalWatch: Sendable {
  /// これ未満の RMS を全ゼロとみなす。24bit の1LSB（約6e-8）程度に置き、16bit の1LSB（約3e-5）の雑音は信号として扱う。
  public static let zeroLevel = 1e-7
  /// 全ゼロか途絶がこの時間続いたら警告する。録音直後の機器の立ち上がりと、話の間の短い全ゼロを除く。
  public static let warningMilliseconds = 2_000.0

  private var lastBufferMilliseconds: Double?
  private var lastSignalMilliseconds: Double?

  public init() {}

  public mutating func accept(level: Double, atMilliseconds now: Double) {
    lastBufferMilliseconds = now
    // NaN は信号として数えない（壊れたバッファも音が届いていない扱い）。
    if level >= Self.zeroLevel { lastSignalMilliseconds = now }
  }

  /// `start` は録音中になった時刻。それより前に届いたバッファは起点にしない。
  public func state(atMilliseconds now: Double, since start: Double) -> InputSignal {
    if now - max(lastBufferMilliseconds ?? start, start) >= Self.warningMilliseconds { return .stalled }
    if now - max(lastSignalMilliseconds ?? start, start) >= Self.warningMilliseconds { return .digitalSilence }
    return .flowing
  }
}
