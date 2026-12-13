// ショートカットの表記・復号・優先順位。保存先には触らない。

import Foundation
import Testing
import VoxCore

@Suite("Settings: ショートカットの表記と優先順位")
struct HotkeyTests {
  @Test("音声認識の保存値・識別子はモデルごとに固定する")
  func speechEngineContract() throws {
    let choices: [(SpeechEngine, String, String)] = [
      (.haas, "haas", "haas-v1.0-dialogue-q4_k-speech.cpp-0.14.0"),
      (.cohere2b, "cohere-2b", "cohere-2b-v2.0-q4_k-speech.cpp-0.14.0"),
      (.cohereNano, "cohere-nano", "cohere-nano-v2.0-q4_k-speech.cpp-0.14.0"),
      (.apple, "apple", "apple-speechtranscriber-ja-JP")
    ]
    for (engine, key, identifier) in choices {
      let json = Data(#"{"schema_version":1,"speech_engine":"\#(key)"}"#.utf8)
      let settings = try JSONDecoder().decode(AppSettings.self, from: json)
      #expect(settings.speechEngine == engine)
      let encoded = try JSONEncoder().encode(settings)
      let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
      #expect(fields["speech_engine"] as? String == key)
      #expect(engine.modelIdentifier == identifier)
    }
  }

  @Test("shortcut aliases compare by physical key")
  func shortcutAliasesCompareByPhysicalKey() throws {
    #expect(
      try HotkeyBinding.parse("control+ENTER") == HotkeyBinding.parse("ctrl+return"),
      "alias mismatch")
    #expect(try HotkeyBinding.parse("shift+option+k").spec == "opt+shift+k", "normalization")
  }

  @Test("invalid shortcut syntax rejected")
  func invalidShortcutSyntaxRejected() {
    for value in ["", "ctrl++k", "ctrl+unknown", "hyper+k"] {
      #expect(throws: (any Error).self, "\(value) を受理した") {
        _ = try HotkeyBinding.parse(value)
      }
    }
  }

  @Test("settings reject plain typing and duplicate hotkeys")
  func settingsRejectPlainTypingAndDuplicateHotkeys() {
    #expect(throws: (any Error).self) {
      _ = try AppSettings(toggleKey: "k").resolved(defaults: .standard)
    }
    #expect(throws: (any Error).self) {
      _ = try AppSettings(toggleKey: "ctrl+return", holdKey: "control+enter").resolved(
        defaults: .standard)
    }
    #expect(throws: (any Error).self) {
      _ = try AppSettings(toggleKey: "esc").resolved(defaults: .standard)
    }
  }

  @Test("function key can be used without a modifier")
  func functionKeyCanBeUsedWithoutAModifier() throws {
    let config = try AppSettings(toggleKey: "f8").resolved(defaults: .standard)
    #expect(config.toggle.keyCode == 100, "function key rejected")
  }

  @Test("missing preferences fall back to the standard shortcuts")
  func missingPreferencesFallBackToTheStandardShortcuts() throws {
    let saved = AppSettings()
    #expect(!saved.autoEnterEnabled, "auto Enter default changed")
    #expect(!saved.autoEnterUnverified, "unverified auto Enter default changed")
    #expect(!saved.voiceProcessingEnabled, "voice processing default changed")
    #expect(
      try saved.resolved(defaults: .standard).toggle.spec == "cmd+shift+space",
      "toggle default changed")
  }

  @Test("フィラー除去は初期設定と旧設定でオンになり、文字列の設定値は拒否する")
  func fillerRemovalDefaults() throws {
    #expect(AppSettings().fillerRemovalEnabled)
    let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"schema_version":1}"#.utf8))
    #expect(legacy.fillerRemovalEnabled)
    #expect(throws: DecodingError.self) {
      _ = try JSONDecoder().decode(
        AppSettings.self, from: Data(#"{"schema_version":1,"filler_removal_enabled":"false"}"#.utf8))
    }
  }

  @Test("voice processing decodes missing as off and rejects non-boolean values")
  func voiceProcessingDecodesMissingAsOff() throws {
    let legacy = try JSONDecoder().decode(
      AppSettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(!legacy.voiceProcessingEnabled, "legacy settings enabled voice processing")
    #expect(throws: (any Error).self) {
      _ = try JSONDecoder().decode(
        AppSettings.self,
        from: Data("{\"schema_version\":1,\"voice_processing_enabled\":\"true\"}".utf8))
    }
  }

  @Test("voice processing enabled and disabled round trip")
  func voiceProcessingRoundTrips() throws {
    for enabled in [false, true] {
      let settings = AppSettings(voiceProcessingEnabled: enabled)
      let decoded = try JSONDecoder().decode(
        AppSettings.self, from: JSONEncoder().encode(settings))
      #expect(decoded.voiceProcessingEnabled == enabled, "voice processing choice changed")
    }
  }

  @Test("auto Enter decodes missing as off and rejects non-boolean values")
  func autoEnterDecodesMissingAsOff() throws {
    let legacy = try JSONDecoder().decode(
      AppSettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(!legacy.autoEnterEnabled, "legacy settings enabled auto Enter")
    #expect(throws: (any Error).self) {
      _ = try JSONDecoder().decode(
        AppSettings.self,
        from: Data("{\"schema_version\":1,\"auto_enter_enabled\":\"true\"}".utf8))
    }
  }

  @Test("legacy auto Enter enabled sends nothing it cannot verify")
  func legacyAutoEnterKeepsVerifiedBehaviour() throws {
    let legacy = try JSONDecoder().decode(
      AppSettings.self,
      from: Data("{\"schema_version\":1,\"auto_enter_enabled\":true}".utf8))
    #expect(legacy.autoEnterEnabled, "legacy auto Enter setting was lost")
    #expect(!legacy.autoEnterUnverified, "legacy settings sent Enter it could not verify")
  }

  @Test("the legacy auto Enter mode is read once and never written back")
  func legacyAutoEnterModeMigrates() throws {
    let migrated = try JSONDecoder().decode(
      AppSettings.self,
      from: Data(
        "{\"schema_version\":1,\"auto_enter_enabled\":true,\"auto_enter_mode\":\"after_paste\"}"
          .utf8))
    #expect(migrated.autoEnterUnverified, "the terminal mode did not become the unverified setting")
    let json = String(bytes: try JSONEncoder().encode(migrated), encoding: .utf8) ?? ""
    #expect(!json.contains("auto_enter_mode"), "saving wrote the legacy mode back: \(json)")
    #expect(json.contains("auto_enter_unverified"), "the unverified setting was not saved: \(json)")
    for json in [
      "{\"schema_version\":1,\"auto_enter_mode\":\"verified\"}",
      "{\"schema_version\":1,\"auto_enter_mode\":\"unknown\"}",
      "{\"schema_version\":1,\"auto_enter_mode\":true}"
    ] {
      let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
      #expect(!decoded.autoEnterUnverified, "\(json) enabled the unverified setting")
    }
  }

  @Test("recording save defaults to off and round trips")
  func recordingSaveRoundTrips() throws {
    #expect(!AppSettings().recordingSaveEnabled, "recording save default changed")
    let old = try JSONDecoder().decode(AppSettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(!old.recordingSaveEnabled, "a file without the key enabled recording save")
    for enabled in [false, true] {
      var settings = AppSettings()
      settings.recordingSaveEnabled = enabled
      let decoded = try JSONDecoder().decode(
        AppSettings.self, from: try JSONEncoder().encode(settings))
      #expect(decoded.recordingSaveEnabled == enabled, "recording save \(enabled) was lost")
    }
  }

  @Test("keeping the text on the clipboard defaults to on, also for older files, and round trips")
  func keepTextOnClipboardRoundTrips() throws {
    #expect(AppSettings().keepTextOnClipboard, "keep-on-clipboard default changed")
    let old = try JSONDecoder().decode(AppSettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(old.keepTextOnClipboard, "a file without the key turned keep-on-clipboard off")
    for enabled in [false, true] {
      var settings = AppSettings()
      settings.keepTextOnClipboard = enabled
      let decoded = try JSONDecoder().decode(
        AppSettings.self, from: try JSONEncoder().encode(settings))
      #expect(decoded.keepTextOnClipboard == enabled, "keep-on-clipboard \(enabled) was lost")
    }
  }

  @Test("external control defaults to off, round trips, and rejects non-bool values")
  func externalControlRoundTrips() throws {
    #expect(!AppSettings().externalControlEnabled, "external control default changed")
    let old = try JSONDecoder().decode(AppSettings.self, from: Data("{\"schema_version\":1}".utf8))
    #expect(!old.externalControlEnabled, "a file without the key enabled external control")
    for enabled in [false, true] {
      var settings = AppSettings()
      settings.externalControlEnabled = enabled
      let decoded = try JSONDecoder().decode(
        AppSettings.self, from: try JSONEncoder().encode(settings))
      #expect(decoded.externalControlEnabled == enabled, "external control \(enabled) was lost")
    }
    #expect(throws: DecodingError.self) {
      _ = try JSONDecoder().decode(
        AppSettings.self,
        from: Data("{\"schema_version\":1,\"external_control_enabled\":\"true\"}".utf8))
    }
  }

  @Test("旧設定のpalette_keyは録音キーと重複しても無視し、保存し直すと消える")
  func ignoresLegacyPaletteKey() throws {
    let json = #"{"schema_version":1,"toggle_key":"ctrl+p","palette_key":"ctrl+p","speech_engine":"apple"}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    #expect(try settings.resolved(defaults: .standard).toggle.spec == "ctrl+p")
    #expect(settings.speechEngine == .apple)
    let saved = try JSONEncoder().encode(settings)
    let fields = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
    #expect(fields["palette_key"] == nil)
  }

  @Test("schema version remains required")
  func schemaVersionRemainsRequired() {
    for json in ["{}", "{\"schema_version\":null}"] {
      #expect(throws: (any Error).self, "\(json) を受理した") {
        _ = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
      }
    }
  }

  @Test("saved preferences win over the standard defaults")
  func savedPreferencesWinOverTheDefaults() throws {
    let config = try AppSettings(toggleKey: "opt+space").resolved(defaults: .standard)
    #expect(config.toggle.spec == "opt+space", "saved ignored")
  }

  @Test("explicit overrides win without mutating saved settings")
  func explicitOverridesWinWithoutMutatingSavedSettings() throws {
    let saved = AppSettings(
      toggleKey: "opt+space",
      autoEnterEnabled: true)
    let config = try saved.resolved(
      defaults: .standard, toggleOverride: "ctrl+l")
    #expect(config.toggle.spec == "ctrl+l", "precedence")
    #expect(saved.toggleKey == "opt+space", "override persisted")
  }

  @Test("effective conflict with explicit override is rejected")
  func effectiveConflictWithOverrideIsRejected() {
    #expect(throws: (any Error).self) {
      _ = try AppSettings(holdKey: "ctrl+j").resolved(
        defaults: .standard, toggleOverride: "ctrl+j")
    }
  }

  @Test("explicit override is held to the same rule as the saved settings")
  func explicitOverrideIsValidatedLikeSavedSettings() {
    for toggleOverride in ["a", "shift+a"] {
      do {
        let config = try AppSettings().resolved(defaults: .standard, toggleOverride: toggleOverride)
        Issue.record("plain typing accepted from the command line: \(config.toggle.spec)")
      } catch AppSettingsError.modifierRequired {
      } catch {
        Issue.record("rejected for another reason: \(error)")
      }
    }
  }

  @Test("changes wait until recording ends")
  func changesWaitUntilRecordingEnds() throws {
    var runtime = HotkeyRuntime(configuration: .standard)
    runtime.beginSession()
    runtime.update(try AppSettings(toggleKey: "opt+space").resolved(defaults: .standard))
    #expect(
      runtime.active.toggle.spec == "cmd+shift+space" && runtime.hasPendingChange,
      "recording key changed")
    runtime.endSession()
    #expect(
      runtime.active.toggle.spec == "opt+space" && !runtime.hasPendingChange, "pending lost")
  }

  @Test("latest pending choice wins and returning to active clears pending")
  func latestPendingChoiceWins() throws {
    var runtime = HotkeyRuntime(configuration: .standard)
    runtime.beginSession()
    runtime.update(try AppSettings(toggleKey: "opt+space").resolved(defaults: .standard))
    runtime.update(.standard)
    #expect(!runtime.hasPendingChange, "stale pending change")
    runtime.endSession()
    #expect(runtime.active.toggle.spec == "cmd+shift+space", "reverted choice lost")
  }

  @Test("recorded key preserves modifiers and rejects ordinary typing")
  func recordedKeyPreservesModifiers() throws {
    let binding = try HotkeyBinding.recorded(
      keyCode: 49, command: false, shift: false, control: false, option: true)
    #expect(binding.spec == "opt+space", "wrong captured shortcut")
    #expect(throws: (any Error).self) {
      _ = try HotkeyBinding.recorded(
        keyCode: 40, command: false, shift: true, control: false, option: false)
    }
    #expect(throws: (any Error).self) {
      _ = try HotkeyBinding.recorded(
        keyCode: 999, command: true, shift: false, control: false, option: false)
    }
  }
}
