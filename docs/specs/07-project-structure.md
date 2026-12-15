# 07 プロジェクト構成

リポジトリの目標構成と、各ディレクトリの責務。理由は [ADR-013](../adr/013-library-app-and-test-targets.md)。
最終確認日: 2026-12-14。状態: **移行完了**（`Tools/DocImages` だけ未実施。現状は末尾）。

## 目標

```
Package.swift            外部依存なし
Sources/
  VoxCore/               判定と変換、ファイルの安全な入出力。UI・プロセス起動・AppKit を持たない
    Audio/               録音セッションの状態と中断判定、マイクの値型、入力選択、接続方式の分類
    Attachments/         貼った画像の振り分け、ファイル名、回収の判定
    Transcript/          本文モデル、キャレット、辞書置換・フィラー除去・句読点整理と共通の保護区間判定、貼り付けたパスの整形、確定位置、HUD の配置計算
    Injection/           貼り付け前後の安全判定、自動 Enter、アクティベーション方針
    Settings/            設定の形式と検証、ショートカット表記、権限チェックリストの状態
    Resident/            常駐の状態機械と表示文言、アプリ自身の bundle identifier、メニューバー項目の診断行
    Records/             履歴・計測・保存した録音のレコードの直列化と、録音の回収の判定
    Process/             単調時計、期限付きの待機、ファイルの安全な入出力
  VoxApp/                macOS 層。AppKit / SwiftUI / AVFoundation / Speech / CoreGraphics を使う唯一の場所
    Session/             録音の開始・確定・破棄、確定本文の貼り付けと記録
    Audio/               SpeechLane の共通入力・変換・保存、Apple / Haas / Cohere の認識、ローカルモデルの取得と worker・VAD、入力専用 AUHAL、音声診断
    Input/               ホットキー監視、貼り付け、入力欄の読み取り
    Hud/                 HUD パネルと本文エディタ
    Settings/            設定画面、保存、マイク一覧、起動時の解決
    Resident/            メニューバー、操作ウィンドウ、ログイン項目、二重起動防止
    Support/             ログ経路、計測・履歴の書き込み
    Launch/              起動引数の解釈と起動手順
  Vox/                   main.swift だけ。VoxApp.Launch を呼ぶ
Tests/
  VoxCoreTests/          VoxCore の testTarget（Swift Testing）。フォルダは Sources 側と同じ
  VoxAppTests/           VoxApp の testTarget。オフスクリーン描画、貼り付け、設定、常駐、音声形式の検査
  Tooling/               scripts/ の隔離テスト（shell）
Tools/
  DocImages/             README 画像の生成（VoxApp を import する executable）
benchmarks/
  Package.swift          M0 ハーネス。FluidAudio はここだけが依存する
  Sources/               M0HarnessCore, VoxM0, VoxM0FactCheck, VoxM0LiveProbe
  Tests/                 M0HarnessCoreTests, BenchmarkReport（python）
  scripts/               prepare_jsut.py, prepare_m0_audio.sh, render_m0_results.py
  m0/                    manifest.example.tsv（音声・モデル・結果は Git 対象外）
  prosody/               韻律の試作ツール（Python・uv）。声・ラベル・重みはリポジトリの外（ADR-029）
scripts/                 配布と検査だけ: bundle-app, sign-app, make-dmg, notarize-dmg, validate-app, make-app-icon,
                         install.sh, prepare-speech-library.swift, lint, security, setup
Resources/               Info.plist, entitlements, アイコン
docs/                    adr/ specs/ usage.md development.md MANUAL-VERIFICATION.md KNOWN-ISSUES.md
images/                  README の画面例（合成データ）と再生成の手順
.agents/skills/          vox-release, vox-setup, vox-change-docs, vox-add-dictionary, vox-debug, vox-input-habits（scripts/ に python。vox-add-dictionary は読みを取る swift も）
```

## 責務の線

| 線 | 規則 |
|---|---|
| VoxCore ↔ VoxApp | VoxCore は Foundation を使い、ファイルの安全な入出力に限り Darwin を使う。子プロセスの起動と終了は VoxApp が担当する |
| VoxApp ↔ Vox | Vox（executable）は `main.swift` 1 ファイル。テストから import できるものはすべて VoxApp |
| Session ↔ 各 coordinator | `VoxController` が `SessionPhase` の遷移と録音の開始・確定・破棄を管理する。`InsertionCoordinator` は貼り付け先の前面化、挿入、失敗時の処理、計測・履歴・録音に付随する JSON の出力を担当する。行数を理由に `private` を落として分けない |
| Settings ↔ Session | `SettingsModel` は編集中の `AppSettings` を保持する。`VoxController` は開始時に `SettingsCoordinator` 経由で `SettingsController` の設定を取得し、`RecordingSession` に渡してその回の値を固定する。起動引数を反映したショートカットは `HotkeyRuntime` が管理し、録音中の変更は終了時に適用する |
| 本体 ↔ benchmarks | 別 package。本体は benchmarks に依存せず、benchmarks も VoxCore に依存しない |
| Tests ↔ scripts | Swift の検査は `swift test`。shell の検査は `Tests/Tooling`。python の検査は benchmarks 側と、skill のスクリプトを合成データで叩く `Tests/Tooling` の shell 検査 |

## ファイル単位の対応（現状 → 目標）

### Sources/Vox → Sources/VoxApp

| 目標 | 現在のファイル |
|---|---|
| Session/ | App.swift, RecordingSession.swift, InsertionCoordinator.swift |
| Audio/ | SpeechLane.swift, SpeechRecognizer.swift, AppleSpeechRecognizer.swift, HaasSpeechRecognizer.swift, HaasAssets.swift, HaasWorker.swift, HaasVAD.swift, RecordingWriter.swift, ReplayAudio.swift（再認識用 PCM の形式変換）, BufferConverter.swift, AudioLevelTracker.swift, HALInputCapture.swift, AudioCaptureDiagnostics.swift, AudioInputConfiguration.swift |
| Input/ | HotkeyMonitor.swift, Injector.swift, AccessibleInput.swift |
| Hud/ | HudPanel.swift, VoxHudSupport/HudTranscript.swift |
| Settings/ | SettingsView.swift, SettingsController.swift, SettingsCoordinator.swift, SettingsModel.swift, SettingsStore.swift, SettingsStartup.swift, MicrophoneDevices.swift, DictionaryStore.swift |
| Resident/ | ResidentCoordinator.swift, StatusItemController.swift, AppControlsWindow.swift, LoginItemService.swift, AppInstanceLock.swift, ExecutableIntegrityMonitor.swift |
| Support/ | AppLogRouter.swift, Metrics.swift, History.swift, AttachmentStore.swift |
| Launch/ | main.swift の引数解釈（`VoxOptions`, `parseOptions`, usage）と起動手順 |

### Sources/VoxCore（フォルダ分け）

| 目標 | 現在のファイル |
|---|---|
| Audio/ | SessionPhase, CaptureInterruption, AudioTransport, MicrophoneInput（MicrophoneDevice / MicrophoneOutput を含む）, HaasAudioWindow, HaasPreviewSchedule, SpeechGate, LastRecording（直前の確定本文・モデルと再認識候補、ReplayAudio の上限判定） |
| Attachments/ | AttachmentPaste, AttachmentImageKind, AttachmentFileName, AttachmentRetention |
| Transcript/ | TranscriptBuffer, TranscriptCaret, DiscardedTranscript（直前に破棄した本文 1 件の保持）, ProtectedSpans, FillerPass, QuestionMarkPass, SentencePunctuationPass, CommittedText, DictionaryPass, DictionaryDocument, DictionaryRows, FilePathFormat, AnalyzerFinalizePoint, SpeechAssetReadiness, HandsFreePolicy, PauseCommitPolicy, HudEditCommand, HudPlacement |
| Injection/ | InjectionSafety, AutoEnter, TerminalAutoEnter, ActivationPolicy |
| Settings/ | AppSettings, HotkeyBinding, HoldKey, SettingsPresentationState, SetupPermissions |
| Resident/ | ResidentPolicy, StatusItemDiagnostics, ExternalCommand, RecordingKeyRoute（録音キーの出来事から録音の操作への振り分け）, ExecutableIntegrity |
| Records/ | HistoryRecord, MetricsRecord, RecordingSidecar, RecordingRetention |
| Process/ | MonotonicClock, Poll, PrivateFileSafety |

### Tests

| testTarget | フォルダ |
|---|---|
| VoxCoreTests（VoxCore に依存） | Audio/, Attachments/, Transcript/, Injection/, Records/, Process/, Resident/, Settings/ と共有の Expectations.swift |
| VoxAppTests（VoxApp に `@testable` で依存） | Settings/, Resident/, Hud/, Injection/, Audio/ |
| Tooling/ | shell の検査（nix-sdk、pre-commit、package、署名、skill のスクリプト） |
| benchmarks/Tests | Tests/M0HarnessCoreTests, Tests/BenchmarkReport |

## 現状（2026-09-07。移行完了）

- ターゲットは 6 つ: `VoxCore` / `VoxApp` / `Vox` / `VoxDocImages` と testTarget 2 本。検査用の executableTarget は無い
- 機能フォルダは上の表どおり（`Sources/VoxCore` と `Sources/VoxApp` の直下に `.swift` は無い）
- FluidAudio 依存は benchmarks だけ
- 検査の入口は `just test` = `Tests/Tooling/nix-sdk-check.sh` + `swift test --no-parallel` の 2 本
- `VoxApp` に `@_spi(Testing)` は無い（testTarget の `@testable import` で足りる）
- `Tools/` はまだ作っていない。`VoxDocImages` は `Sources/VoxDocImages` のまま

紹介動画の生成ツールは別リポジトリ`product-movie`に置く。Voxでは生成したMP4・GIF・静止画を`images/`で管理する。

移行は [ADR-013](../adr/013-library-app-and-test-targets.md) の段階 1〜3 で行い、各段階で `just verify` を通した。
