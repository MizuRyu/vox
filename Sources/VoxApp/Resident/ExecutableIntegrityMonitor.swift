import CryptoKit
import Darwin
import Foundation
import MachO
import Security
import VoxCore

/// 稼働中プロセスの実行ファイル差し替えと動的コード署名失効を監視する。
/// macOS 26 以降の WindowServer は実行中バイナリの静的コード不整合（-67034 等）を契機に
/// アクティブな CGEventTap からのイベント再配送を拒否し続けるため、失効を検知した時点で
/// 呼び出し側へ通知し、即座にイベントタップを破棄して終了させる。
final class ExecutableIntegrityMonitor: @unchecked Sendable {
  struct FileSnapshot: Sendable, Equatable {
    let identity: ExecutableFileIdentity
    let digest: Data
  }

  enum SnapshotReadResult: Sendable, Equatable {
    case present(FileSnapshot)
    case missing
    case error(Int32)
  }

  private struct SharedState {
    var started = false
    var stopped = false
    var latestCheckAllowed = false
    var invalidatedReason: ExecutableInvalidationReason?
    var fileSources: [any DispatchSourceProtocol] = []
    var timerSource: (any DispatchSourceProtocol)?
    var nextVerificationID: UInt64 = 0
    var pendingVerifications: [UInt64: CheckedContinuation<Bool, Never>] = [:]
  }

  private let executablePath: String
  private let codeSignatureCheck: @Sendable () -> CodeSignatureStatus
  private let fileIdentityReader: @Sendable (String) -> ExecutableFileReadResult
  private let fileSnapshotReader: @Sendable (String) -> SnapshotReadResult
  private let filePollInterval: Duration
  private let signaturePollInterval: Duration
  private let onInvalidated: @MainActor @Sendable (ExecutableInvalidationReason) -> Void
  private let onDeferred: (@MainActor @Sendable () -> Void)?
  private let onRecovered: (@MainActor @Sendable () -> Void)?
  private let queue = DispatchQueue(label: "com.mizuryu.vox.executable-integrity", qos: .utility)
  private let stateLock = NSLock()

  private var shared = SharedState()
  // 以下は直列 queue のみから読み書きする。
  private var initialIdentityOnInit: ExecutableFileIdentity?
  private var baselineMissingOnInit = false
  private var baselineFile: ExecutableFileIdentity?
  private var baselineDigest: Data?
  private var initialCodeSignature: CodeSignatureStatus = .unsigned
  private var signatureBaselineEstablished = false
  private var watchersInstalled = false
  private var wasDeferred = false
  private var lastSignatureCheckNanoseconds: UInt64 = 0

  var isValid: Bool {
    stateLock.withLock { shared.invalidatedReason == nil }
  }

  /// 直近の整合性検証を通過しており、現在タップ作成・再有効化を許可できる状態か。
  var isHotkeysAllowed: Bool {
    stateLock.withLock { !shared.stopped && shared.invalidatedReason == nil && shared.latestCheckAllowed }
  }

  /// 状態ロックの同一区間内で最新の検証可否を確認し、許可されているときだけ操作を実行する。
  /// `.deferred` / 失効への遷移とタップの作成・再有効化を直列化するために使う。
  func performIfHotkeysAllowed<T>(_ action: () throws -> T) rethrows -> T? {
    try stateLock.withLock {
      guard !shared.stopped, shared.invalidatedReason == nil, shared.latestCheckAllowed else {
        return nil
      }
      return try action()
    }
  }

  var pendingVerificationCount: Int {
    stateLock.withLock { shared.pendingVerifications.count }
  }

  init(
    executablePath: String,
    codeSignatureCheck: @escaping @Sendable () -> CodeSignatureStatus =
      ExecutableIntegrityMonitor.currentCodeSignatureStatus,
    fileIdentityReader: @escaping @Sendable (String) -> ExecutableFileReadResult =
      ExecutableIntegrityMonitor.readFileIdentity(atPath:),
    fileSnapshotReader: @escaping @Sendable (String) -> SnapshotReadResult =
      ExecutableIntegrityMonitor.readFileSnapshot(atPath:),
    filePollInterval: Duration = .seconds(3),
    signaturePollInterval: Duration = .seconds(30),
    onInvalidated: @escaping @MainActor @Sendable (ExecutableInvalidationReason) -> Void,
    onDeferred: (@MainActor @Sendable () -> Void)? = nil,
    onRecovered: (@MainActor @Sendable () -> Void)? = nil
  ) {
    self.executablePath = executablePath
    self.fileIdentityReader = fileIdentityReader
    self.fileSnapshotReader = fileSnapshotReader
    switch fileIdentityReader(executablePath) {
    case .present(let identity):
      self.initialIdentityOnInit = identity
    case .missing:
      self.baselineMissingOnInit = true
    case .error:
      // 起動時の一時エラーは消失と混同せず、基準未確立のまま次回検証で再試行する。
      self.initialIdentityOnInit = nil
    }
    self.codeSignatureCheck = codeSignatureCheck
    self.filePollInterval = filePollInterval
    self.signaturePollInterval = signaturePollInterval
    self.onInvalidated = onInvalidated
    self.onDeferred = onDeferred
    self.onRecovered = onRecovered
  }

  deinit {
    stop()
  }

  func start() {
    let shouldStart = stateLock.withLock { () -> Bool in
      guard !shared.started, !shared.stopped else { return false }
      shared.started = true
      return true
    }
    guard shouldStart else { return }
    queue.async { [weak self] in
      _ = self?.prepareOnQueueIfNeeded()
    }
  }

  func checkNow() {
    let active = stateLock.withLock { !shared.stopped && shared.invalidatedReason == nil }
    guard active else { return }
    queue.async { [weak self] in
      guard let self else { return }
      guard self.prepareOnQueueIfNeeded() else { return }
      _ = self.evaluateOnQueue(forceSignatureCheck: true)
    }
  }

  /// 直列 queue 上で最新のファイル状態と動的コード署名を検証して結果を返す。
  /// 要求ごとに独立した最新検証を行い、基準未確立または一時エラーの間は false を返してタップ許可を保留する。
  func verifyNow() async -> Bool {
    await withCheckedContinuation { continuation in
      let registration = stateLock.withLock { () -> UInt64? in
        guard !shared.stopped, shared.invalidatedReason == nil else { return nil }
        shared.started = true
        shared.nextVerificationID &+= 1
        let id = shared.nextVerificationID
        shared.pendingVerifications[id] = continuation
        return id
      }
      guard let id = registration else {
        continuation.resume(returning: false)
        return
      }
      queue.async { [weak self] in
        guard let self else { return }
        let ready = self.prepareOnQueueIfNeeded()
        let allowed = ready && self.evaluateOnQueue(forceSignatureCheck: true) && !self.isStoppedOrInvalidated()
        self.resolveVerification(id: id, result: allowed)
      }
    }
  }

  func stop() {
    let (sourcesToCancel, continuations) = stateLock.withLock {
      () -> ([any DispatchSourceProtocol], [CheckedContinuation<Bool, Never>]) in
      shared.stopped = true
      shared.latestCheckAllowed = false
      var current = shared.fileSources
      if let timer = shared.timerSource { current.append(timer) }
      shared.fileSources = []
      shared.timerSource = nil
      let pending = Array(shared.pendingVerifications.values)
      shared.pendingVerifications = [:]
      return (current, pending)
    }
    for source in sourcesToCancel {
      source.cancel()
    }
    for continuation in continuations {
      continuation.resume(returning: false)
    }
  }

  /// 初期署名確認と同一 FD からの基準スナップショット（属性 + SHA-256）を確立する。
  /// init 時点の属性と異なるファイルへ差し替わっていた場合は B を基準に取り込まず失効する。
  private func prepareOnQueueIfNeeded() -> Bool {
    guard !isStoppedOrInvalidated() else { return false }
    if !signatureBaselineEstablished {
      initialCodeSignature = codeSignatureCheck()
      lastSignatureCheckNanoseconds = DispatchTime.now().uptimeNanoseconds
      if case .invalid(let status) = initialCodeSignature {
        invalidateOnQueue(reason: .codeSignatureInvalid(status))
        return false
      }
      signatureBaselineEstablished = true
    }
    if baselineMissingOnInit {
      invalidateOnQueue(reason: .executableMissing)
      return false
    }
    guard establishBaselineSnapshotOnQueue() else {
      wasDeferred = true
      stateLock.withLock { shared.latestCheckAllowed = false }
      ensureTimerInstalledOnQueue()
      return false
    }
    if !watchersInstalled {
      watchersInstalled = true
      installFileWatchersOnQueue()
      ensureTimerInstalledOnQueue()
      _ = evaluateOnQueue(forceSignatureCheck: false)
    }
    return !isStoppedOrInvalidated()
  }

  private func establishBaselineSnapshotOnQueue() -> Bool {
    if baselineFile != nil && baselineDigest != nil { return true }
    // init 時点で属性を取れなかった場合、署名検証で起動中実体との一致を保証できる .valid のときだけ基準化する。
    if initialIdentityOnInit == nil && initialCodeSignature != .valid {
      return false
    }
    switch fileSnapshotReader(executablePath) {
    case .present(let snapshot):
      if let initialIdentityOnInit, snapshot.identity != initialIdentityOnInit {
        // init から初回スナップショット取得の間に別ファイルへ差し替わったため、新ファイルを基準にしない。
        invalidateOnQueue(reason: .executableChanged)
        return false
      }
      baselineFile = snapshot.identity
      baselineDigest = snapshot.digest
      return true
    case .missing:
      invalidateOnQueue(reason: .executableMissing)
      return false
    case .error:
      return false
    }
  }

  private func installFileWatchersOnQueue() {
    let oldSources = stateLock.withLock { () -> [any DispatchSourceProtocol] in
      let current = shared.fileSources
      shared.fileSources = []
      return current
    }
    for source in oldSources {
      source.cancel()
    }
    let parentPath = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
    attachFileWatcher(path: executablePath, mask: [.delete, .rename, .write, .revoke])
    attachFileWatcher(path: parentPath, mask: [.write, .delete, .rename, .revoke])
  }

  private func attachFileWatcher(path: String, mask: DispatchSource.FileSystemEvent) {
    let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
    guard descriptor >= 0 else { return }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: mask, queue: queue)
    source.setEventHandler { [weak self] in
      _ = self?.evaluateOnQueue(forceSignatureCheck: true)
    }
    source.setCancelHandler { close(descriptor) }
    registerFileSource(source)
  }

  private func ensureTimerInstalledOnQueue() {
    let alreadyInstalled = stateLock.withLock { shared.timerSource != nil }
    guard !alreadyInstalled else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    let interval = Self.dispatchInterval(from: filePollInterval)
    let leeway = Self.leewayInterval(from: filePollInterval)
    timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
    timer.setEventHandler { [weak self] in
      self?.handleTimerTickOnQueue()
    }
    // DispatchSource は resume 前に cancel するとクラッシュするため、必ず先に resume する。
    timer.resume()
    let registered = stateLock.withLock { () -> Bool in
      guard !shared.stopped, shared.invalidatedReason == nil, shared.timerSource == nil else {
        return false
      }
      shared.timerSource = timer
      return true
    }
    if !registered {
      timer.cancel()
    }
  }

  private func registerFileSource(_ source: any DispatchSourceProtocol) {
    source.resume()
    let registered = stateLock.withLock { () -> Bool in
      guard !shared.stopped, shared.invalidatedReason == nil else { return false }
      shared.fileSources.append(source)
      return true
    }
    if !registered {
      source.cancel()
    }
  }

  private func handleTimerTickOnQueue() {
    guard prepareOnQueueIfNeeded() else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    let signatureIntervalNanos = Self.nanoseconds(from: signaturePollInterval)
    let periodicSignatureDue = initialCodeSignature == .valid
      && now >= lastSignatureCheckNanoseconds
      && (now - lastSignatureCheckNanoseconds) >= signatureIntervalNanos
    _ = evaluateOnQueue(forceSignatureCheck: periodicSignatureDue)
  }

  /// 現在のファイル状態と署名を評価し、この時点でタップ許可してよければ true を返す。
  private func evaluateOnQueue(forceSignatureCheck: Bool) -> Bool {
    guard !isStoppedOrInvalidated(), let baselineFile else { return false }
    let currentFile = fileIdentityReader(executablePath)
    let fileChanged: Bool
    switch currentFile {
    case .present(let identity): fileChanged = identity != baselineFile
    case .missing, .error: fileChanged = true
    }
    let currentSignature: CodeSignatureStatus
    if forceSignatureCheck || fileChanged {
      lastSignatureCheckNanoseconds = DispatchTime.now().uptimeNanoseconds
      currentSignature = codeSignatureCheck()
    } else {
      currentSignature = initialCodeSignature
    }
    var verifiedFile = currentFile
    var contentMatches: Bool?
    if fileChanged, case .present = currentFile, currentSignature == .valid, let baselineDigest {
      switch fileSnapshotReader(executablePath) {
      case .present(let snapshot):
        verifiedFile = .present(snapshot.identity)
        contentMatches = snapshot.digest == baselineDigest
      case .missing:
        invalidateOnQueue(reason: .executableMissing)
        return false
      case .error:
        contentMatches = nil
      }
    }
    switch ExecutableIntegrityPolicy.evaluate(
      initialFile: baselineFile,
      currentFile: verifiedFile,
      initialCodeSignature: initialCodeSignature,
      currentCodeSignature: currentSignature,
      contentMatchesBaseline: contentMatches) {
    case .valid(let updatedBaseline):
      if let updatedBaseline {
        self.baselineFile = updatedBaseline
        // 同一内容コピー等で inode が変わった場合、新ファイルに対する監視を張り直す。
        installFileWatchersOnQueue()
      }
      stateLock.withLock {
        if !shared.stopped, shared.invalidatedReason == nil { shared.latestCheckAllowed = true }
      }
      notifyRecoveredIfNeededOnQueue()
      return true
    case .deferred:
      wasDeferred = true
      let becameDeferred = stateLock.withLock { () -> Bool in
        let wasAllowed = shared.latestCheckAllowed
        shared.latestCheckAllowed = false
        return wasAllowed && !shared.stopped && shared.invalidatedReason == nil
      }
      if becameDeferred, let onDeferred {
        Task { @MainActor [weak self] in
          guard let self, !self.isStoppedOrInvalidated(), !self.isHotkeysAllowed else { return }
          onDeferred()
        }
      }
      return false
    case .invalidated(let reason):
      invalidateOnQueue(reason: reason)
      return false
    }
  }

  private func notifyRecoveredIfNeededOnQueue() {
    guard wasDeferred, !isStoppedOrInvalidated() else { return }
    wasDeferred = false
    guard let onRecovered else { return }
    Task { @MainActor [weak self] in
      guard let self, !self.isStoppedOrInvalidated() else { return }
      onRecovered()
    }
  }

  private func invalidateOnQueue(reason: ExecutableInvalidationReason) {
    let transition = stateLock.withLock {
      () -> ([any DispatchSourceProtocol], [CheckedContinuation<Bool, Never>])? in
      guard !shared.stopped, shared.invalidatedReason == nil else { return nil }
      shared.invalidatedReason = reason
      shared.latestCheckAllowed = false
      var current = shared.fileSources
      if let timer = shared.timerSource { current.append(timer) }
      shared.fileSources = []
      shared.timerSource = nil
      let pending = Array(shared.pendingVerifications.values)
      shared.pendingVerifications = [:]
      return (current, pending)
    }
    guard let (sourcesToCancel, continuations) = transition else { return }
    for source in sourcesToCancel {
      source.cancel()
    }
    for continuation in continuations {
      continuation.resume(returning: false)
    }
    Task { @MainActor [weak self, onInvalidated] in
      guard let self, !self.isStopped() else { return }
      onInvalidated(reason)
    }
  }

  private func resolveVerification(id: UInt64, result: Bool) {
    let continuation = stateLock.withLock { shared.pendingVerifications.removeValue(forKey: id) }
    continuation?.resume(returning: result)
  }

  private func isStopped() -> Bool {
    stateLock.withLock { shared.stopped }
  }

  private func isStoppedOrInvalidated() -> Bool {
    stateLock.withLock { shared.stopped || shared.invalidatedReason != nil }
  }

  static func currentExecutablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 else { return Bundle.main.executablePath }
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return Bundle.main.executablePath }
    let raw = buffer.withUnsafeBufferPointer { pointer -> String in
      guard let base = pointer.baseAddress else { return "" }
      return String(cString: base)
    }
    guard !raw.isEmpty else { return Bundle.main.executablePath }
    return URL(fileURLWithPath: raw).standardizedFileURL.path
  }

  static func readFileIdentity(atPath path: String) -> ExecutableFileReadResult {
    var info = stat()
    while true {
      if stat(path, &info) == 0 {
        guard let identity = makeIdentity(from: info) else { return .missing }
        return .present(identity)
      }
      let code = errno
      if code == EINTR { continue }
      if code == ENOENT || code == ENOTDIR { return .missing }
      return .error(code)
    }
  }

  /// 単一のファイル記述子から属性と SHA-256 を同時に取得し、計算前後で属性とパスの同一性を照合する。
  static func readFileSnapshot(atPath path: String) -> SnapshotReadResult {
    // FIFO 等へ差し替えられても監視キューがブロックしないよう O_NONBLOCK で開いて種別を確認する。
    let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else {
      let code = errno
      return (code == ENOENT || code == ENOTDIR) ? .missing : .error(code)
    }
    defer { close(descriptor) }
    var beforeInfo = stat()
    guard fstat(descriptor, &beforeInfo) == 0 else {
      let code = errno
      return (code == ENOENT || code == ENOTDIR) ? .missing : .error(code)
    }
    guard let before = makeIdentity(from: beforeInfo) else { return .missing }
    var hasher = SHA256()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
      let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
      if count > 0 {
        buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
      } else if count == 0 {
        break
      } else {
        let code = errno
        if code == EINTR { continue }
        return .error(code)
      }
    }
    var afterInfo = stat()
    guard fstat(descriptor, &afterInfo) == 0 else { return .error(errno) }
    guard let after = makeIdentity(from: afterInfo), after == before else { return .error(EAGAIN) }
    switch readFileIdentity(atPath: path) {
    case .present(let atPath) where atPath == before:
      return .present(FileSnapshot(identity: before, digest: Data(hasher.finalize())))
    case .present:
      return .error(EAGAIN)
    case .missing:
      return .missing
    case .error(let code):
      return .error(code)
    }
  }

  private static func makeIdentity(from info: stat) -> ExecutableFileIdentity? {
    guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
    return ExecutableFileIdentity(
      device: info.st_dev,
      inode: info.st_ino,
      size: info.st_size,
      modified: .init(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec))
  }

  static func currentCodeSignatureStatus() -> CodeSignatureStatus {
    var code: SecCode?
    let copyStatus = SecCodeCopySelf(SecCSFlags(), &code)
    if copyStatus == errSecCSUnsigned { return .unsigned }
    guard copyStatus == errSecSuccess, let code else { return .invalid(copyStatus) }
    let validStatus = SecCodeCheckValidity(code, SecCSFlags(), nil)
    if validStatus == errSecSuccess { return .valid }
    if validStatus == errSecCSUnsigned { return .unsigned }
    return .invalid(validStatus)
  }

  private static func nanoseconds(from duration: Duration) -> UInt64 {
    let (seconds, attoseconds) = duration.components
    guard seconds >= 0, attoseconds >= 0 else { return 0 }
    let secNanos = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
    let subNanos = UInt64(attoseconds / 1_000_000_000)
    guard !secNanos.overflow else { return UInt64.max }
    let sum = secNanos.partialValue.addingReportingOverflow(subNanos)
    return sum.overflow ? UInt64.max : sum.partialValue
  }

  private static func dispatchInterval(from duration: Duration) -> DispatchTimeInterval {
    let nanos = min(nanoseconds(from: duration), UInt64(Int.max))
    return .nanoseconds(Int(max(nanos, 1_000_000)))
  }

  private static func leewayInterval(from duration: Duration) -> DispatchTimeInterval {
    let nanos = min(nanoseconds(from: duration) / 5, 500_000_000)
    return .nanoseconds(Int(max(nanos, 1_000_000)))
  }
}
