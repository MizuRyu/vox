# 02 音声エンジン

採用している認識エンジン、その実測値と制約、比較して却下した候補。

最終確認日: 2026-12-09（[ADR-040](../adr/040-cohere-transcribe-2-models.md)）

## いま動いているもの

既定は **Haas-ja-v1.0-dialogue Q4_K**。設定画面「音声認識」または `settings.json` の `speech_engine` で `haas` / `cohere-2b` / `cohere-nano` / `apple` を選ぶ。録音開始時に固定し、変更は次の録音から反映する。設定に項目がなければ `haas` を使う。HaasとAppleの実利用での精度順位は未確定である。

### Haas

| 項目 | 値 |
|---|---|
| モデル | `dena-ai/Haas-ja-v1.0-dialogue`、GGUF Q4_K、351,901,216バイト |
| モデル識別子 | `haas-v1.0-dialogue-q4_k-speech.cpp-0.14.0` |
| 実行 | speech.cpp v0.14.0 のローカル子プロセス。Metal エンコーダー / CPU デコーダー、4スレッド |
| 音声 | 16kHz / Int16 / mono。入力・保存は Apple と同じ SpeechLane の経路 |
| 途中結果 | 区間の途中結果が空の間は200ms間隔、文字がある間は500ms間隔で発話区間を再認識。処理中に要求を積まず、新しい発話がなければ更新しない |
| 発話検出 | Silero VAD v6.2、CPU 1スレッド。新着音声だけを判定。重み1,238,624 bytes |
| 用語ヒント | 同じフォルダの直近セッションから最大12語。確定時だけ適用し、辞書には保存しない |
| 区切り | Sileroの発話終端から700ms以上の無音、ファイル検索、終了時。連続発話は最大12秒で静かな位置を選ぶ。表示済みの区間より前には戻さない |
| モデル保存先 | `~/Library/Application Support/vox/models/haas-v1-q4/Haas-616M-ja-v1.0-dialogue-Q4_K.gguf`。未取得時にGitHub Releaseから取得し、SHA256を検証 |
| 待機 | 取得済みモデルを起動時に先読みし、確定・通常の破棄後も保持。先読みはダウンロードもマイクの起動も行わない |
| 解放 | 別モデルへの切り替え、Vox終了、異常や推論中止でワーカーの停止が必要なとき。Haas選択中はアイドルに戻ると先読みし直す |
| ネットワーク | 未取得・検証失敗時の実行ファイルと重みの取得に使用。音声も本文も外へ送らない |

v0.10.0からの更新時はv0.14.0の実行ファイルを取得し、取得済みのHaas対話モデルとSilero VADを検証して再利用する。実録音40本の比較で対話モデルは句読点をより多く出力し、別の量子化比較でQ4_KはQ8_0よりピークRSSが約305MiB小さかった。測定条件と候補の比較は[ADR-036](../adr/036-haas-ja-dialogue-q4.md)。

旧Haas-ja-v1.0 Q4_KとAppleの比較では、M4・32GBでHaasワーカーのピークRSSは約473MiB。保存音声40本の推定CERはApple 2.27% / 旧Haas 8.45%、合成音声16本はApple 8.47% / 旧Haas 4.24%だった。判断と測定条件は[ADR-032](../adr/032-switchable-haas-and-apple.md)。

### Cohere Transcribe 2.0 / Nano

| 設定値 | 固定するQ4_Kの重み | バイト数 |
|---|---|---:|
| `cohere-2b` | `cohere-transcribe-2.1B-v2.0-Q4_K.gguf` | 1,223,161,888 |
| `cohere-nano` | `cohere-transcribe-456M-v2.0-Q4_K.gguf` | 266,591,104 |

両モデルともHaasと同じ録音・VAD・再認識・確定経路を使う。実行ファイルとSilero VADは共有し、固定リビジョンの認識モデルだけを個別に取得する。起動引数は `worker MODEL --threads 4 --language ja --transcript-mode verbatim`。認識要求の `keywords` は省略し、辞書は確定後の表記置換で適用する。モデル切替時は前のワーカーの終了を待ち、次に選んだモデルだけをロードする。[ADR-040](../adr/040-cohere-transcribe-2-models.md)

ワーカーが生成上限の `model_limit` を返した場合、部分本文を破棄し、送信したPCMをフレーム境界で二分して各区間を1回ずつ再認識する。再度上限に達した区間の本文は採用しない。1フレームは分割できないため再認識を省略する。後続の音声は同じワーカーへ送る。

### Haasの無発話対策とセッション用語

Haasの前でSilero VADを動かし、無音・雑音だけの窓を認識へ送らない。発話区間の前後160msを残し、文中の無発話区間は、句読点の手がかりとして残す。閾値0.4、最小発話32ms、終端の無音320ms。小声の判定用信号だけを8倍にし、認識と保存に渡す元の音量は変えない。これらは自動の固定値で、設定項目はない。人の声に近い息や相づちをすべて除けるわけではない。

録音開始時に、入力先のOrca / Zed / ターミナルから解決したフォルダを使う。ClaudeのプロジェクトログとCodexの読み取り専用セッション索引から、同じフォルダで15分以内に更新されたセッションを探す。候補が1つだけなら末尾256KiBの直近12発言から、英字の名称とインラインコードの短い用語を最大12語取り出す。コードブロック・URL・パス・ツール出力は対象外。並行セッション、対象不明、ログ未取得、形式不明、期限超過ではヒントなしにする。ローカルのLLMや追加学習は使わない。

用語取得はモデル準備と並行し、開始の中止で両方を取り消す。フォルダ取得は1500ms、候補抽出は150msが上限。パレットのフォルダ取得上限500msとは分ける。供給の成否・件数・時間だけを診断ログに残す。

ヒントは無音・検索・12秒の区切り・終了の確定時だけ渡す。途中表示の再認識はヒントなし。ヒントがない同一音声の確定は結果を再利用し、ヒントがあっても無発話の窓は認識しない。Haasのヒントは通常のデコードも併用するため、途中結果のたびに有効にするとCPU時間が増える。ヒントは強制置換ではなく、正しい表記を保証しない。

C ABI v4のspeech.cppライブラリをアプリと同じ署名で同梱する。Apple DevelopmentとDeveloper IDではHardened Runtimeとライブラリ検証を有効にし、Team IDのないアドホック署名ではHardened Runtimeを付けない。署名時に元のフラグも消す（[開発手順](../development.md#配布物と署名)）。VADモデルは固定リビジョン・SHA256で取得する。CPU用VADの初期化ではMetalのデバイス登録を止め、Haasの子プロセスを起動する前に環境を戻す。ライブラリとモデルを単独で読み込む測定では、不要なMetal初期化を含む従来の約84MiBに対し、CPUだけではphysical footprintの増分は約4MiBだった。Vox全体の使用量ではない。重みのファイルサイズは実行時メモリではない。Pythonは本体の実行に使わない。

### Apple `SpeechTranscriber`（macOS 26 / ja_JP）

| 項目 | 値 |
|---|---|
| API | `Speech` framework の `SpeechAnalyzer` + `SpeechTranscriber`（macOS 26 で追加） |
| ロケール | `ja-JP`（`supportedLocales` に実在することを実測で確認済み） |
| モデルの置き場所 | OS が管理する別プロセス。Vox のバイナリとプロセス RSS には含まれないが、OS 側のメモリは使う |
| 初回のダウンロード | 必要。約 24 秒。一度入れば以後は不要（`AssetInventory` の状態が `installed` になる） |
| 実行先 | OS が選ぶ。Vox からは指定しない |
| ネットワーク | 初回のモデル取得のときだけ。以後は完全ローカル |

### 必須の設定 — `.fastResults`

```swift
SpeechTranscriber(
  locale: ja-JP,
  transcriptionOptions: [],
  reportingOptions: [.volatileResults, .fastResults],   // ← .fastResults が必須
  attributeOptions: []
)
```

**`.fastResults` がないと、`finalize` を呼ぶか入力が終わるまで結果を一切出さない。**
これは M0 の実験で確定させた事実で、ドキュメントには書かれていない。詳細は
[ADR-007](../adr/007-latency-measurement-method.md)（測定記録は非公開）。

### 実測した性能

| 指標 | 値 | 測り方 |
|---|---|---|
| 初出遅延（喋り始めてから最初の文字まで） | **0.78〜1.53 秒** | 約 1 秒周期の tick 待ち。周期を変える API は見つかっていない |
| 確定処理（finalize）| 約 75〜210ms | 発話が長いほど伸びる |
| 発話終了 → 挿入完了 | **166 / 244 / 316 / 570 / 692ms**（実測 5 回） | 看板指標。目標は 300ms、許容 500ms |
| 日本語 CER | **ライブ 3.0% / ファイル 1.0%**（推定） | デバッグ録音 40 本、エージェントが作った推定正解。ファイルの値は下限（[ADR-030](../adr/030-apple-vocabulary-hints-not-adopted.md)） |

初出遅延が約 1 秒あるのは Apple の性質で、変えられない。だから「速さ」の看板を
**発話終了 → 挿入完了**に移した（[ADR-010](../adr/010-speed-metric-axis-a-apple.md)）。最初の 1 秒は「聞いています」表示で埋めている。

### Apple の API でできないこと

**語彙を渡す口はあるが、`SpeechTranscriber` には効かない（[ADR-030](../adr/030-apple-vocabulary-hints-not-adopted.md)）。**

`AnalysisContext.contextualStrings` は渡せるが、実発話 100 本で出力を 1 文字も変えなかった。
カスタム言語モデル（`SFCustomLanguageModelData`）は `DictationTranscriber` にしか載らず、その `DictationTranscriber` は CER が 15 ポイント悪い。
そのため「末尾」が「松尾」になる、「形態素解析」が「携帯素解析」になる、といった誤りは
**認識後のテキストを置換する**しか手がない（[05 テキスト後処理](05-text-postprocessing.md)の L2）。

これが後述の「モデルのアダプター化」を検討する理由になっている。

---

## 速報レーンの選定 — Apple に決定

以下は比較時の記録。結論は Apple `SpeechTranscriber` + `.fastResults` で、根拠は
[ADR-010](../adr/010-speed-metric-axis-a-apple.md)（測定記録は非公開）。

| 案 | 実体 | 日本語精度 | 初出遅延 | 待機コスト |
|---|---|---|---|---|
| **A（採用）** | Apple `SpeechTranscriber` (macOS 26, ja_JP) | 疑似音声で CER 0.158 / 0 / 0（傾向のみ。正式値は自作コーパス待ち） | `.fastResults` モード: **782〜1446ms**（ファイル給餌）/ **1530ms**（ライブ、1 サンプル）。約 1s 周期の tick 待ち。自然モードは発話中に発火しない | **モデルがアプリのメモリ空間外**。初回のみ約 24s の DL が必要 |
| **B（フォールバック）** | FluidAudio `Nemotron-...-Multilingual-CoreML` | FLEURS ja CER 13.79% @2.24s / 14.61% @0.56s | **560ms が下限** | 672MB / peak RSS 141〜142MB |

**A を採った理由**は 3 つあります。

1. **待機コストが構造的に勝つ。** WWDC25 で「モデルはアプリのメモリ空間外で動き、アプリの download / storage / runtime memory を増やさない」と明言されています。常駐 0.6B モデルが 2 個から 1 個に減ります
2. **volatile → final の上書きが OS 側に実装済み。** `.volatileResults` を有効にすると「realtime guesses」を出し、音声が増えた時点で finalized が earlier results を置き換えます。二段化の片方が既製品で手に入る
3. **B には 560ms の床がある。** FluidAudio の `NemotronChunkSize` は 2240 / 1120 / 560ms の 3 値のみ。上流 NVIDIA は 80 / 160 / 320ms も持っていますが、CoreML 変換版では使えません

**A の残る不安は、日本語 CER の公表値が存在しないこと。** 英語 LibriSpeech では WER 2.12% で Whisper Small (3.74%) を上回りますが、これを日本語の根拠には使えません。実発話コーパスでの CER 実測は残件です。

実在証明について（2026-09-02 訂正）。初版では `Kuberwastaken/megaphone` を「真のストリーミング」の実例として挙げたが、
ソースを確認した結果 **megaphone は `reportingOptions: []` で未確定結果を購読しておらず、停止時に全文を返す実装**だった
（参照実装の差分収集 E4、非公開の測定記録）。発話中に未確定テキストを表示している参照実装は **Apple 公式サンプル (WWDC25-277) のみ**。

## 確定レーン — 未実装。採用モデルは決定済み

`FluidInference/parakeet-0.6b-ja-coreml` (`nvidia/parakeet-tdt_ctc-0.6b-ja` の CoreML 変換)。
決定の根拠は [ADR-003](../adr/003-confirm-lane-parakeet-ja.md)。本体への組み込みは未着手。

| 指標 | 値 |
|---|---|
| JSUT basic5000 CER | 平均 6.88% / **中央値 4.08%** |
| FLEURS ja CER | 10.29% |
| 平均レイテンシ | 208.8ms |
| RTFx | 28.9× (M2) |
| 実行先 | ANE |
| ライセンス | CC-BY-4.0 |

独立した外部ベンチ (HEROZ, A100) でも、**ローカル実行・低 RTF・JSUT 最良の交点**がこのモデルでした
(JSUT CER 6.60 / RTF 0.01〜0.03。whisper-large-v3 は 7.01 / RTF 0.15〜0.23)。

中央値 4.08% が平均 6.88% を大きく下回るのは、「ほとんどの発話はかなり正確で、一部の難発話が平均を押し上げている」
という分布を意味します。辞書と訂正（[05](05-text-postprocessing.md)）が効くのはこの裾の部分で、機能配置として噛み合っています。

## フォールバック候補 — Nemotron（実装していない）

**Nemotron 3.5 Streaming Multilingual 0.6B（FluidAudio 経由の CoreML）。**

| 項目 | 値 |
|---|---|
| 日本語 CER | FLEURS 13.79%（Apple より劣る見込み） |
| 初出遅延 | 0.74〜1.5 秒（Apple とほぼ同じ。チャンクの下限が 560ms） |
| 常駐メモリ | 約 142MB（Apple は 0） |
| **語彙バイアス** | **公開 API がある**（`VocabularyBoostingSession` / `NemotronVocabularyBias.setCustomVocabulary`） |

**このモデルの唯一の優位は最後の 1 行。** 辞書をデコード段で効かせられる可能性がある。
ただし内部が英語のストップワード前提なので、**日本語で機能するかは未検証**。

M0 の測定ハーネス（`vox-m0`）には Apple と Nemotron の両方が実装済みなので、比較はいつでもできる。

## モデルのアダプター化

以下はAppleとNemotronの切替を見送った時点の記録。[ADR-018](../adr/018-no-engine-switch.md)

現行の実装では `SpeechLane` が `SpeechRecognizer` を使い、Appleとspeech.cppを切り替える。[ADR-032](../adr/032-switchable-haas-and-apple.md) / [ADR-040](../adr/040-cohere-transcribe-2-models.md)

**本当の価値は「辞書がデコード段で効くモデルを試せること」**にある。認識後の置換（[05](05-text-postprocessing.md) の L2）より原理的に強い。
Apple の語彙指定は `SpeechTranscriber` に効かないので（[ADR-030](../adr/030-apple-vocabulary-hints-not-adopted.md)）、Apple のままではこの道が閉じている。

当時は `SpeechLane` がAppleに直結していた。
やるなら `SpeechEngine` プロトコル（`start` / `feed` / `finalize` / `results`）を切り出し、Apple と Nemotron の 2 実装を置く。
M0 のハーネスに両方あるので、そこから移植できる。

**着手の判断は、コーパス 100 文の CER を測ってから。** Apple の実発話精度が十分なら、
142MB の常駐を足してまで辞書のために切り替える価値があるかは別の話になる。

## 却下したもの

| 却下 | 理由 |
|---|---|
| **Parakeet TDT v3** | **日本語 CER 159%**（macparakeet の M4 Pro 実測）。公式カードは欧州 25 言語のみで日本語非対応。FluidAudio と vocamac の README が「ja 対応」と書いているのは**誤り**。混同事故が実際に起きているモデル |
| **Whisper 系すべて（速報）** | 30 秒固定窓・チャンクごとのエンコーダ再計算・hallucination。**短いチャンクを頻繁に投げるのが最も hallucinate しやすい入力形式**という構造的ジレンマ。`whisper_streaming` の報告遅延は英語で 3.3s |
| **Whisper Tiny** | 上記に加え精度。日本語 CER の実測は見つからず |
| **kotoba-whisper v2.x** | 日本語精度は良い (JSUT 7.36) が Whisper 系でストリーミング不可。バッチ書き起こしなら第一候補 |
| **Cohere Transcribe** | FLEURS ja CER 5.56% は全候補中最良だが **peak RSS 約 11.6GB / 約 11× realtime**。常駐要件と正面衝突 |
| **Qwen3-ASR 0.6B（速報）** | CoreML 版あり・日本語も良好だが **RTFx 2.8〜4.5×**（Nemotron の 84× に対し 20〜30 倍遅い）。確定レーンの代替候補としてのみ |
| **Voxtral-Mini-4B-Realtime** | 真のストリーミングで ja WER 9.59%@480ms は魅力的だが **4B・GPU 前提**。CoreML 変換なし |
| **SenseVoice Small** | 241MB / RAM 0.5GB / ja 対応で最軽量だが**ストリーミング非対応** |
| **sherpa-onnx（速報）** | 公式ドキュメントに**日本語 online モデルが 0 件**。非公式の多言語 streaming zipformer 1 本のみで動作未検証。ANE も使えない |
| **ReazonSpeech** | k2 / nemo / espnet **全版が非ストリーミング**。2024-08 に streaming 版を予告したが未リリース。確定レーン候補としては JSUT 6.45% で有力 |
| **parakeet-mlx / mlx-audio** | MLX は **GPU で ANE を使わない**。加えて Python 常駐が R8 に反する |
| **NVIDIA NeMo を Mac で直接** | `triton` に Apple Silicon wheel がなく導入で詰まる。MPS は未実装 op のフォールバック前提。**モデル変換用途に限る** |

### 2026-09-23 に更新した事実

FluidAudio v0.16.1 時点の再確認（判断は変わらず、数字と前提だけ更新）。

- **Nemotron の日本語 CER は動いていない。** FLEURS 全 test split の 2026-06-28 再測定（Apple M2 / int8 / ja n=650）で
  **560ms 14.27% / 1120ms 13.79% / 2240ms 13.78%**。上の表の「14.61% @0.56s」はこの値に置き換わる。
  精度はチャンクを大きくするほど単調に良くなるので、速報レーンが欲しい短いチャンクほど悪い
- **560ms では句読点が薄くなる。** 長い連続発話で、最初は普通に打つ読点・句点がセッションが進むにつれ疎になる
  （語そのものは WER 中立）。上流の推奨は「句読点が要るなら 1120ms 以上」。貼り付けた本文がそのまま残る
  音声入力では句読点が要件なので、実用チャンクは 1120ms 以上になり、遅延は Apple に対してさらに不利になる
- **語彙バイアスの「日本語で機能するかは未検証」は半分古い。** Nemotron にデコード段のバイアス
  （greedy RNN-T の中で部分一致した語を延ばすトークンに log-prob ボーナス）が入り、
  **CJK の分岐が明文化された**（2 文字以上を対象、単語境界に依存しない照合）。英語ストップワード前提という
  設計上の阻害要因は解消している。ただし誤爆の実測は英語コーパスだけで、**日本語での効果と誤爆は依然未測定**。
  greedy なので一度誤爆すると取り消せない
- **parakeet-ja の RTFx は上流の 2 文書で食い違う。** `Benchmarks.md` は 28.9x（上の確定レーンの表と一致）、
  `Models.md` は 10.8x。どちらが現在のビルドかは公開情報では決められないので、
  「モデル比較条件の統一」の測定で潰す。CER は 6.88% / 6.85% でほぼ一致している
- **WhisperKit は検討材料を持っていない。** OSS 側は Whisper（tiny / base / small / large-v3）だけで日本語専用モデルがなく、
  リアルタイム認識と custom vocabulary は有償の Pro SDK 側の機能である
- **ReazonSpeech のストリーミング版は依然未リリース**（v3.0.0、2026-01-15）。[ADR-003](../adr/003-confirm-lane-parakeet-ja.md) の見直しの条件は満たされていない

## 関連する記録の場所

| 知りたいこと | 見る場所 |
|---|---|
| なぜ Apple を選んだか、何を却下したか | [ADR-010](../adr/010-speed-metric-axis-a-apple.md)、[ADR-003](../adr/003-confirm-lane-parakeet-ja.md) |
| Nemotronへの切替を見送った理由 | [ADR-018](../adr/018-no-engine-switch.md) |
| `.fastResults` を突き止めた経緯（誤った仮説 3 つと反証） | [ADR-007](../adr/007-latency-measurement-method.md)（測定記録は非公開） |
| 遅延と CER の生データ | 非公開（端末情報を含むため公開リポジトリに含めない） |
| 二段構成（速報 + 確定）の設計 | [01 要件](01-requirements.md) |
| 出典の一覧 | [references](references.md) |
