// メインメニューの構成。⌘W が届くのは Window メニューに Close があるときだけ。

import AppKit
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Test("メインメニューは Window の Close に ⌘W を持つ")
func mainMenuChecks() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(
    "vox-menu-checks-\(UUID().uuidString)")
  defer { try? FileManager.default.removeItem(at: root) }
  let store = SettingsStore(url: root.appendingPathComponent("settings.json"))
  try store.save(AppSettings())
  let settings = SettingsController(
    store: store, defaults: .standard, configuration: .standard)
  let coordinator = ResidentCoordinator(
    options: VoxOptions(metricsPath: root.appendingPathComponent("metrics.jsonl").path,
      historyPath: root.appendingPathComponent("history.jsonl").path),
    settings: settings, isBundled: false, log: nil, logError: nil)

  let menu = makeMainMenu(target: coordinator)
  let window = try #require(
    menu.items.first { $0.submenu?.title == "Window" }?.submenu,
    "the main menu has no Window menu")
  let close = try #require(
    window.items.first { $0.keyEquivalent == "w" }, "the Window menu has no ⌘W item")
  #expect(
    close.keyEquivalentModifierMask == NSEvent.ModifierFlags.command,
    "the Close item is not plain ⌘W")
  #expect(
    close.action == #selector(NSWindow.performClose(_:)),
    "the Close item does not close the key window")
}

@MainActor
@Test("退避本文があるときだけ復旧操作を表示し、再開は権限確認中以外の待機時に限る")
func discardedTextMenuItems() throws {
  NSApplication.shared.setActivationPolicy(.prohibited)
  let menu = NSMenu()
  let status = StatusItemController(menu: menu, statusItem: nil)
  let copy = try #require(menu.item(withTitle: "直前に破棄した本文をコピー"))
  let resume = try #require(menu.item(withTitle: "直前に破棄した本文から録音を再開"))
  #expect(copy.isHidden && resume.isHidden)

  status.hasDiscardedText = { true }
  status.menuWillOpen(menu)
  #expect(!copy.isHidden && !resume.isHidden)
  var copies = 0
  var actions: [RecordingMenuAction] = []
  status.onCopyDiscardedText = { copies += 1 }
  status.onRecordingAction = { actions.append($0) }
  menu.performActionForItem(at: menu.index(of: copy))
  menu.performActionForItem(at: menu.index(of: resume))
  #expect(copies == 1 && actions == [.resumeDiscarded])

  for phase in [ResidentPhase.idle, .starting, .recording, .finishing, .permissionRequired, .error] {
    status.update(phase: phase)
    for inFlight in [true, false] {
      status.setPermissionRequestInFlight(inFlight)
      #expect(!copy.isHidden && copy.isEnabled)
      #expect(!resume.isHidden && resume.isEnabled == (phase == .idle && !inFlight))
    }
  }
}

@MainActor
@Test("再開は表示していた本文を確定済みの末尾から編集でき、通常の開始は空になる")
func discardedTextRecordingStart() throws {
  var discarded = DiscardedTranscript()
  let target = NSRunningApplication.current
  let resume = RecordingMenuAction.resumeDiscarded
  #expect(resume.startParameters(target: target, discarded: discarded) == nil)
  let hud = HudPanel()
  hud.model.acceptEdit(TranscriptBuffer(head: "甲", tentative: "🟢", tail: "乙\n", caret: 0))
  let editor = TranscriptEditor.Coordinator(model: hud.model)
  let scroll = TranscriptEditor.makeScrollView(coordinator: editor)
  let textView = try #require(scroll.documentView as? NSTextView)
  discarded.remember(hud.model.transcript.text)
  #expect(resume.startParameters(target: nil, discarded: discarded) == nil)
  let start = try #require(resume.startParameters(target: target, discarded: discarded))
  #expect(start.target === target)
  hud.prepareForRecording(initialText: start.initialText)
  editor.sync(textView)
  #expect(hud.model.transcript == TranscriptBuffer(head: "甲🟢乙\n"))
  #expect(textView.string == start.initialText)
  #expect(textView.selectedRange() == NSRange(location: start.initialText.utf16.count, length: 0))
  #expect(hud.model.typedCharacters == 0)
  hud.model.commitFinal("続")
  #expect(hud.model.transcript.text == "甲🟢乙\n続")
  #expect(hud.model.cleanedText == nil && !hud.model.edited)
  let fresh = try #require(RecordingMenuAction.primary.startParameters(target: target, discarded: discarded))
  hud.prepareForRecording(initialText: fresh.initialText)
  #expect(hud.model.transcript == TranscriptBuffer())
  #expect(hud.model.cleanedText == "" && !hud.model.edited)
  #expect(discarded.text == start.initialText)
  #expect(!hud.isVisible)
}

@MainActor
@Test("確定本文と音声の有無で再利用項目を表示し、権限確認中と処理中は無効にする")
func replayMenuItems() throws {
  NSApplication.shared.setActivationPolicy(.prohibited)
  let menu = NSMenu()
  let status = StatusItemController(menu: menu, statusItem: nil)
  let paste = try #require(menu.item(withTitle: "直前の本文を貼り付け"))
  let replay = try #require(menu.item(withTitle: "直前の録音を別モデルで再認識"))
  #expect(paste.isHidden && replay.isHidden)
  status.replayEngines = { [] }
  status.menuWillOpen(menu)
  #expect(!paste.isHidden && replay.isHidden)
  status.replayEngines = { [.cohere2b, .cohereNano, .apple] }
  status.menuWillOpen(menu)
  let submenu = try #require(replay.submenu)
  #expect(submenu.items.map(\.title) == ["Cohere Transcribe 2.0（2B）", "Cohere Transcribe 2.0 Nano（450M）", "Apple"])
  var actions: [ReplayAction] = []
  status.onReplay = { actions.append($0) }
  menu.performActionForItem(at: menu.index(of: paste))
  submenu.performActionForItem(at: 1)
  #expect(actions == [.paste, .recognize(.cohereNano)])
  for phase in [ResidentPhase.idle, .starting, .recording, .finishing, .permissionRequired, .error] {
    status.update(phase: phase)
    for inFlight in [true, false] {
      status.setPermissionRequestInFlight(inFlight)
      let allowed = phase == .idle && !inFlight
      #expect(!paste.isHidden && paste.isEnabled == allowed)
      #expect(!replay.isHidden && replay.isEnabled == allowed)
      #expect(replay.submenu?.items.allSatisfy { $0.isEnabled == allowed } == true)
    }
  }
}
