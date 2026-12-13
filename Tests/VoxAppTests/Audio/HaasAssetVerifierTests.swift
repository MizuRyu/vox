import CryptoKit
import Foundation
import Testing
import VoxCore
@testable import VoxApp

@Suite("Haas: 検証済みファイルの再利用")
struct HaasAssetVerifierTests {
  private actor RuntimeDownload {
    var requests: [URL] = []
    let archive: URL
    let interruptFirst: Bool

    init(archive: URL, interruptFirst: Bool) {
      self.archive = archive
      self.interruptFirst = interruptFirst
    }

    func fetch(_ url: URL) throws -> URL {
      requests.append(url)
      guard url == HaasAssets.runtimeURL else { throw HaasError.downloadFailed }
      if interruptFirst && requests.count == 1 { throw CancellationError() }
      let copy = archive.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
      try FileManager.default.copyItem(at: archive, to: copy)
      return copy
    }
  }

  @Test("2Bモデルを10Mbpsで転送できる総時間を確保し、無通信の待機は60秒に保つ")
  func largeModelDownloadTimeout() {
    let configuration = HaasAssets.downloadConfiguration
    #expect(configuration.timeoutIntervalForRequest == 60)
    #expect(configuration.timeoutIntervalForResource == 3600)
    #expect(configuration.timeoutIntervalForResource > 1_223_161_888.0 * 8 / 10_000_000)
  }

  @Test("旧キャッシュの対話モデルとVADを保持し、展開に成功したランタイムだけを配置する",
    arguments: [(false, false), (true, false), (false, true)])
  func migrateCachedDialogueModel(interruptFirst: Bool, missingLibrary: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-migration-\(UUID().uuidString)")
    let cache = root.appendingPathComponent("haas-v1-q4")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = Data("new worker".utf8)
    let library = Data("new library".utf8)
    let weights = Data("cached dialogue weights".utf8)
    let vad = Data("cached VAD weights".utf8)
    let binaryFile = root.appendingPathComponent("speech")
    let libraryFile = root.appendingPathComponent("libspeech.4.dylib")
    let archive = root.appendingPathComponent("runtime.zip")
    try binary.write(to: binaryFile)
    try library.write(to: libraryFile)
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.arguments = ["-jq", archive.path, binaryFile.path] + (missingLibrary ? [] : [libraryFile.path])
    try zip.run()
    zip.waitUntilExit()
    try #require(zip.terminationStatus == 0)
    func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    let digests = HaasAssets.RuntimeDigests(executable: digest(binary), library: digest(library),
      archive: digest(try Data(contentsOf: archive)), vad: digest(vad))
    let download = RuntimeDownload(archive: archive, interruptFirst: interruptFirst)
    let assets = HaasAssets(root: cache,
      recognitionModel: SpeechModelAsset(engine: .haas, url: SpeechModelAsset.haas.url, sha256: digest(weights)),
      digests: digests, fetch: { try await download.fetch($0) })
    try Data("old worker".utf8).write(to: cache.appendingPathComponent("speech-0.10.0"))
    try Data("old library".utf8).write(to: cache.appendingPathComponent("libspeech.4.dylib"))
    let oldWeights = cache.appendingPathComponent("Haas-616M-ja-v1.0-dialogue-Q4_K.gguf")
    let oldVAD = cache.appendingPathComponent("silero-vad-309K-v6.2-F32.gguf")
    try weights.write(to: oldWeights)
    try vad.write(to: oldVAD)
    if missingLibrary {
      await #expect(throws: HaasError.invalidAsset) { try await assets.prepare() }
      #expect(!FileManager.default.fileExists(atPath: assets.executable.path))
      return
    }
    if interruptFirst {
      await #expect(throws: CancellationError.self) { try await assets.prepare() }
      #expect(await download.requests == [HaasAssets.runtimeURL])
      #expect(try Data(contentsOf: oldWeights) == weights)
      #expect(try Data(contentsOf: oldVAD) == vad)
    }
    try await assets.prepare()
    try await assets.prepare(allowDownload: false)
    #expect(await download.requests == Array(repeating: HaasAssets.runtimeURL, count: interruptFirst ? 2 : 1))
    #expect(try Data(contentsOf: assets.executable) == binary)
    #expect(try Data(contentsOf: assets.library) == library)
    #expect(try Data(contentsOf: assets.model) == weights)
    #expect(try Data(contentsOf: assets.vadModel) == vad)
  }

  @Test("対話モデルを既存のHaasキャッシュに配置する")
  func pinnedDialogueAsset() {
    let model = HaasAssets.standard().model
    #expect(model.path.hasSuffix("/models/haas-v1-q4/Haas-616M-ja-v1.0-dialogue-Q4_K.gguf"))
    #expect(SpeechModelAsset.haas.url.absoluteString ==
      "https://github.com/MizuRyu/vox/releases/download/model-haas-ja-v1.0-dialogue-q4-r1/\(model.lastPathComponent)")
  }

  @Test("3モデルの重みを固定し、実行ファイル・VAD・ライブラリは共有する")
  func localModelManifest() throws {
    let models = SpeechEngine.allCases.compactMap(SpeechModelAsset.model(for:))
    #expect(models.map(\.engine) == [.haas, .cohere2b, .cohereNano])
    let assets = models.map(HaasAssets.standard)
    #expect(Set(assets.map(\.model)).count == 3)
    #expect(Set(models.map(\.sha256)).count == 3)
    #expect(Set(assets.map(\.executable)).count == 1)
    #expect(Set(assets.map(\.vadModel)).count == 1)
    #expect(Set(assets.map(\.library)).count == 1)
    let hashes = models.map(\.sha256) + [HaasAssets.archiveSHA256, HaasAssets.runtimeSHA256, HaasAssets.vadSHA256, HaasAssets.librarySHA256]
    #expect(hashes.allSatisfy { $0.wholeMatch(of: /[0-9a-f]{64}/) != nil })
    for asset in assets {
      let base = ["worker", asset.model.path, "--threads", "4"]
      if asset.recognitionModel.engine == .haas {
        #expect(asset.workerArguments == base)
      } else {
        #expect(asset.recognitionModel.url.path.contains(/\/resolve\/[0-9a-f]{40}\//))
        #expect(asset.workerArguments == base + ["--language", "ja", "--transcript-mode", "verbatim"])
      }
    }
  }

  @Test("先読みは未取得のモデルをダウンロードしない")
  func cachedPreparationDoesNotDownload() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-cached-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let assets = HaasAssets(root: root)
    await #expect(throws: HaasError.invalidAsset) { try await assets.prepare(allowDownload: false) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test("検証を再利用しても、同じサイズと更新日時に戻した改変を見逃さない")
  func changedContentsAreRejected() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-asset-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("model")
    let original = Data("alpha".utf8)
    let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
    try original.write(to: file)
    let date = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
    let verifier = HaasAssetVerifier()
    #expect(try await verifier.matches(file, sha256: digest))
    #expect(try await verifier.matches(file, sha256: digest))
    let handle = try FileHandle(forWritingTo: file)
    try handle.write(contentsOf: Data("bravo".utf8))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    #expect(try await !verifier.matches(file, sha256: digest))
    try original.write(to: file, options: .atomic)
    #expect(try await verifier.matches(file, sha256: digest))
    #expect(try await !verifier.matches(file, sha256: String(repeating: "0", count: 64)))
  }
}
