import AppKit
import Foundation
import Testing
@testable import VoxApp
import VoxCore

@MainActor
@Suite("確定時の計測と履歴")
struct InsertionCoordinatorTests {
  @Test("再貼り付け用の本文には確定した編集と添付の完了を反映する")
  func replayUsesFinalizedText() async throws {
    let fixture = Fixture()
    defer { fixture.remove() }
    let model = fixture.hud.model
    model.head = "編集後"
    model.onFinishEditing = {
      model.onFinishEditing = nil
      model.trackAttachment { model.head += " 添付" }
    }
    let text = await fixture.insertion.insertFinalized(fixture.recording, rawText: "合成本文")
    #expect(text == "編集後 添付")
    try await fixture.checkRecords(error: "input_target_unknown")
  }

  @Test("空の確定と確定失敗を区別し、計測と履歴を1行ずつ残す", arguments: [false, true])
  func emptyTranscript(finalizeFailed: Bool) async throws {
    let fixture = Fixture()
    defer { fixture.remove() }
    let recording = fixture.recording
    if finalizeFailed {
      recording.rawCommitted = "合成"
      recording.rawTentative = "本文"
      let fallback = await fixture.insertion.recoverAfterFinalizeFailure(recording)
      #expect(fallback == .giveUp)
    } else {
      await fixture.insertion.insertFinalized(recording, rawText: "合成本文")
    }
    try await fixture.checkRecords(error: finalizeFailed ? "finalize_failed" : "empty_text")
  }

  @Test("確定失敗時も添付完了後の本文を使用し、貼り付け先がなければ未挿入として記録する")
  func fallbackWaitsForAttachments() async throws {
    let fixture = Fixture()
    defer { fixture.remove() }
    fixture.recording.rawCommitted = "合成本文"
    let model = fixture.hud.model
    model.onFinishEditing = {
      model.onFinishEditing = nil
      model.trackAttachment { model.head = "添付" }
    }
    let fallback = await fixture.insertion.recoverAfterFinalizeFailure(fixture.recording)
    #expect(fallback == .insert("添付"))
    try await fixture.checkRecords(error: "input_target_unknown")
  }

  @MainActor
  private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vox-insertion-\(UUID().uuidString)")
    let hud: HudPanel
    let recording: RecordingSession
    let insertion: InsertionCoordinator

    init() {
      NSApplication.shared.setActivationPolicy(.prohibited)
      hud = HudPanel()
      recording = RecordingSession(
        toggleOnMilliseconds: 100, settings: AppSettings(speechEngine: .apple, recordingSaveEnabled: true),
        dictionary: .empty, target: nil, recordingStore: RecordingStore(root: root))
      insertion = InsertionCoordinator(
        hud: hud, lane: SpeechLane(),
        metrics: MetricsWriter(path: root.appendingPathComponent("metrics.jsonl").path),
        history: HistoryWriter(path: root.appendingPathComponent("history.jsonl").path))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func checkRecords(error: String) async throws {
      #expect(recording.metrics == nil)
      let writer = try #require(recording.recordingWriter)
      writer.discard()
      await RecordingWriter.drain()
      let sidecar = try object(at: writer.json)
      let metrics = try object(at: root.appendingPathComponent("metrics.jsonl"))
      let history = try object(at: root.appendingPathComponent("history.jsonl"))
      #expect(metrics["error"] as? String == error)
      #expect(history["error"] as? String == error)
      #expect(history["raw_text"] as? String == "合成本文")
      #expect(history["inserted"] as? Bool == false)
      #expect(history["inserted_text"] is NSNull)
      #expect(sidecar["metrics"] as? NSDictionary == metrics)
      #expect(sidecar["history"] as? NSDictionary == history)
      #expect(sidecar["speech_model"] as? String == SpeechEngine.apple.modelIdentifier)
    }

    private func object(at url: URL) throws -> NSDictionary {
      try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
    }
  }
}
