// 起動引数の解釈。認識できない引数は usage を出して終了する（Startup 側で exit 64）。

import Foundation
import VoxCore

let directLaunchMetricsPath = "benchmarks/m1/metrics.jsonl"

struct VoxOptions {
  var metricsPath: String?
  var historyPath = HistoryStore.defaultPath
  var toggleOverride: String?
  /// 確定テキストの全文を stderr に出す。発話内容は私的なので既定はオフ (--log-text で有効)。
  var logFinalText = false
  /// R18 フィラー除去 (--no-filler-removal で無効)。
  var fillerRemovalEnabled = true
  /// R14 のテキスト入力の割り込み (--no-edit-mode で無効)。
  /// 無効にすると HUD を key window にしないので、キーは前面アプリに流れる（M1 の挙動）。
  var textEntryEnabled = true
  var settingsOnly = false
  /// --print-history が指定されたときの件数。
  var printHistoryLimit: Int?
}

func usage() -> String {
  """
  usage: Vox [--metrics <path>] [--history <path>] [--toggle-key <chord>]
             [--no-filler-removal] [--no-edit-mode]
         Vox --print-history [n] [--history <path>]
         Vox --settings

    --settings           設定画面を開く（録音は開始しない）
    --metrics <path>      軸 A の計測 JSONL の出力先（CLI 既定 \(directLaunchMetricsPath)）
    --history <path>      確定テキストの履歴 JSONL（既定 \(HistoryStore.defaultPath)）
    --print-history [n]   履歴の末尾 n 件（既定 10）を出して終了する
    --log-text            確定テキストの全文を stderr に出す（既定オフ。発話内容が残るので注意）
    --no-filler-removal   フィラー除去（R18）を止める
    --no-edit-mode        HUD へのテキスト入力（R14）を止める。HUD を key window にしない
    --toggle-key <chord>  録音の開始 / 確定のキー（既定 cmd+shift+space）
                          例: ctrl+k, opt+space, cmd+shift+space
                          修飾キー: cmd, shift, ctrl, opt。キー名: a-z, 0-9, space, tab, return, f1-f12, 記号

  トグルキーで録音の開始 / 確定して挿入、esc で破棄。終了は Ctrl-C。
  """
}

func parseOptions(_ arguments: [String]) -> VoxOptions? {
  var options = VoxOptions()
  var index = 0
  while index < arguments.count {
    if applyFlag(arguments[index], to: &options) {
      index += 1
      continue
    }
    guard
      let consumed = applyValuedOption(
        arguments[index], arguments: arguments, at: index, into: &options)
    else { return nil }
    index += consumed
  }
  return options
}

/// 引数を取らないフラグ。認識できなければ false を返してオプション側に回す。
private func applyFlag(_ argument: String, to options: inout VoxOptions) -> Bool {
  switch argument {
  case "--settings": options.settingsOnly = true
  case "--log-text": options.logFinalText = true
  case "--no-filler-removal": options.fillerRemovalEnabled = false
  case "--no-edit-mode": options.textEntryEnabled = false
  case "--help", "-h":
    print(usage())
    exit(0)
  default: return false
  }
  return true
}

/// 引数を取るオプション。消費した引数の数を返す。認識できない、または引数が足りなければ nil。
private func applyValuedOption(
  _ argument: String, arguments: [String], at index: Int, into options: inout VoxOptions
) -> Int? {
  if argument == "--print-history" {
    // 件数は省略できる（既定 10）。次の引数が数字のときだけ食べる。
    if index + 1 < arguments.count, let count = Int(arguments[index + 1]) {
      options.printHistoryLimit = count
      return 2
    }
    options.printHistoryLimit = 10
    return 1
  }
  guard index + 1 < arguments.count else { return nil }
  let value = arguments[index + 1]
  switch argument {
  case "--metrics": options.metricsPath = value
  case "--history": options.historyPath = value
  case "--toggle-key":
    guard let chord = validatedChord(value) else { return nil }
    options.toggleOverride = chord
  default: return nil
  }
  return 2
}

private func validatedChord(_ value: String) -> String? {
  do {
    _ = try KeyChord.parse(value)
    return value
  } catch {
    voxWrite(Data("\(error)\n".utf8), to: .standardError)
    return nil
  }
}
