# AGENTS.md

vox — macOS 専用の日本語音声入力 HUD（Swift 6.2 / SwiftPM、macOS 26+ / Apple Silicon）。
Haas Q4（既定）、Cohere Transcribe 2.0の2B Q4・Nano Q4、または Apple `SpeechTranscriber` でローカル認識し、HUD で編集や画像添付を行い、確定時に元のアプリへ貼り付ける。

## 仕様とガイドライン

- 現行仕様は `docs/specs/` が正。索引は `docs/README.md`
- 技術判断の理由と見直し条件は `docs/adr/`。判断をやり直す前に読む
- ディレクトリ構成と「どこに何を置くか」は `docs/specs/07-project-structure.md`。新しいファイルはその表に従って置く
- 利用者向けの操作・設定・制約は `docs/usage.md`
- アプリ内の文言（設定・HUD・通知・メニュー）は `docs/content-guidelines.md` の規約と用語集に従う
- ビルド・検査・データの保存先は `docs/development.md`
- インストール・設定ファイル・ショートカット・トラブルシュート: `.agents/skills/vox-setup/SKILL.md`
- リリース手順: `.agents/skills/vox-release/SKILL.md`（タグ = Release = dmg をワンセット、手書きノート）
- 変更後の docs 同期: `.agents/skills/vox-change-docs/SKILL.md`（specs / usage / setup スキルの 3 点）
- 辞書に入れる語の提案と登録: `.agents/skills/vox-add-dictionary/SKILL.md`（vox の履歴のカタカナ語と、エージェントへの入力履歴の誤変換の対。本文は出さない）
- 入力の口癖・ぼかし言葉・依頼の形の分析: `.agents/skills/vox-input-habits/SKILL.md`（語と件数、伏せた短い抜粋だけ）
- 不具合の切り分け: `.agents/skills/vox-debug/SKILL.md`（診断ログ・計測を伏せて読む。修正は含まない）

## 処理の流れ（鍵になる型）

1. 録音キー（`HotkeyMonitor`、CGEventTap）→ 前面アプリを固定し、`SpeechLane` が選んだ `SpeechRecognizer` を起動。Apple の results Task は analyzer.start より先に立てる
2. `VoxController.acceptText` が音声の確定差分だけを `CommittedText.clean` に渡す。辞書置換 → `FillerPass` による任意のフィラー除去 → 句読点整理 → 疑問符補正 → 文末判定時の `SentencePunctuationPass` の順に適用する。未確定音声と手入力には適用しない
3. `HudModel` が `TranscriptBuffer` の3区画と音声確定範囲を保持する。新しい音声はカーソル位置に入り、認識途中は挿入位置を保つ（ADR-033）。HUD で `⌃Z` は直前の音声1区間を取り消し、`⌘⇧E` は全文表示を切り替える。録音終了時に `InsertionCoordinator` が貼り付け先を前面に戻し、`Injector` が入力先を再確認（`InjectionSafety`）してから ⌘V で貼り付け、任意で `AutoEnter`
4. `InsertionCoordinator` が計測を `MetricsRecord`、履歴を `HistoryRecord` として JSONL に書く。`SettingsStore` が `AppSettings` を読み書きし、`RecordingSession` が開始時の値を保持する
5. 常駐は `StatusItemController`（メニューバー）と `AppControlsWindow`（初回セットアップと権限チェックリスト）。接続点は `App.swift` の `VoxController`

## コマンド

```sh
nix develop      # just, SwiftLint, ShellCheck, Gitleaks, Semgrep, Lefthook を揃える（Swift は Xcode 側）
just setup       # Lefthook を入れる
just build       # release ビルド（起動しない）
just test        # 回帰検査（本体は起動しない）
just verify      # check + build + test（完了前に必ず通す）
just bundle      # .app / .dmg を dist/ に作る
just install     # /Applications へ配置
```

## 原則

- **Vox 本体をエージェントが起動しない。** HUD・CGEventTap・キー送出・前面アプリの調査は利用者の作業を妨げる。検証はビルド、単体検査、オフスクリーン検査まで。マイク・権限・実キー送出の確認は利用者が行う
- UI に依存しない判定は `VoxCore` に置き、本体と同じ実装を検査する
- 音声・HUD を触る前に `docs/specs/03-architecture.md` の「実装上の落とし穴」を読む
- fixture・画像・Issue に実際の発話、履歴、認証情報、個人のパス、他アプリの画面を入れない。合成テキストと架空のパスを使う
- 循環的複雑度は `.swiftlint.yml` の閾値（warning 15 / error 25）を全関数が満たす。早期 return、平坦な制御流、責務が 1 つの小さな関数を、入れ子の条件分岐より優先する。複雑な処理を意味のない小関数に機械的に割って数値だけ下げない。閾値を緩めない、`swiftlint:disable` を足さない。超過を分割で解消できない場合（網羅的な `switch` 等）は理由を書いて利用者判断に回す
- 整形、構造変更、挙動変更を同じ変更に混ぜない。構成の移行は ADR-013 の段階順（ベンチ分離 → ライブラリ化 → テスト統合）で、各段階で `just verify` を通す
- SwiftPM のみ。`.xcodeproj` を作らない。nix は周辺ツールとベンチ環境だけ（ADR 006）
- 一時的な作業（下書き、調査ダンプ、単発スクリプト）は `z-ai/` に置く。git 管理外
