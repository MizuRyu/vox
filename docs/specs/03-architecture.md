# 03 アーキテクチャ

プロセス構成、キー体系、テキスト契約、テキスト挿入、実装上の落とし穴。

最終確認日: 2026-12-14

**native Swift/SwiftUI の本体**。HaasとCohereの選択時に speech.cpp の認識ワーカーを子プロセスとして使います。Python と WebView は使いません。

現在の経路は `SpeechLane`（入力・変換・保存）→ `SpeechRecognizer`（`HaasSpeechRecognizer` / `AppleSpeechRecognizer`）→ `SpeechLane`（確定追記・世代管理）→ `VoxController`（辞書の表記置換 → フィラー除去 → 句読点。`CommittedText.clean`）→ HUD → `InsertionCoordinator` → `Injector`。
録音セッションと認識実行は 1 回分の値として生成・破棄します（`RecordingSession` と `RecognitionRun`）。
長寿命の `VoxController` / `SpeechLane` は現在の録音を1つだけ持ち、開始で作って終了で捨てます。HaasまたはCohereの選択中の取得済みモデルは、ホットキーを有効にしたあとに先読みし、確定・通常の破棄・待機時間の経過では正常なワーカーを保持します。モデルを切り替えると旧ワーカーの終了後に新しい認識器を準備します。Appleへの切替時とVox終了時には解放します（[ADR-034](../adr/034-haas-hot-standby.md)）。
Silero VAD は Haas と Cohere で共用する `HaasWorker` 内で新着音声を判定する。辞書の表記置換は全モデルで音声の確定差分だけに適用する（[ADR-019](../adr/019-dictionary-surface-replacement.md)）。

```
HotkeyMonitor → VoxController → RecordingSession
  ↓ 録音開始
SpeechLane → 選択した認識器
  │           ├ HaasSpeechRecognizer → HaasWorker → Silero VAD と speech.cpp
  │           └ AppleSpeechRecognizer → SpeechTranscriber
  ↓ 認識結果
VoxController.acceptText
  ├ 確定差分 → CommittedText.clean → HudModel.commitFinal
  └ 途中結果 → HudModel.applyTentative
                ↓
HudPanel → TranscriptEditor ⇄ HudModel.transcript（TranscriptBuffer）
                ↓ 録音終了・編集と添付の完了
InsertionCoordinator → Injector → 元の入力先へ ⌘V
```

## なぜ native Swift なのか

OSS 実装は **Tauri + Rust** と **native Swift** の二極に分かれています。Tauri を却下した理由は
「Web 技術が嫌だから」ではなく、**Tauri を選んでも AppKit から逃れられないことが実証されているから**です。
判断の記録は [ADR-001](../adr/001-macos-only-native-swift.md)。

`cjpais/Handy` (★30,737、Tauri v2) が実際に抱えているものを見ると:

- `tauri-nspanel` を git ブランチ直参照 (crates.io 未公開)
- `objc2` / `objc2-app-kit` / `objc2-foundation` で AppKit を FFI
- 自前 CGEventTap 実装 (Carbon と 2 バックエンドを Secure Event Input で切替)
- **Apple Intelligence を使うために `build.rs` から `swiftc` で Swift をコンパイルして C ABI で呼ぶブリッジ**
- そして macOS の推論バックエンドは `transcribe-cpp` の `metal` feature のみ = **ANE を使っていない**

つまり **AppKit を FFI 越しに Tauri の window ライフサイクルと整合させる作業**が発生し、
ANE に行きたければ結局 Swift を書いてビルドに `swiftc` を組み込むことになります。

さらに `tauri-nspanel` の open issue **#104「window level が高いと入力メソッド (IME) がブロックされる」**は、
日本語入力 HUD では設計が破綻しうる項目です。

**そして「軽くしたい」の主戦場はシェルではありません。**

```
モデル        478MB 〜 1.6GB   ← 支配項
Tauri シェル  約 46MB (+ WebKit 別プロセス)
Swift シェル  WebKit プロセス 0
```

シェル選定で節約できるのは数十 MB、モデル管理設計で節約できるのは 1GB です。
HUD 本体 (波形 + 状態 + テキスト) は Web 技術の利点がほぼ効かず、欠点だけが効く領域です。

実測 dmg サイズの参考値: Whispering 14MB / Hex 14MB / Handy 18MB / Vibe 36MB / VoiceInk 50MB に対し
**OpenWhispr (Electron) 316MB**。

推奨を覆す条件は 1 つだけ。**Windows / Linux も出すなら Tauri** です (Handy がまさにそれで、ANE を捨てる代償を払っている)。

## マイクの選択と録音出力

入力の選択は `MicrophoneInput`（VoxCore）、CoreAudio の情報取得は `MicrophoneDevices`、録音用 Audio Unit の構成は `AudioInputConfiguration`、通常録音の取り込みは `HALInputCapture` が担います（[ADR-016](../adr/016-microphone-selection-input-only.md)）。

保存設定 `microphone_input` は `automatic`（既定）、`system_default`、`device` の3方式です。`device` は機器の UID を持ち、録音の準備時に接続中の AudioDeviceID へ解決します。指定機器が見つからなければ開始エラーにし、別のマイクには戻しません。旧設定でフィールドが欠けている場合は `automatic` とします。

自動選択では、macOS の既定入力・出力がともに Bluetooth / Bluetooth LE で、既定出力の `kAudioDevicePropertyDeviceIsRunningSomewhere` が1なら、利用可能な内蔵マイクを選びます。内蔵マイクがない場合、出力状態を取得できない場合、それ以外の組合せでは既定入力を使います。出力の稼働は音楽再生の近似であり、Apple Music の再生状態や入出力が同じ物理機器かまでは判定しません。OS 全体の既定デバイスは変更しません。

設定は `RecordingSession` に写し取り、実際の機器は音声アセットの準備後に解決して、その録音で固定します。通常録音は AVAudioEngine を使わず、Vox が作る入力専用 AUHAL で選んだ機器だけを開きます。初期化前に入力 IO 有効（Input/1）、出力 IO 無効（Output/0）、CurrentDevice（Global/0）の順で設定し、開始後に読み戻します。AVAudioEngine は既定の入出力をまとめた集約デバイスで開くため、既定が Bluetooth ヘッドセットだと通話用プロファイルに切り替わり、組み上がった後に機器を変えると構成変更が通知されて録音が止まります（ADR-016）。取得・設定エラーや読み戻しの不一致は開始失敗として既存の abort 経路で片付けます。

`voice_processing_enabled` は既定 false のままです。明示的に有効にした場合だけ AVAudioEngine で開き、voice processing を有効化します。選んだ機器が既定入力と異なる場合に限り、置き換わった Audio Unit の入力機器を Global/1 で設定します（既定以外の機器では構成変更で止まりうる）。EnableIO は変更しません。AGC は無効、ducking は最小ですが、音量低下を完全には無効化しません。

AUHAL からは機器のサンプルレートとチャンネル数の float32 非インターリーブで受け取り（3ch 以上はチャンネルレイアウトを付ける）、tap と同じ `BufferBox` のストリーム → モノラル変換 → SpeechAnalyzer の経路へ渡します。選んだ機器の `DeviceIsAlive` か `NominalSampleRate` が変わったとき（通話向け処理では engine の構成変更通知）は、既存の世代管理と本文保存を使って録音を終え、通知ログの transport は録音で選んだ機器を示します。入力機器の選択は、マイクへ物理的に入る音楽を除去する処理ではありません。

受信機型のワイヤレスマイクは、送信機の電源が切れても受信機が機器の一覧・既定入力・`DeviceIsAlive` に残り、構成変更も通知されないまま全ゼロの音を渡し、やがてバッファが届かなくなることがあります。録音中は `InputSignalWatch`（VoxCore）が、RMS が `1e-7` 未満のバッファだけが2秒続いた状態（`digital_silence`）と、バッファが2秒届かない状態（`stalled`）を判定します。起点は録音中になった時刻で、`AudioLevelTracker` がバッファごとのレベルを渡します。状態が変わると診断ログに `input_signal state=` を書き、HUD のキーヒントの行に注記を出し、音が戻れば消します。マイクは自動で切り替えません。利用者が選んでいない機器で録音を始めないためです。A/D 変換の雑音が残る空気の無音とは見分けられますが、機器側のミュート・入力音量0・全ゼロを出すノイズゲートとは見分けられません。検出の遅れは状態が続いてから2秒と、HUD の更新間隔（約66ms）です。

## キー体系

録音の基本はトグル、挿入は終了時に一括（[ADR-004](../adr/004-toggle-recording-batch-insert.md)）。この 2 つから `Enter` で録音を終える必要がなくなり、
トグルキーが「開始」と「確定して挿入」を兼ねます。短い口述向けに、修飾キーを押している間だけ録音する方式を追加で選べます（[ADR-037](../adr/037-hold-to-talk-key.md)）。

| キー | 動作 | 備考 |
|---|---|---|
| `⌘⇧Space`（既定。`--toggle-key` と設定画面で変更可） | 開始 / **確定して挿入** | グローバル。M1 の実測で環境によって別のショートカットに先取りされたため、変更可能にした |
| 設定したキー（設定「押している間だけ録音」。既定は使わない。修飾キー 1 つか組み合わせ。[ADR-039](../adr/039-hold-to-talk-any-shortcut.md)） | 押し続けて開始 / 離して**確定して挿入** | グローバル。修飾キー 1 つは 300ms 押し続け、その間にほかの入力が無いときだけ開始し、出来事は飲まない。組み合わせは押した時点で開始し、離すまでそのキーを飲む |
| `esc` | 破棄して閉じる | 挿入しない |
| `⌘V` `⌘C` `⌘X` `⌘A` `⌘Z` `⌘⇧Z` | HUD の本文を編集 | HUD が key の間だけ。Edit メニューを通さず HUD の first responder へ直接送る（`HudEditCommand`） |
| `⌃Z` | 直前に確定した音声 1 区間を取り消す | HUD の本文にフォーカスがあり、淡色がないときだけ |
| `⌘⇧E` | 全文表示と折りたたみを切り替える | 上段のクリックと同じ `HudModel.toggleExpanded()` を使う |

どちらも IME 変換中とキーリピートでは実行しない。`⌃Z` はキー等価と本文の `keyDown` の両方で受け付ける。グローバルな録音操作には登録しない。

### HUDの移動と再表示

上段と背景の余白は `WindowDragGesture` で移動する。上段のクリックは展開・折りたたみに使い、ドラッグとは排他的に判定する。本文とボタンはそれぞれの操作を受け取る。移動のためにアプリを activate しない。

録音開始時に設定 `remember_hud_position` を読む。既定は `true`。オンでドラッグした場合、HUD を閉じるときの左下座標を UserDefaults の `voxHudOrigin` に保存する。オフの間は保存済み座標を更新しない。

初回表示は現在の画面を使い、保存位置が無い場合と設定がオフの場合は可視領域の中央下部、下端から24ポイントに置く。表示中の展開・折りたたみ・本文伸長は、パネルがある画面と現在の左下座標を使う。いずれも `HudPlacement` がパネル全体を可視領域に収める。

### 直前の本文の貼り付けと再認識

`SpeechLane` は保存設定とは独立に、録音中に認識器へ渡すバッファから `ReplayAudio` に 16 kHz・モノラル・Int16 の PCM を蓄積する。変換失敗または 1,920,000 バイト超過でその回の音声全体を破棄する。通常確定では追加の認識やファイル操作を行わず、`InsertionCoordinator` が編集と添付の完了を待って貼り付けに使った本文を返す。`VoxController` は空でない本文と使用モデル、取得できた音声を `LastRecording` として 1 件だけ保持する。

メニューの「直前の本文を貼り付け」は本文がある場合、「直前の録音を別モデルで再認識」は音声もある場合に表示する。権限確認中以外の待機時に限り、`captureMenuTarget()` で固定したアプリの入力欄を操作開始時に取得する。処理中は `.finishing` とし、`InsertionCoordinator` と `Injector` が貼り付け先を再確認する。どちらも Enter を送らず、貼り付け不可時はクリップボードに本文を残す。

再認識は直前のモデルを候補から除外し、マイクを開かずに同じ認識器を使う。Haas と Cohere は最大 12 秒の窓で順次処理し、Apple は要求形式に変換して給餌と確定を別タスクで実行する。確定区間ごとに `CommittedText.clean` で操作時の辞書・フィラー除去設定と文末判定を適用する。空白以外の結果を得た場合だけ、音声を維持して本文とモデルを更新する。待機時に `SettingsCoordinator` が設定済みのモデルへ戻す。

### 破棄した本文の復元

`VoxController` は破棄を受け付けた時点で HUD の `head + tentative + tail` を `DiscardedTranscript` に渡す。空白・改行以外の文字があるときだけ、表示されていた全文で前の 1 件を置き換える。録音の終了処理を待たずに取得し、元の録音の履歴・計測・録音ファイルは残さない。

退避本文がある間だけ、メニューバーにコピーと録音再開の項目を表示する。コピーは共有クリップボードに文字列を置く。再開は権限確認中以外の待機時に限り、`captureMenuTarget()` で固定したアプリを通常の録音開始処理に渡す。HUD の `head` を退避本文で初期化し、カーソルを UTF-16 で数えた末尾に置く。コピー・再開・確定は退避本文を消費しない。

### 押している間だけ録音（[ADR-037](../adr/037-hold-to-talk-key.md)、[ADR-039](../adr/039-hold-to-talk-any-shortcut.md)）

`hold_key` は `HoldShortcut`（VoxCore）に解釈する。修飾キー名なら `.modifier(HoldKey)`、それ以外は録音キーと同じ規則の組み合わせ `.chord(HotkeyBinding)`。録音キーと同じ組み合わせは `AppSettings.resolved` が、`Esc` を含む組み合わせは `HoldShortcut.parse` が弾く。

組み合わせは keyDown が一致した時点で `.holdBegan` を出し、そのキーの keyDown・キーリピート・keyUp を飲む。keyUp の後、組み合わせの修飾キーと `fn` もすべて離した時点で `.holdEnded` を出す。離したかはハードウェアの修飾キーの状態（`CGEventSource.flagsState(.hidSystemState)`、貼り付け後の Enter と同じ基準）で見る（⌃・⇧・⌥ を押したまま確定すると貼り付けが修飾キーの解放待ちで打ち切られ、⌘・`fn` を押したままだと貼り付け後の Enter が見送られる）。新しい長押しで録音が始まったら、前の長押しの解放では確定しない。修飾キーを先に離しても、設定画面が前に出ても、keyUp までは同じキーの keyDown を飲み続ける。keyUp の後（修飾キーの解放待ち）の同じキーの押下は、同じ組み合わせなら押し続けとみなし、それ以外はほかのショートカットに渡す。押下を受けた組み合わせを覚え、押している間は別の組み合わせで上書きしない。キーリピートからは追跡を始めない。待機中でないときの押下も飲むだけで何も起こさない。Vox 自身が送る `⌘V`・Return は送信元の `userData`（`Injector.syntheticEventUserData`）で見分け、判定に回さない。event tap の再有効化では `CGEventSource.keyState` でキーが離されていないかを確かめる。押している間の `Esc` は、組み合わせの修飾を除いて照合し直す。

以下は修飾キー 1 つの場合。

`HotkeyMonitor` は keyDown に加えて flagsChanged を受け、設定したキー（`HoldKey`、VoxCore）の押下と解放を見る。
押下の長さと組み合わせの判定は `HoldGesture`（VoxCore）が持ち、押下から閾値を過ぎたときに `.holdBegan`、離したときに `.holdEnded` を出す。
閾値の前に keyDown・特殊キー（音量・明るさなど、NX_SYSDEFINED の NX_SUBTYPE_AUX_CONTROL_BUTTONS）・別の修飾キーの変化、またはマウスの押下・スクロール（指を離した後の慣性スクロールと、移動量のない終了の通知は除く）・拡大縮小（`NSEvent` の global / local monitor。tap に入れずクリックの配送を待たせない。押下より前に起きたクリックの遅れた通知では捨てない）が来たら判定をやめる。押下時と閾値の時点でマウスボタンが押されていれば（`NSEvent.pressedMouseButtons`）ドラッグ中とみなして始めない。右⌘・右⌥・左⌃・右⌃は反対側の同じ修飾キーが押されていても組み合わせとみなす。

`VoxController` は待機中の `.holdBegan` だけで録音を始め、その回に `finishesOnRelease` を立てる。`.holdEnded` は、離した時刻がマイクの聞き始め（`listeningSince`）以降ならトグルの確定と同じ経路に入り、それより前なら `Esc` と同じく取り消す（本文は空）。出来事の処理順ではなく時刻で決め、押下・解放の時刻は処理した時刻ではなく出来事の時刻（`NSEvent.timestamp`、`systemUptime` と同じ基準）を使う。`HotkeyMonitor.stop()`、event tap の再有効化、`hold_key` の変更は、開始前の判定待ちを捨てる。開始済みの回は元のキーで離せる。長押しキー以外の修飾キーの出来事でも長押しキーが離されていないかを確かめ、認証画面などで解放だけが届かなかった回を終える。
トグルで始めた回には長押しの解放を効かせない。押下は待機中で設定画面が前にないときだけ受け付け、閾値の時点でも同じ条件を確かめる。解放は設定画面の表示中も受け取る。
押下を受けたキーを `HotkeyMonitor` が覚え、離したことはそのキーで判定する。開始時の設定の読み直しで `hold_key` が変わっても、その回は元のキーを離せば確定する。event tap が止まって再有効化したときは、実際の修飾キーの状態（`CGEventSource.flagsState`）で離したかを確かめ直す。
照合はまず押下中の修飾を含めて行う（右⌘を `⌘⇧Space` の⌘として使える）。長押しで始めた録音の間に何にも一致しなかった `Esc` だけ、そのキー自身の修飾を除いて照合し直し、破棄に一致したときだけ採る（`HoldKey.strippingOwnModifier`）。右⌘・右⌥を押したままでも破棄でき、`ctrl+escape` などのトグルは設定外の組み合わせで発火しない。

### ほかのアプリからの操作（[ADR-022](../adr/022-external-record-control-url.md)）

設定「ほかのアプリからの操作を許可」（`external_control_enabled`、既定オフ）がオンの時だけ、`vox://record/start` / `finish` / `toggle` の URL で録音を操作できる。
`start` / `toggle` の開始側は `target=<bundle identifier>`（貼り先）と `finish_after_silence_ms=<800〜10000>`（発話の後に黙ったら確定）を受ける。
URL の解釈は `ExternalCommand`、無音での確定と、話さない時の中止（ADR-023、`cancel_if_no_speech_ms`）は `HandsFreePolicy`（どちらも VoxCore）。確定の後は録音キーで確定した時と同じ経路を通る。
本文を URL で渡す口・受け取る口は無い。

HUD の歯車と `--settings` から設定画面を開けます。録音キーと長押しのキーを保存でき、優先順位は
**起動引数 → 保存設定 → 既定値**。録音中の変更は終了後に反映します。キーの照合値を既存の event tap 上で更新するため、保存のたびの再登録は行いません。

設定画面が key window の間はホットキーの処理を止め、キー登録操作を録音・確定として扱いません。確定・貼り付け中の設定表示要求は待機し、idle に戻ったら開きます。閉じた際は起動準備中・録音中の HUD に入力フォーカスを戻します。`--no-edit-mode` では HUD を key にしません。非アクティブパネルでの実際のフォーカス配送は利用者の実機確認を要します。

HUD の展開時の高さは、本文と同じ書体の TextKit で測り、画面の可視領域の半分を上限にする。
高さの計測は上限の次の 1 行までに留め、長い本文の画面外の行をすべてレイアウトしない。本文そのものは切り詰めない。

## 実装上の落とし穴（M0 で踏んだもの。本実装で再発する）

- HaasとCohereの取得済みファイルは、SHA256の検証結果をそのアプリの起動中だけ再利用する。デバイス・inode・サイズ・更新時刻・変更時刻が一致する通常ファイルに限り、変化した場合は検証し直す。検証の前後でも状態を照合し、検証中の差し替えを成功にしない。起動時の先読みは保存済みファイルの検証とモデル読み込みを行い、ダウンロードとマイクの起動は行わない。未取得・検証失敗の場合は録音開始時の通常の準備に任せる。
- HaasとCohereの先読みと録音開始は同じ読み込みを待つ。先読み中の進捗だけを録音準備へ渡し、完了後の開始ではモデル準備を表示しない。設定変更は録音終了後に反映し、待機処理を直列化する。終了後は先読みを起動しない。確定・破棄では音声・本文・VAD区間を消す。推論中の破棄でワーカーを停止した場合は、アイドルに戻ってから取得済みモデルを先読みし直す。
- 録音準備の進捗は`SpeechPreparationStage`で通知し、認識世代が変わった通知は捨てる。HUDは確認・取得・読み込み・録音開始を区別し、準備中は録音の赤い点や波形を出さない。読み込み済みワーカーの再利用ではモデル準備の通知を出さない。

- speech.cpp v0.10.0はCPU指定でもGPUを列挙し、VADだけで不要なMetalシェーダーを準備する。VADのモデル読み込み中だけ、ロック内で`GGML_METAL_DEVICES=0`を指定する。成否にかかわらず元の環境へ戻してから、認識ワーカーを起動する。撤去条件と検査は`HaasVAD.loadOnCPU`に記す。

- AVAudioEngine が組み上げた入力 Audio Unit の CurrentDevice や EnableIO を後から書き換えない。engine が構成変更を通知して録音が止まる。機器を選ぶ録音は Vox が作る AUHAL で、初期化前に設定する。VoiceProcessingIO の CurrentDevice は入力が element 1、通常の AUHAL は element 0。engine が所有する Audio Unit を独自に初期化・終了しない。
- AUHAL の入力コールバックは IO スレッドで呼ばれる。MainActor の型の中で作らず、`HALInputCapture` のような非隔離の型に置く。
- **`AVAudioEngine` の tap クロージャを `@MainActor` の関数内に直書きすると main actor 隔離を継承し、
  オーディオスレッドで `dispatch_assert_queue` により SIGTRAP する**（Swift 6 言語モード）。
  `nonisolated static func makeTapBlock(...) -> AVAudioNodeTapBlock` の中で作って渡す形にすること
  （`Sources/VoxM0LiveProbe/main.swift` が実例）
- Apple `SpeechTranscriber` は `reportingOptions` に `.fastResults` がないと、ファイル給餌では finalize まで
  結果を出さない（[ADR-007](../adr/007-latency-measurement-method.md)）
- `.fastResults` は確定の精度を落とす（実発話 40 本で CER 1.0% → 2.3%）。ただし `.fastResults` なしの認識器を同じ analyzer に足した v1.3.1 では、
  表示用の初出が約 12 秒まで遅れる例を観測した。合成音声の実時間給餌でも再現する。Apple 内部の待ち合わせ方は未確認。
  Apple 選択時は `.volatileResults` / `.fastResults` の認識器 1 つを使い、生成は `AppleSpeechRecognizer.makeRecognizer` に集約する。
  構成変更時は CER・終了後の確定時間に加え、給餌中の初出と最大空白を検査する（[開発手順](../development.md#音声認識の逐次出力の検査)）。
  別 analyzer を使った以前の実験も結果が崩れたが、一般的な制約かは未確認（[ADR-031](../adr/031-body-transcriber-without-fast-results.md)、廃止）
- `AVAudioFile` は analyzer の `commonFormat` / `isInterleaved` で開くこと。既定の processingFormat で開くと
  結果が空になる。`AVAudioFile.length` は実データより多く報告されることがある（[ADR-007](../adr/007-latency-measurement-method.md)「測定の前提条件」）
- `finalize` を給餌と同じタスクから呼ぶと自己デッドロックする（[ADR-007](../adr/007-latency-measurement-method.md)）
- **多チャンネルの入力デバイスでは `AVAudioConverter` が先頭チャンネルしか使わない（仮説。未証明）。** 「外部マイク」が 48kHz/3ch のとき
  認識が 1 文字しか出ず、1ch のときは正常だった。先頭チャンネルが無音なら analyzer に無音が渡り、波形メーター（全チャンネル平均）だけが
  反応する説明になる。変換前に全チャンネル平均でモノラル化する（`BufferConverter.downmixToMono`）。
  **注意**: 当初「peak=0.0000 で無音を確認」と記録したが、これは診断コードが Int16 形式を読めず 0 を出していた誤診。証拠としては無効
- **analyzer の音声形式は Int16 のことがある**（`bestAvailableAudioFormat` が `common_format=3` を返した）。`floatChannelData` 前提のコードは nil を掴む
- **main queue を溢れさせると CGEventTap がタイムアウトで停止し、ホットキーが効かなくなる。** 波形更新（毎秒 15 回）の `updateNSView` で
  `DispatchQueue.main.async` を積んだら発生した。UI 更新は同期・回数制限で行う
- `.nonactivatingPanel` の `makeKey()` は約 1.2 秒後に key を失う挙動が観測されている。
  2026-09-24 の実機ログでは HUD が 25 秒間 key を保持した（`hud_key state=resigned since_key_ms=25099`）。再現しない場合がある
  HUD を常時 key にする設計（R14）では `show()` で取り直しているが、維持されるかは実機確認が要る

## 認識結果と HUD 本文の同期

現在は認識レーンの `committed` / `tentative` を HUD の `TranscriptBuffer` に反映します。
HUD 本文は **`head + tentative + tail`** の 3 区画。
`head`は未確定音声より前の確定本文、`tail`はその後ろの確定本文と手入力。
新しい認識区間はカーソル位置で確定本文を前後に分け、間に`tentative`を置く。音声確定時は`head`へ追記して`tentative`を空にし、`tail`を残す。更新中は挿入位置を固定し、カーソル移動は次の区間に反映する（[ADR-033](../adr/033-speech-insertion-at-caret.md)）。
編集位置は全文の UTF-16 オフセットで管理し、`tentative` 内部は直接編集しない。

`TranscriptBuffer` は淡色を除いた `head + tail` 上で、空でない確定差分の UTF-16 範囲を確定順に保持する。手入力で区間の前が変化したら範囲を移動し、区間の後ろの編集では維持する。区間内に別の音声を挿入した場合は内側から順に取り消せる。内部の手編集や範囲をまたぐ置換では、その区間とそれ以前の履歴を無効化する。手入力の濁点が音声の文字と結合した場合も、文字を分割する取り消しは実行しない。IME の置換位置を復元できない場合や本文の再構築時にも履歴を破棄する。`⌃Z` は本文ビューの削除経路を通り、削除位置にカーソルを置く。認識器の確定原文は変更しない。

モデルはカーソル位置を保持し、ビューは共通の前後を残した差分だけを置換する。IME変換中は音声更新を保留し、変換結果を反映してから順に適用する。隣接する未確定結果の更新は最新の1つにまとめる。
通常の認識更新はモデルからビューへ同期的に反映する。SwiftUIの再描画待ちの間に打った文字で、未描画の音声を上書きしないためである。録音の確定前にIMEを確定し、保留した更新も本文へ反映する。

Apple の音声確定は `SpeechTranscriber` が `isFinal` を返した時に起きる。Apple の自発的な区切りは 11〜25 秒間隔なので、本体も区切る（[ADR-020](../adr/020-pause-triggered-segment-commit.md)）。
Appleでは発話の後に無音が 700 ms 続き、前回の区切りから 1,500 ms 以上経ち、未確定の本文があれば、`SpeechLane.finalizeSegment()` で給餌済みの位置まで確定する。
無音はノイズ床 × 4（発話開始と同じしきい値）を下回った状態。判定は VoxCore の `PauseCommitPolicy` が持ち、締めが走っている間は判定しない。

HaasとCohereは途中結果が空の間と、Silero VADの発話終端が判定済み音声の末尾より前にある間は、200ms間隔で新着音声を確認する。文字の表示中で発話が継続・再開した場合は500ms間隔とする。推論中に届いた未判定の音声は無音時間に含めない。通常は処理の開始時刻を起点とし、処理時間が次の更新周期以上なら完了時刻からその周期を待つ。推論中に次の要求は積まない。

途中結果は淡色で表示し、無音・終了で確定する。連続発話が12秒に達したら直前2秒の静かな位置を選ぶが、すでに表示した音声より前へ境界を戻さない。途中で打った文字との順序を保つためである。終了時は次の更新周期を待たない。推論とパイプ待ちは MainActor の外で行う。HaasWorker内のストリーミングVADが新着音声を判定し、発話区間が増えない間は認識とHUD更新を止める。文中の間は残す。発話の終端はSileroから取得し、その終端から700ms以上の無音を認識更新時に検出すると確定する。初期のRMSノイズ床に声が混ざり発話時刻が取れない場合も、ワーカーの確定はRMSを待たない。判定までの遅れは次の更新までの待ち時間と推論時間による。保存はVADの前で行う。無発話の窓から空の確定イベントをHUDへ送らない。文末として区切った無音・終了の確定には`completesSentence`を付け、句読点補完へ渡す。12秒上限の区切りには付けず、節の途中を文末扱いしない。

## テキスト挿入

クリップボード + 合成 Cmd+V に業界が収束しています。ただし**クリップボード復元のタイミングが共通の地雷**で、
各実装の待ち時間が VoiceInk 0.25s / Whispering 0.1s / OpenWhispr 0.45s / Hex 0.5s / OpenSuperWhisper **1.5s**
とばらけています。OpenSuperWhisper は「ブラウザや Electron は post 後かなり経ってから Cmd+V を処理する」と
コメントを残しています。

最良の解は **Handy の promise pasteboard 方式**です（[ADR-009](../adr/009-text-insertion-promise-pasteboard.md)）。固定 sleep を廃せます。

1. `declareTypes:owner:` でデータではなく **promise** を置く
2. `pasteboard:provideDataForType:` コールバックを「消費者が実際に読んだ受領証」として使う
3. 受領証が途絶えてから `changeCount` ガード付きで元クリップボードを復元。設定「確定した本文をクリップボードに残す」（`keep_text_on_clipboard`、既定オン）の回は、復元の代わりに同じ時点・同じ条件で本文を印なしの実データに置き直す（[ADR-027](../adr/027-keep-text-on-clipboard.md)）

Cmd+V のキーイベントを作成してから本文の promise を置く。元のクリップボードの全形式を退避するのは復元する回だけで、
本文を残す回は以前のデータを読み出さない。イベントを作れなかった回はクリップボードを変更しない。

V のキーコードは `TISCopyCurrentKeyboardLayoutInputSource` と `UCKeyTranslate` で解決する。貼り付け中は `org.nspasteboard.ConcealedType` を付け、本文を残す場合は実データに置き換えるときに外す。

### 確定の後の表示と自動 Enter

- 確定の段階（締め・貼り付け・自動 Enter）では、結果にかかわらず HUD を文言なしで閉じる（[ADR-024](../adr/024-no-notice-after-commit.md)）。理由は診断ログ（`error`、`auto_enter result=`）と履歴・計測に残し、貼り付けられなかった本文はクリップボードに残す
- 文言を出すのは確定の前に録音が終わった時だけ（マイクの権限、開始の失敗、録音中の入力デバイス変化で本文が空だった時）
- 自動 Enter は、入力欄を読み返して「元の内容 + 貼った本文」と一致した時にすぐ送る（ADR-014）。読み返せない時と、読めても一致しない時は、設定「ターミナルでもEnterを押す」（`auto_enter_unverified`）がオンの時だけ、貼り付けから 0.5 秒待って同じアプリ・ウィンドウなら送る。読めることで、読めない入力欄より送られにくくしない（[ADR-035](../adr/035-readback-never-lowers-auto-enter.md)）
- ターミナル（Terminal.app、Ghostty、cmux、iTerm2、Warp）は、画面を読めても読み返しに使わず、読み返せないアプリとして扱う（[ADR-025](../adr/025-terminals-never-read-back.md)。判定は `AutoEnterGate.readsBack`）
