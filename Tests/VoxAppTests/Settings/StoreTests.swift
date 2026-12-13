// settings.json の読み書きと、編集モデル・起動・コントローラへの届き方。
// 4 つの検査はそれぞれ自分の一時ディレクトリを使い、同じ順番の状態遷移をその中で辿る。

import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Suite("Settings: 保存と編集")
struct SettingsStoreTests {
  @Test("既存の全項目を設定画面で再保存してもキーと値を維持する")
  func settingsFileCompatibility() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let json = Data("""
      {
        "schema_version": 1, "toggle_key": "ctrl+k", "hold_key": "right_cmd",
        "auto_enter_enabled": true, "auto_enter_unverified": true,
        "voice_processing_enabled": true, "microphone_input": {"mode": "system_default"},
        "speech_engine": "apple", "filler_removal_enabled": false, "external_control_enabled": true,
        "recording_save_enabled": true, "keep_text_on_clipboard": false,
        "remember_hud_position": false
      }
      """.utf8)
    try json.write(to: store.url)
    let model = SettingsModel(store: store, defaults: .standard)
    #expect(model.save())
    let expected = try #require(JSONSerialization.jsonObject(with: json) as? NSDictionary)
    let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? NSDictionary)
    #expect(saved == expected)
  }

  @Test("フィラー除去は録音開始時に固定し、起動引数による無効化は保存しない", arguments: [false, true])
  func fillerRemovalForRecording(disabledByLaunch: Bool) throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let options = try #require(parseOptions(disabledByLaunch ? ["--no-filler-removal"] : []))
    try store.save(AppSettings(fillerRemovalEnabled: true))
    let controller = SettingsController(
      store: store, defaults: .standard, fillerRemovalAllowed: options.fillerRemovalEnabled,
      configuration: .standard)
    let recording = RecordingSession(
      toggleOnMilliseconds: 0, settings: controller.snapshot, dictionary: .empty, target: nil)
    #expect(recording.settings.fillerRemovalEnabled == !disabledByLaunch)
    #expect(try store.load().fillerRemovalEnabled)

    try store.save(AppSettings(fillerRemovalEnabled: false))
    controller.reload()
    #expect(!controller.snapshot.fillerRemovalEnabled)
    #expect(recording.settings.fillerRemovalEnabled == !disabledByLaunch)
    try store.save(AppSettings(fillerRemovalEnabled: true))
    controller.reload()
    #expect(controller.snapshot.fillerRemovalEnabled == !disabledByLaunch)
  }

  @Test("HUDの位置記憶は旧設定でもオンになり、保存・再読み込み・初期化に反映される")
  func rememberHudPosition() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(try store.load().rememberHudPosition)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(#"{"schema_version":1}"#.utf8).write(to: store.url)
    let model = SettingsModel(store: store, defaults: .standard)
    #expect(model.draft.rememberHudPosition)
    model.draft.rememberHudPosition = false
    #expect(model.save())
    let bytes = try Data(contentsOf: store.url)
    let json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    #expect(json["remember_hud_position"] as? Bool == false)
    let controller = SettingsController(store: store, defaults: .standard, configuration: .standard)
    #expect(!controller.snapshot.rememberHudPosition)
    model.draft.rememberHudPosition = true
    model.reload()
    #expect(!model.draft.rememberHudPosition)
    model.resetDraft()
    #expect(model.draft.rememberHudPosition)
    #expect(model.save())
    controller.reload()
    #expect(controller.snapshot.rememberHudPosition)
  }

  @Test("旧設定はHaasを使い、各モデルへの変更を保存して読み直せる", arguments: SpeechEngine.allCases)
  func speechEngineSwitching(selected: SpeechEngine) throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try store.decode(Data("{\"schema_version\":1}".utf8)).speechEngine
    #expect(engine == .haas)
    #expect(engine.modelIdentifier == "haas-v1.0-dialogue-q4_k-speech.cpp-0.14.0")
    #expect(throws: (any Error).self) {
      _ = try store.decode(Data("{\"schema_version\":1,\"speech_engine\":\"unknown\"}".utf8))
    }
    let model = SettingsModel(store: store, defaults: .standard)
    model.draft.speechEngine = selected
    model.draft.recordingSaveEnabled = true
    #expect(model.save())
    #expect(try store.load().speechEngine == selected)
    #expect(try store.load().recordingSaveEnabled)
    let controller = SettingsController(store: store, defaults: .standard, configuration: .standard)
    #expect(controller.snapshot.speechEngine == selected)
    model.resetDraft()
    #expect(model.draft.speechEngine == .haas)
    #expect(model.save())
    controller.reload()
    #expect(controller.snapshot.speechEngine == .haas)
  }

  @Test("押している間だけ録音するキーは保存してコントローラに届き、初期値に戻すと使わない")
  func holdKeySaving() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = SettingsModel(store: store, defaults: .standard)
    #expect(model.holdKey.isEmpty)
    model.holdKey = "opt+space"
    #expect(model.save())
    #expect(try store.load().holdKey == "opt+space")
    let controller = SettingsController(store: store, defaults: .standard, configuration: .standard)
    var delivered: HotkeyConfiguration?
    controller.onConfigurationChange = { delivered = $0 }
    controller.reload()
    #expect(delivered?.hold == .chord(try HotkeyBinding.parse("opt+space")))
    model.holdKey = "cmd+shift+space"
    #expect(!model.save(), "the recording key was saved as the hold key too")
    model.resetDraft()
    #expect(model.holdKey.isEmpty)
    #expect(model.save())
    #expect(try store.load().holdKey == nil)
  }

  /// 保存先だけを持つ使い捨ての設定。呼び出し側が root を消す。
  private func fixture() -> (root: URL, store: SettingsStore) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "vox-settings-tests-\(UUID().uuidString)")
    return (root, SettingsStore(url: root.appendingPathComponent("settings.json")))
  }

  @Test("保存先は非公開で、壊れた内容や別スキーマを書き潰さない")
  func settingsStoreChecks() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }

    // read missing settings does not create files
    #expect(try store.load() == AppSettings(), "missing read")
    #expect(!FileManager.default.fileExists(atPath: root.path), "read wrote files")

    // save round trip is private and preserves launch independent preferences
    let saved = AppSettings(
      toggleKey: "opt+space", holdKey: "ctrl+j", autoEnterEnabled: true,
      autoEnterUnverified: true)
    var savedWithVoiceProcessing = saved
    savedWithVoiceProcessing.voiceProcessingEnabled = true
    try store.save(savedWithVoiceProcessing)
    #expect(try store.load() == savedWithVoiceProcessing, "round trip")
    let mode =
      try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions]
      as? NSNumber
    #expect(mode?.intValue == 0o600, "settings permissions")

    // invalid settings cannot replace a valid file
    let before = try Data(contentsOf: store.url)
    #expect(throws: (any Error).self) { try store.save(AppSettings(toggleKey: "a")) }
    #expect(try Data(contentsOf: store.url) == before, "invalid save overwrote file")

    // unknown version is preserved and rejected
    let future = Data("{\"schema_version\":99,\"toggle_key\":\"opt+space\"}".utf8)
    try future.write(to: store.url)
    #expect(throws: (any Error).self) { _ = try store.load() }
    #expect(try Data(contentsOf: store.url) == future, "unknown version rewritten")

    // keys a newer vox may add are ignored, which is why schema_version stays 1
    #expect(
      try store.decode(Data("{\"schema_version\":1,\"auto_enter_future\":true}".utf8))
        == AppSettings(), "an unknown key was not ignored")

    // malformed settings are preserved
    let broken = Data("not-json".utf8)
    try broken.write(to: store.url)
    #expect(throws: (any Error).self) { _ = try store.load() }
    #expect(try Data(contentsOf: store.url) == broken, "broken file rewritten")

    // missing schema is preserved and cannot be overwritten by the model
    let missingSchema = Data("{\"auto_enter_enabled\":true}".utf8)
    try missingSchema.write(to: store.url)
    let model = SettingsModel(store: store, defaults: .standard)
    model.draft.autoEnterEnabled = false
    #expect(model.loadFailed && !model.save(), "missing schema was accepted")
    #expect(try Data(contentsOf: store.url) == missingSchema, "missing schema file changed")

    // symlink settings are not followed
    let linked = SettingsStore(url: root.appendingPathComponent("linked.json"))
    try FileManager.default.createSymbolicLink(at: linked.url, withDestinationURL: store.url)
    #expect(throws: (any Error).self) { _ = try linked.load() }
    #expect(throws: (any Error).self) { try linked.save(AppSettings()) }
  }

  @Test("壊れた設定のエラー文はファイルの場所と直し方を示す")
  func loadFailureNamesTheFile() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("not-json".utf8).write(to: store.url)

    let model = SettingsModel(store: store, defaults: .standard)

    #expect(model.loadFailed, "壊れた設定を読み込めたことにした")
    let message = model.errorMessage ?? ""
    #expect(message.contains(store.url.path), "エラー文にファイルの場所が無い: \(message)")
    #expect(message.contains("退避"), "エラー文に直し方が無い: \(message)")
  }

  @Test("編集モデルは保存するまで書かず、他のウィンドウの保存を踏まない")
  func settingsModelChecks() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try store.save(AppSettings())

    // editing draft has no effect until saved
    let editing = SettingsModel(store: store, defaults: .standard)
    editing.toggleKey = "opt+space"
    editing.draft.autoEnterEnabled = true
    editing.draft.autoEnterUnverified = true
    editing.draft.voiceProcessingEnabled = true
    #expect(try store.load().toggleKey == nil, "draft saved early")
    #expect(try !store.load().autoEnterEnabled, "auto Enter draft saved early")
    #expect(try store.load().autoEnterUnverified == false, "unverified auto Enter draft saved early")
    #expect(try !store.load().voiceProcessingEnabled, "voice processing draft saved early")
    #expect(editing.save(), "save failed")
    #expect(try store.load().toggleKey == "opt+space", "draft not saved")
    #expect(try store.load().autoEnterEnabled, "auto Enter draft not saved")
    #expect(try store.load().autoEnterUnverified, "unverified auto Enter draft not saved")
    #expect(try store.load().voiceProcessingEnabled, "voice processing draft not saved")

    // model does not report success after write failure
    let blocked = SettingsModel(
      store: SettingsStore(url: store.url.appendingPathComponent("settings.json")),
      defaults: .standard)
    blocked.toggleKey = "opt+space"
    #expect(!blocked.save() && blocked.errorMessage != nil, "failed write reported success")

    // cancel and reset do not write until save
    let editor = SettingsModel(store: store, defaults: .standard)
    editor.resetDraft()
    #expect(try store.load().toggleKey == "opt+space", "reset wrote immediately")
    #expect(try store.load().autoEnterEnabled, "reset wrote auto Enter immediately")
    #expect(try store.load().autoEnterUnverified, "reset wrote unverified auto Enter immediately")
    #expect(try store.load().voiceProcessingEnabled, "reset wrote voice processing immediately")
    editor.reload()
    #expect(editor.toggleKey == "opt+space", "reload did not discard draft")
    #expect(editor.draft.autoEnterEnabled, "reload did not restore auto Enter")
    #expect(editor.draft.autoEnterUnverified, "reload did not restore unverified auto Enter")
    #expect(editor.draft.voiceProcessingEnabled, "reload did not restore voice processing")
    editor.resetDraft()
    #expect(editor.save(), "reset save failed")
    #expect(try store.load().toggleKey == nil, "reset persisted current launch default")
    #expect(try !store.load().autoEnterEnabled, "reset did not disable auto Enter")
    #expect(try store.load().autoEnterUnverified == false, "reset did not disable unverified auto Enter")
    #expect(try !store.load().voiceProcessingEnabled, "reset did not disable voice processing")

    // stale settings window cannot overwrite a newer save
    let first = SettingsModel(store: store, defaults: .standard)
    let second = SettingsModel(store: store, defaults: .standard)
    first.toggleKey = "opt+space"
    #expect(first.save(), "first save failed")
    second.holdKey = "ctrl+j"
    #expect(!second.save(), "stale save accepted")
    #expect(try store.load().toggleKey == "opt+space", "newer choice lost")

    // CLI override is displayed as locked and is never persisted
    let overridden = SettingsModel(
      store: store, defaults: .standard, toggleOverride: "ctrl+l")
    overridden.toggleKey = "ctrl+l"
    overridden.holdKey = "ctrl+j"
    #expect(overridden.save(), "independent key save failed")
    #expect(try store.load().toggleKey == "opt+space", "CLI override leaked into settings")
    #expect(try store.load().holdKey == "ctrl+j", "unlocked key not saved")

    // load failure cannot silently replace a future schema through the model
    let future = Data("{\"schema_version\":99}".utf8)
    try future.write(to: store.url)
    let onFutureSchema = SettingsModel(store: store, defaults: .standard)
    onFutureSchema.resetDraft()
    #expect(onFutureSchema.loadFailed && !onFutureSchema.save(), "future schema was replaced")
    #expect(try Data(contentsOf: store.url) == future, "future schema changed")
    try store.save(AppSettings())

    // CLI override cannot hide a persisted conflict for the next launch
    let conflicting = SettingsModel(
      store: store, defaults: .standard,
      toggleOverride: "opt+space")
    conflicting.holdKey = "cmd+shift+space"
    #expect(!conflicting.save(), "saved shortcuts prevent the next launch without the override")
    #expect(try store.load() == AppSettings(), "rejected save changed preferences")
  }

  @Test("起動は使える設定を組み立て、壊れた保存内容は残す")
  func settingsStartupChecks() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try store.save(AppSettings())

    // startup recovers a saved conflict without overwriting preferences
    try store.save(AppSettings(holdKey: "cmd+shift+space"))
    let before = try store.contents()
    let startup = try SettingsStartup(store: store, defaults: .standard)
    #expect(startup.configuration.toggle.spec == "cmd+shift+space", "fallback toggle changed")
    #expect(startup.configuration.hold == nil, "conflict was not recovered")
    #expect(startup.warning != nil, "recovery was silent")
    #expect(try store.contents() == before, "startup overwrote conflicting preferences")
    let model = SettingsModel(store: store, defaults: .standard)
    model.holdKey = "ctrl+j"
    #expect(model.save(), "editor cannot repair the conflicting preference")

    // settings-only stays available when CLI keys conflict
    try store.save(AppSettings(holdKey: "ctrl+p"))
    let toggleOverride = "ctrl+p"
    #expect(throws: (any Error).self) {
      _ = try SettingsStartup(store: store, defaults: .standard, toggleOverride: toggleOverride)
    }
    let editorStartup = try SettingsStartup(
      store: store, defaults: .standard,
      toggleOverride: toggleOverride, settingsOnly: true)
    #expect(editorStartup.warning != nil, "editor startup hid the configuration error")

    // CLI override can resolve a saved key conflict without losing the saved key
    try store.save(AppSettings(holdKey: "cmd+shift+space"))
    let resolved = try SettingsStartup(
      store: store, defaults: .standard,
      toggleOverride: "opt+space")
    #expect(resolved.configuration.toggle.spec == "opt+space", "CLI override lost")
    #expect(
      resolved.configuration.hold?.spec == "cmd+shift+space", "valid saved hold key discarded")
    #expect(resolved.warning == nil, "valid effective settings reported a conflict")

    // startup retains overrides and preserves malformed preferences
    let broken = Data("not-json".utf8)
    try broken.write(to: store.url)
    let onBroken = try SettingsStartup(
      store: store, defaults: .standard,
      toggleOverride: "opt+space")
    #expect(onBroken.configuration.toggle.spec == "opt+space", "fallback ignored the CLI key")
    #expect(
      try onBroken.warning != nil && store.contents() == broken, "broken preference was lost")
  }

  @Test("コントローラは録音が終わってから新しい設定を配る")
  func settingsControllerChecks() throws {
    let (root, store) = fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try store.save(AppSettings())

    // controller applies persisted keys after the recording session ends
    let controller = SettingsController(store: store, defaults: .standard, configuration: .standard)
    var delivered: [HotkeyConfiguration] = []
    controller.onConfigurationChange = { delivered.append($0) }
    controller.beginSession()
    try store.save(AppSettings(toggleKey: "opt+space", holdKey: "ctrl+j"))
    controller.reload()
    #expect(
      controller.activeConfiguration.toggle.spec == "cmd+shift+space",
      "finish key changed mid-session")
    controller.endSession()
    #expect(
      controller.activeConfiguration.toggle.spec == "opt+space", "pending key was not applied")
    #expect(
      delivered.last?.hold?.spec == "ctrl+j", "updated keys did not reach the monitor callback")

    // controller loads auto Enter and preserves it across invalid reload
    try store.save(AppSettings(
      autoEnterEnabled: true, autoEnterUnverified: true, voiceProcessingEnabled: true))
    let loaded = SettingsController(store: store, defaults: .standard, configuration: .standard)
    #expect(loaded.snapshot.autoEnterEnabled, "saved auto Enter was not loaded")
    #expect(loaded.snapshot.autoEnterUnverified, "saved unverified auto Enter was not loaded")
    #expect(loaded.snapshot.voiceProcessingEnabled, "saved voice processing was not loaded")
    try Data("not-json".utf8).write(to: store.url)
    loaded.reload()
    #expect(loaded.snapshot.autoEnterEnabled, "invalid reload changed auto Enter")
    #expect(loaded.snapshot.autoEnterUnverified, "invalid reload changed unverified auto Enter")
    #expect(loaded.snapshot.voiceProcessingEnabled, "invalid reload changed voice processing")
    try store.save(AppSettings())
    loaded.reload()
    #expect(!loaded.snapshot.autoEnterEnabled, "disabled auto Enter was not reloaded")
    #expect(loaded.snapshot.autoEnterUnverified == false, "unverified auto Enter was not reloaded")
    #expect(!loaded.snapshot.voiceProcessingEnabled, "disabled voice processing was not reloaded")

    // controller keeps usable keys when a reload fails
    let onBroken = SettingsController(store: store, defaults: .standard, configuration: .standard)
    try Data("not-json".utf8).write(to: store.url)
    onBroken.reload()
    #expect(
      onBroken.activeConfiguration == .standard, "invalid reload replaced working shortcuts")
  }
}
