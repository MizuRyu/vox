import AppKit
import ServiceManagement
import VoxCore

enum ReplayAction: Equatable {
  case paste
  case recognize(SpeechEngine)
}

enum RecordingMenuAction {
  case primary, resumeDiscarded

  func startParameters(target: NSRunningApplication?, discarded: DiscardedTranscript)
    -> (target: NSRunningApplication, initialText: String)? {
    guard let target else { return nil }
    switch self {
    case .primary: return (target, "")
    case .resumeDiscarded: return discarded.text.map { (target, $0) }
    }
  }
}

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
  var onRecordingAction: ((RecordingMenuAction) -> Void)?
  /// nil は確定前、空配列は本文のみ。
  var replayEngines: (() -> [SpeechEngine]?)?
  var onReplay: ((ReplayAction) -> Void)?
  var hasDiscardedText: (() -> Bool)?
  var onCopyDiscardedText: (() -> Void)?
  var onShowSettings: (() -> Void)?
  var onRequestPermissions: (() -> Void)?
  var onQuit: (() -> Void)?
  var onMenuWillOpen: (() -> Void)?
  var diagnosticsEnabled: (() -> Bool)?
  var onSetDiagnosticsEnabled: ((Bool) -> Void)?
  var logURL: (() -> URL?)?

  private let statusItem: NSStatusItem?
  private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private let primary = NSMenuItem(title: "", action: #selector(runPrimary), keyEquivalent: "")
  private let pasteLast = NSMenuItem(title: "直前の本文を貼り付け", action: #selector(pasteLastText), keyEquivalent: "")
  private let recognizeLast = NSMenuItem(title: "直前の録音を別モデルで再認識", action: nil, keyEquivalent: "")
  private let copyDiscarded = NSMenuItem(
    title: "直前に破棄した本文をコピー", action: #selector(copyDiscardedText), keyEquivalent: "")
  private let resumeDiscarded = NSMenuItem(
    title: "直前に破棄した本文から録音を再開", action: #selector(resumeDiscardedText), keyEquivalent: "")
  private let permissions = NSMenuItem(
    title: "権限を確認…", action: #selector(requestPermissions), keyEquivalent: "")
  private let login = NSMenuItem(
    title: "ログイン時に開く", action: #selector(toggleLoginItem), keyEquivalent: "")
  private let diagnostics = NSMenuItem(
    title: "音声の診断を記録（音声は保存しません）", action: #selector(toggleDiagnostics),
    keyEquivalent: "")
  private let openLog = NSMenuItem(
    title: "診断ログを開く…", action: #selector(openLogAction), keyEquivalent: "")
  private let loginService = LoginItemService()
  private var phase: ResidentPhase = .idle
  private var permissionRequestInFlight = false

  init(
    menu: NSMenu = NSMenu(),
    statusItem: NSStatusItem? = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  ) {
    self.statusItem = statusItem
    super.init()
    statusItem?.button?.image = NSImage(
      systemSymbolName: "waveform", accessibilityDescription: "Vox")
    statusItem?.button?.toolTip = "Vox（待機中）"
    menu.autoenablesItems = false
    status.isEnabled = false
    menu.delegate = self
    for item in [primary, pasteLast, copyDiscarded, resumeDiscarded, permissions, login, diagnostics] { item.target = self }
    menu.addItem(status)
    menu.addItem(primary)
    menu.addItem(pasteLast)
    menu.addItem(recognizeLast)
    menu.addItem(copyDiscarded)
    menu.addItem(resumeDiscarded)
    menu.addItem(permissions)
    menu.addItem(NSMenuItem.separator())
    menu.addItem(NSMenuItem(title: "設定…", action: #selector(showSettings), keyEquivalent: ","))
    menu.items.last?.keyEquivalentModifierMask = [.command]
    menu.items.last?.target = self
    menu.addItem(login)
    menu.addItem(diagnostics)
    openLog.target = self
    menu.addItem(openLog)
    menu.addItem(NSMenuItem.separator())
    let quit = NSMenuItem(title: "Voxを終了", action: #selector(quit), keyEquivalent: "q")
    quit.keyEquivalentModifierMask = [.command]
    quit.target = self
    menu.addItem(quit)
    statusItem?.menu = menu
    update(phase: .idle)
    NotificationCenter.default.addObserver(
      self, selector: #selector(screenParametersChanged(_:)),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    logFrames(reason: "startup")
  }

  /// 項目の位置と可視性は OS が決める（Vox は矩形を計算しない）。
  /// 画面外に置かれた回を後から確かめられるよう、配置が変わりうる契機で座標だけ残す。
  func logFrames(reason: String) {
    guard let statusItem else { return }
    voxLog(
      StatusItemDiagnostics.framesLine(
        reason: reason, visible: statusItem.isVisible,
        button: (statusItem.button?.window?.frame).map(Self.diagnosticRect),
        screens: NSScreen.screens.map { Self.diagnosticRect($0.frame) }))
  }

  private static func diagnosticRect(_ frame: CGRect) -> StatusItemDiagnostics.Rect {
    .init(
      x: frame.origin.x, y: frame.origin.y, width: frame.size.width, height: frame.size.height)
  }

  @objc private func screenParametersChanged(_ notification: Notification) {
    logFrames(reason: "screen_change")
  }

  func update(phase: ResidentPhase, detail: String? = nil) {
    self.phase = phase
    let title = detail ?? ResidentPresentation.statusTitle(for: phase)
    status.title = "状態: \(title)"
    primary.title = ResidentPresentation.primaryActionTitle(for: phase)
    primary.isEnabled = !permissionRequestInFlight && ResidentPresentation.canToggleRecording(in: phase)
    permissions.isHidden = phase != .permissionRequired && phase != .error
    refreshRecoveryItems()
    statusItem?.button?.toolTip = "Vox（\(title)）"
    statusItem?.button?.image = NSImage(
      systemSymbolName: phase == .recording ? "waveform.circle.fill" : "waveform",
      accessibilityDescription: "Vox（\(title)）")
  }

  func configureLog(url: URL?, error: String?) {
    logURL = { url }
    openLog.isEnabled = url != nil
    openLog.title = error ?? "診断ログを開く…"
    openLog.toolTip = error
  }

  func setPermissionRequestInFlight(_ inFlight: Bool) {
    permissionRequestInFlight = inFlight
    primary.isEnabled = !inFlight && ResidentPresentation.canToggleRecording(in: phase)
    permissions.isEnabled = !inFlight
    refreshRecoveryItems()
  }

  func menuWillOpen(_ menu: NSMenu) {
    onMenuWillOpen?()
    refreshRecoveryItems()
    refreshLoginItem()
    diagnostics.state = diagnosticsEnabled?() == true ? .on : .off
  }

  private func refreshRecoveryItems() {
    let allowed = phase == .idle && !permissionRequestInFlight
    let available = hasDiscardedText?() == true
    copyDiscarded.isHidden = !available
    resumeDiscarded.isHidden = !available
    resumeDiscarded.isEnabled = available && allowed
    let engines = replayEngines?()
    pasteLast.isHidden = engines == nil
    pasteLast.isEnabled = engines != nil && allowed
    recognizeLast.isHidden = engines?.isEmpty ?? true
    recognizeLast.isEnabled = !recognizeLast.isHidden && allowed
    guard let engines, !engines.isEmpty else {
      recognizeLast.submenu = nil
      return
    }
    if let submenu = recognizeLast.submenu, submenu.items.compactMap({ $0.representedObject as? SpeechEngine }) == engines {
      for item in submenu.items { item.isEnabled = allowed }
      return
    }
    let submenu = NSMenu(title: recognizeLast.title)
    submenu.autoenablesItems = false
    for engine in engines {
      let item = NSMenuItem(title: engine.displayName, action: #selector(recognizeLastAudio(_:)), keyEquivalent: "")
      item.target = self
      item.isEnabled = allowed
      item.representedObject = engine
      submenu.addItem(item)
    }
    recognizeLast.submenu = submenu
  }

  private func refreshLoginItem() {
    login.title = "ログイン時に開く"
    switch loginService.state {
    case .disabled:
      login.state = .off
      login.isEnabled = true
      login.toolTip = nil
    case .enabled:
      login.state = .on
      login.isEnabled = true
      login.toolTip = nil
    case .requiresApproval:
      login.state = .mixed
      login.isEnabled = true
      login.toolTip = "システム設定で許可が必要です"
    case .unavailable:
      login.state = .off
      login.isEnabled = false
      login.toolTip = "Vox.appでのみ使えます"
    }
  }

  @objc private func runPrimary() {
    if phase == .permissionRequired {
      onRequestPermissions?()
    } else {
      onRecordingAction?(.primary)
    }
  }
  @objc private func copyDiscardedText() { onCopyDiscardedText?() }
  @objc private func pasteLastText() {
    guard pasteLast.isEnabled else { return }
    onReplay?(.paste)
  }
  @objc private func recognizeLastAudio(_ sender: NSMenuItem) {
    guard recognizeLast.isEnabled, let engine = sender.representedObject as? SpeechEngine else { return }
    onReplay?(.recognize(engine))
  }
  @objc private func resumeDiscardedText() { onRecordingAction?(.resumeDiscarded) }
  @objc private func requestPermissions() { onRequestPermissions?() }
  @objc private func showSettings() { onShowSettings?() }
  @objc private func quit() { onQuit?() }
  @objc private func toggleDiagnostics() {
    let enabled = diagnosticsEnabled?() != true
    onSetDiagnosticsEnabled?(enabled)
    diagnostics.state = enabled ? .on : .off
  }
  @objc private func openLogAction() {
    guard let url = logURL?() else { return }
    NSWorkspace.shared.open(url)
  }

  @objc private func toggleLoginItem() {
    let state = loginService.state
    switch ResidentLoginPolicy.action(for: state) {
    case .openSystemSettings:
      SMAppService.openSystemSettingsLoginItems()
      return
    case .none:
      return
    case .register:
      do {
        try loginService.register()
        refreshLoginItem()
      } catch {
        login.title = "ログイン時に開く（登録できませんでした）"
        login.toolTip = "ログイン項目に登録できませんでした。システム設定の「ログイン項目」を確認してください。"
      }
    case .unregister:
      do {
        try loginService.unregister()
        refreshLoginItem()
      } catch {
        login.title = "ログイン時に開く（解除できませんでした）"
        login.toolTip = "ログイン項目から外せませんでした。システム設定の「ログイン項目」を確認してください。"
      }
    }
  }
}
