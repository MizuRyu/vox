// 常駐コントローラの外から見える契約。coordinator に分けても変わってはいけないところだけを見る。
// マイクもイベントタップも開かないので、録音そのものには入らない。

import AppKit
import AVFoundation
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Test("常駐コントローラは待機のまま設定変更を受け取り、二重の停止にも耐える")
func residentControllerChecks() async throws {
  NSApplication.shared.setActivationPolicy(.prohibited)

  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "vox-controller-checks-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let store = SettingsStore(url: root.appendingPathComponent("settings.json"))
  try store.save(AppSettings())
  let settings = SettingsController(
    store: store, defaults: .standard, configuration: .standard)
  let controller = VoxController(
    metrics: MetricsWriter(path: root.appendingPathComponent("metrics.jsonl").path),
    history: HistoryWriter(path: root.appendingPathComponent("history.jsonl").path),
    settings: settings)

  #expect(controller.residentPhase == .idle, "a fresh controller is not idle")
  #expect(!controller.performMenuAction(.primary, target: nil), "idle menu action ran without a captured target")
  #expect(!controller.performMenuAction(.resumeDiscarded, target: nil))

  try controller.start(enableHotkeys: false)

  // 保存された設定は onConfigurationChange 経由でホットキーと HUD に配られる。
  try store.save(AppSettings(toggleKey: "ctrl+opt+k"))
  settings.reload()
  #expect(
    settings.activeConfiguration.toggle != HotkeyConfiguration.standard.toggle,
    "the saved shortcut was not loaded")

  controller.disableHotkeysWhenIdle()
  #expect(controller.residentPhase == .idle, "disabling hotkeys while idle changed the phase")

  await controller.shutdown()
  #expect(controller.residentPhase == .idle, "the controller is not idle after shutdown")
  #expect(controller.recording == nil, "shutdown left a recording session behind")
  await controller.shutdown()
}

@MainActor
@Test("録音 1 回分は開始時の設定を写し取り、後から設定が変わっても動かない")
func recordingSessionSnapshot() throws {
  NSApplication.shared.setActivationPolicy(.prohibited)

  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "vox-recording-session-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let store = SettingsStore(url: root.appendingPathComponent("settings.json"))
  let initial = AppSettings(
    toggleKey: "ctrl+k", autoEnterEnabled: true, autoEnterUnverified: true, voiceProcessingEnabled: true,
    microphoneInput: .device("synthetic-session-mic"), speechEngine: .apple, keepTextOnClipboard: false)
  try store.save(initial)
  let settings = SettingsController(
    store: store, defaults: .standard, configuration: try initial.resolved(defaults: .standard))
  let hud = HudPanel()
  let hotkeys = HotkeyMonitor()
  let coordinator = SettingsCoordinator(controller: settings, hud: hud, hotkeys: hotkeys)
  coordinator.connect()
  #expect(hotkeys.toggleChord.spec == initial.toggleKey)
  coordinator.beginSession()

  let recording = RecordingSession(
    toggleOnMilliseconds: 1_000, settings: coordinator.snapshot,
    dictionary: DictionaryTable(contents: "松尾\t末尾"), target: nil)
  #expect(
    recording.dictionary.entries == [DictionaryEntry(from: "松尾", to: "末尾")],
    "the dictionary was not taken at the start of the recording")
  #expect(recording.settings == initial)
  #expect(recording.metrics?.speechModel == initial.speechEngine.modelIdentifier)
  #expect(recording.metrics?.toggleOnMilliseconds == 1_000, "the toggle time was not recorded")
  #expect(recording.injectionTarget == nil, "a session without a target app captured one")
  #expect(recording.handsFree == nil, "a hotkey session would finish or cancel on silence")
  let external = RecordingSession(
    toggleOnMilliseconds: 2_000, settings: coordinator.snapshot, dictionary: .empty, target: nil,
    handsFree: HandsFreePolicy(finishAfterSilenceMilliseconds: 1_500, cancelIfNoSpeechMilliseconds: 20_000))
  #expect(
    external.handsFree
      == HandsFreePolicy(finishAfterSilenceMilliseconds: 1_500, cancelIfNoSpeechMilliseconds: 20_000),
    "an external session lost its hands-free rules")
  #expect(external.listeningSince == nil, "listening started before the microphone opened")
  #expect(external.finalizePendingSince == nil, "a new session started with a pending finalize")

  // 録音中に設定を変えても、この回の挿入には効かない。
  let next = AppSettings(toggleKey: "ctrl+opt+k", holdKey: "ctrl+j")
  try store.save(next)
  settings.reload()
  #expect(recording.settings == initial)
  #expect(coordinator.snapshot == next)
  #expect(hotkeys.toggleChord.spec == initial.toggleKey)
  #expect(hotkeys.hold == nil)
  coordinator.endSession()
  #expect(hotkeys.toggleChord.spec == next.toggleKey)
  #expect(hotkeys.hold?.spec == next.holdKey)
  #expect(hud.model.toggleShortcutLabel == hotkeys.toggleChord.label)
}

@MainActor
@Test("ほかのアプリからの操作は、設定がオフなら拒み、録音を始めない（ADR-022）")
func externalCommandsRespectTheSettingAndState() async throws {
  NSApplication.shared.setActivationPolicy(.prohibited)
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "vox-external-checks-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let store = SettingsStore(url: root.appendingPathComponent("settings.json"))
  try store.save(AppSettings())
  let settings = SettingsController(store: store, defaults: .standard, configuration: .standard)
  let controller = VoxController(
    metrics: MetricsWriter(path: root.appendingPathComponent("metrics.jsonl").path),
    history: HistoryWriter(path: root.appendingPathComponent("history.jsonl").path),
    settings: settings)

  #expect(controller.performExternal(.start(.init())) == "disabled", "an off setting accepted start")
  #expect(controller.residentPhase == .idle, "a rejected start changed the phase")

  try store.save(AppSettings(externalControlEnabled: true))
  settings.reload()
  #expect(controller.performExternal(.finish) == "state_idle", "finish while idle was accepted")
  #expect(
    controller.performExternal(.start(.init(targetBundleIdentifier: "com.example.not-running")))
      == "target_not_running", "a start aimed at an app that is not running was accepted")
  #expect(controller.residentPhase == .idle, "a rejected start changed the phase")
  #expect(controller.recording == nil, "a rejected start left a recording session")

  // 画面を通さずにファイルだけオフにしても、次の操作から拒む（読み直してから判定する）。
  try store.save(AppSettings())
  #expect(
    controller.performExternal(.start(.init())) == "disabled",
    "a setting turned off on disk still accepted start")
  await controller.shutdown()
}

@MainActor
private final class ReplayRecognizer: SpeechRecognizer {
  var onUpdate: ((RecognitionUpdate) -> Void)?
  var result = "えっと、松尾です"
  var received: [Int16] = []
  var failed = false
  var aborted = false

  func start(onPreparation: (@MainActor (SpeechPreparationStage) -> Void)?) async throws -> AVAudioFormat {
    try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
  }

  func append(_ buffer: AVAudioPCMBuffer) throws {
    let channel = try #require(buffer.int16ChannelData?[0])
    received = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    onUpdate?(RecognitionUpdate(text: "途中", isFinal: false))
  }

  func finish() async throws {
    if failed { throw SpeechLaneError.notRunning }
    onUpdate?(RecognitionUpdate(text: result, isFinal: true, completesSentence: true))
  }

  func abort() async { aborted = true }
}

@MainActor
@Test("Appleの浮動小数点入力も16kHzのInt16に変換し、再認識時は要求された形式に戻す")
func replayAudioConversion() throws {
  let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
  let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
  source.frameLength = 160
  let samples = try #require(source.floatChannelData?[0])
  for frame in 0..<160 { samples[frame] = 0.5 }
  var audio = ReplayAudio()
  audio.capture(source, converter: BufferConverter())
  let pcm = try #require(audio.pcm)
  #expect(pcm.count == 320)
  let restored = try ReplayAudio.buffer(pcm, for: format)
  #expect(restored.format == format && restored.frameLength == 160)
  let output = try #require(restored.floatChannelData?[0])
  #expect(abs(output[80] - 0.5) < 0.001)
}

@MainActor
@Test("再貼り付けと再認識は貼り付け先がなければ本文を残し、録音や設定を変更しない", arguments: [true, false])
func replayController(removeFillers: Bool) async throws {
  NSApplication.shared.setActivationPolicy(.prohibited)
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-replay-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let board = NSPasteboard(name: NSPasteboard.Name("vox-replay-\(UUID().uuidString)"))
  defer { board.releaseGlobally() }
  let store = SettingsStore(url: root.appendingPathComponent("settings.json"))
  let initial = AppSettings(
    autoEnterEnabled: true, autoEnterUnverified: true, fillerRemovalEnabled: removeFillers, keepTextOnClipboard: false)
  try store.save(initial)
  let dictionary = DictionaryStore(url: root.appendingPathComponent("dictionary.tsv"))
  try Data("松尾\t末尾".utf8).write(to: dictionary.url)
  let settings = SettingsController(store: store, defaults: .standard, configuration: .standard)
  let recognizer = ReplayRecognizer()
  let controller = VoxController(
    metrics: MetricsWriter(path: root.appendingPathComponent("metrics.jsonl").path),
    history: HistoryWriter(path: root.appendingPathComponent("history.jsonl").path), settings: settings,
    lane: SpeechLane(makeAppleRecognizer: { recognizer }), dictionary: dictionary, injector: Injector(pasteboard: board))
  #expect(controller.performReplay(.paste, target: nil) == nil)
  var audio = ReplayAudio()
  controller.lastRecording = LastRecording(text: "編集後", engine: .haas, audio: audio)
  #expect(controller.performReplay(.recognize(.apple), target: nil) == nil)
  await controller.performReplay(.paste, target: nil)?.value
  #expect(board.string(forType: .string) == "編集後")
  let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
  let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
  buffer.frameLength = 2
  buffer.int16ChannelData?[0][0] = 1
  buffer.int16ChannelData?[0][1] = 2
  audio.capture(buffer, converter: BufferConverter())
  buffer.int16ChannelData?[0][1] = 3
  controller.lastRecording = LastRecording(text: "編集後", engine: .haas, audio: audio)
  #expect(controller.performReplay(.recognize(.haas), target: nil) == nil)
  recognizer.failed = true
  await controller.performReplay(.recognize(.apple), target: nil)?.value
  #expect(recognizer.aborted && controller.lastRecording?.engine == .haas)
  #expect(board.string(forType: .string) == "編集後")
  recognizer.failed = false
  let task = try #require(controller.performReplay(.recognize(.apple), target: nil))
  #expect(controller.residentPhase == .finishing && controller.recording == nil)
  #expect(controller.performReplay(.paste, target: nil) == nil)
  await task.value
  #expect(recognizer.received == [1, 2])
  #expect(controller.residentPhase == .idle && controller.lastRecording?.engine == .apple)
  let expected = removeFillers ? "末尾です。" : "えっと、末尾です。"
  #expect(board.string(forType: .string) == expected)
  board.clearContents()
  await controller.performReplay(.paste, target: nil)?.value
  #expect(board.string(forType: .string) == expected)
  #expect(settings.snapshot == initial)
  #expect(try store.load() == initial)
  #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["dictionary.tsv", "settings.json"])
  await controller.shutdown()
  #expect(controller.lastRecording == nil && controller.performReplay(.paste, target: nil) == nil)
}
