import CoreGraphics
import Foundation

/// チューニング可能パラメータの一元管理（SPEC.md §8）。
/// パラメータを散らばらせず、ここだけを見れば性能への効き方が分かるようにする。
enum Settings {
    // MARK: キャプチャ

    /// 映像フレームレート上限（SPEC.md D1決定: 既定30、落とし目）
    static let fps: Int32 = 30

    /// ScreenCaptureKit のフレームキュー深さ。
    /// SPEC.md P3: キャプチャ→エンコーダ間の滞留は最大3枚。大きくすると
    /// エンコーダが詰まったときにメモリが増える方向に効く。
    static let captureQueueDepth = 3

    /// 画面は等倍で取る（D1決定: 解像度は落とさない）。縮小はここではなく
    /// SCStreamConfiguration の width/height を呼び出し側で変える場合のみ。

    // MARK: エンコーダ（VideoToolbox）

    /// 平均ビットレート目標 [bit/s]。ADR-0007: 品質ベースVBR（上限つき）。
    /// 会議画面は静止が多いため、実測（Meet 50分≈500MB≒1.3Mbps）より少し上に置く。
    /// 上げると: 文字が読みやすくなる代わりにファイルが太る。
    static let videoAverageBitRateBps = 4_000_000

    /// 瞬間ビットレート上限 [byte/s]（DataRateLimits の1秒窓）。
    /// 画面遷移の瞬間にだけビットを許し、平常時のサイズ増を抑える。
    static let videoDataRateLimitBytesPerSecond = 1_500_000

    /// キーフレーム間隔 [秒]。フラグメント間隔と一致させ、各フラグメントを
    /// 先頭キーフレームで完結させる（ADR-0003）。
    static let keyframeIntervalSeconds = 2.0

    // MARK: 音声

    static let audioSampleRate = 48_000
    static let audioChannels = 2
    /// AAC ビットレート [bit/s]（トラック毎）。SPEC.md §6: 2時間で約115MB/トラック。
    static let audioBitRateBps = 128_000

    // MARK: ファイル（フラグメントMP4）

    /// ムービーフラグメント間隔 [秒]（ADR-0003: 1〜2秒）。
    /// クラッシュ時に失うのは最大でこの長さまで（SPEC.md P6）。
    static let fragmentSeconds = 2.0

    // MARK: UI表示用の見積り（SPEC.md §6 の実測ベース）

    /// 映像＋音声2トラックの合計想定ビットレート [bit/s]。
    /// 開始前表示「想定ファイルサイズ／録画可能時間」の計算にだけ使う。
    static let estimatedTotalBitRateBps = 1_300_000 + 2 * audioBitRateBps

    /// 想定ファイルサイズ [byte]（録画秒数から）
    static func estimatedFileBytes(seconds: TimeInterval) -> Int64 {
        Int64(Double(estimatedTotalBitRateBps) / 8.0 * seconds)
    }

    // MARK: 録画対象の選択

    /// ウィンドウ一覧に出す最小の一辺 [pt]。これ未満の極小ウィンドウ
    /// （ツールチップや不可視の補助ウィンドウ等）は一覧から除外する。
    static let minimumWindowSidePoints: CGFloat = 100

    /// ウィンドウが属するスクリーンを特定できない場合の backingScaleFactor 既定値。
    /// Retina 前提の暫定値であり、実機で照合に失敗するケースがあれば見直す。
    static let defaultBackingScaleFactor: CGFloat = 2.0

    // MARK: 後変換（通常MP4へのリマックス）

    /// 変換後ファイル名の接尾辞: 元ファイル名 + この接尾辞 + ".mp4"。
    static let remuxedFileSuffix = "-standard"
}
