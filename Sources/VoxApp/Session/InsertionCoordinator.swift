import AppKit
import Foundation
import VoxCore

@MainActor
final class InsertionCoordinator {
  private let hud: HudPanel
  private let lane: SpeechLane
  private let injector: Injector
  private let metrics: MetricsWriter
  private let history: HistoryWriter

  init(hud: HudPanel, lane: SpeechLane, metrics: MetricsWriter, history: HistoryWriter, injector: Injector = Injector()) {
    self.injector = injector
    self.hud = hud
    self.lane = lane
    self.metrics = metrics
    self.history = history
  }

  func copyToClipboard(text: String) {
    injector.copyToClipboard(text: text)
  }

  func insertReplay(
    _ text: String, target: NSRunningApplication?, captured: CapturedInjectionTarget?, keepTextOnClipboard: Bool
  ) async {
    guard !Task.isCancelled else { return }
    guard let target, let captured, !target.isTerminated,
      await activateTargetIfNeeded(target).error == nil else {
      if !Task.isCancelled { copyToClipboard(text: text) }
      return
    }
    guard !Task.isCancelled else { return }
    let outcome = await injector.insert(
      text: text, target: captured, autoEnterEnabled: false, keepTextOnClipboard: keepTextOnClipboard)
    if !outcome.pastePosted && !outcome.clipboardContainsText && !Task.isCancelled {
      copyToClipboard(text: text)
    }
  }

  @discardableResult
  func insertFinalized(_ recording: RecordingSession, rawText: String) async -> String? {
    // HUD は key window なので、まず key を返してから挿入経路に入る（R14 → R16）。
    await closeInputForInsertion()
    recording.metrics?.typedCharacters = hud.model.typedCharacters

    // 挿入するのは HUD に見えているもの。フィラー除去も編集も反映済み（WYSIWYG）。
    // T21。並びは head + tentative + tail（打った分は淡色の後ろ）。
    let text = hud.model.transcript.text
    recording.metrics?.finalTextLength = text.count
    if hud.model.logFinalText && !recording.resumedFromDiscard {
      voxLog("final_text \(text.replacingOccurrences(of: "\n", with: "\\n"))")
    }

    guard !text.isEmpty else {
      voxLog("final_text empty")
      recordFailure(recording, rawText: rawText, error: "empty_text")
      return nil
    }

    await insertFinalText(text, recording: recording, rawText: rawText)
    return text
  }

  func recoverAfterFinalizeFailure(_ recording: RecordingSession) async -> FinalizeFallback {
    recording.metrics?.error = "finalize_failed"
    let raw = recording.rawCommitted + recording.rawTentative
    // ADR-017。何を貼るか決める前に key を返して画像の書き込みを待つ（本文にパスが入り切る）。
    await closeInputForInsertion()
    // 締めに失敗しても見えている本文は消さない。finalized_ms だけが取れない（nil のまま）。
    let fallback = FinalizeFallback.decide(
      head: hud.model.head, tentative: hud.model.tentative, tail: hud.model.tail)
    switch fallback {
    case .insert(let text):
      await insertVisibleTranscript(recording, text: text, rawText: raw)
    case .giveUp:
      recordFailure(recording, rawText: raw, error: "finalize_failed")
    }
    return fallback
  }

  /// 貼り付ける本文を読む前に HUD の key を返し、走っている画像の書き込みを待つ。
  /// **順序が逆だと待っている間に新しいペーストが始まる**（key を返した後は HUD に ⌘V が届かない）。
  private func closeInputForInsertion() async {
    hud.resignKeyForInsertion()
    await hud.model.awaitPendingAttachments()
  }

  /// 締めを通さずに、表示中の本文を挿入経路へ渡す。締めの失敗と入力デバイスの変化で共用。
  func insertVisibleTranscript(
    _ recording: RecordingSession, text: String, rawText: String
  ) async {
    await closeInputForInsertion()
    recording.metrics?.typedCharacters = hud.model.typedCharacters
    recording.metrics?.finalTextLength = text.count
    await insertFinalText(text, recording: recording, rawText: rawText)
  }

  private func insertFinalText(
    _ text: String, recording: RecordingSession, rawText: String
  ) async {
    // R16: 挿入先が前面でなければ戻す。戻せなければ挿入しない。
    let activation = await activateTargetIfNeeded(recording.target)
    recording.metrics?.targetActivateMilliseconds = activation.milliseconds
    if let activationError = activation.error {
      injector.copyToClipboard(text: text)
      recordFailure(recording, rawText: rawText, error: activationError)
      return
    }

    guard let injectionTarget = recording.injectionTarget else {
      recordFailure(recording, rawText: rawText, error: "input_target_unknown")
      return
    }
    let outcome = await injector.insert(text: text, target: injectionTarget,
      autoEnterEnabled: recording.settings.autoEnterEnabled, autoEnterUnverified: recording.settings.autoEnterUnverified,
      keepTextOnClipboard: recording.settings.keepTextOnClipboard,
      cancelAutoEnter: { recording.autoEnterCancelled || Task.isCancelled })
    recording.metrics?.pastePostedMilliseconds = outcome.pastePostedMilliseconds
    recording.metrics?.pasteReceivedMilliseconds = outcome.pasteReceivedMilliseconds
    recording.metrics?.modifierWaitMilliseconds = outcome.modifierWaitMilliseconds
    // T19。置いた文字数と、受領証の直後に自分で読み返した文字数。
    // readback が全長なら「消費者が読んだ時点の pasteboard には全量が載っていた」と言える。
    recording.metrics?.pastedCharacters = outcome.pastedCharacters
    recording.metrics?.readbackCharacters = outcome.readbackCharacters
    // 締めに失敗して退避してきた回は、挿入が成功しても finalize_failed を計測に残す。
    // `a?.b = x ?? a?.b` は変更中の metrics を右辺で読み、排他アクセス違反で落ちる。
    if let error = outcome.error { recording.metrics?.error = error }
    // クリップボードに載せて Cmd+V まで送った回は inserted_text を残す。
    // 受領証が来なくてもテキストはクリップボードにあり、行方不明にはしない（R17）。
    recordCompletion(
      recording,
      rawText: rawText, insertedText: text,
      inserted: outcome.pasteVerified, error: outcome.error)
  }

  /// R16。前面が `targetApp` でなければ activate し、実際に前面になるまで最大 500ms 待つ。
  /// 前面が変わっていない通常経路では activate を呼ばない（軸 A に上乗せしない）。
  private func activateTargetIfNeeded(
    _ target: NSRunningApplication?
  ) async -> (milliseconds: Double?, error: String?) {
    let workspace = NSWorkspace.shared
    guard let target,
      ActivationPolicy.needsActivation(
        frontmostProcessID: workspace.frontmostApplication?.processIdentifier,
        targetProcessID: target.processIdentifier)
    else { return (nil, nil) }

    let start = voxNowMilliseconds()
    target.activate()
    let deadline = start + ActivationPolicy.timeoutMilliseconds
    var becameFrontmost = false
    while voxNowMilliseconds() < deadline {
      try? await Task.sleep(
        for: .milliseconds(Int(ActivationPolicy.pollIntervalMilliseconds)))
      if workspace.frontmostApplication?.processIdentifier == target.processIdentifier {
        becameFrontmost = true
        break
      }
    }
    let outcome = ActivationPolicy.outcome(
      becameFrontmost: becameFrontmost, elapsedMilliseconds: voxNowMilliseconds() - start)
    voxLog("target_activate ms=\(outcome.milliseconds ?? 0) error=\(outcome.error ?? "-")")
    return outcome
  }

  func recordFailure(_ recording: RecordingSession, rawText: String, error: String) {
    recording.metrics?.error = error
    recordCompletion(recording, rawText: rawText, insertedText: nil, inserted: false, error: error)
  }

  @discardableResult
  func flushMetrics(_ recording: RecordingSession) -> MetricsRecord? {
    guard var metricsSession = recording.metrics else { return nil }
    metricsSession.pauseCommitCount += lane.automaticPauseCommitCount
    metricsSession.speechOnsetMilliseconds = lane.levels.onsetMilliseconds
    let record = metricsSession.record
    metrics.append(record)
    recording.metrics = nil
    return record
  }

  /// R17。`finish` の全経路で 1 行書く。挿入の成否は行の中身で表す。
  private func recordCompletion(
    _ recording: RecordingSession,
    rawText: String, insertedText: String?, inserted: Bool, error: String?
  ) {
    let metrics = flushMetrics(recording)
    let record = HistoryRecord(
      at: HistoryStore.timestamp(Date()),
      rawText: rawText,
      cleanedText: hud.model.cleanedText,
      insertedText: insertedText,
      targetApp: recording.target?.bundleIdentifier,
      inserted: inserted,
      error: error,
      edited: hud.model.edited)
    history.append(record)
    // ADR-026。履歴を書く回だけ録音を残す。計測の行は直前の flushMetrics で決まっている。
    let captureStart = lane.levels.firstBufferMilliseconds
    let segments = lane.finalTimings
    recording.recordingWriter?.finish { [speechModel = recording.settings.speechEngine.modelIdentifier] audio in
      RecordingSidecar(
        audio: audio, captureStartMilliseconds: captureStart, segments: segments, history: record,
        metrics: metrics, speechModel: speechModel)
    }
  }
}
