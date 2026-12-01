# lightrec — 軽量Web会議レコーダ（コア試作）

OBS代替の単機能レコーダ。設計は [SPEC.md](SPEC.md) が正本。
このリポジトリは **Linuxで動くコア試作** で、プラットフォーム依存部
（Mac: ScreenCaptureKit / VideoToolbox）は接口の向こう側に分離してある。

## 開発ルール（担当エージェント共通）

開発ルールの正本は [AGENTS.md](AGENTS.md)（SPEC.md 更新義務・ADR 運用・性能最優先・CI 節約など）。

## 構成

| モジュール | 役割 |
|---|---|
| `src/timeline.rs` | 時刻変換（原点・一時停止の切り取り）、音声クロックドリフト推定・補正 |
| `src/queue.rs` | 有界キュー。満杯時は待たずにドロップして数える（メモリ平坦の担保） |
| `src/stats.rs` | 常時計測カウンタ（ドロップ数、書込バイト、確保回数など） |
| `src/source.rs` | ダミー（合成）キャプチャ源。同期検証用のフラッシュ＋ビープを毎秒入れる |
| `src/encoder.rs` | ffmpeg子プロセス（FIFO経由でraw A/V入力、fMP4出力）。Mac本番ではVideoToolbox＋自前Muxerに差し替え |
| `src/session.rs` | 状態機械とスレッド統括、RSSサンプリング、確定時間の計測 |
| `src/main.rs` | CLI（record / bench） |

## 使い方

```sh
cargo build --release

# 実時間で10秒録画
./target/release/lightrec record --out out/test.mp4 --seconds 10

# 一時停止の検証（3秒時点で2秒止める→出力は8秒のまま）
./target/release/lightrec record --out out/pause.mp4 --seconds 8 --pause-at 3 --pause-for 2

# ドロップ方針の検証（書込を意図的に遅くする）
./target/release/lightrec record --out out/drop.mp4 --seconds 6 --slow-video-ms 50

# ベンチ（仮想120分をエンコーダの速さで流す。RSS推移をCSVへ）
./target/release/lightrec bench --out out/bench.mp4 --seconds 7200 --rss-csv out/bench-rss.csv

cargo test --release   # 単体テスト（Timeline / キュー / 状態機械）
```

## Macアプリの画面

メニューバーの ⏺ アイコンから開くポップオーバーが、アプリの UI の全部。

![LightRec のポップオーバー](docs/images/app-popover.png)

- **録画対象**: 録画される画面を LIVE でプレビュー表示（開いている間だけ）。下のチップ行をクリックするとサムネイルピッカーで画面全体／ウィンドウ／アプリを選べる（FR-18・FR-19）
- **マイク**: 使うマイクを選び、話すと音量に応じて波形が動く。音が届いていなければ警告が出る（FR-03・FR-19）
- **録画開始**: 押すとポップオーバーは閉じ、録画範囲に赤枠が出る。停止後は通常MP4への変換を確認できる

## Macアプリの起動手順

Mac アプリ（app-mac/）のビルド・署名・起動・権限付与までの最短手順は
[app-mac/README.md の「起動手順（最短）」](app-mac/README.md) にまとめてある。

## Macへの差し替えポイント

- キャプチャ: `SyntheticSource` → ScreenCaptureKit（画面＋システム音声、macOS 15+ならマイクも同一ストリーム）
- エンコード: ffmpeg子プロセス → VideoToolbox（IOSurfaceゼロコピー）
- 詳細は SPEC.md §3・§7.5・§10。

検証結果は [VERIFICATION.md](VERIFICATION.md) に記録する。
