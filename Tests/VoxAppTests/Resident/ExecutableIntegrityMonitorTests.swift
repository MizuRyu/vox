import Darwin
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Suite("Resident: 実行ファイル整合性監視")
struct ExecutableIntegrityMonitorTests {
  private final class SignatureState: @unchecked Sendable {
    private let lock = NSLock()
    private var status: CodeSignatureStatus

    init(_ status: CodeSignatureStatus) {
      self.status = status
    }

    func get() -> CodeSignatureStatus {
      lock.withLock { status }
    }

    func set(_ value: CodeSignatureStatus) {
      lock.withLock { status = value }
    }
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func current() -> Int {
      lock.withLock { value }
    }

    func next() -> Int {
      lock.withLock {
        value += 1
        return value
      }
    }
  }

  @MainActor
  private final class Recorder {
    var reasons: [ExecutableInvalidationReason] = []
    var deferredCount = 0
    var recoveredCount = 0
  }

  private func makeTempDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "vox-integrity-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  private func makeMonitor(
    path: String,
    signature: @escaping @Sendable () -> CodeSignatureStatus = { .unsigned },
    fileIdentityReader: @escaping @Sendable (String) -> ExecutableFileReadResult =
      ExecutableIntegrityMonitor.readFileIdentity(atPath:),
    fileSnapshotReader: @escaping @Sendable (String) -> ExecutableIntegrityMonitor.SnapshotReadResult =
      ExecutableIntegrityMonitor.readFileSnapshot(atPath:),
    filePollInterval: Duration = .milliseconds(50),
    signaturePollInterval: Duration = .seconds(30),
    recorder: Recorder
  ) -> ExecutableIntegrityMonitor {
    ExecutableIntegrityMonitor(
      executablePath: path,
      codeSignatureCheck: signature,
      fileIdentityReader: fileIdentityReader,
      fileSnapshotReader: fileSnapshotReader,
      filePollInterval: filePollInterval,
      signaturePollInterval: signaturePollInterval,
      onInvalidated: { reason in recorder.reasons.append(reason) },
      onDeferred: { recorder.deferredCount += 1 },
      onRecovered: { recorder.recoveredCount += 1 })
  }

  private func waitUntil(
    timeout: Duration = .seconds(3), condition: @escaping @MainActor () -> Bool
  ) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
  }

  @Test("実行ファイルのアトミック差し替えで署名が失効したら 1 回だけ通知する")
  func detectsAtomicReplacementOnce() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let signature = SignatureState(.valid)
    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path, signature: { signature.get() }, recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())

    signature.set(.invalid(-67034))
    let replacement = root.appendingPathComponent("Vox.new")
    try Data("v2-longer".utf8).write(to: replacement)
    _ = try FileManager.default.replaceItemAt(binary, withItemAt: replacement)

    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "差し替えを検知しなかった")
    #expect(recorder.reasons == [.codeSignatureInvalid(-67034)])
    #expect(!monitor.isValid)

    // 続けて削除しても二重に通知しない。
    try FileManager.default.removeItem(at: binary)
    #expect(!(await monitor.verifyNow()))
    #expect(recorder.reasons.count == 1)
  }

  @Test("署名済みプロセスで同一内容の置換や mtime 更新だけは誤終了せず、張り直した新 inode 監視でその場書き換えを検知する")
  func signedProcessSurvivesIdenticalReplaceAndReattachesWatcher() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let signature = SignatureState(.valid)
    let recorder = Recorder()
    // ポーリング周期をテスト待機上限より十分長くし、新 inode への watcher 張り直し自体を検証する。
    let monitor = makeMonitor(
      path: binary.path,
      signature: { signature.get() },
      filePollInterval: .seconds(60),
      signaturePollInterval: .seconds(60),
      recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())

    // 同一内容コピーで inode が変わっても署名が valid なら継続し、新 inode へ監視を張り直す。
    let identicalCopy = root.appendingPathComponent("Vox.copy")
    try Data("v1".utf8).write(to: identicalCopy)
    _ = try FileManager.default.replaceItemAt(binary, withItemAt: identicalCopy)
    #expect(await monitor.verifyNow())
    #expect(recorder.reasons.isEmpty)
    #expect(monitor.isValid)

    // 親ディレクトリを変えずに新 inode をその場書き換えし、張り直したファイル監視だけで検知することを確認する。
    signature.set(.invalid(-67034))
    let handle = try FileHandle(forWritingTo: binary)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data("v2-in-place".utf8))
    try handle.close()

    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "新 inode への監視張り直し後にその場書き換えを検知しなかった")
    #expect(recorder.reasons == [.codeSignatureInvalid(-67034)])
  }

  @Test("起動時の stat 一時エラーでは終了せず保留し、回復後に自動復旧通知を出す")
  func transientStartupStatErrorDefersUntilRecovered() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let failRead = SignatureState(.invalid(EACCES))
    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .valid },
      fileIdentityReader: { path in
        if case .invalid(let err) = failRead.get() { return .error(err) }
        return ExecutableIntegrityMonitor.readFileIdentity(atPath: path)
      },
      fileSnapshotReader: { path in
        if case .invalid(let err) = failRead.get() { return .error(err) }
        return ExecutableIntegrityMonitor.readFileSnapshot(atPath: path)
      },
      filePollInterval: .milliseconds(30),
      recorder: recorder)
    defer { monitor.stop() }

    #expect(!(await monitor.verifyNow()))
    #expect(monitor.isValid, "一時エラーだけで失効終了にしてしまった")
    #expect(recorder.reasons.isEmpty)
    #expect(recorder.recoveredCount == 0)

    // ポーリングで一時エラーが解消したら自動で onRecovered が呼ばれる。
    failRead.set(.valid)
    let recovered = await waitUntil { recorder.recoveredCount >= 1 }
    #expect(recovered, "一時エラー解消後の自動復旧通知が届かなかった")
    #expect(await monitor.verifyNow())
    #expect(monitor.isValid)
    #expect(recorder.reasons.isEmpty)

    // 基準確立後の stat 一時エラーでも終了せず、onDeferred 通知と直列化ゲートでタップ操作を拒否する。
    failRead.set(.invalid(EACCES))
    #expect(!(await monitor.verifyNow()))
    #expect(monitor.isValid)
    #expect(!monitor.isHotkeysAllowed)
    var ranWhileDeferred = false
    let deferredResult = monitor.performIfHotkeysAllowed {
      ranWhileDeferred = true
      return true
    }
    #expect(deferredResult == nil && !ranWhileDeferred, "保留中なのにタップ操作を実行した")
    let deferredNotified = await waitUntil { recorder.deferredCount >= 1 }
    #expect(deferredNotified, "基準確立後の一時エラーで onDeferred が通知されなかった")
    #expect(recorder.reasons.isEmpty)

    let recoveredBefore = recorder.recoveredCount
    failRead.set(.valid)
    let recoveredAgain = await waitUntil { recorder.recoveredCount > recoveredBefore }
    #expect(recoveredAgain, "一時エラー解消後の自動復旧通知が再度届かなかった")
    #expect(await monitor.verifyNow())
    #expect(monitor.isValid)
    #expect(monitor.isHotkeysAllowed)
    let recoveredResult = monitor.performIfHotkeysAllowed { true }
    #expect(recoveredResult == true, "復旧後なのにタップ操作が拒否された")
  }

  @Test("init から初回スナップショット取得の間に差し替わったファイルは新基準にせず拒否する")
  func rejectsReplacementBetweenInitAndFirstSnapshot() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1-original".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .valid },
      recorder: recorder)
    defer { monitor.stop() }

    // start / verifyNow より前に別ファイルへ差し替える。
    let replacement = root.appendingPathComponent("Vox.v2")
    try Data("v2-replaced".utf8).write(to: replacement)
    _ = try FileManager.default.replaceItemAt(binary, withItemAt: replacement)

    #expect(!(await monitor.verifyNow()))
    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired)
    #expect(recorder.reasons == [.executableChanged])
    #expect(!monitor.isValid)
  }

  @Test("未署名プロセスで起動時 stat 一時エラーが起きた場合は差し替え後ファイルを基準に採用しない")
  func unsignedStartupStatErrorNeverAdoptsLaterFileAsBaseline() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let failRead = SignatureState(.invalid(EACCES))
    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .unsigned },
      fileIdentityReader: { path in
        if case .invalid(let err) = failRead.get() { return .error(err) }
        return ExecutableIntegrityMonitor.readFileIdentity(atPath: path)
      },
      recorder: recorder)
    defer { monitor.stop() }

    failRead.set(.valid)
    #expect(!(await monitor.verifyNow()))
    #expect(monitor.isValid)
    #expect(recorder.reasons.isEmpty)
  }

  @Test("FIFO へ差し替えられても readFileSnapshot はブロックせず missing を返す")
  func fifoPathDoesNotBlockSnapshotRead() throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let fifo = root.appendingPathComponent("Vox")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    #expect(ExecutableIntegrityMonitor.readFileSnapshot(atPath: fifo.path) == .missing)
  }

  @Test("動的署名が valid のままでもファイル内容が変わっていれば executableChanged を検知する")
  func detectsChangedContentEvenWhenDynamicSignatureStaysValid() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1-body".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .valid },
      filePollInterval: .seconds(60),
      signaturePollInterval: .seconds(60),
      recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())

    let handle = try FileHandle(forWritingTo: binary)
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data("v2-body-changed".utf8))
    try handle.close()

    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "署名 valid のまま内容変更された実行ファイルを検知しなかった")
    #expect(recorder.reasons == [.executableChanged])
    #expect(!monitor.isValid)
  }

  @Test("並行する verifyNow は各要求ごとに最新結果を評価し、前の成功を流用しない")
  func concurrentVerifyNowEvaluatesIndependently() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let counter = Counter()
    let releaseFirstCheck = DispatchSemaphore(value: 0)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: {
        let count = counter.next()
        // 1回目: prepareOnQueueIfNeeded の初期チェック、2回目: 1つ目の verifyNow の評価
        if count == 2 {
          releaseFirstCheck.wait()
          return .valid
        }
        // 3回目以降（2つ目の verifyNow の評価）で失効させる。
        return count >= 3 ? .invalid(-67034) : .valid
      },
      filePollInterval: .seconds(60),
      signaturePollInterval: .seconds(60),
      recorder: recorder)
    defer { monitor.stop() }

    let first = Task { await monitor.verifyNow() }
    let entered = await waitUntil { counter.current() >= 2 }
    #expect(entered)
    let second = Task { await monitor.verifyNow() }
    let bothRegistered = await waitUntil { monitor.pendingVerificationCount >= 2 }
    #expect(bothRegistered)
    releaseFirstCheck.signal()

    let firstResult = await first.value
    let secondResult = await second.value
    #expect(firstResult, "1つ目の検証は失効前なので true のはず")
    #expect(!secondResult, "2つ目の検証が前の成功結果を流用した")
    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired)
    #expect(recorder.reasons == [.codeSignatureInvalid(-67034)])
  }

  @Test("起動時から動的署名が -67034 の場合は初回 verifyNow で即座に拒否する")
  func rejectsInitialCodeSignatureMismatch() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path, signature: { .invalid(-67034) }, recorder: recorder)
    defer { monitor.stop() }

    #expect(!(await monitor.verifyNow()))
    #expect(!monitor.isValid)
    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired)
    #expect(recorder.reasons == [.codeSignatureInvalid(-67034)])
  }

  @Test("実行ファイルの削除と親ディレクトリの移動を検知する")
  func detectsDeletionAndBundleMove() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let appDir = root.appendingPathComponent("Vox.app/Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
    let binary = appDir.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(path: binary.path, signature: { .valid }, recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())

    let movedBundle = root.appendingPathComponent("Vox.old.app", isDirectory: true)
    try FileManager.default.moveItem(
      at: root.appendingPathComponent("Vox.app", isDirectory: true), to: movedBundle)

    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "バンドルの移動を検知しなかった")
    #expect(recorder.reasons == [.executableMissing])
  }

  @Test("上位ディレクトリのシンボリックリンク切替を検知する")
  func detectsParentDirectorySymlinkRetarget() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let bundleV1 = root.appendingPathComponent("store-v1/Vox.app/Contents/MacOS", isDirectory: true)
    let bundleV2 = root.appendingPathComponent("store-v2/Vox.app/Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: bundleV1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bundleV2, withIntermediateDirectories: true)
    try Data("v1".utf8).write(to: bundleV1.appendingPathComponent("Vox"))
    try Data("v2-new".utf8).write(to: bundleV2.appendingPathComponent("Vox"))

    let appLink = root.appendingPathComponent("Vox.app", isDirectory: true)
    try FileManager.default.createSymbolicLink(
      at: appLink, withDestinationURL: root.appendingPathComponent("store-v1/Vox.app"))
    let binaryViaLink = appLink.appendingPathComponent("Contents/MacOS/Vox")

    let recorder = Recorder()
    let monitor = makeMonitor(path: binaryViaLink.path, signature: { .unsigned }, recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())

    try FileManager.default.removeItem(at: appLink)
    try FileManager.default.createSymbolicLink(
      at: appLink, withDestinationURL: root.appendingPathComponent("store-v2/Vox.app"))

    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "上位シンボリックリンクの切り替えを検知しなかった")
    #expect(recorder.reasons == [.executableChanged])
  }

  @Test("起動時に有効だったコード署名が後から失効したら検知する")
  func detectsCodeSignatureInvalidation() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let signature = SignatureState(.valid)
    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { signature.get() },
      filePollInterval: .milliseconds(40),
      signaturePollInterval: .milliseconds(40),
      recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())
    #expect(recorder.reasons.isEmpty)

    signature.set(.invalid(-67030))
    let fired = await waitUntil { !recorder.reasons.isEmpty }
    #expect(fired, "コード署名失効を検知しなかった")
    #expect(recorder.reasons == [.codeSignatureInvalid(-67030)])
  }

  @Test("起動時に未署名の実行ファイルは変化が無ければ失効扱いしない")
  func unsignedExecutableDoesNotFalseTrigger() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .unsigned },
      filePollInterval: .milliseconds(30),
      signaturePollInterval: .milliseconds(30),
      recorder: recorder)
    defer { monitor.stop() }
    #expect(await monitor.verifyNow())
    #expect(await monitor.verifyNow())
    #expect(recorder.reasons.isEmpty)
    #expect(monitor.isValid)
  }

  /// MainActor を手放さずにバックグラウンド側の失効完了を待ち、通知タスク実行前に stop() する。
  private func stopBeforeMainActorDelivery(_ monitor: ExecutableIntegrityMonitor) -> Bool {
    let deadline = Date().addingTimeInterval(2)
    while monitor.isValid && Date() < deadline {
      Thread.sleep(forTimeInterval: 0.002)
    }
    guard !monitor.isValid else { return false }
    Thread.sleep(forTimeInterval: 0.01)
    monitor.stop()
    return true
  }

  @Test("失効通知を MainActor へ投入した直後に stop すると保留中の通知を抑止する")
  func stopSuppressesPendingNotification() async throws {
    let root = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("Vox")
    try Data("v1".utf8).write(to: binary)

    let recorder = Recorder()
    let monitor = makeMonitor(
      path: binary.path,
      signature: { .invalid(-67034) },
      recorder: recorder)
    monitor.start()

    #expect(stopBeforeMainActorDelivery(monitor))
    try? await Task.sleep(for: .milliseconds(50))
    #expect(recorder.reasons.isEmpty)
  }
}
