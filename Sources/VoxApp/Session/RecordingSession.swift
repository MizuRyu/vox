// 録音キー ON から close までの 1 回分。VoxController はこれを高々 1 つ持ち、begin で作って close で捨てる。
// 設定と挿入先はここで固定する（録音中に設定を変えても、この回には効かない）。

import AppKit
import Foundation
import VoxCore

@MainActor
final class RecordingSession {
  /// 1 行書いたら捨てる。捨てた後の経路は行を足さない（破棄とマイク不許可も同じ扱い）。
  var metrics: MetricsSession?
  let settings: AppSettings
  /// ADR-026。設定がオンの回だけ持つ。確定まで進んだら JSON を書き、それ以外は消す。
  let recordingWriter: RecordingWriter?
  /// ADR-019。トグル ON 時に読んだ辞書。録音中にファイルを変えてもこの回には効かない。
  let dictionary: DictionaryTable
  /// R16。トグル ON 時の前面アプリ。確定までここに固定する。
  let target: NSRunningApplication?
  let resumedFromDiscard: Bool
  let injectionTarget: CapturedInjectionTarget?
  /// R17 の `raw_text` 用。フィラー除去前の committed と tentative。
  var rawCommitted = ""
  var rawTentative = ""
  var autoEnterCancelled = false
  var cancelRequested = false
  /// ADR-037。長押しのキーで始めた回。離したら確定し、開始の準備中に離したら取り消す。
  var finishesOnRelease = false
  /// 準備中に入力デバイスが変わった。開始処理が戻ったところで諦める。
  var captureInterrupted = false
  /// ADR-020。この録音の無音での区切り。
  var pauseCommit = PauseCommitPolicy()
  /// ADR-022 / ADR-023。ほかのアプリから声だけで使う指定付きで始めた回だけ持つ。
  let handsFree: HandsFreePolicy?
  /// マイクが実際に聞き始めた時刻。声だけで使う録音の「話さない時間」の起点。
  var listeningSince: Double?
  /// 最後に HUD とログへ出した入力の状態。変わったときだけ出し直す。
  var inputSignal = InputSignal.flowing
  /// 区切りの締めが走り始めた時刻。無音での確定がそれを待つ上限の起点。
  var finalizePendingSince: Double?
  /// この回の非同期処理（開始・確定・破棄）。次の段階に進むたびに置き換わる。
  var task: Task<Void, Never>?

  init(
    toggleOnMilliseconds: Double, settings: AppSettings, dictionary: DictionaryTable,
    target: NSRunningApplication?, handsFree: HandsFreePolicy? = nil, resumedFromDiscard: Bool = false,
    recordingStore: RecordingStore = .standard
  ) {
    self.handsFree = handsFree
    self.resumedFromDiscard = resumedFromDiscard
    self.settings = settings
    recordingWriter = settings.recordingSaveEnabled ? recordingStore.makeWriter() : nil
    self.dictionary = dictionary
    self.target = target
    injectionTarget = target.map {
      Injector.captureTarget(
        processID: $0.processIdentifier,
        includeWindow: settings.autoEnterEnabled && settings.autoEnterUnverified)
    }
    var metrics = MetricsSession(toggleOnMilliseconds: toggleOnMilliseconds)
    metrics.targetApp = target?.bundleIdentifier
    metrics.speechModel = settings.speechEngine.modelIdentifier
    self.metrics = metrics
  }
}
