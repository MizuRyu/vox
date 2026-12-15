// 常駐本体。トグルキーで HUD + 速報レーンを開閉し、確定時に挿入して計測と履歴を 1 行ずつ書く。
//
// M2 で足したもの:
//   R16 挿入先はトグル ON 時の前面アプリに固定し、確定時に activate を確認してから Cmd+V
//   R17 確定テキストは挿入の成否に関わらず履歴に残す
//   R18 final を committed に追記する前にフィラーを除去する（HUD 表示と挿入テキストが一致する）
//   R14 テキスト入力の割り込み。HUD 表示中は HUD が key window で、打った文字が caret 位置に入る

import AppKit
import Foundation
import VoxCore

@MainActor
final class VoxController {
  private let hud: HudPanel
  private let lane: SpeechLane
  private let insertion: InsertionCoordinator
  private let hotkeys = HotkeyMonitor()
  private let settings: SettingsCoordinator
  private let dictionary: DictionaryStore

  var onResidentPhaseChange: ((ResidentPhase, String?) -> Void)?
  var verifyHotkeysReenable: (() async -> Bool)?
  var performHotkeysTapEnable: ((() -> Void) -> Bool) = { action in action(); return true }
  var onHotkeysReenableBlocked: (() -> Void)?

  private var state = SessionPhase.idle {
    didSet {
      settings.transition(to: state)
      onResidentPhaseChange?(residentPhase, nil)
    }
  }
  /// 進行中の 1 録音分。@testable な検査が close 後の後始末を見る。
  private(set) var recording: RecordingSession?
  private var levelTask: Task<Void, Never>?
  private var isShuttingDown = false
  private var discardedTranscript = DiscardedTranscript()
  var hasDiscardedText: Bool { discardedTranscript.text != nil }
  var lastRecording: LastRecording?
  private var replayTask: Task<Void, Never>?

  init(
    metrics: MetricsWriter, history: HistoryWriter, settings: SettingsController, options: VoxOptions = VoxOptions(),
    lane: SpeechLane = SpeechLane(), dictionary: DictionaryStore = .standard, injector: Injector = Injector()
  ) {
    self.lane = lane
    self.dictionary = dictionary
    hud = HudPanel(textEntryEnabled: options.textEntryEnabled, logFinalText: options.logFinalText)
    insertion = InsertionCoordinator(hud: hud, lane: lane, metrics: metrics, history: history, injector: injector)
    self.settings = SettingsCoordinator(
      controller: settings, hud: hud, hotkeys: hotkeys)
  }

  func start(enableHotkeys: Bool = true) throws {
    settings.connect()

    lane.onTextUpdate = { [weak self] committed, tentative, completesSentence in
      self?.acceptText(committed: committed, tentative: tentative, completesSentence: completesSentence)
    }
    lane.onFirstResult = { [weak self] at in
      guard let self else { return }
      recording?.metrics?.firstResultMilliseconds = at
      hud.model.status = "録音中"
    }
    lane.onPreparation = { [weak self] stage in self?.hud.model.preparation = stage }
    lane.onCaptureInterrupted = { [weak self] transport in self?.captureInterrupted(transport: transport) }
    // T15。IME の変換中の esc は変換のキャンセル。tap で飲まない。
    hotkeys.wantsEscape = { [weak self] in
      guard let self, !hud.model.isComposing else { return false }
      return state == .starting || state == .recording
        || (state == .finishing && recording?.settings.autoEnterEnabled == true)
    }
    hotkeys.wantsHold = { [weak self] in self?.state == .idle }
    hotkeys.holdOwnsRecording = { [weak self] in self?.recording?.finishesOnRelease == true }
    hotkeys.onEvent = { [weak self] event in self?.handle(event) }
    hotkeys.verifyTapReenable = { [weak self] in
      guard let self else { return false }
      return await self.verifyHotkeysReenable?() ?? true
    }
    hotkeys.performTapEnable = { [weak self] action in self?.performHotkeysTapEnable(action) ?? false }
    hotkeys.onTapReenableBlocked = { [weak self] in self?.onHotkeysReenableBlocked?() }
    if enableHotkeys { try self.enableHotkeys() }
    settings.listen()
  }

  var audioDiagnosticsEnabled: Bool {
    get { lane.audioDiagnosticsEnabled }
    set { lane.audioDiagnosticsEnabled = newValue }
  }

  var isHotkeysRunning: Bool { hotkeys.isRunning }

  func enableHotkeys() throws {
    guard !isShuttingDown else { return }
    try hotkeys.start()
    settings.enableStandby(using: lane)
  }

  func disableHotkeysWhenIdle() {
    guard state == .idle else { return }
    hotkeys.stop()
  }

  /// 実行ファイル差し替えなど、イベントタップ維持自体が OS 入力を止めうる異常時に録音状態へ関わらず即座に外す。
  func disableHotkeysImmediately() { hotkeys.stop() }
  /// tap 再有効化が拒否されたとき、キー解放が届かなくなる長押し録音をその場で終える。
  func finishActiveHoldOnHotkeyLoss() { releaseHold(at: voxNowMilliseconds()) }

  var residentPhase: ResidentPhase {
    switch state {
    case .idle: .idle
    case .starting: .starting
    case .recording: .recording
    case .finishing: .finishing
    }
  }

  @discardableResult
  func performMenuAction(_ action: RecordingMenuAction, target: NSRunningApplication?) -> Bool {
    switch state {
    case .idle:
      guard let start = action.startParameters(target: target, discarded: discardedTranscript) else { return false }
      begin(toggleOnMilliseconds: voxNowMilliseconds(), targetOverride: start.target, initialText: start.initialText)
      return true
    case .recording:
      guard action == .primary else { return false }
      finish(toggleOffMilliseconds: voxNowMilliseconds())
      return true
    case .starting, .finishing: return false
    }
  }

  func copyDiscardedText() {
    guard let text = discardedTranscript.text else { return }
    insertion.copyToClipboard(text: text)
  }

  @discardableResult
  func performReplay(_ action: ReplayAction, target: NSRunningApplication?) -> Task<Void, Never>? {
    guard !isShuttingDown, state == .idle, let previous = lastRecording else { return nil }
    if case .recognize(let engine) = action, !previous.alternatives.contains(engine) { return nil }
    state = .finishing
    let captured = target.map { Injector.captureTarget(processID: $0.processIdentifier) }
    settings.reload()
    let snapshot = settings.snapshot
    replayTask = Task { @MainActor in
      defer {
        replayTask = nil
        if !isShuttingDown { state = .idle }
      }
      var result = previous
      if case .recognize(let engine) = action, let pcm = previous.pcm {
        do {
          let text = try await lane.retranscribe(
            pcm, engine: engine, dictionary: dictionary.load(), fillerRemovalEnabled: snapshot.fillerRemovalEnabled)
          guard !Task.isCancelled, let updated = previous.replacing(text: text, engine: engine) else { return }
          lastRecording = updated
          result = updated
        } catch {
          voxLog("replay_failed engine=\(engine.rawValue)")
          return
        }
      }
      await insertion.insertReplay(
        result.text, target: target, captured: captured, keepTextOnClipboard: snapshot.keepTextOnClipboard)
    }
    return replayTask
  }

  /// ADR-022。ほかのアプリからの録音操作。受け付けなかった理由を返す（nil は受け付けた）。
  func performExternal(_ command: ExternalCommand) -> String? {
    // 画面の外で設定ファイルがオフにされた直後でも通さないよう、判定の前に読み直す。
    settings.reload()
    switch command.decision(phase: residentPhase, enabled: settings.snapshot.externalControlEnabled) {
    case .begin(let options): return beginExternally(options)
    case .finish:
      handle(.toggle(atMilliseconds: voxNowMilliseconds()))
      return nil
    case .reject(let reason): return reason
    }
  }

  /// 貼り先の指定があれば、起動していて貼り先にできるアプリの時だけ始める（別のアプリに貼らない）。
  private func beginExternally(_ options: ExternalCommand.StartOptions) -> String? {
    var target: NSRunningApplication?
    if let identifier = options.targetBundleIdentifier {
      guard ResidentTargetPolicy.isEligible(bundleIdentifier: identifier),
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first
      else { return "target_not_running" }
      target = running
    }
    begin(
      toggleOnMilliseconds: voxNowMilliseconds(), targetOverride: target,
      handsFree: options.handsFree, reloadSettings: false)
    return nil
  }

  func shutdown() async {
    guard !isShuttingDown else { return }
    isShuttingDown = true
    replayTask?.cancel()
    lastRecording = nil
    recording?.task?.cancel()
    hotkeys.stop()
    await lane.shutdown()
    await replayTask?.value
    close()
    // ADR-026。確定直後の JSON と、破棄した回の削除を書き終えてから終了を許す。
    await RecordingWriter.drain()
  }

  // MARK: キー

  private func handle(_ event: HotkeyEvent) {
    switch event {
    case .toggle(let at):
      toggle(at: at)
    case .holdBegan(let at):
      // トグルで始めた録音の途中で押しても、その録音の終わり方は変えない。
      guard state == .idle else { return }
      begin(toggleOnMilliseconds: at, targetOverride: nil)
      recording?.finishesOnRelease = true
    case .holdEnded(let at):
      releaseHold(at: at)
    case .escape:
      switch state {
      case .starting:
        discardedTranscript.remember(hud.model.transcript.text)
        recording?.cancelRequested = true
        recording?.task?.cancel()
        voxLog("escape queued state=starting")
      case .recording:
        // esc は破棄 1 回のみ（R14 改訂で「編集モードを抜ける」は廃止）。
        discard()
      case .finishing:
        recording?.autoEnterCancelled = true
      case .idle:
        break
      }
    }
  }

  private func toggle(at: Double) {
    switch state {
    case .idle:
      begin(toggleOnMilliseconds: at, targetOverride: nil)
    case .recording:
      finish(toggleOffMilliseconds: at)
    case .starting:
      voxLog("toggle ignored state=starting")
    case .finishing:
      voxLog("toggle ignored state=finishing")
    }
  }

  private func releaseHold(at: Double) {
    guard let recording, recording.finishesOnRelease, state == .starting || state == .recording
    else { return }
    // マイクが聞き始める前に離した回は、確定しても本文が空なので取り消す。処理の順ではなく時刻で決める。
    if let since = recording.listeningSince, at >= since {
      toggle(at: at)
    } else {
      handle(.escape(atMilliseconds: at))
    }
  }

  // MARK: R18 テキストの受け取り

  /// 速報レーンは raw な committed / tentative を全文で返す。committed は追記専用なので差分だけ取り、
  /// **committed に足す前に**辞書を当ててフィラーを除去する（ADR-019 / ADR-012。tentative には掛けない）。
  /// 編集モード中でもここは追記なので、ユーザーが打った内容を壊さない。
  private func acceptText(committed: String, tentative: String, completesSentence: Bool) {
    guard let recording else { return }
    if let delta = TranscriptDelta.appended(
      previous: recording.rawCommitted, current: committed) {
      if !delta.isEmpty {
        // T21。`head` の末尾に足すだけ。打った文字（tail）は動かさない。
        hud.model.commitFinal(clean(delta, into: recording, completesSentence: completesSentence))
      }
    } else {
      // この録音の認識結果から、復元・編集された本文は再構築できない。
      voxLog(
        "committed_not_append_only length=\(committed.count) "
          + "previous=\(recording.rawCommitted.count)")
      hud.model.cleanedCommitted = nil
      // 作り直した回は除去数も数え直す（差分ぶんを足したままにしない）。
      if !recording.resumedFromDiscard {
        recording.metrics?.fillerRemovedCount = 0
        hud.model.head = clean(committed, into: recording)
      }
    }
    recording.rawCommitted = committed
    recording.rawTentative = tentative
    // T21。淡色が空 → 非空になる回にここで `tail` が `head` に合流する（時間順）。
    hud.model.applyTentative(tentative)
    // T18。展開中は伸びた本文に高さを合わせる。
    hud.refreshExpandedHeight()
    if ProcessInfo.processInfo.environment["VOX_HUD_DEBUG"] == "1" {
      voxLog(
        "hud_model head=\(hud.model.head.count) tentative=\(hud.model.tentative.count) tail=\(hud.model.tail.count) "
          + "visible=\(hud.isVisible)")
    }
  }

  private func clean(_ text: String, into recording: RecordingSession, completesSentence: Bool = false) -> String {
    let removal = CommittedText.clean(
      text, dictionary: recording.dictionary,
      fillerRemovalEnabled: recording.settings.fillerRemovalEnabled, completingSentence: completesSentence)
    recording.metrics?.fillerRemovedCount += removal.removedCount
    return removal.text
  }

  // MARK: トグル ON

  /// `reloadSettings` は、呼び出し側が直前に読んだ設定で判定した時だけ false（同じ読み込みで始める）。
  private func begin(
    toggleOnMilliseconds: Double, targetOverride: NSRunningApplication?,
    handsFree: HandsFreePolicy? = nil, reloadSettings: Bool = true, initialText: String = ""
  ) {
    guard !isShuttingDown else { return }
    if reloadSettings { settings.reload() }
    settings.beginSession()
    settings.hide()
    state = .starting
    // R16: 挿入先はここで固定する。編集モードで HUD が key になっても動かさない。
    let frontmost = NSWorkspace.shared.frontmostApplication
    let target = targetOverride ?? (ResidentTargetPolicy.isEligible(
      bundleIdentifier: frontmost?.bundleIdentifier) ? frontmost : nil)
    let recording = RecordingSession(
      toggleOnMilliseconds: toggleOnMilliseconds, settings: settings.snapshot,
      dictionary: dictionary.load(), target: target, handsFree: handsFree, resumedFromDiscard: !initialText.isEmpty)
    self.recording = recording
    hud.prepareForRecording(initialText: initialText)
    hud.show(rememberPosition: recording.settings.rememberHudPosition)
    voxLog("target_app fixed=\(target?.bundleIdentifier ?? "-")")
    recording.task = Task { @MainActor in
      do {
        guard await ensureMicrophoneAccess() else {
          guard proceed(recording) else { close(); return }
          recording.metrics = nil
          hud.model.notice = "マイクの権限が必要です。システム設定でVoxを許可してください"
          closeAfter(milliseconds: 2500, residentPhaseAfterClose: .permissionRequired)
          return
        }
        guard proceed(recording) else { close(); return }
        let analyzerStart = try await lane.start(
          speechEngine: recording.settings.speechEngine, voiceProcessingEnabled: recording.settings.voiceProcessingEnabled,
          microphoneInput: recording.settings.microphoneInput, recordingWriter: recording.recordingWriter)
        recording.metrics?.analyzerStartMilliseconds = analyzerStart
        if recording.captureInterrupted {
          await lane.abort()
          guard proceed(recording) else { close(); return }
          recording.metrics = nil
          hud.model.notice = "入力デバイスが変わったため、録音を開始できませんでした"
          closeAfter(milliseconds: 2500)
          return
        }
        if recording.cancelRequested || !proceed(recording) {
          await lane.abort(keepHaasPrepared: recording.cancelRequested)
          close()
          return
        }
        state = .recording
        recording.listeningSince = voxNowMilliseconds()
        hud.model.status = "録音中"
        hud.model.isRecording = true
        startLevelUpdates()
      } catch {
        await lane.abort(keepHaasPrepared: recording.cancelRequested)
        guard proceed(recording) else { close(); return }
        if recording.cancelRequested || error is CancellationError { close(); return }
        let message = String(describing: error)
        voxLog("start_error \(message)")
        onResidentPhaseChange?(.error, "録音を開始できませんでした")
        recording.metrics?.error = "start_failed"
        insertion.flushMetrics(recording)
        // 起動に失敗した回は「1 確定」ではないので履歴には書かない。
        hud.model.notice = "録音を開始できませんでした: \(message)"
        closeAfter(milliseconds: 2500, residentPhaseAfterClose: .error)
      }
    }
  }

  // MARK: esc（破棄）

  private func discard() {
    guard let recording else { return }
    discardedTranscript.remember(hud.model.transcript.text)
    state = .finishing
    hud.model.isRecording = false
    stopLevelUpdates()
    voxLog("discarded")
    recording.task = Task { @MainActor in
      await lane.abort(keepHaasPrepared: true)
      // 破棄は「1 回の入力」ではないので JSONL にも履歴にも書かない（軸 A の母数を汚さない）。
      recording.metrics = nil
      close()
    }
  }

  // MARK: 後片付け

  /// 中断されていれば false。この回の非同期処理は、ここが false を返したら何もせずに畳む。
  private func proceed(_ session: RecordingSession) -> Bool {
    !Task.isCancelled && !isShuttingDown && recording === session
  }

  private func close() {
    // ADR-026。履歴を書かずに閉じた回（破棄・開始の失敗・終了）の録音は残さない。確定済みなら何もしない。
    recording?.recordingWriter?.discard()
    settings.hide()
    settings.endSession()
    stopLevelUpdates()
    hud.model.isRecording = false
    hud.hide()
    recording = nil
    state = .idle
  }

  private func closeAfter(
    milliseconds: Int, residentPhaseAfterClose: ResidentPhase? = nil
  ) {
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(milliseconds))
      close()
      if let residentPhaseAfterClose {
        onResidentPhaseChange?(residentPhaseAfterClose, nil)
      }
    }
  }

  private func startLevelUpdates() {
    stopLevelUpdates()
    levelTask = Task { @MainActor in
      while !Task.isCancelled {
        hud.model.level = lane.levels.level
        updateInputSignalNotice()
        if applyHandsFreeIfNeeded() { break }
        commitAfterPauseIfNeeded()
        try? await Task.sleep(for: .milliseconds(66))
      }
    }
  }

  /// 受信機の接続が残ったまま音が届かないときは HUD で知らせる。
  /// マイクは切り替えない（利用者が選んでいない機器で録音を始めてしまう）。
  private func updateInputSignalNotice() {
    guard state == .recording, let recording, let since = recording.listeningSince else { return }
    let signal = lane.levels.inputSignal(atMilliseconds: voxNowMilliseconds(), since: since)
    guard signal != recording.inputSignal else { return }
    recording.inputSignal = signal
    voxLog("input_signal state=\(signal.logLabel)")
    hud.model.inputNotice = signal == .flowing ? nil : "マイクから音が届いていません。受信機と送信機の電源を確認してください"
  }

  /// ADR-020。発話の後に黙ったら、そこまでを確定する。締めが走っている間は判定しない。
  private func commitAfterPauseIfNeeded() {
    guard let recording, recording.settings.speechEngine == .apple, !lane.isSegmentFinalizePending,
      recording.pauseCommit.shouldCommit(
        lastSpeechMilliseconds: lane.levels.lastSpeechMilliseconds, now: voxNowMilliseconds(),
        hasTentativeText: lane.hasTentativeText)
    else { return }
    recording.metrics?.pauseCommitCount += 1
    // 締めは待たない（待つとこのループが止まり、HUD の波形も止まる）。
    Task { @MainActor in await lane.finalizeSegment() }
  }

  /// ADR-022 / ADR-023。声だけで使う指定の回だけ、黙ったら確定し、話さなければ音を鳴らしてやめる。
  private func applyHandsFreeIfNeeded() -> Bool {
    guard state == .recording, let recording, let policy = recording.handsFree else { return false }
    let now = voxNowMilliseconds()
    recording.finalizePendingSince =
      lane.isSegmentFinalizePending ? (recording.finalizePendingSince ?? now) : nil
    let hasText = !(hud.model.head + hud.model.tentative + hud.model.tail)
      .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    switch policy.action(
      lastSpeechMilliseconds: lane.levels.lastSpeechMilliseconds,
      listeningSince: recording.listeningSince ?? now, now: now, hasText: hasText,
      hadInput: hud.model.hadInput,
      finalizePendingSince: recording.finalizePendingSince) {
    case .keep: return false
    case .finish:
      voxLog("silence_finish")
      finish(toggleOffMilliseconds: now)
    case .cancel:
      // 画面を見ていない利用者にも、聞き取りが終わったことを音で知らせる。
      voxLog("no_speech_cancel")
      NSSound(named: "Bottle")?.play()
      discard()
    }
    return true
  }

  private func stopLevelUpdates() {
    levelTask?.cancel()
    levelTask = nil
    hud.model.level = 0
    hud.model.inputNotice = nil
  }
}

// MARK: トグル OFF（確定して挿入）

extension VoxController {

  private func finish(toggleOffMilliseconds: Double) {
    guard let recording, proceed(recording) else { return }
    state = .finishing
    hud.model.isRecording = false
    stopLevelUpdates()
    recording.metrics?.toggleOffMilliseconds = toggleOffMilliseconds
    hud.model.status = "確定中"

    recording.task = Task { @MainActor in
      do {
        let (finalizedMilliseconds, rawText, audio) = try await lane.finalizeText()
        guard proceed(recording) else { close(); return }
        recording.metrics?.finalizedMilliseconds = finalizedMilliseconds

        if let text = await insertion.insertFinalized(recording, rawText: rawText), proceed(recording) {
          lastRecording = LastRecording(text: text, engine: recording.settings.speechEngine, audio: audio)
        }
        // ADR-024。貼り付けや Enter が途中で止まっても HUD を残さない。本文は必要ならクリップボードに残っている。
        close()
      } catch {
        await lane.abort()
        guard proceed(recording) else { close(); return }
        let message = String(describing: error)
        voxLog("finalize_error \(message)")
        onResidentPhaseChange?(.error, "確定できませんでした")
        let fallback = await insertion.recoverAfterFinalizeFailure(recording)
        // ADR-024。確定の段階では文言を出さずに閉じる。理由は診断ログと履歴にある。
        close()
        if fallback == .giveUp { onResidentPhaseChange?(.error, nil) }
      }
    }
  }
}

// MARK: 入力デバイスの変化（録音の中断）

extension VoxController {
  private func captureInterrupted(transport: AudioTransport) {
    guard let recording, proceed(recording) else { return }
    let outcome = CaptureInterruptionOutcome.decide(
      phase: state, head: hud.model.head, tentative: hud.model.tentative, tail: hud.model.tail)
    switch outcome {
    case .insert, .giveUp:
      voxLog("audio_configuration_changed transport=\(transport.logLabel) phase=recording")
      endAfterCaptureInterruption(recording, outcome: outcome)
    case .abortStart:
      voxLog("audio_configuration_changed transport=\(transport.logLabel) phase=starting")
      recording.captureInterrupted = true
    case .ignore:
      break
    }
  }

  /// engine は既に止まっているので締めは通さず、見えている本文をそのまま貼り付けて終える。
  private func endAfterCaptureInterruption(
    _ recording: RecordingSession, outcome: CaptureInterruptionOutcome
  ) {
    state = .finishing
    hud.model.isRecording = false
    stopLevelUpdates()
    recording.metrics?.toggleOffMilliseconds = voxNowMilliseconds()

    recording.task = Task { @MainActor in
      await lane.abort()
      guard proceed(recording) else { close(); return }
      let raw = recording.rawCommitted + recording.rawTentative
      guard case .insert(let text) = outcome else {
        insertion.recordFailure(recording, rawText: raw, error: "empty_text")
        hud.model.notice = "入力デバイスが変わったため、録音を終了しました"
        closeAfter(milliseconds: 2500)
        return
      }
      await insertion.insertVisibleTranscript(recording, text: text, rawText: raw)
      close()
    }
  }
}
