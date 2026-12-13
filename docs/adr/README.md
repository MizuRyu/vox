# ADR — 技術判断の記録

[`docs/specs/`](../specs/README.md) は「何がどうなっているか」の記録。ここは「**なぜそう決めたか、何を却下したか、何が起きたら見直すか**」を残す場所。
次のモデルや人が同じ判断をやり直さずに済むことが目的。

## 書き方

- ファイル名は `NNN-slug.md`。番号は採番順で、並び替えない
- 状態は `提案` / `承認` / `廃止` / `置換 (→ NNN)` のいずれか
- 「見直しの条件」を必ず書く。条件が起きていないのに ADR を蒸し返さない
- 却下した案は理由付きで残す。後から「なぜ選ばなかったか」を聞かれるのは却下案のほう

## 一覧

状態欄は現行の採否を示す。各 ADR の本文は判断当時の記録として維持する。005 と 015 はコマンドパレットの廃止に伴い廃止した。011 のうち直接編集と貼り付け先の固定を採用し、音声の挿入位置は 033 に従う。

| # | 題 | 状態 | 日付 |
|---|---|---|---|
| [001](001-macos-only-native-swift.md) | macOS 専用・native Swift をシェルにする | 承認 | 2026-09-01 |
| [002](002-two-lane-transcription.md) | 速報と確定の二段構成。目的は書き換えの排除 | 承認 | 2026-09-01 |
| [003](003-confirm-lane-parakeet-ja.md) | 確定レーンに parakeet-0.6b-ja-coreml | 承認 | 2026-09-01 |
| [004](004-toggle-recording-batch-insert.md) | 録音はトグル、挿入は終了時に一括 | 承認 | 2026-09-01 |
| [005](005-command-palette-sigil.md) | コマンドパレットは単一ホットキー + sigil | 廃止 | 2026-09-01 |
| [006](006-swiftpm-only-nix-devshell.md) | SwiftPM のみ。nix は devShell とベンチ環境だけ | 承認 | 2026-09-01 |
| [007](007-latency-measurement-method.md) | 初出遅延はファイル給餌 + `.fastResults` で測る | 承認 | 2026-09-02 |
| [008](008-reference-text-convention.md) | 正解テキストの表記規約 | 承認 | 2026-09-01 |
| [009](009-text-insertion-promise-pasteboard.md) | テキスト挿入は promise pasteboard 方式 | 承認 | 2026-09-01 |
| [010](010-speed-metric-axis-a-apple.md) | 「速さ」の看板を発話終了→挿入完了に移し、速報は Apple | 承認 | 2026-09-02 |
| [011](011-hud-edit-mode-and-context-cwd.md) | HUD の編集モードと、挿入先・検索対象をトグル ON 時の前面アプリで決める | 承認 | 2026-09-02 |
| [012](012-filler-removal-rule-based.md) | フィラー除去は規則ベースの後処理。LLM 整形は入れない | 承認 | 2026-09-02 |
| [013](013-library-app-and-test-targets.md) | 本体をライブラリ + 薄い executable にし、検査は testTarget に統一する | 承認 | 2026-09-07 |
| [014](014-auto-enter-readability-decides.md) | 自動 Enter は読み返せるかで自動判定し、読めないときの送信だけを設定にする | 承認 | 2026-09-08 |
| [015](015-palette-target-from-frontmost-app.md) | 検索対象はアプリ固有 → ターミナル汎用 → 最近使ったフォルダの 3 方式で決める | 廃止 | 2026-09-23 |
| [016](016-microphone-selection-input-only.md) | マイクを Vox 内で選び、通常録音を入力専用 AUHAL で開く | 承認 | 2026-09-23 |
| [017](017-image-paste-as-file-path.md) | 貼り付けた画像は一時ファイルに書き、本文にはパスを入れる | 承認 | 2026-09-23 |
| [018](018-no-engine-switch.md) | 認識エンジンの切り替えを本体に入れない | 置換 → 032 | 2026-09-23 |
| [019](019-dictionary-surface-replacement.md) | 辞書は表記の完全一致で置換し、読みの正規化と形態素解析は入れない | 承認 | 2026-09-23 |
| [020](020-pause-triggered-segment-commit.md) | 発話の後に 700 ms 黙ったら、そこまでを本体から確定する | 承認 | 2026-09-23 |
| [021](021-dictionary-edited-in-settings.md) | 辞書は設定画面の表で編集し、ファイルは正のまま残す | 承認 | 2026-09-24 |
| [022](022-external-record-control-url.md) | ほかのアプリから録音を開始・確定する入口を URL スキームで開ける（既定はオフ） | 承認 | 2026-09-24 |
| [023](023-hands-free-no-speech-cancel.md) | 声だけで始めた録音は、誰も話さなければ音を鳴らしてやめる | 承認 | 2026-09-25 |
| [024](024-no-notice-after-commit.md) | 確定の後は文言を出さずに HUD を閉じる | 承認 | 2026-09-29 |
| [025](025-terminals-never-read-back.md) | ターミナルは画面を読めても、自動 Enter の読み返しに使わない | 承認 | 2026-09-29 |
| [026](026-debug-recording-save.md) | 設定でオンにした回だけ、認識に渡した音声を wav で残す | 承認 | 2026-10-18 |
| [027](027-keep-text-on-clipboard.md) | 貼り付けた後も確定本文をクリップボードに残す（既定オン、設定で戻せる） | 承認 | 2026-10-18 |
| [028](028-question-mark-text-rule.md) | 文字だけで疑問と言える文末の「。」を「？」にする | 承認 | 2026-10-18 |
| [029](029-prosody-tuning-tool-outside-data.md) | 韻律の試作ツールはリポジトリに置き、声・ラベル・学習した重みは置かない | 提案 | 2026-10-18 |
| [030](030-apple-vocabulary-hints-not-adopted.md) | Apple の語彙指定（contextualStrings・カスタム言語モデル）は入れず、SpeechTranscriber のままにする | 承認 | 2026-10-28 |
| [031](031-body-transcriber-without-fast-results.md) | 本文は `.fastResults` を付けない 2 つ目の認識器から取り、表示用の認識器と同じ analyzer に載せる | 廃止 | 2026-10-28 |
| [032](032-switchable-haas-and-apple.md) | Haas Q4 を既定にし、Apple と認識部分を切り替える | 承認 | 2026-11-01 |
| [033](033-speech-insertion-at-caret.md) | 新しい音声をカーソル位置から挿入する | 承認 | 2026-11-01 |
| [034](034-haas-hot-standby.md) | Haasを先読みし、録音の間もモデルを保持する | 承認 | 2026-11-02 |
| [035](035-readback-never-lowers-auto-enter.md) | 読み返しは自動 Enter を早めるためだけに使い、読めない入力欄より送られにくくしない | 承認 | 2026-11-24 |
| [036](036-haas-ja-dialogue-q4.md) | Haasの既定モデルにHaas-ja-v1.0-dialogue Q4_Kを採用する | 承認 | 2026-11-27 |
| [037](037-hold-to-talk-key.md) | トグルに加えて、修飾キーを押している間だけ録音する方式を設定で選べるようにする | 承認 | 2026-12-05 |
| [038](038-hold-to-talk-control.md) | 押している間だけ録音するキーに左⌃・右⌃を加える | 承認 | 2026-12-05 |
| [039](039-hold-to-talk-any-shortcut.md) | 押している間だけ録音するキーを、修飾キー単独と組み合わせのどちらでも登録できるようにする | 承認 | 2026-12-05 |
| [040](040-cohere-transcribe-2-models.md) | Cohere Transcribe 2.0の2B Q4とNano Q4を選択可能にする | 承認 | 2026-12-09 |
