// 常駐本体。トグルキーで HUD + 速報レーンを開閉し、確定時に挿入して計測と履歴を 1 行ずつ書く。
//
// M2 で足したもの:
//   R16 挿入先はトグル ON 時の前面アプリに固定し、確定時に activate を確認してから Cmd+V
//   R17 確定テキストは挿入の成否に関わらず履歴に残す
//   R18 final を committed に追記する前にフィラーを除去する（HUD 表示と挿入テキストが一致する）
//   R14 テキスト入力の割り込み。HUD 表示中は HUD が key window で、打った文字が caret 位置に入る
//
// M3 で足したもの:
//   R3/R4 コマンドパレット。⌃P でファイルを選び、Enter で committed にパスを差し込む
//   T13 HUD に打った `@` も同じ経路でパレットを開く。パスは `@` を打った caret 位置に入る
//   T22 パレット表示中も音声供給は止めない。開いた時点の淡色だけ締め、差し込みは閉じる時点の末尾

import AppKit
import Foundation
import VoxCore

@MainActor
final class VoxController {
  private typealias State = SettingsPresentationState.Phase

  private let hud = HudPanel()
  /// T38-b。登録フォルダの常駐索引。起動時に組み、パレットが開いたときに即座に出す。
  private let indexes = ResidentIndexStore()
  private let palette: PaletteCoordinator
  private let lane = SpeechLane()
  private let injector = Injector()
  private let hotkeys = HotkeyMonitor()
  private let metrics: MetricsWriter
  private let history: HistoryWriter
  private let settings: SettingsCoordinator
  private let dictionary = DictionaryStore.standard

  var onResidentPhaseChange: ((ResidentPhase, String?) -> Void)?
  var verifyHotkeysReenable: (() async -> Bool)?
  var performHotkeysTapEnable: ((() -> Void) -> Bool) = { action in action(); return true }
  var onHotkeysReenableBlocked: (() -> Void)?

  private var state = State.idle {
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

  /// 未実装 sigil の表示を戻すタスク。HUD の表示都合なので録音 1 回分には含めない。
  private var sigilNoticeTask: Task<Void, Never>?

  init(metrics: MetricsWriter, history: HistoryWriter, settings: SettingsController) {
    self.metrics = metrics
    self.history = history
    let palette = PaletteCoordinator(hud: hud, indexes: indexes)
    self.palette = palette
    self.settings = SettingsCoordinator(
      controller: settings, hud: hud, hotkeys: hotkeys, palette: palette)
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
    // T15。IME の変換中の esc は変換のキャンセル、⌃P は変換候補の操作。tap で飲まない。
    hotkeys.wantsEscape = { [weak self] in
      guard let self, !hud.model.isComposing else { return false }
      return state == .starting || state == .recording
        || (state == .finishing && recording?.autoEnterEnabled == true)
    }
    hotkeys.wantsPalette = { [weak self] in
      guard let self, !hud.model.isComposing else { return false }
      return state == .recording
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
    hotkeys.toggleChord = VoxConfig.toggleChord
    hotkeys.paletteChord = VoxConfig.paletteChord
    palette.finalizeSegment = { [weak self] in
      guard let self, let recording else { return }
      // why: 起点は頼んだ時刻。締めを待つ間に話した分は、次の無音で区切る対象に残す。
      let requestedAt = voxNowMilliseconds()
      await lane.finalizeSegment(reason: .palette)
      recording.pauseCommit.markCommitted(at: requestedAt)
    }
    palette.targetApplication = { [weak self] in self?.recording?.target }
    palette.onMetric = { [weak self] metric in self?.record(metric) }
    // T13。HUD のテキスト領域に打った sigil。shouldChangeTextIn からここに来る。
    // 開くのは 1 hop 遅らせる（テキストビューの変更処理の中でパネルを key にしない）。
    hud.model.sigilTriggerEnabled = VoxConfig.sigilTriggerEnabled
    hud.model.onSigil = { [weak self] sigil, range in
      Task { @MainActor in
        self?.openPalette(sigil: sigil, atMilliseconds: voxNowMilliseconds(), typedRange: range)
      }
    }
    if enableHotkeys { try self.enableHotkeys() }
    settings.listen()
    indexes.start()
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
    injector.copyToClipboard(text: text)
  }

  /// ADR-022。ほかのアプリからの録音操作。受け付けなかった理由を返す（nil は受け付けた）。
  func performExternal(_ command: ExternalCommand) -> String? {
    // 画面の外で設定ファイルがオフにされた直後でも通さないよう、判定の前に読み直す。
    settings.reload()
    switch command.decision(phase: residentPhase, enabled: settings.externalControlEnabled) {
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
    recording?.task?.cancel()
    palette.cancelPendingWork()
    indexes.stop()
    sigilNoticeTask?.cancel()
    hotkeys.stop()
    await lane.shutdown()
    close()
    // ADR-026。確定直後の JSON と、破棄した回の削除を書き終えてから終了を許す。
    await RecordingWriter.drain()
  }

  // MARK: キー

  private func handle(_ event: HotkeyEvent) {
    switch event {
    case .toggle(let at):
      toggle(at: at)
    case .palette(let at):
      openPalette(sigil: .file, atMilliseconds: at, typedRange: nil)
    case .holdBegan(let at):
      // トグルで始めた録音の途中で押しても、その録音の終わり方は変えない。
      guard state == .idle else { return }
      begin(toggleOnMilliseconds: at, targetOverride: nil)
      recording?.finishesOnRelease = true
    case .holdEnded(let at):
      releaseHold(at: at)
    case .escape:
      if palette.isOpen {
        // パレット表示中のEscはファイル検索を閉じる。録音は止めない。
        // T23。フォルダ選択モードのときだけモードを抜けるだけで済む。
        palette.escape()
        return
      }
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
    if palette.isOpen {
      // パレットを出したままトグルされたら、挿入せず閉じてから通常の確定に進む。
      palette.close(insert: nil, fileNameOnly: false)
    }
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

  // MARK: M3 コマンドパレット

  private func openPalette(sigil: PaletteSigil, atMilliseconds: Double, typedRange: NSRange?) {
    guard state == .recording, !palette.isOpen else { return }
    guard sigil.isImplemented else {
      showUnimplementedSigil(sigil)
      return
    }
    palette.open(atMilliseconds: atMilliseconds, typedAt: typedRange?.location, selectionLength: typedRange?.length ?? 0)
  }

  /// `#` `!` `~`。M3 では候補を出せないので、パレットを開かずに状態表示だけ差し替える。
  private func showUnimplementedSigil(_ sigil: PaletteSigil) {
    voxLog("sigil_unimplemented \(sigil.rawValue)")
    hud.model.status = "\(sigil.rawValue) \(sigil.label) は未実装です"
    sigilNoticeTask?.cancel()
    sigilNoticeTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(1200))
      guard !Task.isCancelled, state == .recording, !palette.isOpen else { return }
      hud.model.status = "録音中"
    }
  }

  private func record(_ metric: PaletteCoordinator.Metric) {
    switch metric {
    case .opened: recording?.metrics?.paletteOpenedCount += 1
    case .targetResolved(let source): recording?.metrics?.paletteTargetSource = source
    case .closed(let openMilliseconds):
      recording?.metrics?.paletteOpenMilliseconds = openMilliseconds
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
      fillerRemovalEnabled: VoxConfig.fillerRemovalEnabled, completingSentence: completesSentence)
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
    // R16: 挿入先はここで固定する。編集モードや将来のパレットで HUD が key になっても動かさない。
    let frontmost = NSWorkspace.shared.frontmostApplication
    let target = targetOverride ?? (ResidentTargetPolicy.isEligible(
      bundleIdentifier: frontmost?.bundleIdentifier) ? frontmost : nil)
    let recording = RecordingSession(
      toggleOnMilliseconds: toggleOnMilliseconds, settings: settings,
      dictionary: dictionary.load(), target: target, handsFree: handsFree, resumedFromDiscard: !initialText.isEmpty)
    self.recording = recording
    hud.prepareForRecording(initialText: initialText)
    hud.show(rememberPosition: settings.rememberHudPosition)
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
        let vocabularyTask = recording.speechVocabularyTask()
        defer { vocabularyTask?.cancel() }
        let analyzerStart = try await lane.start(speechEngine: recording.speechEngine, voiceProcessingEnabled: recording.voiceProcessingEnabled,
          microphoneInput: recording.microphoneInput, recordingWriter: recording.recordingWriter, vocabularyTask: vocabularyTask)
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
        flushMetrics(recording)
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

  private func flushMetrics(_ recording: RecordingSession) {
    guard var metricsSession = recording.metrics else { return }
    metricsSession.pauseCommitCount += lane.automaticPauseCommitCount
    metricsSession.speechOnsetMilliseconds = lane.levels.onsetMilliseconds
    let record = metricsSession.record
    metrics.append(record)
    recording.flushedMetrics = record
    recording.metrics = nil
  }

  /// R17。`finish` の全経路で 1 行書く。挿入の成否は行の中身で表す。
  private func appendHistory(
    _ recording: RecordingSession,
    rawText: String, insertedText: String?, inserted: Bool, error: String?, edited: Bool
  ) {
    let record = HistoryRecord(
      at: HistoryStore.timestamp(Date()),
      rawText: rawText,
      insertedText: insertedText,
      targetApp: recording.target?.bundleIdentifier,
      inserted: inserted,
      error: error,
      edited: edited)
    history.append(record)
    // ADR-026。履歴を書く回だけ録音を残す。計測の行は直前の flushMetrics で決まっている。
    let metrics = recording.flushedMetrics
    let captureStart = lane.levels.firstBufferMilliseconds
    let segments = lane.finalTimings
    recording.recordingWriter?.finish { [speechModel = recording.speechEngine.modelIdentifier] audio in
      RecordingSidecar(
        audio: audio, captureStartMilliseconds: captureStart, segments: segments, history: record,
        metrics: metrics, speechModel: speechModel)
    }
  }

  private func close() {
    // ADR-026。履歴を書かずに閉じた回（破棄・開始の失敗・終了）の録音は残さない。確定済みなら何もしない。
    recording?.recordingWriter?.discard()
    settings.hide()
    settings.endSession()
    stopLevelUpdates()
    palette.reset()
    sigilNoticeTask?.cancel()
    sigilNoticeTask = nil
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
        if applyHandsFreeIfNeeded() { break }
        commitAfterPauseIfNeeded()
        try? await Task.sleep(for: .milliseconds(66))
      }
    }
  }

  /// ADR-020。発話の後に黙ったら、そこまでを確定する。締めが走っている間は判定しない。
  private func commitAfterPauseIfNeeded() {
    guard let recording, recording.speechEngine == .apple, !lane.isSegmentFinalizePending,
      recording.pauseCommit.shouldCommit(
        lastSpeechMilliseconds: lane.levels.lastSpeechMilliseconds, now: voxNowMilliseconds(),
        hasTentativeText: lane.hasTentativeText)
    else { return }
    recording.metrics?.pauseCommitCount += 1
    // 締めは待たない（待つとこのループが止まり、HUD の波形も止まる）。
    Task { @MainActor in await lane.finalizeSegment(reason: .pause) }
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
      hadInput: hud.model.hadInput, paletteBusy: palette.isBusy,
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
        // パレットを出したまま確定された場合。締めるタスクが走り切ってから finalize する。
        await palette.awaitPendingFinalize()
        let (finalizedMilliseconds, rawText) = try await lane.finalizeText()
        guard proceed(recording) else { close(); return }
        recording.metrics?.finalizedMilliseconds = finalizedMilliseconds

        // HUD は key window なので、まず key を返してから挿入経路に入る（R14 → R16）。
        await closeInputForInsertion()
        let typed = hud.model.typedCharacters
        recording.metrics?.typedCharacters = typed

        // 挿入するのは HUD に見えているもの。フィラー除去も編集も反映済み（WYSIWYG）。
        // T21。並びは head + tentative + tail（打った分は淡色の後ろ）。
        let text = hud.model.transcript.text
        recording.metrics?.finalTextLength = text.count
        if VoxConfig.logFinalText && !recording.resumedFromDiscard {
          voxLog("final_text \(text.replacingOccurrences(of: "\n", with: "\\n"))")
        }

        guard !text.isEmpty else {
          voxLog("final_text empty")
          recording.metrics?.error = "empty_text"
          flushMetrics(recording)
          appendHistory(
            recording,
            rawText: rawText, insertedText: nil, inserted: false, error: "empty_text",
            edited: typed > 0)
          close()
          return
        }

        await insertFinalText(text, recording: recording, rawText: rawText, typed: typed)
      } catch {
        await lane.abort()
        guard proceed(recording) else { close(); return }
        let message = String(describing: error)
        voxLog("finalize_error \(message)")
        onResidentPhaseChange?(.error, "確定できませんでした")
        recording.metrics?.error = "finalize_failed"
        let raw = recording.rawCommitted + recording.rawTentative
        // ADR-017。何を貼るか決める前に key を返して画像の書き込みを待つ（本文にパスが入り切る）。
        await closeInputForInsertion()
        // 締めに失敗しても見えている本文は消さない。finalized_ms だけが取れない（nil のまま）。
        guard
          case .insert(let text) = FinalizeFallback.decide(
            head: hud.model.head, tentative: hud.model.tentative, tail: hud.model.tail)
        else {
          flushMetrics(recording)
          appendHistory(
            recording,
            rawText: raw, insertedText: nil, inserted: false,
            error: "finalize_failed", edited: hud.model.typedCharacters > 0)
          // ADR-024。確定の段階では文言を出さずに閉じる。理由は診断ログと履歴にある。
          close()
          onResidentPhaseChange?(.error, nil)
          return
        }
        await insertVisibleTranscript(recording, text: text, rawText: raw)
      }
    }
  }

  /// 貼り付ける本文を読む前に HUD の key を返し、走っている画像の書き込みを待つ。
  /// **順序が逆だと待っている間に新しいペーストが始まる**（key を返した後は HUD に ⌘V が届かない）。
  private func closeInputForInsertion() async {
    hud.resignKeyForInsertion()
    await hud.model.awaitPendingAttachments()
  }

  /// 締めを通さずに、表示中の本文を挿入経路へ渡す。締めの失敗と入力デバイスの変化で共用。
  private func insertVisibleTranscript(
    _ recording: RecordingSession, text: String, rawText: String
  ) async {
    await closeInputForInsertion()
    let typed = hud.model.typedCharacters
    recording.metrics?.typedCharacters = typed
    recording.metrics?.finalTextLength = text.count
    await insertFinalText(text, recording: recording, rawText: rawText, typed: typed)
  }

  private func insertFinalText(
    _ text: String, recording: RecordingSession, rawText: String, typed: Int
  ) async {
    // R16: 挿入先が前面でなければ戻す。戻せなければ挿入しない。
    let activation = await activateTargetIfNeeded(recording.target)
    recording.metrics?.targetActivateMilliseconds = activation.milliseconds
    if let activationError = activation.error {
      injector.copyToClipboard(text: text)
      recording.metrics?.error = activationError
      flushMetrics(recording)
      appendHistory(
        recording,
        rawText: rawText, insertedText: nil, inserted: false, error: activationError,
        edited: typed > 0)
      close()
      return
    }

    guard let injectionTarget = recording.injectionTarget else {
      recording.metrics?.error = "input_target_unknown"
      flushMetrics(recording)
      appendHistory(
        recording,
        rawText: rawText, insertedText: nil, inserted: false,
        error: "input_target_unknown", edited: typed > 0)
      close()
      return
    }
    let outcome = await injector.insert(text: text, target: injectionTarget,
      autoEnterEnabled: recording.autoEnterEnabled, autoEnterUnverified: recording.autoEnterUnverified,
      keepTextOnClipboard: recording.keepTextOnClipboard,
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
    flushMetrics(recording)
    // クリップボードに載せて Cmd+V まで送った回は inserted_text を残す。
    // 受領証が来なくてもテキストはクリップボードにあり、行方不明にはしない（R17）。
    appendHistory(
      recording,
      rawText: rawText, insertedText: text,
      inserted: outcome.pasteVerified, error: outcome.error,
      edited: typed > 0)

    // ADR-024。貼り付けや Enter が途中で止まっても HUD を残さない。本文は必要ならクリップボードに残っている。
    close()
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
        recording.metrics?.error = "empty_text"
        flushMetrics(recording)
        appendHistory(
          recording,
          rawText: raw, insertedText: nil, inserted: false, error: "empty_text",
          edited: hud.model.typedCharacters > 0)
        hud.model.notice = "入力デバイスが変わったため、録音を終了しました"
        closeAfter(milliseconds: 2500)
        return
      }
      await insertVisibleTranscript(recording, text: text, rawText: raw)
    }
  }
}
