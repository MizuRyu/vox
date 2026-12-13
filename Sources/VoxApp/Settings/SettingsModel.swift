import AppKit
import Combine
import Foundation
import VoxCore

@MainActor
public final class SettingsModel: ObservableObject {
  @Published public var draft = AppSettings()
  public var toggleKey: String {
    get { draft.toggleKey ?? defaults.toggle.spec }
    set { draft.toggleKey = newValue }
  }
  /// 押している間だけ録音するキー。空文字は使わない。
  public var holdKey: String {
    get { draft.holdKey ?? "" }
    set { draft.holdKey = newValue.isEmpty ? nil : newValue }
  }
  @Published public var errorMessage: String?
  @Published public var savedMessage: String?
  @Published public private(set) var loadFailed = false
  @Published public private(set) var microphoneSnapshot: MicrophoneSnapshot = .unavailable
  @Published public private(set) var dictionaryMessage = ""
  /// 辞書の表の行（ADR-021）。nil は読めない辞書で、表からは書かない。
  @Published public private(set) var dictionaryRows: DictionaryRows?
  public let defaults: HotkeyConfiguration
  public let toggleOverride: String?
  let fillerRemovalAllowed: Bool
  public var onSaved: (() -> Void)?
  private let store: SettingsStore
  private let dictionary: DictionaryStore
  private let microphoneProvider: () -> MicrophoneSnapshot
  private var loadedData: Data?
  private var originalToggleKey: String?
  private var resetting = false
  /// 読んだときの中身。書く前に比べて、エディタでの変更を上書きしない。nil はファイルが無い回。
  private var dictionaryContents: String?

  public init(
    store: SettingsStore, defaults: HotkeyConfiguration, toggleOverride: String? = nil,
    fillerRemovalAllowed: Bool = true, dictionary: DictionaryStore = .standard,
    microphoneProvider: @escaping () -> MicrophoneSnapshot = { .unavailable }
  ) {
    self.store = store
    self.defaults = defaults
    self.toggleOverride = toggleOverride
    self.fillerRemovalAllowed = fillerRemovalAllowed
    self.dictionary = dictionary
    self.microphoneProvider = microphoneProvider
    reload()
  }

  public func refreshMicrophones() {
    microphoneSnapshot = microphoneProvider()
  }

  /// 外部変更で行 ID が変わると未保存の値を失うので、その場合は保存時の競合検査に任せる。
  func refreshDictionaryOnFocus() {
    guard dictionaryRows?.hasUnsavedEdits != true else { return }
    refreshDictionary()
  }

  /// 件数と直すべき行番号を出す。壊れた行は表に出ないので、エディタで直してもらう（ADR-019）。
  public func refreshDictionary() {
    do {
      let contents = try dictionary.contents()
      dictionaryContents = contents
      let document = DictionaryDocument(contents: contents ?? "")
      if dictionaryRows == nil {
        dictionaryRows = DictionaryRows(document: document)
      } else {
        dictionaryRows?.reload(document)
      }
      guard let contents else {
        dictionaryMessage = "辞書ファイルはまだありません。"
        return
      }
      let table = DictionaryTable(contents: contents)
      dictionaryMessage = "\(table.entries.count)件を読み込みました。"
        + skippedNotice(table.skippedLines)
        + (dictionaryRows?.hasUnsavedEdits == true ? Self.unsavedNotice : "")
    } catch {
      dictionaryRows = nil
      dictionaryMessage = "辞書ファイルを読み込めません。ファイルを確認してから「更新」を押してください。"
    }
  }

  /// 表に出す値。ファイルの項目のあとに、左の列がまだ空の打ち込み途中の行が続く。
  public var dictionaryEntries: [DictionaryEntry] { dictionaryRows?.rows.map(\.entry) ?? [] }

  /// 空の行を表の末尾に足し（1 行まで）、その行の ID を返す。左の列が入るまでファイルには書かない。
  @discardableResult
  public func addDictionaryEntry() -> Int? {
    dictionaryRows?.addDraft()
  }

  /// セルの確定ごとに呼ぶ。保存できない値は画面に残し、ファイルは変えない。
  public func updateDictionaryEntry(id: Int, from: String, to: String) {
    let save: DictionaryRows.Save?
    do {
      save = try dictionaryRows?.edit(id, to: DictionaryEntry(from: from, to: to))
    } catch {
      if let message = Self.message(for: error) {
        dictionaryMessage = message
      } else if dictionaryRows?.hasUnsavedEdits == true {
        dictionaryMessage = Self.unsavedNotice
      }
      return
    }
    if let save { write(save) }
  }

  public func removeDictionaryEntry(id: Int) {
    guard let save = dictionaryRows?.remove(id) else {
      // 打ち込み途中の行を消しただけの回も、未保存の知らせを出し直す。
      refreshDictionary()
      return
    }
    write(save)
  }

  private static let unsavedNotice = "保存していない行があります。Enterを押すと保存し直します。"

  /// why: 左の列が空の追加行は打ち込み途中として黙って残す（ADR-021）。
  private static func message(for failure: DictionaryDocument.EditFailure) -> String? {
    switch failure {
    case .emptySource: nil
    case .duplicateSource(let source): "「\(source)」はすでにあります。"
    case .unrepresentable: "タブ・改行と、認識される表記の先頭の「#」は使えません。取り除いてください。"
    }
  }

  private func write(_ save: DictionaryRows.Save) {
    do {
      guard try dictionary.contents() == dictionaryContents else {
        refreshDictionary()
        dictionaryMessage = "辞書ファイルがほかで変更されていたため、読み込み直しました。もう一度編集してください。"
        return
      }
      try dictionary.save(save.document)
    } catch {
      dictionaryMessage = "辞書を保存できませんでした。辞書ファイルを開いて直してください。"
      return
    }
    dictionaryRows?.apply(save)
    refreshDictionary()
  }

  /// why: タブの代わりに空白で書いた回は落ちる行が全行になるので、先頭だけ挙げる。
  private func skippedNotice(_ lines: [Int]) -> String {
    guard !lines.isEmpty else { return "" }
    let shown = lines.prefix(5).map(String.init).joined(separator: "・")
    let rest = lines.count > 5 ? "ほか" : ""
    return "\(shown)行目\(rest)を読み込めませんでした。"
      + "1行に「認識される表記」とタブ、「入れたい表記」を書いてください。"
  }

  /// 無ければ書き方を書いたファイルを作ってから、利用者が使っているエディタに渡す。
  public func openDictionaryFile() {
    do {
      try dictionary.createIfMissing()
    } catch {
      dictionaryMessage = "辞書ファイルを作れません。保存先を確認してください。"
      return
    }
    NSWorkspace.shared.open(dictionary.url)
    refreshDictionary()
  }

  /// ADR-026。まだ 1 件も保存していなくても開けるように、フォルダだけ先に作る。
  public func openRecordingsFolder() {
    let root = RecordingStore.standard.root
    try? FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    NSWorkspace.shared.open(root)
  }

  public func reload() {
    savedMessage = nil
    errorMessage = nil
    resetting = false
    do {
      loadedData = try store.contents()
      draft = try store.decode(loadedData)
      loadFailed = false
    } catch {
      draft = AppSettings()
      loadFailed = true
      // 設定画面からは直せないので、どのファイルをどうすれば直るかまで出す。
      errorMessage = """
        \(error.localizedDescription)
        \(store.url.path)
        このファイルを別名に退避してから「再読み込み」してください。
        """
    }
    originalToggleKey = draft.toggleKey
  }

  public func resetDraft() {
    draft = AppSettings()
    resetting = true
    savedMessage = nil
  }

  @discardableResult
  public func save() -> Bool {
    guard !loadFailed else { return false }
    do {
      guard try store.contents() == loadedData else { throw AppSettingsError.changedOnDisk }
      var settings = draft
      settings.toggleKey = resetting && toggleKey == defaults.toggle.spec ? nil : toggleKey
      // A CLI override is not editable here and must never become a persisted preference.
      if toggleOverride != nil { settings.toggleKey = originalToggleKey }
      // Preferences must also work on the next launch without temporary CLI overrides.
      _ = try settings.resolved(defaults: defaults)
      _ = try settings.resolved(defaults: defaults, toggleOverride: toggleOverride)
      try store.save(settings)
      reload()
      savedMessage = fillerRemovalAllowed
        ? "保存しました。次の録音から反映されます。"
        : "保存しました。今回の起動中はフィラー除去がオフのままです。"
      onSaved?()
      return true
    } catch {
      errorMessage = error.localizedDescription
      savedMessage = nil
      return false
    }
  }
}
