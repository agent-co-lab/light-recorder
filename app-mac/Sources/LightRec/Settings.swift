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

    /// 1ピクセル・1フレームあたりのビット数（画面コンテンツ向け係数）。
    /// 平均ビットレートは「幅×高さ×fps×この係数」で解像度連動に決める
    /// （Issue #1、ADR-0007 の品質ベースVBR）。固定値だと Retina 級の面積に
    /// 対してビットが不足し、文字が潰れて低画質に見えるため連動させる。
    /// 上げる = 文字が鮮明になるがファイルが太る。下げる = ファイルは細るが
    /// 文字の多い画面で潰れやすくなる。
    static let videoBitsPerPixel = 0.08

    /// 解像度連動で求めた平均ビットレートの下限 [bit/s]。
    /// 小さいウィンドウでも文字の可読性を保つための床。
    static let videoMinBitRateBps = 2_000_000

    /// 解像度連動で求めた平均ビットレートの上限 [bit/s]。
    /// 巨大な画面でもファイルサイズが際限なく太らないための天井。
    static let videoMaxBitRateBps = 32_000_000

    /// 平均ビットレート目標 [bit/s] を出力寸法から決める（解像度連動、ADR-0007）。
    static func videoAverageBitRateBps(width: Int, height: Int) -> Int {
        let raw = Double(width) * Double(height) * Double(fps) * videoBitsPerPixel
        return Int(min(max(raw, Double(videoMinBitRateBps)), Double(videoMaxBitRateBps)))
    }

    /// 瞬間ビットレート上限 [byte/s]（DataRateLimits の1秒窓）。
    /// 平均の1.5倍とし、画面遷移の瞬間にだけビットを許して平常時のサイズ増を抑える。
    static func videoDataRateLimitBytesPerSecond(width: Int, height: Int) -> Int {
        Int(Double(videoAverageBitRateBps(width: width, height: height)) / 8.0 * 1.5)
    }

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

    // MARK: 対象ピッカーのサムネイル（FR-18）

    /// ピッカーのカード用サムネイルの撮影幅 [px]（高さは対象のアスペクト比で決まる）。
    /// カード表示幅（約200pt）の2倍強を見た値で、Retina でも粗くならず、
    /// 一覧分をまとめて撮っても撮影・保持コストが過大にならない程度に抑える。
    static let thumbnailMaxWidth = 480

    /// ポップオーバーのチップ行サムネイルの撮影幅 [px]（表示は 56×36pt）。
    /// 表示サイズの約4倍で、Retina 表示でも輪郭が潰れない程度。
    static let chipThumbnailMaxWidth = 224

    // MARK: 対象ピッカーのウィンドウサイズ（FR-18 / Issue #22 → #25）

    /// ピッカーの既定サイズの決め方（Issue #25）: 開くディスプレイの
    /// フレームの縦・横それぞれこの割合を既定サイズとする。固定値
    /// （初版 約700×520 → Issue #22 で約880×620）ではディスプレイの
    /// 大きさに追随できないため相対指定に変更した。実際の算出は
    /// TargetPickerWindowController がピッカーを開くたびに行う。
    static let pickerScreenSizeFraction: CGFloat = 0.8

    /// スクリーンが特定できない場合の既定サイズ [pt] のフォールバック
    /// （Issue #22 の固定値と同等。通常経路では使われない）。
    static let pickerFallbackWidth: CGFloat = 880
    static let pickerFallbackHeight: CGFloat = 620

    /// ピッカーの最小サイズ [pt]（リサイズの下限。初版の既定サイズ相当）。
    static let pickerMinWidth: CGFloat = 700
    static let pickerMinHeight: CGFloat = 500

    // MARK: 対象ピッカーのグリッド（FR-18 / Issue #25）

    /// 適応グリッドのカード最小幅 [pt]（画面全体タブ）。固定列数をやめ、
    /// ウィンドウ幅からこの最小幅で入るだけ列を並べる（LazyVGrid の
    /// adaptive 配置）。画面全体カードはサムネイルが主役のため大きめ。
    static let pickerDisplayCardMinWidth: CGFloat = 360

    /// 適応グリッドのカード最小幅 [pt]（ウィンドウ／アプリタブ）。
    static let pickerCardMinWidth: CGFloat = 230

    // MARK: 後変換（通常MP4へのリマックス）

    /// 変換後ファイル名の接尾辞: 元ファイル名 + この接尾辞 + ".mp4"。
    static let remuxedFileSuffix = "-standard"

    // MARK: 後変換の所要時間見積り（Issue #3: 完了ダイアログの推定時間表示）

    /// 推定の固定分 [秒]。セッション生成やファイルの開閉など、サイズに
    /// 比例しない部分の見込み。
    static let remuxEstimateBaseSeconds = 1.0

    /// パススルー変換の想定スループット [byte/s]。
    /// ストリームコピーはディスクの逐次読み書き律速で、内蔵SSDなら数百MB/s
    /// 出るが、外付け・低速メディアも見て保守的に置いた暫定値。
    /// 実測したらこの値を調整すること（Issue #3 の受け入れ条件）。
    static let remuxEstimateBytesPerSecond: Double = 100_000_000

    /// 推定変換時間 [秒]（ファイルサイズから）。
    static func estimatedRemuxSeconds(fileBytes: Int64) -> TimeInterval {
        remuxEstimateBaseSeconds + Double(fileBytes) / remuxEstimateBytesPerSecond
    }

    /// 推定時間の表示整形（例: 約10秒／約2分）。見込みなので切り上げ基調で簡潔に。
    static func formatRemuxEstimate(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return "約\(max(1, Int(seconds.rounded(.up))))秒"
        }
        return "約\(Int((seconds / 60).rounded(.up)))分"
    }
}
