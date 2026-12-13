// 常駐 UI の持ち主。メニューバー、操作ウィンドウ、権限チェックリスト、ログイン項目の起動を束ねる。
// 録音そのものは VoxController が持ち、ここは phase を受け取って表示に反映するだけ。

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import VoxCore

@MainActor
final class ResidentCoordinator: NSObject, NSApplicationDelegate {
  private let options: VoxOptions
  private let settings: SettingsController
  private let isBundled: Bool
  /// stderr のリダイレクトと肥大化の抑止はこのインスタンスが生きている間だけ効く。
  private let log: AppLogRouter?
  private let logError: String?
  private var controller: VoxController?
  private var settingsLauncher: SettingsLauncher?
  private var statusItemController: StatusItemController?
  private var appControlsWindow: AppControlsWindow?
  private var instanceLock: AppInstanceLock?
  private var integrityMonitor: ExecutableIntegrityMonitor?
  private var isTerminating = false
  private var executableInvalidated = false
  private var permissionRequestInFlight = false
  private var hotkeyEnableTask: Task<Void, Never>?
  private var hotkeyEnableTaskID: UInt64 = 0
  private var retryHotkeyEnableAfterCurrentTask = false
  private var menuTargetApplication: NSRunningApplication?
  private var pendingMenuActionTask: Task<Void, Never>?
  private var pendingMenuActionTaskID: UInt64 = 0
  private var controllerStarted = false
  private var lastSetupPermissions: SetupPermissions?

  init(
    options: VoxOptions, settings: SettingsController,
    isBundled: Bool, log: AppLogRouter?, logError: String?
  ) {
    self.options = options
    self.settings = settings
    self.isBundled = isBundled
    self.log = log
    self.logError = logError
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    MainActor.assumeIsolated {
      if options.settingsOnly {
        let launcher = SettingsLauncher(controller: settings)
        settingsLauncher = launcher
        launcher.open()
        return
      }
      do {
        instanceLock = try AppInstanceLock(url: AppInstanceLock.standardURL)
      } catch AppInstanceLock.LockError.alreadyRunning {
        voxWrite(Data("Voxはすでに起動しています。\n".utf8), to: .standardError)
        NSApplication.shared.terminate(nil)
        return
      } catch {
        voxWrite(Data("Voxの多重起動を確認できませんでした。\n".utf8), to: .standardError)
        NSApplication.shared.terminate(nil)
        return
      }
      let writer = MetricsWriter(path: options.metricsPath ?? defaultMetricsPath(isBundled: isBundled))
      let historyWriter = HistoryWriter(path: options.historyPath)
      let controller = VoxController(metrics: writer, history: historyWriter, settings: settings, options: options)
      self.controller = controller
      controller.verifyHotkeysReenable = { [weak self] in
        guard let self else { return false }
        return await self.verifyHotkeysReenable()
      }
      controller.performHotkeysTapEnable = { [weak self] action in
        self?.performIfHotkeysAllowed(action) ?? false
      }
      controller.onHotkeysReenableBlocked = { [weak self] in
        self?.handleHotkeysReenableBlocked()
      }
      startIntegrityMonitor()
      let status = StatusItemController()
      statusItemController = status
      let controls = AppControlsWindow()
      appControlsWindow = controls
      controller.onResidentPhaseChange = { [weak self, weak status, weak controls] phase, detail in
        status?.update(phase: phase, detail: detail)
        controls?.update(phase: phase, detail: detail)
        if phase == .idle { self?.refreshSetupPermissions() }
      }
      wireStatusItem(status, controller: controller)
      wireControlsWindow(controls)
      status.update(phase: .starting)
      controls.update(phase: .starting)
      if ResidentControlPolicy.shouldShowWindow(
        for: .startup(isBundled: isBundled, launchedAtLogin: launchedAsLoginItem()),
        permissionsReady: inputPermissionsReady && microphoneAuthorization() == .authorized) {
        controls.show()
      }
      startController(
        controller, status: status, controls: controls, writer: writer,
        historyWriter: historyWriter)
    }
  }

  @MainActor
  private func wireStatusItem(_ status: StatusItemController, controller: VoxController) {
    status.onMenuWillOpen = { [weak self] in self?.captureMenuTarget() }
    status.replayEngines = { [weak controller] in controller?.lastRecording?.alternatives }
    status.onReplay = { [weak self, weak controller] action in
      guard let self, let controller, controllerStarted, !isTerminating, !executableInvalidated,
        integrityMonitor?.isValid ?? true, !permissionRequestInFlight, pendingMenuActionTask == nil,
        controller.residentPhase == .idle else { return }
      controller.performReplay(action, target: takeMenuTarget())
    }
    status.onShowSettings = { [weak self] in self?.settings.show() }
    status.hasDiscardedText = { [weak controller] in controller?.hasDiscardedText == true }
    status.onCopyDiscardedText = { [weak controller] in controller?.copyDiscardedText() }
    status.onRecordingAction = { [weak self, weak controller] action in
      self?.performRecordingAction(action, using: controller)
    }
    status.onRequestPermissions = { [weak self] in self?.showSetup() }
    status.onQuit = { NSApplication.shared.terminate(nil) }
    status.diagnosticsEnabled = { [weak controller] in controller?.audioDiagnosticsEnabled == true }
    status.onSetDiagnosticsEnabled = { [weak controller] enabled in
      controller?.audioDiagnosticsEnabled = enabled
      voxLog("audio_diagnostics enabled=\(enabled)")
    }
    status.configureLog(url: log?.url, error: logError)
  }

  @MainActor
  private func wireControlsWindow(_ controls: AppControlsWindow) {
    controls.onShowSettings = { [weak self] in self?.settings.show() }
    controls.onRequestPermission = { [weak self] permission in
      self?.requestSetupPermission(permission)
    }
    controls.onRefreshPermissions = { [weak self] userInitiated in
      self?.refreshSetupPermissions(retryHotkeys: userInitiated)
    }
    controls.updatePermissions(currentSetupPermissions())
    controls.onQuit = { NSApplication.shared.terminate(nil) }
  }

  @MainActor
  private func startController(
    _ controller: VoxController, status: StatusItemController, controls: AppControlsWindow,
    writer: MetricsWriter, historyWriter: HistoryWriter
  ) {
    Task { @MainActor in
      guard !self.isTerminating else { return }
      if !isBundled, !(await ensureMicrophoneAccess()) {
        voxWrite(Data("マイクの使用が許可されていないため起動できません。\n".utf8), to: .standardError)
        NSApplication.shared.terminate(nil)
        return
      }
      guard !self.isTerminating, !self.executableInvalidated else { return }
      do {
        // Complete callback/settings wiring even if event-tap creation later fails.
        // The checklist enables hotkeys after integrity and required grants are confirmed.
        try controller.start(enableHotkeys: false)
        self.controllerStarted = true
      } catch {
        status.update(phase: .error, detail: "起動できませんでした。Voxを終了して開き直してください")
        controls.update(phase: .error, detail: "起動できませんでした。Voxを終了して開き直してください")
        return
      }
      self.refreshSetupPermissions(retryHotkeys: true)
      print(
        "vox ready. \(settings.activeConfiguration.toggle)で開始 / 確定、escで破棄。"
          + "metrics=\(writer.displayPath) history=\(historyWriter.displayPath)")
      fflush(stdout)
    }
  }

  @objc func showSettings(_ sender: Any?) {
    settings.show()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard !isTerminating else { return false }
    guard !options.settingsOnly else {
      settings.show()
      return true
    }
    showSetup()
    return true
  }

  /// ADR-022。`vox://record/…`。受け付けるかは設定と録音の状態で VoxController が決める。
  func application(_ application: NSApplication, open urls: [URL]) {
    for url in urls {
      let outcome: (kind: String, reason: String?)
      switch ExternalCommand.parse(url) {
      case .failure(let error):
        outcome = ("-", error.rawValue)
      case .success(let command):
        // 受け付けた時の nil と、まだ録音を扱えない時を分ける。
        if let controller {
          outcome = (command.kind, controller.performExternal(command))
        } else {
          outcome = (command.kind, "not_ready")
        }
      }
      voxLog(
        "external_command kind=\(outcome.kind) accepted=\(outcome.reason == nil) "
          + "reason=\(outcome.reason ?? "-")")
    }
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    integrityMonitor?.checkNow()
    refreshSetupPermissions(retryHotkeys: true)
  }

  private func startIntegrityMonitor() {
    guard let executablePath = ExecutableIntegrityMonitor.currentExecutablePath() else {
      if isBundled {
        handleExecutableInvalidated(reason: .executableMissing)
      } else {
        voxLog("executable_integrity_monitor skipped reason=path_unavailable")
      }
      return
    }
    let monitor = ExecutableIntegrityMonitor(
      executablePath: executablePath,
      onInvalidated: { [weak self] reason in
        self?.handleExecutableInvalidated(reason: reason)
      },
      onDeferred: { [weak self] in
        self?.handleExecutableDeferred()
      },
      onRecovered: { [weak self] in
        self?.refreshSetupPermissions(retryHotkeys: true)
      })
    integrityMonitor = monitor
    monitor.start()
  }

  private func verifyHotkeysReady(requireMicrophone: Bool) async -> Bool {
    guard !isTerminating, !executableInvalidated else { return false }
    guard await checkPermissionsAsync(requireMicrophone: requireMicrophone),
      !Task.isCancelled, !isTerminating, !executableInvalidated
    else { return false }
    if let integrityMonitor, !(await integrityMonitor.verifyNow()) { return false }
    guard !Task.isCancelled, !isTerminating, !executableInvalidated,
      integrityMonitor?.isHotkeysAllowed ?? true
    else { return false }
    // 整合性検証の間に権限が取り消された場合も見逃さず、直後に最新の整合性可否を再確認する。
    guard await checkPermissionsAsync(requireMicrophone: requireMicrophone) else { return false }
    return !Task.isCancelled && !isTerminating && !executableInvalidated
      && (integrityMonitor?.isHotkeysAllowed ?? true)
  }

  private func checkPermissionsAsync(requireMicrophone: Bool) async -> Bool {
    await Task.detached(priority: .userInitiated) {
      if requireMicrophone {
        return currentSetupPermissions().isComplete
      }
      return AXIsProcessTrusted() && CGPreflightListenEventAccess() && CGPreflightPostEventAccess()
    }.value
  }

  private func verifyHotkeysReenable() async -> Bool {
    await verifyHotkeysReady(requireMicrophone: false)
  }

  /// 整合性監視の状態ロックと同じ同期区間内でタップの作成・再有効化を実行する。
  private func performIfHotkeysAllowed(_ action: () throws -> Void) rethrows -> Bool {
    guard !isTerminating, !executableInvalidated else { return false }
    guard let integrityMonitor else {
      try action()
      return true
    }
    return try integrityMonitor.performIfHotkeysAllowed {
      try action()
      return true
    } ?? false
  }

  private func handleHotkeysReenableBlocked() {
    guard !isTerminating, !executableInvalidated, integrityMonitor?.isValid ?? true else { return }
    controller?.finishActiveHoldOnHotkeyLoss()
    // 検証失敗と一時エラー回復通知が競合していた場合、回復済みならここで再登録を試行する。
    refreshSetupPermissions(retryHotkeys: integrityMonitor?.isHotkeysAllowed ?? false)
  }

  private func handleExecutableDeferred() {
    guard !isTerminating, !executableInvalidated, !(integrityMonitor?.isHotkeysAllowed ?? true) else {
      return
    }
    cancelPendingHotkeyTasks()
    controller?.disableHotkeysImmediately()
    controller?.finishActiveHoldOnHotkeyLoss()
  }

  private func handleExecutableInvalidated(reason: ExecutableInvalidationReason) {
    guard !executableInvalidated else { return }
    executableInvalidated = true
    cancelPendingHotkeyTasks()
    // アクティブな CGEventTap を最優先で外し、WindowServer の入力拒否による硬直を防ぐ。
    controller?.disableHotkeysImmediately()
    voxLog("executable_invalidated reason=\(reason.logLabel) action=terminate")
    guard !isTerminating else { return }
    NSApplication.shared.terminate(nil)
  }

  private func cancelPendingHotkeyTasks() {
    retryHotkeyEnableAfterCurrentTask = false
    hotkeyEnableTaskID &+= 1
    hotkeyEnableTask?.cancel()
    hotkeyEnableTask = nil
    pendingMenuActionTaskID &+= 1
    pendingMenuActionTask?.cancel()
    pendingMenuActionTask = nil
  }

  private func showSetup() {
    guard !isTerminating else { return }
    // メニューバー項目を押せないときに利用者が取れる唯一の操作なので、ここで矩形を残す。
    statusItemController?.logFrames(reason: "setup_opened")
    refreshSetupPermissions(retryHotkeys: true)
    appControlsWindow?.show()
  }

  private var inputPermissionsReady: Bool {
    AXIsProcessTrusted() && CGPreflightListenEventAccess() && CGPreflightPostEventAccess()
  }

  private func refreshSetupPermissions(retryHotkeys: Bool = false) {
    guard !options.settingsOnly, !isTerminating, !executableInvalidated else { return }
    guard integrityMonitor?.isValid ?? true else { return }
    let snapshot = currentSetupPermissions()
    appControlsWindow?.updatePermissions(snapshot)
    if !snapshot.isComplete { cancelPendingHotkeyTasks() }
    guard controllerStarted, !permissionRequestInFlight, let controller else { return }
    let changed = snapshot != lastSetupPermissions
    lastSetupPermissions = snapshot
    if snapshot.isComplete {
      guard changed || retryHotkeys else { return }
      enableHotkeysAfterVerification(controller: controller)
    } else {
      cancelPendingHotkeyTasks()
      if !inputPermissionsReady {
        controller.disableHotkeysImmediately()
        controller.finishActiveHoldOnHotkeyLoss()
      }
      if controller.residentPhase == .idle {
        controller.disableHotkeysWhenIdle()
        statusItemController?.update(phase: .permissionRequired)
        appControlsWindow?.update(phase: .permissionRequired)
      }
    }
  }

  private func enableHotkeysAfterVerification(controller: VoxController) {
    if controller.isHotkeysRunning {
      statusItemController?.update(phase: controller.residentPhase)
      appControlsWindow?.update(phase: controller.residentPhase)
      return
    }
    guard hotkeyEnableTask == nil else {
      retryHotkeyEnableAfterCurrentTask = true
      return
    }
    retryHotkeyEnableAfterCurrentTask = false
    hotkeyEnableTaskID &+= 1
    let taskID = hotkeyEnableTaskID
    hotkeyEnableTask = Task { @MainActor [weak self, weak controller] in
      defer {
        if let self, self.hotkeyEnableTaskID == taskID {
          self.hotkeyEnableTask = nil
          let shouldRetry = self.retryHotkeyEnableAfterCurrentTask
          self.retryHotkeyEnableAfterCurrentTask = false
          if shouldRetry, let controller, !controller.isHotkeysRunning,
            !self.isTerminating, !self.executableInvalidated {
            self.refreshSetupPermissions(retryHotkeys: true)
          }
        }
      }
      guard let self, let controller else { return }
      guard await self.verifyHotkeysReady(requireMicrophone: true),
        !Task.isCancelled, self.hotkeyEnableTaskID == taskID
      else { return }
      do {
        guard try self.performIfHotkeysAllowed({ try controller.enableHotkeys() }) else { return }
        self.statusItemController?.update(phase: controller.residentPhase)
        self.appControlsWindow?.update(phase: controller.residentPhase)
      } catch {
        self.statusItemController?.update(phase: .error, detail: "ショートカットを登録できませんでした。Voxを開き直してください")
        self.appControlsWindow?.update(phase: .error, detail: "ショートカットを登録できませんでした。Voxを開き直してください")
      }
    }
  }

  private func requestSetupPermission(_ permission: SetupPermission) {
    guard !isTerminating, !permissionRequestInFlight else { return }
    let snapshot = currentSetupPermissions()
    guard !snapshot.isGranted(permission) else {
      refreshSetupPermissions(retryHotkeys: true)
      return
    }
    permissionRequestInFlight = true
    statusItemController?.setPermissionRequestInFlight(true)
    appControlsWindow?.setPermissionRequestInFlight(true)
    Task { @MainActor in
      defer {
        self.permissionRequestInFlight = false
        self.statusItemController?.setPermissionRequestInFlight(false)
        self.appControlsWindow?.setPermissionRequestInFlight(false)
        self.refreshSetupPermissions(retryHotkeys: true)
      }
      guard !self.isTerminating else { return }
      switch permission {
      case .microphone:
        switch microphoneAuthorization() {
        case .notDetermined:
          _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .denied:
          openPermissionSettings(permission)
        case .authorized, .restricted, .unknown:
          break
        }
      case .accessibility:
        // Register this app as a requester, then take the user to its settings.
        // Never assume the request's return value means access was granted.
        if !AXIsProcessTrusted() {
          let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
          _ = AXIsProcessTrustedWithOptions(options)
        } else if !CGPreflightPostEventAccess() {
          _ = CGRequestPostEventAccess()
        }
        openPermissionSettings(permission)
      case .inputMonitoring:
        _ = CGRequestListenEventAccess()
        openPermissionSettings(permission)
      }
    }
  }

  private func openPermissionSettings(_ permission: SetupPermission) {
    let pane: String
    switch permission {
    case .microphone: pane = "Privacy_Microphone"
    case .accessibility: pane = "Privacy_Accessibility"
    case .inputMonitoring: pane = "Privacy_ListenEvent"
    }
    // Pane links are best effort; manual navigation remains visible in the checklist.
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane),
      NSWorkspace.shared.open(url) { return }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences")
    else { return }
    NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, _ in }
  }

  private func captureMenuTarget() {
    let candidate = NSWorkspace.shared.frontmostApplication
    menuTargetApplication = ResidentTargetPolicy.isEligible(
      bundleIdentifier: candidate?.bundleIdentifier) ? candidate : nil
  }

  private func takeMenuTarget() -> NSRunningApplication? {
    defer { menuTargetApplication = nil }
    return menuTargetApplication
  }

  private func performRecordingAction(_ action: RecordingMenuAction, using controller: VoxController?) {
    guard let controller, controllerStarted, !isTerminating, !executableInvalidated,
      integrityMonitor?.isValid ?? true, !permissionRequestInFlight
    else { return }
    guard action == .primary || controller.residentPhase == .idle else { return }
    if ResidentPermissionPolicy.primaryAction(for: controller.residentPhase) == .performImmediately {
      _ = controller.performMenuAction(action, target: nil)
      return
    }
    guard currentSetupPermissions().isComplete else {
      showSetup()
      return
    }
    if controller.isHotkeysRunning {
      if !controller.performMenuAction(action, target: takeMenuTarget()) {
        showMissingPasteTargetError()
      }
      return
    }
    guard pendingMenuActionTask == nil else { return }
    guard let capturedTarget = takeMenuTarget() else {
      showMissingPasteTargetError()
      return
    }
    pendingMenuActionTaskID &+= 1
    let taskID = pendingMenuActionTaskID
    pendingMenuActionTask = Task { @MainActor [weak self, weak controller] in
      defer {
        if self?.pendingMenuActionTaskID == taskID { self?.pendingMenuActionTask = nil }
      }
      guard let self, let controller else { return }
      guard await self.verifyHotkeysReady(requireMicrophone: true),
        !Task.isCancelled, self.pendingMenuActionTaskID == taskID
      else { return }
      do {
        guard try self.performIfHotkeysAllowed({ try controller.enableHotkeys() }) else { return }
      } catch {
        self.statusItemController?.update(phase: .error, detail: "ショートカットを登録できませんでした")
        self.appControlsWindow?.update(phase: .error, detail: "ショートカットを登録できませんでした")
        return
      }
      // 検証待ちの間に別経路で録音が始まっていたら、開始要求で他人の録音を確定させない。
      guard controller.residentPhase == .idle else { return }
      if !controller.performMenuAction(action, target: capturedTarget) {
        self.showMissingPasteTargetError()
      }
    }
  }

  private func showMissingPasteTargetError() {
    statusItemController?.update(phase: .error, detail: "貼り付け先のアプリを確認できませんでした")
    appControlsWindow?.update(phase: .error, detail: "貼り付け先のアプリを確認できませんでした")
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !isTerminating else { return .terminateLater }
    isTerminating = true
    cancelPendingHotkeyTasks()
    integrityMonitor?.stop()
    controller?.disableHotkeysImmediately()
    Task { @MainActor in
      await controller?.shutdown()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

func microphoneAuthorization() -> ResidentMicrophoneAuthorization {
  switch AVCaptureDevice.authorizationStatus(for: .audio) {
  case .authorized: .authorized
  case .notDetermined: .notDetermined
  case .denied: .denied
  case .restricted: .restricted
  @unknown default: .unknown
  }
}

/// マイク権限。プローブの ensureMicrophoneAccess と同じ手順。
@MainActor
func ensureMicrophoneAccess() async -> Bool {
  switch AVCaptureDevice.authorizationStatus(for: .audio) {
  case .authorized:
    return true
  case .notDetermined:
    return await AVCaptureDevice.requestAccess(for: .audio)
  default:
    return false
  }
}

func currentSetupPermissions() -> SetupPermissions {
  SetupPermissions(
    microphone: microphoneAuthorization(), accessibilityTrusted: AXIsProcessTrusted(),
    postEventAccess: CGPreflightPostEventAccess(), listenEventAccess: CGPreflightListenEventAccess())
}

/// ログイン項目からの起動は Apple Event で区別する（操作ウィンドウを出さない）。
func launchedAsLoginItem() -> Bool {
  guard let event = NSAppleEventManager.shared().currentAppleEvent,
    event.eventID == AEEventID(kAEOpenApplication)
  else { return false }
  return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
    == OSType(keyAELaunchedAsLogInItem)
}
