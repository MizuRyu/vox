// 常駐コントローラの外から見える契約。coordinator に分けても変わってはいけないところだけを見る。
// マイクもイベントタップも開かないので、録音そのものには入らない。

import AppKit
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
