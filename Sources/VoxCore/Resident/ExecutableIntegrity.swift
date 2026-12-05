import Foundation

/// 実行ファイルの同一性スナップショット。
/// xattr や権限変更で変わる ctime は含めず、実体の差し替え・書き換えに直結する項目だけを持つ。
public struct ExecutableFileIdentity: Sendable, Equatable {
  public struct Timestamp: Sendable, Equatable {
    public let seconds: Int
    public let nanoseconds: Int

    public init(seconds: Int, nanoseconds: Int) {
      self.seconds = seconds
      self.nanoseconds = nanoseconds
    }
  }

  public let device: Int32
  public let inode: UInt64
  public let size: Int64
  public let modified: Timestamp

  public init(device: Int32, inode: UInt64, size: Int64, modified: Timestamp) {
    self.device = device
    self.inode = inode
    self.size = size
    self.modified = modified
  }
}

public enum ExecutableFileReadResult: Sendable, Equatable {
  case present(ExecutableFileIdentity)
  /// ENOENT / ENOTDIR など、パス上の通常ファイルが消えた状態。
  case missing
  /// 消失以外の一時エラー（errno）。
  case error(Int32)
}

public enum CodeSignatureStatus: Sendable, Equatable {
  /// 動的コード署名が有効（errSecSuccess）。
  case valid
  /// 未署名プロセス（errSecCSUnsigned）。
  case unsigned
  /// 署名の不整合・破損・解決失敗（errSecCSStaticCodeChanged = -67034 等）。
  case invalid(Int32)
}

public enum ExecutableInvalidationReason: Sendable, Equatable {
  case executableMissing
  case executableChanged
  case codeSignatureInvalid(Int32)

  public var logLabel: String {
    switch self {
    case .executableMissing: "executable_missing"
    case .executableChanged: "executable_changed"
    case .codeSignatureInvalid(let status): "code_signature_invalid(\(status))"
    }
  }
}

public enum ExecutableIntegrityEvaluation: Sendable, Equatable {
  /// 整合性は維持されている。同一内容の再コピーや mtime 変更だけで署名・内容とも一致する場合は基準を更新する。
  case valid(updatedBaseline: ExecutableFileIdentity?)
  /// 一時エラーにより今回検証を確定できない。終了はせず、タップの作成・再有効化だけ保留する。
  case deferred
  case invalidated(ExecutableInvalidationReason)
}

public enum ExecutableIntegrityPolicy {
  /// 実行ファイル状態・動的コード署名状態・必要時の内容一致から整合性を判定する。
  /// - 動的コード署名が `.invalid(status)` の場合は初回から失効とする（起動直後の差し替えを未署名と混同しない）。
  /// - 一時的な読み取りエラー（`.error`、または内容照合不能の `nil`）では誤終了せず `.deferred` でタップ許可だけ保留する。
  /// - 署名済みプロセスで `touch` や同一内容バイナリの再コピーによりファイル属性だけが変わった場合は、
  ///   動的コード署名が `.valid` かつ実行ファイル内容が一致しているときだけ基準を更新する。
  public static func evaluate(
    initialFile: ExecutableFileIdentity?,
    currentFile: ExecutableFileReadResult,
    initialCodeSignature: CodeSignatureStatus,
    currentCodeSignature: CodeSignatureStatus,
    contentMatchesBaseline: Bool? = nil
  ) -> ExecutableIntegrityEvaluation {
    if case .invalid(let status) = currentCodeSignature {
      return .invalidated(.codeSignatureInvalid(status))
    }
    switch currentFile {
    case .missing:
      return .invalidated(.executableMissing)
    case .error:
      return .deferred
    case .present(let file):
      guard let initialFile else {
        return .invalidated(.executableMissing)
      }
      if file == initialFile {
        if initialCodeSignature == .valid, currentCodeSignature != .valid {
          return .invalidated(.codeSignatureInvalid(0))
        }
        return .valid(updatedBaseline: nil)
      }
      guard currentCodeSignature == .valid else {
        return .invalidated(.executableChanged)
      }
      switch contentMatchesBaseline {
      case true: return .valid(updatedBaseline: file)
      case false: return .invalidated(.executableChanged)
      case nil: return .deferred
      }
    }
  }
}
