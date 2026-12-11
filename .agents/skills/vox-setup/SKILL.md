---
name: vox-setup
description: >
  vox（macOS 日本語音声入力 HUD）のインストール・設定変更・ショートカット変更・
  トラブルシュートを頼まれたときに使う。ビルドと配置、settings.json の全フィールド、
  ショートカットの表記、権限、データの保存先とリセット方法を網羅している。
---

# vox セットアップ・運用スキル

## 担当範囲

この skill が持つ: 手元の導入・更新、権限、`settings.json`、ショートカット、起動引数、リセット、トラブルの切り分け。
渡す: Release を作る・タグを打つ・dmg を配る作業は `vox-release`。挙動を変える実装は本 skill の範囲外（設定の意味を説明するだけ）。

## 事前条件

- `just bundle` / `just install` は `nix develop` の中で実行する（`just` と SwiftLint は devShell にある）
- 更新の前に Vox を終了している（`just install` は起動中なら中断する）

## プロジェクト概要

- **スタック**: Swift 6.2 / SwiftPM、AppKit + SwiftUI、macOS 26 以上・Apple Silicon
- **役割**: 話した内容をローカルの Haas Q4（既定）、Cohere Transcribe 2.0の2B Q4・Nano Q4、Apple `SpeechTranscriber` で認識し、HUD で編集して元のアプリへ貼り付ける
- **構成**: `Sources/Vox`（本体）、`Sources/VoxCore`（UI 非依存の判定）、`Sources/VoxSettingsSupport`（設定画面と保存）
- エージェントは Vox 本体を起動しない（`AGENTS.md`）。確認は利用者が行う

HUDの確定本文を途中から編集したあとは、新しい音声もカーソル位置に入る（ADR-033）。表示中の淡色の挿入位置は固定し、カーソル移動は確定後の次の音声に反映する。後ろの本文・手入力・パスは残す。IME変換中の認識結果とパス挿入は、変換結果を反映してから順に適用する。設定項目・ショートカットの追加はない。

## インストール・更新

```sh
just bundle      # dist/Vox-<VERSION>.app と .dmg を作る（署名は下記）
just install     # /Applications/Vox.app に配置し quarantine を外す
```

更新時は先に Vox を終了する（Dock またはメニューバー →「Voxを終了」）。`just uninstall` で `/Applications/Vox.app` を消す。

### 署名と権限の関係

macOS はコード署名の要件でアプリの同一性を判定する。署名 identity が変わるとアクセシビリティ・入力監視の許可が無効になる。

| 署名 | 条件 | 更新後の権限 |
|---|---|---|
| Apple Development（固定） | `~/.config/vox/development-signing-identity` に証明書の SHA-1 fingerprint を置く | 引き継げる |
| Developer ID | 環境変数 `VOX_SIGNING_IDENTITY` | 引き継げる（公開配布用） |
| ad-hoc | どちらもない | **毎回許可し直し** |

Apple DevelopmentとDeveloper IDは、アプリと同梱ライブラリを同じ証明書で署名し、Hardened Runtimeを維持する。Team IDのないアドホック署名では、両方を`--options 0`で署名して元のHardened Runtimeフラグも消す。全モード共通のentitlementにライブラリ検証の例外を加えない。「音声認識のファイルを検証できませんでした」は、SHA256の不一致だけでなく、署名による同梱ライブラリの読み込み拒否でも出る。アドホック版では署名修正を含む配布物へ更新する。

## 初回の権限

`Vox.app` を開くとセットアップ画面が出て、マイク → アクセシビリティ → 入力監視の順に許可する。反映されないときは「状態を再確認」。
macOS が再起動を求めたら Vox を終了して開き直す。ソースから直接起動した場合（`swift run Vox`）は起動元ターミナルに同じ権限が要る。

## 設定ファイル

```
~/Library/Application Support/vox/settings.json   ← 設定（0600）
~/Library/Application Support/vox/history.jsonl   ← 確定本文の履歴（0600）
~/Library/Application Support/vox/folders.json   ← 最近使った検索フォルダ（0600、最大 20 件）
~/Library/Application Support/vox/attachments/     ← HUD に貼った画像（0600。起動時に7日・合計500MiBで回収）
~/Library/Application Support/vox/dictionary.tsv  ← 辞書（0600、任意。無ければ置換しない）
```

### settings.json フィールド一覧（`Sources/VoxCore/HotkeySettings.swift`）

欠けたフィールドは既定値で補う。壊れている場合は原本を残したまま既定値で起動し、設定画面にエラーを出す。

| フィールド | 型 | 既定値 | 意味 |
|---|---|---|---|
| `schema_version` | int | `1` | 形式の版。新しい版のファイルは古い vox で開けない |
| `toggle_key` | string \| null | `null`（= `cmd+shift+space`） | 録音開始／確定して貼り付け |
| `palette_key` | string \| null | `null`（= `ctrl+p`） | ファイル検索パレット |
| `hold_key` | string \| 無し | 無し（= 使わない） | 押している間だけ録音し、離すと確定するキー。修飾キー名（`fn` / `left_cmd` / `right_cmd` / `left_opt` / `right_opt` / `left_ctrl` / `right_ctrl` / `left_shift` / `right_shift`）か、録音キーと同じ表記の組み合わせ（`opt+space`、`f8` など）。修飾キーは 0.3 秒押し続け、その間にほかの入力が無いときだけ開始。組み合わせは押した時点で開始し、Vox 専用になる。録音キー・ファイル検索キーと同じ組み合わせは不可（ADR-037 / 038 / 039）。設定画面「押している間だけ録音」 |
| `auto_enter_enabled` | bool | `false` | 貼り付け後に Enter を送る |
| `auto_enter_unverified` | bool | `false` | ターミナルなど、入力欄を読み返せないアプリと、読み返せても一致しないアプリ（T3 Code など）でも Enter を送る。貼り付け 0.5 秒後、同じアプリ・ウィンドウなら送る（ADR-035）。以前の「Enter の送り方」で「貼り付け後に送る」を選んでいた設定は、これをオンとして引き継ぐ |
| `voice_processing_enabled` | bool | `false` | Apple のエコー除去・ノイズ抑制（実験的。再生中の音楽が小さくなる場合がある） |
| `microphone_input` | object | `{"mode":"automatic"}` | Vox の入力選択。`automatic` は既定の入出力が Bluetooth 系・出力稼働中なら内蔵入力を優先し、なければ既定入力。`system_default` は常に準備時の既定入力。`device` は `uid` で機器を固定し、未接続なら開始エラー |
| `speech_engine` | string | `"haas"` | 音声認識。`haas` / `cohere-2b` / `cohere-nano` / `apple`。保存後の次の録音から反映（ADR-040） |
| `external_control_enabled` | bool | `false` | `vox://record/start` などの URL で、ほかのアプリから録音を操作できるようにする（ADR-022）。設定画面「連携」 |
| `recording_save_enabled` | bool | `false` | 確定した録音ごとに、認識に渡した音声（wav）と本文・計測（JSON）を `recordings/` に残す（ADR-026）。設定画面「デバッグ」 |
| `remember_hud_position` | bool | `true` | HUD をドラッグした位置に次回も表示する。オフの場合は毎回画面の中央下部に表示する。設定画面「録音画面」 |
| `keep_text_on_clipboard` | bool | `true` | 貼り付けた後も確定本文をクリップボードに残し、履歴のアプリにも記録させる。オフなら貼る前の中身に戻す（ADR-027）。設定画面「貼り付け」 |

マイクの指定は設定画面「使用するマイク」で保存する。個別指定の形式は `{"mode":"device","uid":"機器のUID"}`。UID は機器の再接続で変わりうる AudioDeviceID と区別し、診断ログには出さない。古い設定に `microphone_input` がなければ「自動」になる。macOS 全体の既定入力・既定出力は変更しない。録音中の設定変更は次の録音から反映する。

### 音声認識とモデルの取得

設定画面「マイク」の「音声認識」でモデルを選ぶ。`speech_engine` がない旧設定も Haas を使う。録音中の変更は次の録音から反映する。一般の録音保存の既定値はオフのままなので、比較用に音を残すときは「録音を保存する」もオンにする。

| 音声認識 | 設定値 `speech_engine` | 計測・録音JSONの `speech_model` | 初回に取得する認識モデル |
|---|---|---|---|
| Haas | `haas` | `haas-v1.0-dialogue-q4_k-speech.cpp-0.14.0` | 約352MB |
| Cohere Transcribe 2.0（2B） | `cohere-2b` | `cohere-2b-v2.0-q4_k-speech.cpp-0.14.0` | 約1.22GB |
| Cohere Transcribe 2.0 Nano（450M） | `cohere-nano` | `cohere-nano-v2.0-q4_k-speech.cpp-0.14.0` | 約267MB |
| Apple | `apple` | `apple-speechtranscriber-ja-JP` | macOSが日本語モデルを管理 |

HaasとCohereは実行ファイルspeech.cpp v0.14.0と約1.24MBのSilero VADを共有する。最初の録音時に不足分と選択中のQ4_Kだけを取得し、SHA256を検証する。旧版のHaas対話モデルとSilero VADは検証して再利用する。準備が終わるまでマイクを開かず、Escで中止できる。以後の認識はローカル。取得できなければ接続を確認するかAppleに切り替える。

HUDの準備表示は確認・ダウンロード・読み込み・録音開始を区別する。準備中は進行表示と「まだ録音していません」の説明を出し、Escのヒントは「中止」にする。モデル再利用時はモデル準備の通知を出さない。

HaasまたはCohere選択時は、ホットキーを有効にしたあとに取得済みモデルを先読みし、確定・通常の破棄・待機時間の経過では正常なワーカーを保持する（ADR-034）。待機中もモデル用のメモリを使う。モデル切替時は旧ワーカーの終了後に次のモデルを準備する。Appleへの切替時とVox終了時は解放する。先読みはダウンロードもマイクの起動も行わず、未取得・検証失敗なら録音開始時の通常の準備に任せる。先読み中の開始は同じ読み込みを待ち、その段階をHUDへ伝える。先読み完了後はモデル準備の通知を出さない。推論中の破棄でワーカーを停止した場合は、アイドルに戻ってから先読みし直す。録音ごとの音声・本文・VAD区間・用語は消す。

同じアプリの起動中は、ファイルの識別・サイズ・更新時刻・変更時刻が一致する場合だけSHA256検証を再利用する。再読み込み時にファイルが変わっていた場合と、アプリの再起動後は検証し直す。

HaasとCohereの無音対策は自動。Silero VADが発話と判定した最初から最後までを認識し、文中の間と前後160msを残す。閾値0.4・最小発話32ms・終端の無音320msは固定で、感度設定はない。判定用信号だけを8倍にし、認識・保存の音量は変えない。録音保存は無音を含む全体のまま。声に近い息・周囲の声は残る場合がある。

Haas選択時は、入力先のOrca / Zed / ターミナルから解決したフォルダに、15分以内のClaude / Codexセッションが1つだけあると、直近12発言から最大12語を確定時だけヒントに使う。並行セッションやログ形式不明では供給しない。追加学習・LLM・辞書への書き込み・外部送信はない。読み取り対象はClaudeのプロジェクトJSONLとCodexのstate索引・rolloutの末尾最大256KiB。索引は読み取り専用で開く。

HaasとCohereの淡色の確定はSileroの発話終端から700ms以上の無音を使う。無音は認識更新時に判定し、RMSのノイズ床とは独立する。各区間の更新間隔は途中結果が空の間は200ms、表示中は500ms。無音・終了の文末では言い切りの句点、明確な疑問語尾の疑問符、限られた接続表現の読点を補う。12秒上限とファイル検索の区切りでは句点を補わない。フィラーは確定時だけ処理し、読点なしの「えっと」類と境界付きの「えと」「エット」を除去する。短い返事・引用・「えーあい」を保護し、ためらいだけは戻さない。設定項目は追加しない。

Cohereには認識要求の `keywords` を送らない。確定後の `dictionary.tsv` の表記置換は全モデル共通。Haasの用語取得はモデル準備と並行する。録音開始時のフォルダ取得上限は1500ms、候補抽出は150ms。パレットの上限500msはそのまま。診断ログ`speech_vocabulary`はstatus / count / elapsed_msだけを出す。statusはready / no_terms / no_session / ambiguous / target_unavailable / unsupported / timeout。複数セッションではambiguous、対象フォルダを解決できない場合はtarget_unavailable。語や本文は出さない。

VADはCPUだけを初期化する。モデル読み込み中だけMetalの登録を止め、元の環境へ戻してから認識ワーカーを起動する。ライブラリとVADモデル単独のphysical footprint増分は約4MiBの実測で、Vox全体の使用量ではない。準備時間は診断ログの`haas_prepared`に記録する。`reused=false`は`assets_ms`（取得・検証）/ `vad_ms` / `worker_ms` / `total_ms`、再利用時は`reused=true total_ms`。遅延の切り分けは`vox-debug`の`summary`で`prepare_ms`も見る。

VAD用の `libspeech.4.dylib` は `.app/Contents/Frameworks/` に本体と同じ署名で同梱する。SwiftPMの直接実行ではモデルのフォルダからSHA256検証済みのライブラリを読む。ライブラリ検証を無効にするentitlementは足さない。

保存先は `~/Library/Application Support/vox/models/haas-v1-q4/`。対話モデルのファイル名は `Haas-616M-ja-v1.0-dialogue-Q4_K.gguf`。取得し直すときはVoxを終了して対象のファイルを退避する。録音は `recordings/` にモデルを問わず録音全体として残り、JSONの `speech_model` にモデル識別子を記録する。HaasとCohereの `segments` は音声窓の時刻を示す。録音の7日・500MiBの回収はモデルには適用しない。

### dictionary.tsv（`Sources/VoxCore/Transcript/DictionaryPass.swift`、ADR-019）

入れる語の候補は `vox-add-dictionary` の `suggest`（vox の履歴）と `sessions`（エージェントへの入力履歴の誤変換）で出せる。

設定画面の「辞書」の表（「認識される表記」「入れたい表記」）で追加・編集・削除でき、セルの確定ごとにこのファイルへ書く（ADR-021）。コメント行・空行・読み込めない行は表に出ず、表で編集しても元の位置に残る。「辞書ファイルを開く」で作ってエディタでも直せる。エディタで変えた後は「更新」を押してから表を触る（外で変わったファイルには書かず、読み直して知らせる）。

| 項目 | 内容 |
|---|---|
| 書式 | 1 行 = `認識される表記<TAB>入れたい表記`。`#` で始まる行と空行は無視。右辺が空なら削除 |
| 照合 | 表記の完全一致・最長一致。正規化（大小・全半角・読み）はしない。置換した結果は再走査しない |
| 適用 | 音声由来の確定本文だけ。フィラー除去より前。手入力と履歴の `raw_text` には掛からない |
| 上限 | 64KiB。超えると読み込まず、設定画面にエラーを出す |
| 反映 | 録音開始時に読む。保存した変更は次の録音から |
| 壊れた行 | その行だけ落として続行。設定画面が 1 始まりの行番号を出す |

### ショートカットの表記（`Sources/VoxCore/HotkeyBinding.swift`）

`+` 区切り。修飾は `cmd` / `command` / `⌘`、`shift` / `⇧`、`ctrl` / `control` / `⌃`、`opt` / `option` / `alt` / `⌥`。
⌘・⌃・⌥ のいずれかを含むか、`f1`〜`f12` 単独。録音とパレットに同じキーは不可。

### 既定のショートカット

| 操作 | 既定 |
|---|---|
| 録音開始／確定して貼り付け | `⌘⇧Space` |
| 押している間だけ録音、離して確定 | 使わない（`hold_key` で修飾キー 1 つか組み合わせを登録する。`fn` はシステム設定で🌐キーを「何もしない」に） |
| ファイル検索 | `⌃P`（HUD で `@` を入力しても開く） |
| 検索対象の候補を巡る | `⌘]`（パレット表示中。別 worktree → 最近使ったフォルダの順） |
| 設定を開く | `⌘,`（Vox にフォーカスがあるとき） |
| パレットを閉じる／本文を破棄 | `Esc`（フォルダ選択モードではファイル検索に戻る） |
| HUD の本文を編集 | `⌘V` / `⌘C` / `⌘X` / `⌘A` / `⌘Z` / `⌘⇧Z`（`⌘V` の画像は `attachments/` に保存してパスを挿入） |

HUDで`@`を打って開いた検索を`Esc`で閉じると、元の位置に通常の文字として`@`を戻す。選択範囲があれば置き換える。`⌃P`で開いた場合と、ファイルを選んで確定した場合は戻さない。

録音を誤って破棄したときは、メニューバーの「直前に破棄した本文をコピー」を使う。続けて録音する場合は貼り付け先を前面にして「直前に破棄した本文から録音を再開」を選ぶ。復旧項目は本文を退避したときだけ表示する。退避はメモリに 1 件で、空の録音を破棄しても保持し、Vox を終了すると消える。

### 優先順位

**起動引数（`--toggle-key`, `--palette-key`）→ settings.json → 既定値**。起動引数で固定したキーは、その起動中は設定画面で編集できない。

### 反映タイミング

| 変更方法 | 反映 |
|---|---|
| 設定画面（メニューバー「設定…」/ HUD の歯車 / `⌘,`）で保存 | 待機中なら即時、録音中なら次の録音から |
| `settings.json` を直接編集 | 次の起動、または設定画面の「再読み込み」 |

## 起動引数（`Sources/Vox/main.swift`）

| 引数 | 意味 |
|---|---|
| `--settings` | 録音を始めず設定画面だけ開く |
| `--toggle-key SPEC` / `--palette-key SPEC` | その起動中だけキーを固定 |
| `--repo PATH`（複数可） | 前面アプリ（Orca / Zed / ターミナル）から対象を決められないときの検索フォルダ |
| `--metrics PATH` / `--history PATH` | 計測・履歴の保存先 |
| `--print-history [N]` | 履歴の末尾 N 件（既定 10）を表示して終了 |
| `--log-text` | 診断ログに確定本文を出す（既定オフ） |
| `--no-filler-removal` / `--no-edit-mode` / `--no-sigil-trigger` | 各機能を無効化 |

## リセット

| 対象 | 操作 |
|---|---|
| 設定 | Vox を終了して `rm ~/Library/Application\ Support/vox/settings.json` |
| 履歴 | 同じく `history.jsonl` を削除 |
| 最近使った検索フォルダ | 同じく `folders.json` を削除（次の確定から溜まり直す）。常駐している索引も次の起動で空になる |
| 辞書 | 同じく `dictionary.tsv` を削除（または別名に移す）。次の録音から置換しなくなる |
| 権限 | システム設定 → プライバシーとセキュリティ → アクセシビリティ / 入力監視 で Vox を削除して追加し直す |

ログからの切り分け（直近の録音の読み取り、Issue の雛形）は `vox-debug`、辞書に入れる語の提案は `vox-add-dictionary`。

## よくあるトラブル

- **指定したマイクが見つからない**: 接続後に設定の「更新」を押すか、「使用するマイク」を選び直して保存する。別のマイクへ自動的には戻さない
- **音楽が途切れる**: 「使用するマイク」を内蔵・USBなどへ指定して保存する。「自動」の切替は既定の入出力が Bluetooth 系かつ出力稼働中の場合だけ。「通話向けの音声処理」はオフにする。診断ログの `audio_input` が選択した機器、`audio_input_verified device_id= route=input_only` が開始後の機器確認を示す。録音直後に `audio_configuration_changed` が出る場合は録音が打ち切られている
- **貼り付けが起きない**: メニューバー「診断ログを開く…」で `error` を見る。意味は `docs/development.md` の表。`input_target_changed_*` は確定時に前面アプリが変わっている
- **Enter が省略される**: 修飾キーが押されたまま、入力先の変更、クリップボード競合で省略する。入力欄を読み返せないアプリ（ターミナル系）では `auto_enter_unverified` をオンにしないと送らない。HUD には理由を出さない（ADR-024）。診断ログの `auto_enter result=` を見る。`unverifiable` は読み返せないアプリ（Zed、ターミナル系。ターミナルは画面を読めても読み返さない: ADR-025）で `auto_enter_unverified` がオフ、`timedOut` は読み返せるアプリで、貼った本文が 1.5 秒以内に入力欄の内容と一致しなかった（アプリが本文を整形した、反映が遅い）。`auto_enter_unverified` をオンにすると、一致しなくても貼り付け 0.5 秒後に送る（`postedUnverified`。ADR-035）
- **辞書が効かない**: 設定の「辞書」で「更新」を押し、件数と行番号を見る。行番号が出ていればその行の区切りがタブでない。0 件のときは、まだ例が `#` のままか、全行がコメントか、区切りがタブでないかをファイルで確かめる。件数が合っていて効かないときは、置き換える表記が認識結果と 1 文字でも違う（履歴の `raw_text` と突き合わせる）か、認識が語の途中で区切られている。表計算アプリで保存し直すと形式が変わる
- **更新したら権限が消えた**: 署名 identity の変更。上の「署名と権限の関係」
- **ファイル検索の対象が違う**: 対象は録音開始時の前面アプリから決まる。Orca はアクティブなローカル worktree、Zed は最前面ウィンドウのプロジェクト（`~/Library/Application Support/Zed/db/0-<channel>/db.sqlite` を読み取り専用で読む）、ターミナル（Terminal.app / Ghostty / cmux / iTerm2 / Warp）は直前に出力があったタブの `cwd` のリポジトリ。裏のタブで出力が流れていると、そのタブが選ばれることがある。どれでもなければ `--repo` → 最近使ったフォルダ → カレントディレクトリで、ヘッダが「対象を特定できず」の表示になる。その場で変えるなら候補行の最近使ったフォルダ、またはヘッダのパスをクリックして「フォルダを選ぶ」。切り替えはその録音のあいだだけ有効で、固定はできない
- **対応していないターミナルがある**: 対応表は `PaletteTargetAdapter`（`Sources/VoxCore/Palette/PaletteTarget.swift`）の 1 か所。bundle identifier（`osascript -e 'id of app "<名前>"'` で確認）を `.terminal` として足す
- **最近使ったフォルダが出ない**: 記録はパレットからファイルを確定した回だけ。消えたフォルダは読み込みで落とす。溜まり直すには `folders.json` を消す
- **パレットの候補が古い／出るのが遅い**: 起動時に `folders.json` の Git 管理下フォルダ（新しい順に最大 20 件）の索引を常駐させ、FSEvents の通知（latency 0.5 秒でまとめて届く）で更新する。診断ログの `index_resident` が常駐した件数、`index_rebuilt` が読み直し（`scope=changes` は `git status` だけ、`scope=tracked` は `git ls-files` も）、`index_evicted` は上限（20 件 × 20,000 件）を超えて捨てたフォルダ、`index_watch_failed` は監視を始められず常駐させなかったフォルダ。捨てられたフォルダは開くたびの読み込みに戻る。Git 管理外のフォルダは常駐しない
- **メニューが見つからない**: `Vox.app` をもう一度開くとセットアップ画面が出る。ウィンドウを閉じても常駐は続く
- **HUD で `⌘V` を押すと前面アプリに貼られる**: HUD が key を失っている（別のアプリをクリックした後など）。HUD をクリックすると戻る。診断ログの `hud_key state=resigned since_key_ms=` が key を失った時刻と、key になってからの時間。`hud_key_equivalent` が出ていれば ⌘ キーは HUD に届いている
- **URL で録音が始まらない**: 診断ログの `external_command kind=… accepted=false reason=…`。`disabled` は設定「ほかのアプリからの操作を許可」がオフ、`state_recording` などは録音の状態が合わない、`target_not_running` は `target=` のアプリが起動していない、`invalid_silence` / `invalid_target` / `unexpected_query` / `unknown_command` は URL の形が違う、`not_ready` は Vox の起動処理中。無音で確定した回は `silence_finish`、誰も話さずにやめた回は `no_speech_cancel` が出る（`cancel_if_no_speech_ms`、効果音 Bottle）。`invalid_no_speech` はその値が 3000〜120000 の外

## 開発コマンド早見表

| コマンド | 内容 |
|---|---|
| `just build` | release ビルド（起動しない） |
| `just test` | 回帰検査 |
| `just lint` | SwiftLint・ShellCheck・Python 構文 |
| `just check` | 秘密検査 + lint + フックの隔離検査 |
| `just verify` | check + build + test |
| `just bundle` / `just install` | .app / .dmg 生成と配置 |
| `swift run vox-doc-images` | README 用画像を合成データで再生成 |

## やらないこと

- Vox 本体を起動しない。権限ダイアログ、録音、貼り付けの確認は利用者が行う
- `settings.json` を利用者に断りなく書き換えない。値の意味を示し、利用者が編集するか設定画面で保存する
- システム設定の権限を script で操作しない（`tccutil` を含む）。手順を案内するだけ
