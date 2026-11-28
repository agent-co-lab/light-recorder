import CoreMedia
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit のラッパ（SPEC.md §10 の Mac 側キャプチャ）。
///
/// 1本の SCStream から「画面＋システム音声＋マイク」を取得する（ADR-0006 / ADR-0008）。
/// - 画面: CMSampleBuffer（実体は IOSurface）をそのまま VideoEncoder へ渡す。
///   ここでピクセルを取り出したりコピーしたりは一切しない（ADR-0002）。
/// - システム音声: capturesAudio（OSの出力ミキサ段で取得。音源アプリ不問）。
/// - マイク: captureMicrophone（macOS 15+。システム音声と同一ストリーム＝同一時計）。
final class CaptureEngine: NSObject {
    /// 完全な映像フレームが届いたとき（引数は SCK が出した CMSampleBuffer そのもの）
    var onVideoFrame: ((CMSampleBuffer) -> Void)?
    /// システム音声（相手の声）の PCM サンプル
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    /// マイク（自分の声）の PCM サンプル
    var onMicrophone: ((CMSampleBuffer) -> Void)?
    /// ストリームがエラーで止まったとき
    var onError: ((Error) -> Void)?

    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "jp.lightrec.capture.video")
    private let audioQueue = DispatchQueue(label: "jp.lightrec.capture.audio")
    private let micQueue = DispatchQueue(label: "jp.lightrec.capture.mic")

    /// 共有可能コンテンツを取得し、メインディスプレイを返す。
    /// 画面収録の許可がない場合はここで throw する（呼び出し側で案内表示に使う）。
    func fetchMainDisplay() async throws -> (content: SCShareableContent, display: SCDisplay) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }
        return (content, display)
    }

    /// ストリームを開始する。display は fetchMainDisplay() で得たもの。
    func start(display: SCDisplay) async throws {
        // 自アプリ（録画アプリ自身）を映像から除外はしないが、音は除外する
        // （自アプリの通知音・再生音の回り込み防止、ADR-0008）。
        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        // 解像度は等倍（D1）。SCDisplay の width/height はピクセル単位。
        config.width = display.width
        config.height = display.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Settings.fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = Settings.captureQueueDepth
        config.showsCursor = true
        // システム音声（相手の声）
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Settings.audioSampleRate
        config.channelCount = Settings.audioChannels
        // マイク（自分の声）を同一ストリームで取る（macOS 15+、ADR-0006）
        config.captureMicrophone = true
        // TODO(実機確認): マイクのデバイス指定は config.microphoneCaptureDeviceID で
        // 行えるはずだが、渡すべき ID の形式（AVCaptureDevice.uniqueID と同一か）を
        // 実機で確認するまでは未設定（＝システム既定のマイク）にする。
        // FR-03 のデバイス選択はこの確認後に実装する。

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: micQueue)
        self.stream = stream
        try await stream.startCapture()
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }
}

enum CaptureError: Error {
    case noDisplay
}

// MARK: - SCStreamOutput

extension CaptureEngine: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            // 完全なフレームだけを先へ渡す（Apple 公式サンプルと同じ判定）。
            // idle / blank 等は「ドロップ」ではなく元々中身のない通知なので数えない。
            guard isCompleteFrame(sampleBuffer) else { return }
            onVideoFrame?(sampleBuffer)
        case .audio:
            onSystemAudio?(sampleBuffer)
        case .microphone:
            onMicrophone?(sampleBuffer)
        @unknown default:
            return
        }
    }

    /// SCStreamFrameInfo の status が .complete かどうか。
    /// 添付情報が取れない場合は安全側に倒して「完全」とみなす（録画を止めない）。
    private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let statusRaw = first[SCStreamFrameInfo.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return true
        }
        return status == .complete
    }
}

// MARK: - SCStreamDelegate

extension CaptureEngine: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
