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
    /// 値は Issue #31 の実測比較（2026-11-29、ADR-0012）で決定した。
    /// 当初の 0.08 は実測根拠のない初期値だったが、全画面（3024×1964）で
    /// 0.08／0.05／0.03 を録り比べ、0.03 でも文字が読めることをユーザーが
    /// 実機で確認したため、「文字が読める下限」として 0.03 を既定にした。
    static let videoBitsPerPixel = 0.03

    /// 画質係数の実験用上書き（Issue #31）の UserDefaults キー。
    /// `defaults write <Bundle ID> LightRecVideoBitsPerPixel -float 0.05` の
    /// ように設定すると、アプリを再ビルドせずに係数を切り替えて録り比べ
    /// できる。通常運用では設定しない（未設定なら既定値がそのまま使われる）。
    static let videoBitsPerPixelOverrideKey = "LightRecVideoBitsPerPixel"

    /// 上書き値の上限。これを超える値は異常値として既定へフォールバック
    /// する（実験域 0.03〜0.08 に対して十分な余裕を持たせた値）。
    static let videoBitsPerPixelOverrideMax = 1.0

    /// 画質係数の決定結果（録画セッション開始時に1回だけ解決する、Issue #31）。
    struct ResolvedVideoBitsPerPixel {
        /// 実際に使う係数
        let value: Double
        /// 係数の出所
        let source: Source
        /// UserDefaults に入っていた生値（未設定なら nil）。
        /// 異常値フォールバック時のログ用。
        let rawOverride: Double?

        enum Source {
            /// 上書きなし。既定値を使った
            case builtin
            /// UserDefaults の上書きを使った
            case userDefaultsOverride
            /// 上書きがあったが異常値のため既定へフォールバックした
            case invalidOverrideFallback
        }

        /// ログ用の出所表記（開始ログ・確定ログで共通に使う）
        var sourceLabel: String {
            switch source {
            case .builtin: return "default"
            case .userDefaultsOverride: return "override"
            case .invalidOverrideFallback: return "override-invalid-fallback"
            }
        }
    }

    /// 画質係数を決定する。録画セッションごとに開始時1回だけ呼ぶこと
    /// （録画中の変更は次のセッションから効く。アプリ再起動は不要）。
    /// UserDefaults に有効な上書き（有限で 0 より大きく上限以下）があれば
    /// それを使い、異常値なら既定へフォールバックする。
    static func resolveVideoBitsPerPixel(
        defaults: UserDefaults = .standard
    ) -> ResolvedVideoBitsPerPixel {
        guard let raw = defaults.object(forKey: videoBitsPerPixelOverrideKey) as? Double else {
            return ResolvedVideoBitsPerPixel(value: videoBitsPerPixel, source: .builtin, rawOverride: nil)
        }
        guard raw.isFinite, raw > 0, raw <= videoBitsPerPixelOverrideMax else {
            return ResolvedVideoBitsPerPixel(value: videoBitsPerPixel, source: .invalidOverrideFallback, rawOverride: raw)
        }
        return ResolvedVideoBitsPerPixel(value: raw, source: .userDefaultsOverride, rawOverride: raw)
    }

    /// 解像度連動で求めた平均ビットレートの下限 [bit/s]。
    /// 小さいウィンドウでも文字の可読性を保つための床。
    static let videoMinBitRateBps = 2_000_000

    /// 解像度連動で求めた平均ビットレートの上限 [bit/s]。
    /// 巨大な画面でもファイルサイズが際限なく太らないための天井。
    static let videoMaxBitRateBps = 32_000_000

    /// 平均ビットレート目標 [bit/s] を出力寸法と画質係数から決める
    /// （解像度連動、ADR-0007）。係数はセッション開始時に解決した値を
    /// 呼び出し側（Recorder 経由で VideoEncoder）が明示的に渡す（Issue #31）。
    static func videoAverageBitRateBps(width: Int, height: Int, bitsPerPixel: Double) -> Int {
        let raw = Double(width) * Double(height) * Double(fps) * bitsPerPixel
        return Int(min(max(raw, Double(videoMinBitRateBps)), Double(videoMaxBitRateBps)))
    }

    /// 瞬間ビットレート上限 [byte/s]（DataRateLimits の1秒窓）。
    /// 平均の1.5倍とし、画面遷移の瞬間にだけビットを許して平常時のサイズ増を抑える。
    /// 平均と同じ係数で算出すること（係数が食い違うと窓だけ既定係数基準になる）。
    static func videoDataRateLimitBytesPerSecond(width: Int, height: Int, bitsPerPixel: Double) -> Int {
        Int(Double(videoAverageBitRateBps(width: width, height: height, bitsPerPixel: bitsPerPixel)) / 8.0 * 1.5)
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
