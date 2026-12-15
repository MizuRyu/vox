# 開発手順

コマンドはリポジトリのルートで実行します。

最終確認日: 2026-12-14

## 環境

- macOS 26 以降・Apple Silicon
- システムの Swift 6.2 以上（`Package.swift` の tools version は 6.2）
- 任意で `nix develop`：Python の評価環境、FFmpeg、just、Gitleaks、Semgrep、Lefthook、SwiftLint、ShellCheck などを用意する

Swift と Apple の SDK は Nix で管理しません。devShell でも `xcode-select` で選択した Xcode の SDK と Apple の `xcrun` を使います。`Tests/Tooling/nix-sdk-check.sh` で SDK 選択と manifest を検査できます。`.xcodeproj` も作りません（[ADR-006](adr/006-swiftpm-only-nix-devshell.md)）。本体の `Package.swift` は外部依存を持ちません。FluidAudio 0.15.0 に依存するのは M0 の比較ハーネスだけで、`benchmarks/Package.resolved` で固定しています。本体の認識は既定でHaas Q4、設定でCohere 2B Q4・Nano Q4・Apple を使います。HaasとCohereの固定版ワーカーと認識・VADの重みは初回に取得します（ADR-032）。VAD用のspeech.cppライブラリはビルド時に固定アーカイブ・SHA256で取得し、アプリと同じ署名で同梱します。`scripts/prepare-speech-library.swift`は検証済みファイルを`.build/speech-runtime/`にキャッシュします。`--binary`を使う診断用bundleは`--speech-library PATH`でライブラリを指定でき、Developer ID公開用の検証済みビルドには使えません。

```sh
nix develop
just setup
just verify
```

`just setup` は現在の checkout に Lefthook を設置します。別の `core.hooksPath` や管理外の既存フックがある場合は上書きせず停止します。Lefthook 標準 launcher のツール欠落時の成功終了を避けるため、Lefthook を直接呼ぶフックを設置します。Lefthook がなければコミットを止めます。更新時も `just setup` を使ってください。

初回コミット前は flake が未追跡のため `nix develop path:.` を使います。コミット後は `nix develop` でも構いません。

## コマンド

| コマンド | 内容 |
|---|---|
| `just setup` | 開発ツールの確認と Lefthook の設置 |
| `just build` | 本体 `Vox` の release ビルド。起動しない |
| `just test` | 回帰検査一式 |
| `just lint` | SwiftLint・ShellCheck・Python の軽量な静的検査。ファイルは変更しない |
| `just check` | 秘密検査・静的検査・ツール自身の隔離テスト。ビルドと起動を含まない |
| `just verify` | `check` + `build` + `test` |
| `just bundle` | `dist/` に `.app` と `.dmg`（+ `.sha256`）を作る |
| `just install` / `just uninstall` | `/Applications/Vox.app` への配置と削除 |
| `just notarize IN OUT` | Apple へ送信して公証・stapling する明示操作 |
| `just bench-*` | M0 ベンチの実行・正規化・集計 |

FluidAudio は benchmarks の別 package だけが依存するので、本体は素の `swift build`（全ターゲット）で通ります。ベンチは `swift build --package-path benchmarks` です。

## 検査

各ターゲットは個別にも実行できます。

| コマンド | 対象 |
|---|---|
| `swift build --product Vox` | アプリ本体のビルド。起動しない |
| `swift test --no-parallel`（VoxCoreTests / VoxAppTests） | 文字順序・編集・フィラー・パス整形・直列化・送出手順（VoxCore）と、設定の保存・HUD の描画・pasteboard・常駐（VoxApp） |
| `swift test --no-parallel --filter 'SectionTests\|CaretTests\|TranscriptEditorTests\|KeyEquivalentTests'` | 音声区間の取り消しと手入力の保護、IME 変換、HUD の展開と標準編集キーの配送 |
| `swift test --no-parallel --filter 'DictionaryTests\|FillerTests\|QuestionMarkTests'` | 辞書の文字種境界、引用・コード・URLの保護、フィラー除去の有無と句読点の整理 |
| `swift test --no-parallel --filter 'TranscriptEditorTests\|SerializationTests\|discardedTextRecordingStart\|SettingsViewTests'` | 削除・IME 変換の履歴判定、手編集前の確定本文、旧履歴の復号、再開時の初期化、辞書の再読込と保存競合 |
| `Tests/Tooling/dictionary-script-tests.sh` | 合成履歴からの訂正ペア集計と全文の非表示、辞書の原子的置換・権限・失敗時の原本維持。`just tooling-test` と `just verify` に含む |
| `swift test --no-parallel --filter 'symbolsAreLiteralInput\|ignoresLegacyPaletteKey\|controlPPassesThrough'` | 記号の直接入力・旧設定の読み込みと再保存・既定での ⌃P の通過 |
| `swift test --no-parallel --filter 'HudPlacementTests\|rememberHudPosition'` | HUD の保存位置の復元・画面端でのリサイズ・位置記憶設定の読み書きと初期化 |
| `swift test --no-parallel --filter 'fillerRemoval\|settingsFileCompatibility'` | フィラー除去の既定値・旧設定の復号・再保存・起動引数の優先順位・録音中の設定固定 |
| `swift test --no-parallel --filter 'StoreTests'` | 一部だけを走らせる例。`--filter` は型名・テスト名の正規表現 |
| `swift test --no-parallel --filter 'DiscardedTranscriptTests\|discardedTextMenuItems\|discardedTextRecordingStart'` | 破棄本文の保持、メニューの表示・有効状態・操作、再開時の対象と HUD 本文・カーソルの初期化 |
| `swift test --no-parallel --filter 'TranscriptEditorTests\|CaretTests\|SectionTests\|SurrogateBoundaryTests'` | カーソル位置への音声挿入、途中結果と手入力の保持、IME変換中の認識結果の保留、UTF-16の差分置換、絵文字の途中を指す編集の拒否。ウィンドウ表示・マイク・キー送出なし |
| `swift test --no-parallel --filter 'MicrophoneInputTests\|MicrophoneTests\|InputConfigurationTests\|SettingsViewTests\|recordingSessionSnapshot'` | 入力選択・設定の保存と固定・合成 Audio Unit の構成検証・全選択肢のオフスクリーン描画。マイクを開かない |
| `swift test --no-parallel --filter Haas` | ランタイムの展開失敗時の配置防止、合成PCMによる無音区切りと推論中の録音終了、ワーカーの再利用 |
| `just tooling-test` | pre-commit フック・配布・署名の隔離検査と、skill のスクリプト（`vox-add-dictionary` の `dictionary.py`、`vox-debug` の `voxlog.py`、`vox-input-habits` の `habits.py`）を合成データで叩く `Tests/Tooling/*-script-tests.sh` |

検査は Swift Testing の testTarget 2 本です（ADR-013）。実プロセスの取り消しや、HUDのオフスクリーン検査でのウィンドウ数に、同じプロセスの別の検査が影響しないよう `--no-parallel` を指定します。pasteboardの検査では他アプリへの実際の貼り付けは行いません。

### 音声認識の逐次出力の検査

認識器の設定や組合せを変えるときは、`just verify` に加えて `SpeechStreamingTests` を実行します。
本体と同じ `AppleSpeechRecognizer.makeRecognizer` と `BufferConverter` を使い、合成音声を 100ms 分ずつ実時間で流します。
マイク・HUD・キー送出は使いません。日本語の認識モデルが導入済みの macOS 26 以降で実行し、モデルの取得は行いません。

通常の `just verify` ではこの 1 件をスキップします。以下は約 30 秒の入力例です。`say` はファイルに保存するだけで、音は再生しません。

```sh
mkdir -p z-ai/2026-10-28-speech-streaming-check
cat > z-ai/2026-10-28-speech-streaming-check/input.txt <<'EOF'
朝の公園を歩くと小さな鳥が木の枝にとまり遠くの山が明るく見えます。今日は青いノートと赤い鉛筆を机に並べて来月の旅行の予定を順番に考えています。駅の前には新しい店ができて果物やパンを買う人たちがゆっくり道を歩いています。夕方になったら図書館に立ち寄り科学の本と料理の本を借りて静かな部屋で読む予定です。明日の天気が晴れなら川に沿って散歩を続け橋の向こうにある花畑まで足を延ばしてみます。
EOF
say -v Kyoko -r 230 -f z-ai/2026-10-28-speech-streaming-check/input.txt \
  -o z-ai/2026-10-28-speech-streaming-check/input.aiff
VOX_SPEECH_REPLAY_AUDIO="$PWD/z-ai/2026-10-28-speech-streaming-check/input.aiff" \
  swift test --no-parallel --filter SpeechStreamingTests
```

入力には 15〜60 秒の、長い無音を含まない合成音声を使います。認識本文や音声ファイルは出力・コミットしません。
検査は給餌中に 3 件以上の結果が届き、初出と最大空白（給餌開始・終了までを含む）がともに 5 秒未満なら合格です。
`OK: speech_replay ...` / `NG: speech_replay ...` の 1 行に計測値を出します。
5 秒は約 12 秒の滞留を検出するための境界であり、一般の発話に対する速度の保証ではありません。
実マイクから HUD 描画までの遅延と CER は、この検査では確認しません（[REC-16](MANUAL-VERIFICATION.md#rec-16-話し続けている間も淡色の本文が更新される)）。

### 全4モデルの共通経路の再生検査

通常の `just test` は実モデルの取得・起動を行いません。`swift test --no-parallel --filter Haas` で、合成PCMによる区切り・キャンセル・連続録音、JSONLの不正応答と生成上限からの回復、旧ワーカー終了待ちとモデル切替、取得タイムアウトの設定、旧キャッシュからの更新と中断後の再試行を検査できます。マイクとウィンドウは使いません。

本体の全4モデルの認識器・BufferConverter・RecordingWriter を使う実時間検査は、上で作った合成音声を次のように渡します。HaasとCohereの未取得ファイルは初回にダウンロードし、SHA256を検証します。取得済みのワーカー・重み・VADライブラリを別フォルダから検査する場合は `VOX_ENGINE_REPLAY_ASSETS` にそのフォルダを指定します。この場合はダウンロードしません。Apple の日本語モデルも必要です。

```sh
VOX_ENGINE_REPLAY_AUDIO="$PWD/z-ai/2026-10-28-speech-streaming-check/input.aiff" \
  swift test --no-parallel --filter SpeechEngineReplayTests
```

`OK: engine_replay engine=... first_ms=... max_gap_ms=... finalize_ms=... updates=...` の1行で、表示が変わった初出・最大空白・入力終了後の確定待ちを報告します。wav のフレーム数と JSON のモデル名も検査し、一時録音は削除します。認識本文を出力しません。HaasとCohereの `segments` は確定した音声窓の区間なので、Apple の語ごとの時刻と同じ粒度としては比較しません。

### 発話検出と認識ワーカー

`HaasWorkerTests.cpuOnlyVADStartup`は`VOX_VAD_LIBRARY`と`VOX_VAD_MODEL`を指定して任意実行する。実ライブラリの登録デバイスがCPUの1つだけであることと、モデル読み込みの成功・失敗の両方でMetalの環境設定が戻ることを検査する。実行例: `swift test --filter HaasWorkerTests/cpuOnlyVADStartup`。別プロセスのHaas認識はMetalを使う。

診断ログの`haas_prepared`は、再利用の有無と準備時間を記録する。新規起動では`assets_ms`（取得・SHA256検証）/ `vad_ms` / `worker_ms` / `total_ms`、再利用では`total_ms`を出す。`voxlog.py summary`の`prepare_ms`は`analyzer_start_ms - toggle_on_ms`で算出する。発話開始後の`first_token_ms`とは分けて見る。

取得済みのモデルだけで準備時間を測る場合は、`VOX_HAAS_STARTUP_PROBE=1 swift test --no-parallel --filter HaasWorkerTests/startupTiming`を使う。ワーカーの新規起動・再利用・終了を3回ずつ行い、マイクとVox本体は起動しない。初回のSHA256検証と、同じアプリの起動中にファイルが変わっていない場合の検証再利用を区別する。初回の検証とモデル読み込みは起動時の先読みへ移るが、その処理時間自体がなくなるわけではない。

ホットスタンバイは`VOX_HAAS_STANDBY_PROBE=1 swift test --no-parallel --filter HaasStandbyTests/standbyTiming`で任意に計測する。取得済みモデルを先読みした後、最初の認識準備と確定後61秒待った後の準備時間を測り、ワーカーが解放されていないことも検査する。`OK: standby_probe`の1行に準備時間と、待機前後のワーカーのRSS（KiB）・`ps`の%CPU・累積CPU時間を出す。累積CPU時間の差は待機中のCPU使用量の目安になる。Vox全体のphysical footprint・電力・マイク初期化を含む開始時間は対象外。

`HaasRecognizerTests`は先読みと録音開始の重複防止、完了後の準備表示抑止、中止、Appleへの切り替え・終了時の解放、破棄後の状態分離を検査する。`HaasAssetVerifierTests.cachedPreparationDoesNotDownload`は先読みで未取得ファイルをダウンロードしないことを検査する。

`HaasAssetVerifierTests`は同サイズ・同更新日時に戻したファイルの改変も拒否することを検査する。`PreparationViewTests`は準備の各段階をライト・ダークでオフスクリーン描画する。`VOX_HUD_PREPARATION_OUTPUT`に一時フォルダを指定すると合成した画面例を保存する。

`SpeechGateTests` は同じ発話区間の再認識を抑止することを検査する。`HaasWorkerTests.recognitionRequestFields` はHaasとCohereの認識要求が `type`、`id`、`sample_rate` の3項目であることを検査する。

`HaasPreviewScheduleTests`は途中結果が空の間と発話終端後の200ms周期、文字表示中の発話継続・再開時の500ms周期、遅延時の待機を境界時刻で検査する。`HaasRecognizerTests.silenceAfterPreview`は発話終端後の次の200msで無音が700msに達する回の確定を検査する。`HaasRecognizerTests.partialThenCachedFinal`は連続する2区間の初回表示と、確定時の結果再利用を検査する。

`HaasRecognizerTests.speechEndpointCommitsPreview`は音量床を待たないVAD終端の確定を検査する。`boundedWindowsCoverAllFrames`は12秒区切りの音声と時刻を保ち、途中を文末扱いしないことも確認する。`QuestionMarkTests`はHaasの文末補完と既存約物・途中の節の保護、`FillerTests` / `SectionTests.hesitationKeepsTypedTail`は表記・引用・返事・除去後の手入力を検査する。

`pause_commit_count`にはHaas自身のVADによる確定も加える。録音時刻のschemaは変えない。

`HaasWorkerTests.realSpeechGate`は任意実行。`VOX_VAD_AUDIO_ROOT`に16kHz・Int16・monoの合成wavのフォルダ、`VOX_VAD_LIBRARY`に固定版ライブラリ、`VOX_VAD_MODEL`にSilero重みを指定する。雑音28本を`noise-*.wav`、発話を`haas.wav` / `house.wav` / `transcriber.wav` / `api.wav` / `ledger.wav`、小声を`*-quiet.wav`、短い返事を`short-*.wav`として置く。発話検出は実モデル、認識器の応答は合成の固定値にして、雑音で認識要求が出ないことを検査する。マイク・本体・実際の発話は使わず、`OK: vad_stream noise=... speech=...`の1行で件数を出す。

## 静的解析と pre-commit

フックは `scripts/security --staged` と `scripts/lint --staged` を実行し、実際の index の内容を検査します。自動修正・自動 stage・Swift ビルド・モデル取得はしません。

| ツール | 検査範囲 |
|---|---|
| Gitleaks | 作業ツリー・index・存在する場合は全 Git 履歴の秘密候補 |
| Semgrep CE | リポジトリ内のローカルルール。Python の shell 実行、Swift の特定の危険パターン |
| 公開情報の補助検査 | 個人の絶対ユーザーパス。架空 fixture は区別する |
| SwiftLint | 重複 import、空コレクション判定、強制キャスト、強制 try |
| ShellCheck / Python | `scripts/`・`benchmarks/scripts/`・`Tests/Tooling/`・`.agents/skills/` の shell の静的検査と Python の構文検査 |

Swift 向け Semgrep ルールは generic パターンを使います。Swift AST・データフロー・依存関係の脆弱性を網羅する検査ではありません。リモートルール取得・ログインは不要で、metrics と version check は無効化します。解析エラーやツール失敗は不合格にします。

## ソースからの起動

```sh
swift run Vox
```

起動元のターミナルにマイク・アクセシビリティ・入力監視の権限が必要です。
**開発エージェントは本体を起動しません。** マイク・イベント監視・実キー送出の確認は利用者が行います。

録音キーは HUD の歯車、または Vox にフォーカスがあるときの `⌘,` で変更できます。明示した `--toggle-key` は保存値より優先し、その起動中は画面で編集できません。キーや他のオプションは `Sources/VoxApp/Launch/Options.swift` の `usage()` にあります。

設定画面では Vox のマイクを選択し、macOS の既定入力と入力デバイス一覧を確認できます。開くたびと「更新」で行う情報取得は CoreAudio の property 読取りだけで、マイク権限の要求や録音開始はしません。表示用の一覧は保存せず、`microphone_input` に選択方式と個別指定時の UID だけを保存します。

通常録音は Vox が作る入力専用 AUHAL で選択した機器を開き、開始後に入力 IO・出力 IO・CurrentDevice を読み戻します（ADR-016）。通話向け処理をオンにした録音だけは AVAudioEngine を使い、選択した機器が既定入力と異なる場合に限って CurrentDevice を設定します。OS 全体の既定デバイスへの書込みは行いません。`audio_input` は選択方式・機器名・一時的なデバイス ID・transport・音声形式を示し、UID は出しません。開始後の検証成功は `audio_input_verified device_id= route=input_only`（通常）または `route=voice_processing selects_device=`（通話向け処理。機器を指定したか）です。構成変更時の `audio_configuration_changed transport=` は、変更前に録音で使っていた入力の接続方式です。

合成 Audio Unit の検査はプロパティ設定順序・書込み失敗・読戻し不一致・受け取る形式を対象にします。AUHAL と実機の組合せ、再生継続・認識精度は [REC-09〜12](MANUAL-VERIFICATION.md#rec-09-自動選択で音楽再生と録音を併用する) の利用者確認が必要です。

## データの場所

| データ | 既定の保存先 |
|---|---|
| Haas のモデルとワーカー | `~/Library/Application Support/vox/models/haas-v1-q4/`（固定版の認識・VAD重みとワーカー、SHA256検証。録音の回収とは別） |
| ホットキー設定 | `~/Library/Application Support/vox/settings.json`（schema 1、ファイル権限 0600） |
| 確定テキストの履歴 | `~/Library/Application Support/vox/history.jsonl` |
| HUD に貼った画像 | `~/Library/Application Support/vox/attachments/<日付>/<時刻>-<連番>.<拡張子>`（0600。起動時に 7 日・合計 500MiB で回収） |
| 保存した録音（設定「録音を保存する」がオンの回だけ） | `~/Library/Application Support/vox/recordings/<日付>/<時刻>-<連番>.wav` と同名の `.json`（0600。起動時に 7 日・合計 500MiB を組で回収） |
| 韻律の試作のデータ（読み分けの録音・ラベル・学習した重み・評価） | `~/Library/Application Support/vox/prosody/`（0700。`VOX_PROSODY_DATA` で替えられる。ADR-029） |
| 辞書（表記の置換） | `~/Library/Application Support/vox/dictionary.tsv`（TSV、上限 64KiB、ファイル権限 0600） |
| アプリの計測 | `benchmarks/m1/metrics.jsonl`（Git 対象外） |
| M0 の音声・モデル・結果 | `benchmarks/m0/audio/`、`models/`、`results/`（Git 対象外） |

診断ログへの発話本文は既定オフです。`--log-text` を明示した場合だけ確定本文が残ります。破棄した本文から再開した回の確定本文は、この指定時も診断ログから除外します。履歴保存は別機能として継続します。履歴・計測のファイルは regular file・所有者・リンク数を検証して 0600 で開きます。既存の共有親ディレクトリの権限は変更しません。診断ログ（`vox/logs/vox.log`）は、`vox` と `logs` の所有者が自分であれば、ほかのツールが 0755 で作っていても 0700 に締めて書きます。不要な履歴・ログは本体を停止してから該当ファイルを削除できます。

履歴と録音 JSON 内の履歴は `schema_version` 1 を維持します。`cleaned_text` は自動後処理後の音声本文です。旧履歴では欠落を許容し、手編集前の本文を特定できない場合は null を記録します。[訂正候補の抽出条件](specs/05-text-postprocessing.md#hud-の手編集と辞書候補)を参照してください。

クリップボードの受領通知は第三者の読み取りでも立つため、履歴の `inserted` は受領通知だけでは true にしません。履歴の表示は末尾 1 MiB を上限にし、先頭の不完全行は除きます。省略があればその旨を表示し、全件数を推測しません。未検証の挿入は「挿入未確認」と表示します。軸 A は従来どおり受領通知までの値で、相手アプリの挿入・送信成功とは区別します。

設定が壊れている場合は原本を上書きせず既定値で起動します。設定画面に読み込みエラーが出る場合は、ファイルを修復または退避してから「再読み込み」してください。明示した CLI キーの衝突は通常起動を止めますが、`--settings` は開けます。

履歴・計測・診断ログの `error` は挿入が成立しなかった理由を同じ文字列で表します。空欄は成功です。

| `error` | 意味 |
|---|---|
| `start_failed` | 録音を開始できなかった。原因は診断ログの `start_error` 行に残る |
| `finalize_failed` | 認識の締めに失敗した。原因は診断ログの `finalize_error` 行に残る |
| `empty_text` | 確定時に本文が空で、貼り付けるものが無かった |
| `input_target_unknown` | 確定時に挿入先のアプリを特定できず、貼り付けを試みなかった |
| `injection_cancelled` | 挿入の処理が取り消された |
| `modifier_release_timeout` | 修飾キーが押されたままで、合成 Cmd+V が別の組み合わせになるため中止した |
| `input_target_changed_process` | 確定時の前面アプリが挿入先と違っていた |
| `input_target_changed_focus` | 挿入先アプリのフォーカス要素が開始時と入れ替わっていた |
| `input_target_changed_focus_unreadable` | 開始時は読めたフォーカス要素が確定時に読めなくなっていた |
| `paste_receipt_timeout` | Cmd+V を送ったが受領通知が来なかった。確定テキストはクリップボードに残る |
| `clipboard_changed` | 受領通知を待つ間に他のアプリがクリップボードを書き換えた |

`input_target_changed_*` の 3 つは診断ログの `injection_rejected` 行にも出ます。同じ行に確定時の前面アプリの bundle identifier と、開始時・確定時の AX role / subrole が付きます。本文・値・タイトルは読みません。

現在の計測はschema 8の22項目で、認識したモデルを `speech_model` に記録します。現行の識別子は[音声認識の設定表](usage.md#音声認識)に記載しています。既存の計測行には当時使用したランタイムの識別子が残ります。旧行にこの項目がなければAppleとして扱います。録音JSONはschema 3で同じ項目を持ちます。

schema 6では発話後の無音で本体が区切った回数 `pause_commit_count` を追加しました（[ADR-020](adr/020-pause-triggered-segment-commit.md)）。schema 8では廃止機能の計測3項目を削除しました。過去のJSONLを集計するときはschemaとモデル識別子を確認してください。

## 配布物と署名

`just bundle` は release executable をビルドし、マイク入力 entitlement（`com.apple.security.device.audio-input` のみ。App Sandbox は使わない）を付けた `.app` と、`/Applications` へのショートカットを含む DMG、その SHA-256 を作ります。アイコンは `Resources/VoxIcon.png` を `sips` と `iconutil` で ICNS に変換したものです。

署名は環境で決まります。

| 状態 | 署名 | 用途 |
|---|---|---|
| `VOX_SIGNING_IDENTITY` あり | Developer ID Application | 公開配布。公証は `just notarize IN OUT`（`VOX_NOTARY_PROFILE` が必要。Apple へ送信する） |
| `~/.config/vox/development-signing-identity` に証明書の SHA-1 fingerprint | Apple Development（固定） | 手元の更新。権限を引き継げる |
| どちらもなし | ad-hoc | 診断用。更新のたびに権限を許可し直す必要がある |

Apple DevelopmentとDeveloper IDでは、アプリと同梱ライブラリへ同じ証明書でHardened Runtimeを付け、ライブラリ検証を有効にします。アドホック署名ではTeam IDがないため、アプリとライブラリの両方を`--options 0`で署名し、元のバイナリに残るHardened Runtimeのフラグも消します。全モード共通のentitlementに`disable-library-validation`は加えません。ライブラリ検証の条件は[Appleの文書](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation)を参照してください。

`Tests/Tooling/package-tests.sh`は、Hardened Runtime付きの合成実行ファイルとライブラリをアドホックで梱包し直し、`dlopen`とABIの確認まで行います。静的な署名検査だけで読み込み可能とは判断しません。`development-signing-tests.sh`は開発用署名のHardened Runtime維持を検査します。Vox本体・マイク・HUDは起動しません。

**署名 identity を固定する理由**は、macOS が「以前許可したコード署名要件を更新版が満たすか」でアプリの同一性を判定するためです（[Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)）。ad-hoc から開発用証明書、開発用から Developer ID へ移るとアクセシビリティ・入力監視の再許可が必要になります。開発用の署名は fingerprint だけを設定ファイルに置き、その証明書が現在の Keychain にない場合は失敗して別の証明書や ad-hoc へ切り替えません。証明書名・秘密鍵・notary profile の値はリポジトリにもコマンド引数にも書かず、環境変数から渡します。

bundle identifier の正本は `Resources/App/Info.plist` です。Swift 側の写しは `VoxCore.VoxIdentity.bundleIdentifier` だけで、`scripts/validate-app` は期待値を plist から読みます。

`scripts/validate-app` は bundle identity、用途文言、最低 OS、arm64 Mach-O、コード署名、アイコン、予期しない symlink、個人ディレクトリの絶対パス混入を検査します。アプリ内の `BUILD-INFO.txt` には version、build number、Git revision、provenance、署名を除いて正規化した binary の SHA-256、対象 platform、作成時点の署名・ticket 状態を記録し、validator はこの digest と実際の payload の一致も確認します。dirty checkout の revision には `+dirty` が付きます。

## バージョンの目安

`VERSION` が唯一の版番号で、`CFBundleShortVersionString` と `CFBundleVersion` の両方に入ります。リリースごとに必ず変えます。

| 種別 | 内容 |
|---|---|
| patch | 不具合修正、見た目の調整 |
| minor | 新機能 |
| major | 互換破壊（設定ファイルや既定キーの非互換を含む） |

リリース手順は `.agents/skills/vox-release/SKILL.md` を参照してください。

## ベンチ

ベンチは `benchmarks/` の独立した package です（[ADR-013](adr/013-library-app-and-test-targets.md)）。FluidAudio に依存するのはここだけなので、`just verify` には含めず `just bench-test` で検査します。

```sh
just bench-run <engine> <manifest> <output>
just bench-test
```

Apple / Nemotron / Parakeet を比較します。入力形式は [manifest の例](../benchmarks/m0/manifest.example.tsv)、正解テキストの表記は [ADR-008](adr/008-reference-text-convention.md) を参照してください。`just bench-normalize` は音声の正規化、`just bench-jsut` は JSUT の取得、`just bench-report` は集計です。

集計の出力先は `benchmarks/m0/results/m0-results.md`（Git 対象外）。集計表だけで採用モデルを自動決定しません。M0 確定遅延とアプリの貼り付け遅延は別指標です。モデルの採用判断は [ADR-010](adr/010-speed-metric-axis-a-apple.md) と実発話による確認に基づきます。

README の画像を更新する場合は `swift run vox-doc-images` で合成データから再生成します。本体や録音を起動せず、個人の設定を読まずに描画します。

紹介動画のMP4・GIF・静止画は`images/`に置きます。生成は別リポジトリの`product-movie`で行います。再生成の手順は[images/README.md](../images/README.md)を参照してください。

## コードの配置

| 場所 | 役割 |
|---|---|
| `Sources/Vox/` | 起動物。`main.swift` だけ |
| `Sources/VoxApp/` | macOS 層。録音セッション、音声入力、HUD、設定画面、常駐 UI、起動手順 |
| `Sources/VoxCore/` | UI に依存しない文字列・履歴・計測のロジック |
| `Tests/` | 設定・コア・オフスクリーン検査・検査ツールのテスト |
| `scripts/` | ビルドと配布 |
| `benchmarks/` | M0 ベンチの別 package。ハーネス本体、検査、音声準備・データ取得・結果集計のスクリプト |

## 依存の更新

依存の更新 PR は [Renovate](https://docs.renovatebot.com/) が毎週月曜に作ります（設定は `renovate.json`）。対象は GitHub Actions、`flake.lock`、`benchmarks/Package.swift` の FluidAudio です。本体の `Package.swift` は外部依存を持ちません。PR では CI（`.github/workflows/ci.yml`）が macOS 26 で本体のビルドとテスト、ベンチ（`just bench-test` と同じ）、`benchmarks/prosody` のテストを走らせ、gitleaks と合わせてすべて通った更新を Renovate が自動でマージします。CI が落ちた PR は残るので、手元で直します。CI は lint と `Tests/Tooling` を走らせません（nix の開発環境が要るため）。
