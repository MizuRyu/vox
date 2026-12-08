import Darwin
import Foundation
import VoxCore

protocol HaasTranscribing: Sendable {
  func prepare(keywords: String, cachedOnly: Bool, onProgress: @Sendable (SpeechPreparationStage) async -> Void) async throws
  func transcribe(_ pcm: Data, windowStartFrame: Int, isFinal: Bool) async throws -> String
  @discardableResult func shutdown() async -> Bool
  func speechEndFrame() async -> Int?
  func setKeywords(_ keywords: String) async
  func resetSession() async
}

extension HaasTranscribing {
  func prepare(keywords: String = "", cachedOnly: Bool = false) async throws {
    try await prepare(keywords: keywords, cachedOnly: cachedOnly, onProgress: { _ in })
  }
}

/// 固定版 speech.cpp の JSONL。推論・パイプ I/O・モデルの検証は MainActor の外。
actor HaasWorker: HaasTranscribing {
  private let assets: HaasAssets
  private let prepareAssets: @Sendable (Bool, @Sendable (SpeechPreparationStage) async -> Void) async throws -> Void
  private let startupTimeout: Duration
  private let requestTimeout: Duration
  private let makeVAD: @Sendable (HaasAssets) throws -> HaasVAD?
  private var vad: HaasVAD?
  private var previousText = ""
  private var previousAudio: Data?
  private var keywords = ""
  private var process: Process?
  private var processExit: DispatchSemaphore?
  private var stoppingProcess: Process?
  private let forceKill: @Sendable (Process) -> Void
  private var input: FileHandle?
  private var output: FileHandle?
  private var received = Data()
  private var sequence = 0

  init(
    assets: HaasAssets = .standard(),
    prepareAssets: (@Sendable (Bool, @Sendable (SpeechPreparationStage) async -> Void) async throws -> Void)? = nil,
    startupTimeout: Duration = .seconds(60), requestTimeout: Duration = .seconds(5),
    forceKill: @escaping @Sendable (Process) -> Void = { _ = Darwin.kill($0.processIdentifier, SIGKILL) },
    makeVAD: @escaping @Sendable (HaasAssets) throws -> HaasVAD? = {
      try HaasVAD(library: $0.library, model: $0.vadModel)
    }
  ) {
    self.assets = assets
    self.prepareAssets = prepareAssets ?? { cachedOnly, progress in
      try await assets.prepare(allowDownload: !cachedOnly, onProgress: progress)
    }
    self.startupTimeout = startupTimeout
    self.requestTimeout = requestTimeout
    self.forceKill = forceKill
    self.makeVAD = makeVAD
  }

  func prepare(
    keywords: String, cachedOnly: Bool = false, onProgress: @Sendable (SpeechPreparationStage) async -> Void
  ) async throws {
    let started = voxNowMilliseconds()
    if process?.isRunning == true {
      resetSession()
      self.keywords = keywords
      voxLog("haas_prepared reused=true total_ms=\(Int(voxNowMilliseconds() - started))")
      return
    }
    guard shutdown() else { throw HaasError.workerUnavailable }
    self.keywords = keywords
    let assetsStarted = voxNowMilliseconds()
    try await prepareAssets(cachedOnly, onProgress)
    let assetsReady = voxNowMilliseconds()
    await onProgress(.loadingModel)
    guard process == nil, previousProcessExited() else { throw HaasError.workerUnavailable }
    vad = try makeVAD(assets)
    let vadReady = voxNowMilliseconds()
    try Task.checkCancellation()
    let child = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    child.executableURL = assets.executable
    child.currentDirectoryURL = assets.root
    child.arguments = assets.workerArguments
    child.standardInput = stdin
    child.standardOutput = stdout
    // 上流のエラーに発話が混ざっても診断ログへ出さない。
    child.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    child.terminationHandler = { _ in exited.signal() }
    do {
      try child.run()
      process = child
      processExit = exited
      input = stdin.fileHandleForWriting
      output = stdout.fileHandleForReading
      try stdin.fileHandleForReading.close()
      try stdout.fileHandleForWriting.close()
      for handle in [input, output].compactMap({ $0 }) {
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
      }
      _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
      let ready = try readMessage(deadline: .now.advanced(by: startupTimeout))
      guard ready.type == "ready", ready.protocolVersion == 4, ready.version == "0.14.0" else {
        throw HaasError.workerUnavailable
      }
      voxLog("haas_prepared reused=false assets_ms=\(Int(assetsReady - assetsStarted)) "
        + "vad_ms=\(Int(vadReady - assetsReady)) worker_ms=\(Int(voxNowMilliseconds() - vadReady)) "
        + "total_ms=\(Int(voxNowMilliseconds() - started))")
    } catch {
      shutdown()
      throw error
    }
  }

  func transcribe(_ pcm: Data, windowStartFrame: Int = 0, isFinal: Bool = false) throws -> String {
    guard process?.isRunning == true, !pcm.isEmpty else { throw HaasError.workerUnavailable }
    let deadline = ContinuousClock.now.advanced(by: requestTimeout)
    do {
      let hints = assets.recognitionModel.engine.workerKeywords(keywords, isFinal: isFinal)
      guard let audio = try recognitionAudio(pcm, windowStartFrame: windowStartFrame, reuseSpeech: hints != nil)
      else { return previousText }
      previousText = try requestTranscript(audio, hints: hints, deadline: deadline)
        ?? retryHalves(audio, hints: hints, deadline: deadline)
      return previousText
    } catch {
      shutdown()
      throw error
    }
  }

  private func retryHalves(_ audio: Data, hints: String?, deadline: ContinuousClock.Instant) throws -> String {
    // Int16 フレームの境界で一度だけ分割し、上限に再到達した側の反復本文は捨てる。
    let split = (audio.count / 4) * 2
    guard split > 0 else { return "" }
    let first = try requestTranscript(Data(audio.prefix(split)), hints: hints, deadline: deadline) ?? ""
    let last = try requestTranscript(Data(audio.dropFirst(split)), hints: hints, deadline: deadline) ?? ""
    return first + last
  }

  private func requestTranscript(
    _ audio: Data, hints: String?, deadline: ContinuousClock.Instant
  ) throws -> String? {
    sequence += 1
    let id = String(sequence)
    let chunk = Chunk(id: id, pcm: audio.base64EncodedString())
    try writeLine(JSONEncoder().encode(chunk), deadline: deadline)
    try writeLine(JSONEncoder().encode(Request(id: id, keywords: hints)), deadline: deadline)
    while true {
      let response = try readMessage(deadline: deadline)
      guard response.id == id else { throw HaasError.invalidResponse }
      if response.type == "progress" { continue }
      guard response.type == "end" else { throw HaasError.recognitionFailed }
      if response.stop == "model_limit" { return nil }
      guard response.stop == "complete", let text = response.text else { throw HaasError.recognitionFailed }
      return text
    }
  }

  private func recognitionAudio(_ pcm: Data, windowStartFrame: Int, reuseSpeech: Bool) throws -> Data? {
    guard let vad else { return pcm }
    if vad.windowStartFrame != windowStartFrame {
      try vad.begin(windowStartFrame: windowStartFrame)
      previousText = ""
      previousAudio = nil
    }
    if let speech = try vad.audioToRecognize(pcm) {
      previousAudio = speech
      return speech
    }
    // 同じ音声の確定だけは、途中結果で使わなかった用語ヒントを適用する。
    return reuseSpeech ? previousAudio : nil
  }

  func speechEndFrame() -> Int? { vad?.lastSpeechFrame }

  func setKeywords(_ keywords: String) { self.keywords = keywords }

  func resetSession() {
    vad?.reset()
    previousText = ""
    previousAudio = nil
    keywords = ""
  }

  @discardableResult
  func shutdown() -> Bool {
    try? input?.close()
    input = nil
    try? output?.close()
    output = nil
    if let process, let processExit, process.isRunning {
      process.terminate()
      if processExit.wait(timeout: .now() + .milliseconds(200)) == .timedOut, process.isRunning {
        forceKill(process)
        if processExit.wait(timeout: .now() + .seconds(1)) == .timedOut {
          stoppingProcess = process
        }
      }
    }
    process = nil
    processExit = nil
    resetSession()
    vad = nil
    received.removeAll(keepingCapacity: false)
    return previousProcessExited()
  }

  private func previousProcessExited() -> Bool {
    guard stoppingProcess?.isRunning != true else { return false }
    stoppingProcess = nil
    return true
  }

  private func writeLine(_ data: Data, deadline: ContinuousClock.Instant) throws {
    guard let input else { throw HaasError.workerUnavailable }
    let packet = data + Data([10])
    try packet.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try check(deadline)
        let count = Darwin.write(input.fileDescriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if count > 0 {
          offset += count
        } else if errno == EAGAIN || errno == EINTR {
          usleep(1_000)
        } else {
          throw HaasError.workerUnavailable
        }
      }
    }
  }

  private func readMessage(deadline: ContinuousClock.Instant) throws -> Message {
    guard let output else { throw HaasError.workerUnavailable }
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
      try check(deadline)
      if let newline = received.firstIndex(of: 10) {
        let line = Data(received[..<newline])
        received.removeSubrange(...newline)
        guard let message = try? JSONDecoder().decode(Message.self, from: line) else { throw HaasError.invalidResponse }
        return message
      }
      let count = Darwin.read(output.fileDescriptor, &buffer, buffer.count)
      if count > 0 {
        received.append(contentsOf: buffer.prefix(count))
        guard received.count <= 1024 * 1024 else { throw HaasError.invalidResponse }
      } else if count == 0 {
        throw HaasError.workerUnavailable
      } else if errno == EAGAIN || errno == EINTR {
        usleep(2_000)
      } else {
        throw HaasError.workerUnavailable
      }
    }
  }

  private func check(_ deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw HaasError.timedOut }
  }

  private struct Chunk: Encodable {
    let type = "chunk"
    let id: String
    let seq = 0
    let pcm: String
  }

  private struct Request: Encodable {
    let type = "transcribe"
    let id: String
    let sampleRate = 16000
    let keywords: String?

    enum CodingKeys: String, CodingKey {
      case type, id, keywords
      case sampleRate = "sample_rate"
    }
  }

  private struct Message: Decodable {
    let type: String
    let id: String?
    let text: String?
    let stop: String?
    let protocolVersion: Int?
    let version: String?

    enum CodingKeys: String, CodingKey {
      case type, id, text, stop, version
      case protocolVersion = "protocol"
    }
  }
}
