# ADR 索引

重要な意思決定はここに ADR（Architecture Decision Record）として残す。**決定を変えるときは既存 ADR を書き換えず、新しい ADR を切って旧 ADR の状態を Superseded にする。**

| 番号 | 決定 | 状態 |
|---|---|---|
| [ADR-0001](0001-performance-first-with-numeric-budgets.md) | 性能を最優先とし、数値目標で管理する | Accepted |
| [ADR-0002](0002-core-platform-split-zero-copy-boundary.md) | コア／プラットフォーム分離と、境界でのゼロコピー | Accepted |
| [ADR-0003](0003-fragmented-mp4-finalize-o1.md) | フラグメントMP4で録画中に多重化し、保存（確定）を O(1) にする | Accepted |
| [ADR-0004](0004-bounded-queues-drop-video-protect-memory.md) | 全キュー有界。過負荷時は映像を落としてメモリを守る | Accepted |
| [ADR-0005](0005-fps30-native-resolution.md) | fps既定30（落とし目）、解像度は落とさない（等倍） | Accepted |
| [ADR-0006](0006-macos15-minimum-mic-in-sck-stream.md) | 対象下限は macOS 15。マイクも ScreenCaptureKit の同一ストリームで取る | Accepted |
| [ADR-0007](0007-quality-based-vbr-bitrate.md) | ビットレートは品質ベースVBR（上限つき）。見積りは画面コンテンツの実測に基づく | Accepted |
| [ADR-0008](0008-system-audio-via-sck-no-virtual-driver.md) | 相手の声は ScreenCaptureKit のシステム音声取得で取る（仮想ドライバ不要） | Accepted |
| [ADR-0009](0009-ci-minutes-conservation-free-plan.md) | CI は無料枠の分数を節約する（Linux はパス限定の自動実行、macOS は手動実行のみ） | Accepted |
| [ADR-0010](0010-capture-target-and-mic-selection.md) | 録画対象とマイクはアプリ内で列挙して選択し、開始時に再解決する | Accepted |
| [ADR-0011](0011-thumbnail-target-picker.md) | 対象選択UIをサムネイルピッカー（別パネル＋SCScreenshotManager）にする | Accepted |
| [ADR-0012](0012-bpp-coefficient-003-measured.md) | 画質係数（bpp）の既定値を実測比較で 0.03 に決定する | Accepted |
| [ADR-0013](0013-live-preview-and-audio-diagnostics.md) | 録画前のライブプレビュー（映像＋マイク波形）を本番と同じ SCStream 方式で出し、音声診断ログを残す | Accepted |

未決事項（ADR化は決定してから）: SPEC.md §11 の D2 の最終確認状況、D3（音声トラック分離かミックスか）、D5（保存先・命名規則）。
