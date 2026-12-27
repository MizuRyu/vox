# README の画面例

- `settings.png`: 本体と同じ `SettingsView` を合成設定・架空のマイク情報・架空の辞書（2 行）でオフスクリーン描画したもの。
- `hud-example.png`: 本体と同じ `TranscriptEditor` に合成文を入れ、周囲の HUD を再現したイメージ。実行中画面のキャプチャではない。
- `vox-demo-ja.mp4` / `.gif` / `.png`: 現行仕様（ファイル検索・会話用語ヒント除外）の日本語版 26 秒紹介動画・README 用 GIF・アウトロ静止画（HTML/CSS + Playwright 決定論的描画で生成）。
- `vox-demo-en.mp4` / `.gif` / `.png`: 英語の旧版。同じ日本語音声入力の操作を、英語の説明文で紹介する。

録音・入力監視・前面アプリの取得・スクリーンキャプチャは行わない。個人の設定ファイル・辞書・発話履歴を読み込まない。キーは変更例として cmd+opt+space を表示し、製品の既定値とは区別する。

再生成:

```sh
swift run vox-doc-images
```

出力先の変更は `swift run vox-doc-images /path/to/output`。実装は `Sources/VoxDocImages/main.swift`。
アイコンは提供されたコンセプト画像から抽出した透過 PNG を採用した。画像生成後に alpha 0〜255 を確認済み。元ファイルと由来は [Resources](../Resources/README.md) を参照。

紹介動画は別リポジトリ`product-movie`の`examples/vox/movie.json`から生成する。標準の配置はVoxと同じ親フォルダの`../product-movie/`。ツールのREADMEに必要な環境と編集手順を記載している。

```sh
uv run --no-project python ../product-movie/build.py --config ../product-movie/examples/vox/movie.json --output images
uv run --no-project python ../product-movie/build.py --config ../product-movie/examples/vox/movie.json --output images --check
```

合成文・架空の入力欄とファイルを使い、音楽も波形から合成する。
