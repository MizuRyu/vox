import AppKit
import SwiftUI
import VoxCore

extension SpeechEngine {
  var displayName: String {
    switch self {
    case .haas: "Haas"
    case .cohere2b: "Cohere Transcribe 2.0（2B）"
    case .cohereNano: "Cohere Transcribe 2.0 Nano（450M）"
    case .apple: "Apple"
    }
  }
}

public struct SettingsView: View {
  @ObservedObject private var model: SettingsModel
  private let onClose: () -> Void

  public init(model: SettingsModel, onClose: @escaping () -> Void = {}) {
    self.model = model
    self.onClose = onClose
  }

  public var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        HStack(spacing: 12) {
          Image(systemName: "waveform")
            .font(.system(size: 26, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: 44, height: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
          VStack(alignment: .leading, spacing: 3) {
            Text("voxの設定").font(.title2.weight(.semibold))
          }
        }

        GroupBox {
          VStack(spacing: 16) {
            shortcutRow(
              "録音の開始と確定", detail: "押すたびに録音の開始と確定を切り替えます。",
              value: $model.toggleKey, override: model.toggleOverride)
            Divider()
            holdKeyRow
          }
          .padding(10)
        } label: {
          Text("ショートカット").font(.headline)
        }

        GroupBox {
          Toggle("次回も移動した位置に表示する", isOn: $model.draft.rememberHudPosition)
            .disabled(model.loadFailed)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        } label: {
          Text("録音画面").font(.headline)
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 5) {
            Toggle("貼り付け後にEnterを押す", isOn: $model.draft.autoEnterEnabled)
              .disabled(model.loadFailed)
            Toggle(
              "ターミナルでもEnterを押す",
              isOn: $model.draft.autoEnterUnverified)
              .disabled(model.loadFailed || !model.draft.autoEnterEnabled)
            Text(autoEnterDescription)
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            Divider()
            Toggle("確定した本文をクリップボードに残す", isOn: $model.draft.keepTextOnClipboard)
              .disabled(model.loadFailed)
            Text(model.draft.keepTextOnClipboard
              ? "貼り付けた後も本文をクリップボードに残します。クリップボード履歴のアプリにも記録されます。"
              : "貼り付けた後、クリップボードを貼り付ける前の内容に戻します。")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .padding(10)
        } label: {
          Text("貼り付け").font(.headline)
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 12) {
            microphonePicker
            HStack(alignment: .firstTextBaseline) {
              VStack(alignment: .leading, spacing: 3) {
                Text("macOSの既定入力")
                  .font(.caption).foregroundStyle(.secondary)
                Text(defaultMicrophoneName)
                  .font(.body.weight(.medium))
                  .lineLimit(1).truncationMode(.middle)
                  .help(defaultMicrophoneName)
              }
              Spacer(minLength: 12)
              Button("更新") { model.refreshMicrophones() }
            }

            Divider()
            Text("接続中の入力デバイス")
              .font(.caption).foregroundStyle(.secondary)
            microphoneList

            Divider()
            Picker("音声認識", selection: $model.draft.speechEngine) {
              ForEach(SpeechEngine.allCases, id: \.self) { engine in
                Text(engine.displayName).tag(engine)
              }
            }
            .disabled(model.loadFailed)
            Text("選んだモデルを初回に取得します。音声はこのMacで認識し、外部には送りません。")
              .font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)

            Toggle("フィラーを除去する", isOn: $model.draft.fillerRemovalEnabled)
              .disabled(model.loadFailed)
            Text(model.fillerRemovalAllowed
              ? "音声認識の結果から「えっと」「あの」などを取り除きます。"
              : "起動引数でフィラー除去を停止しています。保存した設定は次回の通常起動から反映されます。")
              .font(.caption).foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)

            Divider()
            Toggle("通話向けの音声処理（実験的）", isOn: $model.draft.voiceProcessingEnabled)
              .disabled(model.loadFailed)
            Text("再生中の音楽が小さくなることがあります。音楽やほかの人の声は完全には分けられません。次の録音から反映されます。")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .padding(10)
        } label: {
          Text("マイク").font(.headline)
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 6) {
            Toggle("ほかのアプリからの操作を許可", isOn: $model.draft.externalControlEnabled)
              .disabled(model.loadFailed)
            Text("ショートカットなどから「vox://record/start」で録音を始め、「vox://record/finish」で確定できます。Webページのリンクからも呼べるため、使うときだけオンにしてください。")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .padding(10)
        } label: {
          Text("連携").font(.headline)
        }

        GroupBox {
          VStack(alignment: .leading, spacing: 6) {
            Toggle("録音を保存する", isOn: $model.draft.recordingSaveEnabled)
              .disabled(model.loadFailed)
            Text("確定した録音ごとに、認識に使った音声（wav）と本文（JSON）をこのMacに保存します。外部には送りません。7日を過ぎたものと、合計500MiBを超える古いものは起動時に削除します。")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            Button("保存先を開く") { model.openRecordingsFolder() }
          }
          .padding(10)
        } label: {
          Text("デバッグ").font(.headline)
        }

        GroupBox {
          DictionaryEditor(model: model).padding(10)
        } label: {
          Text("辞書").font(.headline)
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("キー表示をクリックして、新しい組み合わせを押します。")
          Text("録音中の変更は次の録音から反映されます。Escで取り消せます。")
          if model.toggleOverride != nil {
            Text("起動引数で指定したキーは、その起動中は変更できません。")
          }
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

        if let error = model.errorMessage {
          Label(error, systemImage: "exclamationmark.circle")
            .font(.callout).foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
        } else if let message = model.savedMessage {
          Label(message, systemImage: "checkmark.circle")
            .font(.callout).foregroundStyle(.secondary)
        }

        HStack {
          Button("初期値に戻す") { model.resetDraft() }
            .disabled(model.loadFailed)
          if model.loadFailed || model.errorMessage != nil {
            Button("再読み込み") { model.reload() }
          }
          Spacer()
          Button("閉じる", action: onClose).keyboardShortcut(.cancelAction)
          Button("保存") { model.save() }
            .keyboardShortcut(.defaultAction)
            .disabled(model.loadFailed)
        }
      }
      .padding(24)
    }
    .frame(width: 520)
  }

  private var autoEnterDescription: String {
    model.draft.autoEnterUnverified
      ? "貼り付けた内容を入力欄で確認できないときは、同じウィンドウのまま0.5秒待ってから押します。コマンドの実行になる場合があります。"
      : "貼り付けた内容を入力欄で確認できたときだけEnterを押します。アプリによっては送信になります。"
  }

  private var defaultMicrophoneName: String {
    guard case .available(let devices, let defaultDeviceID) = model.microphoneSnapshot else {
      return "取得できませんでした"
    }
    guard let defaultDeviceID else { return "確認できません" }
    return devices.first(where: { $0.id == defaultDeviceID })?.name ?? "名前を取得できません"
  }

  private var selectableMicrophones: [MicrophoneDevice] {
    guard case .available(let devices, _) = model.microphoneSnapshot else { return [] }
    return devices.filter { $0.uid?.isEmpty == false }
  }

  private var microphonePicker: some View {
    VStack(alignment: .leading, spacing: 5) {
      Picker("使用するマイク", selection: $model.draft.microphoneInput) {
        Text("自動").tag(MicrophoneInput.automatic)
        Text("macOSの既定").tag(MicrophoneInput.systemDefault)
        ForEach(selectableMicrophones) { device in
          if let uid = device.uid {
            Text(device.name).tag(MicrophoneInput.device(uid))
          }
        }
        if case .device(let uid) = model.draft.microphoneInput,
          !selectableMicrophones.contains(where: { $0.uid == uid }) {
          Text("指定したマイク（未接続）").tag(model.draft.microphoneInput)
        }
      }
      .disabled(model.loadFailed)
      Text("自動では、既定の入出力がBluetoothで再生中のとき、内蔵マイクがあれば使用します。macOSの設定は変更しません。")
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if case .device = model.draft.microphoneInput {
        Text("指定したマイクが未接続のときは録音を開始しません。")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder private var microphoneList: some View {
    switch model.microphoneSnapshot {
    case .unavailable:
      Text("マイクの情報を取得できませんでした。「更新」で再取得できます。")
        .font(.callout).foregroundStyle(.secondary)
    case .available(let devices, let defaultDeviceID):
      if devices.isEmpty {
        Text("入力デバイスが見つかりません。接続してから「更新」を押してください。")
          .font(.callout).foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(devices) { device in
              HStack(spacing: 8) {
                Image(systemName: device.id == defaultDeviceID ? "checkmark.circle.fill" : "mic")
                  .foregroundStyle(
                    device.id == defaultDeviceID ? Color.accentColor : Color.secondary
                  )
                  .frame(width: 18)
                Text(device.name)
                  .lineLimit(1).truncationMode(.middle)
                  .help(device.name)
                if let transport = device.transport.displayLabel {
                  Text(transport).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
              }
            }
          }
          .padding(.vertical, 2)
        }
        .frame(maxHeight: 120)
      }
    }
  }

  private var holdKeyRow: some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text("押している間だけ録音").font(.body.weight(.medium))
        Text("キーを押し続けると録音し、離すと確定します。組み合わせのほか、⌃や右⌘などを1つだけ押して離しても登録できます。")
          .font(.caption).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 8)
      VStack(alignment: .trailing, spacing: 4) {
        ShortcutRecorder(
          value: $model.holdKey, override: nil, label: "押している間だけ録音", kind: .hold
        ) { error in
          model.errorMessage = error
          model.savedMessage = nil
        }
        .frame(width: 152, height: 30)
        Button("使わない") { model.holdKey = "" }
          .controlSize(.small)
          .disabled(model.holdKey.isEmpty)
      }
      .disabled(model.loadFailed)
    }
  }

  private func shortcutRow(
    _ title: String, detail: String, value: Binding<String>, override: String?
  ) -> some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.body.weight(.medium))
        Text(detail).font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      ShortcutRecorder(value: value, override: override, label: title, kind: .press) { error in
        model.errorMessage = error
        model.savedMessage = nil
      }
      .frame(width: 152, height: 30)
      .disabled(model.loadFailed || override != nil)
    }
  }
}

/// 辞書の表（ADR-021）。セルの確定（Enter またはフォーカスを外す）ごとにファイルへ書く。
private struct DictionaryEditor: View {
  @ObservedObject var model: SettingsModel
  @State private var selection: DictionaryRow.ID?
  @State private var focusRequest: DictionaryRow.ID?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("認識された表記を、入れたい表記に置き換えます。Enterを押すか別の欄に移ると保存し、次の録音から反映されます。")
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Table(rows, selection: $selection) {
        TableColumn("認識される表記") { row in
          DictionaryCell(
            title: "認識される表記", text: row.entry.from, pending: row.isPending,
            autofocus: autofocus(row)
          ) {
            model.updateDictionaryEntry(id: row.id, from: $0, to: row.entry.to)
          }
        }
        TableColumn("入れたい表記") { row in
          DictionaryCell(
            title: "入れたい表記", text: row.entry.to, pending: row.isPending,
            autofocus: .constant(false)
          ) {
            model.updateDictionaryEntry(id: row.id, from: row.entry.from, to: $0)
          }
        }
      }
      .frame(height: tableHeight)
      .disabled(model.dictionaryRows == nil)
      HStack {
        Button("追加") {
          selection = nil
          focusRequest = model.addDictionaryEntry()
        }
        .disabled(model.dictionaryRows == nil)
        Button("削除") {
          guard let selection else { return }
          self.selection = nil
          model.removeDictionaryEntry(id: selection)
        }
        .disabled(!rows.contains { $0.id == selection })
        Spacer(minLength: 12)
        Button("辞書ファイルを開く") { model.openDictionaryFile() }
        Button("更新") { model.refreshDictionary() }
      }
      Text(model.dictionaryMessage).font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var rows: [DictionaryRow] { model.dictionaryRows?.rows ?? [] }

  /// 「追加」を押したときだけ、その行の左のセルが 1 度フォーカスを取る。
  private func autofocus(_ row: DictionaryRow) -> Binding<Bool> {
    Binding(get: { focusRequest == row.id }, set: { if !$0 { focusRequest = nil } })
  }

  /// why: 行数に合わせて伸ばし、8行を超えたら表の中でスクロールする。
  private var tableHeight: CGFloat {
    CGFloat(min(max(rows.count, 2), 8)) * 24 + 28
  }
}

/// 1 つのセル。打ち込み中の文字はセルが持ち、確定したときだけ設定に渡す。
/// 保存できなかった値も設定が画面の値として持つので、`text` と揃え続ける。
private struct DictionaryCell: View {
  let title: String
  let text: String
  let pending: Bool
  @Binding var autofocus: Bool
  let commit: (String) -> Void
  @State private var draft: String
  @FocusState private var focused: Bool

  init(
    title: String, text: String, pending: Bool, autofocus: Binding<Bool>,
    commit: @escaping (String) -> Void
  ) {
    self.title = title
    self.text = text
    self.pending = pending
    _autofocus = autofocus
    self.commit = commit
    _draft = State(initialValue: text)
  }

  var body: some View {
    TextField(title, text: $draft)
      .textFieldStyle(.plain)
      .focused($focused)
      .onSubmit(save)
      .onChange(of: focused) { _, focused in
        if !focused { save() }
      }
      .onChange(of: text) { _, text in draft = text }
      // why: 新しい行は表示されたときに、既にある空行は「追加」を押し直したときに取る。
      .onAppear(perform: takeFocusIfRequested)
      .onChange(of: autofocus) { takeFocusIfRequested() }
  }

  private func takeFocusIfRequested() {
    guard autofocus else { return }
    autofocus = false
    focused = true
  }

  /// why: 保存できなかった行は、同じ値のままでも確定し直す（重複元を消した後や書き込みの障害が直った後）。
  private func save() {
    guard draft != text || pending else { return }
    commit(draft)
  }
}

/// 録音の開始と確定は組み合わせだけ、押している間だけ録音は修飾キー単独も受け付ける（ADR-039）。
private enum ShortcutKind {
  case press
  case hold
}

private struct ShortcutRecorder: NSViewRepresentable {
  @Binding var value: String
  let override: String?
  let label: String
  let kind: ShortcutKind
  let onError: (String?) -> Void

  func makeNSView(context: Context) -> ShortcutRecorderButton {
    let button = ShortcutRecorderButton(frame: .zero)
    button.bezelStyle = .rounded
    button.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
    return button
  }

  func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
    button.value = override ?? value
    button.kind = kind
    button.isEnabled = context.environment.isEnabled
    button.setAccessibilityLabel(label + "のショートカット")
    button.onChange = { value = $0 }
    button.onError = onError
    button.refreshTitle()
  }
}

private final class ShortcutRecorderButton: NSButton {
  var value = ""
  var kind = ShortcutKind.press
  var onChange: ((String) -> Void)?
  var onError: ((String?) -> Void)?
  private var recording = false
  /// 修飾キーを 1 つだけ押している間のキーコード。ほかのキーが加わったら捨てる。
  private var loneModifier: Int64?
  /// 修飾キーをすべて離すまで、単独の登録を受け付けない（組み合わせの登録に失敗した直後など）。
  private var keyPressedSinceClear = false
  override var acceptsFirstResponder: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    target = self
    action = #selector(beginRecording)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  @objc private func beginRecording() {
    guard isEnabled, window?.makeFirstResponder(self) == true else { return }
    recording = true
    loneModifier = nil
    keyPressedSinceClear = false
    onError?(nil)
    refreshTitle()
  }

  func refreshTitle() {
    title = recording ? "キーを押す" : displayedValue
    setAccessibilityValue(title)
  }

  private var displayedValue: String {
    switch kind {
    case .press: (try? HotkeyBinding.parse(value).label) ?? value
    case .hold: value.isEmpty ? "使わない" : ((try? HoldShortcut.parse(value).label) ?? value)
    }
  }

  private func record(_ spec: String) {
    value = spec
    recording = false
    loneModifier = nil
    onChange?(value)
    onError?(nil)
    refreshTitle()
  }

  /// 修飾キーを 1 つだけ押して離したら、そのキーを登録する。押している間にほかのキーが加われば組み合わせとして扱う。
  override func flagsChanged(with event: NSEvent) {
    guard recording, kind == .hold else { return super.flagsChanged(with: event) }
    let keyCode = Int64(event.keyCode)
    let modifiers: [NSEvent.ModifierFlags] = [.command, .shift, .control, .option, .function]
    let held = modifiers.filter { event.modifierFlags.contains($0) }.count
    if held == 0 {
      if let loneModifier, loneModifier == keyCode, !keyPressedSinceClear, let key = HoldKey(keyCode: keyCode) {
        record(key.rawValue)
      }
      loneModifier = nil
      keyPressedSinceClear = false
    } else {
      loneModifier = loneModifier == nil && held == 1 && !keyPressedSinceClear ? keyCode : nil
    }
  }

  override func resignFirstResponder() -> Bool {
    recording = false
    refreshTitle()
    return super.resignFirstResponder()
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard recording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
    keyDown(with: event)
    return true
  }

  /// 修飾キーを押していない状態でキーを離したら、次の修飾キー単独の登録を受け付ける。
  override func keyUp(with event: NSEvent) {
    guard recording else { return super.keyUp(with: event) }
    let modifiers: NSEvent.ModifierFlags = [.command, .shift, .control, .option, .function]
    if event.modifierFlags.isDisjoint(with: modifiers) { keyPressedSinceClear = false }
  }

  override func keyDown(with event: NSEvent) {
    guard recording else {
      super.keyDown(with: event)
      return
    }
    guard !event.isARepeat else { return }
    loneModifier = nil
    keyPressedSinceClear = true
    if event.keyCode == 53 {
      recording = false
      refreshTitle()
      return
    }
    do {
      let flags = event.modifierFlags
      let binding = try HotkeyBinding.recorded(
        keyCode: Int64(event.keyCode),
        command: flags.contains(.command), shift: flags.contains(.shift),
        control: flags.contains(.control), option: flags.contains(.option))
      record(binding.spec)
    } catch {
      onError?(error.localizedDescription)
    }
  }
}
