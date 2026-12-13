// 設定画面と常駐の間。保存された設定をホットキーと HUD に配り、閉じたあとの key window を戻す。

import Foundation
import VoxCore

@MainActor
final class SettingsCoordinator {
  private let controller: SettingsController
  private let hud: HudPanel
  private let hotkeys: HotkeyMonitor
  private weak var lane: SpeechLane?
  private var phase = SessionPhase.idle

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
      apply(configuration)
      updateStandby()
    }
    controller.onClose = { [weak self] in
      guard let self else { return }
      if controller.shouldFocusHudAfterClosing(textEntryEnabled: hud.textEntryEnabled) {
        hud.makeKeyAgain()
      }
    }
    hud.model.onSettings = { [weak self] in self?.controller.show() }
    apply(controller.activeConfiguration)
    // The settings window receives captured shortcuts before they can start/finish recording.
    hotkeys.isSuspended = { [weak self] in self?.controller.isKeyWindow == true }
  }

  private func apply(_ configuration: HotkeyConfiguration) {
    hotkeys.toggleChord = configuration.toggle
    hotkeys.hold = configuration.hold
    hud.model.toggleShortcutLabel = configuration.toggle.label
  }

  var snapshot: AppSettings { controller.snapshot }

  func listen() { controller.listen() }
  func reload() { controller.reload() }
  func beginSession() { controller.beginSession() }
  func endSession() { controller.endSession() }
  func hide() { controller.hide() }
  func enableStandby(using lane: SpeechLane) {
    self.lane = lane
    updateStandby()
  }

  func transition(to phase: SessionPhase) {
    self.phase = phase
    controller.transition(to: phase)
    updateStandby()
  }

  private func updateStandby() {
    guard phase == .idle else { return }
    lane?.setStandbyEngine(snapshot.speechEngine)
  }
}
