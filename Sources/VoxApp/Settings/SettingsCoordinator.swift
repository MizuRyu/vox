// 設定画面と常駐の間。保存された設定をホットキーと HUD に配り、閉じたあとの key window を戻す。

import Foundation
import VoxCore

@MainActor
final class SettingsCoordinator {
  private let controller: SettingsController
  private let hud: HudPanel
  private let hotkeys: HotkeyMonitor
  private weak var lane: SpeechLane?
  private var phase = SettingsPresentationState.Phase.idle

  init(
    controller: SettingsController, hud: HudPanel, hotkeys: HotkeyMonitor
  ) {
    self.controller = controller
    self.hud = hud
    self.hotkeys = hotkeys
  }

  func connect() {
    controller.onConfigurationChange = { [weak self] configuration in
      guard let self else { return }
      VoxConfig.toggleChord = configuration.toggle
      hotkeys.toggleChord = configuration.toggle
      hotkeys.hold = configuration.hold
      hud.model.toggleShortcutLabel = configuration.toggle.label
      updateStandby()
    }
    controller.onClose = { [weak self] in
      guard let self else { return }
      switch controller.focusAfterClosing(textEntryEnabled: VoxConfig.textEntryEnabled) {
      case .hud: hud.makeKeyAgain()
      case .none: break
      }
    }
    hud.model.onSettings = { [weak self] in self?.controller.show() }
    hud.model.toggleShortcutLabel = controller.activeConfiguration.toggle.label
    hotkeys.hold = controller.activeConfiguration.hold
    // The settings window receives captured shortcuts before they can start/finish recording.
    hotkeys.isSuspended = { [weak self] in self?.controller.isKeyWindow == true }
  }

  var autoEnterEnabled: Bool { controller.autoEnterEnabled }
  var autoEnterUnverified: Bool { controller.autoEnterUnverified }
  var voiceProcessingEnabled: Bool { controller.voiceProcessingEnabled }
  var microphoneInput: MicrophoneInput { controller.microphoneInput }
  var speechEngine: SpeechEngine { controller.speechEngine }
  var externalControlEnabled: Bool { controller.externalControlEnabled }
  var recordingSaveEnabled: Bool { controller.recordingSaveEnabled }
  var rememberHudPosition: Bool { controller.rememberHudPosition }
  var keepTextOnClipboard: Bool { controller.keepTextOnClipboard }

  func listen() { controller.listen() }
  func reload() { controller.reload() }
  func beginSession() { controller.beginSession() }
  func endSession() { controller.endSession() }
  func hide() { controller.hide() }
  func enableStandby(using lane: SpeechLane) {
    self.lane = lane
    updateStandby()
  }

  func transition(to phase: SettingsPresentationState.Phase) {
    self.phase = phase
    controller.transition(to: phase)
    updateStandby()
  }

  private func updateStandby() {
    guard phase == .idle else { return }
    lane?.setStandbyEngine(speechEngine)
  }
}
