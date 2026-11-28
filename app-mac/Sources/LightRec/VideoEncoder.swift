import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// VideoToolbox（VTCompressionSession）による H.264 ハードウェアエンコード。
///
/// ゼロコピー経路（ADR-0002）:
/// ScreenCaptureKit が出した CMSampleBuffer から CVPixelBuffer（実体は IOSurface）を
/// 取り出し、その参照をそのまま VTCompressionSessionEncodeFrame に渡す。
/// このファイル内にピクセルデータを Data や配列へコピーする処理は存在しない
/// （色空間の変換が必要な場合は VideoToolbox が GPU 側で処理する）。
final class VideoEncoder {
    /// エンコード済みサンプル（H.264、フォーマット記述つき）が届くたびに呼ばれる。
    /// VT の内部キューから呼ばれるため、受け側で直列化すること（MovieWriter が担当）。
    var onEncodedSample: ((CMSampleBuffer) -> Void)?
    /// エンコードに失敗したフレーム数が増えたときに呼ばれる（ドロップ計数用、FR-10）
    var onFrameDropped: (() -> Void)?

    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32
    /// 画質係数（bpp）。セッション開始時に Recorder が解決した値を
    /// 受け取る（Issue #31: UserDefaults 上書きを含む）。ここでは
    /// UserDefaults を読まず、渡された値だけを使う。
    private let bitsPerPixel: Double

    init(width: Int, height: Int, bitsPerPixel: Double) throws {
        self.width = Int32(width)
        self.height = Int32(height)
        self.bitsPerPixel = bitsPerPixel

        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: self.width,
            height: self.height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: vtOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw VideoEncoderError.sessionCreationFailed(status)
        }
        session = created

        // リアルタイム用途: 遅延を抑え、フレーム並べ替え（Bフレーム）を無効化する。
        // 並べ替えを切ると「表示順＝デコード順」になり、書き出し側の処理も単純になる。
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: Settings.fps))

        // キーフレーム間隔（フラグメント間隔と一致させる、ADR-0003）
        let maxKeyFrameInterval = Int(Double(Settings.fps) * Settings.keyframeIntervalSeconds)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: maxKeyFrameInterval))
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: Settings.keyframeIntervalSeconds))

        // 品質ベースVBR＋上限（ADR-0007）: 平均目標と、1秒窓の瞬間上限を併用する。
        // ビットレートは自寸法（＝録画対象の実ピクセル）から解像度連動で決める
        // （Issue #1: 固定値では Retina 級の面積でビット不足になり低画質に見える）。
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: Settings.videoAverageBitRateBps(width: width, height: height, bitsPerPixel: bitsPerPixel)))
        let dataRateLimits: [NSNumber] = [
            NSNumber(value: Settings.videoDataRateLimitBytesPerSecond(width: width, height: height, bitsPerPixel: bitsPerPixel)),
            NSNumber(value: 1.0),
        ]
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(created)
    }

    deinit {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
    }

    /// 1フレームをエンコードする。pixelBuffer は SCK 由来のものをそのまま渡すこと。
    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, duration: CMTime) {
        guard let session else { return }
        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: nil,
            sourceFrameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        if status != noErr {
            onFrameDropped?()
        }
    }

    /// 残っているフレームをすべて吐き出してからセッションを閉じる。
    func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }
}

enum VideoEncoderError: Error {
    case sessionCreationFailed(OSStatus)
}

/// VTCompressionSession の出力コールバック（C 関数ポインタとして渡すため自由関数にする）。
private func vtOutputCallback(
    refCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard let refCon else { return }
    let encoder = Unmanaged<VideoEncoder>.fromOpaque(refCon).takeUnretainedValue()
    guard status == noErr, let sampleBuffer else {
        if status != noErr {
            encoder.onFrameDropped?()
        }
        return
    }
    encoder.onEncodedSample?(sampleBuffer)
}
