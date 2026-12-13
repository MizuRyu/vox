import CryptoKit
import Darwin
import Foundation
import VoxCore

enum HaasError: Error, CustomStringConvertible {
  case downloadFailed
  case invalidAsset
  case workerUnavailable
  case invalidResponse
  case timedOut
  case recognitionFailed
  case audioBacklog

  var description: String {
    switch self {
    case .downloadFailed: "音声認識モデルを取得できませんでした。接続を確認するか、設定でAppleに切り替えてください"
    case .invalidAsset: "音声認識のファイルを検証できませんでした。モデルを取得し直すか、設定でAppleに切り替えてください"
    case .workerUnavailable: "音声認識を起動できませんでした。設定でAppleに切り替えてください"
    case .invalidResponse: "音声認識の応答を読み取れませんでした。録音をやり直すか、設定でAppleに切り替えてください"
    case .timedOut: "音声認識の応答がありません。録音をやり直すか、設定でAppleに切り替えてください"
    case .recognitionFailed: "音声を認識できませんでした。録音をやり直すか、設定でAppleに切り替えてください"
    case .audioBacklog: "音声認識の処理が音声に追いつきません。設定でAppleに切り替えてください"
    }
  }
}

struct SpeechModelAsset: Sendable {
  let engine: SpeechEngine
  let url: URL
  let sha256: String

  static let haas = Self(engine: .haas, url: URL(string:
    "https://github.com/MizuRyu/vox/releases/download/model-haas-ja-v1.0-dialogue-q4-r1/Haas-616M-ja-v1.0-dialogue-Q4_K.gguf")!,
    sha256: "514cb8ad2ee23833153ab8329bad3af50edc645c05e36cd516afca22bd61e91d")

  static let cohere2b = Self(engine: .cohere2b, url: URL(string:
    "https://huggingface.co/sakasegawa/cohere-transcribe-2.0-GGUF/resolve/2216e3e003943341daeebb0bdcd82cf9f749c188/"
      + "cohere-transcribe-2.1B-v2.0-Q4_K.gguf")!,
    sha256: "f211ccfaa8babe6765906848b49d4e348d40f7132cae4634ba68664f440615c2")

  static let cohereNano = Self(engine: .cohereNano, url: URL(string:
    "https://huggingface.co/sakasegawa/cohere-transcribe-2.0-nano-GGUF/resolve/4155e4a616703c5ca9c62e75b3fb73c12abaaecf/"
      + "cohere-transcribe-456M-v2.0-Q4_K.gguf")!,
    sha256: "12e2d898e7df4261f96333448478e64f96d28c9d6543a2561021d9fd79349078")

  static func model(for engine: SpeechEngine) -> Self? {
    switch engine {
    case .haas: .haas
    case .cohere2b: .cohere2b
    case .cohereNano: .cohereNano
    case .apple: nil
    }
  }
}

/// 配布物を固定し、音声を含まない取得だけを行う。呼び出しは HaasWorker の actor 上。
struct HaasAssets: Sendable {
  private static let verifier = HaasAssetVerifier()
  static let runtimeSHA256 = "f62cd915392e57017a4155a9786c11b486a8f66a23c4c9398045ac79c9c35605"
  static let archiveSHA256 = "b1b75241d7a925b65568080520bf488e3c2664afb475ee92a6d1af0ed5c16a88"
  static let librarySHA256 = "5dfbcfe18c87154934213d65d8c1a5cb11b7a6e5c596e25c100f1bdc25d8454b"
  static let vadSHA256 = "2fc312514e5fc4fa4ffd02b25c76a4853fa4130e8fb9777d01502183b01238cb"
  static let vadName = "silero-vad-309K-v6.2-F32.gguf"
  static let vadURL = URL(
    string: "https://huggingface.co/sakasegawa/silero-vad-GGUF/resolve/7fcb7aa2a70c312f8579fc987b3e1cdecf9321ca/silero-vad-309K-v6.2-F32.gguf")!
  static let runtimeURL = URL(
    string: "https://github.com/nyosegawa/speech.cpp/releases/download/v0.14.0/speech-0.14.0-macos-arm64-metal.zip")!

  let root: URL
  let recognitionModel: SpeechModelAsset
  struct RuntimeDigests: Sendable {
    var executable = HaasAssets.runtimeSHA256
    var library = HaasAssets.librarySHA256
    var archive = HaasAssets.archiveSHA256
    var vad = HaasAssets.vadSHA256
  }
  private let digests: RuntimeDigests
  private let fetch: @Sendable (URL) async throws -> URL

  init(
    root: URL, recognitionModel: SpeechModelAsset = .haas, digests: RuntimeDigests = .init(),
    fetch: @escaping @Sendable (URL) async throws -> URL = HaasAssets.fetchDownload
  ) {
    self.root = root
    self.recognitionModel = recognitionModel
    self.digests = digests
    self.fetch = fetch
  }

  var executable: URL { root.appendingPathComponent("speech-0.14.0") }
  var model: URL { root.appendingPathComponent(recognitionModel.url.lastPathComponent) }
  var workerArguments: [String] {
    let base = ["worker", model.path, "--threads", "4"]
    return recognitionModel.engine == .haas ? base : base + ["--language", "ja", "--transcript-mode", "verbatim"]
  }
  var vadModel: URL { root.appendingPathComponent(Self.vadName) }
  private var bundledLibrary: URL? {
    guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
    return Bundle.main.bundleURL.appendingPathComponent("Contents/Frameworks/libspeech.4.dylib")
  }
  var library: URL { bundledLibrary ?? root.appendingPathComponent("libspeech-0.14.0.dylib") }

  static func standard(_ model: SpeechModelAsset = .haas) -> Self {
    Self(root: RecordingStore.standard.root.deletingLastPathComponent().appendingPathComponent("models/haas-v1-q4"),
      recognitionModel: model)
  }

  func prepare(
    allowDownload: Bool = true, onProgress: @Sendable (SpeechPreparationStage) async -> Void = { _ in }
  ) async throws {
    await onProgress(.checkingFiles)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let runtimeMissing = try await !Self.verifier.matches(executable, sha256: digests.executable)
    let libraryMissing = if bundledLibrary == nil {
      try await !Self.verifier.matches(library, sha256: digests.library)
    } else { false }
    if runtimeMissing || libraryMissing {
      guard allowDownload else { throw HaasError.invalidAsset }
      await onProgress(.downloading)
      try await installRuntime()
    }
    guard FileManager.default.fileExists(atPath: library.path) else { throw HaasError.invalidAsset }
    if try await !Self.verifier.matches(model, sha256: recognitionModel.sha256) {
      guard allowDownload else { throw HaasError.invalidAsset }
      await onProgress(.downloading)
      try await download(recognitionModel.url, to: model, sha256: recognitionModel.sha256)
    }
    if try await !Self.verifier.matches(vadModel, sha256: digests.vad) {
      guard allowDownload else { throw HaasError.invalidAsset }
      await onProgress(.downloading)
      try await download(Self.vadURL, to: vadModel, sha256: digests.vad)
    }
    try Task.checkCancellation()
  }

  static func matches(_ file: URL, sha256: String) throws -> Bool {
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      try Task.checkCancellation()
      hash.update(data: chunk)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
  }

  private func installRuntime() async throws {
    let staging = root.appendingPathComponent("install-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
      at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: staging) }
    let archive = staging.appendingPathComponent("runtime.zip")
    try await download(Self.runtimeURL, to: archive, sha256: digests.archive)
    // .app のライブラリは本体と同じ署名で同梱する。非 bundle 実行時だけキャッシュへ展開する。
    let files = bundledLibrary == nil ? ["speech", "libspeech.4.dylib"] : ["speech"]
    try unzip(archive, files: files, into: staging)
    let binary = staging.appendingPathComponent("speech")
    guard try Self.matches(binary, sha256: digests.executable) else { throw HaasError.invalidAsset }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    try replace(binary, at: executable)
    if bundledLibrary == nil {
      let downloadedLibrary = staging.appendingPathComponent("libspeech.4.dylib")
      guard try Self.matches(downloadedLibrary, sha256: digests.library) else { throw HaasError.invalidAsset }
      try replace(downloadedLibrary, at: library)
    }
  }

  private func unzip(_ archive: URL, files: [String], into staging: URL) throws {
    guard !Task.isCancelled else { throw HaasError.invalidAsset }
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    process.arguments = ["-j", "-qq", archive.path] + files + ["-d", staging.path]
    process.standardInput = FileHandle.nullDevice
    // 標準出力と標準エラーを合わせて 4096 バイトまで許容する。
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do { try process.run() } catch { throw HaasError.invalidAsset }
    let reader = output.fileHandleForReading
    var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var bytes = 0
    while process.isRunning {
      guard !Task.isCancelled, ContinuousClock.now < deadline, bytes <= 4096 else {
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        throw HaasError.invalidAsset
      }
      if poll(&event, 1, 5) > 0 { bytes += reader.availableData.count }
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0,
      bytes + reader.readDataToEndOfFile().count <= 4096
    else { throw HaasError.invalidAsset }
  }

  static var downloadConfiguration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 3600
    return configuration
  }

  private static func fetchDownload(_ url: URL) async throws -> URL {
    let session = URLSession(configuration: downloadConfiguration)
    defer { session.invalidateAndCancel() }
    let (temporary, response) = try await session.download(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      try? FileManager.default.removeItem(at: temporary)
      throw HaasError.downloadFailed
    }
    return temporary
  }

  private func download(_ url: URL, to destination: URL, sha256: String) async throws {
    let temporary = try await fetch(url)
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard try Self.matches(temporary, sha256: sha256) else { throw HaasError.invalidAsset }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
    try replace(temporary, at: destination)
  }

  private func replace(_ source: URL, at destination: URL) throws {
    if FileManager.default.fileExists(atPath: destination.path) {
      _ = try FileManager.default.replaceItemAt(destination, withItemAt: source)
    } else {
      try FileManager.default.moveItem(at: source, to: destination)
    }
  }
}

actor HaasAssetVerifier {
  private struct Time: Equatable {
    let seconds: Int
    let nanoseconds: Int
    init(_ value: timespec) { seconds = value.tv_sec; nanoseconds = value.tv_nsec }
  }

  private struct Fingerprint: Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modified: Time
    let changed: Time

    init(_ file: URL) throws {
      var info = stat()
      guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw HaasError.invalidAsset }
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      modified = Time(info.st_mtimespec)
      changed = Time(info.st_ctimespec)
    }
  }

  private struct Entry {
    let digest: String
    let fingerprint: Fingerprint
  }

  private var verified: [URL: Entry] = [:]

  func matches(_ file: URL, sha256: String) throws -> Bool {
    guard FileManager.default.fileExists(atPath: file.path) else {
      verified[file] = nil
      return false
    }
    let before = try Fingerprint(file)
    if let entry = verified[file], entry.digest == sha256, entry.fingerprint == before { return true }
    verified[file] = nil
    guard try HaasAssets.matches(file, sha256: sha256) else { return false }
    guard try Fingerprint(file) == before else { throw HaasError.invalidAsset }
    verified[file] = Entry(digest: sha256, fingerprint: before)
    return true
  }
}
