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

    /// 共有可能コンテンツ（ディスプレイ／ウィンドウ／実行中アプリ）を取得する。
    /// 画面収録の許可がない場合はここで throw する（呼び出し側で案内表示に使う）。
    /// onScreenWindowsOnly は false にする: 他の Space にあるウィンドウも
    /// 一覧と開始時解決の対象に含める（Mission Control に出る実ウィンドウは
    /// どの Space にあっても選べるようにする、Issue #27）。疑似ウィンドウの
    /// 除外は CaptureTargetCatalog.usableWindows のフィルタ側で行う。
    static func fetchShareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    /// ストリームを開始する。
    /// - target: 解決済みの録画対象（CaptureTargetResolver で解決したもの）。
    /// - microphoneDeviceID: 使用するマイクのデバイスID。nil ならシステム既定。
    func start(target: CaptureTarget, microphoneDeviceID: String?) async throws {
        // 録画対象ごとのフィルタ（SPEC: 画面全体／特定ウィンドウ／特定アプリ）。
        // 自アプリ（録画アプリ自身）の音は除外する
        // （自アプリの通知音・再生音の回り込み防止、ADR-0008）。
        let filter = Self.contentFilter(for: target)

        let config = SCStreamConfiguration()
        // 解像度は等倍（D1）。寸法の決め方は対象ごとに CaptureTarget 側で定義する。
        // 【決定（Issue #1）】出力寸法は録画開始時に固定し、録画中にウィンドウが
        // リサイズされても変えない。途中で寸法を変えると MovieWriter のトラック
        // 寸法と矛盾するためで、リサイズされた内容は SCK が固定寸法へ
        // スケーリングして届ける前提とする。
        config.width = target.pixelWidth
        config.height = target.pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: Settings.fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = Settings.captureQueueDepth
        config.showsCursor = true
        // 単一ウィンドウ対象では、Mission Control 等でウィンドウに掛かる
        // WindowServer 側のグローバルクリップ（縮小・切り取り）を無視し、
        // ウィンドウ本来の大きさでキャプチャする（Issue #9 の追加対策。
        // captureResolution = .best だけでは実機で改善しなかった）
        if case .window = target {
            config.ignoreGlobalClipSingleWindow = true
        }
        // 対象本来の解像度でキャプチャする（Issue #9）。既定の .automatic では、
        // Mission Control / Stage Manager で対象ウィンドウが縮小表示されている間、
        // キャプチャも縮小表示に追従して低解像度になってしまう。.best は表示状態に
        // よらず本来の解像度で取る指定（macOS 14+ の API。本アプリの下限は macOS 15
        // なので利用可）。
        config.captureResolution = .best
        // システム音声（相手の声）
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Settings.audioSampleRate
        config.channelCount = Settings.audioChannels
        // マイク（自分の声）を同一ストリームで取る（macOS 15+、ADR-0006）
        config.captureMicrophone = true
        // マイクのデバイス選択（FR-03）。nil のままならシステム既定のマイク。
        // TODO(実機確認): microphoneCaptureDeviceID に渡す ID が AVCaptureDevice.uniqueID
        // でよいかは実機未確認。選択したマイクで実際に録れるか、デバイスを抜き差しした
        // 場合の挙動（ID が変わらないか含む）を実機で確認すること。
        if let microphoneDeviceID {
            config.microphoneCaptureDeviceID = microphoneDeviceID
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: micQueue)
        self.stream = stream
        try await stream.startCapture()
    }

    /// 録画対象ごとの SCContentFilter（SPEC: 画面全体／特定ウィンドウ／特定アプリ）。
    /// 録画本体とポップオーバーのライブプレビュー（LivePreview）で同じ形を使う。
    /// - excludingApplications: 画面全体対象のときだけ効く除外アプリ。プレビューが
    ///   自アプリ（ポップオーバー）を映すと「画面の中に画面」が無限に連なるため、
    ///   プレビュー側だけが自アプリを渡す。録画本体は何も除外しない（従来どおり）。
    static func contentFilter(
        for target: CaptureTarget,
        excludingApplications: [SCRunningApplication] = []
    ) -> SCContentFilter {
        switch target {
        case .display(let display):
            if excludingApplications.isEmpty {
                return SCContentFilter(display: display, excludingWindows: [])
            }
            return SCContentFilter(
                display: display, excludingApplications: excludingApplications, exceptingWindows: []
            )
        case .window(let window):
            return SCContentFilter(desktopIndependentWindow: window)
        case .application(let app, let display):
            return SCContentFilter(display: display, including: [app], exceptingWindows: [])
        }
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }
}

enum CaptureError: Error {
    case noDisplay
    /// 選択した録画対象（ウィンドウ／アプリ／ディスプレイ）が、開始時点の
    /// SCShareableContent にもう存在しない。全画面へのフォールバックはしない。
    case targetUnavailable
}

// MARK: - SCStreamOutput

extension CaptureEngine: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            // 完全なフレームだけを先へ渡す（Apple 公式サンプルと同じ判定）。
            // idle / blank 等は「ドロップ」ではなく元々中身のない通知なので数えない。
            guard Self.isCompleteFrame(sampleBuffer) else { return }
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
    static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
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
