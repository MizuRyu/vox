import AVFoundation
import Darwin
import Foundation
import Testing
import VoxCore
@testable import VoxApp

@Suite("Haas: worker protocol", .serialized)
struct HaasWorkerTests {
  private actor ProgressLog {
    var stages: [SpeechPreparationStage] = []
    func append(_ stage: SpeechPreparationStage) { stages.append(stage) }
  }

  @Test("読み込んだモデルを再利用するときは、モデル準備の表示を出さない")
  func reusedWorkerDoesNotReportPreparation() async throws {
    let assets = try fixture(mode: "ok")
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, progress in
      await progress(.checkingFiles)
    }, makeVAD: { _ in nil })
    let cold = ProgressLog()
    try await worker.prepare(keywords: "") { await cold.append($0) }
    #expect(await cold.stages == [.checkingFiles, .loadingModel])
    let warm = ProgressLog()
    try await worker.prepare(keywords: "") { await warm.append($0) }
    #expect(await warm.stages.isEmpty)
    await worker.shutdown()
  }

  @Test("取得済みモデルの読み込みと再利用の時間を測る",
    .enabled(if: ProcessInfo.processInfo.environment["VOX_HAAS_STARTUP_PROBE"] == "1"))
  func startupTiming() async throws {
    let assets = HaasAssets.standard()
    for url in [assets.executable, assets.model, assets.vadModel, assets.library] {
      try #require(FileManager.default.fileExists(atPath: url.path))
    }
    let worker = HaasWorker()
    for _ in 0..<3 {
      try await worker.prepare()
      try await worker.prepare()
      await worker.shutdown()
    }
  }

  @Test("CPU用VADはGPUを初期化せず、Metalの環境設定を戻す",
    .enabled(if: ProcessInfo.processInfo.environment["VOX_VAD_LIBRARY"] != nil))
  func cpuOnlyVADStartup() throws {
    let environment = ProcessInfo.processInfo.environment
    let library = URL(fileURLWithPath: try #require(environment["VOX_VAD_LIBRARY"]))
    let model = URL(fileURLWithPath: try #require(environment["VOX_VAD_MODEL"]))
    let previous = getenv("GGML_METAL_DEVICES").map { String(cString: $0) }
    let vad = try HaasVAD(library: library, model: model)
    let handle = try #require(dlopen(library.path, RTLD_NOW | RTLD_LOCAL))
    defer { dlclose(handle) }
    let symbol = try #require(dlsym(handle, "speech_device_count"))
    let count = unsafeBitCast(symbol, to: (@convention(c) () -> Int).self)
    withExtendedLifetime(vad) { #expect(count() == 1, "CPUのVADでGPUの登録・シェーダー準備をしない") }
    #expect(getenv("GGML_METAL_DEVICES").map { String(cString: $0) } == previous)
    #expect(throws: HaasError.self) {
      _ = try HaasVAD(library: library, model: model.deletingLastPathComponent().appendingPathComponent("missing-model.gguf"))
    }
    #expect(getenv("GGML_METAL_DEVICES").map { String(cString: $0) } == previous)
  }

  @Test("Cohereの確定要求は用語を受け取ってもkeywordsを送信しない", arguments: [SpeechModelAsset.cohere2b, .cohereNano])
  func cohereRequests(model: SpeechModelAsset) async throws {
    let assets = try fixture(mode: "ok", model: model)
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    try await worker.prepare(keywords: "試験")
    await worker.setKeywords("追加用語")
    _ = try await worker.transcribe(Data([0, 0]), isFinal: true)
    let file = assets.root.appendingPathComponent("request.json")
    let request = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(request["keywords"] == nil)
    await worker.shutdown()
  }

  @Test("用語は認識要求へ渡し、再利用したワーカーでも次の録音へ持ち越さない")
  func sessionKeywords() async throws {
    let assets = try fixture(mode: "ok")
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    try await worker.prepare(keywords: "Haas\nOrca")
    _ = try await worker.transcribe(Data([0, 0]))
    let file = assets.root.appendingPathComponent("request.json")
    let partial = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(partial["keywords"] == nil)
    _ = try await worker.transcribe(Data([0, 0]), isFinal: true)
    let first = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(first["keywords"] as? String == "Haas\nOrca")
    await worker.resetSession()
    _ = try await worker.transcribe(Data([0, 0]), isFinal: true)
    let second = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(second["keywords"] == nil)
    await worker.shutdown()
  }

  @Test(
    "実モデルのVADで無音・雑音を止め、通常音声と小声は認識へ渡す",
    .enabled(if: ProcessInfo.processInfo.environment["VOX_VAD_AUDIO_ROOT"] != nil))
  func realSpeechGate() async throws {
    let environment = ProcessInfo.processInfo.environment
    let audioRoot = URL(fileURLWithPath: try #require(environment["VOX_VAD_AUDIO_ROOT"]))
    let assets = try fixture(mode: "ok")
    defer { try? FileManager.default.removeItem(at: assets.root) }
    try FileManager.default.linkItem(
      atPath: try #require(environment["VOX_VAD_LIBRARY"]), toPath: assets.library.path)
    try FileManager.default.linkItem(
      atPath: try #require(environment["VOX_VAD_MODEL"]), toPath: assets.vadModel.path)
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in })
    try await worker.prepare(keywords: "Haas")
    let files = try FileManager.default.contentsOfDirectory(at: audioRoot, includingPropertiesForKeys: nil)
      .filter {
        $0.pathExtension == "wav" && ($0.lastPathComponent.hasPrefix("noise-") || $0.lastPathComponent.hasPrefix("short-")
          || $0.lastPathComponent.hasSuffix("-quiet.wav")
          || ["haas", "house", "transcriber", "api", "ledger"].contains($0.deletingPathExtension().lastPathComponent))
      }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    var silence = 0
    var speech = 0
    for (index, file) in files.enumerated() {
      let data = try pcm(file)
      var text = ""
      for end in stride(from: 3200, to: data.count, by: 3200) {
        text = try await worker.transcribe(Data(data.prefix(end)), windowStartFrame: index * 160000)
      }
      text = try await worker.transcribe(data, windowStartFrame: index * 160000, isFinal: true)
      if file.lastPathComponent.hasPrefix("noise-") {
        #expect(text.isEmpty, "雑音をASRへ渡してはいけない")
        silence += 1
      } else {
        #expect(text == "試験", "通常音声と小声を落としてはいけない")
        speech += 1
      }
    }
    #expect(silence == 28 && speech >= 10)
    await worker.shutdown()
    print("OK: vad_stream noise=\(silence) speech=\(speech)")
  }

  private func pcm(_ url: URL) throws -> Data {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    #expect(file.processingFormat.sampleRate == 16000 && file.processingFormat.channelCount == 1)
    return Data(bytes: try #require(buffer.int16ChannelData?[0]), count: Int(buffer.frameLength) * 2)
  }

  @MainActor
  @Test("生成上限の部分本文を破棄し、短い区間の認識と次の給餌を同じワーカーで続ける",
    arguments: ["split", "repeated"])
  func modelLimitContinuesRecording(mode: String) async throws {
    let assets = try fixture(mode: mode, model: .cohereNano)
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    let recognizer = HaasSpeechRecognizer(model: .cohereNano, worker: worker)
    var updates: [String] = []
    recognizer.onUpdate = { if $0.isFinal { updates.append($0.text) } }
    let format = try await recognizer.start(onPreparation: nil)
    let samples: [Int16] = [1, 2, 3, 4, 5]
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 5))
    buffer.frameLength = 5
    let channel = try #require(buffer.int16ChannelData?[0])
    channel.update(from: samples, count: samples.count)
    try recognizer.append(buffer)
    await recognizer.finalizeSegment(reason: .palette)
    buffer.frameLength = 1
    try recognizer.append(buffer)
    try await recognizer.finish()
    #expect(updates == [mode == "split" ? "前半後半" : "後半", "次の発話"])
    await recognizer.abort()
    let lines = try String(contentsOf: assets.root.appendingPathComponent("chunks.jsonl"), encoding: .utf8)
    let chunks = try lines.split(separator: "\n").map { line in
      let fields = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      let encoded = try #require(fields["pcm"] as? String)
      return try #require(Data(base64Encoded: encoded))
    }
    let data = samples.withUnsafeBytes { Data($0) }
    #expect(chunks == [data, Data(data.prefix(4)), Data(data.dropFirst(4)), Data(data.prefix(2))])
  }

  @Test("分割再試行でも1回のtranscribe全体の5秒上限を共有する")
  func modelLimitSharesTotalDeadline() async throws {
    let assets = try fixture(mode: "slowSplit", model: .cohereNano)
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(
      assets: assets, prepareAssets: { _, _ in }, requestTimeout: .milliseconds(300), makeVAD: { _ in nil })
    try await worker.prepare()
    let pcm = Data([1, 0, 2, 0, 3, 0, 4, 0])
    await #expect(throws: HaasError.self) { _ = try await worker.transcribe(pcm) }
    await worker.shutdown()
    try expectStopped(assets)
  }

  @Test("1フレームが生成上限に達しても空PCMを送らず次の発話を継続する")
  func singleFrameModelLimitContinuesWithoutEmptyChunk() async throws {
    let assets = try fixture(mode: "singleLimit", model: .cohereNano)
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    try await worker.prepare()
    let oneFrame = Data([7, 0])
    #expect(try await worker.transcribe(oneFrame) == "")
    #expect(try await worker.transcribe(oneFrame) == "次の発話")
    await worker.shutdown()
    let lines = try String(contentsOf: assets.root.appendingPathComponent("chunks.jsonl"), encoding: .utf8)
    let chunks = try lines.split(separator: "\n").map { line in
      let fields = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      let encoded = try #require(fields["pcm"] as? String)
      return try #require(Data(base64Encoded: encoded))
    }
    #expect(chunks == [oneFrame, oneFrame])
    try expectStopped(assets)
  }

  @MainActor
  @Test("終了通知が来ない場合も破棄は復帰し、旧プロセスが終了するまで再起動とモデル切替を保留する")
  func pendingExitBlocksReplacement() async throws {
    let old = try fixture(mode: "delayedExit")
    defer { try? FileManager.default.removeItem(at: old.root) }
    let next = try fixture(mode: "ok", model: .cohere2b)
    defer { try? FileManager.default.removeItem(at: next.root) }
    let worker = HaasWorker(assets: old, prepareAssets: { _, _ in }, forceKill: { _ in }, makeVAD: { _ in nil })
    let first = HaasSpeechRecognizer(worker: worker)
    let second = HaasSpeechRecognizer(model: .cohere2b,
      worker: HaasWorker(assets: next, prepareAssets: { _, _ in }, makeVAD: { _ in nil }))
    var created: [SpeechEngine] = []
    let lane = SpeechLane { model in
      created.append(model.engine)
      return model.engine == .haas ? first : second
    }
    await lane.setStandbyEngine(.haas)?.value
    await first.prewarm()?.value
    let pid = try childPID(old)
    let start = ContinuousClock.now
    await lane.abort()
    #expect(start.duration(to: .now) < .seconds(2))
    #expect(Darwin.kill(pid, 0) == 0)
    await #expect(throws: HaasError.workerUnavailable) { try await worker.prepare() }
    await lane.setStandbyEngine(.apple)?.value
    await lane.setStandbyEngine(.cohere2b)?.value
    #expect(created == [.haas])
    #expect(!FileManager.default.fileExists(atPath: next.root.appendingPathComponent("child.pid").path))
    try Data().write(to: old.root.appendingPathComponent("release"))
    for _ in 0..<100 where Darwin.kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try expectStopped(old)
    await lane.setStandbyEngine(.cohere2b)?.value
    #expect(created == [.haas, .cohere2b])
    await second.prewarm()?.value
    #expect(try Darwin.kill(childPID(next), 0) == 0)
    await lane.shutdown()
    try expectStopped(next)
  }

  private func fixture(mode: String, model: SpeechModelAsset = .haas) throws -> HaasAssets {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-haas-worker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let assets = HaasAssets(root: root, recognitionModel: model)
    let ready = mode == "protocol" ? 3 : 4
    let version = mode == "version" ? "0.10.0" : "0.14.0"
    let reply: String
    switch mode {
    case "malformed": reply = "printf 'invalid\\n'"
    case "wrong_id": reply = "printf '{\"type\":\"end\",\"id\":\"wrong\",\"text\":\"試験\",\"stop\":\"complete\"}\\n'"
    case "error": reply = "printf '{\"type\":\"error\",\"id\":\"1\"}\\n'"
    case "eof": reply = "exit 0"
    case "hang", "startup": reply = ":"
    case "split", "repeated":
      reply = """
        n=$((n+1)); stop=complete
        case "$n" in
          1) stop=model_limit; text=部分本文 ;;
          2) \(mode == "split" ? "text=前半" : "stop=model_limit; text=反復") ;;
          3) text=後半 ;;
          *) text=次の発話 ;;
        esac
        printf '{"type":"end","id":"%s","text":"%s","stop":"%s"}\\n' "$n" "$text" "$stop"
        """
    case "slowSplit":
      reply = """
        n=$((n+1)); sleep 0.16; stop=complete; text=後半
        [ "$n" -eq 1 ] && stop=model_limit && text=部分本文
        [ "$n" -eq 2 ] && text=前半
        printf '{"type":"end","id":"%s","text":"%s","stop":"%s"}\\n' "$n" "$text" "$stop"
        """
    case "singleLimit":
      reply = """
        n=$((n+1)); stop=complete; text=次の発話
        [ "$n" -eq 1 ] && stop=model_limit && text=部分本文
        printf '{"type":"end","id":"%s","text":"%s","stop":"%s"}\\n' "$n" "$text" "$stop"
        """
    default:
      reply = "n=$((n+1)); printf '{\"type\":\"end\",\"id\":\"%s\",\"text\":\"試験\",\"stop\":\"complete\"}\\n' \"$n\""
    }
    let greeting = mode == "startup" ? ":" : "printf '{\"type\":\"ready\",\"protocol\":\(ready),\"version\":\"\(version)\"}\\n'"
    let logChunks = ["split", "repeated", "singleLimit"].contains(mode)
    let script = """
      #!/bin/sh
      \(mode == "delayedExit" ? "trap '' TERM" : "")
      echo $$ > child.pid
      \(greeting)
      n=0
      while IFS= read -r line; do
        case "$line" in
          \(logChunks ? #"*chunk*) printf '%s\n' "$line" >> chunks.jsonl ;;"# : "")
          *transcribe*) printf '%s\\n' "$line" > request.json; \(reply) ;;
        esac
      done
      \(mode == "delayedExit" ? "i=0; while [ ! -f release ] && [ $i -lt 400 ]; do sleep 0.02; i=$((i+1)); done" : "")
      """
    try Data(script.utf8).write(to: assets.executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: assets.executable.path)
    return assets
  }

  @Test("連続する要求を識別し、終了時に子プロセスを残さない")
  func successfulRequests() async throws {
    let assets = try fixture(mode: "ok")
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    try await worker.prepare()
    #expect(try await worker.transcribe(Data([0, 0])) == "試験")
    #expect(try await worker.transcribe(Data([0, 0])) == "試験")
    await worker.shutdown()
    try expectStopped(assets)
  }

  @Test("不正な応答・切断・停止はエラーにし、子プロセスを残さない",
    arguments: ["malformed", "wrong_id", "error", "eof", "hang", "protocol", "version", "startup"])
  func badWorkers(mode: String) async throws {
    let assets = try fixture(mode: mode)
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(
      assets: assets, prepareAssets: { _, _ in }, startupTimeout: .seconds(3), requestTimeout: .milliseconds(100), makeVAD: { _ in nil })
    if ["protocol", "version", "startup"].contains(mode) {
      await #expect(throws: HaasError.self) { try await worker.prepare() }
    } else {
      try await worker.prepare()
      await #expect(throws: HaasError.self) { _ = try await worker.transcribe(Data([0, 0])) }
    }
    await worker.shutdown()
    try expectStopped(assets)
  }

  @Test("待ち受け中の破棄はタイムアウトを待たず終了する")
  func cancelledRequest() async throws {
    let assets = try fixture(mode: "hang")
    defer { try? FileManager.default.removeItem(at: assets.root) }
    let worker = HaasWorker(assets: assets, prepareAssets: { _, _ in }, makeVAD: { _ in nil })
    try await worker.prepare()
    let task = Task { try await worker.transcribe(Data([0, 0])) }
    try await Task.sleep(for: .milliseconds(20))
    let cancelledAt = ContinuousClock.now
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(cancelledAt.duration(to: .now) < .seconds(1))
    await worker.shutdown()
    try expectStopped(assets)
  }

  private func expectStopped(_ assets: HaasAssets) throws {
    #expect(try Darwin.kill(childPID(assets), 0) == -1)
  }

  private func childPID(_ assets: HaasAssets) throws -> Int32 {
    let contents = try String(contentsOf: assets.root.appendingPathComponent("child.pid"), encoding: .utf8)
    return try #require(Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
  }
}
